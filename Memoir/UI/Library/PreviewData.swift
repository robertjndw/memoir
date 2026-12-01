#if DEBUG
import Foundation
import SwiftData
import SwiftUI
import Synchronization

// Debug-only, so previews using any of this need `#if DEBUG` as well or Release won't build.
//
// The canvas can run a preview body more than once. Keep the model in
// `@Previewable @State var model = AppModel.preview(...)` so it's only built once, and feed
// meeting lists through `QueriedMeetings`. Lists built from a plain array of models crash
// in the macOS List diffing; going through @Query like the Library does doesn't.

extension AppModel {
    /// Fresh settings and an empty in-memory store on every call. Use `configure` to set up
    /// a recording or extra data before any view sees the model.
    static func preview(
        services: Services = .preview,
        hasCompletedOnboarding: Bool = false,
        samples: Bool = false,
        configure: (AppModel) -> Void = { _ in }
    ) -> AppModel {
        let suite = "Memoir.preview"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        // Keeps previews out of the keychain.
        let settings = AppSettings(defaults: defaults, secrets: InMemorySecretStore())
        settings.hasCompletedOnboarding = hasCompletedOnboarding
        let model = AppModel(settings: settings, container: .memoir(inMemory: true), services: services)
        if samples { Meeting.samples(in: model.context) }
        configure(model)
        // Without this, autosave kicks in right as a List attaches to its window and the
        // List crashes now and then.
        try? model.context.save()
        return model
    }

    /// The stored meeting with this title. Previews only, so a missing title is a typo.
    func previewMeeting(_ title: String) -> Meeting {
        let descriptor = FetchDescriptor<Meeting>(predicate: #Predicate { $0.title == title })
        guard let meeting = try? context.fetch(descriptor).first else {
            preconditionFailure("No preview meeting titled \(title)")
        }
        return meeting
    }
}

/// Hands a preview the meetings in the environment's store through `@Query`, newest first.
struct QueriedMeetings<Content: View>: View {
    @Query(sort: \Meeting.startDate, order: .reverse) private var meetings: [Meeting]
    @ViewBuilder var content: ([Meeting]) -> Content

    var body: some View {
        content(meetings)
    }
}

/// The same for projects, by name.
struct QueriedProjects<Content: View>: View {
    @Query(sort: \Project.name) private var projects: [Project]
    @ViewBuilder var content: ([Project]) -> Content

    var body: some View {
        content(projects)
    }
}

extension Services {
    /// `inert`, but with Apple Intelligence available and canned answers, so summary and chat
    /// previews don't all show "unavailable".
    static var preview: Services {
        var services = Services.inert
        services.intelligence = PreviewIntelligence()
        return services
    }
}

extension Services {
    /// `preview` with optional models that download for real in the canvas, and a transcription
    /// model that knows every language.
    static func preview(optionalModels: PreviewOptionalModels) -> Services {
        var services = Services.preview
        services.optionalModels = optionalModels
        services.enhancer = PreviewEnhancer()
        return services
    }
}

/// Optional models that pretend to download. Starts with `installed` on disk, and every
/// install behaves as `install` says.
nonisolated final class PreviewOptionalModels: OptionalModelManaging {
    enum Install: Sendable {
        /// Counts up over a couple of seconds and installs.
        case succeed
        /// Gets partway and fails with this message.
        case fail(String)
        /// Stops at this fraction and never finishes, to look at the downloading state.
        case stall(at: Double)
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
    }

    private let installed: Mutex<[OptionalModel: Int64]>
    private let behavior: Install

    init(installed: [OptionalModel: Int64] = [:], install: Install = .succeed) {
        self.installed = Mutex(installed)
        behavior = install
    }

    func isInstalled(_ model: OptionalModel) async -> Bool {
        installed.withLock { $0[model] != nil }
    }

    func installedSize(of model: OptionalModel) async -> Int64? {
        installed.withLock { $0[model] }
    }

    func install(_ model: OptionalModel) -> AsyncThrowingStream<Double, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                switch self.behavior {
                case .succeed:
                    for step in 1...10 {
                        try? await Task.sleep(for: .milliseconds(200))
                        guard !Task.isCancelled else {
                            continuation.finish()
                            return
                        }
                        continuation.yield(Double(step) / 10)
                    }
                    self.installed.withLock { $0[model] = model.downloadSize }
                    continuation.finish()
                case .fail(let message):
                    continuation.yield(0.3)
                    try? await Task.sleep(for: .milliseconds(600))
                    continuation.finish(throwing: Failure(errorDescription: message))
                case .stall(let fraction):
                    continuation.yield(fraction)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func remove(_ model: OptionalModel) async throws {
        _ = installed.withLock { $0.removeValue(forKey: model) }
    }
}

private nonisolated struct PreviewEnhancer: TranscriptEnhancing {
    func supportsTranscription(in locale: Locale) -> Bool { true }
    func enhance(_ request: EnhancementRequest) -> AsyncThrowingStream<EnhancementProgress, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

private nonisolated struct PreviewIntelligence: Intelligence {
    private struct Session: ChatSessioning {
        func respond(to question: String) -> AsyncThrowingStream<String, Error> {
            let answer = "The team agreed to launch on **the first Monday of next month** [0:31]. Maya updates the prototype before then [0:16]."
            return AsyncThrowingStream { continuation in
                let task = Task {
                    var text = ""
                    for word in answer.split(separator: " ") {
                        try? await Task.sleep(for: .milliseconds(60))
                        if Task.isCancelled { break }
                        text += text.isEmpty ? String(word) : " \(word)"
                        continuation.yield(text)
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }
    }

    var availability: IntelligenceAvailability { .available }
    func prewarm() {}

    func summarize(_ request: SummaryRequest) -> AsyncThrowingStream<SummaryProgress, Error> {
        // A template in effect streams the canned document, so the previews show both shapes.
        let asDocument = request.instructions.activeTemplate != nil
        let full = asDocument ? MeetingSummary.documentSample : MeetingSummary.sample
        let document = full.document ?? ""
        let steps = asDocument
            ? [
                MeetingSummary(title: full.title, overview: full.overview),
                MeetingSummary(title: full.title, overview: full.overview, document: String(document.prefix(document.count / 3))),
                MeetingSummary(title: full.title, overview: full.overview, document: String(document.prefix(document.count * 2 / 3))),
            ]
            : [
                MeetingSummary(title: full.title, overview: full.overview),
                MeetingSummary(title: full.title, overview: full.overview, keyPoints: full.keyPoints),
                MeetingSummary(title: full.title, overview: full.overview, keyPoints: full.keyPoints, decisions: full.decisions),
            ]
        return AsyncThrowingStream { continuation in
            let task = Task {
                for step in steps {
                    try? await Task.sleep(for: .milliseconds(400))
                    continuation.yield(.partial(step))
                }
                continuation.yield(.finished(full))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func makeChatSession(scope: ChatScope, corpus: any TranscriptCorpus, history: [ChatTurn]) async
        -> any ChatSessioning
    {
        Session()
    }

    /// Always the best scoring candidate, after a pause like the real model's.
    func chooseProject(_ request: ProjectChoiceRequest) async throws -> UUID? {
        try await Task.sleep(for: .milliseconds(600))
        return request.candidates.first?.project.id
    }
}

extension Meeting {
    /// Sample meetings for previews: one finished with summary and transcript, one without a
    /// summary, one from a few days ago with audio but no transcript, and one whose speakers
    /// were identified, partly named. "Onboarding Redesign" holds the review, the planning
    /// sync and the workshop, "Finance" the call, and the voice note is in no project.
    @discardableResult
    static func samples(in context: ModelContext) -> [Meeting] {
        let now = Date.now

        let review = Meeting(title: "Design Review", hasCustomTitle: true, startDate: now.addingTimeInterval(-3 * 3600))
        review.status = .ready
        review.duration = 42 * 60
        review.sourceAppName = "FaceTime"
        review.sourceAppBundleID = "com.apple.FaceTime"
        review.attendees = ["Maya Chen", "Jonas Weber"]
        review.summary = MeetingSummary(
            title: "Design Review",
            overview: "The team agreed on the new onboarding flow and a launch date.",
            keyPoints: ["Onboarding drops from five steps to three", "Dark mode ships with the first release"],
            decisions: ["Launch on the first Monday of next month"],
            actionItems: [.init(task: "Update the prototype", owner: "Maya"), .init(task: "Write release notes", owner: nil)]
        )
        add(sampleLines, to: review, in: context)

        let call = Meeting(title: "Call at 9:15 AM", startDate: now.addingTimeInterval(-26 * 3600))
        call.status = .ready
        call.duration = 65 * 60
        call.sourceAppName = "Zoom"
        call.sourceAppBundleID = "us.zoom.xos"
        add([
            TranscriptLine(speaker: .unknown, start: 0, end: 6, text: "Quick sync about the budget numbers."),
            TranscriptLine(speaker: .unknown, start: 14, end: 20, text: "Numbers look fine to me."),
        ], to: call, in: context)

        let voiceNote = Meeting(title: "Voice Note", startDate: now.addingTimeInterval(-5 * 24 * 3600))
        voiceNote.status = .ready
        voiceNote.duration = 3 * 60
        voiceNote.hasAudio = true
        context.insert(voiceNote)

        let planning = Meeting(title: "Planning Sync", hasCustomTitle: true, startDate: now.addingTimeInterval(-50 * 3600))
        planning.status = .ready
        planning.duration = 28 * 60
        planning.sourceAppName = "Zoom"
        planning.sourceAppBundleID = "us.zoom.xos"
        planning.hasAudio = true
        planning.attendees = ["Maya Chen", "Jonas Weber", "Priya Raman"]
        planning.speakerNames = [1: "Maya Chen"]
        add(identifiedLines, to: planning, in: context)

        let workshop = Meeting(title: "Roadmap Workshop", hasCustomTitle: true, startDate: now.addingTimeInterval(-74 * 3600))
        workshop.status = .ready
        workshop.duration = 51 * 60
        workshop.hasAudio = true
        workshop.attendees = ["Maya Chen", "Jonas Weber"]
        workshop.speakerNames = [2: "Maya Chen", 3: "Sam Okafor"]
        add(inPersonLines, to: workshop, in: context)

        let onboarding = Project(name: "Onboarding Redesign", color: .purple, symbol: "rectangle.on.rectangle")
        let finance = Project(name: "Finance", color: .green, symbol: "chart.bar")
        context.insert(onboarding)
        context.insert(finance)
        review.project = onboarding
        planning.project = onboarding
        // So naming the planning sync suggests the people who usually speak in the project.
        workshop.project = onboarding
        call.project = finance
        // The unfiled voice note shows the suggestion chip.
        voiceNote.suggestedProjectID = onboarding.id
        voiceNote.suggestionReasonRaw = ProjectSuggestionReason.topic.rawValue

        return [review, call, voiceNote, planning, workshop]
    }

    /// A meeting around one microphone, where everyone is a numbered voice and nobody is "You".
    static let inPersonLines: [TranscriptLine] = [
        TranscriptLine(speaker: .unknown, start: 2, end: 8, text: "Shall we start with what slipped last quarter?", voice: 1),
        TranscriptLine(speaker: .unknown, start: 9, end: 16, text: "The importer did. We underestimated the migration work.", voice: 2),
        TranscriptLine(speaker: .unknown, start: 17, end: 22, text: "And nobody owned the rollout plan.", voice: 2),
        TranscriptLine(speaker: .unknown, start: 23, end: 29, text: "I can take that this time, if we cut the scope a little.", voice: 3),
        TranscriptLine(speaker: .unknown, start: 30, end: 35, text: "Fine by me. Let's write down what we drop.", voice: 1),
    ]

    /// A call whose other side was split into three voices.
    static let identifiedLines: [TranscriptLine] = [
        TranscriptLine(speaker: .me, start: 1, end: 6, text: "Morning everyone. Let's go through the plan for next quarter."),
        TranscriptLine(speaker: .others, start: 7, end: 13, text: "I drafted the roadmap. Onboarding is the first big item.", voice: 1),
        TranscriptLine(speaker: .others, start: 14, end: 19, text: "We should keep it to three steps like we said.", voice: 1),
        TranscriptLine(speaker: .others, start: 20, end: 26, text: "From the support side, the permissions step causes most tickets.", voice: 2),
        TranscriptLine(speaker: .me, start: 27, end: 31, text: "Good to know. Priya, can you send me the numbers?"),
        TranscriptLine(speaker: .others, start: 32, end: 38, text: "I can pull those together by Thursday.", voice: 3),
        TranscriptLine(speaker: .others, start: 39, end: 44, text: "And I'll add the five most common questions.", voice: 2),
    ]

    /// A short two-speaker exchange, also used as the live transcript of a preview recording.
    static let sampleLines: [TranscriptLine] = [
        TranscriptLine(speaker: .me, start: 2, end: 8, text: "Thanks for joining. Let's start with the onboarding flow."),
        TranscriptLine(speaker: .me, start: 9, end: 15, text: "I think three steps is the right number."),
        TranscriptLine(speaker: .others, start: 16, end: 22, text: "Agreed. The permissions step can move into the first run."),
        TranscriptLine(speaker: .others, start: 24, end: 30, text: "We should also confirm the launch date today."),
        TranscriptLine(speaker: .me, start: 31, end: 37, text: "Let's say the first Monday of next month."),
    ]

    private static func add(_ lines: [TranscriptLine], to meeting: Meeting, in context: ModelContext) {
        context.insert(meeting)
        for line in lines {
            let segment = TranscriptSegment(line: line)
            context.insert(segment)
            segment.meeting = meeting
        }
    }
}
#endif
