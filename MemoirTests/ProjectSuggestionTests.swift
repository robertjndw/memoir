import Foundation
import SwiftData
import Synchronization
import Testing
@testable import Memoir

// MARK: - Fakes

/// Records every `chooseProject` call and answers as told. Summaries finish at once with
/// `summary`, when there is one.
private nonisolated final class ChoosingIntelligence: Intelligence {
    enum Answer: Sendable {
        case last
        case none
        case failure
    }

    private struct NoChat: ChatSessioning {
        func respond(to question: String) -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { $0.finish() }
        }
    }

    let answer: Answer
    let summary: MeetingSummary?
    private let recorded = Mutex<[ProjectChoiceRequest]>([])

    init(answer: Answer = .last, summary: MeetingSummary? = nil) {
        self.answer = answer
        self.summary = summary
    }

    var requests: [ProjectChoiceRequest] { recorded.withLock { $0 } }

    var availability: IntelligenceAvailability { .available }
    func prewarm() {}

    func summarize(_ request: SummaryRequest) -> AsyncThrowingStream<SummaryProgress, Error> {
        let summary = summary
        return AsyncThrowingStream { continuation in
            if let summary { continuation.yield(.finished(summary)) }
            continuation.finish()
        }
    }

    func makeChatSession(scope: ChatScope, corpus: any TranscriptCorpus, history: [ChatTurn]) async -> any ChatSessioning {
        NoChat()
    }

    func chooseProject(_ request: ProjectChoiceRequest) async throws -> UUID? {
        recorded.withLock { $0.append(request) }
        switch answer {
        case .last: return request.candidates.last?.project.id
        case .none: return nil
        case .failure: throw IntelligenceError.timeout
        }
    }
}

private nonisolated struct SilentRecorder: AudioRecording {
    let folder: URL

    func start() async throws -> CaptureStreams {
        func finished<T>(_: T.Type) -> AsyncStream<T> { AsyncStream { $0.finish() } }
        return CaptureStreams(
            microphone: finished(CapturedAudio.self),
            system: finished(CapturedAudio.self),
            levels: finished(AudioLevels.self),
            unavailable: []
        )
    }

    func setMicrophoneMuted(_ muted: Bool) async -> TimeInterval? { nil }

    func stop() async -> RecordingOutput {
        RecordingOutput(audioURL: folder.appending(path: "audio.m4a"), duration: 3)
    }
}

// MARK: - Tests

@MainActor
@Suite(.serialized) struct ProjectSuggestionTests {
    private func makeModel(_ intelligence: ChoosingIntelligence = ChoosingIntelligence()) -> AppModel {
        let suite = "MemoirTests.projectSuggestions"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let settings = AppSettings(defaults: defaults)
        settings.autoSummarize = false
        var services = Services.inert
        services.intelligence = intelligence
        services.makeRecorder = { folder, _ in SilentRecorder(folder: folder) }
        return AppModel(settings: settings, container: .memoir(inMemory: true), services: services)
    }

    @discardableResult
    private func addMeeting(
        _ title: String,
        attendees: [String] = [],
        event: String? = nil,
        in project: Project? = nil,
        to model: AppModel
    ) -> Meeting {
        let meeting = Meeting(title: title, hasCustomTitle: true)
        meeting.status = .ready
        meeting.attendees = attendees
        meeting.calendarEventID = event
        model.context.insert(meeting)
        meeting.project = project
        return meeting
    }

    /// Two projects that look the same from this meeting's point of view.
    private func ambiguous(_ model: AppModel) -> (apollo: Project, gemini: Project, meeting: Meeting) {
        let apollo = model.createProject(name: "Apollo")
        let gemini = model.createProject(name: "Gemini")
        addMeeting("Kickoff", attendees: ["Ann", "Bo"], in: apollo, to: model)
        addMeeting("Kickoff", attendees: ["Ann", "Bo"], in: gemini, to: model)
        let meeting = addMeeting("Planning", attendees: ["Ann", "Bo"], to: model)
        return (apollo, gemini, meeting)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition())
    }

    @Test func seriesMatchSkipsTheModel() async {
        let intelligence = ChoosingIntelligence()
        let model = makeModel(intelligence)
        let apollo = model.createProject(name: "Apollo")
        let gemini = model.createProject(name: "Gemini")
        addMeeting("Standup", attendees: ["Ann", "Bo"], event: "E1", in: apollo, to: model)
        addMeeting("Standup", attendees: ["Ann", "Bo"], in: gemini, to: model)
        let meeting = addMeeting("Standup", attendees: ["Ann", "Bo"], event: "E1", to: model)

        await model.suggestProject(for: meeting)

        #expect(meeting.suggestedProjectID == apollo.id)
        #expect(meeting.suggestionReason == .series)
        #expect(intelligence.requests.isEmpty)
        #expect(model.suggestedProject(for: meeting) === apollo)
        #expect(model.suggestionExplanation(for: meeting) == "Same recurring meeting as one in Apollo")
    }

    @Test func ambiguousMeetingAsksTheModel() async throws {
        let intelligence = ChoosingIntelligence(answer: .last)
        let model = makeModel(intelligence)
        let (apollo, gemini, meeting) = ambiguous(model)

        await model.suggestProject(for: meeting)

        let request = try #require(intelligence.requests.first)
        #expect(intelligence.requests.count == 1)
        #expect(request.meeting.id == meeting.id)
        #expect(Set(request.candidates.map(\.project.id)) == [apollo.id, gemini.id])
        #expect(request.candidates.allSatisfy { $0.examples.count == 1 })
        #expect(meeting.suggestedProjectID == request.candidates.last?.project.id)
        #expect(meeting.suggestionReason == .people)
    }

    @Test func modelFailureOrNoneLeavesNoSuggestion() async {
        for answer in [ChoosingIntelligence.Answer.failure, .none] {
            let intelligence = ChoosingIntelligence(answer: answer)
            let model = makeModel(intelligence)
            let (_, _, meeting) = ambiguous(model)

            await model.suggestProject(for: meeting)

            #expect(intelligence.requests.count == 1)
            #expect(meeting.suggestedProjectID == nil)
            #expect(meeting.suggestionReasonRaw == nil)
            #expect(model.errorMessage == nil)
        }
    }

    @Test func seriesOnlyNeverAsksTheModel() async {
        let intelligence = ChoosingIntelligence()
        let model = makeModel(intelligence)
        let (_, _, meeting) = ambiguous(model)

        await model.suggestProject(for: meeting, seriesOnly: true)

        #expect(intelligence.requests.isEmpty)
        #expect(meeting.suggestedProjectID == nil)
    }

    @Test func settingOffSuggestsNothing() async {
        let intelligence = ChoosingIntelligence()
        let model = makeModel(intelligence)
        model.settings.suggestProjects = false
        let apollo = model.createProject(name: "Apollo")
        addMeeting("Standup", event: "E1", in: apollo, to: model)
        let meeting = addMeeting("Standup", event: "E1", to: model)
        let sibling = addMeeting("Standup", event: "E1", to: model)

        await model.suggestProject(for: meeting)
        model.assign(meeting, to: apollo)

        #expect(sibling.suggestedProjectID == nil)
        #expect(intelligence.requests.isEmpty)
    }

    @Test func nothingHappensWithoutProjectsOrForFiledMeetings() async {
        let intelligence = ChoosingIntelligence()
        let model = makeModel(intelligence)
        let meeting = addMeeting("Planning", attendees: ["Ann", "Bo"], to: model)
        await model.suggestProject(for: meeting)
        #expect(meeting.suggestedProjectID == nil)

        let (apollo, _, other) = ambiguous(model)
        model.assign(other, to: apollo)
        await model.suggestProject(for: other)
        #expect(other.suggestedProjectID == nil)
        #expect(intelligence.requests.isEmpty)
    }

    @Test func acceptFilesTheMeeting() async {
        let model = makeModel()
        let apollo = model.createProject(name: "Apollo")
        addMeeting("Standup", event: "E1", in: apollo, to: model)
        let meeting = addMeeting("Standup", event: "E1", to: model)
        await model.suggestProject(for: meeting)

        #expect(model.acceptSuggestion(for: meeting))

        #expect(meeting.project === apollo)
        #expect(meeting.suggestedProjectID == nil)
        #expect(meeting.suggestionReasonRaw == nil)
        #expect(model.suggestedProject(for: meeting) == nil)
        #expect(model.suggestionExplanation(for: meeting) == nil)
        #expect(!model.acceptSuggestion(for: meeting))
    }

    @Test func dismissedProjectIsNotSuggestedAgain() async {
        let intelligence = ChoosingIntelligence()
        let model = makeModel(intelligence)
        let apollo = model.createProject(name: "Apollo")
        addMeeting("Standup", event: "E1", in: apollo, to: model)
        let meeting = addMeeting("Standup", event: "E1", to: model)
        await model.suggestProject(for: meeting)
        #expect(meeting.suggestedProjectID == apollo.id)

        model.dismissSuggestion(for: meeting)
        #expect(meeting.declinedProjectIDs == [apollo.id])
        #expect(meeting.suggestedProjectID == nil)
        #expect(meeting.suggestionReasonRaw == nil)

        await model.suggestProject(for: meeting)
        #expect(meeting.suggestedProjectID == nil)
        #expect(intelligence.requests.isEmpty)

        // Dismissing with nothing pending changes nothing.
        model.dismissSuggestion(for: meeting)
        #expect(meeting.declinedProjectIDs == [apollo.id])
    }

    @Test func suggestionOfADeletedProjectIsDangling() {
        let model = makeModel()
        let meeting = addMeeting("Standup", to: model)
        meeting.suggestedProjectID = UUID()
        meeting.suggestionReasonRaw = ProjectSuggestionReason.topic.rawValue

        #expect(model.suggestedProject(for: meeting) == nil)
        #expect(model.suggestionExplanation(for: meeting) == nil)
        #expect(!model.acceptSuggestion(for: meeting))
        #expect(meeting.suggestedProjectID == nil)
        #expect(meeting.project == nil)
    }

    @Test func filingOneOccurrenceSuggestsTheSeries() async {
        let model = makeModel()
        let apollo = model.createProject(name: "Apollo")
        let gemini = model.createProject(name: "Gemini")
        let first = addMeeting("Standup", event: "E1", to: model)
        let second = addMeeting("Standup", event: "E1", to: model)
        let declined = addMeeting("Standup", event: "E1", to: model)
        declined.declinedProjectIDs = [apollo.id]
        let pending = addMeeting("Standup", event: "E1", to: model)
        pending.suggestedProjectID = gemini.id
        let filed = addMeeting("Standup", event: "E1", in: gemini, to: model)
        let unrelated = addMeeting("Standup", event: "E2", to: model)

        model.assign(first, to: apollo)

        #expect(second.suggestedProjectID == apollo.id)
        #expect(second.suggestionReason == .series)
        #expect(model.suggestionExplanation(for: second) == "Same recurring meeting as one in Apollo")
        #expect(declined.suggestedProjectID == nil)
        #expect(pending.suggestedProjectID == gemini.id)
        #expect(filed.suggestedProjectID == nil)
        #expect(unrelated.suggestedProjectID == nil)
        #expect(first.suggestedProjectID == nil)

        // Accepting it carries on through the rest of the series the same way.
        let third = addMeeting("Standup", event: "E1", to: model)
        #expect(model.acceptSuggestion(for: second))
        #expect(third.suggestedProjectID == apollo.id)
        #expect(model.suggestionExplanation(for: third) == "Same recurring meeting as 2 others in Apollo")
    }

    @Test func recordingStartSuggestsTheSeries() async throws {
        let intelligence = ChoosingIntelligence()
        let model = makeModel(intelligence)
        let apollo = model.createProject(name: "Apollo")
        addMeeting("Release weekly", attendees: ["Ann"], event: "E1", in: apollo, to: model)
        let event = CalendarMeeting(
            id: "E1", title: "Release weekly", start: .now, end: .now.addingTimeInterval(1800),
            attendees: ["Ann"], joinURL: nil
        )

        await model.startRecording(event: event, appName: nil, bundleID: nil)
        let id = try #require(model.recordingMeetingID)
        let meeting = try #require(model.meeting(with: id))
        defer { try? FileManager.default.removeItem(at: RecordingFiles.folder(for: id)) }

        try await waitUntil { meeting.suggestedProjectID != nil }
        #expect(meeting.suggestedProjectID == apollo.id)
        #expect(model.isRecording)
        await model.stopRecording()
        #expect(intelligence.requests.isEmpty)
    }

    @Test func finishedSummaryRunsTheFullSuggestion() async throws {
        let intelligence = ChoosingIntelligence(answer: .last, summary: MeetingSummary(title: "Planning", overview: "We planned the launch."))
        let model = makeModel(intelligence)
        let (_, _, meeting) = ambiguous(model)
        let segment = TranscriptSegment(line: TranscriptLine(speaker: .me, start: 0, end: 2, text: "Let's plan the launch."))
        model.context.insert(segment)
        segment.meeting = meeting

        await model.summarize(meeting)

        #expect(meeting.summary != nil)
        #expect(intelligence.requests.count == 1)
        #expect(meeting.suggestedProjectID != nil)
        #expect(model.summaryActivity[meeting.id] == nil)
    }
}
