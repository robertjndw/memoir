import UserNotifications
import os

/// Tells the user about a recording problem with a system notification, because the menu bar
/// popover that shows `errorMessage` is closed for the whole meeting.
///
/// It has no delegate of its own: `MeetingNotificationPresenter` is the center's delegate, so
/// banners already show while Memoir is frontmost, and a click on one of these is answered by
/// removing it. Suggestion handling only ever removes its own ids, and the launch-time sweep
/// runs long before a recording can fail.
final class RecordingAlertNotifier: RecordingAlertPresenting {
    private let center = UNUserNotificationCenter.current()
    private let log = Logger(subsystem: "Memoir", category: "Notifications")

    func show(_ message: String) {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Memoir recording problem")
        content.body = message
        content.threadIdentifier = "recording-problems"
        content.sound = .default
        content.interruptionLevel = .active
        // A fresh id per alert: a repeat of the same text is a new event, not an update.
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)

        Task {
            guard await authorize() else {
                log.notice("Notifications are not allowed, dropping a recording alert")
                return
            }
            do {
                try await center.add(request)
            } catch {
                log.error("Could not post a recording alert: \(error)")
            }
        }
    }

    private func authorize() async -> Bool {
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .notDetermined:
            return (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        case .denied:
            return false
        @unknown default:
            return false
        }
    }
}
