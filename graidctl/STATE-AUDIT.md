# State machine audit and fix plan (2026-12-04)

## Status (2026-12-04)

All four phases are done on `state-machine-fixes`:

- **Phase A** (destructive commands converge instead of repeating): done (`f5b9aa2..e2fc5c4`). **Hardware check needed before the next release:** repeat one mode change on real hardware, by the user, after a backup.
- **Phase B** (one activity state in the app): done (`92fda3a..9a519da`).
- **Phase C** (one status table): done (`bdb0a33..19163de`).
- **Phase D** (small fixes): done (`0260861..bcc9808`).

Goal: find every state machine in G-RAID Utility and graidctl, list the bugs each one allows, and fix them so illegal states can't be represented.

This audit covers v2.4.0 (`81b57fe`). Three readers split the code: Core and CLI, the app screens, and `AppModel`. Findings marked **verified** were reproduced with a simulator probe or a script. Findings marked **inferred** come from reading the code. CODE-AUDIT.md lists the earlier findings, and none of them are repeated here.

## Hard rules for whoever builds this

- Never talk to real hardware. Never run graidctl against a real disk. Never open `/dev/disk*` or `/dev/rdisk*`. Never use sudo. Never run a destructive `diskutil` command against a real disk.
- Never implement opcodes 0x23 (flash erase), 0x25 (flash write) or 0x51 (write XDATA).
- Test only with `./build.sh`, `build/graidctl selftest`, `--simulate`, `tests/fake_device.sh`, `tests/render_previews.sh` and `tests/erase_disk_image.sh` (throwaway disk images).
- Commit locally on `state-machine-fixes`. Don't push or release.

## What was found

| # | Severity | Bug | Evidence |
|---|---|---|---|
| 1 | High | `Device.execute` retries a mode change or rebuild like a harmless read. A retry can take the previous attempt's reply as its own. Result: the change runs 2 or 3 times and is then reported as failed (`Mode change failed: 0xE0`). A user told "failed" may try again. | verified (simulator: B0 ran 2×, unit became RAID 1, error thrown) |
| 2 | Medium | If the controller resets during that retry, a change that was delivered is reported as an error. `sentOpcode` only describes the latest attempt. | inferred |
| 3 | Medium | CLI `set-mode` and `rebuild` don't re-read the controller after the "Type ERASE/REBUILD" prompt. A drive swapped while the prompt waits gets a payload built from stale state. | inferred |
| 4 | Medium | Cancel, or the notice bar's X, during "Creating volume…" unlocks the app while `diskutil eraseDisk` is still running. Change RAID Mode and Eject come back on mid-erase. Cancelling while the password prompt is open doesn't stop the erase that follows. | inferred, read in `VolumeCreate.swift` |
| 5 | Medium | Mount Again in the menu bar is never disabled, and the Device menu's copy ignores `mounting`. Two mounts can run at once. The first to finish unlocks the app, and the second may report a false failure. | verified (gate script) |
| 6 | Medium | The Replace Drive guide keeps the ticked "erase and copy" confirmation when the step changes. After a drive is reseated or swapped, one click erases. | inferred |
| 7 | Medium | Quitting or closing the window during "Waiting for the G-RAID to reconnect" silently drops the volume step. | inferred |
| 8 | Medium | The replace guide and the rebuild guard read different volume statuses (corrected vs raw). The guide can say "the copy will start" while Rebuild refuses with "The array is Online". | verified (simulator) |
| 9 | Medium | The event log uses the raw volume status. When the controller keeps reporting Online after a RAID 1 loses a drive, or loses both, only "Disk N missing" is logged, never "Array degraded" or "Array broken". | verified (simulator) |
| 10 | Medium | A minimized or hidden window keeps polling every 15 s, so "Let the drives sleep" never takes effect. | inferred |
| 11 | Low | Speed Test from Overview and from the Device menu ignores the busy state. Eject and Unmount stay enabled during a speed test. | verified (gate script) |
| 12 | Low | The change-mode sheet doesn't re-check at step 2. A rebuild that starts while the sheet is open isn't caught. | inferred |
| 13 | Low | Smaller issues: the menu bar's Settings… likely does nothing on macOS 14+. DiskArbitration callbacks stall behind modal alerts. The unlock wait shows even when the service can't run. The rebuild position can read torn values. `watch-ram` never reopens the disk. The unlock daemon probes disks it promised to skip. Individual mode can miss a slow second disk. The simulator's rebuild doesn't model the copy. Move to Trash can run twice. | mixed |

**Root causes behind most of these.** Three shapes produce most of the bugs:

- **Busy state is seven flags.** `isWorking`, `mounting`, `awaitingReadAfterMount`, `waitingForReconnect`, `wakingDrives`, `speedTest` and `message` each track one piece of "what is the app doing". The UI gates 26 call sites with 7 different rules. Only `changeMode` and `refreshNow` refuse to start while busy. Bugs 4, 5, 7 and 11 follow from this.
- **The ack status is a raw byte.** "Success" is defined 6 ways, and every opcode gets the same retry rule. Bugs 1 and 2 follow from this.
- **Status codes are written out 12 times.** Sets like `[2,5,6,8,9]` are spread across 4 files. Bugs 8 and 9 follow from this.

## Plan

Each phase ends with a check that proves it. Phases go in order of risk: phase A changes destructive paths first.

### Phase A: destructive commands converge instead of repeating (bugs 1, 2, 3, 6, 12)

1. **A typed ack.** `readAck` parses the status byte into `enum Ack { done, complete, inProcess, refused(UInt8), timeout, invalid }`. That replaces the six success checks.
2. **A retry policy per command.** Queries keep up to 3 attempts. Mode change (0xB0) is sent **once**. After any reply that isn't success, `performModeChange` re-reads capabilities. If `currentMode` and the name match the payload, the change counts as accepted. If they don't, it reports what the controller says now. It never sends again by itself. A rebuild is checked the same way, against the volume status (Rebuilding) or the target bay (receiving the copy).
3. **Forbidden opcodes can't be built.** `Command`'s memberwise init becomes private, so only the static factories can make commands. 0x23, 0x25 and 0x51 become impossible to build, not merely unimplemented.
4. **CLI re-check.** After the confirmation prompt, `set-mode` and `rebuild` call `fetchAll` again, run `controllerProblem(expectedID:)` and the mode-change or rebuild guard, and build the payload from that fresh read.
5. **Confirmations are tied to what they confirmed.** The Replace Drive confirmation stores `(unit, step, keepSerial, eraseSerial)`, and the Erase button is enabled only while that still matches. Step 2 of the change-mode sheet disables Erase and Switch while the unit is busy or rebuilding, or when the chosen mode is the current one.
6. **Simulator faults per opcode.** Replace the fault flags with `faults: [opcode: [Fault]]`, so that probe P1 (in-process never settles) and probe P2c (refused, then slow reply) become selftests. Model a rebuild in the simulator: status 2, with the target bay receiving the copy.

**Check:** selftest passes, including new tests showing that B0 is sent exactly once in P1 and P2c and that the outcome comes from the re-read. `tests/fake_device.sh` passes. A grep finds no `Command(` outside the factories.

**Hardware:** phase A touches the mode-change path that was confirmed on hardware on 2026-12-03. Before release, the user should repeat one mode change on hardware, after a backup.

### Phase B: one activity state in the app (bugs 4, 5, 7, 11)

1. **One activity enum.** `AppModel.activity: Activity` takes over from `isWorking`, `mounting`, `awaitingReadAfterMount`, `waitingForReconnect` and `wakingDrives`. Its cases: `idle`, `requestingAccess`, `waking`, `ejecting`, `mounting(stage)`, `partitionOp`, `spinCheck`, `changingMode`, `waitingForReconnect(plan)`, `creatingVolume(plan)` and `rebuilding`. Every operation calls `begin(_:) -> Bool` and refuses to start when it returns false. Views read one `canStartOperation`. A running speed test counts as busy for eject, unmount, mode change and rebuild. Delete the old flags in the same change.
2. **Notices carry their own action.** `Notice` gains `action: none | cancelWait | reveal([URL]) | openDiskUtility`. That deletes `suggestDiskUtility`, `revealVolumeURLs` and the precedence ladder in `MainUI`. The X button only hides a notice. Cancel is offered only while waiting for the reconnect. Once an erase has started there is no Cancel, and the app stays busy until the erase returns.
3. **Quit protection.** `applicationShouldTerminate` refuses to quit while the activity is a mode change, a reconnect wait or a volume creation, and it says why. Closing the window doesn't quit while busy.

**Check:** the gate script (move it into `tests/`) shows every operation guarded in the model. Selftest and render_previews pass. New previews cover the waiting state (with Cancel) and the creating state (no Cancel). `tests/erase_disk_image.sh` passes.

### Phase C: one status table (bugs 8, 9, plus event wording)

1. **Typed statuses.** `DiskState` and `VolumeState` wrap the raw codes, with `.unknown(UInt8)` kept for unknown values. They answer `holdsCopy`, `lostCopy`, `receivingCopy`, `setAside`, `rebuildTarget`, `isBusy` and `severity`. One table replaces the 12 hand-written sets.
2. **One parsed unit status.** It computes the corrected volume status once. `rebuildProblem`, `computeReplaceStep`, `UnitSnapshot` (events) and the UI all read it. Events then log "Array degraded" and "Array broken" correctly. They also say "Rebuild resumed" for paused → rebuilding, and "Rebuild finished" for paused → online.

**Check:** a selftest table checks every known code against the old sets, so nothing changes by accident. The probes for bugs 8 and 9 become selftests and pass.

### Phase D: small fixes (bug 10 and the bug 13 list)

- Window presence comes from AppKit (occlusion, hide and unhide), not from the view appearing.
- Settings… in the menu bar uses `openSettings` on macOS 14+.
- DiskArbitration sessions run in common run-loop modes.
- The unlock wait requires the service to be running.
- The rebuild position is read twice and must agree. *Replaced:* a running copy moves between two
  16-byte passes, so they never agreed. Only the top byte (0x04AC) is now read twice, around the
  others (`readRebuildPosition`).
- `watch-ram` reopens the disk by its unique ID after a reset.
- The unlock daemon skips disks over its probe limit.
- Individual mode waits until the expected number of disks is present.
- Move to Trash gets an in-flight flag.

**Check:** selftest, render_previews and fake_device pass.

### Left out on purpose

- **A cross-process lock** between the CLI, the app and the unlock daemon. After phase A, a garbled mode change is refused and re-read instead of resent, so the risk becomes "a command fails" rather than "the wrong command runs". Not worth a lock file now.
- **Checking the three status replies against each other**, the empty bay under an Online RAID 1, and the torn-ack-sector edge case. Each is unproven on hardware or only cosmetic.
- **Reconciling the login item with its preference**, the wrong bay label in the Replace Drive guide after a second fault, and the unlock toggle flicker. All rare. Revisit if they show up.
- **New types where enums already exist:** `ReplaceStep`, `SpeedTest.Stage`, `UnlockService.State` and `UpdateChecker` are already the right shape.
