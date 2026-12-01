import AppKit
import SwiftUI

struct OnboardingView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    enum Step: Int, CaseIterable {
        case welcome, audio, meetingSuggestions, speech, languageModel, customModel, ready
    }

    /// The steps this run goes through. The server details only come up for a custom model.
    private var steps: [Step] {
        Step.allCases.filter { $0 != .customModel || model.settings.intelligenceProvider == .custom }
    }

    @State private var step: Step
    @State private var goingForward = true
    @State private var permissions = Permissions()
    @State private var speech = SpeechModelController()

    /// Previews start further in. The app always starts at the welcome.
    init(startingAt step: Step = .welcome) {
        _step = State(initialValue: step)
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                content
                    .id(step)
                    .transition(transition)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            footer
        }
        .frame(width: 560, height: 620)
        // A granted permission swaps its button for the checkmark instead of popping in.
        .animation(.smooth(duration: 0.3), value: permissions.microphone)
        .animation(.smooth(duration: 0.3), value: permissions.systemAudio)
        .animation(.smooth(duration: 0.3), value: permissions.calendarGranted)
        .animation(.smooth(duration: 0.3), value: permissions.calendarRefused)
        .animation(.smooth(duration: 0.3), value: permissions.notifications)
        .animation(.smooth(duration: 0.3), value: speech.status)
        .animation(.smooth(duration: 0.3), value: model.settings.intelligenceProvider)
        .sensoryFeedback(.success, trigger: grantedCount)
        .task {
            permissions.bind(calendar: model.services.calendar, systemAudio: model.services.requestSystemAudioAccess)
        }
        .task(id: model.settings.localeIdentifier) {
            await speech.refresh(locale: model.settings.transcriptionLocale, using: model.services.speechModels)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissions.refresh()
        }
    }

    /// Counts up as permissions are granted or requested and the model finishes installing.
    private var grantedCount: Int {
        [
            permissions.microphone == .granted,
            permissions.systemAudio == .requested,
            permissions.calendarGranted,
            permissions.notifications == .granted,
            speech.status == .installed,
        ]
        .count { $0 }
    }

    private var transition: AnyTransition {
        if reduceMotion { return .opacity }
        let edge: Edge = goingForward ? .trailing : .leading
        let opposite: Edge = goingForward ? .leading : .trailing
        return .asymmetric(
            insertion: .move(edge: edge).combined(with: .opacity),
            removal: .move(edge: opposite).combined(with: .opacity)
        )
    }

    private func go(_ delta: Int) {
        let steps = steps
        guard let index = steps.firstIndex(of: step), steps.indices.contains(index + delta) else { return }
        let next = steps[index + delta]
        goingForward = delta > 0
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) {
            step = next
        }
    }

    // MARK: - Steps

    @ViewBuilder private var content: some View {
        switch step {
        case .welcome:
            StepLayout(
                hero: { AppIconHero() },
                title: "Welcome to Memoir",
                message: "Meeting notes without the note-taking."
            ) {
                VStack(alignment: .leading, spacing: 16) {
                    point("person.2.wave.2.fill", "Records both sides", "Your microphone and the other participants, kept as separate voices.")
                    point("text.quote", "Transcribes and summarizes on this Mac", "Apple's on-device speech and language models do the work.")
                    point("lock.shield.fill", "Nothing leaves your device", "No accounts and no uploads, unless you bring a language model of your own.")
                }
            }

        case .audio:
            StepLayout(
                symbol: "waveform",
                title: "Recording Audio",
                message: "Memoir records your voice and the other participants as separate sources, so it needs access to both."
            ) {
                VStack(alignment: .leading, spacing: 20) {
                    AccessRow(
                        symbol: "mic.fill",
                        title: "Your voice",
                        detail: "The microphone captures what you say in a meeting."
                    ) {
                        microphoneAccess
                    }
                    AccessRow(
                        symbol: "speaker.wave.3.fill",
                        title: "Other people's voices",
                        detail: "Memoir records the audio playing on your Mac to hear the other participants."
                    ) {
                        systemAudioAccess
                    }
                }
            }

        case .meetingSuggestions:
            StepLayout(
                symbol: "calendar.badge.clock",
                title: "Meeting Suggestions",
                message: "Optional. Memoir can suggest recording when a meeting starts."
            ) {
                VStack(alignment: .leading, spacing: 20) {
                    AccessRow(
                        symbol: "calendar",
                        title: "Your calendar",
                        detail: "Notices when a meeting starts and names the recording after the event."
                    ) {
                        calendarAccess
                    }
                    AccessRow(
                        symbol: "bell.badge.fill",
                        title: "Notifications",
                        detail: "Suggestions arrive as a notification you can answer with one click."
                    ) {
                        notificationAccess
                    }
                }
            }

        case .speech:
            StepLayout(
                symbol: "character.bubble.fill",
                title: "Speech Model",
                message: "Transcription uses a language model that is stored on this Mac."
            ) {
                speechContent
            }

        case .languageModel:
            StepLayout(
                hero: { SymbolHero(name: "sparkles", style: AnyShapeStyle(IntelligencePalette.linear)) },
                title: "Summaries and Chat",
                message: "Choose what writes your summaries and answers your questions. You can change this later in Settings."
            ) {
                VStack(spacing: 10) {
                    choice(.appleIntelligence, "apple.intelligence", "Apple Intelligence", appleIntelligenceLine)
                    choice(.custom, "server.rack", "Your own model", "Any OpenAI-compatible server, such as OpenAI, Ollama or LM Studio. Transcripts are sent to it.")
                    choice(.off, "text.badge.xmark", "No summaries", "Memoir only records and transcribes.")
                }
            }

        case .customModel:
            StepLayout(
                symbol: "server.rack",
                title: "Your Model",
                message: "Tell Memoir where your model runs. Recordings stay on this Mac. Transcripts, meeting titles and attendee names are sent to this server."
            ) {
                VStack(spacing: 6) {
                    Form {
                        CustomModelFields(settings: model.settings, showsContextWindow: false)
                    }
                    .formStyle(.grouped)
                    .scrollDisabled(true)
                    .fixedSize(horizontal: false, vertical: true)
                    // The form has its own margins. StepLayout centers text, which would
                    // center the form's labels and values too.
                    .padding(.horizontal, -20)
                    .multilineTextAlignment(.leading)

                    Text("You can also skip this and finish it in Settings > Intelligence.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

        case .ready:
            StepLayout(
                symbol: "checkmark.circle.fill",
                title: "You're Ready",
                message: "Memoir lives in the menu bar. Click its icon to start a recording or open your library."
            ) {
                VStack(alignment: .leading, spacing: 16) {
                    point("sparkles", "Summaries and chat", intelligenceLine, style: AnyShapeStyle(IntelligencePalette.linear))
                    point("person.wave.2.fill", "Tell people they are being recorded", "Laws on recording consent vary, so let participants know.")
                }
            }
        }
    }

    @ViewBuilder private var speechContent: some View {
        let locale = model.settings.transcriptionLocale
        VStack(spacing: 10) {
            Text(localizedName(of: locale))
                .font(.headline)
            switch speech.status {
            case nil:
                ProgressView().controlSize(.small)
            case .installed:
                GrantedBadge(text: "Ready for transcription")
            case .unsupported:
                Text("This language is not supported for on-device transcription. You can pick another in Settings later.")
                    .foregroundStyle(.secondary)
            case .downloading:
                VStack(spacing: 6) {
                    if let progress = speech.progress {
                        ProgressView(value: progress)
                            .frame(width: 220)
                            .accessibilityLabel("Download progress")
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Text("Downloading. You can continue while this finishes.")
                        .foregroundStyle(.secondary)
                }
            case .notInstalled:
                Button("Download Speech Model") {
                    speech.download(locale: locale, using: model.services.speechModels)
                }
                .controlSize(.large)
            }
            if let failure = speech.failure {
                Text(failure)
                    .font(.callout)
                    .foregroundStyle(.red)
            }
        }
    }

    /// Detail text of the Apple Intelligence card. Its state is only known while it is the
    /// selected model, so that is when a Mac that cannot use it says so.
    private var appleIntelligenceLine: String {
        guard model.settings.intelligenceProvider == .appleIntelligence else {
            return "Runs on this Mac. Nothing is sent anywhere."
        }
        return switch model.intelligenceAvailability {
        case .deviceNotEligible: "Not supported on this Mac."
        case .appleIntelligenceNotEnabled: "Runs on this Mac. Turn on Apple Intelligence in System Settings to use it."
        case .modelNotReady: "Runs on this Mac. It is still getting ready, and summaries will work once it finishes."
        case .available, .turnedOff, .notConfigured: "Runs on this Mac. Nothing is sent anywhere."
        }
    }

    private func choice(_ provider: IntelligenceProvider, _ symbol: String, _ title: LocalizedStringKey, _ detail: String) -> some View {
        ChoiceRow(
            symbol: symbol,
            title: title,
            detail: LocalizedStringResource(stringLiteral: detail),
            isSelected: model.settings.intelligenceProvider == provider
        ) {
            model.settings.intelligenceProvider = provider
        }
    }

    private var intelligenceLine: String {
        switch model.intelligenceAvailability {
        case .available:
            model.settings.intelligenceProvider == .custom
                ? "Your own model writes summaries and answers questions."
                : "Apple Intelligence is available. Summaries and chat run on this Mac."
        case .appleIntelligenceNotEnabled: "Apple Intelligence is turned off. Enable it in System Settings to get summaries."
        case .modelNotReady: "Apple Intelligence is still preparing. Summaries will work once it finishes."
        case .deviceNotEligible: "Apple Intelligence is not supported on this Mac. Recording and transcripts still work, and you can use a model of your own in Settings."
        case .turnedOff: "Turned off. You can choose a language model in Settings."
        case .notConfigured: "Your own model is not set up yet. Finish it in Settings."
        }
    }

    private func point(
        _ symbol: String,
        _ title: LocalizedStringKey,
        _ detail: LocalizedStringResource,
        style: AnyShapeStyle = AnyShapeStyle(.tint)
    ) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(style)
                .frame(width: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // StepLayout centers its detail text, which would center wrapped lines here.
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func point(
        _ symbol: String,
        _ title: LocalizedStringKey,
        _ detail: String,
        style: AnyShapeStyle = AnyShapeStyle(.tint)
    ) -> some View {
        point(symbol, title, LocalizedStringResource(stringLiteral: detail), style: style)
    }

    // MARK: - Access

    @ViewBuilder private var microphoneAccess: some View {
        switch permissions.microphone {
        case .granted:
            GrantedBadge(text: "Microphone access allowed")
        case .notDetermined:
            Button("Allow Microphone Access") { Task { await permissions.requestMicrophone() } }
        case .denied:
            turnedOff("Access is turned off. You can allow it in System Settings.") {
                Permissions.open(.microphone)
            }
        }
    }

    /// macOS does not let apps read this answer, so after asking the row only says that it asked.
    @ViewBuilder private var systemAudioAccess: some View {
        if permissions.systemAudio == .requested {
            VStack(alignment: .leading, spacing: 6) {
                Text("Requested. If macOS did not ask, you answered it before. You can review it in Privacy & Security.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open System Settings") { Permissions.open(.systemAudio) }
                    .buttonStyle(.link)
            }
        } else {
            Button("Allow System Audio Recording") { Task { await permissions.requestSystemAudio() } }
                .disabled(permissions.systemAudio == .requesting)
        }
    }

    @ViewBuilder private var calendarAccess: some View {
        if permissions.calendarGranted {
            GrantedBadge(text: "Calendar access allowed")
        } else if permissions.calendarRefused {
            turnedOff("Access is turned off. You can allow it in System Settings, or skip this step.") {
                Permissions.open(.calendars)
            }
        } else {
            Button("Allow Calendar Access") { Task { await permissions.requestCalendar() } }
        }
    }

    @ViewBuilder private var notificationAccess: some View {
        switch permissions.notifications {
        case .granted:
            GrantedBadge(text: "Notifications allowed")
        case .notDetermined:
            Button("Allow Notifications") { Task { await permissions.requestNotifications() } }
        case .denied:
            turnedOff("Notifications are turned off. You can allow them in System Settings, or show suggestions under the menu bar icon instead in Settings > Detection.") {
                Permissions.openNotifications()
            }
        }
    }

    private func turnedOff(_ message: LocalizedStringKey, openSettings: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Open System Settings", action: openSettings)
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            Button("Back") { go(-1) }
                .opacity(step == .welcome ? 0 : 1)
                .disabled(step == .welcome)

            Spacer()
            PageDots(count: steps.count, current: steps.firstIndex(of: step) ?? 0)
            Spacer()

            if step == .meetingSuggestions && !(permissions.calendarGranted && permissions.notifications == .granted) {
                Button("Not Now") { go(1) }
            }
            if step == .ready {
                Button("Start Using Memoir", action: finish)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("Continue") { go(1) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .controlSize(.large)
        .padding(.horizontal, 28)
        .padding(.vertical, 20)
    }

    private func finish() {
        model.settings.hasCompletedOnboarding = true
        model.refresh()
        dismissWindow(id: AppModel.WindowID.onboarding)
    }
}

// MARK: - Pieces

private struct StepLayout<Hero: View, Body: View>: View {
    let hero: Hero
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    let detail: Body

    init(
        hero: () -> Hero,
        title: LocalizedStringKey,
        message: LocalizedStringKey,
        @ViewBuilder detail: () -> Body
    ) {
        self.hero = hero()
        self.title = title
        self.message = message
        self.detail = detail()
    }

    var body: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)
            hero
                .padding(.bottom, 8)
            Text(title)
                .font(.largeTitle.weight(.semibold))
                .multilineTextAlignment(.center)
            Text(message)
                .font(.title3)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            detail
                .padding(.top, 10)
                .multilineTextAlignment(.center)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 56)
        .frame(maxWidth: .infinity)
    }
}

extension StepLayout where Hero == SymbolHero {
    init(
        symbol: String,
        title: LocalizedStringKey,
        message: LocalizedStringKey,
        @ViewBuilder detail: () -> Body
    ) {
        self.init(hero: { SymbolHero(name: symbol) }, title: title, message: message, detail: detail)
    }
}

private struct SymbolHero: View {
    let name: String
    let style: AnyShapeStyle
    @ScaledMetric private var size = 64.0
    @State private var appeared = false

    init(name: String, style: AnyShapeStyle = AnyShapeStyle(.tint)) {
        self.name = name
        self.style = style
    }

    var body: some View {
        Image(systemName: name)
            .font(.system(size: size))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(style)
            // One bounce as the step slides in. Symbol effects already respect Reduce Motion.
            .symbolEffect(.bounce, value: appeared)
            .frame(height: size * 1.3)
            .accessibilityHidden(true)
            .onAppear { appeared = true }
    }
}

private struct AppIconHero: View {
    @ScaledMetric private var size = 96.0

    var body: some View {
        Image(nsImage: NSApp.applicationIconImage)
            .resizable()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// One of a few options to pick from, laid out like the points on the welcome step.
private struct ChoiceRow: View {
    let symbol: String
    let title: LocalizedStringKey
    let detail: LocalizedStringResource
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.title2)
                    .foregroundStyle(.tint)
                    .frame(width: 32)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(detail)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title2)
                    .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(isSelected ? AnyShapeStyle(.tint.opacity(0.12)) : AnyShapeStyle(.quaternary.opacity(0.5)), in: .rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.tint.opacity(isSelected ? 0.6 : 0), lineWidth: 1))
            .contentShape(.rect(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// One permission on a step that asks for two, laid out like the points on the welcome step
/// with its own button or state underneath.
private struct AccessRow<Control: View>: View {
    let symbol: String
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    let control: Control

    init(
        symbol: String,
        title: LocalizedStringKey,
        detail: LocalizedStringKey,
        @ViewBuilder control: () -> Control
    ) {
        self.symbol = symbol
        self.title = title
        self.detail = detail
        self.control = control()
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(detail)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                control
            }
            // StepLayout centers its detail text, which would center wrapped lines here.
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct GrantedBadge: View {
    let text: LocalizedStringKey

    var body: some View {
        Label(text, systemImage: "checkmark.circle.fill")
            .font(.headline)
            .foregroundStyle(.green)
            .transition(.blurReplace)
    }
}

private struct PageDots: View {
    let count: Int
    let current: Int

    var body: some View {
        HStack(spacing: 7) {
            ForEach(0..<count, id: \.self) { index in
                Capsule()
                    .fill(index == current ? Color.primary : Color.secondary.opacity(0.35))
                    .frame(width: index == current ? 18 : 7, height: 7)
            }
        }
        .animation(.snappy(duration: 0.3), value: current)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(current + 1) of \(count)")
    }
}

#if DEBUG
#Preview("Onboarding") {
    @Previewable @State var model = AppModel.preview()
    OnboardingView()
        .environment(model)
}

#Preview("Audio") {
    @Previewable @State var model = AppModel.preview()
    OnboardingView(startingAt: .audio)
        .environment(model)
}

#Preview("Language model") {
    @Previewable @State var model = AppModel.preview()
    OnboardingView(startingAt: .languageModel)
        .environment(model)
}

#Preview("Custom model") {
    @Previewable @State var model = AppModel.preview { $0.settings.intelligenceProvider = .custom }
    OnboardingView(startingAt: .customModel)
        .environment(model)
}
#endif
