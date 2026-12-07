import AppKit
import SwiftData
import SwiftUI
import os

@main
struct MemoirApp: App {
    @State private var model = AppModel.shared
    @State private var updater = Updater(model: AppModel.shared)
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuBarView()
                .environment(model)
                .modelContainer(model.container)
        } label: {
            MenuBarLabel()
                .environment(model)
        }
        .menuBarExtraStyle(.window)

        Window("Memoir", id: AppModel.WindowID.library) {
            LibraryView()
                .environment(model)
                .regularAppWindow(model)
        }
        .modelContainer(model.container)
        .defaultSize(width: 1080, height: 700)
        .commands {
            MeetingMenuCommands()
            LibraryMenuCommands()
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { updater.checkForUpdates() }
                    .disabled(!Updater.isEnabled || !updater.canCheckForUpdates)
            }
        }
        .defaultLaunchBehavior(.suppressed)

        Window("Welcome to Memoir", id: AppModel.WindowID.onboarding) {
            OnboardingView()
                .environment(model)
                .regularAppWindow(model)
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
        .defaultLaunchBehavior(model.settings.hasCompletedOnboarding ? .suppressed : .presented)

        Settings {
            SettingsView()
                .environment(model)
                .environment(updater)
                .regularAppWindow(model)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    #if DEBUG
    // Debug builds are not LSUIElement, because Xcode previews never finish launching an
    // agent app. Outside of previews they turn into one here, so running from Xcode still
    // behaves like the shipped menu bar app. It has to be after launch: SwiftUI sets the
    // policy from Info.plist during launch and would undo an earlier change.
    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !ProcessInfo.processInfo.isRunningForPreviews else { return }
        NSApp.setActivationPolicy(.accessory)
    }
    #endif

    // Launching the app again from Finder or Spotlight while it runs ends up here. There's no
    // Dock icon to click, so treat it like one.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows {
            AppModel.shared.openLibrary()
        }
        return true
    }

    // Every way of quitting ends up here: the menu bar window, the Dock, the app menu, an
    // update relaunch and logging out. Quitting mid-recording would drop the audio mix and the
    // tail of the transcript, so the recording is finalized first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let model = AppModel.shared
        guard model.recordingState != .idle else {
            // A rename or a ticked action item right before quitting may not have been
            // autosaved yet.
            try? model.context.save()
            return .terminateNow
        }
        Task {
            await model.finishRecording()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

extension AppModel {
    /// The one live instance. Under test and in Xcode previews the engines are inert and the
    /// store is in memory, so neither touches real recordings or hardware. Previews launch the
    /// whole app, and starting the real engines there stalls the launch until it times out.
    static let shared: AppModel = {
        let isTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.isRunningForPreviews
        let model = AppModel(
            settings: AppSettings(),
            container: .memoir(inMemory: isTesting),
            services: isTesting ? .inert : .live
        )
        if !isTesting {
            model.activate()
            #if DEBUG
            model.runDebugRecordingIfRequested()
            #endif
        }
        return model
    }()

    #if DEBUG
    /// End-to-end smoke test without touching the UI:
    /// `Memoir -debugAutoRecordSeconds 15` records for that long, then stops and logs the result.
    /// `-debugOpenLibrary YES` opens the Library window at launch.
    /// `-debugSuggestApp com.tinyspeck.slackmacgap` shows a meeting suggestion for that app.
    private func runDebugRecordingIfRequested() {
        if let bundleID = UserDefaults.standard.string(forKey: "debugSuggestApp") {
            Task {
                // The status item needs a moment to land in the menu bar.
                try? await Task.sleep(for: .seconds(2))
                let name = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
                    .map { FileManager.default.displayName(atPath: $0.path(percentEncoded: false)) }
                debugSuggest(MeetingSuggestion(kind: .start, appName: name ?? bundleID, bundleID: bundleID))
            }
        }
        if UserDefaults.standard.bool(forKey: "debugOpenLibrary") {
            Task {
                try? await Task.sleep(for: .seconds(1))
                openLibrary()
            }
        }
        let seconds = UserDefaults.standard.double(forKey: "debugAutoRecordSeconds")
        guard seconds > 0 else { return }
        let log = Logger(subsystem: "Memoir", category: "Debug")
        Task {
            try? await Task.sleep(for: .seconds(1))
            await startRecording()
            log.info("debug recording unavailable=\(String(describing: self.unavailableSources), privacy: .public) error=\(self.errorMessage ?? "none", privacy: .public)")
            guard let id = recordingMeetingID else { return }
            var peak = AudioLevels()
            for _ in 0..<Int(seconds * 10) {
                try? await Task.sleep(for: .milliseconds(100))
                peak.microphone = max(peak.microphone, levels.microphone)
                peak.system = max(peak.system, levels.system)
            }
            log.info("debug peak levels mic=\(peak.microphone) system=\(peak.system)")
            await stopRecording()
            guard let meeting = meeting(with: id) else { return }
            log.info("debug recording done duration=\(meeting.duration) hasAudio=\(meeting.hasAudio) lines=\(meeting.segments.count)")
            for line in meeting.sortedLines {
                log.info("debug line [\(line.start, format: .fixed(precision: 1))-\(line.end, format: .fixed(precision: 1))] \(line.label, privacy: .public): \(line.text, privacy: .public)")
            }
        }
    }
    #endif
}

extension ProcessInfo {
    /// Xcode previews launch the whole app and wait for it to finish launching as a regular
    /// app. Turning it into an agent app at any point during that launch stalls the preview
    /// until it times out.
    var isRunningForPreviews: Bool {
        environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
    }
}

extension ModelContainer {
    /// Opens the library, or asks the user what to do when it cannot be opened: a damaged file
    /// or one written by a newer version would otherwise stop the app at every launch.
    ///
    /// Runs before the app has finished launching, so the alerts are modal and the only way
    /// out other than a fresh store is to quit.
    static func openMemoirStore() -> ModelContainer {
        let error: any Error
        do {
            return try memoirOnDisk()
        } catch let openError {
            error = openError
        }
        Logger(subsystem: "Memoir", category: "Store").error("Could not open the store: \(error)")

        let app = NSApplication.shared
        // An agent app's alert would otherwise open behind whatever is frontmost.
        app.activate()
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = String(localized: "Memoir can't open its library")
        alert.informativeText = String(localized: """
            \(error.localizedDescription)

            You can start with an empty library. The current one is not deleted: it is renamed \
            and kept in the same folder, and your recordings' audio files stay where they are.
            """)
        alert.addButton(withTitle: String(localized: "Start with an Empty Library"))
        alert.addButton(withTitle: String(localized: "Quit"))
        guard alert.runModal() == .alertFirstButtonReturn else { exit(EXIT_SUCCESS) }

        do {
            let aside = try moveMemoirStoreAside()
            Logger(subsystem: "Memoir", category: "Store").notice("Moved the store aside to \(aside.path, privacy: .public)")
            return try memoirOnDisk()
        } catch {
            let failure = NSAlert()
            failure.alertStyle = .critical
            failure.messageText = String(localized: "Memoir can't create a new library")
            failure.informativeText = error.localizedDescription
            failure.addButton(withTitle: String(localized: "Quit"))
            failure.runModal()
            exit(EXIT_FAILURE)
        }
    }
}

private struct RegularAppWindow: ViewModifier {
    let model: AppModel

    func body(content: Content) -> some View {
        content
            .onAppear { model.regularWindowAppeared() }
            .onDisappear { model.regularWindowDisappeared() }
    }
}

extension View {
    /// Gives the agent app a Dock icon and main menu for as long as this window is open.
    func regularAppWindow(_ model: AppModel) -> some View {
        modifier(RegularAppWindow(model: model))
    }
}

/// The menu bar icon. It is the only view that exists for the whole lifetime of the app, so it
/// also hands the `openWindow` action to the model for use outside of views.
struct MenuBarLabel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    @State private var now = Date.now

    var body: some View {
        Group {
            if model.isRecording, let start = model.recordingStartDate {
                Image(nsImage: recordingImage(elapsed: now.timeIntervalSince(start)))
            } else {
                Image(systemName: needsAttention ? "waveform.badge.exclamationmark" : "waveform")
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .onAppear {
            model.openWindow = { id in openWindow(id: id) }
        }
        // Driven by state instead of TimelineView, which isn't guaranteed to update in a MenuBarExtra label.
        .task(id: model.isRecording) {
            while model.isRecording, !Task.isCancelled {
                now = .now
                // Sleep until the next full second of the recording. A flat 1s sleep drifts, and
                // the timer would now and then skip or repeat a second (and stutter the blink).
                let elapsed = model.recordingStartDate.map { now.timeIntervalSince($0) } ?? 0
                let untilNextSecond = 1 - elapsed.truncatingRemainder(dividingBy: 1)
                try? await Task.sleep(for: .seconds(untilNextSecond + 0.01))
            }
        }
    }

    /// MenuBarExtra ignores `.monospacedDigit()` on a label's Text, so the timer changed width
    /// every second and the item jumped around. Rendering glyph and timer into one image keeps the
    /// digits fixed-width. It has to be one image, a second one gets dropped. That costs us
    /// `.symbolEffect(.pulse)`, and faking a smooth pulse means redrawing many times a second, so
    /// the glyph blinks with the timer instead.
    private func recordingImage(elapsed: TimeInterval) -> NSImage {
        let dimmed = !reduceMotion && Int(elapsed) % 2 == 1
        let content = HStack(spacing: 4) {
            Image(systemName: recordingGlyph)
                .opacity(dimmed ? 0.35 : 1)
            Text(LibraryFormat.timecode(elapsed))
                .monospacedDigit()
        }
        .font(Font(NSFont.menuBarFont(ofSize: 0)))

        let renderer = ImageRenderer(content: content)
        renderer.scale = displayScale
        let image = renderer.nsImage ?? NSImage()
        // Template so it follows the menu bar's light/dark appearance. Colour is ignored anyway,
        // which is why state is shown by glyph and blink.
        image.isTemplate = true
        return image
    }

    /// The popover is closed during a meeting, so the icon is the one place a problem with
    /// the recording can show without a notification. Colour is ignored, hence a glyph.
    private var needsAttention: Bool { model.errorMessage != nil }

    private var recordingGlyph: String {
        if needsAttention { return "exclamationmark.triangle.fill" }
        return model.isMicrophoneMuted ? "mic.slash.circle.fill" : "record.circle.fill"
    }

    private var accessibilityLabel: LocalizedStringKey {
        guard model.isRecording else {
            return needsAttention ? "Memoir, needs attention" : "Memoir"
        }
        if needsAttention { return "Memoir, recording, needs attention" }
        return model.isMicrophoneMuted ? "Memoir, recording, microphone muted" : "Memoir, recording"
    }
}

#if DEBUG
#Preview("Problem while idle") {
    @Previewable @State var model = AppModel.preview(hasCompletedOnboarding: true) {
        $0.errorMessage = "Memoir could not save the audio of this recording."
    }
    MenuBarLabel()
        .environment(model)
        .padding()
}

#Preview("Problem while recording") {
    @Previewable @State var model = AppModel.preview(hasCompletedOnboarding: true) {
        $0.simulateRecording(Meeting(title: "Weekly Sync"))
        $0.errorMessage = "Memoir could not save the microphone audio."
    }
    MenuBarLabel()
        .environment(model)
        .padding()
}
#endif
