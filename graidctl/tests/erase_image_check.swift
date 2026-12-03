// Throwaway disk-image harness for tests/erase_disk_image.sh.
// Exercises volumeJobs, runPartitionJob, findCreatedVolumeURLs, and DiskOps.eraseCommand
// against an hdiutil-attached disk image (never real hardware).

import Foundation

@main
struct EraseImageCheck {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        if args == ["--check-guards"] {
            await checkGuards()
            return
        }
        guard args.count == 3 else {
            fputs("usage: erase_image_check <diskN> <apfs|macosExtended|exfat> <volumeName>\n", stderr)
            exit(2)
        }
        let disk = args[0]
        let formatArg = args[1]
        let volumeName = args[2]

        guard isWholeDiskName(disk) else {
            fputs("refusing non-whole-disk argument: \(disk)\n", stderr)
            exit(2)
        }
        let format: VolumeFormat
        switch formatArg {
        case "apfs": format = .apfs
        case "macosExtended": format = .macosExtended
        case "exfat": format = .exfat
        default:
            fputs("unknown format: \(formatArg)\n", stderr)
            exit(2)
        }
        if let problem = volumeNameProblem(volumeName, mode: .raid1, format: format) {
            fputs("invalid volume name: \(problem)\n", stderr)
            exit(2)
        }

        let jobs = volumeJobs(mode: .raid1, name: volumeName, format: format, disks: [disk])
        guard jobs.count == 1, jobs[0].disk == disk else {
            fputs("unexpected volumeJobs output: \(jobs)\n", stderr)
            exit(1)
        }

        if let error = await runPartitionJob(jobs[0]) {
            fputs("runPartitionJob failed: \(error)\n", stderr)
            exit(1)
        }

        var urls = findCreatedVolumeURLs(on: [disk], names: [volumeName])
        if urls.isEmpty {
            try? await Task.sleep(nanoseconds: 500_000_000)
            urls = findCreatedVolumeURLs(on: [disk], names: [volumeName])
        }
        guard let url = urls.first else {
            fputs("volume created, but findCreatedVolumeURLs found no mounted volume on \(disk)\n", stderr)
            exit(1)
        }
        print("MOUNT_URL=\(url.path)")
    }

    private static func checkGuards() async {
        var ok = true
        func expect(_ name: String, _ cond: Bool) {
            print((cond ? "PASS " : "FAIL ") + name)
            ok = ok && cond
        }

        let badPartition = PartitionJob(disk: "disk99s1", arguments: ["eraseDisk", "APFS", "Test", "GPT", "disk99s1"], volumeName: "Test")
        let refusal = await runPartitionJob(badPartition)
        expect("guard: runPartitionJob refuses a partition without running diskutil", refusal != nil)
        expect("guard: DiskOps.eraseCommand rejects a partition", DiskOps.eraseCommand(for: badPartition) == nil)

        let badFormat = PartitionJob(disk: "disk99", arguments: ["eraseDisk", "MS-DOS", "Test", "GPT", "disk99"], volumeName: "Test")
        expect("guard: DiskOps.eraseCommand rejects unallowlisted format", DiskOps.eraseCommand(for: badFormat) == nil)

        let quoted = PartitionJob(disk: "disk99", arguments: ["eraseDisk", "APFS", "O'Brien 1", "GPT", "disk99"], volumeName: "O'Brien 1")
        let cmd = DiskOps.eraseCommand(for: quoted)
        expect("guard: DiskOps.eraseCommand single-quote escapes volume name",
               cmd == "/usr/sbin/diskutil eraseDisk APFS 'O'\\''Brien 1' GPT disk99")

        expect("guard: isPermissionError detects permission errors only",
               isPermissionError("Operation not permitted")
               && isPermissionError("Permission denied")
               && !isPermissionError("Resource busy"))

        if !ok { exit(1) }
    }
}
