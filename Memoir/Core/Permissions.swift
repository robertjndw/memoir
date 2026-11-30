import AVFoundation
import AppKit
import Observation
import UserNotifications

/// Privacy permissions the app can read, plus the system audio recording request. That one
/// has no public API to query, so all it tracks is whether this session asked.
@Observable
final class Permissions {
    enum Access: Equatable {
        case notDetermined
        case granted
        case denied
    }

    enum Request: Equatable {
        case notRequested
        case requesting
        /// Says nothing about the answer. If the user answered before, macOS does not ask again.
        case requested
    }

    private(set) var microphone: Access = .notDetermined
    /// Meeting suggestions are system notifications, so without this they never show.
    private(set) var notifications: Access = .notDetermined
    private(set) var calendarGranted = false
    /// EventKit access cannot be told apart as "never asked" versus "denied" through
    /// `CalendarProviding`, so a refused request is remembered for this session.
    private(set) var calendarRefused = false
    private(set) var systemAudio: Request = .notRequested

    @ObservationIgnored private var calendar: (any CalendarProviding)?
    @ObservationIgnored private var requestSystemAudioAccess: (@MainActor () async -> Void)?

    init() {
        refreshMicrophone()
        Task { await refreshNotifications() }
    }

    /// The system audio request comes from `Services` so previews and tests never touch
    /// real audio hardware.
    func bind(calendar: any CalendarProviding, systemAudio: (@MainActor () async -> Void)? = nil) {
        self.calendar = calendar
        requestSystemAudioAccess = systemAudio
        refresh()
    }

    /// Statuses change behind the app's back in System Settings, so call this when the app
    /// becomes active again.
    func refresh() {
        refreshMicrophone()
        Task { await refreshNotifications() }
        calendarGranted = calendar?.hasAccess ?? false
        if calendarGranted { calendarRefused = false }
    }

    private func refreshMicrophone() {
        microphone = switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .granted
        case .notDetermined: .notDetermined
        default: .denied
        }
    }

    func requestMicrophone() async {
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        refreshMicrophone()
    }

    private func refreshNotifications() async {
        notifications = switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral: .granted
        case .notDetermined: .notDetermined
        default: .denied
        }
    }

    func requestNotifications() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        await refreshNotifications()
    }

    func requestCalendar() async {
        guard let calendar else { return }
        let granted = await calendar.requestAccess()
        calendarGranted = granted || calendar.hasAccess
        calendarRefused = !calendarGranted
    }

    func requestSystemAudio() async {
        guard let requestSystemAudioAccess, systemAudio != .requesting else { return }
        systemAudio = .requesting
        await requestSystemAudioAccess()
        systemAudio = .requested
    }

    // MARK: - System Settings

    enum Pane: String {
        case microphone = "Privacy_Microphone"
        case systemAudio = "Privacy_AudioCapture"
        case calendars = "Privacy_Calendars"
    }

    static func open(_ pane: Pane) {
        openSystemSettings("com.apple.preference.security?\(pane.rawValue)")
    }

    /// Notification settings have no privacy pane. They live under the app's own entry.
    static func openNotifications() {
        openSystemSettings("com.apple.Notifications-Settings.extension?id=\(Bundle.main.bundleIdentifier ?? "")")
    }

    static func openSystemSettings(_ path: String) {
        guard let url = URL(string: "x-apple.systempreferences:\(path)") else { return }
        NSWorkspace.shared.open(url)
    }
}
