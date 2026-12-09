// Local notifications for letters that arrive while the window is closed or
// the app is in the background. Delivered by the app itself while it runs:
// no push service, no Apple relay. The body deliberately carries no letter
// text — a lock screen or notification centre must not show it.

import AppKit
import UserNotifications

@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    /// Headless runs (the smoke test) have no NSApplication and must never notify.
    static var muted = false

    func start() {
        UNUserNotificationCenter.current().delegate = self
    }

    /// Whether the user is looking at the app right now.
    private var userIsLooking: Bool {
        guard NSApp != nil else { return true }
        return NSApp.isActive && NSApp.windows.contains { $0.isVisible && $0.isKeyWindow }
    }

    func letterArrived(address: String, name: String) async {
        // The toggle defaults to on; the pane stores it under sp-notify.
        guard !Self.muted, NSApp != nil else { return }
        let enabled = UserDefaults.standard.object(forKey: "sp-notify") as? Bool ?? true
        guard enabled, !userIsLooking else { return }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
        let content = UNMutableNotificationContent()
        content.title = name
        content.body = "New letter"
        content.sound = .default
        content.threadIdentifier = address
        content.userInfo = ["address": address]
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        try? await center.add(req)
    }

    /// Asks for permission the first time a letter is worth notifying about,
    /// so a user who never opened the Notifications pane still gets them.
    func requestIfUndetermined() async {
        guard !Self.muted, NSApp != nil else { return }
        let center = UNUserNotificationCenter.current()
        let s = await center.notificationSettings()
        if s.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
    }

    // A click on a notification brings the app back and opens the letter.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let address = response.notification.request.content.userInfo["address"] as? String
        Task { @MainActor in
            AppDelegate.showMainWindow()
            if let address { appModel.selectedConversation = address }
            completionHandler()
        }
    }

    // While the app is frontmost, a banner is noise.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([])
    }
}
