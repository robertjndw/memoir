import Foundation
import Observation

@Observable
final class AppSettings {
    private enum Key {
        static let autoSummarize = "autoSummarize"
        static let detectMicrophoneApps = "detectMicrophoneApps"
        static let detectCalendar = "detectCalendar"
        static let detectCamera = "detectCamera"
        static let suggestStopping = "suggestStopping"
        static let mutedBundleIDs = "mutedBundleIDs"
        static let localeIdentifier = "localeIdentifier"
        static let hasCompletedOnboarding = "hasCompletedOnboarding"
        static let mcpEnabled = "mcpEnabled"
        static let identifySpeakers = "identifySpeakers"
        static let enhancedTranscription = "enhancedTranscription"
        static let menuBarTips = "menuBarTips"
        static let suggestProjects = "suggestProjects"
        static let intelligenceProvider = "intelligenceProvider"
        static let customModelURL = "customModelURL"
        static let customModelName = "customModelName"
        static let customModelContextSize = "customModelContextSize"
        static let summaryInstructions = "summaryInstructions"
    }

    /// Keychain account of the custom model's API key.
    static let customModelKeyAccount = "customModelAPIKey"

    @ObservationIgnored private let defaults: UserDefaults
    /// Called after any detection-related setting changed.
    @ObservationIgnored var detectionChanged: (() -> Void)?
    /// Called after `mcpEnabled` changed.
    @ObservationIgnored var mcpEnabledChanged: (() -> Void)?
    /// Called after the language model or its server changed.
    @ObservationIgnored var intelligenceChanged: (() -> Void)?
    @ObservationIgnored private let secrets: any SecretStore
    /// The keychain is only read once a custom model is in use, so everyone else never sees
    /// a keychain prompt from Memoir.
    @ObservationIgnored private var hasLoadedAPIKey = false
    @ObservationIgnored private var isRestoringAPIKey = false

    var autoSummarize: Bool { didSet { defaults.set(autoSummarize, forKey: Key.autoSummarize) } }
    /// Propose a project for meetings that are not in one. Never files anything by itself.
    var suggestProjects: Bool { didSet { defaults.set(suggestProjects, forKey: Key.suggestProjects) } }
    var detectMicrophoneApps: Bool {
        didSet { defaults.set(detectMicrophoneApps, forKey: Key.detectMicrophoneApps); detectionChanged?() }
    }
    var detectCalendar: Bool {
        didSet { defaults.set(detectCalendar, forKey: Key.detectCalendar); detectionChanged?() }
    }
    var detectCamera: Bool {
        didSet { defaults.set(detectCamera, forKey: Key.detectCamera); detectionChanged?() }
    }
    /// Offer to stop when the meeting app releases the microphone.
    var suggestStopping: Bool { didSet { defaults.set(suggestStopping, forKey: Key.suggestStopping) } }
    /// Apps the user chose "Don't ask for this app" for.
    var mutedBundleIDs: Set<String> {
        didSet { defaults.set(mutedBundleIDs.sorted(), forKey: Key.mutedBundleIDs); detectionChanged?() }
    }
    /// Show meeting suggestions as a tip under the menu bar icon instead of a notification.
    var menuBarTips: Bool { didSet { defaults.set(menuBarTips, forKey: Key.menuBarTips) } }
    /// Transcription language. Empty means "follow the system language".
    var localeIdentifier: String { didSet { defaults.set(localeIdentifier, forKey: Key.localeIdentifier) } }
    var hasCompletedOnboarding: Bool {
        didSet { defaults.set(hasCompletedOnboarding, forKey: Key.hasCompletedOnboarding) }
    }
    /// Lets AI assistants read the library through the MCP server. Off by default because it
    /// exposes every transcript to whatever client the user connects.
    var mcpEnabled: Bool {
        didSet { defaults.set(mcpEnabled, forKey: Key.mcpEnabled); mcpEnabledChanged?() }
    }

    /// Split the other side of a call, or the microphone of an in-person meeting, into
    /// individual speakers after a recording. Only takes effect while the model for it is
    /// installed.
    var identifySpeakers: Bool {
        didSet { defaults.set(identifySpeakers, forKey: Key.identifySpeakers) }
    }
    /// Transcribe again with the optional model after a recording. Same condition.
    var enhancedTranscription: Bool {
        didSet { defaults.set(enhancedTranscription, forKey: Key.enhancedTranscription) }
    }

    /// How summaries are written for every meeting whose project does not say otherwise.
    /// Read when a summary starts, so a change needs no callback.
    var summaryInstructions: SummaryInstructions {
        didSet {
            guard summaryInstructions != oldValue else { return }
            if summaryInstructions == SummaryInstructions() {
                defaults.removeObject(forKey: Key.summaryInstructions)
            } else {
                defaults.set(try? JSONEncoder().encode(summaryInstructions), forKey: Key.summaryInstructions)
            }
        }
    }

    /// Off means no summaries and no chat at all, whatever `autoSummarize` says.
    var intelligenceProvider: IntelligenceProvider {
        didSet {
            guard intelligenceProvider != oldValue else { return }
            defaults.set(intelligenceProvider.rawValue, forKey: Key.intelligenceProvider)
            loadAPIKeyIfNeeded()
            intelligenceChanged?()
        }
    }
    var customModelURL: String {
        didSet {
            guard customModelURL != oldValue else { return }
            defaults.set(customModelURL, forKey: Key.customModelURL)
            intelligenceChanged?()
        }
    }
    var customModelName: String {
        didSet {
            guard customModelName != oldValue else { return }
            defaults.set(customModelName, forKey: Key.customModelName)
            intelligenceChanged?()
        }
    }
    var customModelContextSize: Int {
        didSet {
            guard customModelContextSize != oldValue else { return }
            defaults.set(customModelContextSize, forKey: Key.customModelContextSize)
            intelligenceChanged?()
        }
    }
    /// Kept in the keychain, never in the user defaults, which any process of the user can read.
    var customModelAPIKey: String {
        didSet {
            guard customModelAPIKey != oldValue, !isRestoringAPIKey else { return }
            hasLoadedAPIKey = true
            secrets.set(customModelAPIKey, for: Self.customModelKeyAccount)
            intelligenceChanged?()
        }
    }

    init(defaults: UserDefaults = .standard, secrets: any SecretStore = KeychainSecretStore()) {
        self.defaults = defaults
        self.secrets = secrets
        defaults.register(defaults: [
            Key.autoSummarize: true,
            Key.detectMicrophoneApps: true,
            Key.detectCalendar: true,
            Key.detectCamera: true,
            Key.suggestStopping: true,
            Key.suggestProjects: true,
            Key.intelligenceProvider: IntelligenceProvider.appleIntelligence.rawValue,
            Key.customModelContextSize: CustomModelConfiguration.defaultContextSize,
        ])
        autoSummarize = defaults.bool(forKey: Key.autoSummarize)
        suggestProjects = defaults.bool(forKey: Key.suggestProjects)
        detectMicrophoneApps = defaults.bool(forKey: Key.detectMicrophoneApps)
        detectCalendar = defaults.bool(forKey: Key.detectCalendar)
        detectCamera = defaults.bool(forKey: Key.detectCamera)
        suggestStopping = defaults.bool(forKey: Key.suggestStopping)
        menuBarTips = defaults.bool(forKey: Key.menuBarTips)
        mutedBundleIDs = Set(defaults.stringArray(forKey: Key.mutedBundleIDs) ?? [])
        localeIdentifier = defaults.string(forKey: Key.localeIdentifier) ?? ""
        hasCompletedOnboarding = defaults.bool(forKey: Key.hasCompletedOnboarding)
        mcpEnabled = defaults.bool(forKey: Key.mcpEnabled)
        identifySpeakers = defaults.bool(forKey: Key.identifySpeakers)
        enhancedTranscription = defaults.bool(forKey: Key.enhancedTranscription)
        intelligenceProvider = defaults.string(forKey: Key.intelligenceProvider)
            .flatMap(IntelligenceProvider.init) ?? .appleIntelligence
        customModelURL = defaults.string(forKey: Key.customModelURL) ?? ""
        customModelName = defaults.string(forKey: Key.customModelName) ?? ""
        customModelContextSize = defaults.integer(forKey: Key.customModelContextSize)
        summaryInstructions = defaults.data(forKey: Key.summaryInstructions)
            .flatMap { try? JSONDecoder().decode(SummaryInstructions.self, from: $0) } ?? SummaryInstructions()
        customModelAPIKey = ""
        loadAPIKeyIfNeeded()
    }

    private func loadAPIKeyIfNeeded() {
        guard intelligenceProvider == .custom, !hasLoadedAPIKey else { return }
        hasLoadedAPIKey = true
        // Without the flag the key would be written straight back to where it came from.
        isRestoringAPIKey = true
        customModelAPIKey = secrets.string(for: Self.customModelKeyAccount) ?? ""
        isRestoringAPIKey = false
    }

    var intelligenceConfiguration: IntelligenceConfiguration {
        IntelligenceConfiguration(
            provider: intelligenceProvider,
            custom: CustomModelConfiguration(
                baseURL: customModelURL,
                apiKey: customModelAPIKey,
                model: customModelName,
                contextSize: max(customModelContextSize, CustomModelConfiguration.minimumContextSize)
            )
        )
    }

    var transcriptionLocale: Locale {
        localeIdentifier.isEmpty ? .current : Locale(identifier: localeIdentifier)
    }

    var detectionOptions: DetectionOptions {
        DetectionOptions(
            microphoneApps: detectMicrophoneApps,
            calendar: detectCalendar,
            camera: detectCamera,
            mutedBundleIDs: mutedBundleIDs
        )
    }
}
