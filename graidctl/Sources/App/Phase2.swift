import AppKit
import Charts
import DiskArbitration
import Foundation
import SwiftUI

// MARK: - Disk operations (DiskArbitration, asynchronous)

enum DiskOps {
    private final class Op {
        let session: DASession
        /// Called once with nil on success or why it failed. Main thread only.
        var done: ((String?) -> Void)?
        func finish(_ result: String?) {
            let d = done
            done = nil
            d?(result)
        }
        init(session: DASession) {
            self.session = session
            // Common modes so callbacks still arrive while a modal alert or save panel is open.
            DASessionScheduleWithRunLoop(session, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        }
        deinit { DASessionUnscheduleFromRunLoop(session, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) }
    }

    /// Operations waiting on DiskArbitration, keyed by the integer passed as the callback context.
    /// The context is not a retained object. If the callback never runs, the timeout removes the
    /// entry and the operation is released.
    private static let inflightLock = NSLock()
    private static var inflight: [UInt: Op] = [:]
    private static var nextInflight: UInt = 1

    private static func begin(_ op: Op) -> UInt {
        inflightLock.lock()
        defer { inflightLock.unlock() }
        let id = nextInflight
        nextInflight &+= 1
        if nextInflight == 0 { nextInflight = 1 }
        inflight[id] = op
        return id
    }

    /// The callback and the timeout both call this. Only the first gets the operation.
    private static func end(_ id: UInt) -> Op? {
        inflightLock.lock()
        defer { inflightLock.unlock() }
        return inflight.removeValue(forKey: id)
    }

    /// DiskArbitration refuses some partitions (EFI) to anyone but an administrator.
    static let notPermittedText = "macOS only lets an administrator do this"

    private static func describe(_ d: DADissenter) -> String {
        if let s = DADissenterGetStatusString(d) as String?, !s.isEmpty { return s }
        let code = UInt32(bitPattern: DADissenterGetStatus(d))
        switch code {
        case 0xF8DA0002: return "it's in use"
        case 0xF8DA0004: return "another app has exclusive access to it"
        case 0xF8DA0006: return "it's no longer connected"
        case 0xF8DA0007: return "it isn't mounted"
        case 0xF8DA0008, 0xF8DA0009: return notPermittedText
        case 0xF8DA000A: return "it isn't ready"
        case 0xF8DA000C: return "its format isn't supported"
        default: return String(format: "error 0x%08X", code)
        }
    }

    /// Mount or unmount one partition with `diskutil` as root (one password prompt), for
    /// partitions macOS reserves for administrators. Blocks: call off the main thread.
    nonisolated static func asAdmin(_ verb: String, _ bsd: String, name: String, readOnly: Bool = false) -> String? {
        guard ["mount", "unmount"].contains(verb),
              bsd.range(of: #"^disk[0-9]+s[0-9]+$"#, options: .regularExpression) != nil else { return "invalid partition" }
        let option = verb == "mount" && readOnly ? "readOnly " : ""
        return Admin.run("/usr/sbin/diskutil \(verb) \(option)\(bsd)",
                         prompt: "G-RAID Utility needs an administrator password to \(verb) the \(name) partition.")
    }

    private nonisolated static let allowedEraseFormats: Set<String> = ["APFS", "JHFS+", "ExFAT"]

    /// Single-quote escape for bash: Admin.run only AppleScript-escapes the script file path.
    private nonisolated static func bashQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Validates one `eraseDisk` job and formats its command line for `Admin.run`.
    /// Only accepts `diskutil eraseDisk <APFS|JHFS+|ExFAT> <name> GPT <diskN>` for a whole disk.
    nonisolated static func eraseCommand(for job: PartitionJob) -> String? {
        guard job.arguments.count == 5,
              job.arguments[0] == "eraseDisk",
              allowedEraseFormats.contains(job.arguments[1]),
              !job.arguments[2].isEmpty,
              !job.arguments[2].contains("\0"),
              job.arguments[3] == "GPT",
              job.arguments[4] == job.disk,
              isWholeDiskName(job.disk) else { return nil }
        return "/usr/sbin/diskutil eraseDisk \(job.arguments[1]) \(bashQuote(job.arguments[2])) GPT \(job.disk)"
    }

    /// Run one or more `eraseDisk` jobs as root with one administrator password prompt.
    /// Blocks: call off the main thread.
    nonisolated static func asAdmin(_ verb: String, eraseJobs jobs: [PartitionJob]) -> String? {
        guard verb == "eraseDisk", !jobs.isEmpty else { return "invalid erase request" }
        var lines = ["set -e"]
        for job in jobs {
            guard let command = eraseCommand(for: job) else { return "invalid disk or format" }
            lines.append(command)
        }
        return Admin.run(lines.joined(separator: "\n"),
                         prompt: "G-RAID Utility needs an administrator password to create the volume on the reconnected G-RAID.")
    }

    /// How long to wait for macOS to answer a mount, unmount or eject. Generous: a mount can
    /// include a file system check, and an unmount waits for apps to let go.
    static let timeLimit: TimeInterval = 120
    static let timedOutText = "macOS didn't answer in time"

    @MainActor
    private static func run(_ bsd: String, _ start: (DADisk, UnsafeMutableRawPointer) -> Void) async -> String? {
        guard let session = DASessionCreate(kCFAllocatorDefault) else { return "Couldn't ask macOS about this disk." }
        let op = Op(session: session)
        guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, op.session, bsd) else { return "\(bsd) is no longer connected." }
        return await withCheckedContinuation { (c: CheckedContinuation<String?, Never>) in
            op.done = { c.resume(returning: $0) }
            let id = begin(op)
            start(disk, UnsafeMutableRawPointer(bitPattern: id)!)
            // If the answer never comes (the disk arbitration service restarted, say), stop
            // waiting and drop the operation. A callback that arrives later finds nothing to finish.
            DispatchQueue.main.asyncAfter(deadline: .now() + timeLimit) { end(id)?.finish(timedOutText) }
        }
    }

    private static let callback: DADiskUnmountCallback = { _, dissenter, ctx in
        guard let ctx else { return }
        end(UInt(bitPattern: ctx))?.finish(dissenter.map(describe))
    }

    /// Unmount every volume on the whole disk. Returns nil on success, or why it failed.
    static func unmountWhole(_ bsd: String) async -> String? {
        await run(bsd) { disk, ctx in DADiskUnmount(disk, DADiskUnmountOptions(kDADiskUnmountOptionWhole), callback, ctx) }
    }

    static func eject(_ bsd: String) async -> String? {
        await run(bsd) { disk, ctx in DADiskEject(disk, DADiskEjectOptions(kDADiskEjectOptionDefault), callback, ctx) }
    }

    /// Mount one volume (partition).
    static func mount(_ bsd: String, readOnly: Bool = false) async -> String? {
        await run(bsd) { disk, ctx in
            guard readOnly else {
                DADiskMountWithArguments(disk, nil, DADiskMountOptions(kDADiskMountOptionDefault), callback, ctx, nil)
                return
            }
            // Mount options, as for mount(8), in a NULL-terminated array.
            var argv: [Unmanaged<CFString>?] = [Unmanaged.passUnretained("rdonly" as CFString), nil]
            argv.withUnsafeMutableBufferPointer { args in
                DADiskMountWithArguments(disk, nil, DADiskMountOptions(kDADiskMountOptionDefault), callback, ctx, args.baseAddress)
            }
        }
    }

    /// Unmount one volume (partition), leaving the others mounted.
    static func unmount(_ bsd: String) async -> String? {
        await run(bsd) { disk, ctx in DADiskUnmount(disk, DADiskUnmountOptions(kDADiskUnmountOptionDefault), callback, ctx) }
    }

    static func mountWhole(_ bsd: String) async -> String? {
        await run(bsd) { disk, ctx in DADiskMountWithArguments(disk, nil, DADiskMountOptions(kDADiskMountOptionWhole), callback, ctx, nil) }
    }

    /// Apps with files open on a volume, for "can't eject, in use by …". Runs lsof in the background.
    static func appsUsing(_ url: URL) async -> [String] {
        await Task.detached(priority: .userInitiated) {
            guard let data = Shell.output("/usr/sbin/lsof", ["-Fc", url.path]) else { return [String]() }
            var names: [String] = []
            for line in String(decoding: data, as: UTF8.self).split(separator: "\n") where line.hasPrefix("c") {
                let n = String(line.dropFirst())
                if !names.contains(n) { names.append(n) }
            }
            return names
        }.value
    }
}

// MARK: - Health report

enum HealthReport {
    static func text(unit: Unit, events: [GRAIDEvent]) -> String {
        let df = DateFormatter(); df.dateStyle = .long; df.timeStyle = .short
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        var s = "G-RAID HEALTH REPORT\n"
        s += "Generated \(df.string(from: Date())) by G-RAID Utility \(version)\n\n"
        s += "DEVICE\n"
        s += "  Name:         \(unit.baseName)\n"
        s += "  Model:        \(unit.model.name)\(unit.model.verified ? "" : " (not yet tested with this utility)")\n"
        s += "  Firmware:     \(unit.caps.firmware)\n"
        s += "  Unique ID:    \(unit.caps.uniqueID)\n"
        s += "  Disk:         \(unit.bsdNames.joined(separator: ", "))\n\n"
        s += "ARRAY\n"
        s += "  Health:       \(unit.health == .good ? "Good" : unit.health == .attention ? "Needs attention" : "Problem")\n"
        s += "  Mode:         \(modeText(unit.caps.currentMode))\n"
        s += "  Status:       \(unit.statusText)\n"
        s += "  Capacity:     \(unit.capacityText)\n"
        if !unit.caps.raidSetName.isEmpty { s += "  Array name:   \(unit.caps.raidSetName)\n" }
        s += "\nPARTITIONS\n"
        if unit.partitions.isEmpty { s += "  None found.\n" }
        for p in unit.partitions {
            let kind = p.kind == .volume ? "volume" : p.kind == .system ? "system" : "macOS can't read it"
            let state = p.isMounted ? "mounted, \(formatBytes(p.used)) used of \(formatBytes(p.total))" : "not mounted"
            s += "  \(p.bsd): \(p.name) · \(p.format) · \(kind) · \(state)\n"
        }
        s += "\nDISKS\n"
        for p in unit.disks.presentPorts {
            s += "  Disk \(p.index + 1): \(p.model)\n"
            s += "          Serial \(p.serial) · \(formatBytes(p.capacityBytes)) · \(p.state.text)\n"
        }
        if unit.disks.presentPorts.isEmpty { s += "  No disks reported.\n" }
        let recent = events.filter { $0.unitID == unit.id }.suffix(50)
        s += "\nRECENT EVENTS (\(recent.count))\n"
        if recent.isEmpty { s += "  None recorded.\n" }
        for e in recent.reversed() {
            s += "  \(df.string(from: e.date))  [\(e.severity.rawValue)]  \(e.title)\(e.detail.isEmpty ? "" : " — \(e.detail)")\n"
        }
        func hex(_ b: [UInt8]) -> String {
            stride(from: 0, to: b.count, by: 32).map { i in
                "    " + b[i..<min(i + 32, b.count)].map { String(format: "%02x", $0) }.joined()
            }.joined(separator: "\n")
        }
        s += "\nRAW CONTROLLER REPLIES (for troubleshooting)\n"
        s += "  Capabilities:\n\(hex(unit.caps.raw))\n  RAID status:\n\(hex(unit.raid.raw))\n  Disk status:\n\(hex(unit.disks.raw))\n"
        return s
    }

    /// Paginated PDF via the print system (monospaced body, bold title).
    static func writePDF(_ text: String, to url: URL) -> Bool {
        let info = NSPrintInfo()
        info.paperSize = NSSize(width: 595, height: 842)   // A4
        info.topMargin = 40; info.bottomMargin = 40; info.leftMargin = 40; info.rightMargin = 40
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = url
        let width = info.paperSize.width - info.leftMargin - info.rightMargin
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: 100))
        let body = NSMutableAttributedString(string: text, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 8.5, weight: .regular)])
        let firstLine = (text as NSString).range(of: "\n").location
        if firstLine != NSNotFound {
            body.addAttribute(.font, value: NSFont.boldSystemFont(ofSize: 14), range: NSRange(location: 0, length: firstLine))
        }
        view.textStorage?.setAttributedString(body)
        view.sizeToFit()
        let op = NSPrintOperation(view: view, printInfo: info)
        op.showsPrintPanel = false
        op.showsProgressPanel = false
        return op.run()
    }

    @MainActor static func export(unit: Unit, events: [GRAIDEvent]) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf, .plainText]
        let day = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate])
        panel.nameFieldStringValue = "G-RAID Health Report \(day).pdf"
        panel.message = "Save as PDF, or change the extension to .txt for plain text."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let text = Self.text(unit: unit, events: events)
        let saved: Bool
        if url.pathExtension.lowercased() == "txt" {
            saved = (try? text.write(to: url, atomically: true, encoding: .utf8)) != nil
        } else {
            saved = writePDF(text, to: url)
        }
        guard saved else { return showSaveFailure("The health report wasn't saved", url: url) }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

/// Says that a file the user chose to save wasn't written.
@MainActor func showSaveFailure(_ title: String, url: URL, error: Error? = nil) {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = title
    alert.informativeText = error.map { "\($0.localizedDescription)" }
        ?? "Couldn't write “\(url.lastPathComponent)”. Check that the folder can be written to, and try again."
    alert.runModal()
}

// MARK: - Speed test

/// One throughput measurement: the speed over the last interval, and how far through the file
/// (0–1) the phase was when it was taken.
struct SpeedSample: Equatable {
    let at: Double
    let mbps: Double
}

/// Writes then reads a temporary file with the cache bypassed (F_NOCACHE), then deletes it.
/// The test object stays alive until the benchmark finishes, so the window can close mid-run.
/// Each phase reports its own progress, a speed sample about four times a second, and its
/// average when it finishes.
final class SpeedTest: ObservableObject {
    enum Stage: Equatable { case ready, writing, reading, done, failed(String), cancelled }
    enum Phase { case write, read }

    @Published var stage: Stage = .ready
    @Published var writeProgress: Double = 0
    @Published var readProgress: Double = 0
    @Published var writeSamples: [SpeedSample] = []
    @Published var readSamples: [SpeedSample] = []
    /// Smoothed speed of the running phase, for the live readout.
    @Published var liveMBps: Double?
    @Published var writeMBps: Double?
    @Published var readMBps: Double?
    @Published var sizeGB = 4
    let volume: MountedVolume
    /// Called with write MB/s, read MB/s and the test size in GB when a test completes.
    var onFinish: ((Double, Double, Int) -> Void)?
    // Read on the benchmark thread, written on the main thread.
    private let cancelLock = NSLock()
    private var cancelled = false
    private static let interval = 0.25

    init(volume: MountedVolume) { self.volume = volume }

    private func setCancelled(_ value: Bool) {
        cancelLock.lock()
        cancelled = value
        cancelLock.unlock()
    }

    private func wasCancelled() -> Bool {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        return cancelled
    }

    /// nil when the volume's free space can't be read.
    var freeBytes: Double? {
        (try? volume.url.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity).map(Double.init)
    }
    /// Unknown free space doesn't block the test: a full disk makes the write fail and say so.
    var enoughSpace: Bool { freeBytes.map { $0 > Double(sizeGB) * 1.1e9 + 1e9 } ?? true }
    var running: Bool { stage == .writing || stage == .reading }

    func cancel() { setCancelled(true) }

    func start() {
        setCancelled(false)
        writeMBps = nil; readMBps = nil; liveMBps = nil
        writeProgress = 0; readProgress = 0
        writeSamples = []; readSamples = []
        stage = .writing
        let total = sizeGB * 1_000_000_000
        let url = volume.url.appendingPathComponent(".G-RAID Utility speed test.tmp")
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let chunk = 8 * 1024 * 1024
            let buf = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 4096)
            defer { buf.deallocate(); unlink(url.path) }
            arc4random_buf(buf, chunk)
            func finish(_ s: Stage) { DispatchQueue.main.async { self.liveMBps = nil; self.stage = s } }

            /// Runs one phase, sampling the speed every `interval` seconds. Returns bytes moved,
            /// or nil if cancelled or failed (after calling `finish`).
            func run(_ phase: Phase, fd: Int32) -> Int? {
                var done = 0, lastDone = 0
                var last = Date()
                var smooth: Double?
                while done < total {
                    if wasCancelled() { finish(.cancelled); return nil }
                    let n = phase == .write ? write(fd, buf, min(chunk, total - done)) : read(fd, buf, min(chunk, total - done))
                    if n < 0 || (n == 0 && phase == .write) {
                        finish(.failed("\(phase == .write ? "Writing" : "Reading") failed: \(String(cString: strerror(errno))).")); return nil
                    }
                    if n == 0 { break }
                    done += n
                    let now = Date(), dt = now.timeIntervalSince(last)
                    if dt >= Self.interval || done >= total {
                        let mbps = Double(done - lastDone) / 1e6 / dt
                        smooth = smooth.map { $0 * 0.6 + mbps * 0.4 } ?? mbps
                        let sample = SpeedSample(at: Double(done) / Double(total), mbps: mbps)
                        let live = smooth
                        DispatchQueue.main.async {
                            self.liveMBps = live
                            if phase == .write { self.writeSamples.append(sample); self.writeProgress = sample.at }
                            else { self.readSamples.append(sample); self.readProgress = sample.at }
                        }
                        last = now; lastDone = done
                    }
                }
                return done
            }

            // Write
            var fd = open(url.path, O_CREAT | O_TRUNC | O_WRONLY, 0o600)
            guard fd >= 0 else { return finish(.failed("Couldn't create a test file: \(String(cString: strerror(errno))).")) }
            _ = fcntl(fd, F_NOCACHE, 1)
            var t0 = Date()
            guard let written = run(.write, fd: fd) else { close(fd); return }
            _ = fcntl(fd, F_FULLFSYNC)   // include the drive's own cache flush
            let w = Double(written) / 1e6 / Date().timeIntervalSince(t0)
            close(fd)
            DispatchQueue.main.async { self.writeMBps = w; self.writeProgress = 1; self.liveMBps = nil; self.stage = .reading }

            // Read
            fd = open(url.path, O_RDONLY)
            guard fd >= 0 else { return finish(.failed("Couldn't reopen the test file.")) }
            _ = fcntl(fd, F_NOCACHE, 1)
            t0 = Date()
            guard let readBytes = run(.read, fd: fd) else { close(fd); return }
            let r = Double(readBytes) / 1e6 / Date().timeIntervalSince(t0)
            close(fd)
            DispatchQueue.main.async {
                self.readMBps = r; self.readProgress = 1; self.liveMBps = nil; self.stage = .done
                if let w = self.writeMBps { self.onFinish?(w, r, self.sizeGB) }
            }
        }
    }
}

struct SpeedTestSheet: View {
    @ObservedObject var test: SpeedTest
    var canStart: Bool = true
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Speed Test").font(.title2.weight(.semibold))
                Text("Writes a temporary file to “\(test.volume.name)”, reads it back with caching turned off, then deletes it. Your files aren't touched.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 14) {
                SpeedLane(title: "Write", phase: .write, test: test, scale: scale)
                SpeedLane(title: "Read", phase: .read, test: test, scale: scale)
            }
            Group {
                switch test.stage {
                case .ready:
                    HStack {
                        Text("Test file size")
                        Picker("Test file size", selection: $test.sizeGB) {
                            ForEach([1, 4, 8], id: \.self) { Text("\($0) GB").tag($0) }
                        }
                        .labelsHidden().pickerStyle(.segmented).frame(width: 180)
                        Spacer()
                        if let free = test.freeBytes { Text("\(formatBytes(free)) free").foregroundStyle(.secondary) }
                    }
                    if !test.enoughSpace {
                        Label("Not enough free space for this test size.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                case .writing, .reading:
                    Text("Keep other apps off the G-RAID until the test finishes, for a fair result.")
                        .foregroundStyle(.secondary)
                case .done:
                    Text("The G-RAID connects through a 6 Gb/s SATA link, so roughly 550 MB/s is its ceiling over any Thunderbolt version.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                case .failed(let why): Label(why, systemImage: "xmark.octagon").foregroundStyle(.red)
                case .cancelled: Text("Stopped. The test file was deleted.").foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            HStack {
                Spacer()
                if test.running {
                    Button("Stop") { test.cancel() }
                } else {
                    Button("Done", action: close).keyboardShortcut(.cancelAction)
                    Button(test.stage == .ready ? "Start" : "Run Again") { test.start() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!test.enoughSpace || !canStart)
                }
            }
        }
        .padding(22)
        .frame(width: 520)
        .interactiveDismissDisabled(test.running)
    }

    /// Shared by both lanes so their heights compare: 100 MB/s steps, at least 400.
    private var scale: Double {
        let peak = (test.writeSamples + test.readSamples).map(\.mbps).max() ?? 0
        return max(400, (peak / 100).rounded(.up) * 100)
    }
}

/// One phase of the test: its live or final speed, and a track that fills left to right with the
/// file's progress, the fill's height at each point being the speed measured there.
struct SpeedLane: View {
    let title: String
    let phase: SpeedTest.Phase
    @ObservedObject var test: SpeedTest
    let scale: Double
    private let trackHeight: CGFloat = 46

    private var samples: [SpeedSample] { phase == .write ? test.writeSamples : test.readSamples }
    private var progress: Double { phase == .write ? test.writeProgress : test.readProgress }
    private var average: Double? { phase == .write ? test.writeMBps : test.readMBps }
    private var active: Bool { test.stage == (phase == .write ? .writing : .reading) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.headline)
                Text(stateText).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                Text(valueText).font(.system(size: 22, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(average == nil && !active ? .tertiary : .primary)
                Text("MB/s").font(.caption).foregroundStyle(.secondary)
            }
            track
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title): \(valueText) megabytes per second, \(stateText)")
    }

    private var valueText: String {
        if let a = average { return String(format: "%.0f", a) }
        if active, let l = test.liveMBps { return String(format: "%.0f", l) }
        return "—"
    }

    private var stateText: String {
        if average != nil { return "average" }
        if active {
            let gb = progress * Double(test.sizeGB)
            return String(format: "now · %.1f of %d GB", gb, test.sizeGB)
        }
        switch test.stage {
        case .ready: return ""
        case .writing: return phase == .read ? "next" : ""
        default: return ""
        }
    }

    /// The speed at each point of the file as a stepped area: each sample holds from the previous
    /// position to its own. A thin rule marks the average once known, and the leading edge while running.
    private var points: [SpeedSample] {
        guard let first = samples.first else { return [] }
        return [SpeedSample(at: 0, mbps: first.mbps)] + samples.map { SpeedSample(at: min(1, $0.at), mbps: min(scale, $0.mbps)) }
    }

    private var track: some View {
        Chart {
            ForEach(Array(points.enumerated()), id: \.offset) { _, s in
                AreaMark(x: .value("Position", s.at), y: .value("MB/s", s.mbps))
                    .interpolationMethod(.stepStart)
                    .foregroundStyle(brandBlue.opacity(active || average != nil ? 1 : 0.5))
            }
            if let a = average {
                RuleMark(y: .value("Average", min(scale, a)))
                    .foregroundStyle(Color.primary.opacity(0.55))
                    .lineStyle(StrokeStyle(lineWidth: 1))
            }
            if active {
                RuleMark(x: .value("Position", progress))
                    .foregroundStyle(brandBlue)
                    .lineStyle(StrokeStyle(lineWidth: 2))
            }
        }
        .chartXScale(domain: 0...1)
        .chartYScale(domain: 0...scale)
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(values: [scale / 2, scale]) { _ in AxisGridLine() }
        }
        .frame(height: trackHeight)
        .animation(.easeOut(duration: 0.25), value: samples.count)
    }
}

// MARK: - Starting up and ejected states

struct StartingUpView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(spacing: 14) {
            asset("Img_Device_GRAID").resizable().scaledToFit().frame(height: 120)
            if model.startingUpTooLong {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                Text("The G-RAID is connected, but its disk hasn't appeared").font(.title3.weight(.semibold))
                Text("Check that it's switched on and both drives are seated, then switch it off and on again.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 440)
            } else {
                ProgressView().controlSize(.small)
                Text("Starting up…").font(.title3.weight(.semibold))
                Text("\(model.thunderboltGRAIDs.first ?? "The G-RAID") is connected. Its disk usually appears within about 30 seconds.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 440)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct EjectedView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(spacing: 14) {
            asset("Img_Device_GRAID").resizable().scaledToFit().frame(height: 120).opacity(0.6)
            Image(systemName: "eject.circle.fill").font(.title).foregroundStyle(.secondary)
            // While mounting, don't say "safe to unplug": the drives are waking up.
            Text(model.isMounting ? "Mounting the G-RAID…" : "Ejected · safe to unplug").font(.title3.weight(.semibold))
            Text(model.isMounting ? "Waking the drives. This can take about 30 seconds."
                                  : "The utility stops checking the G-RAID while it's ejected.")
                .foregroundStyle(.secondary)
            Button { model.mountAgain() } label: {
                if model.isMounting {
                    HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Mounting…") }
                } else {
                    Text("Mount Again")
                }
            }
            .controlSize(.large)
            .disabled(!model.canStartOperation)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
