import AVFoundation
import Foundation
import Synchronization

// The seams between the app spine (AppModel, UI) and the engines (audio, speech, intelligence,
// detection). The module defaults to MainActor isolation, so everything that runs off the main
// actor is explicitly `nonisolated` here.

// MARK: - Shared values

nonisolated enum Speaker: String, Sendable, Codable, CaseIterable {
    /// The user: the microphone stream, unless several people turned out to share it.
    case me
    /// System audio stream.
    case others
    /// Someone who cannot be placed on either side: speech from a mixed file where the two
    /// sides can no longer be told apart, or one of several people around a shared microphone.
    case unknown

    var label: String {
        switch self {
        case .me: "You"
        case .others: "Others"
        case .unknown: "Speaker"
        }
    }
}

nonisolated struct TranscriptLine: Sendable, Identifiable, Hashable {
    var id = UUID()
    var speaker: Speaker
    /// Seconds from the start of the recording.
    var start: TimeInterval
    var end: TimeInterval
    var text: String
    /// Which person this is, numbered from 1 in the order they first speak, across `.others`
    /// and `.unknown` alike. Nil when speakers were never identified, and for the user's own
    /// lines. A voice the user picked as their own keeps its number so that can be undone.
    var voice: Int?
    /// The name the user gave this voice. Not stored per line: the store fills it in on read.
    var name: String?

    /// What to call the speaker of this line anywhere it is shown or handed to a model.
    var label: String {
        if speaker == .me { return speaker.label }
        if let name, !name.isEmpty { return name }
        if let voice { return "Speaker \(voice)" }
        return speaker.label
    }

    var speakerID: SpeakerID { SpeakerID(speaker: speaker, voice: voice) }
}

/// One person in a transcript. Two lines belong to the same turn only if this matches, which
/// `speaker` alone no longer says once the other side was split into individual voices.
nonisolated struct SpeakerID: Sendable, Hashable {
    var speaker: Speaker
    var voice: Int?
}

/// A word and where it was spoken, in seconds from the start of the recording.
nonisolated struct TimedWord: Sendable, Hashable {
    var text: String
    var start: TimeInterval
    var end: TimeInterval
}

// MARK: - Audio capture

nonisolated enum AudioSource: String, Sendable, Hashable {
    case microphone
    case system
}

/// A chunk of captured audio in the source's native format.
nonisolated struct CapturedAudio: @unchecked Sendable {
    // AVAudioPCMBuffer is not Sendable. Producers hand over a buffer they never touch again.
    let buffer: AVAudioPCMBuffer
    /// Seconds from the start of the recording to the first frame of `buffer`.
    let time: TimeInterval
}

/// Normalized 0...1 levels for metering.
nonisolated struct AudioLevels: Sendable, Equatable {
    var microphone: Float = 0
    var system: Float = 0
}

nonisolated struct CaptureStreams: Sendable {
    let microphone: AsyncStream<CapturedAudio>
    let system: AsyncStream<CapturedAudio>
    let levels: AsyncStream<AudioLevels>
    /// Sources that could not be started (permission denied, no device). Their stream is
    /// already finished. Recording continues with whatever is left.
    let unavailable: Set<AudioSource>
    /// Problems that come up after capture started. Each issue is sent at most once, and the
    /// stream finishes when the recording stops.
    var issues = AsyncStream<RecordingIssue> { $0.finish() }
}

/// Something went wrong while a recording keeps running. Recording never stops because of
/// one of these; they only tell the user that part of the audio or live transcript is missing.
nonisolated enum RecordingIssue: Sendable, Hashable {
    /// A part file could not be created or written, typically because the disk is full.
    case audioNotSaved(AudioSource)
    /// The speech model never became ready, so nothing is transcribed live.
    case speechModelUnavailable
    /// The speech model took so long that the oldest audio waiting for it was dropped.
    case liveTranscriptIncomplete
    /// The analyzer of one side failed. Its live transcript ends here.
    case transcriptionStopped(Speaker)
    /// The microphone went silent at the device level and rebuilding the input did not help.
    case microphoneStalled

    var message: String {
        switch self {
        case .audioNotSaved(.microphone):
            "Memoir could not save the microphone audio. Check that your Mac has enough free disk space."
        case .audioNotSaved(.system):
            "Memoir could not save the system audio. Check that your Mac has enough free disk space."
        case .speechModelUnavailable:
            "The speech model is not available, so this meeting has no live transcript. You can transcribe the recording in the Library afterwards."
        case .liveTranscriptIncomplete:
            "The speech model took a while to download, so the live transcript is missing the start of the meeting."
        case .microphoneStalled:
            "The microphone stopped delivering audio, so your side of the meeting is not being recorded. Memoir keeps trying. Check your input device."
        case .transcriptionStopped(.me):
            "Live transcription of your microphone stopped. The audio is still being recorded."
        case .transcriptionStopped:
            "Live transcription of the other participants stopped. The audio is still being recorded."
        }
    }
}

/// Passes each issue on once, however often it is hit. The same failure tends to repeat for
/// every buffer, or to hit both sources at the same moment.
nonisolated final class IssueReporter: Sendable {
    private let reported = Mutex<Set<RecordingIssue>>([])
    private let send: @Sendable (RecordingIssue) -> Void

    init(_ send: @escaping @Sendable (RecordingIssue) -> Void) {
        self.send = send
    }

    func report(_ issue: RecordingIssue) {
        guard reported.withLock({ $0.insert(issue).inserted }) else { return }
        send(issue)
    }
}

nonisolated struct RecordingOutput: Sendable {
    /// The single mixed-down file, or nil if nothing could be written.
    let audioURL: URL?
    let duration: TimeInterval
    /// The recorder kept its part files so `takeTracks` can render each source on its own.
    /// Set only when it was asked to keep tracks and the mix succeeded.
    var holdsTracks = false
}

nonisolated enum RecordingError: LocalizedError {
    case noAudioSource
    case microphonePermissionDenied

    var errorDescription: String? {
        switch self {
        case .noAudioSource: "No audio source could be started."
        case .microphonePermissionDenied: "Memoir does not have permission to use the microphone."
        }
    }
}

/// A stretch of the recording where the user muted their microphone in Memoir. Seconds from
/// the start of the recording, on the same clock as transcript lines.
nonisolated struct MutedRange: Codable, Sendable, Hashable {
    var start: TimeInterval
    var end: TimeInterval
}

/// One recording. Instances are single use: `start` once, `stop` once.
nonisolated protocol AudioRecording: Sendable {
    /// Starts capture and writing to disk. Throws only if no source at all could start.
    func start() async throws -> CaptureStreams
    /// Replaces microphone audio with silence (file, meter and stream) while muted. System
    /// audio is never affected. Returns the recording time the change took effect, or nil
    /// when not recording or there is no microphone.
    func setMicrophoneMuted(_ muted: Bool) async -> TimeInterval?
    /// Stops capture, finishes all streams, and produces the final audio file.
    func stop() async -> RecordingOutput
    /// After a `stop` that reported `holdsTracks`: renders each source as 16 kHz mono for the
    /// models that run after the recording, or skips that when `render` is false, and removes
    /// the part files either way. The caller deletes the tracks.
    func takeTracks(render: Bool) async -> [AudioSource: URL]
}

nonisolated extension AudioRecording {
    func takeTracks(render: Bool) async -> [AudioSource: URL] { [:] }
}

// MARK: - Transcription

nonisolated struct TranscriptUpdate: Sendable {
    let speaker: Speaker
    let text: String
    let start: TimeInterval
    let end: TimeInterval
    /// A volatile update replaces the previous volatile text of the same speaker. A final update
    /// is appended to the transcript and clears that speaker's volatile text.
    let isFinal: Bool
    /// The words of a final update with their timing, when the engine reports it. Needed to
    /// split a line that turns out to span two people.
    var words: [TimedWord]? = nil
}

nonisolated enum TranscriptEvent: Sendable {
    case update(TranscriptUpdate)
    /// Sent at most once per issue. Updates keep coming for whatever is still transcribed.
    case issue(RecordingIssue)
}

/// One transcription run. Single use.
nonisolated protocol Transcribing: Sendable {
    /// Returns promptly. If the speech model still has to be downloaded, the most recent audio
    /// is buffered and transcribed once it is ready. The returned stream finishes after
    /// `finish()` once all final results were delivered.
    func start(
        streams: CaptureStreams,
        locale: Locale,
        contextualStrings: [String]
    ) async throws -> AsyncStream<TranscriptEvent>

    /// Call after the audio streams ended. Flushes pending results and ends the update stream.
    func finish() async

    /// Transcribes a finished recording from disk. Speakers come back as `.unknown`.
    func transcribe(file: URL, locale: Locale) -> AsyncThrowingStream<TranscriptUpdate, Error>
}

nonisolated enum SpeechModelStatus: Sendable, Equatable {
    case unsupported
    case notInstalled
    case downloading
    case installed
}

nonisolated protocol SpeechModelManaging: Sendable {
    func supportedLocales() async -> [Locale]
    func status(for locale: Locale) async -> SpeechModelStatus
    /// Yields download progress 0...1 and finishes once the model is installed.
    func install(locale: Locale) -> AsyncThrowingStream<Double, Error>
}

// MARK: - Optional models

/// Models Memoir does not need to work, which the user can download to get more out of a
/// recording. They are third-party and run on this Mac like everything else.
nonisolated enum OptionalModel: String, Sendable, CaseIterable, Identifiable {
    /// Tells the people on the other side of a call, or around one microphone, apart (speaker
    /// diarization).
    case speakerIdentification
    /// A second, more accurate transcription pass after the recording.
    case enhancedTranscription

    var id: String { rawValue }
}

nonisolated protocol OptionalModelManaging: Sendable {
    func isInstalled(_ model: OptionalModel) async -> Bool
    /// Bytes on disk, nil when not installed.
    func installedSize(of model: OptionalModel) async -> Int64?
    /// Yields download progress 0...1 and finishes once the model is ready to use. The only
    /// time any of this touches the network.
    func install(_ model: OptionalModel) -> AsyncThrowingStream<Double, Error>
    func remove(_ model: OptionalModel) async throws
}

nonisolated struct EnhancementRequest: Sendable {
    nonisolated enum Audio: Sendable {
        /// Fresh from the recorder: each source on its own. Usually the microphone is the user
        /// and only the system track needs its speakers told apart; when the system track said
        /// nothing the meeting was in one room, and the microphone is split instead.
        case tracks([AudioSource: URL])
        /// An older recording where only the mix is left.
        case mixed(URL)
    }

    var audio: Audio
    var locale: Locale
    /// The transcript as it stands. Kept as the text when `transcribe` is false, and used to
    /// find the user's own voice in a mixed file.
    var lines: [TranscriptLine]
    /// Word timings of `lines` by line id, for the lines that have them.
    var words: [UUID: [TimedWord]] = [:]
    /// Replace the text with a new transcription.
    var transcribe: Bool
    /// Split the other side into individual voices, or the people at the microphone when
    /// nothing came from the computer.
    var identifySpeakers: Bool
}

nonisolated enum EnhancementProgress: Sendable {
    /// 0...1 within the step.
    case transcribing(Double)
    case identifyingSpeakers(Double)
    /// The complete new transcript, in time order. Always the last element.
    case finished([TranscriptLine])
}

/// The work done on a recording after it ended, with the optional models.
nonisolated protocol TranscriptEnhancing: Sendable {
    /// Whether the transcription model knows this language. Speaker identification does not
    /// depend on language.
    func supportsTranscription(in locale: Locale) -> Bool
    /// The models the request needs must be installed. Never downloads anything.
    func enhance(_ request: EnhancementRequest) -> AsyncThrowingStream<EnhancementProgress, Error>
}

// MARK: - Intelligence

nonisolated enum IntelligenceAvailability: Sendable, Equatable {
    case available
    case deviceNotEligible
    case appleIntelligenceNotEnabled
    case modelNotReady
    /// The user chose to do without a language model.
    case turnedOff
    /// A custom model is selected, but its server or model name is still missing.
    case notConfigured
}

/// Which language model writes summaries, answers in chat and settles project suggestions.
/// Stored by raw value in the user defaults, so never rename a case.
nonisolated enum IntelligenceProvider: String, Sendable, CaseIterable, Identifiable {
    /// No summaries and no chat.
    case off
    /// The on-device system model.
    case appleIntelligence
    /// A server the user brings, speaking the OpenAI chat completions API.
    case custom

    var id: String { rawValue }
}

/// The server behind `IntelligenceProvider.custom`.
nonisolated struct CustomModelConfiguration: Sendable, Equatable {
    static let defaultContextSize = 32_000
    /// The sizes Settings offers. The small ones are for models running on this Mac.
    static let contextSizes = [8_000, 16_000, 32_000, 64_000, 128_000, 256_000]
    /// Below this the budgets leave no room for a transcript next to the instructions.
    static let minimumContextSize = 2_000

    /// Up to and including the version segment, for example `https://api.openai.com/v1`.
    var baseURL = ""
    /// Empty for servers that need none, which is most of the ones running locally.
    var apiKey = ""
    var model = ""
    /// Tokens the model takes at once. The API has no way to ask for it.
    var contextSize = defaultContextSize

    /// The base URL as requests use it: trimmed, without a trailing slash, and without the
    /// endpoint path people tend to paste along with it. Nil unless it is an http(s) URL.
    var endpoint: URL? {
        var text = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        for suffix in ["/chat/completions", "/models"] where text.lowercased().hasSuffix(suffix) {
            text.removeLast(suffix.count)
        }
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host()?.isEmpty == false else { return nil }
        return url
    }

    var trimmedModel: String { model.trimmingCharacters(in: .whitespacesAndNewlines) }

    var isComplete: Bool { endpoint != nil && !trimmedModel.isEmpty }
}

nonisolated struct IntelligenceConfiguration: Sendable, Equatable {
    var provider = IntelligenceProvider.appleIntelligence
    var custom = CustomModelConfiguration()
}

nonisolated struct MeetingSummary: Codable, Sendable, Hashable {
    nonisolated struct ActionItem: Codable, Sendable, Equatable, Hashable {
        var task: String
        var owner: String?
    }

    var title: String = ""
    var overview: String = ""
    var keyPoints: [String] = []
    var decisions: [String] = []
    var actionItems: [ActionItem] = []
    /// The summary written in the user's own format, as Markdown. Set instead of the key
    /// points, decisions and action items when a template was in effect. Optional so the
    /// summaries stored before it existed still decode.
    var document: String?
}

/// What the user asks of summaries on top of what Memoir does by itself. Set once for every
/// meeting in Settings, and optionally per project, which then replaces the general ones.
nonisolated struct SummaryInstructions: Codable, Sendable, Hashable {
    /// Per field. The instructions take room in the model's context that the transcript
    /// then cannot use, and the on-device model has little of it.
    static let maximumLength = 2_000

    /// Free text added to the built-in rules, for example what to focus on or the tone.
    var guidance = ""
    /// Whether `template` replaces the standard sections. Separate from the text so turning
    /// the template off does not throw it away.
    var usesTemplate = false
    /// Markdown outline the model fills in.
    var template = ""

    init(guidance: String = "", usesTemplate: Bool = false, template: String = "") {
        self.guidance = guidance
        self.usesTemplate = usesTemplate
        self.template = template
    }

    /// Lenient so a build that stores more than this one knows still reads.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guidance = try container.decodeIfPresent(String.self, forKey: .guidance) ?? ""
        usesTemplate = try container.decodeIfPresent(Bool.self, forKey: .usesTemplate) ?? false
        template = try container.decodeIfPresent(String.self, forKey: .template) ?? ""
    }

    /// The guidance as the model gets it, nil when there is none.
    var activeGuidance: String? { Self.active(guidance) }

    /// The template as the model gets it, nil when the standard sections apply.
    var activeTemplate: String? { usesTemplate ? Self.active(template) : nil }

    /// Nothing here changes how a summary is written. A template that is switched off or
    /// empty does not count.
    var isDefault: Bool { activeGuidance == nil && activeTemplate == nil }

    private static func active(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(maximumLength))
    }
}

nonisolated enum SummaryProgress: Sendable {
    /// Long transcripts are condensed in chunks first. 0...1.
    case condensing(Double)
    /// The summary as generated so far.
    case partial(MeetingSummary)
    case finished(MeetingSummary)
}

nonisolated struct SummaryRequest: Sendable {
    var lines: [TranscriptLine]
    var attendees: [String]
    var date: Date
    var locale: Locale
    var instructions = SummaryInstructions()
}

nonisolated struct MeetingDigest: Sendable, Identifiable, Hashable {
    let id: UUID
    var title: String
    var date: Date
    var duration: TimeInterval
    var attendees: [String]
    var summary: MeetingSummary?
    var project: ProjectRef? = nil
}

nonisolated struct ProjectRef: Sendable, Identifiable, Hashable {
    let id: UUID
    var name: String
}

// MARK: - Project suggestions

/// What project suggestions know about one meeting, detached from the store.
nonisolated struct MeetingProfile: Sendable, Hashable, Identifiable {
    var digest: MeetingDigest
    /// EventKit event identifier. Every occurrence of a recurring event shares it, apart from
    /// occurrences the organizer edited on their own, which get a new one.
    var calendarEventID: String?
    /// False while the title is still the generated placeholder, which says nothing about the meeting.
    var hasCustomTitle: Bool

    var id: UUID { digest.id }
}

/// A project with the meetings already filed in it, most recent first.
nonisolated struct ProjectCandidate: Sendable, Hashable, Identifiable {
    var project: ProjectRef
    var meetings: [MeetingProfile]

    var id: UUID { project.id }
}

/// Why Memoir proposed a project. Stored by raw value in `Meeting.suggestionReasonRaw`, so
/// never rename a case.
nonisolated enum ProjectSuggestionReason: String, Sendable, CaseIterable, Codable {
    /// Another occurrence of the same recurring meeting is in the project.
    case series
    /// The same people meet in the project's meetings.
    case people
    /// The project's meetings are about the same things.
    case topic
    /// The meeting mentions the project by name.
    case name

    /// One line for the suggestion's tooltip. `seriesCount` is how many meetings of the same
    /// recurring event are in the project; without it the series line does without a number.
    func explanation(projectName: String, seriesCount: Int? = nil) -> String {
        switch self {
        case .series:
            switch seriesCount {
            case let count? where count > 1:
                String(localized: "Same recurring meeting as \(count) others in \(projectName)")
            case 1:
                String(localized: "Same recurring meeting as one in \(projectName)")
            default:
                String(localized: "Same recurring meeting as others in \(projectName)")
            }
        case .people:
            String(localized: "Same people as other meetings in \(projectName)")
        case .topic:
            String(localized: "Similar to other meetings in \(projectName)")
        case .name:
            String(localized: "Mentions \(projectName)")
        }
    }
}

/// The ambiguous case of a project suggestion, handed to the language model to settle.
nonisolated struct ProjectChoiceRequest: Sendable, Hashable {
    nonisolated struct Candidate: Sendable, Hashable {
        var project: ProjectRef
        /// A few of the project's meetings, most similar to `meeting` first.
        var examples: [MeetingDigest]
    }

    var meeting: MeetingDigest
    /// Best scoring first. Only these can come back from `Intelligence.chooseProject`.
    var candidates: [Candidate]
}

/// Read access to recorded meetings for retrieval during chat.
nonisolated protocol TranscriptCorpus: Sendable {
    func meetings() async -> [MeetingDigest]
    func lines(of meetingID: UUID) async -> [TranscriptLine]
}

nonisolated enum ChatScope: Sendable, Hashable {
    case meeting(UUID)
    case library
    /// The meetings filed in one project, and nothing else.
    case project(UUID)
}

nonisolated struct ChatTurn: Sendable, Hashable {
    nonisolated enum Role: String, Sendable, Codable {
        case user
        case assistant
    }

    var role: Role
    var text: String
}

nonisolated protocol ChatSessioning: Sendable {
    /// Streams the answer as cumulative text (each element replaces the previous one).
    /// In meeting scope, answers cite transcript positions as `[mm:ss]` or `[h:mm:ss]`.
    func respond(to question: String) -> AsyncThrowingStream<String, Error>
}

nonisolated protocol Intelligence: Sendable {
    /// Tells the engine which model the user picked. Chat sessions made before the call keep
    /// the model they were made with.
    func configure(_ configuration: IntelligenceConfiguration)
    var availability: IntelligenceAvailability { get }
    func prewarm()
    func summarize(_ request: SummaryRequest) -> AsyncThrowingStream<SummaryProgress, Error>
    func makeChatSession(
        scope: ChatScope,
        corpus: any TranscriptCorpus,
        history: [ChatTurn]
    ) async -> any ChatSessioning
    /// The id of the one candidate the meeting clearly belongs to, or nil when none does.
    /// Never returns an id that is not among `request.candidates`.
    func chooseProject(_ request: ProjectChoiceRequest) async throws -> UUID?
}

nonisolated extension Intelligence {
    func configure(_ configuration: IntelligenceConfiguration) {}
}

// MARK: - Calendar and detection (main actor)

nonisolated struct CalendarMeeting: Sendable, Identifiable, Hashable {
    /// EventKit event identifier.
    let id: String
    var title: String
    var start: Date
    var end: Date
    var attendees: [String]
    var joinURL: URL?
}

protocol CalendarProviding: AnyObject {
    var hasAccess: Bool { get }
    func requestAccess() async -> Bool
    /// A meeting-like event (call link or attendees) that is in progress or starts within 5 minutes.
    func current() -> CalendarMeeting?
    /// The next meeting-like event starting within the interval.
    func next(within interval: TimeInterval) -> CalendarMeeting?
}

nonisolated struct MeetingSuggestion: Sendable, Identifiable, Equatable {
    nonisolated enum Kind: Sendable, Equatable {
        case start
        case stop
    }

    var id = UUID()
    var kind: Kind
    /// The app that triggered the suggestion, if any.
    var appName: String?
    var bundleID: String?
    var event: CalendarMeeting?
}

nonisolated struct DetectionOptions: Sendable, Equatable {
    var microphoneApps = true
    var calendar = true
    var camera = true
    var mutedBundleIDs: Set<String> = []
}

protocol MeetingDetecting: AnyObject {
    /// `.start` suggestions while idle, `.stop` suggestions while recording.
    var suggestions: AsyncStream<MeetingSuggestion> { get }
    func start(options: DetectionOptions)
    func update(options: DetectionOptions)
    /// Memoir's own capture must not count as a meeting signal.
    func setRecording(_ isRecording: Bool)
    /// The user dismissed the hint. Starts the cooldown for that app or event.
    func dismissed(_ suggestion: MeetingSuggestion)
}

struct MeetingHintActions {
    /// Primary button: start (or stop) recording.
    var accept: () -> Void
    /// Closed by the user. Not called on auto-dismiss.
    var dismiss: () -> Void
    /// "Don't ask for this app". Nil when the suggestion has no app.
    var muteApp: (() -> Void)?
}

nonisolated enum MeetingHintStyle: Sendable, Equatable {
    /// A system notification, subject to the user's notification and Focus settings.
    case notification
    /// A tip that points at Memoir's menu bar icon.
    case menuBarTip
}

/// Reaches the user about a recording problem while the menu bar popover is closed.
protocol RecordingAlertPresenting: AnyObject {
    func show(_ message: String)
}

protocol MeetingHintPresenting: AnyObject {
    func show(_ suggestion: MeetingSuggestion, style: MeetingHintStyle, actions: MeetingHintActions)
    func hide()
}
