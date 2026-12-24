// A notification when something that takes long is over, for when the user went on with something else.

import AppCore
import AppKit
import UserNotifications

struct Notice: Equatable { var title, body: String }

/// The drive a notice is about, well enough to know it again: something else can be in its place by the time of the click.
struct Subject {
    /// nil: a rescue.
    var drive: DriveInfo?
    var rescue: UUID?
    /// Of a self-test.
    var report: URL?
}

@MainActor protocol Notifier: AnyObject {
    /// macOS asks the user the first time.
    func prepare()
    func tell(_ notice: Notice, about subject: Subject)
}

@MainActor final class Announcer: NSObject, Notifier, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()
    /// Called when the user clicks a notification.
    var opened: ((Subject) -> Void)?
    /// By notification. Kept here, because what tells drives apart is nothing to leave in Notification Center.
    private var subjects: [String: Subject] = [:]

    override init() {
        super.init()
        center.delegate = self
    }

    func prepare() { center.requestAuthorization(options: [.alert, .sound]) { _, _ in } }

    func tell(_ notice: Notice, about subject: Subject) {
        guard !NSApp.isActive else { return }            // it's on screen already
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        content.sound = .default
        let id = UUID().uuidString
        subjects[id] = subject
        center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    /// Whether macOS lets them through; true as long as it hasn't asked.
    static func allowed() async -> Bool {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus != .denied
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let id = response.notification.request.identifier
        await MainActor.run {
            NSApp.activate(ignoringOtherApps: true)
            // Not known if macsmart was quit since. Then the click just opens it.
            if let subject = subjects.removeValue(forKey: id) { opened?(subject) }
        }
    }
}
