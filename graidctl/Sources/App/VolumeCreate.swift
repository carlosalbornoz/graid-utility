// Wait for a G-RAID to reconnect after an accepted mode change, then create its volume(s).
// Safety invariants:
// - The plan lives only in memory on an accepted mode change; quitting drops it with the process.
// - Jobs are built only by `volumeJobs` from whole disks returned by `matchReconnectUnit`.
// - `runPartitionJob` and `DiskOps.asAdmin` both validate whole-disk BSD names before running anything.
// - Cancelling is allowed only while waiting for reconnect; once volume creation starts it runs
//   to completion and reports its real result.

import Foundation

/// In-memory plan tied to one accepted mode change. Never persisted.
struct PendingVolumePlan: Equatable {
    let id = UUID()
    let unitID: String
    let unitName: String
    let mode: TargetMode
    let choice: VolumeChoice
    let knownIDs: Set<String>
    let expectedDiskCount: Int
    let deadline: Date
}

/// True when `diskutil` stderr/stdout looks like a permissions refusal that warrants one admin prompt.
func isPermissionError(_ output: String) -> Bool {
    output.localizedCaseInsensitiveContains("permission")
        || output.localizedCaseInsensitiveContains("not permitted")
}

private final class DataBox: @unchecked Sendable {
    var data = Data()
}

/// Runs one `diskutil eraseDisk` job as the current user, off the main thread.
/// Returns nil on success, or an error description on failure or timeout.
func runPartitionJob(_ job: PartitionJob, timeout: TimeInterval = DiskOps.timeLimit) async -> String? {
    await Task.detached(priority: .userInitiated) {
        runPartitionJobBlocking(job, timeout: timeout)
    }.value
}

private func runPartitionJobBlocking(_ job: PartitionJob, timeout: TimeInterval) -> String? {
    // Defence in depth: refuse anything that isn't a validated whole-disk eraseDisk invocation.
    guard isWholeDiskName(job.disk),
          job.arguments.count == 5,
          job.arguments[0] == "eraseDisk",
          ["APFS", "JHFS+", "ExFAT"].contains(job.arguments[1]),
          !job.arguments[2].isEmpty,
          job.arguments[3] == "GPT",
          job.arguments[4] == job.disk else {
        return "Refused to erase “\(job.disk)” (not a whole disk)."
    }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
    process.arguments = job.arguments
    let outPipe = Pipe()
    let errPipe = Pipe()
    process.standardOutput = outPipe
    process.standardError = errPipe

    let done = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in done.signal() }

    do {
        try process.run()
    } catch {
        return "Couldn't start diskutil: \(error.localizedDescription)"
    }

    // Drain both pipes off this thread so diskutil cannot block on a full pipe buffer.
    let outBox = DataBox()
    let errBox = DataBox()
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global(qos: .utility).async {
        outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
        group.leave()
    }
    group.enter()
    DispatchQueue.global(qos: .utility).async {
        errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
        group.leave()
    }

    if done.wait(timeout: .now() + timeout) == .timedOut {
        if process.isRunning { process.terminate() }
        if done.wait(timeout: .now() + 2) == .timedOut, process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            _ = done.wait(timeout: .now() + 2)
        }
        _ = group.wait(timeout: .now() + 2)
        return "Creating the volume timed out after \(Int(timeout)) seconds."
    }

    group.wait()
    if process.terminationStatus == 0 { return nil }

    let errText = String(decoding: errBox.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    if !errText.isEmpty { return errText }
    let outText = String(decoding: outBox.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    if !outText.isEmpty { return outText }
    return "diskutil exited with status \(process.terminationStatus)."
}

/// Mounted volume URLs on `disks` matching any created volume name (prefix match covers macOS
/// deduplicating volume names when another volume already shares that name).
nonisolated func findCreatedVolumeURLs(on disks: [String], names: [String]) -> [URL] {
    var urls: [URL] = []
    for disk in disks {
        for p in partitions(onWholeDisk: disk) where p.kind == .volume && p.isMounted {
            guard let url = p.mountURL else { continue }
            let matched = names.contains { expected in
                p.name.hasPrefix(expected) || url.lastPathComponent.hasPrefix(expected)
            }
            if matched && !urls.contains(url) { urls.append(url) }
        }
    }
    return urls
}

extension AppModel {
    func beginVolumeWait(_ plan: PendingVolumePlan) {
        if case .changingMode = activity {
            advance(to: .waitingForReconnect(plan))
        } else {
            guard begin(.waitingForReconnect(plan)) else { return }
        }
        message = Notice(.info, "Waiting for the G-RAID to reconnect…", waitingDetail(for: plan), action: .cancelWait)
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor in
            await self.waitAndCreateVolumes(for: plan)
        }
    }

    /// Cancels the reconnect wait before volume creation starts, restoring the manual Disk Utility
    /// post-change state. Does nothing once volume creation has begun.
    func cancelWait() {
        guard case .waitingForReconnect(let plan) = activity else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        end()
        message = Notice(
            .info,
            "Switched to \(plan.mode.label)",
            "Automatic volume setup was stopped. macOS may show an “initialize” prompt — Ignore keeps the disk blank, and you can create a volume in Disk Utility.",
            action: .openDiskUtility
        )
        scheduleRefresh()
    }

    private func waitingDetail(for plan: PendingVolumePlan) -> String {
        let targetNames: String
        if plan.mode == .individual && plan.expectedDiskCount > 1 {
            targetNames = "“\(plan.choice.name) 1” and “\(plan.choice.name) 2”"
        } else if plan.mode == .individual {
            targetNames = "“\(plan.choice.name) 1”"
        } else {
            targetNames = "“\(plan.choice.name)”"
        }
        return "About 30 seconds. It comes back empty; \(targetNames) will be created on it (\(plan.choice.format.label))."
    }

    private func isWaiting(for plan: PendingVolumePlan) -> Bool {
        guard case .waitingForReconnect(let current) = activity else { return false }
        return current.id == plan.id && !Task.isCancelled
    }

    private func waitAndCreateVolumes(for plan: PendingVolumePlan) async {
        let requiredDisks = plan.mode == .individual ? max(1, plan.expectedDiskCount) : 1
        var partialMatch: (disks: [String], eventUnitID: String, eventUnitName: String)?

        while Date() < plan.deadline {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard isWaiting(for: plan) else { return }

            let skip = ejectedDisks
            let scan = await Task.detached(priority: .userInitiated) {
                Self.scan(skipping: skip)
            }.value
            guard isWaiting(for: plan) else { return }

            // Require the target mode so a pre-reset disk still reporting the old mode is ignored.
            let eligible = scan.units.filter { $0.caps.currentMode == plan.mode.rawValue }
            let candidates = eligible.map { ($0.id, $0.bsdNames) }

            if let matched = matchReconnectUnit(
                expectedID: plan.unitID,
                knownIDs: plan.knownIDs,
                candidates: candidates,
                minDiskCount: requiredDisks
            ) {
                let matchedUnit = eligible.first { $0.bsdNames == matched }
                let eventUnitID = matchedUnit?.id ?? plan.unitID
                let eventUnitName = matchedUnit.map { Self.names(scan.units)[$0.id] ?? $0.baseName } ?? plan.unitName
                await createVolumes(for: plan, on: matched, eventUnitID: eventUnitID, eventUnitName: eventUnitName)
                return
            }

            // In Individual mode with two drives, keep polling until both disks appear or the
            // deadline passes; track the latest single-disk match for the deadline fallback.
            if requiredDisks > 1 {
                if let partial = matchReconnectUnit(
                    expectedID: plan.unitID,
                    knownIDs: plan.knownIDs,
                    candidates: candidates,
                    minDiskCount: 1
                ) {
                    let matchedUnit = eligible.first { $0.bsdNames == partial }
                    let eventUnitID = matchedUnit?.id ?? plan.unitID
                    let eventUnitName = matchedUnit.map { Self.names(scan.units)[$0.id] ?? $0.baseName } ?? plan.unitName
                    partialMatch = (partial, eventUnitID, eventUnitName)
                } else {
                    partialMatch = nil
                }
            }
        }

        guard isWaiting(for: plan) else { return }
        if let partial = partialMatch {
            await createVolumes(for: plan, on: partial.disks,
                                eventUnitID: partial.eventUnitID, eventUnitName: partial.eventUnitName,
                                missingExpectedDisk: true)
            return
        }
        finishVolumeCreation(
            for: plan,
            notice: Notice(
                .problem,
                "Switched to \(plan.mode.label), but the volume wasn't created",
                "The G-RAID didn't reconnect within 90 seconds — it may still be starting up or waiting for access. Create the volume in Disk Utility when the disk appears.",
                action: .openDiskUtility
            )
        )
    }

    private func createVolumes(for plan: PendingVolumePlan, on matchedDisks: [String],
                               eventUnitID: String, eventUnitName: String,
                               missingExpectedDisk: Bool = false) async {
        let sortedDisks = matchedDisks.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let jobs = volumeJobs(mode: plan.mode, name: plan.choice.name, format: plan.choice.format, disks: sortedDisks)
        guard !jobs.isEmpty else {
            finishVolumeCreation(
                for: plan,
                notice: Notice(
                    .problem,
                    "Switched to \(plan.mode.label), but the volume wasn't created",
                    "No valid whole disk was found for the reconnected G-RAID. Create the volume in Disk Utility when the disk appears.",
                    action: .openDiskUtility
                )
            )
            return
        }

        guard isWaiting(for: plan) else { return }
        advance(to: .creatingVolume(plan))

        let createdNames = jobs.map(\.volumeName)
        let quotedNames = ListFormatter.localizedString(byJoining: createdNames.map { "“\($0)”" })
        message = Notice(.info, "Creating \(quotedNames)…", "\(plan.choice.format.label) (GPT) on the reconnected G-RAID.")

        // Once creatingVolume has started, stay busy until the erase (including any admin fallback) finishes.
        var failure: String?
        for (index, job) in jobs.enumerated() {
            if let error = await runPartitionJob(job) {
                if isPermissionError(error) {
                    let remaining = Array(jobs[index...])
                    let adminError = await Task.detached(priority: .userInitiated) {
                        DiskOps.asAdmin("eraseDisk", eraseJobs: remaining)
                    }.value
                    if let adminError {
                        failure = adminError.isEmpty ? "the password prompt was cancelled" : adminError
                    }
                    break
                } else {
                    failure = error
                    break
                }
            }
        }

        if let failure {
            let reason = failure.hasSuffix(".") ? failure : "\(failure)."
            finishVolumeCreation(
                for: plan,
                notice: Notice(
                    .problem,
                    "Switched to \(plan.mode.label), but the volume wasn't created",
                    "\(reason) Create the volume in Disk Utility when the disk appears.",
                    action: .openDiskUtility
                )
            )
            return
        }

        let targetDisks = jobs.map(\.disk)
        var urls = await Task.detached(priority: .userInitiated) {
            findCreatedVolumeURLs(on: targetDisks, names: createdNames)
        }.value
        if urls.isEmpty {
            try? await Task.sleep(nanoseconds: 500_000_000)
            urls = await Task.detached(priority: .userInitiated) {
                findCreatedVolumeURLs(on: targetDisks, names: createdNames)
            }.value
        }

        log([GRAIDEvent(
            unitID: eventUnitID,
            unitName: eventUnitName,
            category: .config,
            severity: .info,
            title: "Volume created",
            detail: "\(plan.choice.format.label) · \(createdNames.joined(separator: ", "))"
        )])
        let detail: String?
        let action: NoticeAction
        if missingExpectedDisk {
            let mountNote = urls.isEmpty ? " macOS hasn't mounted the created volume yet." : ""
            detail = "Only one disk appeared before the wait timed out. Create a volume on the second disk in Disk Utility when it appears.\(mountNote)"
            action = .openDiskUtility
        } else {
            detail = urls.isEmpty ? "The volume was created, though macOS hasn't mounted it yet." : nil
            action = urls.isEmpty ? .openDiskUtility : .reveal(urls)
        }
        finishVolumeCreation(
            for: plan,
            notice: Notice(.done, "Switched to \(plan.mode.label) and created \(quotedNames)", detail, action: action)
        )
    }

    private func finishVolumeCreation(for plan: PendingVolumePlan, notice: Notice) {
        switch activity {
        case .waitingForReconnect(let current), .creatingVolume(let current):
            guard current.id == plan.id else { return }
        default:
            return
        }
        reconnectTask = nil
        end()
        message = notice
        scheduleRefresh(after: 0.5)
    }
}
