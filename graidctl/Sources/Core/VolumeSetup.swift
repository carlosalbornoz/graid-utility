// Volume setup after a mode change: file system choices, diskutil arguments, name checks,
// and matching the enclosure that just reconnected. Pure Foundation; no UI or disk I/O.

import Foundation

/// File system the created volume gets. GPT partition map always.
enum VolumeFormat: CaseIterable, Identifiable {
    case apfs, macosExtended, exfat

    var id: Self { self }

    var label: String {
        switch self {
        case .apfs: return "APFS"
        case .macosExtended: return "Mac OS Extended"
        case .exfat: return "exFAT"
        }
    }

    var diskutilName: String {
        switch self {
        case .apfs: return "APFS"
        case .macosExtended: return "JHFS+"
        case .exfat: return "ExFAT"
        }
    }
}

/// The user's volume-creation choice from the Change RAID Mode sheet.
struct VolumeChoice: Equatable {
    let name: String
    let format: VolumeFormat
}

/// One diskutil eraseDisk call for a disk of the unit that just reconnected.
struct PartitionJob: Equatable {
    let disk: String          // "disk7" — whole disk only, never a partition
    let arguments: [String]   // ["eraseDisk", "APFS", "Studio", "GPT", "disk7"]
    let volumeName: String    // what the mounted volume should be called
}

/// Whole-disk BSD name only ("disk4", "disk12"), never a partition ("disk4s1") or a path.
func isWholeDiskName(_ name: String) -> Bool {
    name.range(of: #"^disk[0-9]+$"#, options: .regularExpression) != nil
}

/// The eraseDisk calls for a mode's disks. RAID 0/1: one disk, named as chosen.
/// Individual: one per disk, named "<name> 1", "<name> 2", in sorted disk order.
func volumeJobs(mode: TargetMode, name: String, format: VolumeFormat, disks: [String]) -> [PartitionJob] {
    let sorted = Set(disks.filter(isWholeDiskName))
        .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    switch mode {
    case .raid0, .raid1:
        guard let disk = sorted.first else { return [] }
        return [PartitionJob(disk: disk,
                             arguments: ["eraseDisk", format.diskutilName, name, "GPT", disk],
                             volumeName: name)]
    case .individual:
        return sorted.enumerated().map { index, disk in
            let volumeName = "\(name) \(index + 1)"
            return PartitionJob(disk: disk,
                                arguments: ["eraseDisk", format.diskutilName, volumeName, "GPT", disk],
                                volumeName: volumeName)
        }
    }
}

/// Maximum ASCII length of the base volume name for a mode and format.
/// APFS and Mac OS Extended follow the 15-byte array name limit; exFAT labels are capped at
/// 11 characters, so Individual mode leaves room for the " 1" / " 2" suffix (at most 9).
func volumeNameMaxLength(mode: TargetMode, format: VolumeFormat) -> Int {
    switch format {
    case .apfs, .macosExtended: return 15
    case .exfat: return mode == .individual ? 9 : 11
    }
}

/// Same character rules as modeChangeProblem's array name (ASCII, no forbiddenNameCharacters),
/// plus non-empty and format/mode length limits: up to 15 ASCII bytes for APFS / Mac OS Extended;
/// for exFAT, every final volume name ("<base>" in RAID 0/1, "<base> 1" / "<base> 2" in Individual)
/// must be at most 11 characters. Returns nil when acceptable.
func volumeNameProblem(_ name: String, mode: TargetMode, format: VolumeFormat) -> String? {
    if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return "Enter a volume name."
    }
    if !name.allSatisfy({ $0.isASCII }) {
        return "The volume name must use ASCII characters only."
    }
    switch format {
    case .apfs, .macosExtended:
        if name.utf8.count > 15 {
            return "The volume name must be at most 15 ASCII characters."
        }
    case .exfat:
        let finalNames = mode == .individual ? ["\(name) 1", "\(name) 2"] : [name]
        if finalNames.contains(where: { $0.utf8.count > 11 }) {
            if mode == .individual {
                return "With the “ 1” and “ 2” suffixes, exFAT names can be at most 9 characters."
            }
            return "exFAT volume names can be at most 11 characters."
        }
    }
    if let bad = name.first(where: { forbiddenNameCharacters.contains($0) }) {
        return "The volume name can't contain \(bad). Avoid these characters: \(String(forbiddenNameCharacters))"
    }
    return nil
}

/// Which reconnected unit a waiting plan belongs to, from one scan. nil = keep waiting.
/// Requires at least `minDiskCount` disks (at least 1) to be present before matching.
func matchReconnectUnit(expectedID: String, knownIDs: Set<String>,
                        candidates: [(id: String, bsdNames: [String])],
                        minDiskCount: Int = 1) -> [String]? {
    let need = max(1, minDiskCount)
    // Exact unique ID identifies the controller; other units, known or new, never win against it.
    if let exact = candidates.first(where: { $0.id == expectedID }) {
        return exact.bsdNames.count >= need ? exact.bsdNames : nil
    }
    // Fallback if a firmware ever regenerates the unique ID across the reset: only proceed when
    // exactly one unfamiliar enclosure appeared, so a second enclosure can never be picked.
    let added = candidates.filter { !knownIDs.contains($0.id) }
    guard added.count == 1, added[0].bsdNames.count >= need else { return nil }
    return added[0].bsdNames
}
