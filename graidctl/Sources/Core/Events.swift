// Event history: what changed between two status reads, and an append-only log on disk.

import Foundation

enum EventCategory: String, Codable, CaseIterable {
    case disk, array, connection, config
}

enum EventSeverity: String, Codable, Comparable {
    case info, warning, critical
    private var rank: Int { self == .info ? 0 : self == .warning ? 1 : 2 }
    static func < (a: EventSeverity, b: EventSeverity) -> Bool { a.rank < b.rank }
}

struct GRAIDEvent: Codable, Identifiable, Equatable {
    var id = UUID()
    var date = Date()
    let unitID: String
    let unitName: String
    let category: EventCategory
    let severity: EventSeverity
    let title: String
    let detail: String
}

/// The parts of a status read that matter for change detection.
struct UnitSnapshot: Equatable {
    let id: String
    let name: String
    let mode: UInt8
    let volume: VolumeState
    let ports: [Int: DiskState]      // bay index → disk state, present disks only
    let portModels: [Int: String]

    init(id: String, name: String, status: UnitStatus) {
        self.id = id
        self.name = name
        mode = status.mode
        volume = status.volume
        var p: [Int: DiskState] = [:], m: [Int: String] = [:]
        for port in status.disks.presentPorts { p[port.index] = port.state; m[port.index] = port.model }
        ports = p
        portModels = m
    }

    init(id: String, name: String, caps: Capabilities, raid: RaidStatus, disks: DiskStatus) {
        self.init(id: id, name: name, status: UnitStatus(caps: caps, raid: raid, disks: disks))
    }
}

/// Events between two scans. `confirmedGone` lists units that disappeared for real (their disk
/// is gone or they were missing twice in a row); others missing once are ignored as a glitch.
func diffSnapshots(old: [String: UnitSnapshot], new: [String: UnitSnapshot], confirmedGone: Set<String>) -> [GRAIDEvent] {
    var out: [GRAIDEvent] = []
    func ev(_ u: UnitSnapshot, _ c: EventCategory, _ s: EventSeverity, _ t: String, _ d: String = "") {
        out.append(GRAIDEvent(unitID: u.id, unitName: u.name, category: c, severity: s, title: t, detail: d))
    }

    for (id, u) in new.sorted(by: { $0.key < $1.key }) {
        guard let o = old[id] else {
            ev(u, .connection, .info, "Connected", modeText(u.mode))
            continue
        }
        if o.mode != u.mode {
            ev(u, .config, .info, "RAID mode changed", "\(modeText(o.mode)) → \(modeText(u.mode))")
        }
        if o.volume != u.volume && u.mode != 0 {
            let from = o.volume.text, to = u.volume.text
            if o.volume.isRebuilding && u.volume == .online {
                ev(u, .array, .info, "Rebuild finished", "The array is online again.")
            } else if o.volume == .rebuildingPaused && u.volume == .rebuilding {
                ev(u, .array, .warning, "Rebuild resumed", "\(from) → \(to)")
            } else if u.volume == .rebuilding {
                ev(u, .array, .warning, "Rebuild started", "\(from) → \(to)")
            } else if u.volume == .online {
                ev(u, .array, .info, "Array online", "\(from) → \(to)")
            } else {
                ev(u, .array, u.volume.eventSeverity, "Array \(to.lowercased())", "\(from) → \(to)")
            }
        }
        for bay in Set(o.ports.keys).union(u.ports.keys).sorted() {
            let label = "Disk \(bay + 1)"
            switch (o.ports[bay], u.ports[bay]) {
            case (nil, let n?):
                ev(u, .disk, .info, "\(label) inserted", "\(u.portModels[bay] ?? "") · \(n.displayText)")
            case (_?, nil):
                ev(u, .disk, .warning, "\(label) removed", o.portModels[bay] ?? "")
            case (let a?, let b?) where a != b:
                let title: String
                switch b {
                case .predictiveFailure: title = "\(label) predicts failure"
                case .rejected: title = "\(label) being checked"
                default: title = "\(label) \(b.displayText.lowercased())"
                }
                ev(u, .disk, b.eventSeverity, title, "\(a.text) → \(b.text)")
            default: break
            }
        }
    }
    for id in confirmedGone.sorted() {
        if let o = old[id] { ev(o, .connection, .warning, "Disconnected") }
    }
    return out
}

/// What became of the units that were in the last scan and aren't in this one.
/// - `ejected`: the user ejected it and its disks are still attached. It keeps its last state.
/// - `glitch`: its disk is still there but it didn't answer, once. It keeps its last state too.
/// - `gone`: its disk is gone, or it didn't answer twice in a row.
/// `diskNames` holds the disks each unit was last seen on; `missCount` is updated in place.
func resolveMissingUnits(_ missing: [String], diskNames: [String: [String]], ejected: Set<String>, present: Set<String>,
                         missCount: inout [String: Int]) -> (gone: Set<String>, ejected: Set<String>, glitch: Set<String>) {
    var gone = Set<String>(), kept = Set<String>(), glitch = Set<String>()
    for id in missing {
        let bsds = diskNames[id] ?? []
        if !bsds.isEmpty, bsds.allSatisfy({ ejected.contains($0) && present.contains($0) }) {
            kept.insert(id)
            continue
        }
        let diskGone = !bsds.contains(where: present.contains)
        missCount[id, default: 0] += 1
        if diskGone || missCount[id, default: 0] >= 2 {
            gone.insert(id)
            missCount[id] = nil
        } else {
            glitch.insert(id)
        }
    }
    return (gone, kept, glitch)
}

/// Groups refresh requests that come in bursts. Each request replaces the one before it, but the
/// refresh never waits longer than `maxWait` after the first request of its group. Times are in
/// seconds on any steady clock.
struct RefreshGroup {
    static let maxWait: TimeInterval = 10
    private var first: TimeInterval?

    /// How long to wait from `now`, given the delay the caller asked for.
    mutating func delay(_ wanted: TimeInterval, now: TimeInterval) -> TimeInterval {
        let start = first ?? now
        first = start
        return max(0, min(wanted, start + Self.maxWait - now))
    }

    /// The refresh ran: the next request starts a new group.
    mutating func finish() { first = nil }
}

/// Append-only JSON-lines log in Application Support.
final class EventLog {
    let url: URL

    init(url: URL? = nil) {
        if let url { self.url = url; return }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("G-RAID Utility")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.url = dir.appendingPathComponent("events.jsonl")
    }

    private static let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }()
    private static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

    private static func lines(_ events: [GRAIDEvent]) -> Data {
        var data = Data()
        for e in events { if let line = try? encoder.encode(e) { data.append(line); data.append(0x0A) } }
        return data
    }

    /// Returns false when the events couldn't be written (a full disk, a folder that can't be
    /// written to). Uses the throwing file calls: the older ones raise an exception instead.
    /// Starts a new line first if the last write was cut off, so the two don't run together.
    @discardableResult
    func append(_ events: [GRAIDEvent]) -> Bool {
        guard !events.isEmpty else { return true }
        var data = Self.lines(events)
        if endsMidLine { data.insert(0x0A, at: data.startIndex) }
        do {
            if let h = try? FileHandle(forWritingTo: url) {
                defer { try? h.close() }
                try h.seekToEnd()
                try h.write(contentsOf: data)
            } else {
                try data.write(to: url)
            }
            return true
        } catch {
            return false
        }
    }

    private var endsMidLine: Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        guard let end = try? h.seekToEnd(), end > 0, (try? h.seek(toOffset: end - 1)) != nil,
              let last = try? h.read(upToCount: 1) else { return false }
        return last.first != 0x0A
    }

    /// The newest `limit` events, skipping lines that can't be read. When the file holds more
    /// than twice that many events, everything before the oldest one returned is cut off, so it
    /// can't grow without end. What stays is copied as it was, unreadable lines included.
    func load(limit: Int = 2000) -> [GRAIDEvent] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        var events: [GRAIDEvent] = [], starts: [Data.Index] = []
        for line in data.split(separator: 0x0A) {
            guard let e = try? Self.decoder.decode(GRAIDEvent.self, from: Data(line)) else { continue }
            events.append(e)
            starts.append(line.startIndex)
        }
        if events.count > 2 * limit {
            let cut = starts.suffix(limit).first ?? data.endIndex
            try? Data(data[cut...]).write(to: url, options: .atomic)
        }
        return Array(events.suffix(limit))
    }

    func clear() { try? FileManager.default.removeItem(at: url) }

    static func csv(_ events: [GRAIDEvent]) -> String {
        let f = ISO8601DateFormatter()
        func q(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        return (["date,device,category,severity,event,detail"] + events.map {
            [f.string(from: $0.date), q($0.unitName), $0.category.rawValue, $0.severity.rawValue, q($0.title), q($0.detail)].joined(separator: ",")
        }).joined(separator: "\n") + "\n"
    }
}
