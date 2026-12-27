// graidctl: native replacement for "G-RAID with Thunderbolt Configurator" 1.1.
// Talks to the enclosure's ASMedia bridge using its read-sequence protocol (see PROTOCOL.md).
// No driver needed: only 512-byte reads of /dev/rdiskN, as root.

import CryptoKit
import Foundation
import DiskArbitration
import IOKit

// MARK: - Errors and status codes

struct ToolError: Error, CustomStringConvertible {
    let description: String
    init(_ s: String) { description = s }
}

func ackText(_ s: UInt8) -> String {
    switch s {
    case 0x00: return "Command Success"
    case 0x10: return "Command in process"
    case 0x20: return "Command complete without error"
    case 0xC0: return "Command is blocked and can't be executed"
    case 0xD0: return "Subcommand mismatched"
    case 0xE0: return "CRC error"
    case 0xF0: return "Command unsupported"
    case 0xF1: return "Read HDD fail or wrong HDD handle"
    case 0xF2: return "Read Acknowledge data timeout"
    case 0xF3: return "Unknown Error"
    case 0xF4: return "Invalid Status"
    case 0xF5: return "Memory Insufficient"
    case 0xF6: return "Invalid parameters"
    case 0xFF: return "Command failure"
    default: return "Unknown"
    }
}

/// Parsed controller acknowledgement status (GetAckStatus).
/// Anything outside the controller's known ack set parses as `.invalid` (0xF4);
/// `.timeout` (0xF2) is produced only by the host when no matching ack arrives.
enum Ack: Equatable, CustomStringConvertible {
    case done              // 0x00: Command Success (no reply payload)
    case complete          // 0x20: Command complete without error
    case inProcess         // 0x10: Command in process
    case refused(UInt8)    // 0xC0, 0xD0, 0xE0, 0xF0, 0xFF
    case timeout           // 0xF2: host timed out waiting for ack
    case invalid           // 0xF4: byte outside the known ack set

    init(raw: UInt8) {
        switch raw {
        case 0x00: self = .done
        case 0x10: self = .inProcess
        case 0x20: self = .complete
        case 0xC0, 0xD0, 0xE0, 0xF0, 0xFF: self = .refused(raw)
        default: self = .invalid
        }
    }

    var rawStatus: UInt8 {
        switch self {
        case .done: return 0x00
        case .inProcess: return 0x10
        case .complete: return 0x20
        case .refused(let code): return code
        case .timeout: return 0xF2
        case .invalid: return 0xF4
        }
    }

    var text: String { ackText(rawStatus) }
    var description: String { "\(hex(rawStatus)) \(text)" }

    /// Commands with a reply payload require `.complete` (0x20); commands with none also accept `.done` (0x00).
    func isSuccess(replyLength: Int) -> Bool {
        switch self {
        case .complete: return true
        case .done: return replyLength == 0
        case .inProcess, .refused, .timeout, .invalid: return false
        }
    }
}

/// Outcome of one `Device.execute` call. Only `Device.execute` constructs it, so `ok` always
/// reflects `ack.isSuccess(replyLength:)` for the command that was sent.
struct CommandResult: Equatable {
    let ack: Ack
    let reply: [UInt8]
    let ok: Bool

    fileprivate init(ack: Ack, reply: [UInt8], ok: Bool) {
        self.ack = ack
        self.reply = reply
        self.ok = ok
    }
}

func modeText(_ m: UInt8) -> String {
    switch m {
    case 0: return "Individual Disk"
    case 1: return "Performance - RAID 0"
    case 2: return "Protected - RAID 1"
    case 3: return "SPAN"
    case 4: return "SideWinder"
    case 5: return "Split Volumes"
    case 0xF: return "VHDD"
    default: return "Unknown (\(hex(m)))"
    }
}

/// Parsed controller volume status (GetRAIDStatus volume+0, PROTOCOL.md).
/// Preserves unknown bytes verbatim as `.unknown(UInt8)`.
enum VolumeState: Equatable, Hashable, CustomStringConvertible {
    case online            // 0x00
    case degraded          // 0x01
    case rebuilding        // 0x02
    case rebuildFailed     // 0x03
    case dataLost          // 0x04
    case migrating         // 0x05
    case verifying         // 0x06
    case verifyFailed      // 0x07
    case rebuildingPaused  // 0x08
    case verifyingPaused   // 0x09
    case notConfigured     // 0x10
    case broken            // 0x11
    case unknown(UInt8)

    init(raw: UInt8) {
        switch raw {
        case 0x00: self = .online
        case 0x01: self = .degraded
        case 0x02: self = .rebuilding
        case 0x03: self = .rebuildFailed
        case 0x04: self = .dataLost
        case 0x05: self = .migrating
        case 0x06: self = .verifying
        case 0x07: self = .verifyFailed
        case 0x08: self = .rebuildingPaused
        case 0x09: self = .verifyingPaused
        case 0x10: self = .notConfigured
        case 0x11: self = .broken
        default: self = .unknown(raw)
        }
    }

    var rawValue: UInt8 {
        switch self {
        case .online: return 0x00
        case .degraded: return 0x01
        case .rebuilding: return 0x02
        case .rebuildFailed: return 0x03
        case .dataLost: return 0x04
        case .migrating: return 0x05
        case .verifying: return 0x06
        case .verifyFailed: return 0x07
        case .rebuildingPaused: return 0x08
        case .verifyingPaused: return 0x09
        case .notConfigured: return 0x10
        case .broken: return 0x11
        case .unknown(let raw): return raw
        }
    }

    var text: String {
        switch self {
        case .online: return "Online"
        case .degraded: return "Degraded"
        case .rebuilding: return "Rebuilding"
        case .rebuildFailed: return "Rebuild Failed"
        case .dataLost: return "Data Lost"
        case .migrating: return "Migrating"
        case .verifying: return "Verifying"
        case .verifyFailed: return "Verify Failed"
        case .rebuildingPaused: return "Rebuilding Paused"
        case .verifyingPaused: return "Verifying Paused"
        case .notConfigured: return "Not Configured"
        case .broken: return "Broken"
        case .unknown(let raw): return "Unknown (\(hex(raw)))"
        }
    }

    var description: String { text }

    /// Background array work is in progress or paused (blocks mode changes).
    var isBusy: Bool {
        switch self {
        case .rebuilding, .migrating, .verifying, .rebuildingPaused, .verifyingPaused:
            return true
        case .online, .degraded, .rebuildFailed, .dataLost, .verifyFailed,
             .notConfigured, .broken, .unknown:
            return false
        }
    }

    /// Background array work is actively running right now (not paused).
    var isActive: Bool {
        switch self {
        case .rebuilding, .migrating, .verifying:
            return true
        case .online, .degraded, .rebuildFailed, .dataLost, .verifyFailed,
             .rebuildingPaused, .verifyingPaused, .notConfigured, .broken, .unknown:
            return false
        }
    }

    /// A RAID 1 rebuild copy is running or paused (controller RAM holds its position).
    var isRebuilding: Bool {
        switch self {
        case .rebuilding, .rebuildingPaused:
            return true
        case .online, .degraded, .rebuildFailed, .dataLost, .migrating, .verifying,
             .verifyFailed, .verifyingPaused, .notConfigured, .broken, .unknown:
            return false
        }
    }

    /// Unrecoverable or failed array state (red health indicator, distinct from degraded).
    var isFailed: Bool {
        switch self {
        case .rebuildFailed, .dataLost, .verifyFailed, .broken:
            return true
        case .online, .degraded, .rebuilding, .migrating, .verifying,
             .rebuildingPaused, .verifyingPaused, .notConfigured, .unknown:
            return false
        }
    }

    /// Severity when the array transitions into this state in the event log.
    var eventSeverity: EventSeverity {
        switch self {
        case .online:
            return .info
        case .degraded, .rebuildFailed, .dataLost, .verifyFailed, .broken:
            return .critical
        case .rebuilding, .migrating, .verifying, .rebuildingPaused, .verifyingPaused,
             .notConfigured, .unknown:
            return .warning
        }
    }
}

/// Parsed controller disk status (GetDiskStatus port+0, PROTOCOL.md).
/// Preserves unknown bytes verbatim as `.unknown(UInt8)`.
enum DiskState: Equatable, Hashable, CustomStringConvertible {
    enum Tone: Equatable { case ok, warning, problem }

    case online             // 0x00
    case rebuilding         // 0x01
    case empty              // 0x02
    case missing            // 0x03
    case blank              // 0x04
    case idMismatch         // 0x05
    case rejected           // 0x06
    case predictiveFailure  // 0x07
    case failed             // 0x08
    case spare              // 0x09
    case notParticipating   // 0x0A
    case verifying          // 0x0B
    case migrating          // 0x0C
    case rebuildingPaused   // 0x11
    case verifyingPaused    // 0x1B
    case unknown(UInt8)

    init(raw: UInt8) {
        switch raw {
        case 0x00: self = .online
        case 0x01: self = .rebuilding
        case 0x02: self = .empty
        case 0x03: self = .missing
        case 0x04: self = .blank
        case 0x05: self = .idMismatch
        case 0x06: self = .rejected
        case 0x07: self = .predictiveFailure
        case 0x08: self = .failed
        case 0x09: self = .spare
        case 0x0A: self = .notParticipating
        case 0x0B: self = .verifying
        case 0x0C: self = .migrating
        case 0x11: self = .rebuildingPaused
        case 0x1B: self = .verifyingPaused
        default: self = .unknown(raw)
        }
    }

    var rawValue: UInt8 {
        switch self {
        case .online: return 0x00
        case .rebuilding: return 0x01
        case .empty: return 0x02
        case .missing: return 0x03
        case .blank: return 0x04
        case .idMismatch: return 0x05
        case .rejected: return 0x06
        case .predictiveFailure: return 0x07
        case .failed: return 0x08
        case .spare: return 0x09
        case .notParticipating: return 0x0A
        case .verifying: return 0x0B
        case .migrating: return 0x0C
        case .rebuildingPaused: return 0x11
        case .verifyingPaused: return 0x1B
        case .unknown(let raw): return raw
        }
    }

    var text: String {
        switch self {
        case .online: return "Online"
        case .rebuilding: return "Rebuilding"
        case .empty: return "Empty"
        case .missing: return "Missing"
        case .blank: return "Blank"
        case .idMismatch: return "ID Mismatch"
        case .rejected: return "Rejected"
        case .predictiveFailure: return "Predictive Failure"
        case .failed: return "Failed"
        case .spare: return "Spare"
        case .notParticipating: return "Not Participating"
        case .verifying: return "Verifying"
        case .migrating: return "Migrating"
        case .rebuildingPaused: return "Rebuilding Paused"
        case .verifyingPaused: return "Verifying Paused"
        case .unknown(let raw): return "Unknown (\(hex(raw)))"
        }
    }

    var description: String { text }

    /// The name shown in the app. The controller's "Blank" means "not part of the array", not
    /// "empty" (in the 2026-11-08 test the Blank drive held the newest data), and "Rejected" is the
    /// few seconds it spends checking a returning drive. The controller's own terms stay in the CLI
    /// and the health report.
    var displayText: String {
        switch self {
        case .blank: return "Not in use"
        case .rejected: return "Checking"
        default: return text
        }
    }

    /// One sentence for the states whose name alone could mislead, or nil.
    func explanation(degradedRAID1: Bool) -> String? {
        switch self {
        case .blank:
            return degradedRAID1
                ? "The G-RAID isn't using this drive. Its contents haven't been erased, and it may hold changes the other drive doesn't have."
                : "The G-RAID isn't using this drive. Its contents haven't been erased."
        case .rejected:
            return "The G-RAID is checking this drive. It's re-admitted if it missed no changes while it was out."
        case .online, .rebuilding, .empty, .missing, .idMismatch, .predictiveFailure, .failed,
             .spare, .notParticipating, .verifying, .migrating, .rebuildingPaused,
             .verifyingPaused, .unknown:
            return nil
        }
    }

    /// Still holds a readable full copy of a RAID 1 mirror: Online, Predictive Failure
    /// (failing but readable), Verifying, Migrating.
    var holdsCopy: Bool {
        switch self {
        case .online, .predictiveFailure, .verifying, .migrating, .verifyingPaused:
            return true
        case .rebuilding, .empty, .missing, .blank, .idMismatch, .rejected, .failed,
             .spare, .notParticipating, .rebuildingPaused, .unknown:
            return false
        }
    }

    /// Member is gone or rejected and holds no usable copy in the array.
    var lostCopy: Bool {
        switch self {
        case .missing, .idMismatch, .rejected, .failed:
            return true
        case .online, .rebuilding, .empty, .blank, .predictiveFailure, .spare,
             .notParticipating, .verifying, .migrating, .rebuildingPaused,
             .verifyingPaused, .unknown:
            return false
        }
    }

    /// Bay is currently receiving a RAID 1 rebuild copy (running or paused).
    var receivingCopy: Bool {
        switch self {
        case .rebuilding, .rebuildingPaused:
            return true
        case .online, .empty, .missing, .blank, .idMismatch, .rejected, .predictiveFailure,
             .failed, .spare, .notParticipating, .verifying, .migrating, .verifyingPaused,
             .unknown:
            return false
        }
    }

    /// Drive set aside by the controller that won't start an automatic rebuild on its own.
    var needsManualRebuild: Bool {
        switch self {
        case .blank, .spare, .notParticipating:
            return true
        case .online, .rebuilding, .empty, .missing, .idMismatch, .rejected,
             .predictiveFailure, .failed, .verifying, .migrating, .rebuildingPaused,
             .verifyingPaused, .unknown:
            return false
        }
    }

    /// Unused drive that a manual RAID 1 rebuild can copy onto.
    var rebuildTarget: Bool {
        switch self {
        case .blank, .idMismatch, .rejected, .spare, .notParticipating:
            return true
        case .online, .rebuilding, .empty, .missing, .predictiveFailure, .failed,
             .verifying, .migrating, .rebuildingPaused, .verifyingPaused, .unknown:
            return false
        }
    }

    /// Set-aside state a previously-active drive takes after a controller-initiated member swap.
    var memberSwapCandidate: Bool {
        switch self {
        case .blank, .rejected, .notParticipating:
            return true
        case .online, .rebuilding, .empty, .missing, .idMismatch, .predictiveFailure,
             .failed, .spare, .verifying, .migrating, .rebuildingPaused, .verifyingPaused,
             .unknown:
            return false
        }
    }

    /// Counted as online in the overview summary: holdsCopy plus Spare.
    var countsAsOnline: Bool {
        switch self {
        case .online, .predictiveFailure, .spare, .verifying, .migrating, .verifyingPaused:
            return true
        case .rebuilding, .empty, .missing, .blank, .idMismatch, .rejected, .failed,
             .notParticipating, .rebuildingPaused, .unknown:
            return false
        }
    }

    /// Whether a disk in this state can be reconfigured into `mode` (matches the original app).
    func modeChangeAllowed(for mode: TargetMode) -> Bool {
        switch self {
        case .online, .rebuilding, .blank:
            return true
        case .spare:
            return mode != .individual
        case .empty, .missing, .idMismatch, .rejected, .predictiveFailure, .failed,
             .notParticipating, .verifying, .migrating, .rebuildingPaused, .verifyingPaused,
             .unknown:
            return false
        }
    }

    /// Severity when a bay transitions into this state in the event log.
    var eventSeverity: EventSeverity {
        switch self {
        case .online, .spare:
            return .info
        case .missing, .idMismatch, .rejected, .predictiveFailure, .failed:
            return .critical
        case .rebuilding, .empty, .blank, .notParticipating, .verifying, .migrating,
             .rebuildingPaused, .verifyingPaused, .unknown:
            return .warning
        }
    }

    /// Badge and status-label tone in the GUI (green / orange / red).
    var tone: Tone {
        switch self {
        case .online, .spare:
            return .ok
        case .rebuilding, .blank, .rejected, .predictiveFailure, .notParticipating,
             .verifying, .migrating, .rebuildingPaused, .verifyingPaused:
            return .warning
        case .empty, .missing, .idMismatch, .failed, .unknown:
            return .problem
        }
    }
}

func volumeStatusText(_ s: UInt8) -> String { VolumeState(raw: s).text }
func diskStatusText(_ s: UInt8) -> String { DiskState(raw: s).text }
func diskStatusDisplay(_ s: UInt8) -> String { DiskState(raw: s).displayText }
func diskStatusExplanation(_ s: UInt8, degradedRAID1: Bool) -> String? {
    DiskState(raw: s).explanation(degradedRAID1: degradedRAID1)
}

func vhddReasonText(_ r: UInt8) -> String {
    switch r {
    case 0x00: return "No ATA Disk connected"
    case 0x10: return "RAID 0 Offline"
    case 0x11: return "Normal crashed"
    case 0x12: return "RAID 1 disk mismatched"
    case 0x13: return "RAID 1 missing"
    case 0x14: return "SideWinder disk mismatched"
    case 0x15: return "Rejected"
    case 0x20: return "RAID type mismatched"
    case 0x30: return "Force VHDD"
    default: return "Unknown (\(hex(r)))"
    }
}

func hex(_ v: UInt8) -> String { String(format: "0x%02X", v) }

// MARK: - CRC-32 (zlib)

let crcTable: [UInt32] = (0..<256).map { i -> UInt32 in
    var c = UInt32(i)
    for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
    return c
}

func crc32(_ bytes: [UInt8]) -> UInt32 {
    var c: UInt32 = 0xFFFF_FFFF
    for b in bytes { c = (c >> 8) ^ crcTable[Int((c ^ UInt32(b)) & 0xFF)] }
    return ~c
}

// MARK: - Packet encoding

struct Command {
    enum RetryPolicy: Equatable {
        case upTo(Int)
        case once

        var maxAttempts: Int {
            switch self {
            case .upTo(let n): return max(1, n)
            case .once: return 1
            }
        }
    }

    let control: [UInt8]      // flags, class, cascade, port
    let command: [UInt8]      // opcode, 0xCF, p1, p2
    let data: [UInt8]?        // 128 bytes for long packets
    let replyLength: Int
    let timeout: TimeInterval
    let retry: RetryPolicy

    private init(control: [UInt8], command: [UInt8], data: [UInt8]? = nil,
                 replyLength: Int = 0, timeout: TimeInterval = 3, retry: RetryPolicy = .upTo(3)) {
        self.control = control
        self.command = command
        self.data = data
        self.replyLength = replyLength
        self.timeout = timeout
        self.retry = retry
    }

    static let identify = Command(control: [0x00, 0x04, 0xEF, 0xFF], command: [0x10, 0xCF, 0xDF, 0xEF], timeout: 1.5)
    static let capabilities = Command(control: [0x00, 0x04, 0x00, 0x00], command: [0x11, 0xCF, 0xDF, 0xEF], replyLength: 0x48)
    static let raidStatus = Command(control: [0x00, 0x04, 0x00, 0x00], command: [0x15, 0xCF, 0xDF, 0xEF], replyLength: 0xA4)
    static let diskStatus = Command(control: [0x00, 0x04, 0x00, 0x00], command: [0x17, 0xCF, 0xDF, 0xEF], replyLength: 0x180)
    /// Read 128 bytes of the controller's SPI flash (IFCmdReadFlashRom, opcode 0x20, query
    /// class). `address` must be 128-byte aligned and below 8 MB; it travels as address >> 7.
    /// The flash erase (0x23) and write (0x25) commands are deliberately not implemented.
    static func readFlash(address: UInt32, select: UInt8 = 0) -> Command {
        precondition(address % 128 == 0 && address < 0x80_0000)
        let block = UInt16(address >> 7)
        return Command(control: [0x00, 0x04, 0xEF, 0xFF], command: [0x20, select, UInt8(block >> 8), UInt8(block & 0xFF)],
                       replyLength: 0x80, timeout: 2)
    }
    /// Read one byte of controller RAM (GetRegister, opcode 0x50; the old app used it for the
    /// firmware version). Only RAM below 0xE000 is allowed: the hardware registers from 0xE000 up
    /// can have side effects when read. The write variant (0x51) is deliberately not implemented.
    static func getRegister(address: UInt16) -> Command {
        precondition(address < ramLimit, "GetRegister is limited to controller RAM below 0xE000")
        return Command(control: [0x00, 0x04, 0x00, 0x00], command: [0x50, 0xCF, UInt8(address >> 8), UInt8(address & 0xFF)],
                       replyLength: 1, timeout: 1.5)
    }
    static func modeChange(payload: [UInt8]) -> Command {
        precondition(payload.count == 128)
        return Command(control: [0x01, 0x05, 0x00, 0x00], command: [0xB0, 0xCF, 0x13, 0x88],
                       data: payload, timeout: 8, retry: .once)
    }

    /// The in-memory packet the CRC is computed over.
    var crcInput: [UInt8] {
        [0x43, 0x00, 0x71, 0x00, 0xA7, 0x00, 0xDF, 0x00] + control + command + (data ?? [])
    }

    var crcBytes: [UInt8] {
        let c = crc32(crcInput)
        return [UInt8(c >> 24), UInt8((c >> 16) & 0xFF), UInt8((c >> 8) & 0xFF), UInt8(c & 0xFF)]
    }

    /// Sector numbers to read, in order (before the separator rule is applied).
    var lbas: [UInt32] {
        var out: [UInt32] = [0x43, 0x71, 0xA7, 0xDF]
        out += control.map { UInt32($0) | 0x100 }
        out += command.map { UInt32($0) | 0x200 }
        if let d = data { out += d.map { UInt32($0) | 0x300 } }
        out += crcBytes.map { UInt32($0) | 0x400 }
        return out
    }

    /// The exact read sequence including 0x5FFF separators (SendPhysicalLBA).
    var wireSequence: [UInt32] {
        var out: [UInt32] = []
        var prev: UInt32 = 0
        for l in lbas {
            if l == prev { out.append(separatorLBA) }
            out.append(l)
            prev = l
        }
        return out
    }
}

let separatorLBA: UInt32 = 0x5FFF
let ackLBA: UInt32 = 0x11
let sectorSize = 512

/// A failed read of one sector. Callers decide by `code` (the errno, 0 for a short read), not
/// by the message.
struct SectorReadError: Error, CustomStringConvertible {
    let lba: UInt32
    let code: Int32
    var description: String {
        "read of sector \(String(format: "0x%X", lba)) failed: \(code != 0 ? String(cString: strerror(code)) : "short read")"
    }
    /// The disk is gone ("Device not configured"), as when the controller resets the array.
    var diskGone: Bool { code == ENXIO }
}

/// A raw disk node that couldn't be opened. `code` is the errno.
struct DeviceOpenError: Error, CustomStringConvertible {
    let path: String
    let code: Int32
    var description: String {
        var msg = "cannot open \(path): \(String(cString: strerror(code)))"
        if code == EACCES { msg += " (run with sudo)" }
        if code == EPERM { msg += " (macOS needs Full Disk Access for the app running this)" }
        return msg
    }
    /// macOS refused for lack of Full Disk Access, though the permissions allow reading.
    var needsFullDiskAccess: Bool { code == EPERM }
}

// MARK: - Device I/O

final class Device {
    let path: String
    let fd: Int32
    let buf: UnsafeMutableRawPointer
    var verbose = false
    /// When set, reads go to the simulated controller instead of a disk.
    let simulator: ControllerSimulator?

    /// A device backed by the simulated controller (tests, previews, `--simulate`).
    init(simulator: ControllerSimulator) {
        path = "simulator"
        fd = -1
        self.simulator = simulator
        var p: UnsafeMutableRawPointer?
        posix_memalign(&p, 4096, 4096)
        buf = p!   // test-only init: nothing to throw to if the allocation fails
    }

    init(path: String) throws {
        self.path = path
        simulator = nil
        fd = open(path, O_RDONLY)
        if fd < 0 { throw DeviceOpenError(path: path, code: errno) }
        var p: UnsafeMutableRawPointer?
        guard posix_memalign(&p, 4096, 4096) == 0, let aligned = p else {
            close(fd)
            throw ToolError("out of memory")
        }
        buf = aligned
        // Raw devices need block-aligned I/O. The protocol uses 512-byte sectors.
        var bs: UInt32 = 0
        let DKIOCGETBLOCKSIZE: UInt = 0x4004_6418
        if ioctl(fd, DKIOCGETBLOCKSIZE, &bs) == 0, bs != 0, bs != UInt32(sectorSize) {
            // No close or free here: every property is set, so deinit runs and does both.
            throw ToolError("\(path) uses \(bs)-byte blocks; this protocol needs 512-byte sectors")
        }
    }

    deinit { if fd >= 0 { close(fd) }; free(buf) }

    func readSector(_ lba: UInt32) throws {
        if let sim = simulator {
            // The simulated disk gone mid-handshake reports what a pread on the detached
            // node reports: ENXIO, "Device not configured".
            if sim.detached { throw SectorReadError(lba: lba, code: ENXIO) }
            sim.read(lba).withUnsafeBytes { buf.copyMemory(from: $0.baseAddress!, byteCount: sectorSize) }
            return
        }
        let n = pread(fd, buf, sectorSize, off_t(lba) * off_t(sectorSize))
        if n != sectorSize { throw SectorReadError(lba: lba, code: n < 0 ? errno : 0) }
    }

    var sector: [UInt8] { Array(UnsafeRawBufferPointer(start: buf, count: sectorSize)) }

    func send(_ cmd: Command) throws {
        if verbose {
            print("  -> " + cmd.wireSequence.map { String(format: "%X", $0) }.joined(separator: " "))
        }
        for l in cmd.wireSequence { try readSector(l) }
    }

    /// Poll the ack sector until it carries both signatures (GetAckData).
    static let sigA = Array("__ASMEDIA2109A__".utf8), sigB = Array("_PORTMULTIPLIER_".utf8)

    func hasSignature(_ s: [UInt8]) -> Bool {
        Array(s[0..<16]) == Device.sigA && Array(s[0x1F0..<0x200]) == Device.sigB
    }

    /// Poll the ack sector (GetAckData). The controller keeps a single result sector whose
    /// signature stays valid between commands, so a read right after sending can still return
    /// the previous command's reply (seen on real hardware). Wait for the sector to differ from
    /// `baseline`; if it never changes within `unchangedGrace`, the new reply is identical.
    ///
    /// Bytes 0x40-0x4F of the result sector echo the packet that produced it (header, control,
    /// command), confirmed on hardware. A sector echoing a different command is ignored.
    /// An all-zero echo is accepted in case some firmware doesn't fill it in.
    func readAck(timeout: TimeInterval, echo: [UInt8], baseline: [UInt8]?, unchangedGrace: TimeInterval) throws -> (ack: Ack, sector: [UInt8]) {
        let start = Date()
        let deadline = start.addingTimeInterval(timeout)
        var lastMatching: [UInt8]?
        repeat {
            try readSector(ackLBA)
            let s = sector
            let echoed = Array(s[0x40..<0x50])
            if hasSignature(s) && (echoed == echo || echoed.allSatisfy { $0 == 0 }) {
                lastMatching = s
                if s != baseline || Date().timeIntervalSince(start) >= unchangedGrace {
                    return (Ack(raw: s[0x30]), s)
                }
            }
            usleep(2000)
        } while Date() < deadline
        // Matching sector present but unchanged for the whole timeout: accept it as the reply.
        if let s = lastMatching { return (Ack(raw: s[0x30]), s) }
        return (.timeout, sector)
    }

    /// Last ack sector per opcode, for diagnostics.
    var lastAcks: [UInt8: [UInt8]] = [:]

    /// The opcode whose whole packet reached the controller in the latest attempt of `execute`,
    /// or nil while that attempt hasn't finished sending. So when `execute` throws, a non-nil
    /// value means the error came from reading the reply to a command that was delivered.
    private(set) var sentOpcode: UInt8?
    /// Self-test shortens the ack wait. Nil uses the command's own timeout.
    var ackTimeout: TimeInterval?

    /// Send a command and wait for a final ack, following the command's retry policy (up to 3
    /// attempts for queries, once for ModeChange). Stops early on a timeout.
    /// One command at a time per process: interleaved packets from two threads would corrupt
    /// each other (the controller decodes one read sequence).
    static let ioLock = NSLock()

    func execute(_ cmd: Command) throws -> CommandResult {
        Device.ioLock.lock()
        defer { Device.ioLock.unlock() }
        let echo = Array(cmd.crcInput.prefix(16))
        var last: Ack = .refused(0xFF)
        let grace: TimeInterval = cmd.replyLength > 0 ? 1.0 : 0.3
        let limit = ackTimeout ?? cmd.timeout
        for _ in 0..<cmd.retry.maxAttempts {
            // Per attempt: an earlier attempt the controller refused says nothing about whether
            // this one reached it. A read failing before this attempt's packet is fully sent
            // must not look like a delivered command (see performModeChange).
            sentOpcode = nil
            try readSector(ackLBA)
            let baseline = sector
            try send(cmd)
            sentOpcode = cmd.command[0]
            var (ack, sec) = try readAck(timeout: limit, echo: echo, baseline: baseline, unchangedGrace: grace)
            // "In process": keep reading the ack sector until it settles.
            let settle = Date().addingTimeInterval(limit)
            while ack == .inProcess && Date() < settle {
                usleep(50_000)
                (ack, sec) = try readAck(timeout: limit, echo: echo, baseline: sec, unchangedGrace: 0)
            }
            lastAcks[cmd.command[0]] = sec
            if verbose { print("  <- status \(ack)\(sec == baseline ? " (sector unchanged)" : "")") }
            last = ack
            if ack.isSuccess(replyLength: cmd.replyLength) {
                let reply = cmd.replyLength > 0 ? Array(sec[0x50..<(0x50 + cmd.replyLength)]) : []
                return CommandResult(ack: ack, reply: reply, ok: true)
            }
            if ack == .timeout { break }
        }
        return CommandResult(ack: last, reply: [], ok: false)
    }
}

// MARK: - Reply parsing

extension Array where Element == UInt8 {
    func u16be(_ o: Int) -> UInt16 { UInt16(self[o]) << 8 | UInt16(self[o + 1]) }
    func u64be(_ o: Int) -> UInt64 { (0..<8).reduce(0) { $0 << 8 | UInt64(self[o + $1]) } }
    func u64le(_ o: Int) -> UInt64 { (0..<8).reversed().reduce(0) { $0 << 8 | UInt64(self[o + $1]) } }
    func cString(_ o: Int, _ n: Int) -> String {
        let bytes = self[o..<(o + n)].prefix { $0 != 0 }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }
    /// ATA IDENTIFY strings store each 16-bit word byte-swapped.
    func ataString(_ o: Int, _ n: Int) -> String {
        var out = [UInt8]()
        var i = o
        while i + 1 < o + n { out.append(self[i + 1]); out.append(self[i]); i += 2 }
        return String(decoding: out.prefix { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }
}

struct Capabilities {
    let raw: [UInt8]
    var chipID: UInt8 { raw[0] }
    // Little-endian, unlike the version and block counts: real units report 21 1B = 0x1B21 (ASMedia).
    var vendorID: UInt16 { UInt16(raw[2]) | UInt16(raw[3]) << 8 }
    var deviceID: UInt16 { UInt16(raw[4]) | UInt16(raw[5]) << 8 }
    /// The original app formats with %012llx and keeps the first 12 characters.
    var firmware: String { String(String(format: "%012llx", raw.u64be(8)).prefix(12)) }
    var serial: UInt64 { raw.u64be(16) }
    var currentImage: UInt8 { raw[28] }
    var dualImage: UInt8 { raw[29] }
    var currentMode: UInt8 { raw[36] }
    var swModeChange: UInt8 { raw[37] }
    var modeSupported: UInt16 { raw.u16be(38) }
    var raidSetName: String { raw.cString(49, 15) }
    var uniqueID: String { String(format: "%016llx", raw.u64le(64)) }
}

struct Volume {
    let raw: [UInt8]
    var status: UInt8 { raw[0] }
    var state: VolumeState { VolumeState(raw: status) }
    var mode: UInt8 { raw[1] }
    var stripeSize: UInt8 { raw[2] }
    var bytesPerBlock: UInt16 { raw.u16be(6) }
    var totalBlocks: UInt64 { raw.u64be(8) }
    /// Rebuild position in the generic ASMedia layout. This firmware leaves it zero.
    var tagLBA: UInt64 { raw.u64be(32) }
}

struct RaidStatus {
    let raw: [UInt8]
    var mode: UInt8 { raw[0] }
    var disks: UInt8 { raw[1] }
    var volumeCount: UInt8 { raw[2] }
    var vhddReason: UInt8 { raw[3] }
    func volume(_ i: Int) -> Volume { Volume(raw: Array(raw[(4 + i * 40)..<(4 + (i + 1) * 40)])) }
}

struct Port {
    let index: Int
    let raw: [UInt8]
    var status: UInt8 { raw[0] }
    var state: DiskState { DiskState(raw: status) }
    var order: UInt8 { raw[1] }
    var model: String { raw.ataString(4, 40) }
    var serial: String { raw.ataString(44, 20) }
    var bytesPerBlock: UInt16 { raw.u16be(66) }
    var totalBlocks: UInt64 { raw.u64be(68) }
    var capacityBytes: Double { Double(bytesPerBlock) * Double(totalBlocks) }
}

struct DiskStatus {
    let raw: [UInt8]
    var mode: UInt8 { raw[0] }
    var ports: UInt8 { raw[1] }
    var disks: UInt8 { raw[2] }
    var allPorts: [Port] { (0..<5).map { Port(index: $0, raw: Array(raw[(4 + $0 * 76)..<(4 + ($0 + 1) * 76)])) } }
    /// Slots the controller says exist. Slots beyond that come back zero-filled.
    var validPorts: [Port] {
        let n = (1...5).contains(Int(ports)) ? Int(ports) : 5
        return Array(allPorts.prefix(n))
    }
    /// Bays with a disk in them: skips Empty (2) and zero-filled slots that decode as "Online".
    var presentPorts: [Port] {
        validPorts.filter { p in p.state != .empty && !(p.state == .online && p.totalBlocks == 0 && p.model.isEmpty) }
    }
}

/// "717.8 GB", "4 TB": decimal units as Finder shows them, in the Mac's language and region.
func formatBytes(_ b: Double) -> String {
    // Clamped first: Int64(_:) traps on NaN, infinity or anything past Int64.max.
    let clamped = b.isFinite ? min(max(0, b), Double(Int64.max / 2)) : 0
    return Int64(clamped).formatted(.byteCount(style: .file))
}

// MARK: - Disk discovery

struct Candidate {
    let bsdName: String
    let mediaName: String
    let model: String
    let proto: String
    let isInternal: Bool
    let size: UInt64
    var rawPath: String { "/dev/r" + bsdName }
}

func wholeDisks() -> [Candidate] {
    guard let session = DASessionCreate(kCFAllocatorDefault) else { return [] }
    let matching = IOServiceMatching("IOMedia") as NSMutableDictionary
    matching["Whole"] = true
    var iter: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) == KERN_SUCCESS else { return [] }
    defer { IOObjectRelease(iter) }
    var out: [Candidate] = []
    while case let svc = IOIteratorNext(iter), svc != 0 {
        defer { IOObjectRelease(svc) }
        guard let bsd = IORegistryEntryCreateCFProperty(svc, "BSD Name" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String,
            let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsd),
            let desc = DADiskCopyDescription(disk) as? [String: Any] else { continue }
        out.append(Candidate(
            bsdName: bsd,
            mediaName: desc[kDADiskDescriptionMediaNameKey as String] as? String ?? "",
            model: (desc[kDADiskDescriptionDeviceModelKey as String] as? String ?? "").trimmingCharacters(in: .whitespaces),
            proto: desc[kDADiskDescriptionDeviceProtocolKey as String] as? String ?? "",
            isInternal: desc[kDADiskDescriptionDeviceInternalKey as String] as? Bool ?? true,
            size: (desc[kDADiskDescriptionMediaSizeKey as String] as? NSNumber)?.uint64Value ?? 0))
    }
    return out.sorted { $0.bsdName.localizedStandardCompare($1.bsdName) == .orderedAscending }
}

struct Found {
    let candidate: Candidate
    let caps: Capabilities?
}

/// Probe external SATA whole disks (the G-RAID shows up as AHCI/SATA over Thunderbolt).
/// Probing only reads sectors; on a non-G-RAID disk the ack signature simply never appears.
func discover(anyProtocol: Bool, verbose: Bool, skipping: Set<String> = []) -> [Found] {
    var found: [Found] = []
    for c in candidateDisks(anyProtocol: anyProtocol) where !skipping.contains(c.bsdName) {
        guard let dev = try? Device(path: c.rawPath) else { continue }
        dev.verbose = verbose
        guard let id = try? dev.execute(.identify), id.ok else { continue }
        let caps = (try? dev.execute(.capabilities)).flatMap { $0.ok ? Capabilities(raw: $0.reply) : nil }
        found.append(Found(candidate: c, caps: caps))
    }
    return found
}

func fetchAll(_ dev: Device) throws -> (Capabilities, RaidStatus, DiskStatus) {
    let r1 = try dev.execute(.capabilities)
    guard r1.ok else { throw ToolError("GetCapabilities failed: \(r1.ack)") }
    let r2 = try dev.execute(.raidStatus)
    guard r2.ok else { throw ToolError("GetRAIDStatus failed: \(r2.ack)") }
    let r3 = try dev.execute(.diskStatus)
    guard r3.ok else { throw ToolError("GetDiskStatus failed: \(r3.ack)") }
    return (Capabilities(raw: r1.reply), RaidStatus(raw: r2.reply), DiskStatus(raw: r3.reply))
}

// MARK: - Mode change (shared by CLI and app)

enum TargetMode: UInt8, CaseIterable, Identifiable {
    case individual = 0, raid0 = 1, raid1 = 2
    var id: UInt8 { rawValue }
    /// What the mode is for, in plain words. Shown as the mode's name.
    var name: String {
        switch self {
        case .individual: return "Individual"
        case .raid0: return "Performance"
        case .raid1: return "Protected"
        }
    }
    /// The technical term, shown as a chip beside the name.
    var chip: String {
        switch self {
        case .individual: return "JBOD"
        case .raid0: return "RAID 0"
        case .raid1: return "RAID 1"
        }
    }
    /// For running text: "Performance (RAID 0)".
    var label: String { "\(name) (\(chip))" }
    var detail: String {
        switch self {
        case .individual: return "Each disk appears as its own volume."
        case .raid0: return "Performance: both disks striped into one volume. No protection."
        case .raid1: return "Protected: both disks mirrored. Half the total capacity."
        }
    }
}

/// Expected usable space for a mode with these disk sizes, and how much of the disks would go
/// unused. An estimate: the controller decides the real size (the ModeChange command carries no
/// sizes). Striping and mirroring can only use as much of each disk as the smallest one holds.
/// The volume size the controller creates, in blocks, from each member's block count. This is
/// the firmware's own formula (COMPUTE_ARRAY_SIZE 0x9FBE, see FIRMWARE.md "Capacity"), which
/// reproduces the real unit's RAID 0 size exactly. It reserves 0x10000 blocks (32 MiB) on each
/// member and, for RAID 0 and RAID 1, rounds down to a 32 MiB boundary. Mismatched members are
/// sized by the smallest one. Assumes the flash config's ALIGN flag is clear, as on the units seen.
func arrayBlocks(_ mode: TargetMode, members: [UInt64]) -> UInt64 {
    let reserve: UInt64 = 0x10000, mask: UInt64 = ~0xFFFF
    guard let smallest = members.min() else { return 0 }
    switch mode {
    case .individual: return members.reduce(0, +)
    case .raid0, .raid1:
        guard smallest > reserve else { return 0 }
        let member = smallest - reserve
        return (mode == .raid0 ? member * UInt64(members.count) : member) & mask
    }
}

/// What a mode would give with these disks, in bytes, and how much of the larger disks it leaves
/// unused (RAID 0 and RAID 1 only use as much of each disk as the smallest one has).
func modeCapacity(_ mode: TargetMode, members: [UInt64], bytesPerBlock: UInt64 = 512) -> (usable: Double, unused: Double) {
    guard let smallest = members.min() else { return (0, 0) }
    let usable = Double(arrayBlocks(mode, members: members) * bytesPerBlock)
    let unused = mode == .individual ? 0 : Double((members.reduce(0, +) - smallest * UInt64(members.count)) * bytesPerBlock)
    return (usable, unused)
}

/// What to call each connected unit: its array name (chosen in Change RAID Mode and stored on the
/// unit), or the product name in Individual mode, which has none. When two units would share a
/// name, each gets the last four digits of its unique ID, which never change (unlike disk numbers).
func unitNames(_ units: [(id: String, arrayName: String, product: String)]) -> [String: String] {
    func base(_ u: (id: String, arrayName: String, product: String)) -> String {
        let n = u.arrayName.trimmingCharacters(in: .whitespaces)
        return n.isEmpty ? u.product : n
    }
    var out: [String: String] = [:]
    for group in Dictionary(grouping: units, by: { base($0).lowercased() }).values {
        guard group.count > 1 else { out[group[0].id] = base(group[0]); continue }
        // Four digits, or more if those happen to match.
        let length = (4...16).first { k in Set(group.map { $0.id.suffix(k) }).count == group.count } ?? 16
        for u in group { out[u.id] = "\(base(u)) (\(u.id.suffix(length).uppercased()))" }
    }
    return out
}

/// Where replacing a RAID 1 drive stands, read from what the controller reports. The controller
/// starts the copy by itself as soon as a drive goes into the empty bay of a degraded RAID 1,
/// even a drive that isn't a member (FIRMWARE.md "Rebuild"), so the app only guides and watches.
enum ReplaceStep: Equatable {
    case remove(bay: Int)     // a failed drive is still in the bay
    case insert(bay: Int)     // the bay is empty, or its drive stopped answering
    case checking(bay: Int)   // a returning drive, being checked (Rejected, ~15 s)
    case waiting(bay: Int)    // a new drive is in; the copy should start by itself
    case needsRebuild(bay: Int) // a drive the G-RAID set aside (Blank): only a manual rebuild copies onto it
    case copying(bay: Int?)
    case paused(bay: Int?)
    case failed(bay: Int?)

    var bay: Int? {
        switch self {
        case .remove(let b), .insert(let b), .checking(let b), .waiting(let b), .needsRebuild(let b): return b
        case .copying(let b), .paused(let b), .failed(let b): return b
        }
    }
}

/// `volume` is the effective status; `bays` holds each bay's disk state, nil when empty.
/// Nil when nothing needs replacing, or when no copy survives (Broken: a rebuild can't help).
func computeReplaceStep(mode: UInt8, volume: VolumeState, bays: [DiskState?]) -> ReplaceStep? {
    guard mode == 2 else { return nil }
    let receiving = bays.firstIndex { $0?.receivingCopy == true }
    switch volume {
    case .rebuilding: return .copying(bay: receiving)
    case .rebuildingPaused: return .paused(bay: receiving)
    case .rebuildFailed: return .failed(bay: receiving)
    default: break
    }
    if let b = receiving { return bays[b] == .rebuildingPaused ? .paused(bay: b) : .copying(bay: b) }
    guard volume == .degraded else { return nil }
    if let b = bays.firstIndex(where: { $0 == .failed }) { return .remove(bay: b) }
    if let b = bays.firstIndex(where: { $0 == nil || $0 == .missing }) { return .insert(bay: b) }
    if let b = bays.firstIndex(where: { $0 == .rejected }) { return .checking(bay: b) }
    // A drive from elsewhere (ID Mismatch) starts the copy by itself (0x636A); a Blank, Spare or
    // non-participating drive doesn't, even when reinserted (seen on hardware 2026-11-08).
    if let b = bays.firstIndex(where: { $0 == .idMismatch }) { return .waiting(bay: b) }
    if let b = bays.firstIndex(where: { $0?.needsManualRebuild == true }) { return .needsRebuild(bay: b) }
    return nil
}

/// Parsed controller status for one unit: computes the effective volume state once so
/// guards, the replace guide, events and the UI all agree.
struct UnitStatus {
    let caps: Capabilities
    let raid: RaidStatus
    let disks: DiskStatus
    /// Corrected volume state. In RAID 1 the controller can keep saying Online while a member
    /// has lost its copy (Missing, Failed, ID Mismatch or Rejected); this reports Degraded when
    /// a full copy survives, or Broken when none does.
    let volume: VolumeState

    init(caps: Capabilities, raid: RaidStatus, disks: DiskStatus) {
        self.caps = caps
        self.raid = raid
        self.disks = disks
        self.volume = Self.effectiveVolume(mode: caps.currentMode,
                                           raw: raid.volume(0).state,
                                           ports: disks.presentPorts.map(\.state))
    }

    var mode: UInt8 { caps.currentMode }
    var rawVolume: VolumeState { raid.volume(0).state }

    /// Each of the two bays' disk state, nil when the bay is empty.
    var bays: [DiskState?] {
        let present = disks.presentPorts
        return (0..<2).map { i in present.first { $0.index == i }?.state }
    }

    /// Where replacing a RAID 1 drive stands, or nil when nothing needs replacing.
    var replaceStep: ReplaceStep? {
        computeReplaceStep(mode: mode, volume: volume, bays: bays)
    }

    static func effectiveVolume(mode: UInt8, raw: VolumeState, ports: [DiskState]) -> VolumeState {
        guard mode == 2, raw == .online, ports.contains(where: \.lostCopy) else { return raw }
        return ports.contains(where: \.holdsCopy) ? .degraded : .broken
    }
}

/// Which drive a RAID 1 is running on, by serial: the only Online member while it's degraded.
/// Nil when that isn't a single drive (both Online, rebuilding, or not RAID 1).
func soleActiveMember(mode: UInt8, volume: VolumeState, disks: DiskStatus) -> (bay: Int, serial: String)? {
    guard mode == 2, volume == .degraded else { return nil }
    let online = disks.presentPorts.filter { $0.state == .online }
    guard online.count == 1, let p = online.first, !p.serial.isEmpty else { return nil }
    return (p.index, p.serial)
}

func soleActiveMember(_ status: UnitStatus) -> (bay: Int, serial: String)? {
    soleActiveMember(mode: status.mode, volume: status.volume, disks: status.disks)
}

/// A swap: the array was running on one drive and is now running on another, without a rebuild
/// in between, while the earlier drive is still present but set aside. On 2026-11-08 the
/// controller did this by itself and the writes made in the meantime were lost.
func isMemberSwap(previousSerial: String?, now: (bay: Int, serial: String)?, disks: DiskStatus) -> Bool {
    guard let prev = previousSerial, let now, now.serial != prev else { return false }
    return disks.presentPorts.contains { $0.serial == prev && $0.state.memberSwapCandidate }
}

/// The smallest drive, in blocks, that can take a RAID 1 member's place: the controller reserves
/// 0x10000 blocks per member, and the volume is already rounded, so this many blocks is enough.
func replacementMinBlocks(volumeBlocks: UInt64) -> UInt64 { volumeBlocks + 0x10000 }

/// A rough rebuild time: the G-RAID manuals give about 2 hours per TB of the mirrored volume.
func rebuildEstimate(volumeBytes: Double) -> TimeInterval { volumeBytes / 1e12 * 2 * 3600 }

// MARK: - Drive labels
// Neutral by design: everything comes from what every drive reports (model text, serial,
// sector count). No tables of known models or vendors.

/// Splits an ATA model string that follows the "VENDOR MODEL" convention ("HGST HUS724040ALE640")
/// into its vendor word and the rest. Strings without a leading vendor word ("ST4000DM004-2CV104")
/// come back whole, with no vendor.
func splitDriveModel(_ model: String) -> (vendor: String?, model: String) {
    let t = model.trimmingCharacters(in: .whitespaces)
    guard let space = t.firstIndex(of: " ") else { return (nil, t) }
    let first = String(t[..<space])
    let rest = t[space...].trimmingCharacters(in: .whitespaces)
    guard !rest.isEmpty, (2...12).contains(first.count), first.allSatisfy(\.isLetter) else { return (nil, t) }
    return (first, rest)
}

/// A drive's size the way drives are sold: decimal units, "4 TB", "3.9 TB", "500 GB".
/// `tenths` keeps one decimal place below 10 so two slightly different drives read differently.
func driveSizeText(_ bytes: Double, tenths: Bool = false) -> String {
    guard bytes > 0 else { return "—" }
    let (v, unit) = bytes >= 1e12 ? (bytes / 1e12, "TB") : bytes >= 1e9 ? (bytes / 1e9, "GB") : (bytes / 1e6, "MB")
    if v >= 10 { return String(format: "%.0f %@", v.rounded(), unit) }
    var s = String(format: "%.1f", v)
    if !tenths && s.hasSuffix(".0") { s.removeLast(2) }
    return "\(s) \(unit)"
}

/// True when the disks differ by more than 1 % (same-model disks vary by a few sectors).
func disksMismatched(_ sizes: [Double]) -> Bool {
    guard let lo = sizes.min(), let hi = sizes.max(), lo > 0 else { return false }
    return (hi - lo) / lo > 0.01
}

/// Why a mode change or rebuild must not be sent to the controller that just answered, or nil.
/// Checked right before sending, by the CLI and the app alike: the firmware family must be one
/// whose ModeChange command is known, and, when the caller confirmed a particular enclosure
/// (`expectedID`), this must still be that one (disk numbers are reused after a reconnect).
func controllerProblem(caps: Capabilities, expectedID: String? = nil) -> String? {
    if let expectedID, caps.uniqueID != expectedID {
        return "This disk now belongs to a different G-RAID (ID \(caps.uniqueID), not \(expectedID)). Nothing was changed; check which G-RAID is selected and try again."
    }
    if !DeviceModel.identify(caps).canChangeMode {
        return "This G-RAID's firmware (\(caps.firmware)) isn't one this utility knows, so it only shows status. Nothing was changed."
    }
    return nil
}

/// The same preconditions the original app enforces. Returns nil when the change is allowed.
func modeChangeProblem(mode: TargetMode, name: String, disks: DiskStatus) -> String? {
    let present = disks.presentPorts
    if mode != .individual && present.count < 2 { return "RAID 0 and RAID 1 need two disks; found \(present.count)." }
    if present.isEmpty { return "No disks are installed." }
    if let bad = present.first(where: { !$0.state.modeChangeAllowed(for: mode) }) {
        let allowed = mode == .individual ? "Online, Rebuilding or Blank" : "Online, Rebuilding, Spare or Blank"
        return "Disk \(bad.index + 1) is \(bad.state.text). Only \(allowed) disks can be reconfigured."
    }
    // Individual mode has no array name (the original disables the field).
    guard mode != .individual else { return nil }
    if name.utf8.count > 15 || !name.allSatisfy({ $0.isASCII }) { return "The array name must be at most 15 ASCII characters." }
    if let bad = name.first(where: { forbiddenNameCharacters.contains($0) }) {
        return "The array name can't contain \(bad). Avoid these characters: \(String(forbiddenNameCharacters))"
    }
    return nil
}

/// Characters the original Configurator refuses in a RAID set name.
let forbiddenNameCharacters: [Character] = Array("!@#$%^&*(){}\"',")

/// The 128-byte block built by -[AppDelegate ModeChange_thread].
func modeChangePayload(mode: TargetMode, name: String, disks: DiskStatus) -> [UInt8] {
    var p = [UInt8](repeating: 0, count: 128)
    p[0x01] = disks.disks
    p[0x02] = 0x01
    p[0x08] = mode.rawValue
    p[0x09] = 0x80
    p[0x0A] = 0x80
    for i in 0x14..<0x1C { p[i] = 0xFF }
    p.replaceSubrange(0x1C...0x20, with: [0x00, 0x01, 0x02, 0x05, 0x05])
    for (i, b) in name.utf8.prefix(15).enumerated() { p[0x5C + i] = b }
    return p
}

/// Why a manual rebuild can't run, or nil. A rebuild copies the source bay (0 or 1) onto the
/// other bay of a degraded RAID 1. The source must be Online; the other bay must hold a disk the
/// controller isn't using (Blank, ID Mismatch, Rejected, Spare or Not Participating) that's big enough.
func rebuildProblem(_ status: UnitStatus, source: Int) -> String? {
    guard status.mode == 2 else { return "A rebuild only applies to Protected (RAID 1). This G-RAID is \(modeText(status.mode))." }
    guard status.volume == .degraded else { return "The array is \(status.volume.text), not Degraded, so there's nothing to rebuild." }
    guard source == 0 || source == 1 else { return "The source must be Bay 1 or Bay 2." }
    let present = status.disks.presentPorts
    guard let src = present.first(where: { $0.index == source }) else { return "Bay \(source + 1) is empty; the source must hold the good copy." }
    guard src.state == .online else { return "Bay \(source + 1) is \(src.state.text). The source must be Online: it's the copy that's kept." }
    guard let dst = present.first(where: { $0.index == 1 - source }) else { return "Bay \(2 - source) is empty. Insert the drive to copy onto first." }
    guard dst.state.rebuildTarget else {
        return "Bay \(2 - source) is \(dst.state.text). Only a Blank, Rejected, ID Mismatch, Spare or Not Participating drive can be copied onto."
    }
    let need = replacementMinBlocks(volumeBlocks: status.raid.volume(0).totalBlocks)
    guard dst.totalBlocks >= need else {
        return "The drive in Bay \(2 - source) is too small: \(formatBytes(dst.capacityBytes)), and the copy needs \(formatBytes(Double(need) * Double(dst.bytesPerBlock)))."
    }
    return nil
}

func rebuildProblem(caps: Capabilities, raid: RaidStatus, disks: DiskStatus, source: Int) -> String? {
    rebuildProblem(UnitStatus(caps: caps, raid: raid, disks: disks), source: source)
}

/// The old app's Rebuild_thread: a normal ModeChange to RAID 1 with payload[0x0A] = 0x81 (the
/// rebuild flag, so the source member's data is kept) and the copy direction at 0x1C/0x1D
/// (FIRMWARE.md "Rebuild").
func rebuildPayload(source: Int, name: String, disks: DiskStatus) -> [UInt8] {
    var p = modeChangePayload(mode: .raid1, name: name, disks: disks)
    p[0x0A] = 0x81
    p[0x1C] = UInt8(source)
    p[0x1D] = UInt8(1 - source)
    return p
}

/// Controller RAM ends here; hardware registers start at 0xE000 (FIRMWARE.md).
let ramLimit: UInt16 = 0xE000

/// Read bytes of controller RAM one GetRegister at a time. Throws before sending anything if
/// any address is outside RAM.
func readRAM(dev: Device, addresses: [UInt16]) throws -> [UInt16: UInt8] {
    if let bad = addresses.first(where: { $0 >= ramLimit }) {
        throw ToolError(String(format: "0x%04X is a hardware register, not RAM; refusing to read it", bad))
    }
    var out: [UInt16: UInt8] = [:]
    for a in addresses {
        let res = try dev.execute(.getRegister(address: a))
        guard res.ok, let b = res.reply.first else {
            throw ToolError(String(format: "GetRegister 0x%04X failed: %@", a, "\(res.ack)"))
        }
        out[a] = b
    }
    return out
}

/// How far a RAID 1 rebuild has got, from controller RAM 0x04AC–0x04BB (FIRMWARE.md "Rebuild",
/// confirmed live 2026-11-08): position at 0x04AC and end at 0x04B4, each two big-endian dwords
/// with the low dword first. Only known for firmware 14… (G-RAID with Thunderbolt).
struct RebuildPosition: Equatable {
    let position: UInt64
    let end: UInt64
    var fraction: Double { end > 0 ? min(1, Double(position) / Double(end)) : 0 }
}

/// Read the position of the running (or paused) RAID 1 copy, or nil when this firmware's layout
/// isn't known, a read fails, or the bytes don't make sense. Read-only (GetRegister, RAM only).
///
/// Each byte costs a whole command (~150 ms on hardware) and the copy moves meanwhile, so reading
/// all 16 bytes until two passes agree never finishes. This reads bits 24-31 (0x04AC), bits 32-39
/// (0x04B3), bits 16-23 (0x04AD), then 0x04AC again. The position only grows, and never by the
/// 2 TB it takes 0x04AC to come round to the same value, so when both reads of 0x04AC match, no
/// carry reached it or 0x04B3 in between, and the three bytes belong to one moment: the one when
/// 0x04AD was read. When they differ, the newer 0x04AC starts the next try. The low 16 bits
/// aren't read, so the result is up to 65,535 sectors (32 MiB) behind.
func readRebuildPosition(dev: Device, caps: Capabilities, raid: RaidStatus) -> RebuildPosition? {
    guard DeviceModel.identify(caps) == .graidTB2 else { return nil }
    func byte(_ address: UInt16) throws -> UInt64 {
        guard let b = try readRAM(dev: dev, addresses: [address])[address] else { throw ToolError("no reply") }
        return UInt64(b)
    }
    do {
        var top = try byte(0x04AC)
        // 0x04AC changes every 8 GB, so one retry is normally enough.
        for _ in 0..<3 {
            let high = try byte(0x04B3), low = try byte(0x04AD), again = try byte(0x04AC)
            guard again == top else { top = again; continue }
            let position = high << 32 | top << 24 | low << 16
            guard let end = try rebuildEnd(dev: dev, volume: raid.volume(0), position: position) else { return nil }
            return RebuildPosition(position: position, end: end)
        }
    } catch {}
    return nil
}

/// Where the copy ends, in sectors. In both RAM dumps (FIRMWARE.md) this was exactly the volume
/// size, which the status reply already gives; the controller's own value (0x04B4-0x04BB, fixed
/// during a copy) is read only when that size can't be right. Nil from 2^40 sectors (562 TB) up:
/// the position's bytes above that (0x04B0-0x04B2) aren't read, so they must be known to be zero.
private func rebuildEnd(dev: Device, volume: Volume, position: UInt64) throws -> UInt64? {
    func plausible(_ end: UInt64) -> Bool { end > 0 && position <= end && end < 1 << 40 }
    if volume.bytesPerBlock == UInt16(sectorSize), plausible(volume.totalBlocks) { return volume.totalBlocks }
    let ram = try readRAM(dev: dev, addresses: Array(0x04B4...0x04BB))
    // Two big-endian dwords, the low one first.
    let order: [UInt16] = [0x04B8, 0x04B9, 0x04BA, 0x04BB, 0x04B4, 0x04B5, 0x04B6, 0x04B7]
    let end = order.reduce(UInt64(0)) { $0 << 8 | UInt64(ram[$1] ?? 0) }
    return plausible(end) ? end : nil
}

/// Time left from two readings of the position, or nil until the copy has visibly moved.
func rebuildTimeLeft(first: (date: Date, position: UInt64), now: (date: Date, position: UInt64), end: UInt64) -> TimeInterval? {
    let dt = now.date.timeIntervalSince(first.date), moved = Double(now.position) - Double(first.position)
    guard dt >= 60, moved > 0, now.position <= end else { return nil }
    return Double(end - now.position) / (moved / dt)
}

/// Copy speed in bytes per second between two readings of the rebuild position, smoothed with the
/// previous speed so one slow or fast interval doesn't jump the number. Nil until readings are at
/// least 5 seconds apart and the position has moved.
func rebuildSpeed(last: (date: Date, position: UInt64), now: (date: Date, position: UInt64), previous: Double?) -> Double? {
    let dt = now.date.timeIntervalSince(last.date)
    guard dt >= 5, now.position > last.position else { return previous }
    let instant = Double(now.position - last.position) * 512 / dt
    guard let previous else { return instant }
    return previous * 0.7 + instant * 0.3
}

/// "163 MB/s", in the Mac's language and region.
func speedText(_ bytesPerSecond: Double) -> String {
    Measurement(value: bytesPerSecond / 1e6, unit: UnitInformationStorage.megabytes)
        .formatted(.measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(0)))) + "/s"
}

/// The RAM bytes that decide RAID 1 membership and sync (FIRMWARE.md "Tracing the rollback").
struct RAMField { let name: String; let addresses: [UInt16] }
let raid1WatchFields: [RAMField] = [
    RAMField(name: "in_sync(04BF)", addresses: [0x04BF]),
    RAMField(name: "degraded_base(0629)", addresses: [0x0629]),
    RAMField(name: "members(060B)", addresses: [0x060B]),
    RAMField(name: "060C", addresses: [0x060C]),
    RAMField(name: "060D", addresses: [0x060D]),
    RAMField(name: "rebuild_mask(060A)", addresses: [0x060A]),
    RAMField(name: "member_count(0498)", addresses: [0x0498]),
    RAMField(name: "0499", addresses: [0x0499]),
    RAMField(name: "049A", addresses: [0x049A]),
    RAMField(name: "last_port_event(0A08)", addresses: [0x0A08]),
    RAMField(name: "level(04F0)", addresses: [0x04F0]),
    RAMField(name: "level(0B5D)", addresses: [0x0B5D]),
    RAMField(name: "flags(054D-0555)", addresses: Array(0x054D...0x0555)),
    RAMField(name: "rebuild_pos(04AC-04BB)", addresses: Array(0x04AC...0x04BB)),
    // Port records (0xC2 bytes each from 0x0000): bytes that differed between the Online and the
    // Blank port in the first dump (TESTING.md). +0x16 is the leading membership candidate.
    RAMField(name: "p0+16", addresses: [0x0016]), RAMField(name: "p1+16", addresses: [0x00D8]),
    RAMField(name: "p0+17", addresses: [0x0017]), RAMField(name: "p1+17", addresses: [0x00D9]),
    RAMField(name: "p0+4E", addresses: [0x004E]), RAMField(name: "p1+4E", addresses: [0x0110]),
    RAMField(name: "p0+56", addresses: [0x0056]), RAMField(name: "p1+56", addresses: [0x0118]),
    RAMField(name: "p0+A0", addresses: [0x00A0, 0x00A1]), RAMField(name: "p1+A0", addresses: [0x0162, 0x0163]),
]

/// One field's bytes as hex, e.g. "01" or "00 00 01 d1".
func ramFieldText(_ f: RAMField, _ values: [UInt16: UInt8]) -> String {
    f.addresses.map { values[$0].map { String(format: "%02x", $0) } ?? "??" }.joined(separator: " ")
}

func unmountDisk(_ bsd: String) throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
    p.arguments = ["unmountDisk", bsd]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try p.run()
    p.waitUntilExit()
    if p.terminationStatus != 0 { throw ToolError("Could not unmount \(bsd). Close any apps using it and try again.") }
}

enum ModeChangeOutcome { case accepted, noAck }

/// What to tell the user after a rebuild command. `.noAck` did not start a copy: the controller
/// never confirmed the command, so it must not be reported as "Rebuild started".
struct RebuildReport: Equatable {
    var started: Bool
    var title: String
    var detail: String
}

func rebuildReport(source: Int, outcome: ModeChangeOutcome) -> RebuildReport {
    switch outcome {
    case .accepted:
        return RebuildReport(started: true, title: "Rebuild started",
                             detail: "The G-RAID copies Bay \(source + 1) onto Bay \(2 - source). It reconnects in a few seconds, then copies by itself.")
    case .noAck:
        return RebuildReport(started: false, title: "No acknowledgement from the G-RAID",
                             detail: "The rebuild may not have started. Wait about 30 seconds, then check whether the copy is running.")
    }
}

/// Unmounts every disk on the controller, then sends ModeChange.
/// Running copies of the 2017 Configurator. It talks to the same control sectors, so two
/// programs at once could interleave commands. Matched by executable path (no AppKit needed).
func oldConfiguratorRunning() -> Bool {
    let n = proc_listallpids(nil, 0)
    guard n > 0 else { return false }
    var pids = [pid_t](repeating: 0, count: Int(n) + 32)
    let got = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    guard got > 0 else { return false }
    var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    for pid in pids.prefix(Int(got)) where pid > 0 {
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { continue }
        if String(cString: buf).hasSuffix("/Contents/MacOS/G-RAID with Thunderbolt Configurator") { return true }
    }
    return false
}

let oldConfiguratorText = "The old G-RAID with Thunderbolt Configurator is open. Quit it first: two programs sending commands to the G-RAID at once could mix them up."

/// Wake every disk node before a mode change, like the original's -[AppDelegate WakeUpDisk]:
/// an ATA IDENTIFY to each node so sleeping drives spin up first. Returns the nodes that answered.
@discardableResult
func wakeDisks(primary: Device, otherPaths: [String]) -> [String] {
    func wake(_ dev: Device) -> Bool {
        // One retry: a drive that was asleep may miss the first reply while it spins up.
        for attempt in 0..<2 {
            if let res = try? dev.execute(.identify), res.ok { return true }
            if attempt == 0 { Thread.sleep(forTimeInterval: 2) }
        }
        return false
    }
    var awake: [String] = []
    if wake(primary) { awake.append(primary.path) }
    for path in Set(otherPaths).subtracting([primary.path]).sorted() {
        if let dev = try? Device(path: path), wake(dev) { awake.append(path) }
    }
    return awake
}

/// What a ModeChange (0xB0) command asked the controller to do, passed explicitly so
/// `performModeChange` can verify an ambiguous outcome without sniffing the payload.
enum ModeChangeExpectation: Equatable {
    case modeChange(mode: TargetMode, name: String)
    case rebuild(targetBay: Int)

    func matches(caps: Capabilities, raid: RaidStatus, disks: DiskStatus) -> Bool {
        let status = UnitStatus(caps: caps, raid: raid, disks: disks)
        switch self {
        case .modeChange(let mode, let name):
            guard status.mode == mode.rawValue else { return false }
            // Individual mode has no array name on hardware.
            if mode == .individual { return true }
            let expected = String(decoding: name.utf8.prefix(15), as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
            return caps.raidSetName == expected
        case .rebuild(let targetBay):
            if status.volume == .rebuilding { return true }
            if let port = disks.presentPorts.first(where: { $0.index == targetBay }),
               port.state.receivingCopy { return true }
            return false
        }
    }

    func stateSummary(caps: Capabilities, raid: RaidStatus, disks: DiskStatus) -> String {
        let status = UnitStatus(caps: caps, raid: raid, disks: disks)
        switch self {
        case .modeChange:
            let name = caps.raidSetName.isEmpty ? "unnamed" : "“\(caps.raidSetName)”"
            return "\(modeText(status.mode)) (\(name))"
        case .rebuild(let targetBay):
            let bay = disks.presentPorts.first(where: { $0.index == targetBay }).map(\.state.text) ?? "Empty"
            return "\(modeText(status.mode)), \(status.volume.text), Bay \(targetBay + 1) \(bay)"
        }
    }

    var actionLabel: String {
        switch self {
        case .modeChange: return "Mode change"
        case .rebuild: return "Rebuild"
        }
    }
}

/// Re-read controller status after a non-success ModeChange reply. A real device whose fd went
/// away is reopened by path, but only trusted when it reports `expectedID`. Never resends.
private func verifyAfterModeChange(dev: Device, expectedID: String?, timeout: TimeInterval) -> (Capabilities, RaidStatus, DiskStatus)? {
    let deadline = Date().addingTimeInterval(timeout)
    var current: Device? = dev
    while true {
        if let d = current {
            do {
                return try fetchAll(d)
            } catch is SectorReadError where dev.simulator == nil {
                // A reset invalidates the old fd; drop it so we reopen by path.
                current = nil
            } catch {
            }
        }
        if current == nil, dev.simulator == nil, let expectedID, let reopened = try? Device(path: dev.path) {
            reopened.verbose = dev.verbose
            reopened.ackTimeout = dev.ackTimeout
            current = reopened
            do {
                let status = try fetchAll(reopened)
                // After a reset the path can belong to another disk: only trust the same G-RAID.
                if status.0.uniqueID == expectedID { return status }
                current = nil
            } catch is SectorReadError {
                current = nil
            } catch {
            }
        }
        if Date() >= deadline { return nil }
        usleep(100_000)
    }
}

func performModeChange(dev: Device, bsdNames: [String], payload: [UInt8],
                       expecting: ModeChangeExpectation, expectedID: String? = nil,
                       verifyTimeout: TimeInterval? = nil) throws -> ModeChangeOutcome {
    if oldConfiguratorRunning() { throw ToolError(oldConfiguratorText) }
    let awake = wakeDisks(primary: dev, otherPaths: bsdNames.map { "/dev/r\($0)" })
    guard awake.contains(dev.path) else { throw ToolError("The G-RAID didn't respond after waking its disks. Nothing was changed; try again in a minute.") }
    for d in Set(bsdNames).sorted() { try unmountDisk(d) }
    let failure: Ack
    do {
        let outcome = try dev.execute(.modeChange(payload: payload))
        if outcome.ok { return .accepted }
        failure = outcome.ack
    } catch {
        // The controller resets the array the moment it accepts a mode change or rebuild, so the
        // disk can disappear before the reply is read (confirmed on hardware). A read failing
        // after the whole packet was sent means the command was delivered. The same error before
        // that means nothing was started.
        guard dev.sentOpcode == 0xB0, (error as? SectorReadError)?.diskGone == true else { throw error }
        return .accepted
    }
    // Never resend 0xB0. Re-read the controller to decide whether the command took effect.
    let wait = verifyTimeout ?? (dev.ackTimeout.map { min($0, 2) } ?? 5)
    if let (caps, raid, disks) = verifyAfterModeChange(dev: dev, expectedID: expectedID, timeout: wait) {
        if expecting.matches(caps: caps, raid: raid, disks: disks) { return .accepted }
        // Only an explicit refusal proves nothing happened. After a timeout or a reply that never
        // settled, the controller may still apply the change, so don't call it failed.
        if case .refused = failure {
            let state = expecting.stateSummary(caps: caps, raid: raid, disks: disks)
            throw ToolError("\(expecting.actionLabel) failed (\(failure)); controller reports \(state).")
        }
    }
    return .noAck
}

// MARK: - Firmware dump (read-only)

func sha256Hex(_ bytes: [UInt8]) -> String { SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined() }

/// Size the original app reads for a full image: 0xF000 (single image) or 0x1F000 (dual).
let firmwareDumpDefaultSize: UInt32 = 0x1F000

/// Read `size` bytes of controller flash from address 0, 128 bytes per command, each block
/// retried up to 3 times. Only the read command is used.
func readFlash(dev: Device, size: UInt32, progress: ((UInt32) -> Void)? = nil) throws -> [UInt8] {
    precondition(size % 128 == 0)
    var out: [UInt8] = []
    out.reserveCapacity(Int(size))
    var addr: UInt32 = 0
    while addr < size {
        var block: [UInt8]?
        var lastAck: Ack = .invalid
        for _ in 0..<3 {
            let res = try dev.execute(.readFlash(address: addr))
            lastAck = res.ack
            if res.ok, res.reply.count == 128 { block = res.reply; break }
        }
        guard let b = block else {
            throw ToolError("Flash read failed at \(String(format: "0x%05X", addr)): \(lastAck)")
        }
        out += b
        addr += 128
        if addr % 0x1000 == 0 { progress?(addr) }
    }
    return out
}

// MARK: - Access for a non-root GUI

/// External whole disks that could be a G-RAID (AHCI/SATA over Thunderbolt).
func candidateDisks(anyProtocol: Bool = false) -> [Candidate] {
    let skip: Set<String> = ["Disk Image", "Virtual Interface", "USB"]
    return wholeDisks().filter { c in
        !c.isInternal && (anyProtocol ? !skip.contains(c.proto) : c.proto == "SATA")
    }
}

/// Run as root: identify G-RAID disks and make only their raw nodes readable by `uid`
/// (owner read-only, so no other account can read them and nobody can write through them).
/// devfs resets this when the disk reconnects.
func grantAccess(uid: uid_t, anyProtocol: Bool, skipping: Set<String> = []) -> [Found] {
    let found = discover(anyProtocol: anyProtocol, verbose: false, skipping: skipping)
    for f in found {
        chown(f.candidate.rawPath, uid, gid_t(5)) // group operator, as devfs creates it
        chmod(f.candidate.rawPath, 0o400)
    }
    return found
}

// MARK: - Thunderbolt presence

/// G-RAID enclosures on the Thunderbolt bus, by model name. They show up here as soon as the
/// cable is in, about 30 seconds before their disk appears.
func graidsOnThunderbolt() -> [String] {
    let match = IOServiceMatching("IOService") as NSMutableDictionary
    match[kIOPropertyMatchKey] = ["Device Vendor Name": "G-Technology"]
    var it: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &it) == KERN_SUCCESS else { return [] }
    defer { IOObjectRelease(it) }
    var names: [String] = []
    while case let s = IOIteratorNext(it), s != 0 {
        defer { IOObjectRelease(s) }
        guard let name = IORegistryEntryCreateCFProperty(s, "Device Model Name" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String, name.localizedCaseInsensitiveContains("G-RAID") else { continue }
        if !names.contains(name) { names.append(name) }
    }
    return names
}

// MARK: - Spin state (read latency)

/// Times reads of random sectors on the raw disk. A spun-down drive takes seconds to answer
/// the first read (it has to spin up); a spinning one answers in milliseconds. Random,
/// far-apart sectors keep the controller's cache from answering instead of the drives.
/// Holds the controller lock so it can't land in the middle of a command packet.
func measureReadLatency(path: String, samples: Int = 3) throws -> [Double] {
    Device.ioLock.lock()
    defer { Device.ioLock.unlock() }
    let fd = open(path, O_RDONLY)
    if fd < 0 {
        let e = errno
        throw ToolError("cannot open \(path): \(String(cString: strerror(e)))\(e == EPERM ? " (needs Full Disk Access)" : "")")
    }
    defer { close(fd) }
    var blocks: UInt64 = 0
    let DKIOCGETBLOCKCOUNT: UInt = 0x4008_6419
    guard ioctl(fd, DKIOCGETBLOCKCOUNT, &blocks) == 0, blocks > 2_000_000 else { throw ToolError("couldn't read the disk size") }
    let buf = UnsafeMutableRawPointer.allocate(byteCount: 4096, alignment: 4096)
    defer { buf.deallocate() }
    var times: [Double] = []
    for _ in 0..<samples {
        let lba = UInt64.random(in: 1_000_000..<(blocks - 16)) & ~UInt64(7)   // 4 KB aligned
        let t0 = DispatchTime.now().uptimeNanoseconds
        let n = pread(fd, buf, 4096, off_t(lba * 512))
        let dt = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
        if n != 4096 { throw ToolError("read failed: \(n < 0 ? String(cString: strerror(errno)) : "short read")") }
        times.append(dt)
    }
    return times
}

/// Plain-language reading of `measureReadLatency`. In RAID 0 each random read lands on one
/// drive, and each drive spins up separately, so several slow reads are normal (seen on
/// hardware: 13.6 s and 14.6 s, then 27 ms).
func describeSpinState(_ t: [Double]) -> String {
    func ms(_ s: Double) -> String { s >= 1 ? String(format: "%.1f s", s) : String(format: "%.0f ms", s * 1000) }
    guard !t.isEmpty else { return "No measurement." }
    let slow = t.filter { $0 > 2.0 }, fast = t.filter { $0 <= 0.3 }
    if !slow.isEmpty {
        let woke = slow.count > 1 ? "the drives woke one at a time (\(slow.map(ms).joined(separator: " and ")))"
                                  : "the first read took \(ms(slow[0])) while they spun up"
        let after = fast.isEmpty ? "" : ", then reads were back to \(fast.map(ms).joined(separator: ", "))"
        return "The drives were spun down: \(woke)\(after). This check woke them."
    }
    if let first = t.first, first > 0.3 {
        return "The drives were idle: the first read took \(ms(first)) (then \(t.dropFirst().map(ms).joined(separator: ", "))), slower than normal but too quick for a spin-up."
    }
    return "The drives are spinning: reads took \(t.map(ms).joined(separator: ", "))."
}

// MARK: - Disk activity (IORegistry counters; never touches the disk)

/// Read and write operation counts for a whole disk, from its `IOBlockStorageDriver`'s
/// Statistics. Reading them doesn't wake the drives. nil if the disk isn't found.
struct IOCounters: Equatable {
    let reads: UInt64
    let writes: UInt64
}

func ioCounters(bsd: String) -> IOCounters? {
    guard let match = IOBSDNameMatching(kIOMainPortDefault, 0, bsd) else { return nil }
    let media = IOServiceGetMatchingService(kIOMainPortDefault, match)
    guard media != 0 else { return nil }
    defer { IOObjectRelease(media) }
    var parent: io_registry_entry_t = 0
    guard IORegistryEntryGetParentEntry(media, kIOServicePlane, &parent) == KERN_SUCCESS else { return nil }
    defer { IOObjectRelease(parent) }
    guard let stats = IORegistryEntryCreateCFProperty(parent, "Statistics" as CFString, kCFAllocatorDefault, 0)?
        .takeRetainedValue() as? [String: Any] else { return nil }
    func n(_ k: String) -> UInt64 { (stats[k] as? NSNumber)?.uint64Value ?? 0 }
    return IOCounters(reads: n("Operations (Read)"), writes: n("Operations (Write)"))
}

/// Counters for several whole disks; nil if any can't be read (treat as "activity").
func ioCounters(bsdNames: [String]) -> [String: IOCounters]? {
    var out: [String: IOCounters] = [:]
    for b in bsdNames { guard let c = ioCounters(bsd: b) else { return nil }; out[b] = c }
    return out
}
