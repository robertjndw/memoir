import AVFoundation
import Foundation
import SwiftData
import Synchronization
import Testing
@testable import Memoir

// MARK: - Fakes

/// Opens once and stays open. Lets a test hold an engine call at a point of its choosing.
nonisolated final class TestGate: Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        (stream, continuation) = AsyncStream.makeStream(of: Void.self)
    }

    func open() { continuation.finish() }

    func wait() async {
        for await _ in stream {}
    }
}

private nonisolated final class FakeRecorder: AudioRecording {
    let folder: URL
    let stopGate: TestGate?
    /// Leaves a part behind and reports no file, the way the recorder does when the mixdown throws.
    let failMixdown: Bool
    let issues: AsyncStream<RecordingIssue>

    init(
        folder: URL, stopGate: TestGate? = nil, failMixdown: Bool = false,
        issues: AsyncStream<RecordingIssue> = AsyncStream { $0.finish() }
    ) {
        self.folder = folder
        self.stopGate = stopGate
        self.failMixdown = failMixdown
        self.issues = issues
    }

    func start() async throws -> CaptureStreams {
        func finished<T>(_: T.Type) -> AsyncStream<T> { AsyncStream { $0.finish() } }
        return CaptureStreams(
            microphone: finished(CapturedAudio.self),
            system: finished(CapturedAudio.self),
            levels: finished(AudioLevels.self),
            unavailable: [],
            issues: issues
        )
    }

    func setMicrophoneMuted(_ muted: Bool) async -> TimeInterval? { nil }

    func stop() async -> RecordingOutput {
        await stopGate?.wait()
        if failMixdown {
            FileManager.default.createFile(atPath: folder.appending(path: "part-microphone-1-0ms.caf").path, contents: Data())
            return RecordingOutput(audioURL: nil, duration: 3)
        }
        return RecordingOutput(audioURL: folder.appending(path: "audio.m4a"), duration: 3)
    }
}

private final class RecordingAlerts: RecordingAlertPresenting {
    private(set) var messages: [String] = []
    func show(_ message: String) { messages.append(message) }
}

/// Delivers one final line when finished, like a recognizer flushing its last result.
private actor FakeTranscriber: Transcribing {
    let startGate: TestGate?
    let finishGate: TestGate?
    private var continuation: AsyncStream<TranscriptEvent>.Continuation?

    init(startGate: TestGate? = nil, finishGate: TestGate? = nil) {
        self.startGate = startGate
        self.finishGate = finishGate
    }

    func start(streams: CaptureStreams, locale: Locale, contextualStrings: [String]) async throws
        -> AsyncStream<TranscriptEvent>
    {
        await startGate?.wait()
        let (stream, continuation) = AsyncStream.makeStream(of: TranscriptEvent.self)
        self.continuation = continuation
        return stream
    }

    func finish() async {
        await finishGate?.wait()
        continuation?.yield(.update(TranscriptUpdate(speaker: .me, text: "Last words", start: 0.2, end: 1, isFinal: true)))
        continuation?.finish()
    }

    nonisolated func transcribe(file: URL, locale: Locale) -> AsyncThrowingStream<TranscriptUpdate, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

/// A language model that can come and go, and can hold a summary at a point of the test's choosing.
private nonisolated final class SwitchableIntelligence: Intelligence {
    private let current: Mutex<IntelligenceAvailability>
    private let summaryGate: TestGate?
    private let count = Mutex(0)

    init(_ availability: IntelligenceAvailability, summaryGate: TestGate? = nil) {
        current = Mutex(availability)
        self.summaryGate = summaryGate
    }

    var availability: IntelligenceAvailability {
        get { current.withLock { $0 } }
        set { current.withLock { $0 = newValue } }
    }

    var summaries: Int { count.withLock { $0 } }

    func prewarm() {}

    func summarize(_ request: SummaryRequest) -> AsyncThrowingStream<SummaryProgress, Error> {
        count.withLock { $0 += 1 }
        let gate = summaryGate
        return AsyncThrowingStream { continuation in
            Task {
                await gate?.wait()
                continuation.yield(.finished(MeetingSummary(title: "Wrap-up", overview: "Done.")))
                continuation.finish()
            }
        }
    }

    func makeChatSession(scope: ChatScope, corpus: any TranscriptCorpus, history: [ChatTurn]) async -> any ChatSessioning {
        await Services.inert.intelligence.makeChatSession(scope: scope, corpus: corpus, history: history)
    }

    func chooseProject(_ request: ProjectChoiceRequest) async throws -> UUID? { nil }
}

// MARK: - Recording lifecycle

@MainActor
@Suite(.serialized) struct RecordingLifecycleTests {
    private func makeModel(
        stopGate: TestGate? = nil,
        failMixdown: Bool = false,
        issues: AsyncStream<RecordingIssue> = AsyncStream { $0.finish() },
        alerts: RecordingAlerts? = nil,
        intelligence: (any Intelligence)? = nil,
        transcriber: @escaping @Sendable () -> any Transcribing = { FakeTranscriber() }
    ) -> AppModel {
        let suite = "MemoirTests.lifecycle"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        var services = Services.inert
        services.makeRecorder = { folder, _ in FakeRecorder(folder: folder, stopGate: stopGate, failMixdown: failMixdown, issues: issues) }
        if let alerts { services.alerts = alerts }
        services.makeTranscriber = transcriber
        if let intelligence { services.intelligence = intelligence }
        return AppModel(settings: AppSettings(defaults: defaults), container: .memoir(inMemory: true), services: services)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition())
    }

    /// Recording starts create the meeting's real folder; it must not outlive the test.
    private func cleanUp(_ id: UUID) {
        try? FileManager.default.removeItem(at: RecordingFiles.folder(for: id))
    }

    @Test func finishingMeetingCannotBeDeleted() async throws {
        let gate = TestGate()
        let model = makeModel(stopGate: gate)
        await model.startRecording()
        let id = try #require(model.recordingMeetingID)
        defer { cleanUp(id) }
        let meeting = try #require(model.meeting(with: id))
        #expect(model.activeMeetingID == id)

        let stop = Task { await model.stopRecording() }
        try await waitUntil { model.recordingState == .finishing(id) }
        #expect(model.recordingMeetingID == nil)
        #expect(model.activeMeetingID == id)

        model.delete(meeting)
        #expect(model.meeting(with: id) != nil)

        gate.open()
        await stop.value
        #expect(model.recordingState == .idle)
        #expect(model.activeMeetingID == nil)
        #expect(meeting.status == .ready)

        model.delete(meeting)
        #expect(model.meeting(with: id) == nil)
    }

    @Test func audioIsSavedBeforeTheTranscriptDrains() async throws {
        let finishGate = TestGate()
        let model = makeModel(transcriber: { FakeTranscriber(finishGate: finishGate) })
        await model.startRecording()
        let id = try #require(model.recordingMeetingID)
        defer { cleanUp(id) }
        let meeting = try #require(model.meeting(with: id))

        let stop = Task { await model.stopRecording() }
        try await waitUntil { meeting.hasAudio }
        #expect(model.recordingState == .finishing(id))
        #expect(meeting.duration == 3)
        #expect(!meeting.hasChanges)

        finishGate.open()
        await stop.value
        #expect(meeting.sortedLines.map(\.text) == ["Last words"])
    }

    @Test func finishRecordingWaitsForAStopInFlight() async throws {
        let gate = TestGate()
        let model = makeModel(stopGate: gate)
        await model.startRecording()
        let id = try #require(model.recordingMeetingID)
        defer { cleanUp(id) }

        let stop = Task { await model.stopRecording() }
        try await waitUntil { model.recordingState == .finishing(id) }
        let finish = Task { await model.finishRecording() }
        // Held well past where a deadline poll would have spun; the stop must still complete.
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.recordingState == .finishing(id))
        gate.open()
        #expect(await finish.value == .saved(id))
        await stop.value
        #expect(model.recordingState == .idle)
    }

    @Test func stopDuringTranscriberStartKeepsTheTranscript() async throws {
        let startGate = TestGate()
        let model = makeModel(transcriber: { FakeTranscriber(startGate: startGate) })
        let start = Task { await model.startRecording() }
        try await waitUntil { model.isRecording }
        let id = try #require(model.recordingMeetingID)
        defer { cleanUp(id) }

        let stop = Task { await model.stopRecording() }
        try await waitUntil { model.recordingState == .finishing(id) }
        startGate.open()
        await start.value
        await stop.value

        let meeting = try #require(model.meeting(with: id))
        #expect(meeting.sortedLines.map(\.text) == ["Last words"])
        #expect(meeting.status == .ready)
    }

    @Test func failedMixdownIsReported() async throws {
        let model = makeModel(failMixdown: true)
        await model.startRecording()
        let id = try #require(model.recordingMeetingID)
        defer { cleanUp(id) }

        #expect(await model.finishRecording() == .savedWithoutAudio(id))
        #expect(model.errorMessage != nil)
        #expect(model.meeting(with: id)?.hasAudio == false)
    }

    @Test func failedMixdownPostsAnAlert() async throws {
        let alerts = RecordingAlerts()
        let model = makeModel(failMixdown: true, alerts: alerts)
        await model.startRecording()
        let id = try #require(model.recordingMeetingID)
        defer { cleanUp(id) }

        _ = await model.finishRecording()
        #expect(alerts.messages == [model.errorMessage])
    }

    @Test func recorderIssuePostsAnAlert() async throws {
        let (issues, continuation) = AsyncStream.makeStream(of: RecordingIssue.self)
        let alerts = RecordingAlerts()
        let model = makeModel(issues: issues, alerts: alerts)
        await model.startRecording()
        let id = try #require(model.recordingMeetingID)
        defer { cleanUp(id) }

        continuation.yield(.microphoneStalled)
        try await waitUntil { !alerts.messages.isEmpty }
        #expect(alerts.messages == [RecordingIssue.microphoneStalled.message])
        #expect(model.errorMessage == RecordingIssue.microphoneStalled.message)
        continuation.finish()
    }

    @Test func failedStartPostsAnAlert() async {
        let alerts = RecordingAlerts()
        var services = Services.inert
        services.alerts = alerts
        let model = AppModel(settings: makeModel().settings, container: .memoir(inMemory: true), services: services)
        await model.startRecording()
        #expect(model.recordingState == .idle)
        #expect(alerts.messages == [model.errorMessage])
        #expect(alerts.messages.count == 1)
    }

    @Test func nothingToFinishWhenTheStartFails() async {
        // The inert recorder refuses to start, like one without any audio source.
        let model = AppModel(settings: makeModel().settings, container: .memoir(inMemory: true), services: .inert)
        await model.startRecording()
        #expect(model.recordingState == .idle)
        #expect(model.errorMessage != nil)
        #expect(await model.finishRecording() == .notStarted)
    }

    @Test func interruptedRecordingGetsItsAudioBack() async throws {
        let model = makeModel()
        let meeting = Meeting(title: "Crashed")
        model.context.insert(meeting)
        try model.context.save()
        let folder = RecordingFiles.folder(for: meeting.id)
        defer { cleanUp(meeting.id) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = try AudioFixtures.part(
            in: folder, name: "part-microphone-1-500ms", offset: 0.5,
            buffer: AudioFixtures.sine(frequency: 440, sampleRate: 48_000, channels: 1, seconds: 1)
        )

        let root = try AudioFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        model.cleanupDirectory = root
        await model.recoverAudio()
        #expect(meeting.hasAudio)
        #expect(abs(meeting.duration - 1.5) < 0.01)
        #expect(FileManager.default.fileExists(atPath: RecordingFiles.audioURL(for: meeting.id).path))
        #expect(!RecordingRecovery.hasParts(in: folder))
    }

    // MARK: Work after the recording

    @Test func workAfterTheStopIsMarkedUntilItIsDone() async throws {
        let summaryGate = TestGate()
        let model = makeModel(intelligence: SwitchableIntelligence(.available, summaryGate: summaryGate))
        await model.startRecording()
        let id = try #require(model.recordingMeetingID)
        defer { cleanUp(id) }
        let meeting = try #require(model.meeting(with: id))

        await model.stopRecording()
        try await waitUntil { model.summaryActivity[id]?.isRunning == true }
        #expect(meeting.needsPostProcessing == true)
        #expect(!meeting.hasChanges)

        summaryGate.open()
        try await waitUntil { !model.postProcessing.contains(id) }
        #expect(meeting.summary?.title == "Wrap-up")
        #expect(meeting.needsPostProcessing == nil)
        #expect(!meeting.hasChanges)
    }

    @Test func aSummaryWithoutItsModelIsWrittenOnceTheModelIsThere() async throws {
        let intelligence = SwitchableIntelligence(.modelNotReady)
        let model = makeModel(intelligence: intelligence)
        await model.startRecording()
        let id = try #require(model.recordingMeetingID)
        defer { cleanUp(id) }
        let meeting = try #require(model.meeting(with: id))

        await model.stopRecording()
        try await waitUntil { !model.postProcessing.contains(id) }
        #expect(meeting.summary == nil)
        #expect(meeting.needsPostProcessing == true)

        // What the launch does. The model is still missing, so nothing changes.
        await model.resumePostProcessing()
        #expect(meeting.needsPostProcessing == true)
        #expect(intelligence.summaries == 0)

        // The periodic refresh notices the model and resumes on its own.
        intelligence.availability = .available
        model.refresh()
        try await waitUntil { meeting.needsPostProcessing == nil }
        #expect(meeting.summary?.title == "Wrap-up")
        #expect(intelligence.summaries == 1)
    }

    @Test func aModelTheUserTurnedOffIsNotWaitedFor() async throws {
        let model = makeModel(intelligence: SwitchableIntelligence(.turnedOff))
        await model.startRecording()
        let id = try #require(model.recordingMeetingID)
        defer { cleanUp(id) }
        let meeting = try #require(model.meeting(with: id))

        await model.stopRecording()
        try await waitUntil { !model.postProcessing.contains(id) }
        #expect(meeting.summary == nil)
        #expect(meeting.needsPostProcessing == nil)
    }

    @Test func anInterruptedRecordingIsSummarizedAfterTheLaunch() async throws {
        let intelligence = SwitchableIntelligence(.available)
        let model = makeModel(intelligence: intelligence)
        let meeting = Meeting(title: "Crashed")
        model.context.insert(meeting)
        let segment = TranscriptSegment(line: TranscriptLine(speaker: .me, start: 0, end: 2, text: "Before the crash."))
        model.context.insert(segment)
        segment.meeting = meeting
        try model.context.save()
        defer { cleanUp(meeting.id) }

        model.closeInterruptedRecordings()
        #expect(meeting.status == .ready)
        #expect(meeting.needsPostProcessing == true)

        await model.resumePostProcessing()
        #expect(meeting.summary?.title == "Wrap-up")
        #expect(meeting.needsPostProcessing == nil)
    }

    @Test func aMeetingCanBeDeletedWhileItsWorkResumes() async throws {
        let summaryGate = TestGate()
        let model = makeModel(intelligence: SwitchableIntelligence(.available, summaryGate: summaryGate))
        let meeting = Meeting(title: "Gone")
        meeting.status = .ready
        meeting.needsPostProcessing = true
        model.context.insert(meeting)
        let segment = TranscriptSegment(line: TranscriptLine(speaker: .me, start: 0, end: 2, text: "Soon deleted."))
        model.context.insert(segment)
        segment.meeting = meeting
        try model.context.save()
        let id = meeting.id
        defer { cleanUp(id) }

        let resume = Task { await model.resumePostProcessing() }
        try await waitUntil { model.summaryActivity[id]?.isRunning == true }
        model.delete(meeting)
        summaryGate.open()
        await resume.value
        #expect(model.meeting(with: id) == nil)
        #expect(!model.postProcessing.contains(id))
    }

    // MARK: Stalled transcriber

    @Test func aStalledTranscriberCannotHoldUpTheStop() async throws {
        let finishGate = TestGate()
        let model = makeModel(transcriber: { FakeTranscriber(finishGate: finishGate) })
        model.transcriptDrainLimit = .milliseconds(100)
        await model.startRecording()
        let first = try #require(model.recordingMeetingID)
        defer { cleanUp(first) }

        await model.stopRecording()
        #expect(model.recordingState == .idle)
        #expect(model.errorMessage != nil)
        let meeting = try #require(model.meeting(with: first))
        #expect(meeting.status == .ready)
        #expect(meeting.hasAudio)

        await model.startRecording()
        let second = try #require(model.recordingMeetingID)
        defer { cleanUp(second) }
        #expect(second != first)

        // The first transcriber finally delivers. Its line must reach neither recording.
        finishGate.open()
        try await Task.sleep(for: .milliseconds(100))
        #expect(meeting.segments.isEmpty)
        #expect(model.liveLines.isEmpty)

        await model.stopRecording()
        #expect(model.recordingState == .idle)
        #expect(model.meeting(with: second)?.sortedLines.map(\.text) == ["Last words"])
    }

    @Test func aStalledTranscriberStartCannotHoldUpTheStop() async throws {
        let startGate = TestGate()
        let model = makeModel(transcriber: { FakeTranscriber(startGate: startGate) })
        model.transcriptDrainLimit = .milliseconds(100)
        let start = Task { await model.startRecording() }
        try await waitUntil { model.isRecording }
        let first = try #require(model.recordingMeetingID)
        defer { cleanUp(first) }

        await model.stopRecording()
        #expect(model.recordingState == .idle)
        #expect(model.errorMessage != nil)

        // The start returns late, during the next recording, and must leave it alone.
        let next = Task { await model.startRecording() }
        try await waitUntil { model.isRecording }
        let second = try #require(model.recordingMeetingID)
        defer { cleanUp(second) }
        startGate.open()
        await start.value
        await next.value
        await model.stopRecording()
        #expect(model.meeting(with: second)?.sortedLines.map(\.text) == ["Last words"])
        #expect(model.meeting(with: first)?.segments.isEmpty == true)
    }
}

// MARK: - Recovery from part files

@Suite struct RecordingRecoveryTests {
    @Test func partNamesParse() {
        #expect(RecordingRecovery.parse("part-microphone-1-0ms.caf")
            == .init(source: .microphone, index: 1, offset: 0))
        #expect(RecordingRecovery.parse("part-system-12-2100ms.caf")
            == .init(source: .system, index: 12, offset: 2.1))
        #expect(RecordingRecovery.parse("part-system-1--15ms.caf")
            == .init(source: .system, index: 1, offset: -0.015))
        #expect(RecordingRecovery.parse("audio.m4a") == nil)
        #expect(RecordingRecovery.parse(".audio-mixing.m4a") == nil)
        #expect(RecordingRecovery.parse("part-camera-1-0ms.caf") == nil)
        #expect(RecordingRecovery.parse("part-microphone-1-0ms.caf.tmp") == nil)
    }

    /// Ties the parser to the names `SourcePipeline` writes.
    @Test func segmentsRebuiltFromPipelineParts() throws {
        let folder = try AudioFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (_, continuation) = AsyncStream.makeStream(of: CapturedAudio.self)
        let start = HostClock.now
        let pipeline = SourcePipeline(
            source: .system, folder: folder, startHostTime: start,
            continuation: continuation, levels: nil
        )
        pipeline.process(
            AudioFixtures.sine(frequency: 440, sampleRate: 48_000, channels: 2, seconds: 1),
            hostTime: start + HostClock.ticks(forSeconds: 0.25)
        )
        pipeline.process(
            AudioFixtures.sine(frequency: 440, sampleRate: 44_100, channels: 1, seconds: 0.5),
            hostTime: start + HostClock.ticks(forSeconds: 2)
        )
        let written = pipeline.finish()

        let rebuilt = RecordingRecovery.segments(in: folder)
        #expect(rebuilt.map(\.url.lastPathComponent) == written.map(\.url.lastPathComponent))
        #expect(rebuilt.map(\.frames) == written.map(\.frames))
        #expect(rebuilt.map(\.sampleRate) == written.map(\.sampleRate))
        for (a, b) in zip(rebuilt, written) {
            #expect(abs(a.offset - b.offset) < 0.001)
        }
    }

    @Test func recoveryMixesPartsAndCanRunAgain() throws {
        let folder = try AudioFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try AudioFixtures.part(
            in: folder, name: "part-microphone-1-0ms", offset: 0,
            buffer: AudioFixtures.sine(frequency: 440, sampleRate: 48_000, channels: 1, seconds: 1)
        )
        _ = try AudioFixtures.part(
            in: folder, name: "part-system-1-2000ms", offset: 2,
            buffer: AudioFixtures.sine(frequency: 660, sampleRate: 48_000, channels: 2, seconds: 1)
        )

        let duration = try #require(try RecordingRecovery.recoverNow(folder: folder))
        #expect(abs(duration - 3) < 0.01)
        let audio = folder.appending(path: "audio.m4a")
        #expect(try AudioFixtures.rms(of: audio, from: 2.2, to: 2.8) > 0.2)
        #expect(!RecordingRecovery.hasParts(in: folder))

        // A second run finds the finished file and adopts it.
        let again = try #require(try RecordingRecovery.recoverNow(folder: folder))
        #expect(abs(again - duration) < 0.05)
    }

    @Test func existingMixIsAdoptedAndLeftoverPartsRemoved() throws {
        let folder = try AudioFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let part = try AudioFixtures.part(
            in: folder, name: "part-microphone-1-0ms", offset: 0,
            buffer: AudioFixtures.sine(frequency: 440, sampleRate: 48_000, channels: 1, seconds: 2)
        )
        let audio = folder.appending(path: "audio.m4a")
        _ = try #require(try AudioMixdown.mix([part], to: audio))
        let modified = try FileManager.default.attributesOfItem(atPath: audio.path)[.modificationDate] as? Date

        let duration = try #require(try RecordingRecovery.recoverNow(folder: folder))
        #expect(abs(duration - 2) < 0.05)
        #expect(!RecordingRecovery.hasParts(in: folder))
        #expect(try FileManager.default.attributesOfItem(atPath: audio.path)[.modificationDate] as? Date == modified)
    }

    @Test func leftoverPartsBecomeTracksOnlyNextToACompleteMix() async throws {
        let folder = try AudioFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let part = try AudioFixtures.part(
            in: folder, name: "part-system-1-500ms", offset: 0.5,
            buffer: AudioFixtures.sine(frequency: 440, sampleRate: 48_000, channels: 2, seconds: 1)
        )
        FileManager.default.createFile(atPath: folder.appending(path: "track-microphone.caf").path, contents: Data([0]))

        // Without the mix the parts are the recording itself.
        #expect(await RecordingRecovery.takeLeftoverTracks(in: folder, render: true).isEmpty)
        #expect(RecordingRecovery.hasParts(in: folder))

        _ = try AudioMixdown.mix([part], to: folder.appending(path: "audio.m4a"))
        let tracks = await RecordingRecovery.takeLeftoverTracks(in: folder, render: true)
        #expect(Set(tracks.keys) == [.system])
        let track = try #require(tracks[.system])
        #expect(track.lastPathComponent == "track-system.caf")
        #expect(try AudioFixtures.rms(of: track, from: 0.7, to: 1.3) > 0.2)
        #expect(!RecordingRecovery.hasParts(in: folder))
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "track-microphone.caf").path))
    }

    @Test func unreadablePartsAreKept() throws {
        let folder = try AudioFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let broken = folder.appending(path: "part-microphone-1-0ms.caf")
        FileManager.default.createFile(atPath: broken.path, contents: Data())

        #expect(try RecordingRecovery.recoverNow(folder: folder) == nil)
        #expect(FileManager.default.fileExists(atPath: broken.path))
        #expect(try RecordingRecovery.recoverNow(folder: folder.appending(path: "missing")) == nil)
    }
}
