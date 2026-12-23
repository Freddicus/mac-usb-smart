// A notification when something that takes long is over, for when the user went on with something else.

import AppKit
import UserNotifications

struct Notice: Equatable { var title, body: String }

@MainActor protocol Notifier: AnyObject {
    /// macOS asks the user the first time.
    func prepare()
    func tell(_ notice: Notice, about drive: UInt64)
}

@MainActor final class Announcer: NSObject, Notifier, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()
    /// Called with the drive when the user clicks a notification.
    var opened: ((UInt64) -> Void)?

    override init() {
        super.init()
        center.delegate = self
    }

    func prepare() { center.requestAuthorization(options: [.alert, .sound]) { _, _ in } }

    func tell(_ notice: Notice, about drive: UInt64) {
        guard !NSApp.isActive else { return }            // it's on screen already
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        content.sound = .default
        content.userInfo = ["drive": NSNumber(value: drive)]
        center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    /// Whether macOS lets them through; true as long as it hasn't asked.
    static func allowed() async -> Bool {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus != .denied
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let drive = (response.notification.request.content.userInfo["drive"] as? NSNumber)?.uint64Value else { return }
        await MainActor.run {
            NSApp.activate(ignoringOtherApps: true)
            opened?(drive)
        }
    }
}
