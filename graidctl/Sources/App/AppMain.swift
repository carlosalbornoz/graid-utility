import AppKit
import SwiftUI

@main
struct GRAIDUtilityApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ObservedObject private var model = AppModel.shared
    @AppStorage(Pref.monitorEnabled) private var monitor = false

    var body: some Scene {
        Window("G-RAID Utility", id: "main") {
            ContentView()
                .environmentObject(model)
        }
        .windowResizability(.contentSize)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Device") {
                Button("Refresh") { model.refreshNow() }
                    .keyboardShortcut("r")
                    .disabled(!model.canStartOperation)
                Divider()
                Button("Eject") { if let u = model.selected { model.eject(u) } }
                    .keyboardShortcut("e")
                    .disabled(!model.canStartOperation || model.phase != .ready || !(model.selected?.hasMountedPartitions ?? false))
                Button("Mount Again") { model.mountAgain() }
                    .disabled(!model.canStartOperation || model.phase != .ejected)
                Menu("Partitions") {
                    if let u = model.selected, model.phase == .ready, !u.partitions.isEmpty {
                        ForEach(u.partitions) { p in
                            let label = p.kind == .volume ? p.name : "\(p.name) (\(p.kind == .system ? "system" : "unreadable"))"
                            if p.isMounted {
                                Button("Unmount \(label)") { model.unmount(p) }
                            } else if p.mountable {
                                Button("Mount \(label)") { model.mount(p) }
                            } else {
                                Text("\(label): can't be mounted")
                            }
                        }
                    } else {
                        Text("No partitions")
                    }
                }
                .disabled(!model.canStartOperation || model.phase != .ready)
                Button("Check Drive Spin State") { model.checkSpinState() }
                    .disabled(!model.canStartOperation || !(model.phase == .ready || model.phase == .ejected))
                Divider()
                Button("Speed Test…") { if let u = model.selected { model.startSpeedTest(u) } }
                    .disabled(!model.canStartOperation || model.speedTest != nil || model.phase != .ready || (model.selected?.writableVolumes.isEmpty ?? true))
                Button("Export Health Report…") { if let u = model.selected { HealthReport.export(unit: u, events: model.recentEvents) } }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                    .disabled(model.phase != .ready)
            }
            CommandGroup(before: .toolbar) {
                ForEach(Array(MainTab.allCases.enumerated()), id: \.element) { i, t in
                    Button(t.rawValue) { model.tab = t }
                        .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
                        .disabled(model.phase != .ready)
                }
                Divider()
            }
            HistoryCommand()
            UpdateCommands()
            SetupCommands()
        }

        Window("Event History", id: "history") {
            HistoryView().environmentObject(model)
        }

        Settings {
            SettingsView().environmentObject(model)
        }

        // Only present while background monitoring is on.
        MenuBarExtra(isInserted: $monitor) {
            MenuBarContent().environmentObject(model)
        } label: {
            MenuBarIcon().environmentObject(model)
        }
    }
}

struct HistoryCommand: Commands {
    @Environment(\.openWindow) private var openWindow
    var body: some Commands {
        CommandGroup(before: .windowArrangement) {
            Button("Event History") { openWindow(id: "history") }
                .keyboardShortcut("y")
            Divider()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var showingQuitAlert = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        Pref.register()
        SetupState.skipForExistingUsers()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Handle the Quit Apple event ourselves so we can see who sent it (SwiftUI doesn't pass
        // applicationShouldTerminate on, and by willTerminate the event is gone). ⌘Q and the
        // Quit menu item don't come through here.
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleQuit(_:reply:)),
                                                     forEventClass: AEEventClass(kCoreEventClass), andEventID: AEEventID(kAEQuitApplication))
        Task { @MainActor in
            SetupState.shared.start()
            AppModel.shared.start()
            UpdateChecker.shared.start()
        }
    }

    @MainActor
    @objc func handleQuit(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        if SetupState.quitCameFromSystemSettings(event),
           AppModel.shared.activity.quitProtection == nil,
           !SetupState.openAgainAfterExit() {
            let alert = NSAlert()
            alert.messageText = "G-RAID Utility couldn't reopen itself"
            alert.informativeText = "Full Disk Access applies the next time it starts. Open G-RAID Utility again from the Applications folder."
            alert.runModal()
        }
        NSApp.terminate(nil)
    }

    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let reason = AppModel.shared.activity.quitProtection else { return .terminateNow }
        guard !showingQuitAlert else { return .terminateCancel }
        showingQuitAlert = true
        defer { showingQuitAlert = false }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = reason.title
        alert.informativeText = reason.detail
        if reason.allowQuitAnyway {
            alert.addButton(withTitle: "Keep Waiting")
            alert.addButton(withTitle: "Quit Anyway")
        } else {
            alert.addButton(withTitle: "OK")
        }
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if reason.allowQuitAnyway && response == .alertSecondButtonReturn {
            // Re-check after the modal loop: volume creation may have begun while the alert was up.
            if let current = AppModel.shared.activity.quitProtection, !current.allowQuitAnyway {
                let followUp = NSAlert()
                followUp.alertStyle = .warning
                followUp.messageText = current.title
                followUp.informativeText = current.detail
                followUp.addButton(withTitle: "OK")
                followUp.runModal()
                return .terminateCancel
            }
            AppModel.shared.reconnectTask?.cancel()
            return .terminateNow
        }
        return .terminateCancel
    }

    /// With background monitoring on, closing the window keeps the app running in the menu bar.
    /// Stay open while busy too, so closing the window doesn't drop an active operation.
    @MainActor
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !Pref.monitor && !AppModel.shared.isBusy
    }
}
