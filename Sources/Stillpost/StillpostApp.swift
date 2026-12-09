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
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in Notifier.shared.start() }
    }

    func applicationShouldHandleReopen(_ application: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { Self.showMainWindow() }
        return true
    }

    /// Brings the main window back: an existing (hidden, miniaturised or
    /// closed-but-retained) window first; if SwiftUI released it on close,
    /// ask the WindowGroup for a fresh one. Either way the app activates,
    /// so a Dock click always ends with a window in front.
    /// Set by the scene: opens a fresh main window.
    @MainActor static var openMain: (() -> Void)?

    @MainActor static func showMainWindow() {
        NSApp.setActivationPolicy(.regular)
        // The window SwiftUI keeps after the close button is an inert shell
        // (canBecomeMain = false), so showing it does nothing. Use a real
        // window if one exists; otherwise ask the scene for a new one.
        if let win = NSApp.windows.first(where: { !($0 is NSPanel) && $0.canBecomeMain }) {
            if win.isMiniaturized { win.deminiaturize(nil) }
            win.makeKeyAndOrderFront(nil)
        } else if let open = openMain {
            open()
        }
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// Hands the scene's openWindow action to the AppDelegate.
private struct OpenMainHook: ViewModifier {
    @Environment(\.openWindow) private var openWindow
    func body(content: Content) -> some View {
        content.onAppear { AppDelegate.openMain = { openWindow(id: "main") } }
    }
}

struct StillpostApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup("Stillpost", id: "main") {
            RootView(model: appModel)
                .frame(minWidth: 760, minHeight: 520)
                .modifier(OpenMainHook())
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
