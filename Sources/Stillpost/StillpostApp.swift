// Stillpost for macOS. The SwiftUI scene wires the WhatsApp-shaped
// shell; the model and the core do the rest.

import AppKit
import SwiftUI
import SPCore

@MainActor let appModel = AppModel()

/// macOS lifecycle: closing the last window must not orphan the app. A
/// dock click after the window is closed re-shows it instead of leaving
/// a running app with nothing to activate.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldHandleReopen(_ application: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            // SwiftUI keeps the closed window alive (never released);
            // bring the main window back to front.
            if let win = application.windows.first(where: { $0.contentViewController != nil }) {
                win.setIsVisible(true)
                win.makeKeyAndOrderFront(nil)
            }
            application.activate(ignoringOtherApps: false)
        }
        return true
    }
}

struct StillpostApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup("Stillpost") {
            RootView(model: appModel)
                .frame(minWidth: 760, minHeight: 520)
                .onOpenURL { appModel.acceptPairLink($0); appModel.acceptAddressLink($0) }
        }
        .defaultSize(width: 1180, height: 780)
        .commands {
            // Settings… lands on the in-app settings pane (⌘,).
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    appModel.railTab = 2
                    appModel.settingsCategory = "profile"
                }
                .keyboardShortcut(",")
            }
            CommandGroup(after: .newItem) {
                Button("New Chat…") { appModel.railTab = 0 }
                    .keyboardShortcut("n")
                Divider()
                Button("Export Backup…") {
                    appModel.railTab = 2
                    appModel.settingsCategory = "backup"
                }
                Button("Restore from Backup…") {
                    appModel.railTab = 2
                    appModel.settingsCategory = "backup"
                }
            }
            CommandMenu("Chats") {
                Button("Chats") { appModel.railTab = 0 }
                    .keyboardShortcut("1")
                Button("Settings") { appModel.railTab = 2 }
                    .keyboardShortcut("2")
                Divider()
                Button("Profile") { appModel.railTab = 2; appModel.settingsCategory = "profile" }
                Button("Devices") { appModel.railTab = 2; appModel.settingsCategory = "devices" }
                Button("Notifications") { appModel.railTab = 2; appModel.settingsCategory = "notifications" }
                Button("Preferences") { appModel.railTab = 2; appModel.settingsCategory = "preferences" }
                Button("Blocked") { appModel.railTab = 2; appModel.settingsCategory = "blocked" }
                Button("Backup") { appModel.railTab = 2; appModel.settingsCategory = "backup" }
                Button("Relay") { appModel.railTab = 2; appModel.settingsCategory = "relay" }
                Button("About") { appModel.railTab = 2; appModel.settingsCategory = "about" }
            }
        }
    }
}

extension String {
    /// Fingerprint layout: groups of four, six per row.
    func grouped() -> String {
        var out: [String] = []
        var i = startIndex
        while i < endIndex {
            let j = index(i, offsetBy: 4, limitedBy: endIndex) ?? endIndex
            out.append(String(self[i..<j]))
            i = j
        }
        var lines: [String] = []
        for k in stride(from: 0, to: out.count, by: 6) {
            lines.append(out[k..<min(k + 6, out.count)].joined(separator: " "))
        }
        return lines.joined(separator: "\n")
    }
}
