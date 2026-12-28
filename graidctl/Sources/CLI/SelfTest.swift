// graidctl selftest: checks of the protocol code and the logic built on it. No hardware needed.
// Lives with the CLI so the app binary does not carry it.

import Foundation

func selfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ cond: Bool) { print((cond ? "PASS " : "FAIL ") + name); ok = ok && cond }

    check("crc32 check value", crc32(Array("123456789".utf8)) == 0xCBF4_3926)

    let id = Command.identify
    check("identify packet length", id.lbas.count == 16)
    check("identify header/control/command", Array(id.lbas.prefix(12)) ==
          [0x43, 0x71, 0xA7, 0xDF, 0x100, 0x104, 0x1EF, 0x1FF, 0x210, 0x2CF, 0x2DF, 0x2EF])
    check("identify crc tag", id.lbas.suffix(4).allSatisfy { $0 & 0xF00 == 0x400 })
    check("identify crc matches zlib over 16 bytes", id.crcInput.count == 16)

    let mc = Command.modeChange(payload: [UInt8](repeating: 0, count: 128))
    check("mode change packet length", mc.lbas.count == 144)
    check("mode change crc covers 0x90 bytes", mc.crcInput.count == 0x90)
    // Control "00 00" (0x100,0x100) repeats once, and 128 zero data bytes (0x300) repeat 127 times.
    let seq = mc.wireSequence
    check("separator inserted for repeated sectors", seq.filter { $0 == separatorLBA }.count == 128)

    // Parse a synthetic ack sector.
    var sec = [UInt8](repeating: 0, count: 512)
    sec.replaceSubrange(0..<16, with: Array("__ASMEDIA2109A__".utf8))
    sec.replaceSubrange(0x1F0..<0x200, with: Array("_PORTMULTIPLIER_".utf8))
    sec[0x30] = 0x20
    var caps = [UInt8](repeating: 0, count: 0x48)
    caps.replaceSubrange(8..<16, with: [0, 0, 0x16, 0x05, 0x24, 0x00, 0x01, 0x02])
    caps[36] = 2
    caps.replaceSubrange(49..<55, with: Array("G-RAID".utf8))
    let c = Capabilities(raw: caps)
    check("firmware string", c.firmware == "160524000102")
    check("mode decode", modeText(c.currentMode) == "Protected - RAID 1")
    check("set name decode", c.raidSetName == "G-RAID")
    check("ack parsing",
          Ack(raw: 0x00) == .done && Ack(raw: 0x20) == .complete && Ack(raw: 0x10) == .inProcess
          && Ack(raw: 0xE0) == .refused(0xE0) && Ack(raw: 0x33) == .invalid && Ack(raw: 0xF2) == .invalid
          && Ack.done.isSuccess(replyLength: 0) && !Ack.done.isSuccess(replyLength: 1)
          && Ack.complete.isSuccess(replyLength: 0) && Ack.complete.isSuccess(replyLength: 1))

    var port = [UInt8](repeating: 0, count: 76)
    port.replaceSubrange(4..<12, with: Array("GHTS0100".utf8)) // "HGST1000" byte-swapped per word
    port.replaceSubrange(66..<68, with: [0x02, 0x00])          // 512
    port.replaceSubrange(68..<76, with: [0, 0, 0, 0, 0x74, 0x70, 0x6D, 0xB0]) // 1953525168 blocks
    let p = Port(index: 0, raw: port)
    check("ATA string swap", p.model == "HGST1000")
    check("disk capacity", abs(p.capacityBytes - 1_000_204_886_016) < 1)

    // Firmware keeps the first 12 hex digits, like the original app.
    var caps2 = [UInt8](repeating: 0, count: 0x48)
    caps2.replaceSubrange(8..<16, with: [0x12, 0x34, 0x27, 0x30, 0x02, 0x11, 0x00, 0x00])
    check("firmware keeps leading digits", Capabilities(raw: caps2).firmware == "123427300211")

    // Seen on real hardware: 2 disks, an Empty slot, then zero-filled slots reading as "Online".
    var ds = [UInt8](repeating: 0, count: 0x180)
    ds[1] = 5; ds[2] = 2
    ds.replaceSubrange(4..<80, with: port)
    ds.replaceSubrange(80..<156, with: port)
    ds[4 + 2 * 76] = 2
    let st = DiskStatus(raw: ds)
    check("zero-filled slots are not disks", st.presentPorts.map(\.index) == [0, 1])
    check("spin state: spinning", describeSpinState([0.011, 0.009, 0.027]).hasPrefix("The drives are spinning"))
    check("spin state: RAID 0 drives wake one at a time", describeSpinState([13.6, 14.6, 0.027]).contains("woke one at a time (13.6 s and 14.6 s)"))

    // --- Simulated controller: the real protocol code against a controller model ---
    let sim = ControllerSimulator()
    sim.faults = [0x10: [.stale(3)], 0x11: [.stale(3)], 0x15: [.stale(3)], 0x17: [.stale(3)]]
    let sdev = Device(simulator: sim)
    let idOK = (try? sdev.execute(.identify)).map { $0.ok && $0.ack == .done } == true
    check("simulator: identify", idOK)
    if let (c3, r3, d3) = try? fetchAll(sdev) {
        check("simulator: stale replies rejected, firmware from captured caps", c3.firmware == "140827300211")
        check("simulator: model registry picks TB2", DeviceModel.identify(c3) == .graidTB2)
        check("simulator: ASMedia vendor ID", c3.vendorID == 0x1B21)
        check("simulator: RAID 0 volume size", Double(r3.volume(0).bytesPerBlock) * Double(r3.volume(0).totalBlocks) == 8_001_490_518_016)
        check("simulator: two HGST disks", d3.presentPorts.map(\.model) == ["HGST HUS724040ALE640", "HGST HUS724040ALE640"])
        let payload = modeChangePayload(mode: .raid1, name: "MIRROR", disks: d3)
        let outcome = try? performModeChange(dev: sdev, bsdNames: [], payload: payload,
                                             expecting: .modeChange(mode: .raid1, name: "MIRROR"))
        check("simulator: mode change accepted", outcome == .accepted)
        check("device: remembers the last command fully sent", sdev.sentOpcode == 0xB0)
        check("guard: known firmware, same enclosure is allowed", controllerProblem(caps: c3, expectedID: c3.uniqueID) == nil)
        check("guard: a different enclosure on the same disk is refused", controllerProblem(caps: c3, expectedID: "1122334455667788") != nil)
        if let (c4, r4, _) = try? fetchAll(sdev) {
            check("simulator: now RAID 1 named MIRROR", c4.currentMode == 2 && c4.raidSetName == "MIRROR")
            check("simulator: RAID 1 size follows the firmware formula", r4.volume(0).totalBlocks == 7_813_922_816)
        } else { check("simulator: read after mode change", false) }

        // The reset race seen on real hardware: the controller accepts the mode change and
        // resets the array before the app reads the reply, so the follow-up ack read fails
        // with "Device not configured" even though the change was delivered.
        let race = ControllerSimulator()
        race.faults[0xB0] = [.detach]
        let rdev = Device(simulator: race)
        rdev.ackTimeout = 0.05
        var raceOutcome: ModeChangeOutcome?
        var raceError: String?
        do {
            raceOutcome = try performModeChange(dev: rdev, bsdNames: [],
                                                payload: modeChangePayload(mode: .raid1, name: "MIRROR", disks: d3),
                                                expecting: .modeChange(mode: .raid1, name: "MIRROR"))
        } catch { raceError = "\(error)" }
        check("mode change: accepted when the reset beats the reply", raceOutcome == .accepted && raceError == nil)
        check("mode change: the interrupted command was sent exactly once",
              race.receivedOpcodes.filter { $0 == 0xB0 }.count == 1
              && race.executedOpcodes.filter { $0 == 0xB0 }.count == 1)
        race.detached = false   // the G-RAID comes back after its reset
        if let (c5, _, _) = try? fetchAll(rdev) {
            check("mode change: the change applied during the reset", c5.currentMode == 2 && c5.raidSetName == "MIRROR")
        } else { check("mode change: read after the reset", false) }
    } else {
        check("simulator: fetchAll", false)
    }

    // A read failing before the whole packet reached the controller must stay an error:
    // sentOpcode stays nil, so nothing was changed.
    let gone = ControllerSimulator()
    gone.detached = true
    let gdev = Device(simulator: gone)
    var goneError: String?
    do { _ = try gdev.execute(.modeChange(payload: [UInt8](repeating: 0, count: 128))) } catch { goneError = "\(error)" }
    check("mode change: a failure before the packet is sent stays an error", goneError?.contains("Device not configured") == true && gdev.sentOpcode == nil)
    check("errors: a gone disk is told by its code, with the same message", SectorReadError(lba: 0x11, code: ENXIO).diskGone
          && "\(SectorReadError(lba: 0x11, code: ENXIO))" == "read of sector 0x11 failed: Device not configured"
          && !SectorReadError(lba: 0x11, code: EIO).diskGone && !SectorReadError(lba: 0x11, code: 0).diskGone
          && "\(SectorReadError(lba: 0x11, code: 0))" == "read of sector 0x11 failed: short read")
    check("errors: Full Disk Access is told by its code", DeviceOpenError(path: "/dev/rdisk4", code: EPERM).needsFullDiskAccess
          && !DeviceOpenError(path: "/dev/rdisk4", code: EACCES).needsFullDiskAccess
          && "\(DeviceOpenError(path: "/dev/rdisk4", code: EACCES))".hasSuffix("(run with sudo)"))

    // ModeChange is sent once: when refused and the disk goes away before the verify read,
    // performModeChange reports .noAck without resending.
    let mirror = modeChangePayload(mode: .raid1, name: "MIRROR", disks: DiskStatus(raw: ControllerSimulator.capturedDisks))
    let expectMirror = ModeChangeExpectation.modeChange(mode: .raid1, name: "MIRROR")
    let refuser = ControllerSimulator()
    let fdev = Device(simulator: refuser)
    fdev.ackTimeout = 0.05
    refuser.faults[0xB0] = [.refuse(0xE0)]
    refuser.faults[0x11] = [.detach]
    var refusedOutcome: ModeChangeOutcome?
    var refusedError: String?
    do {
        refusedOutcome = try performModeChange(dev: fdev, bsdNames: [], payload: mirror, expecting: expectMirror)
    } catch { refusedError = "\(error)" }
    check("mode change: refused, then disk gone during verify, returns noAck",
          refusedOutcome == .noAck && refusedError == nil
          && refuser.receivedOpcodes.filter { $0 == 0xB0 }.count == 1
          && refuser.executedOpcodes.filter { $0 == 0xB0 }.count == 0)
    refuser.detached = false
    check("mode change: the refused change wasn't applied", (try? fetchAll(fdev))?.0.currentMode == 1)
    // Refused while responsive: re-read sees the old mode and throws with the current state (never resends).
    refuser.faults[0xB0] = [.refuse(0xE0)]
    var refusedAliveErr: String?
    do {
        _ = try performModeChange(dev: fdev, bsdNames: [], payload: mirror, expecting: expectMirror)
    } catch { refusedAliveErr = "\(error)" }
    check("mode change: refused while alive throws with current state and does not resend",
          refusedAliveErr?.contains("0xE0") == true && refusedAliveErr?.contains("Performance - RAID 0") == true
          && refuser.receivedOpcodes.filter { $0 == 0xB0 }.count == 2
          && refuser.executedOpcodes.filter { $0 == 0xB0 }.count == 0
          && (try? fetchAll(fdev))?.0.currentMode == 1)
    // Explicit second call after refusal succeeds.
    let retried = try? performModeChange(dev: fdev, bsdNames: [], payload: mirror, expecting: expectMirror)
    check("mode change: explicit retry after refusal succeeds", retried == .accepted && (try? fetchAll(fdev))?.0.currentMode == 2)

    // P1: 'in process' (0x10) never settles -> B0 is sent once, and performModeChange accepts via re-read.
    do {
        let p1 = ControllerSimulator()
        let p1Dev = Device(simulator: p1)
        p1Dev.ackTimeout = 0.08
        p1.faults[0xB0] = [.busy(1_000_000)]
        let p1Out = try? performModeChange(dev: p1Dev, bsdNames: [], payload: mirror, expecting: expectMirror)
        check("P1: in-process never settles -> B0 executed once, accepted from re-read",
              p1Out == .accepted
              && p1.receivedOpcodes.filter { $0 == 0xB0 }.count == 1
              && p1.executedOpcodes.filter { $0 == 0xB0 }.count == 1
              && Capabilities(raw: p1.caps).currentMode == 2 && Capabilities(raw: p1.caps).raidSetName == "MIRROR")
        let p1Direct = ControllerSimulator()
        let p1DirectDev = Device(simulator: p1Direct)
        p1DirectDev.ackTimeout = 0.08
        p1Direct.faults[0xB0] = [.busy(1_000_000)]
        let res = try? p1DirectDev.execute(.modeChange(payload: mirror))
        check("P1: direct execute sends B0 once and returns .inProcess",
              res?.ack == .inProcess && res?.ok == false
              && p1Direct.receivedOpcodes.filter { $0 == 0xB0 }.count == 1
              && p1Direct.executedOpcodes.filter { $0 == 0xB0 }.count == 1)
    }

    // P2c: refused attempt, then slow (stale) reply -> B0 never auto-retries; slow reply is decided by re-read.
    do {
        let p2 = ControllerSimulator()
        let p2Dev = Device(simulator: p2)
        p2Dev.ackTimeout = 0.1
        p2.faults[0xB0] = [.refuse(0xE0), .stale(400)]
        var p2Err: String?
        do { _ = try performModeChange(dev: p2Dev, bsdNames: [], payload: mirror, expecting: expectMirror) }
        catch { p2Err = "\(error)" }
        check("P2c: refused B0 is not retried into the queued stale fault and throws current state",
              p2Err?.contains("0xE0") == true && p2Err?.contains("Performance - RAID 0") == true
              && p2.receivedOpcodes.filter { $0 == 0xB0 }.count == 1
              && p2.executedOpcodes.filter { $0 == 0xB0 }.count == 0
              && p2.faults[0xB0] == [.stale(400)])
        let p2Retry = try? performModeChange(dev: p2Dev, bsdNames: [], payload: mirror, expecting: expectMirror)
        check("P2c: slow reply on explicit retry executes B0 once and accepts from re-read",
              p2Retry == .accepted
              && p2.receivedOpcodes.filter { $0 == 0xB0 }.count == 2
              && p2.executedOpcodes.filter { $0 == 0xB0 }.count == 1
              && Capabilities(raw: p2.caps).currentMode == 2 && Capabilities(raw: p2.caps).raidSetName == "MIRROR")
        // Stale refusal echo left in the ack sector: direct execute still sends B0 only once.
        let p2Stale = ControllerSimulator()
        let p2StaleDev = Device(simulator: p2Stale)
        p2Stale.faults[0xB0] = [.refuse(0xE0), .stale(400)]
        let first = try? p2StaleDev.execute(.modeChange(payload: mirror))
        let second = try? p2StaleDev.execute(.modeChange(payload: mirror))
        check("P2c: stale 0xE0 echo on direct execute still runs B0 at most once",
              first?.ack == .refused(0xE0) && second?.ack == .refused(0xE0)
              && p2Stale.receivedOpcodes.filter { $0 == 0xB0 }.count == 2
              && p2Stale.executedOpcodes.filter { $0 == 0xB0 }.count == 1)
    }

    // A rebuild whose reply is dropped and controller stops answering returns .noAck; when still
    // answering unchanged, it is still no acknowledgement: only a refusal proves nothing happened.
    let quiet = ControllerSimulator()
    quiet.faults[0xB0] = [.drop]
    quiet.faults[0x11] = [.drop]
    let qdev = Device(simulator: quiet)
    qdev.ackTimeout = 0.05   // the real mode-change wait is 8 s; the status is what matters
    let beforeCaps = quiet.caps
    let qDisks = DiskStatus(raw: quiet.disks)
    var qOutcome: ModeChangeOutcome?
    var qError: String?
    do {
        qOutcome = try performModeChange(dev: qdev, bsdNames: [],
                                         payload: rebuildPayload(source: 0, name: "G-RAID", disks: qDisks),
                                         expecting: .rebuild(targetBay: 1))
    } catch { qError = "\(error)" }
    let quietReport = rebuildReport(source: 0, outcome: qOutcome ?? .accepted)
    check("rebuild: dropped reply with silent controller is no acknowledgement", qOutcome == .noAck && qError == nil)
    check("rebuild: a timeout does not change the array", quiet.caps == beforeCaps)
    check("rebuild: no acknowledgement is not reported as started", qOutcome == .noAck && !quietReport.started && quietReport.title != "Rebuild started")
    quiet.faults[0xB0] = [.drop]
    var qAliveErr: String?
    do {
        _ = try performModeChange(dev: qdev, bsdNames: [],
                                  payload: rebuildPayload(source: 0, name: "G-RAID", disks: qDisks),
                                  expecting: .rebuild(targetBay: 1))
    } catch { qAliveErr = "\(error)" }
    check("rebuild: dropped reply verified unchanged is no acknowledgement, not a failure",
          qAliveErr == nil && quiet.executedOpcodes.filter { $0 == 0xB0 }.count == 0)
    let startedReport = rebuildReport(source: 0, outcome: .accepted)
    check("rebuild: an accepted rebuild is reported as started", startedReport.started && startedReport.title == "Rebuild started")

    // Simulator rebuild modeling (payload flag 0x81): volume becomes Rebuilding (2), target bay becomes Rebuilding (1).
    do {
        func degradedRAID1Sim() -> ControllerSimulator {
            let s = ControllerSimulator()
            s.caps[36] = 2; s.raid[0] = 2; s.raid[4] = 1; s.raid[5] = 2; s.disks[0] = 2
            s.disks[4 + 76] = 4   // Bay 2 Blank
            let blocks = arrayBlocks(.raid1, members: DiskStatus(raw: s.disks).presentPorts.map(\.totalBlocks))
            for i in 0..<8 { s.raid[12 + i] = UInt8((blocks >> (56 - 8 * UInt64(i))) & 0xFF) }
            return s
        }
        let rsim = degradedRAID1Sim()
        let rdev = Device(simulator: rsim)
        let (rc, rr, rd) = try! fetchAll(rdev)
        check("simulator rebuild: degraded RAID 1 passes rebuildProblem", rebuildProblem(caps: rc, raid: rr, disks: rd, source: 0) == nil)
        let rout = try? performModeChange(dev: rdev, bsdNames: [],
                                          payload: rebuildPayload(source: 0, name: rc.raidSetName, disks: rd),
                                          expecting: .rebuild(targetBay: 1))
        let (_, rr2, rd2) = try! fetchAll(rdev)
        let st2 = rd2.presentPorts.map(\.state)
        check("simulator rebuild: ends Rebuilding with target bay receiving copy",
              rout == .accepted && rr2.volume(0).state == .rebuilding && st2 == [.online, .rebuilding]
              && computeReplaceStep(mode: 2, volume: rr2.volume(0).state, bays: st2.map { Optional($0) }) == .copying(bay: 1))
        // Rebuild whose ack stays in-process (P1 for rebuild): B0 sent once, accepted from re-read.
        let rbusy = degradedRAID1Sim()
        let rbusyDev = Device(simulator: rbusy)
        rbusyDev.ackTimeout = 0.08
        rbusy.faults[0xB0] = [.busy(1_000_000)]
        let rbusyOut = try? performModeChange(dev: rbusyDev, bsdNames: [],
                                              payload: rebuildPayload(source: 0, name: rc.raidSetName, disks: rd),
                                              expecting: .rebuild(targetBay: 1))
        check("simulator rebuild: in-process never settles -> B0 executed once, accepted from re-read",
              rbusyOut == .accepted
              && rbusy.receivedOpcodes.filter { $0 == 0xB0 }.count == 1
              && rbusy.executedOpcodes.filter { $0 == 0xB0 }.count == 1
              && RaidStatus(raw: rbusy.raid).volume(0).status == 2)
        // Refused rebuild: re-read sees Degraded/Blank and throws with current state.
        let rref = degradedRAID1Sim()
        let rrefDev = Device(simulator: rref)
        rref.faults[0xB0] = [.refuse(0xE0)]
        var rrefErr: String?
        do {
            _ = try performModeChange(dev: rrefDev, bsdNames: [],
                                      payload: rebuildPayload(source: 0, name: rc.raidSetName, disks: rd),
                                      expecting: .rebuild(targetBay: 1))
        } catch { rrefErr = "\(error)" }
        check("simulator rebuild: refused throws with current state and does not resend",
              rrefErr?.contains("0xE0") == true && rrefErr?.contains("Degraded") == true
              && rref.receivedOpcodes.filter { $0 == 0xB0 }.count == 1
              && rref.executedOpcodes.filter { $0 == 0xB0 }.count == 0)
    }
    var tb3caps = ControllerSimulator.capturedCaps
    tb3caps.replaceSubrange(8..<10, with: [0x16, 0x05])
    check("model registry picks TB3 for firmware 16…", DeviceModel.identify(Capabilities(raw: tb3caps)) == .graidTB3)
    tb3caps.replaceSubrange(8..<10, with: [0x99, 0x00])
    check("unknown firmware is status-only", !DeviceModel.identify(Capabilities(raw: tb3caps)).canChangeMode)
    check("guard: unknown firmware is refused", controllerProblem(caps: Capabilities(raw: tb3caps)) != nil)

    // --- Event diff ---
    func diskStatus(_ ports: [UInt8]) -> DiskStatus {
        var d = ControllerSimulator.capturedDisks
        for (i, s) in ports.enumerated() { d[4 + i * 76] = s }
        return DiskStatus(raw: d)
    }
    func snap(mode: UInt8 = 2, vol: UInt8 = 0, ports: [UInt8] = [0, 0]) -> UnitSnapshot {
        var c = ControllerSimulator.capturedCaps; c[36] = mode
        var r = ControllerSimulator.capturedRaid; r[4] = vol
        var d = ControllerSimulator.capturedDisks
        for (i, s) in ports.enumerated() { d[4 + i * 76] = s }
        return UnitSnapshot(id: "u", name: "G-RAID", caps: Capabilities(raw: c), raid: RaidStatus(raw: r), disks: DiskStatus(raw: d))
    }
    let base = ["u": snap()]
    check("diff: no change, no events", diffSnapshots(old: base, new: base, confirmedGone: []).isEmpty)
    check("diff: connect", diffSnapshots(old: [:], new: base, confirmedGone: []).first?.category == .connection)
    let degraded = diffSnapshots(old: base, new: ["u": snap(vol: 1, ports: [0, 3])], confirmedGone: [])
    check("diff: degraded array is critical", degraded.contains { $0.category == .array && $0.severity == .critical })
    check("diff: missing disk is critical", degraded.contains { $0.title == "Disk 2 missing" && $0.severity == .critical })
    let predictive = diffSnapshots(old: base, new: ["u": snap(ports: [7, 0])], confirmedGone: [])
    check("diff: predictive failure", predictive.first?.title == "Disk 1 predicts failure")
    let done = diffSnapshots(old: ["u": snap(vol: 2)], new: base, confirmedGone: [])
    check("diff: rebuild finished", done.first?.title == "Rebuild finished")
    let tb4 = 4.0e12, tb2 = 2.0e12
    let hgst: UInt64 = 7_814_037_167, tb8: UInt64 = 15_628_053_168, tb2b: UInt64 = 3_907_029_168
    check("capacity: RAID 0 matches the real unit", arrayBlocks(.raid0, members: [hgst, hgst]) == 15_627_911_168)
    check("capacity: RAID 1 is one disk less the reserve, rounded", arrayBlocks(.raid1, members: [hgst, hgst]) == 7_813_922_816)
    check("capacity: mismatched RAID 0 uses 2x the smaller disk", arrayBlocks(.raid0, members: [hgst, tb8]) == 15_627_911_168)
    check("capacity: mismatched RAID 1 is the smaller disk", arrayBlocks(.raid1, members: [tb2b, hgst]) == (tb2b - 0x10000) & ~0xFFFF)
    check("capacity: individual keeps everything", arrayBlocks(.individual, members: [hgst, tb2b]) == hgst + tb2b)
    check("capacity: a member smaller than the reserve gives nothing", arrayBlocks(.raid0, members: [hgst, 0x8000]) == 0)
    check("capacity: unused part of the larger disk", modeCapacity(.raid1, members: [tb2b, hgst]).unused == Double((hgst - tb2b) * 512))
    let one = unitNames([(id: "68ca4ea78d27834a", arrayName: "Studio", product: "G-RAID with Thunderbolt")])
    check("names: array name when set", one["68ca4ea78d27834a"] == "Studio")
    let two = unitNames([(id: "68ca4ea78d27834a", arrayName: "G-RAID", product: "G-RAID with Thunderbolt"),
                         (id: "1122334455667788", arrayName: "G-RAID", product: "G-RAID with Thunderbolt")])
    check("names: same names get their ID's last digits", two["68ca4ea78d27834a"] == "G-RAID (834A)" && two["1122334455667788"] == "G-RAID (7788)")
    let clash = unitNames([(id: "69ca4ea78d27834a", arrayName: "G-RAID", product: "P"), (id: "6aca4ea78d17834a", arrayName: "G-RAID", product: "P")])
    check("names: longer suffix when the last digits match", clash["69ca4ea78d27834a"] == "G-RAID (27834A)" && clash["6aca4ea78d17834a"] == "G-RAID (17834A)")
    let ind = unitNames([(id: "68ca4ea78d27834a", arrayName: "", product: "G-RAID with Thunderbolt"),
                         (id: "1122334455667788", arrayName: "Backup", product: "G-RAID with Thunderbolt")])
    check("names: Individual mode uses the product name", ind["68ca4ea78d27834a"] == "G-RAID with Thunderbolt" && ind["1122334455667788"] == "Backup")
    check("replace: a returning drive is being checked", computeReplaceStep(mode: 2, volume: .degraded, bays: [.rejected, .online]) == .checking(bay: 0))
    check("replace: a set-aside drive needs a manual rebuild", computeReplaceStep(mode: 2, volume: .degraded, bays: [.online, .blank]) == .needsRebuild(bay: 1))
    check("names: Blank is shown as Not in use", diskStatusDisplay(4) == "Not in use" && diskStatusText(4) == "Blank")
    do {
        var d = ControllerSimulator.capturedDisks
        d[4] = 0; d[4 + 76] = 4          // bay 1 Online, bay 2 Blank
        let ds = DiskStatus(raw: d)
        let active = soleActiveMember(mode: 2, volume: .degraded, disks: ds)
        let serials = ds.presentPorts.map(\.serial)
        check("swap: the sole Online member is found", active?.bay == 0 && active?.serial == serials[0])
        check("swap: running on another drive while the old one is set aside", isMemberSwap(previousSerial: serials[1], now: active, disks: ds))
        check("swap: same drive is no swap", !isMemberSwap(previousSerial: serials[0], now: active, disks: ds))
        check("swap: no sole member while both are Online", soleActiveMember(mode: 2, volume: .online, disks: DiskStatus(raw: ControllerSimulator.capturedDisks)) == nil)
    }
    check("replace: missing copy asks for a drive", computeReplaceStep(mode: 2, volume: .degraded, bays: [.online, nil]) == .insert(bay: 1))
    check("replace: failed drive must come out first", computeReplaceStep(mode: 2, volume: .degraded, bays: [.failed, .online]) == .remove(bay: 0))
    check("replace: a foreign drive waits for the copy", computeReplaceStep(mode: 2, volume: .degraded, bays: [.online, .idMismatch]) == .waiting(bay: 1))
    check("replace: copying names the receiving bay", computeReplaceStep(mode: 2, volume: .rebuilding, bays: [.online, .rebuilding]) == .copying(bay: 1))
    check("replace: paused and failed", computeReplaceStep(mode: 2, volume: .rebuildingPaused, bays: [.online, .rebuildingPaused]) == .paused(bay: 1) && computeReplaceStep(mode: 2, volume: .rebuildFailed, bays: [.online, .online]) == .failed(bay: nil))
    check("replace: nothing to do when online", computeReplaceStep(mode: 2, volume: .online, bays: [.online, .online]) == nil)
    check("replace: no guide when no copy survives", computeReplaceStep(mode: 2, volume: .broken, bays: [.failed, nil]) == nil)
    // --- RAM reads (GetRegister) ---
    let gr = Command.getRegister(address: 0x060B)
    check("getRegister packet", gr.control == [0x00, 0x04, 0x00, 0x00] && gr.command == [0x50, 0xCF, 0x06, 0x0B] && gr.replyLength == 1)
    let ramSim = ControllerSimulator()
    let ramDev = Device(simulator: ramSim)
    let ram = try? readRAM(dev: ramDev, addresses: [0x04BF, 0x060B, 0x0629])
    check("readRAM: simulator degraded on port 0", ram?[0x04BF] == 1 && ram?[0x060B] == 0x01 && ram?[0x0629] == 2)
    let sentBefore = ramSim.executedOpcodes.filter { $0 == 0x50 }.count
    let refused: Bool = { do { _ = try readRAM(dev: ramDev, addresses: [0x060B, 0xE000]); return false } catch { return true } }()
    check("readRAM: hardware registers refused before anything is sent", refused && ramSim.executedOpcodes.filter { $0 == 0x50 }.count == sentBefore)
    check("readRAM: watch list is RAM only", raid1WatchFields.allSatisfy { $0.addresses.allSatisfy { $0 < ramLimit } })

    // --- Rebuild position (live bytes from 2026-11-08) ---
    let liveRebuildBytes: [UInt8] = [0x02, 0x8f, 0xcb, 0x00, 0, 0, 0, 0, 0xd1, 0xbf, 0x00, 0x00, 0, 0, 0, 0x01]
    let pos = decodeRebuildPosition(liveRebuildBytes)
    check("rebuild position: live bytes decode", pos?.position == 42_978_048 && pos?.end == 7_813_922_816)
    check("rebuild position: fraction", abs((pos?.fraction ?? 0) - 0.0055) < 0.0001)
    check("rebuild position: garbage rejected", decodeRebuildPosition([UInt8](repeating: 0xFF, count: 8) + [0, 0, 0, 1, 0, 0, 0, 0]) == nil)
    do {
        // Simulator test: readRebuildPosition reads twice (32 GetRegister calls) and accepts agreement.
        let posSim = ControllerSimulator()
        for (i, addr) in rebuildPositionAddresses.enumerated() { posSim.xdata[Int(addr)] = liveRebuildBytes[i] }
        let posDev = Device(simulator: posSim)
        let tb2Caps = Capabilities(raw: posSim.caps)
        let readPos = readRebuildPosition(dev: posDev, caps: tb2Caps)
        check("rebuild position: simulator reads twice and accepts agreeing value",
              readPos == RebuildPosition(position: 42_978_048, end: 7_813_922_816)
              && posSim.executedOpcodes.filter { $0 == 0x50 }.count == 32)
        // Transport failure stops without retrying more passes.
        posSim.faults[0x50] = [.refuse(0xE0), .refuse(0xE0), .refuse(0xE0)]
        let beforeErr = posSim.receivedOpcodes.filter { $0 == 0x50 }.count
        let errPos = readRebuildPosition(dev: posDev, caps: tb2Caps)
        check("rebuild position: transport error aborts immediately",
              errPos == nil && posSim.receivedOpcodes.filter { $0 == 0x50 }.count == beforeErr + 3)
        // Non-TB2 firmware skips RAM reads.
        var nonTB2 = posSim.caps; nonTB2.replaceSubrange(8..<10, with: [0x16, 0x05])
        let beforeSkip = posSim.receivedOpcodes.filter { $0 == 0x50 }.count
        check("rebuild position: non-TB2 firmware returns nil without reading RAM",
              readRebuildPosition(dev: posDev, caps: Capabilities(raw: nonTB2)) == nil
              && posSim.receivedOpcodes.filter { $0 == 0x50 }.count == beforeSkip)

        // Pure-function agreement tests (L3: torn carry jump rejected, bounded retries).
        let end: UInt64 = 7_813_922_816
        let torn = RebuildPosition(position: 0, end: end)
        let good = RebuildPosition(position: 0x0100_0000, end: end)
        func runSeq(_ values: [RebuildPosition?], maxRetries: Int = 4) -> (RebuildPosition?, Int) {
            var i = 0
            let res = readConsistentRebuildPosition(maxRetries: maxRetries) {
                defer { i += 1 }
                return i < values.count ? values[i] : nil
            }
            return (res, i)
        }
        let eq = runSeq([good, good, torn])
        check("rebuild position: two agreeing reads return immediately", eq.0 == good && eq.1 == 2)
        let afterTorn = runSeq([torn, good, good])
        check("rebuild position: torn carry jump rejected, next agreeing pair accepted", afterTorn.0 == good && afterTorn.1 == 3)
        let afterNil = runSeq([nil, good, good])
        check("rebuild position: invalid read followed by agreeing pair accepted", afterNil.0 == good && afterNil.1 == 3)
        let moving = runSeq((1...6).map { RebuildPosition(position: UInt64($0 * 1000), end: end) }, maxRetries: 4)
        check("rebuild position: always-changing reads return nil after bounded retries", moving.0 == nil && moving.1 == 5)
        let nils = runSeq([nil, nil, nil, nil, nil], maxRetries: 4)
        check("rebuild position: consecutive nil reads never count as agreement", nils.0 == nil && nils.1 == 5)
        var throwCount = 0
        let threw = readConsistentRebuildPosition(maxRetries: 4) {
            throwCount += 1
            throw ToolError("io")
        }
        check("rebuild position: throwing read stops on first failure", threw == nil && throwCount == 1)
    }
    let t0 = Date(timeIntervalSince1970: 0)
    let left = rebuildTimeLeft(first: (t0, 0), now: (t0.addingTimeInterval(600), 600 * 270_000), end: 7_813_922_816)
    check("rebuild time left: ~7.9 h at 138 MB/s", left.map { abs($0 / 3600 - 7.87) < 0.05 } ?? false)
    check("rebuild time left: needs a minute of movement", rebuildTimeLeft(first: (t0, 0), now: (t0.addingTimeInterval(30), 1000), end: 2000) == nil)

    let t1 = Date(timeIntervalSince1970: 0)
    let sp = rebuildSpeed(last: (t1, 0), now: (t1.addingTimeInterval(10), 3_183_594), previous: nil)
    check("rebuild speed: 163 MB/s from two readings", sp.map { abs($0 / 1e6 - 163) < 0.5 } ?? false)
    check("rebuild speed: smoothed", rebuildSpeed(last: (t1, 0), now: (t1.addingTimeInterval(10), 0), previous: 150e6) == 150e6)
    check("rebuild speed text", speedText(163.4e6).hasPrefix("163") && speedText(163.4e6).hasSuffix("/s"))

    // --- Manual rebuild ---
    func rebuildSnap(mode: UInt8 = 2, vol: UInt8 = 1, ports: [UInt8]) -> (caps: Capabilities, raid: RaidStatus, disks: DiskStatus) {
        var c = ControllerSimulator.capturedCaps; c[36] = mode
        var r = ControllerSimulator.capturedRaid; r[4] = vol
        let blocks: UInt64 = 7_813_922_816   // RAID 1 of two 4 TB drives
        for i in 0..<8 { r[4 + 8 + i] = UInt8((blocks >> (56 - 8 * UInt64(i))) & 0xFF) }
        var d = ControllerSimulator.capturedDisks
        for (i, st) in ports.enumerated() { d[4 + i * 76] = st }
        return (Capabilities(raw: c), RaidStatus(raw: r), DiskStatus(raw: d))
    }
    func rebuildCheck(_ u: (caps: Capabilities, raid: RaidStatus, disks: DiskStatus), source: Int) -> String? { rebuildProblem(caps: u.caps, raid: u.raid, disks: u.disks, source: source) }
    check("rebuild: Blank bay 1 from Online bay 2 is allowed", rebuildCheck(rebuildSnap(ports: [4, 0]), source: 1) == nil)
    check("rebuild: never from the stale or blank drive", rebuildCheck(rebuildSnap(ports: [4, 0]), source: 0) != nil)
    check("rebuild: refused when the array is Online", rebuildCheck(rebuildSnap(vol: 0, ports: [0, 0]), source: 1) != nil)
    check("rebuild: refused outside RAID 1", rebuildCheck(rebuildSnap(mode: 1, ports: [4, 0]), source: 1) != nil)
    check("rebuild: refused onto a Failed drive", rebuildCheck(rebuildSnap(ports: [8, 0]), source: 1) != nil)
    check("rebuild: refused while a copy is running", rebuildCheck(rebuildSnap(vol: 2, ports: [1, 0]), source: 1) != nil)
    let rp = rebuildPayload(source: 1, name: "G-RAID", disks: rebuildSnap(ports: [4, 0]).disks)
    check("rebuild payload: RAID 1 with the rebuild flag", rp[0x08] == 2 && rp[0x09] == 0x80 && rp[0x0A] == 0x81)
    check("rebuild payload: source bay 2 onto bay 1", rp[0x1C] == 1 && rp[0x1D] == 0 && Array(rp[0x1E...0x20]) == [2, 5, 5])
    check("rebuild payload: rest as a mode change", Array(rp[0x0C..<0x14]) == [UInt8](repeating: 0, count: 8)
          && Array(rp[0x14..<0x1C]) == [UInt8](repeating: 0xFF, count: 8) && String(decoding: rp[0x5C..<0x62], as: UTF8.self) == "G-RAID")
    check("replace: not for RAID 0", computeReplaceStep(mode: 1, volume: .broken, bays: [.online, nil]) == nil)
    check("replace: minimum size covers the reserve", arrayBlocks(.raid1, members: [replacementMinBlocks(volumeBlocks: 7_813_922_816)]) == 7_813_922_816)
    check("replace: 4 TB mirror takes about 8 hours", abs(rebuildEstimate(volumeBytes: 4.0e12) - 8 * 3600) < 1)
    check("capacity: same-model disks a few sectors apart aren't mismatched", !disksMismatched([4_000_787_030_016, 4_000_785_104_896]))
    check("capacity: 4 TB + 2 TB is mismatched", disksMismatched([tb4, tb2]))

    // Gaps found in the original Configurator (2026-11-08).
    let twoOnline = diskStatus([0, 0])
    check("name: forbidden characters rejected for RAID", modeChangeProblem(mode: .raid1, name: "My,Array", disks: twoOnline) != nil)
    check("name: plain name accepted", modeChangeProblem(mode: .raid0, name: "Studio-01", disks: twoOnline) == nil)
    check("name: ignored for Individual", modeChangeProblem(mode: .individual, name: "a$b", disks: twoOnline) == nil)
    check("volume: empty name rejected", volumeNameProblem("", mode: .raid1, format: .apfs) != nil && volumeNameProblem("   ", mode: .raid1, format: .exfat) != nil)
    check("volume: forbidden characters rejected", volumeNameProblem("a,b", mode: .raid1, format: .apfs) != nil && volumeNameProblem("a,b", mode: .raid1, format: .exfat) != nil)
    check("volume: 16 ASCII characters rejected", volumeNameProblem("1234567890123456", mode: .raid1, format: .apfs) != nil)
    check("volume: non-ASCII rejected", volumeNameProblem("Café", mode: .raid1, format: .apfs) != nil && volumeNameProblem("Café", mode: .raid1, format: .exfat) != nil)
    check("volume: plain names accepted", volumeNameProblem("Studio-01", mode: .raid1, format: .apfs) == nil && volumeNameProblem("G-RAID", mode: .raid1, format: .exfat) == nil)
    check("volume: exFAT 15-character RAID name rejected",
          volumeNameProblem("123456789012345", mode: .raid1, format: .exfat) != nil
          && volumeNameProblem("123456789012345", mode: .raid0, format: .exfat) != nil)
    check("volume: exFAT 11-character RAID name accepted",
          volumeNameProblem("12345678901", mode: .raid1, format: .exfat) == nil
          && volumeNameProblem("12345678901", mode: .raid0, format: .exfat) == nil)
    check("volume: exFAT 9-character base in Individual accepted",
          "Nine char".utf8.count == 9 && volumeNameProblem("Nine char", mode: .individual, format: .exfat) == nil)
    check("volume: exFAT 10-character base in Individual rejected",
          "Ten chars1".utf8.count == 10 && volumeNameProblem("Ten chars1", mode: .individual, format: .exfat) != nil)
    check("volume: APFS 15-character name accepted",
          volumeNameProblem("123456789012345", mode: .raid1, format: .apfs) == nil
          && volumeNameProblem("123456789012345", mode: .individual, format: .apfs) == nil)
    check("volume: Mac OS Extended 15-character name accepted",
          volumeNameProblem("123456789012345", mode: .raid1, format: .macosExtended) == nil
          && volumeNameProblem("123456789012345", mode: .individual, format: .macosExtended) == nil)
    let r0Jobs = volumeJobs(mode: .raid0, name: "Studio", format: .apfs, disks: ["disk7"])
    let r1Jobs = volumeJobs(mode: .raid1, name: "Studio", format: .apfs, disks: ["disk7"])
    check("volume: RAID 0 and RAID 1 build one APFS eraseDisk job",
          r0Jobs == [PartitionJob(disk: "disk7", arguments: ["eraseDisk", "APFS", "Studio", "GPT", "disk7"], volumeName: "Studio")]
          && r1Jobs == r0Jobs)
    let indJobs = volumeJobs(mode: .individual, name: "Studio", format: .exfat, disks: ["disk8", "disk7"])
    check("volume: Individual sorts disks and numbers names with ExFAT",
          indJobs == [
              PartitionJob(disk: "disk7", arguments: ["eraseDisk", "ExFAT", "Studio 1", "GPT", "disk7"], volumeName: "Studio 1"),
              PartitionJob(disk: "disk8", arguments: ["eraseDisk", "ExFAT", "Studio 2", "GPT", "disk8"], volumeName: "Studio 2"),
          ])
    let indOne = volumeJobs(mode: .individual, name: "Studio", format: .apfs, disks: ["disk7"])
    check("volume: Individual with one disk creates one numbered job",
          indOne == [PartitionJob(disk: "disk7", arguments: ["eraseDisk", "APFS", "Studio 1", "GPT", "disk7"], volumeName: "Studio 1")])
    let hfsJobs = volumeJobs(mode: .raid1, name: "Archive", format: .macosExtended, disks: ["disk7"])
    check("volume: Mac OS Extended maps to JHFS+",
          hfsJobs == [PartitionJob(disk: "disk7", arguments: ["eraseDisk", "JHFS+", "Archive", "GPT", "disk7"], volumeName: "Archive")])
    let allJobs = r0Jobs + r1Jobs + indJobs + indOne + hfsJobs
    check("volume: every job targets a whole disk, never a partition",
          allJobs.allSatisfy { $0.arguments.last.map(isWholeDiskName) == true }
          && volumeJobs(mode: .raid1, name: "Studio", format: .apfs, disks: ["disk7s1", "disk7s2"]).isEmpty)
    check("volume: natural BSD sort puts disk2 before disk10",
          volumeJobs(mode: .individual, name: "D", format: .apfs, disks: ["disk10", "disk2"]).map(\.disk) == ["disk2", "disk10"])
    check("spare: accepted for RAID 1", modeChangeProblem(mode: .raid1, name: "G-RAID", disks: diskStatus([0, 9])) == nil)
    check("spare: refused for Individual", modeChangeProblem(mode: .individual, name: "", disks: diskStatus([0, 9])) != nil)
    check("raid1 status: Online with a Missing member reads Degraded", UnitStatus.effectiveVolume(mode: 2, raw: .online, ports: [.online, .missing]) == .degraded)
    check("raid1 status: no surviving member reads Broken", UnitStatus.effectiveVolume(mode: 2, raw: .online, ports: [.missing, .missing]) == .broken)
    check("raid1 status: healthy stays Online", UnitStatus.effectiveVolume(mode: 2, raw: .online, ports: [.online, .online]) == .online)
    check("raid1 status: Online with a Failed member reads Degraded", UnitStatus.effectiveVolume(mode: 2, raw: .online, ports: [.online, .failed]) == .degraded)
    check("raid1 status: failing-but-readable copy keeps it Degraded, not Broken", UnitStatus.effectiveVolume(mode: 2, raw: .online, ports: [.predictiveFailure, .failed]) == .degraded)
    check("raid1 status: predictive failure alone stays Online", UnitStatus.effectiveVolume(mode: 2, raw: .online, ports: [.predictiveFailure, .online]) == .online)
    check("raid0 status: untouched", UnitStatus.effectiveVolume(mode: 1, raw: .online, ports: [.online, .missing]) == .online)

    // --- Typed status table equivalence across all 256 byte values (0x00...0xFF) ---
    do {
        let allBytes = (UInt8(0)...UInt8(255))
        // Reference literal sets copied from the pre-table code (SM4).
        let refVolBusy: Set<UInt8> = [2, 5, 6, 8, 9]
        let refVolActive: Set<UInt8> = [2, 5, 6]
        let refVolRebuilding: Set<UInt8> = [2, 8]
        let refVolFailed: Set<UInt8> = [3, 4, 7, 0x11]
        let refBadArray: Set<UInt8> = [1, 3, 4, 7, 0x11]
        let refVolKnown: [UInt8: String] = [
            0: "Online", 1: "Degraded", 2: "Rebuilding", 3: "Rebuild Failed", 4: "Data Lost",
            5: "Migrating", 6: "Verifying", 7: "Verify Failed", 8: "Rebuilding Paused",
            9: "Verifying Paused", 0x10: "Not Configured", 0x11: "Broken",
        ]

        let refDiskHoldsCopy: Set<UInt8> = [0, 7, 0xB, 0xC, 0x1B]
        let refDiskLostCopy: Set<UInt8> = [3, 5, 6, 8]
        let refDiskReceiving: Set<UInt8> = [1, 0x11]
        let refDiskNeedsManual: Set<UInt8> = [4, 9, 0xA]
        let refDiskRebuildTarget: Set<UInt8> = [4, 5, 6, 9, 0xA]
        let refDiskSwapCandidate: Set<UInt8> = [4, 6, 0xA]
        let refDiskCountsOnline: Set<UInt8> = [0, 7, 9, 0xB, 0xC, 0x1B]
        let refModeIndividual: Set<UInt8> = [0, 1, 4]
        let refModeRAID: Set<UInt8> = [0, 1, 4, 9]
        let refBadDisk: Set<UInt8> = [3, 5, 6, 7, 8]
        let refDiskGreen: Set<UInt8> = [0, 9]
        let refDiskOrange: Set<UInt8> = [1, 4, 6, 7, 0xA, 0xB, 0xC, 0x11, 0x1B]
        let refDiskKnown: [UInt8: String] = [
            0: "Online", 1: "Rebuilding", 2: "Empty", 3: "Missing", 4: "Blank",
            5: "ID Mismatch", 6: "Rejected", 7: "Predictive Failure", 8: "Failed",
            9: "Spare", 0xA: "Not Participating", 0xB: "Verifying", 0xC: "Migrating",
            0x11: "Rebuilding Paused", 0x1B: "Verifying Paused",
        ]

        check("VolumeState: raw round-trip and text for 0x00...0xFF", allBytes.allSatisfy { b in
            let s = VolumeState(raw: b)
            let expectedText = refVolKnown[b] ?? "Unknown (\(hex(b)))"
            let unknownMatches: Bool = {
                if refVolKnown[b] != nil { return true }
                if case .unknown(let raw) = s { return raw == b }
                return false
            }()
            return s.rawValue == b && s.text == expectedText && volumeStatusText(b) == expectedText && unknownMatches
        })
        check("VolumeState: isBusy matches [2, 5, 6, 8, 9]", allBytes.allSatisfy {
            VolumeState(raw: $0).isBusy == refVolBusy.contains($0)
        })
        check("VolumeState: isActive matches [2, 5, 6]", allBytes.allSatisfy {
            VolumeState(raw: $0).isActive == refVolActive.contains($0)
        })
        check("VolumeState: isRebuilding matches [2, 8]", allBytes.allSatisfy {
            VolumeState(raw: $0).isRebuilding == refVolRebuilding.contains($0)
        })
        check("VolumeState: isFailed matches [3, 4, 7, 0x11]", allBytes.allSatisfy {
            VolumeState(raw: $0).isFailed == refVolFailed.contains($0)
        })
        check("VolumeState: eventSeverity matches badArray [1, 3, 4, 7, 0x11]", allBytes.allSatisfy { b in
            let expected: EventSeverity = b == 0 ? .info : (refBadArray.contains(b) ? .critical : .warning)
            return VolumeState(raw: b).eventSeverity == expected
        })

        check("DiskState: raw round-trip, text and displayText for 0x00...0xFF", allBytes.allSatisfy { b in
            let s = DiskState(raw: b)
            let expectedText = refDiskKnown[b] ?? "Unknown (\(hex(b)))"
            let expectedDisplay = b == 4 ? "Not in use" : b == 6 ? "Checking" : expectedText
            let unknownMatches: Bool = {
                if refDiskKnown[b] != nil { return true }
                if case .unknown(let raw) = s { return raw == b }
                return false
            }()
            return s.rawValue == b && s.text == expectedText && diskStatusText(b) == expectedText
                && s.displayText == expectedDisplay && diskStatusDisplay(b) == expectedDisplay
                && (s.explanation(degradedRAID1: false) != nil) == (b == 4 || b == 6)
                && (s.explanation(degradedRAID1: true) != nil) == (b == 4 || b == 6)
                && s.explanation(degradedRAID1: true) == diskStatusExplanation(b, degradedRAID1: true)
                && unknownMatches
        })
        check("DiskState: holdsCopy matches [0, 7, 0xB, 0xC, 0x1B]", allBytes.allSatisfy {
            DiskState(raw: $0).holdsCopy == refDiskHoldsCopy.contains($0)
        })
        check("DiskState: lostCopy matches [3, 5, 6, 8]", allBytes.allSatisfy {
            DiskState(raw: $0).lostCopy == refDiskLostCopy.contains($0)
        })
        check("DiskState: receivingCopy matches [1, 0x11]", allBytes.allSatisfy {
            DiskState(raw: $0).receivingCopy == refDiskReceiving.contains($0)
        })
        check("DiskState: needsManualRebuild matches [4, 9, 0xA]", allBytes.allSatisfy {
            DiskState(raw: $0).needsManualRebuild == refDiskNeedsManual.contains($0)
        })
        check("DiskState: rebuildTarget matches [4, 5, 6, 9, 0xA]", allBytes.allSatisfy {
            DiskState(raw: $0).rebuildTarget == refDiskRebuildTarget.contains($0)
        })
        check("DiskState: memberSwapCandidate matches [4, 6, 0xA]", allBytes.allSatisfy {
            DiskState(raw: $0).memberSwapCandidate == refDiskSwapCandidate.contains($0)
        })
        check("DiskState: countsAsOnline matches [0, 7, 9, 0xB, 0xC, 0x1B]", allBytes.allSatisfy {
            DiskState(raw: $0).countsAsOnline == refDiskCountsOnline.contains($0)
        })
        check("DiskState: modeChangeAllowed matches [0, 1, 4] / [0, 1, 4, 9]", allBytes.allSatisfy { b in
            let s = DiskState(raw: b)
            return s.modeChangeAllowed(for: .individual) == refModeIndividual.contains(b)
                && s.modeChangeAllowed(for: .raid0) == refModeRAID.contains(b)
                && s.modeChangeAllowed(for: .raid1) == refModeRAID.contains(b)
        })
        check("DiskState: eventSeverity matches badDisk [3, 5, 6, 7, 8]", allBytes.allSatisfy { b in
            let expected: EventSeverity = refBadDisk.contains(b) ? .critical : (b == 0 || b == 9 ? .info : .warning)
            return DiskState(raw: b).eventSeverity == expected
        })
        check("DiskState: tone matches diskStatusColor partition", allBytes.allSatisfy { b in
            let expected: DiskState.Tone = refDiskGreen.contains(b) ? .ok : (refDiskOrange.contains(b) ? .warning : .problem)
            return DiskState(raw: b).tone == expected
        })
    }

    // --- One parsed unit status: M3 (P6), M4 (P4), L2 (P5) ---
    do {
        func makeUnitStatus(mode: UInt8 = 2, rawVol: UInt8 = 0, ports: [UInt8]) -> UnitStatus {
            var c = ControllerSimulator.capturedCaps; c[36] = mode
            var r = ControllerSimulator.capturedRaid; r[0] = mode; r[4] = rawVol
            let blocks: UInt64 = 7_813_922_816
            for i in 0..<8 { r[4 + 8 + i] = UInt8((blocks >> (56 - 8 * UInt64(i))) & 0xFF) }
            var d = ControllerSimulator.capturedDisks
            for (i, s) in ports.enumerated() { d[4 + i * 76] = s }
            return UnitStatus(caps: Capabilities(raw: c), raid: RaidStatus(raw: r), disks: DiskStatus(raw: d))
        }
        func evs(_ a: UnitStatus, _ b: UnitStatus) -> [GRAIDEvent] {
            diffSnapshots(old: ["u": UnitSnapshot(id: "u", name: "G-RAID", status: a)],
                          new: ["u": UnitSnapshot(id: "u", name: "G-RAID", status: b)],
                          confirmedGone: [])
        }

        // M4 (P4): event diffing uses effective volume status even when controller still reports Online.
        let p4Online = makeUnitStatus(rawVol: 0, ports: [0, 0])
        let p4OneMissing = makeUnitStatus(rawVol: 0, ports: [0, 3])
        let p4BothMissing = makeUnitStatus(rawVol: 0, ports: [3, 3])
        let m4Degraded = evs(p4Online, p4OneMissing)
        let m4Broken = evs(p4OneMissing, p4BothMissing)
        check("M4 (P4): [0,0] -> [0,3] with raw Online logs Array degraded and Disk 2 missing",
              p4OneMissing.volume == .degraded
              && m4Degraded.contains { $0.category == .array && $0.severity == .critical && $0.title == "Array degraded" && $0.detail == "Online → Degraded" }
              && m4Degraded.contains { $0.category == .disk && $0.severity == .critical && $0.title == "Disk 2 missing" })
        check("M4 (P4): [0,3] -> [3,3] with raw Online logs Array broken and Disk 1 missing",
              p4BothMissing.volume == .broken
              && m4Broken.contains { $0.category == .array && $0.severity == .critical && $0.title == "Array broken" && $0.detail == "Degraded → Broken" }
              && m4Broken.contains { $0.category == .disk && $0.severity == .critical && $0.title == "Disk 1 missing" })

        // L2 (P5): rebuild-state transitions in the event log.
        let p5Resumed = evs(makeUnitStatus(rawVol: 8, ports: [0, 0x11]), makeUnitStatus(rawVol: 2, ports: [0, 1]))
        let p5PausedDone = evs(makeUnitStatus(rawVol: 8, ports: [0, 0x11]), makeUnitStatus(rawVol: 0, ports: [0, 0]))
        let p5Started = evs(makeUnitStatus(rawVol: 1, ports: [0, 4]), makeUnitStatus(rawVol: 2, ports: [0, 1]))
        let p5Done = evs(makeUnitStatus(rawVol: 2, ports: [0, 1]), makeUnitStatus(rawVol: 0, ports: [0, 0]))
        let p5Degraded = evs(makeUnitStatus(rawVol: 2, ports: [0, 1]), makeUnitStatus(rawVol: 1, ports: [0, 3]))
        check("L2 (P5): Paused -> Rebuilding logs Rebuild resumed",
              p5Resumed.contains { $0.category == .array && $0.severity == .warning && $0.title == "Rebuild resumed" && $0.detail == "Rebuilding Paused → Rebuilding" })
        check("L2 (P5): Paused -> Online logs Rebuild finished",
              p5PausedDone.contains { $0.category == .array && $0.severity == .info && $0.title == "Rebuild finished" && $0.detail == "The array is online again." })
        check("L2 (P5): Degraded -> Rebuilding logs Rebuild started",
              p5Started.contains { $0.category == .array && $0.severity == .warning && $0.title == "Rebuild started" && $0.detail == "Degraded → Rebuilding" })
        check("L2 (P5): Rebuilding -> Online logs Rebuild finished",
              p5Done.contains { $0.category == .array && $0.severity == .info && $0.title == "Rebuild finished" })
        check("L2 (P5): Rebuilding -> Degraded logs Array degraded",
              p5Degraded.contains { $0.category == .array && $0.severity == .critical && $0.title == "Array degraded" && $0.detail == "Rebuilding → Degraded" })

        // M3 (P6): replace guide and rebuildProblem both read UnitStatus.volume (effective).
        let p6Mismatch = makeUnitStatus(rawVol: 0, ports: [0, 5])
        let p6Rejected = makeUnitStatus(rawVol: 0, ports: [0, 6])
        let p6Failed = makeUnitStatus(rawVol: 0, ports: [0, 8])
        let p6Broken = makeUnitStatus(rawVol: 0, ports: [3, 3])
        check("M3 (P6): [Online, ID Mismatch] with raw Online -> guide waiting and rebuildProblem allows manual fallback",
              p6Mismatch.volume == .degraded
              && p6Mismatch.replaceStep == .waiting(bay: 1)
              && rebuildProblem(p6Mismatch, source: 0) == nil)
        check("M3 (P6): [Online, Rejected] with raw Online -> guide checking and rebuildProblem allows manual fallback",
              p6Rejected.volume == .degraded
              && p6Rejected.replaceStep == .checking(bay: 1)
              && rebuildProblem(p6Rejected, source: 0) == nil)
        let failedProblem = rebuildProblem(p6Failed, source: 0)
        check("M3 (P6): [Online, Failed] with raw Online -> guide remove and rebuildProblem refuses for Failed bay, not Online array",
              p6Failed.volume == .degraded
              && p6Failed.replaceStep == .remove(bay: 1)
              && failedProblem?.contains("Bay 2 is Failed") == true
              && failedProblem?.contains("Online") == false)
        let brokenProblem = rebuildProblem(p6Broken, source: 0)
        check("M3 (P6): [Missing, Missing] with raw Online -> Broken, no guide, rebuildProblem reports Broken",
              p6Broken.volume == .broken
              && p6Broken.replaceStep == nil
              && brokenProblem?.contains("Broken") == true)
    }
    let rf = Command.readFlash(address: 0x1F80)
    check("flash read: query class, opcode 0x20, address >> 7", rf.control == [0x00, 0x04, 0xEF, 0xFF] && rf.command == [0x20, 0x00, 0x00, 0x3F])
    let dump = (try? readFlash(dev: sdev, size: 0x400)) ?? []
    check("flash read: simulator returns 1 KB that matches its flash", dump.count == 0x400 && dump == Array(ControllerSimulator.flash.prefix(0x400)))
    check("flash read: no erase or write commands were sent", !sim.executedOpcodes.contains(where: { $0 == 0x23 || $0 == 0x25 }))
    check("wake: simulator answers identify", wakeDisks(primary: sdev, otherPaths: []) == ["simulator"])
    check("partition: EFI is system", classifyPartition(content: "C12A7328-F81F-11D2-BA4B-00A0C93EC93B", volumeKind: "msdos", apfsRoles: []) == .system)
    check("partition: Microsoft Reserved is system", classifyPartition(content: "E3C9E316-0B5C-4DB8-817D-F92DF00215AE", volumeKind: nil, apfsRoles: []) == .system)
    check("partition: Apple_Boot by name is system", classifyPartition(content: "Apple_Boot", volumeKind: "hfs", apfsRoles: []) == .system)
    check("partition: exFAT data is a volume", classifyPartition(content: "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7", volumeKind: "exfat", apfsRoles: []) == .volume)
    check("partition: APFS Data role is a volume", classifyPartition(content: "41504653-0000-11AA-AA11-00306543ECAC", volumeKind: "apfs", apfsRoles: ["Data"]) == .volume)
    check("partition: APFS Preboot role is system", classifyPartition(content: "41504653-0000-11AA-AA11-00306543ECAC", volumeKind: "apfs", apfsRoles: ["Preboot"]) == .system)
    check("partition: ext4 is unreadable", classifyPartition(content: "0FC63DAF-8483-4772-8E79-3D69D8477DE4", volumeKind: nil, apfsRoles: []) == .unreadable)
    check("partition: format name for Linux swap", formatName(volumeType: nil, volumeKind: nil, content: "0657FD6D-A4AB-43C4-84E5-0933C84B4F4F") == "Linux swap")
    check("partition: format name prefers DA volume type", formatName(volumeType: "MS-DOS (FAT32)", volumeKind: "msdos", content: "") == "MS-DOS (FAT32)")
    check("drive model: vendor word split", splitDriveModel("HGST HUS724040ALE640 ") == ("HGST", "HUS724040ALE640"))
    check("drive model: multi-word rest", splitDriveModel("Samsung SSD 870 EVO 1TB") == ("Samsung", "SSD 870 EVO 1TB"))
    check("drive model: no vendor word", splitDriveModel("ST4000DM004-2CV104") == (nil, "ST4000DM004-2CV104"))
    check("drive model: leading word with digits is not a vendor", splitDriveModel("CT500 MX500SSD1") == (nil, "CT500 MX500SSD1"))
    check("drive size: 4 TB drive", driveSizeText(7_814_037_168 * 512) == "4 TB")
    check("drive size: tenths for comparison", driveSizeText(7_814_037_168 * 512, tenths: true) == "4.0 TB" && driveSizeText(3.94e12, tenths: true) == "3.9 TB")
    check("drive size: 500 GB and 12 TB", driveSizeText(500.1e9) == "500 GB" && driveSizeText(12.0004e12) == "12 TB")
    check("diff: disconnect only when confirmed", diffSnapshots(old: base, new: [:], confirmedGone: []).isEmpty
          && diffSnapshots(old: base, new: [:], confirmedGone: ["u"]).first?.title == "Disconnected")

    // Release check
    let v = { (s: String) in AppVersion(s)! }
    check("version: v-prefix and trailing zeros", v("v2.1") == v("2.1.0") && v("V2") == v("2.0"))
    check("version: numeric, not text, order", v("2.10") > v("2.9") && v("2.0.1") > v("2.0"))
    check("version: suffix ignored, junk rejected", v("2.1-beta") == v("2.1") && AppVersion("latest") == nil && AppVersion("2..1") == nil)
    let releasesJSON = """
    [{"tag_name":"v2.2","name":"G-RAID Utility 2.2","body":"## What's new\\n\\n**Back up first.** Adds [update checks](https://x) and `graidctl rebuild`.","html_url":"https://github.com/a/b/releases/tag/v2.2","prerelease":true,"draft":false,"published_at":"2026-12-01T10:00:00Z","assets":[{"name":"graidctl-2.2-macos.zip","browser_download_url":"https://x/c.zip"},{"name":"G-RAID-Utility-2.2.zip","browser_download_url":"https://x/a.zip"}]},
     {"tag_name":"v2.1","name":null,"body":null,"html_url":"https://github.com/a/b/releases/tag/v2.1","prerelease":false,"draft":false,"published_at":"2026-11-20T10:00:00Z","assets":[]},
     {"tag_name":"v3.0","name":"draft","body":"","html_url":"https://github.com/a/b/releases/tag/v3.0","prerelease":false,"draft":true,"published_at":null,"assets":[]},
     {"tag_name":"nightly","name":"n","body":"","html_url":"https://github.com/a/b/releases/tag/nightly","prerelease":false,"draft":false,"published_at":null,"assets":[]}]
    """
    let rels = (try? decodeReleases(Data(releasesJSON.utf8))) ?? []
    check("releases: decode GitHub's list", rels.count == 4 && rels[0].published != nil && rels[1].notes == nil)
    check("releases: newest full release, drafts skipped", newerRelease(than: v("2.0"), in: rels, includePrereleases: false)?.tag == "v2.1")
    check("releases: pre-releases when asked", newerRelease(than: v("2.0"), in: rels, includePrereleases: true)?.tag == "v2.2")
    check("releases: nothing when up to date", newerRelease(than: v("2.2"), in: rels, includePrereleases: true) == nil)
    check("releases: app zip preferred, else the page", rels[0].downloadURL.absoluteString == "https://x/a.zip"
          && rels[1].downloadURL == rels[1].page)
    check("releases: summary skips headings and strips Markdown",
          releaseSummary(rels[0].notes) == "Back up first. Adds update checks and graidctl rebuild.")
    check("releases: summary cut at a word", releaseSummary(String(repeating: "word ", count: 60), limit: 20) == "word word word word…")

    // Setup
    check("places: one, two, duplicates", placesText(["Downloads"]) == "in Downloads"
          && placesText(["Downloads", "Applications", "Downloads"]) == "in Downloads and Applications")
    check("places: many and none", placesText(["a", "b", "c"]) == "in 3 places" && placesText([]) == "")

    // --- Units missing from a scan ---
    do {
        var misses: [String: Int] = [:]
        let names = ["a": ["disk4"], "b": ["disk5"], "c": ["disk6", "disk7"]]
        let first = resolveMissingUnits(["a", "b", "c"], diskNames: names, ejected: ["disk6", "disk7"], present: ["disk4", "disk6", "disk7"], missCount: &misses)
        check("missing: one failed read with the disk attached is a glitch", first.glitch == ["a"] && misses["a"] == 1)
        check("missing: a unit whose disk is gone is gone at once", first.gone == ["b"] && misses["b"] == nil)
        check("missing: ejected and still attached keeps its state, uncounted", first.ejected == ["c"] && misses["c"] == nil)
        let second = resolveMissingUnits(["a"], diskNames: names, ejected: [], present: ["disk4"], missCount: &misses)
        check("missing: a second failed read in a row is gone", second.gone == ["a"] && second.glitch.isEmpty && misses["a"] == nil)
        let partly = resolveMissingUnits(["c"], diskNames: names, ejected: ["disk6"], present: ["disk6", "disk7"], missCount: &misses)
        check("missing: only one of two disks ejected is not an eject", partly.ejected.isEmpty && partly.glitch == ["c"])
        let unknown = resolveMissingUnits(["z"], diskNames: names, ejected: [], present: ["disk4"], missCount: &misses)
        check("missing: a unit with no known disk is gone", unknown.gone == ["z"])
    }

    // --- Reconnect matcher after a mode change ---
    do {
        let known: Set<String> = ["aaa", "bbb"]
        check("reconnect: exact expected ID wins even with another new unit present",
              matchReconnectUnit(expectedID: "aaa", knownIDs: known,
                                 candidates: [(id: "ccc", bsdNames: ["disk8"]), (id: "aaa", bsdNames: ["disk7"])]) == ["disk7"])
        check("reconnect: changed ID matches when exactly one new unit appears",
              matchReconnectUnit(expectedID: "aaa", knownIDs: known,
                                 candidates: [(id: "bbb", bsdNames: ["disk5"]), (id: "ccc", bsdNames: ["disk7"])]) == ["disk7"])
        check("reconnect: changed ID with two new units matches neither",
              matchReconnectUnit(expectedID: "aaa", knownIDs: known,
                                 candidates: [(id: "ccc", bsdNames: ["disk7"]), (id: "ddd", bsdNames: ["disk8"])]) == nil)
        check("reconnect: expected absent with only known units stays waiting",
              matchReconnectUnit(expectedID: "aaa", knownIDs: known,
                                 candidates: [(id: "bbb", bsdNames: ["disk5"])]) == nil)
        check("reconnect: expected present alone matches",
              matchReconnectUnit(expectedID: "aaa", knownIDs: ["aaa"],
                                 candidates: [(id: "aaa", bsdNames: ["disk7"])]) == ["disk7"])
        check("reconnect: Individual mode with 2 expected disks waits while only 1 disk is present",
              matchReconnectUnit(expectedID: "aaa", knownIDs: known,
                                 candidates: [(id: "aaa", bsdNames: ["disk7"])], minDiskCount: 2) == nil)
        check("reconnect: Individual mode with 2 expected disks matches once both disks are present",
              matchReconnectUnit(expectedID: "aaa", knownIDs: known,
                                 candidates: [(id: "aaa", bsdNames: ["disk7", "disk8"])], minDiskCount: 2) == ["disk7", "disk8"])
        check("reconnect: changed-ID fallback also requires minDiskCount disks",
              matchReconnectUnit(expectedID: "aaa", knownIDs: known,
                                 candidates: [(id: "ccc", bsdNames: ["disk7"])], minDiskCount: 2) == nil
              && matchReconnectUnit(expectedID: "aaa", knownIDs: known,
                                    candidates: [(id: "ccc", bsdNames: ["disk7", "disk8"])], minDiskCount: 2) == ["disk7", "disk8"])
        check("reconnect: deadline fallback with minDiskCount 1 matches the single present disk",
              matchReconnectUnit(expectedID: "aaa", knownIDs: known,
                                 candidates: [(id: "aaa", bsdNames: ["disk7"])], minDiskCount: 1) == ["disk7"])
    }

    // --- Update check against a local server ---
    do {
        /// Runs fetchReleases against a server on this Mac that answers one request with `reply`,
        /// then, if `trickle`, one more space every 0.1 s until the other side hangs up.
        func fetch(_ reply: String, trickle: Bool, limit: TimeInterval) -> (result: Result<[ReleaseInfo], Error>?, seconds: TimeInterval) {
            let server = socket(AF_INET, SOCK_STREAM, 0)
            defer { close(server) }
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")   // port 0: any free one
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let ready = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(server, $0, size) == 0 && listen(server, 1) == 0 && getsockname(server, $0, &size) == 0
                }
            }
            guard ready, let url = URL(string: "http://127.0.0.1:\(UInt16(bigEndian: addr.sin_port))/") else { return (nil, 0) }
            Thread.detachNewThread {
                let client = accept(server, nil, nil)
                guard client >= 0 else { return }
                defer { close(client) }
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                var request = [UInt8](repeating: 0, count: 4096)
                _ = recv(client, &request, request.count, 0)
                _ = reply.withCString { send(client, $0, strlen($0), 0) }
                while trickle, send(client, " ", 1, 0) == 1 { usleep(100_000) }
            }
            final class Box: @unchecked Sendable { var result: Result<[ReleaseInfo], Error>? }
            let box = Box(), done = DispatchSemaphore(value: 0), started = Date()
            Task.detached {
                do { box.result = .success(try await fetchReleases(from: url, limit: limit)) } catch { box.result = .failure(error) }
                done.signal()
            }
            guard done.wait(timeout: .now() + 6) == .success else { return (nil, Date().timeIntervalSince(started)) }
            return (box.result, Date().timeIntervalSince(started))
        }
        let quick = fetch("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n[]", trickle: false, limit: 5)
        check("updates: a normal reply is read", (try? quick.result?.get())?.isEmpty == true)
        let slow = fetch("HTTP/1.1 200 OK\r\nContent-Length: 100000\r\n\r\n", trickle: true, limit: 1)
        var timedOut = false
        if case .failure(let e)? = slow.result { timedOut = (e as? URLError)?.code == .timedOut }
        check("updates: a server that trickles is given up on at the limit", timedOut && slow.seconds >= 0.9 && slow.seconds < 4)
    }

    // --- Grouping refresh requests ---
    do {
        /// When refreshes run, for requests at these times with these delays.
        func runs(_ requests: [(at: TimeInterval, delay: TimeInterval)]) -> [TimeInterval] {
            var group = RefreshGroup(), due: TimeInterval?, out: [TimeInterval] = []
            for r in requests {
                if let d = due, d <= r.at { out.append(d); due = nil; group.finish() }
                due = r.at + group.delay(r.delay, now: r.at)
            }
            return out + (due.map { [$0] } ?? [])
        }
        check("refresh: a burst gives one refresh, after it settles", runs([(0, 2), (0.5, 2), (1.5, 2)]) == [3.5])
        check("refresh: separate bursts give one each", runs([(0, 2), (1, 2), (20, 2), (21, 2)]) == [3, 23])
        check("refresh: events every second can't put it off for ever", runs((0...30).map { (TimeInterval($0), 2) }) == [10, 20, 30, 32])
        check("refresh: a shorter delay is kept", runs([(0, 2), (1, 0.5)]) == [1.5] && runs([(5, 0.5)]) == [5.5])
    }

    // --- Event log file ---
    do {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("graid-selftest-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = EventLog(url: dir.appendingPathComponent("events.jsonl"))
        func event(_ n: Int) -> GRAIDEvent { GRAIDEvent(unitID: "u", unitName: "G-RAID", category: .disk, severity: .info, title: "event \(n)", detail: "a \"quoted\", detail") }
        check("log: empty when there's no file", log.load().isEmpty)
        check("log: the first write creates the file", log.append([event(1), event(2)]) && log.load().map(\.title) == ["event 1", "event 2"])
        check("log: later writes add to the end", log.append([event(3)]) && log.load().map(\.title) == ["event 1", "event 2", "event 3"])
        check("log: only the newest are loaded", log.load(limit: 2).map(\.title) == ["event 2", "event 3"] && log.load().count == 3)
        log.append((4...9).map(event))
        check("log: a file past twice the limit is cut back", log.load(limit: 4).map(\.title) == ["event 6", "event 7", "event 8", "event 9"] && log.load().count == 4)
        if let h = try? FileHandle(forWritingTo: log.url) { h.seekToEndOfFile(); h.write(Data("not json\n".utf8)); try? h.close() }
        check("log: a damaged line is skipped", log.load().count == 4)
        check("log: a file that can't be written reports it", !EventLog(url: dir.appendingPathComponent("missing/events.jsonl")).append([event(1)]))
        let csv = EventLog.csv([event(1)])
        check("log: CSV quotes text", csv.hasPrefix("date,device,category,severity,event,detail\n") && csv.contains("\"a \"\"quoted\"\", detail\""))
        // Bytes that aren't UTF-8 cost only their own line.
        func write(_ data: Data) { try? data.write(to: log.url) }
        func bytes() -> Data { (try? Data(contentsOf: log.url)) ?? Data() }
        let bad = Data("{\"title\":\"".utf8) + Data([0xFF, 0xFE]) + Data("\"}\n".utf8)
        log.clear()
        log.append((1...3).map(event))
        let three = bytes()
        write(bad + three + bad)
        check("log: a line that isn't UTF-8 is skipped, the rest load", log.load().map(\.title) == ["event 1", "event 2", "event 3"])
        var flipped = three
        if let at = flipped.range(of: Data("event 2".utf8)) { flipped[at.lowerBound] = 0xFF }
        write(flipped)
        check("log: one invalid byte loses only its event", log.load().map(\.title) == ["event 1", "event 3"])
        // A write cut off by a full disk leaves half a line; the next event must not join it.
        write(three.dropLast(20))
        log.append([event(4)])
        check("log: an event after a cut-off line starts its own line", log.load().map(\.title) == ["event 1", "event 2", "event 4"])
        write(three.dropLast(1))
        log.append([event(4)])
        check("log: a last line missing only its line break is kept", log.load().map(\.title) == ["event 1", "event 2", "event 3", "event 4"])
        // Trimming keeps unreadable lines that are as recent as the events it keeps.
        log.clear()
        log.append((1...6).map(event))
        write(bad + bytes() + bad)
        log.append((7...9).map(event))
        check("log: trimming still returns the newest", log.load(limit: 4).map(\.title) == ["event 6", "event 7", "event 8", "event 9"])
        check("log: trimming keeps a recent unreadable line and drops an old one",
              log.load().count == 4 && bytes().split(separator: 0x0A).filter { Data($0) == bad.dropLast() }.count == 1)
        log.clear()
        check("log: clear removes the file", log.load().isEmpty && !FileManager.default.fileExists(atPath: log.url.path))
    }

    // --- Device error paths (simulated faults) ---
    do {
        let fsim = ControllerSimulator()
        let fdev = Device(simulator: fsim)
        fsim.faults[0x11] = [.refuse(0xE0)]
        let retried = try? fdev.execute(.capabilities)
        check("device: a CRC error is retried and the retry succeeds", retried?.ok == true && retried?.ack == .complete && retried?.reply.count == 0x48 && fsim.faults[0x11] == nil)
        fsim.faults[0x15] = [.refuse(0xE0), .refuse(0xE0), .refuse(0xE0), .refuse(0xE0)]
        let gaveUp = try? fdev.execute(.raidStatus)
        check("device: three failures in a row give up with the status and no reply", gaveUp?.ok == false && gaveUp?.ack == .refused(0xE0) && gaveUp?.reply.isEmpty == true && fsim.faults[0x15]?.count == 1)
        fsim.faults[0x11] = [.refuse(0x33), .refuse(0x33), .refuse(0x33)]
        let unknown = try? fdev.execute(.capabilities)
        check("device: a status outside the known set reads as Invalid Status", unknown?.ok == false && unknown?.ack == .invalid)
        fsim.faults[0x11] = [.refuse(0xFF), .refuse(0xFF), .refuse(0xFF)]
        check("device: fetchAll throws when a read keeps failing", (try? fetchAll(fdev)) == nil)
        fsim.faults = [:]
        fsim.faults[0x17] = [.busy(3)]
        let settled = try? fdev.execute(.diskStatus)
        check("device: waits through 'in process' for the final reply", settled?.ok == true && settled?.ack == .complete && settled?.reply == fsim.disks)
        // The result sector still holds the disk status reply; a controller that stops answering
        // must time out once (no retries), not pass that old reply off as this command's.
        fsim.faults = [0x10: [.drop], 0x11: [.drop]]
        let t0 = Date()
        let timedOut = try? fdev.execute(.identify)
        let waited = Date().timeIntervalSince(t0)
        check("device: no answer is a timeout, tried once", timedOut?.ok == false && timedOut?.ack == .timeout && waited >= 1.4 && waited < 3)
        check("device: discovery ignores a controller that doesn't answer", (try? fetchAll(fdev)) == nil)
        check("device: answers again afterwards", (try? fdev.execute(.identify)).map { $0.ok && $0.ack == .done } == true)
        let missing: Bool = { do { _ = try Device(path: "/nonexistent/graid-selftest"); return false } catch { return "\(error)".contains("cannot open") } }()
        check("device: a path that can't be opened is an error, not a crash", missing)
    }

    // --- Command line ---
    do {
        func parse(_ line: String) -> Arguments? { try? Arguments(line.split(separator: " ").map(String.init)) }
        let a = parse("set-mode raid1 disk4 --name Studio --yes-erase-all-data -v")
        check("cli: options anywhere, positionals in order", a?.positional == ["set-mode", "raid1", "disk4"] && a?.name == "Studio" && a?.eraseConfirmed == true && a?.verbose == true && a?.overwriteConfirmed == false)
        check("cli: defaults", parse("status")?.name == "G-RAID" && parse("status")?.interval == 5 && parse("status")?.from == nil && parse("status")?.simulate == false)
        check("cli: an option without its value is an error, not a disk name", parse("set-mode raid1 --name") == nil && parse("set-mode raid1 --name --yes-erase-all-data") == nil)
        check("cli: numbers are checked", parse("rebuild --from two") == nil && parse("watch-ram --interval fast") == nil && parse("watch-ram --count 0") == nil && parse("rebuild --from 2")?.from == 2)
        check("cli: unknown options are refused", parse("status --jsno") == nil && parse("set-mode raid1 --yes") == nil)
        check("cli: the two confirmations are separate", parse("rebuild --from 1 --yes-erase-all-data")?.overwriteConfirmed == false)
        check("cli: sizes in hex and decimal", parse("firmware-dump --size 0x1F000")?.size == 0x1F000 && parse("firmware-dump --size 4096")?.size == 4096 && parse("firmware-dump --size big") == nil)
        check("cli: disk names", isDiskArgument("disk4") && isDiskArgument("/dev/rdisk12") && !isDiskArgument("disk-notes.bin") && !isDiskArgument("/tmp/disk4.img") && !isDiskArgument("disk4s1"))
        check("cli: BSD name and raw path", bsdName("/dev/rdisk4") == "disk4" && bsdName("rdisk4") == "disk4" && devicePath("disk4") == "/dev/rdisk4" && devicePath("/dev/disk4") == "/dev/rdisk4" && devicePath("/tmp/fake.img") == "/tmp/fake.img")
        check("cli: help is a command", parse("--help")?.command == "--help" && parse("")?.command == nil)
        check("cli: help after a command is help, not a path",
              parse("firmware-dump --help").map { asksForHelp($0.positional) } == true
              && parse("firmware-dump -h").map { asksForHelp($0.positional) } == true
              && parse("firmware-dump out.bin").map { asksForHelp($0.positional) } == false)
    }
    return ok
}


