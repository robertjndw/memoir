import AppKit
import ServiceManagement
import UniformTypeIdentifiers
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var permissions = Permissions()

    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") {
                GeneralPane()
            }
            Tab("Transcription", systemImage: "waveform") {
                TranscriptionPane(speakers: model.speakerModel, accuracy: model.transcriptionModel)
            }
            Tab("Detection", systemImage: "dot.radiowaves.left.and.right") {
                DetectionPane(permissions: permissions)
            }
            Tab("Intelligence", systemImage: "sparkles") {
                IntelligencePane()
            }
            Tab("AI Assistants", systemImage: "point.3.connected.trianglepath.dotted") {
                AIAssistantsPane()
            }
            Tab("Privacy", systemImage: "hand.raised") {
                PrivacyPane(permissions: permissions)
            }
        }
        .scenePadding()
        .frame(width: 560)
        .task {
            permissions.bind(calendar: model.services.calendar)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissions.refresh()
            model.refresh()
        }
    }
}

// MARK: - General

private struct GeneralPane: View {
    @Environment(AppModel.self) private var model
    @Environment(Updater.self) private var updater
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var loginError: String?

    var body: some View {
        @Bindable var settings = model.settings
        @Bindable var updater = updater
        Form {
            Section {
                Toggle("Open Memoir at login", isOn: loginBinding)
                if loginStatus == .requiresApproval {
                    LabeledContent("Memoir needs your approval in Login Items.") {
                        Button("Open Login Items Settings") {
                            SMAppService.openSystemSettingsLoginItems()
                        }
                    }
                }
                if let loginError {
                    Text(loginError)
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            } footer: {
                Text("Memoir starts in the menu bar so it can notice meetings.")
            }

            Section {
                Toggle("Check for updates automatically", isOn: $updater.checksAutomatically)
                Picker("Update channel", selection: $updater.receivesBetaUpdates) {
                    Text("Stable").tag(false)
                    Text("Beta").tag(true)
                }
                LabeledContent {
                    Button("Check Now") { updater.checkForUpdates() }
                        .disabled(!updater.canCheckForUpdates)
                } label: {
                    if let date = updater.lastCheckDate {
                        Text("Last checked \(date.formatted(date: .abbreviated, time: .shortened))")
                    } else {
                        Text("Not checked yet")
                    }
                }
            } header: {
                Text("Updates")
            } footer: {
                if !Updater.isEnabled {
                    Text("Updates are turned off in debug builds.")
                } else if updater.receivesBetaUpdates {
                    Text("Betas come out earlier and can have more bugs. If a newer stable version comes out, you get that instead.")
                } else {
                    Text("Memoir doesn't check for updates while it is recording.")
                }
            }
            .disabled(!Updater.isEnabled)
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginStatus = SMAppService.mainApp.status
        }
    }

    private var loginBinding: Binding<Bool> {
        Binding(
            get: { loginStatus == .enabled || loginStatus == .requiresApproval },
            set: { enable in
                loginError = nil
                do {
                    if enable {
                        try SMAppService.mainApp.register()
                    } else {
                        try SMAppService.mainApp.unregister()
                    }
                } catch {
                    loginError = error.localizedDescription
                }
                loginStatus = SMAppService.mainApp.status
            }
        )
    }
}

// MARK: - Transcription

private struct TranscriptionPane: View {
    let speakers: OptionalModelController
    let accuracy: OptionalModelController

    @Environment(AppModel.self) private var model
    @State private var locales: [Locale] = []
    @State private var speech = SpeechModelController()

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                Picker("Language", selection: $settings.localeIdentifier) {
                    Text("System Language").tag("")
                    Divider()
                    ForEach(languageChoices, id: \.identifier) { locale in
                        Text(localizedName(of: locale)).tag(locale.identifier)
                    }
                }
                ModelStatusRow(
                    title: "Speech model",
                    availability: speech.availability,
                    failure: speech.failure,
                    download: { speech.download(locale: model.settings.transcriptionLocale, using: model.services.speechModels) }
                )
            } footer: {
                Text("Transcription runs entirely on this Mac. Audio is never sent anywhere.")
            }

            Section("Speakers") {
                OptionalModelRows(controller: speakers, isOn: \.identifySpeakers)
            }

            Section {
                OptionalModelRows(controller: accuracy, isOn: \.enhancedTranscription)
                if settings.enhancedTranscription,
                   !model.services.enhancer.supportsTranscription(in: settings.transcriptionLocale) {
                    Text("\(localizedName(of: settings.transcriptionLocale)) isn't supported, so its meetings keep the live transcript.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Accuracy")
            } footer: {
                Text("Both run entirely on this Mac. The models are open source and downloaded once from Hugging Face. \(Text(OptionalModel.speakerIdentification.credit)) \(Text(OptionalModel.enhancedTranscription.credit))")
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
        .task {
            locales = await model.services.speechModels.supportedLocales()
                .sorted { localizedName(of: $0).localizedStandardCompare(localizedName(of: $1)) == .orderedAscending }
        }
        .task(id: settings.localeIdentifier) {
            await speech.refresh(locale: model.settings.transcriptionLocale, using: model.services.speechModels)
        }
        .task {
            await speakers.refresh(using: model.services.optionalModels)
            await accuracy.refresh(using: model.services.optionalModels)
        }
    }

    /// Keeps a previously chosen language selectable even if it is missing from the list.
    private var languageChoices: [Locale] {
        let current = model.settings.localeIdentifier
        guard !current.isEmpty, !locales.contains(where: { $0.identifier == current }) else { return locales }
        return locales + [Locale(identifier: current)]
    }
}

/// The toggle for one optional model and, below it, the state of its download.
///
/// Modeled on how macOS treats optional downloads: turning the feature on fetches what it
/// needs, turning it off keeps the download until it is removed, and a failed download leaves
/// the feature on with a Retry, since the user's choice was to have it.
private struct OptionalModelRows: View {
    let controller: OptionalModelController
    let isOn: ReferenceWritableKeyPath<AppSettings, Bool>

    @Environment(AppModel.self) private var model

    private var models: any OptionalModelManaging { model.services.optionalModels }

    var body: some View {
        let enabled = model.settings[keyPath: isOn]
        Toggle(isOn: binding) {
            Text(controller.model.title)
            Text(controller.model.detail)
        }
        if showsStatus(enabled: enabled) {
            ModelStatusRow(
                availability: controller.availability,
                failure: enabled ? controller.failure : nil,
                downloadSize: controller.model.downloadSize,
                isRemoving: controller.isRemoving,
                download: { controller.install(using: models) },
                remove: {
                    model.settings[keyPath: isOn] = false
                    Task { await controller.remove(using: models) }
                }
            )
            .transition(.opacity)
        }
    }

    /// Nothing to say about a model that is off and not on disk. While the state is still being
    /// read the row stays away, or it would flash "Checking" every time the pane opens.
    private func showsStatus(enabled: Bool) -> Bool {
        switch controller.availability {
        case .checking: false
        case .installed, .downloading: true
        case .notInstalled, .unsupported: enabled
        }
    }

    private var binding: Binding<Bool> {
        Binding(
            get: { model.settings[keyPath: isOn] },
            set: { on in
                model.settings[keyPath: isOn] = on
                if on {
                    controller.install(using: models)
                } else {
                    controller.clearFailure()
                    Task { await controller.cancel(using: models) }
                }
            }
        )
    }
}

// MARK: - Detection

private struct DetectionPane: View {
    @Environment(AppModel.self) private var model
    let permissions: Permissions

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section("Suggest recording when") {
                toggle(
                    "A meeting app uses the microphone",
                    detail: "Zoom, Teams, FaceTime and similar apps start a call.",
                    isOn: $settings.detectMicrophoneApps
                )
                toggle(
                    "A calendar meeting starts",
                    detail: "Uses events with a call link or other attendees.",
                    isOn: $settings.detectCalendar
                )
                if settings.detectCalendar && !permissions.calendarGranted {
                    CalendarAccessRow(permissions: permissions)
                }
                toggle(
                    "Count browser calls when the camera is on",
                    detail: "A browser using the microphone and camera is treated as a video call. Needs the microphone option.",
                    isOn: $settings.detectCamera
                )
                .disabled(!settings.detectMicrophoneApps)
            }

            Section {
                toggle(
                    "Suggest stopping when the call ends",
                    detail: "Memoir offers to stop when the meeting app releases the microphone.",
                    isOn: $settings.suggestStopping
                )
            }

            Section("Show suggestions") {
                toggle(
                    "As a tip under the menu bar icon",
                    detail: "Shows up even during Focus. If the icon is hidden, you get a notification instead.",
                    isOn: $settings.menuBarTips
                )
                if permissions.notifications == .denied {
                    NotificationAccessRow(menuBarTips: settings.menuBarTips)
                }
            }

            Section {
                if settings.mutedBundleIDs.isEmpty {
                    Text("No apps are muted. Choosing \"Don't ask for this app\" in a suggestion adds it here.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(settings.mutedBundleIDs.sorted(), id: \.self) { bundleID in
                        MutedAppRow(bundleID: bundleID) {
                            settings.mutedBundleIDs.remove(bundleID)
                        }
                    }
                }
            } header: {
                Text("Muted apps")
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func toggle(_ title: LocalizedStringKey, detail: LocalizedStringKey, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(title)
            Text(detail)
        }
    }
}

private struct CalendarAccessRow: View {
    let permissions: Permissions

    var body: some View {
        LabeledContent {
            if permissions.calendarRefused {
                Button("Open Settings") { Permissions.open(.calendars) }
            } else {
                Button("Grant Access") { Task { await permissions.requestCalendar() } }
            }
        } label: {
            Label("Calendar access is off", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        }
    }
}

private struct NotificationAccessRow: View {
    let menuBarTips: Bool

    var body: some View {
        LabeledContent {
            Button("Open Settings") { Permissions.openNotifications() }
        } label: {
            Label("Notifications are off", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(menuBarTips
                ? "Suggestions can't fall back to a notification when the menu bar icon is hidden."
                : "Meeting suggestions won't appear.")
        }
    }
}

private struct MutedAppRow: View {
    let bundleID: String
    let remove: () -> Void

    var body: some View {
        let app = AppInfo(bundleID: bundleID)
        LabeledContent {
            Button(action: remove) {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .help("Ask about this app again")
            .accessibilityLabel("Remove \(app.name)")
        } label: {
            Label {
                Text(app.name)
            } icon: {
                Image(nsImage: app.icon)
                    .resizable()
                    .frame(width: 20, height: 20)
            }
        }
    }
}

private struct AppInfo {
    let name: String
    let icon: NSImage

    init(bundleID: String) {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            name = FileManager.default.displayName(atPath: url.path)
                .replacing(/\.app$/, with: "")
            icon = NSWorkspace.shared.icon(forFile: url.path)
        } else {
            name = bundleID
            icon = NSWorkspace.shared.icon(for: .applicationBundle)
        }
    }
}

// MARK: - Intelligence

private struct IntelligencePane: View {
    @Environment(AppModel.self) private var model
    @State private var isEditingInstructions = false

    var body: some View {
        @Bindable var settings = model.settings
        let provider = settings.intelligenceProvider
        Form {
            LanguageModelSection()

            Section {
                Toggle(isOn: $settings.autoSummarize) {
                    Text("Summarize meetings automatically")
                    Text("Creates a title and a summary when a recording ends.")
                }
                .disabled(provider == .off)
                SummaryInstructionsRow(instructions: settings.summaryInstructions) {
                    isEditingInstructions = true
                }
                .disabled(provider == .off)
            }

            Section {
                Toggle(isOn: $settings.suggestProjects) {
                    Text("Suggest projects")
                    Text("Proposes a project for meetings that are not in one yet, based on recurring events, attendees and topics.")
                }
            } footer: {
                if provider == .custom {
                    Text("Nothing is filed into a project without you. When a meeting could belong to more than one project, the custom model is asked.")
                } else {
                    Text("Suggestions are made on this Mac. Nothing is filed into a project without you.")
                }
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
        .sheet(isPresented: $isEditingInstructions) {
            SummaryInstructionsSheet(target: .general)
        }
    }
}

/// The general summary instructions at a glance, with the way into the editor.
private struct SummaryInstructionsRow: View {
    let instructions: SummaryInstructions
    let edit: () -> Void

    var body: some View {
        LabeledContent {
            HStack(spacing: 10) {
                Text(instructions.isDefault ? "Default" : "Customized")
                    .foregroundStyle(.secondary)
                Button("Customize…", action: edit)
            }
        } label: {
            Text("Summary instructions")
            Text(detail)
        }
    }

    private var detail: LocalizedStringKey {
        switch (instructions.activeTemplate != nil, instructions.activeGuidance != nil) {
        case (true, true): "Your own template and guidance. Projects can have their own."
        case (true, false): "Your own template. Projects can have their own."
        case (false, true): "Standard sections with your guidance. Projects can have their own."
        case (false, false): "Standard sections with no extra guidance. Projects can have their own."
        }
    }
}

/// The choice of language model with everything it takes to set one up.
private struct LanguageModelSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        let provider = settings.intelligenceProvider
        Section {
            Picker(selection: $settings.intelligenceProvider) {
                Text("Off").tag(IntelligenceProvider.off)
                Text("Apple Intelligence").tag(IntelligenceProvider.appleIntelligence)
                Text("Custom").tag(IntelligenceProvider.custom)
            } label: {
                Text("Language model")
                Text("Writes summaries and answers questions about your meetings.")
            }

            switch provider {
            case .off:
                EmptyView()
            case .appleIntelligence:
                LabeledContent("Status") {
                    statusLabel
                }
                if model.intelligenceAvailability == .appleIntelligenceNotEnabled {
                    Button("Open Apple Intelligence Settings") {
                        Permissions.openSystemSettings("com.apple.Siri-Settings.extension")
                    }
                }
            case .custom:
                CustomModelFields(settings: settings)
            }
        } footer: {
            switch provider {
            case .off:
                Text("Memoir does not summarize meetings or answer questions. Recording and transcription work as before.")
            case .appleIntelligence:
                Text("Summaries and chat run on this Mac with Apple Intelligence. Your meetings are not sent to a server.")
            case .custom:
                Text("Works with any server that speaks the OpenAI chat completions API, such as OpenAI, OpenRouter, Ollama or LM Studio. Transcripts, meeting titles and attendee names are sent to this server to write summaries and answer questions. Recordings stay on this Mac.")
            }
        }
    }

    @ViewBuilder private var statusLabel: some View {
        switch model.intelligenceAvailability {
        case .available:
            Label("Available", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .appleIntelligenceNotEnabled:
            Label("Turned off", systemImage: "exclamationmark.circle.fill").foregroundStyle(.orange)
        case .modelNotReady:
            Label("Still preparing", systemImage: "clock.fill").foregroundStyle(.secondary)
        case .deviceNotEligible:
            Label("Not supported on this Mac", systemImage: "xmark.circle.fill").foregroundStyle(.secondary)
        case .turnedOff, .notConfigured:
            // Neither is a state of Apple Intelligence, which is all this row reports.
            EmptyView()
        }
    }
}

/// Server, key and model of the custom language model, with a way to try them out. Form
/// rows, used by Settings and by the setup assistant.
struct CustomModelFields: View {
    @Bindable var settings: AppSettings
    /// The setup assistant leaves the context window at its default to stay short.
    var showsContextWindow = true

    private enum Check: Equatable {
        case idle
        case running
        case passed
        case failed(String)
    }

    @State private var check = Check.idle
    /// What the server says it offers. Empty when it was not asked yet or does not say.
    @State private var offeredModels: [String] = []

    private var configuration: CustomModelConfiguration { settings.intelligenceConfiguration.custom }

    private static let contextSizes = CustomModelConfiguration.contextSizes

    /// The step closest to the stored size, which may predate the slider or come from a
    /// defaults write.
    private var contextIndex: Int {
        let size = settings.customModelContextSize
        return Self.contextSizes.indices.min { abs(Self.contextSizes[$0] - size) < abs(Self.contextSizes[$1] - size) } ?? 0
    }

    private var contextStep: Binding<Double> {
        Binding(
            get: { Double(contextIndex) },
            set: { settings.customModelContextSize = Self.contextSizes[Int($0.rounded())] }
        )
    }

    /// The part of the configuration the model list depends on.
    private var connection: [String] { [settings.customModelURL, settings.customModelAPIKey] }

    var body: some View {
        TextField("Server URL", text: $settings.customModelURL, prompt: Text(verbatim: "https://api.openai.com/v1"))
            .textContentType(.URL)
            .autocorrectionDisabled()

        SecureField("API key", text: $settings.customModelAPIKey, prompt: Text("Optional for local servers"))

        LabeledContent("Model") {
            HStack(spacing: 6) {
                TextField("Model", text: $settings.customModelName, prompt: Text("Model name"))
                    .labelsHidden()
                    .autocorrectionDisabled()
                if !offeredModels.isEmpty {
                    Menu {
                        ForEach(offeredModels, id: \.self) { name in
                            Button(name) { settings.customModelName = name }
                        }
                    } label: {
                        Label("Choose a model", systemImage: "chevron.up.chevron.down")
                            .labelStyle(.iconOnly)
                    }
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Choose from the models this server offers")
                }
            }
        }

        if showsContextWindow { contextWindowRow }

        LabeledContent {
            Button("Test Connection", action: runCheck)
                .disabled(!configuration.isComplete || check == .running)
        } label: {
            checkLabel
        }
        .task(id: connection) { await loadModels() }
        .onChange(of: configuration) { check = .idle }
    }

    private var contextWindowRow: some View {
        LabeledContent {
            HStack(spacing: 10) {
                Slider(value: contextStep, in: 0...Double(Self.contextSizes.count - 1), step: 1)
                    .frame(width: 170)
                    .accessibilityLabel("Context window")
                    .accessibilityValue(Text("\(Self.contextSizes[contextIndex] / 1000) thousand tokens"))
                Text(verbatim: "\(Self.contextSizes[contextIndex] / 1000)K")
                    .monospacedDigit()
                    .frame(width: 40, alignment: .trailing)
            }
        } label: {
            Text("Context window")
            Text("Tokens the model takes at once. Longer meetings are summarized in parts.")
        }
    }

    @ViewBuilder private var checkLabel: some View {
        switch check {
        case .idle:
            if configuration.isComplete {
                Text("Sends a one-line request to the model.").foregroundStyle(.secondary)
            } else if !settings.customModelURL.isEmpty, configuration.endpoint == nil {
                Text("The server URL has to start with http:// or https://.").foregroundStyle(.secondary)
            } else {
                Text("Enter the server URL and a model name.").foregroundStyle(.secondary)
            }
        case .running:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Asking the model…")
            }
        case .passed:
            Label("The model answered", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed(let reason):
            Label(reason, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
        }
    }

    private func runCheck() {
        let client = ChatCompletionsClient(configuration: configuration)
        check = .running
        Task {
            do {
                try await client.verify()
                // The fields may have changed while the model was thinking.
                guard client.configuration == configuration else { return }
                check = .passed
            } catch {
                guard client.configuration == configuration else { return }
                check = .failed(error.localizedDescription)
            }
        }
    }

    /// Quiet on failure: plenty of servers have no model list, and the name can be typed.
    private func loadModels() async {
        offeredModels = []
        guard configuration.endpoint != nil else { return }
        // The fields change with every keystroke. Wait until typing has stopped.
        try? await Task.sleep(for: .milliseconds(700))
        guard !Task.isCancelled else { return }
        let models = (try? await ChatCompletionsClient(configuration: configuration).models()) ?? []
        guard !Task.isCancelled else { return }
        offeredModels = models
    }
}

// MARK: - AI Assistants

private struct AIAssistantsPane: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                Toggle("Allow AI assistants to read your meetings", isOn: $settings.mcpEnabled)
            } footer: {
                Text("Lets Claude and other assistants search and read your meetings, summaries and transcripts. Anything they read is sent to the assistant's provider. They can't change anything.")
            }

            if settings.mcpEnabled {
                Section("Status") {
                    statusRow
                    clientRows
                }

                Section {
                    CommandRow(text: claudeCodeCommand)
                } header: {
                    Text("Claude Code")
                } footer: {
                    Text("Run this command in a terminal.")
                }

                Section {
                    LabeledContent {
                        CopyButton(text: claudeDesktopSnippet)
                    } label: {
                        Text("Configuration snippet")
                        Text("Paste it into claude_desktop_config.json (merge with any existing mcpServers) and restart Claude Desktop.")
                    }
                    if FileManager.default.fileExists(atPath: Self.claudeDesktopFolder.path) {
                        Button("Show Config Folder in Finder") {
                            NSWorkspace.shared.open(Self.claudeDesktopFolder)
                        }
                    }
                } header: {
                    Text("Claude Desktop")
                } footer: {
                    Text("~/Library/Application Support/Claude/claude_desktop_config.json")
                        .textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var statusRow: some View {
        let server = model.mcpServer
        if let error = server.lastError {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .textSelection(.enabled)
        } else if server.isListening {
            Label("Running", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        } else {
            Label("Starting", systemImage: "clock.fill")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var clientRows: some View {
        let clients = model.mcpServer.clients
        if clients.isEmpty {
            Text("No assistants connected")
                .foregroundStyle(.secondary)
        } else {
            ForEach(clients) { client in
                LabeledContent {
                    Text("connected \(client.connectedAt, style: .relative) ago")
                        .foregroundStyle(.secondary)
                } label: {
                    Text(client.name)
                }
            }
        }
    }

    private static var claudeDesktopFolder: URL {
        URL.applicationSupportDirectory.appending(path: "Claude", directoryHint: .isDirectory)
    }

    private var bridgePath: String { MCPServer.bridgeURL.path }

    /// Quoted because the app may live in a folder with spaces in its name.
    private var claudeCodeCommand: String {
        let quoted = bridgePath.contains(/[^A-Za-z0-9_\/.\-+@%:,=~]/)
            ? "'" + bridgePath.replacing("'", with: "'\\''") + "'"
            : bridgePath
        return "claude mcp add --scope user memoir -- \(quoted)"
    }

    private var claudeDesktopSnippet: String {
        let config = ["mcpServers": ["memoir": ["command": bridgePath]]]
        let options: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: options) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

private struct CommandRow: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(text)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            CopyButton(text: text)
        }
    }
}

private struct CopyButton: View {
    let text: String
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
        } label: {
            Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                .contentTransition(.symbolEffect(.replace))
        }
        .animation(.smooth(duration: 0.2), value: copied)
        .sensoryFeedback(.alignment, trigger: copied) { _, copied in copied }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}

// MARK: - Privacy

private struct PrivacyPane: View {
    let permissions: Permissions

    var body: some View {
        Form {
            Section {
                PermissionRow(
                    title: "Microphone",
                    detail: "Records your side of the conversation.",
                    state: permissions.microphone == .granted ? .granted : (permissions.microphone == .denied ? .denied : .notDetermined),
                    request: { Task { await permissions.requestMicrophone() } },
                    openSettings: { Permissions.open(.microphone) }
                )

                LabeledContent {
                    Button("Open Settings") { Permissions.open(.systemAudio) }
                } label: {
                    Text("System Audio Recording")
                    Text("Records the other participants. macOS asks the first time you record, and does not let apps check the answer. Review it in Privacy & Security.")
                }

                PermissionRow(
                    title: "Notifications",
                    detail: "Shows meeting suggestions.",
                    state: permissions.notifications == .granted ? .granted : (permissions.notifications == .denied ? .denied : .notDetermined),
                    request: { Task { await permissions.requestNotifications() } },
                    openSettings: { Permissions.openNotifications() }
                )

                PermissionRow(
                    title: "Calendars",
                    detail: "Suggests recording when meetings start and names recordings.",
                    state: permissions.calendarGranted ? .granted : (permissions.calendarRefused ? .denied : .notDetermined),
                    request: { Task { await permissions.requestCalendar() } },
                    openSettings: { Permissions.open(.calendars) }
                )
            } header: {
                Text("Permissions")
            }

            Section {
                LabeledContent {
                    Button("Show in Finder") {
                        let url = RecordingFiles.baseDirectory
                        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                } label: {
                    Text("Recordings and transcripts")
                    Text(abbreviatedPath)
                        .textSelection(.enabled)
                }
            } header: {
                Text("Storage")
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var abbreviatedPath: String {
        (RecordingFiles.baseDirectory.path as NSString).abbreviatingWithTildeInPath
    }
}

private struct PermissionRow: View {
    enum Status {
        case notDetermined, granted, denied
    }

    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    let state: Status
    let request: () -> Void
    let openSettings: () -> Void

    var body: some View {
        LabeledContent {
            switch state {
            case .granted:
                Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .notDetermined:
                Button("Request Access", action: request)
            case .denied:
                Button("Open Settings", action: openSettings)
            }
        } label: {
            Text(title)
            Text(detail)
        }
    }
}

#if DEBUG
#Preview("Settings") {
    @Previewable @State var model = AppModel.preview()
    SettingsView()
        .environment(model)
        .environment(Updater(model: model))
}

#Preview("Transcription") {
    @Previewable @State var model = AppModel.preview(services: .preview(optionalModels: PreviewOptionalModels()))
    @Previewable @State var speakers = OptionalModelController(model: .speakerIdentification)
    @Previewable @State var accuracy = OptionalModelController(model: .enhancedTranscription)
    TranscriptionPane(speakers: speakers, accuracy: accuracy)
        .environment(model)
        .frame(width: 560)
}

// Speaker identification on and installed. Enhanced transcription was turned off but stays
// installed until removed.
#Preview("Transcription, installed") {
    @Previewable @State var model = AppModel.preview(
        services: .preview(optionalModels: PreviewOptionalModels(installed: [
            .speakerIdentification: 48_200_000,
            .enhancedTranscription: 612_400_000,
        ]))
    ) { $0.settings.identifySpeakers = true }
    @Previewable @State var speakers = OptionalModelController(model: .speakerIdentification)
    @Previewable @State var accuracy = OptionalModelController(model: .enhancedTranscription)
    TranscriptionPane(speakers: speakers, accuracy: accuracy)
        .environment(model)
        .frame(width: 560)
}

#Preview("Transcription, downloading") {
    @Previewable @State var model = AppModel.preview(
        services: .preview(optionalModels: PreviewOptionalModels(install: .stall(at: 0.42)))
    ) { $0.settings.enhancedTranscription = true }
    @Previewable @State var speakers = OptionalModelController(model: .speakerIdentification)
    @Previewable @State var accuracy = OptionalModelController(model: .enhancedTranscription)
    TranscriptionPane(speakers: speakers, accuracy: accuracy)
        .environment(model)
        .frame(width: 560)
        .task { accuracy.install(using: model.services.optionalModels) }
}

#Preview("Transcription, download failed") {
    @Previewable @State var model = AppModel.preview(
        services: .preview(optionalModels: PreviewOptionalModels(install: .fail("The network connection was lost.")))
    ) { $0.settings.identifySpeakers = true }
    @Previewable @State var speakers = OptionalModelController(model: .speakerIdentification)
    @Previewable @State var accuracy = OptionalModelController(model: .enhancedTranscription)
    TranscriptionPane(speakers: speakers, accuracy: accuracy)
        .environment(model)
        .frame(width: 560)
        .task { speakers.install(using: model.services.optionalModels) }
}

#Preview("Intelligence, custom model") {
    @Previewable @State var model = AppModel.preview {
        $0.settings.intelligenceProvider = .custom
        $0.settings.customModelURL = "http://localhost:11434/v1"
        $0.settings.customModelName = "local-model"
    }
    IntelligencePane()
        .environment(model)
        .frame(width: 560)
}

#Preview("Intelligence, off") {
    @Previewable @State var model = AppModel.preview { $0.settings.intelligenceProvider = .off }
    IntelligencePane()
        .environment(model)
        .frame(width: 560)
}

#Preview("AI Assistants") {
    @Previewable @State var model: AppModel = {
        let model = AppModel.preview()
        model.settings.mcpEnabled = true
        return model
    }()
    AIAssistantsPane()
        .environment(model)
        .frame(width: 560)
}
#endif
