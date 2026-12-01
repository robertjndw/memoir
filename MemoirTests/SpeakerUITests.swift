import Foundation
import Synchronization
import Testing
@testable import Memoir

struct SpeakerUITests {
    private func line(_ speaker: Speaker, _ start: TimeInterval, voice: Int? = nil) -> TranscriptLine {
        TranscriptLine(speaker: speaker, start: start, end: start + 1, text: "t", voice: voice)
    }

    // MARK: - Grouping

    @Test func eachVoiceStartsItsOwnBlock() {
        let lines = [
            line(.me, 0),
            line(.others, 2, voice: 1),
            line(.others, 4, voice: 1),
            line(.others, 6, voice: 2),
            line(.others, 8, voice: 1),
        ]
        let blocks = TranscriptGrouping.blocks(lines)
        #expect(blocks.map(\.speaker.voice) == [nil, 1, 2, 1])
        #expect(blocks.map { $0.lines.count } == [1, 2, 1, 1])
        #expect(TranscriptGrouping.rows(lines).map(\.startsBlock) == [true, true, false, true, true])
    }

    @Test func unidentifiedOthersStillGroupTogether() {
        let lines = [line(.others, 0), line(.others, 2), line(.others, 4, voice: 1)]
        #expect(TranscriptGrouping.rows(lines).map(\.startsBlock) == [true, false, true])
    }

    // MARK: - Palette

    @Test func voicesGetStableDistinctColorsThatCycle() {
        let count = SpeakerPalette.colors.count
        let indices = (1...count).map(SpeakerPalette.index(forVoice:))
        #expect(indices == Array(0..<count))
        #expect(SpeakerPalette.index(forVoice: count + 1) == 0)
        #expect(SpeakerPalette.index(forVoice: 2 * count + 3) == 2)
        // A voice number from a corrupt store must not crash the transcript.
        #expect((0..<count).contains(SpeakerPalette.index(forVoice: 0)))
        #expect((0..<count).contains(SpeakerPalette.index(forVoice: -4)))
    }

    @Test func onlyNumberedVoicesAreColored() {
        #expect(SpeakerPalette.color(for: SpeakerID(speaker: .me)) == nil)
        #expect(SpeakerPalette.color(for: SpeakerID(speaker: .others)) == nil)
        #expect(SpeakerPalette.color(for: SpeakerID(speaker: .others, voice: 1)) == SpeakerPalette.colors[0])
        #expect(SpeakerPalette.color(for: SpeakerID(speaker: .unknown, voice: 2)) == SpeakerPalette.colors[1])
    }

    // MARK: - Suggestions

    @Test func suggestsAttendeesNotYetUsed() {
        let attendees = ["Maya Chen", "Jonas Weber", "Priya Raman"]
        #expect(SpeakerNameSuggestions.suggestions(attendees: attendees, speakerNames: [:]) == attendees)
        #expect(SpeakerNameSuggestions.suggestions(attendees: attendees, speakerNames: [1: " maya chen "])
            == ["Jonas Weber", "Priya Raman"])
    }

    @Test func suggestionsIgnoreDuplicatesAndBlanks() {
        let attendees = ["Zoë Park", "Zoe Park", "", "  ", "Ana"]
        #expect(SpeakerNameSuggestions.suggestions(attendees: attendees, speakerNames: [:]) == ["Zoë Park", "Ana"])
        #expect(SpeakerNameSuggestions.suggestions(attendees: attendees, speakerNames: [2: "ZOE PARK"]) == ["Ana"])
    }

    @Test func typingNarrowsSuggestions() {
        let attendees = ["Maya Chen", "Jonas Weber", "Priya Raman"]
        #expect(SpeakerNameSuggestions.suggestions(attendees: attendees, speakerNames: [:], query: "ra")
            == ["Priya Raman"])
        #expect(SpeakerNameSuggestions.suggestions(attendees: attendees, speakerNames: [:], query: "  ") == attendees)
    }

    @Test func suggestionsLeaveOutExcludedNames() {
        let names = ["Maya Chen", "Jonas Weber", "Priya Raman"]
        #expect(SpeakerNameSuggestions.suggestions(attendees: names, speakerNames: [1: "Priya Raman"], excluding: ["maya chen"])
            == ["Jonas Weber"])
    }

    // MARK: - Project regulars

    @Test func regularsAreRankedByHowManyMeetingsTheySpokeIn() {
        // Newest meeting first.
        let regulars = SpeakerRegulars.rank([
            ["Sam Okafor", "Maya Chen"],
            ["Maya Chen", "Jonas Weber"],
            ["Jonas Weber", "maya chen"],
        ])
        #expect(regulars == [
            SpeakerRegular(name: "Maya Chen", meetings: 3),
            SpeakerRegular(name: "Jonas Weber", meetings: 2),
            SpeakerRegular(name: "Sam Okafor", meetings: 1),
        ])
    }

    @Test func regularsTieGoesToWhoeverSpokeMostRecently() {
        let regulars = SpeakerRegulars.rank([["Priya"], ["Lena"], ["Priya", "Lena"]])
        #expect(regulars.map(\.name) == ["Priya", "Lena"])
    }

    @Test func regularsCountOncePerMeetingAndSkipBlanks() {
        let regulars = SpeakerRegulars.rank([["Zoë", "ZOE", " "], ["zoe"]])
        // Spelled as most recently written.
        #expect(regulars == [SpeakerRegular(name: "Zoë", meetings: 2)])
    }

    @Test func attendeesWhoUsuallySpeakComeFirst() {
        let regulars = [SpeakerRegular(name: "Priya Raman", meetings: 4), SpeakerRegular(name: "maya chen", meetings: 2)]
        let attendees = ["Ana", "Maya Chen", "Bo", "Priya Raman"]
        #expect(SpeakerRegulars.ordered(attendees, by: regulars) == ["Priya Raman", "Maya Chen", "Ana", "Bo"])
        #expect(SpeakerRegulars.ordered(attendees, by: []) == attendees)
    }

    // MARK: - Roster

    private func said(
        _ voice: Int?, _ start: TimeInterval, _ end: TimeInterval, _ text: String,
        speaker: Speaker = .unknown, name: String? = nil
    ) -> TranscriptLine {
        TranscriptLine(speaker: speaker, start: start, end: end, text: text, voice: voice, name: name)
    }

    @Test func rosterListsVoicesInSpeakingOrderWithShares() {
        let lines = [
            said(nil, 0, 2, "Hello there", speaker: .me),
            said(2, 2, 6, "First words from two"),
            said(1, 6, 8, "Then one", name: "Maya"),
            said(2, 8, 10, "Two again"),
        ]
        let profiles = SpeakerRoster.profiles(from: lines)
        #expect(profiles.map(\.voice) == [2, 1])
        #expect(profiles[0].talkTime == 6)
        #expect(profiles[0].share == 0.6)
        #expect(profiles[1].label == "Maya")
        #expect(profiles[1].isNamed)
        #expect(!profiles[0].isNamed)
        #expect(profiles[0].label == "Speaker 2")
    }

    @Test func theUsersMicrophoneInACallHasAShareThatCompletesTheStrip() throws {
        let lines = [
            said(nil, 0, 3, "Hello there", speaker: .me),
            said(1, 3, 6, "From one", speaker: .others),
            said(nil, 6, 7, "Right", speaker: .me),
            said(2, 7, 10, "From two", speaker: .others),
        ]
        let user = try #require(SpeakerRoster.userShare(from: lines))
        #expect(user.talkTime == 4)
        #expect(user.firstStart == 0)
        let shares = SpeakerRoster.profiles(from: lines).map(\.share) + [user.share]
        #expect(abs(shares.reduce(0, +) - 1) < 1e-9)
        // The card steps through numbered voices only, so the user never appears there.
        #expect(SpeakerRoster.profiles(from: lines).map(\.voice) == [1, 2])
    }

    @Test func noUserShareWithoutUnnumberedMicrophoneLines() {
        // In person, the user is a numbered voice and already has a profile.
        let inPerson = [said(1, 0, 2, "Mine", speaker: .me), said(2, 2, 4, "Theirs")]
        #expect(SpeakerRoster.userShare(from: inPerson) == nil)
        #expect(SpeakerRoster.userShare(from: []) == nil)
        // Others without a voice number are not the user.
        #expect(SpeakerRoster.userShare(from: [said(nil, 0, 2, "Them", speaker: .others)]) == nil)
    }

    @Test func userShareOfSilentTranscriptIsZero() {
        #expect(SpeakerRoster.userShare(from: [said(nil, 5, 5, "Hm", speaker: .me)])?.share == 0)
    }

    @Test func theUsersOwnVoiceCountsAsNamed() {
        let profiles = SpeakerRoster.profiles(from: [said(3, 0, 4, "Mine", speaker: .me)])
        #expect(profiles.first?.isNamed == true)
        #expect(profiles.first?.label == "You")
    }

    @Test func samplesAreTheWordiestLinesInSpokenOrder() {
        let lines = [
            said(1, 0, 1, "Yes."),
            said(1, 2, 6, "This one has quite a few words in it"),
            said(1, 7, 8, "Okay then."),
            said(1, 9, 12, "A medium sized line here"),
            said(1, 13, 16, "Another line with several words"),
        ]
        #expect(SpeakerRoster.samples(from: lines).map(\.start) == [2, 9, 13])
    }

    @Test func clipPrefersARealSentenceAndIsCapped() {
        let lines = [
            said(1, 0, 1, "Short but wordy wordy wordy wordy wordy wordy"),
            said(1, 5, 30, "A long stretch of talking"),
        ]
        #expect(SpeakerRoster.clip(from: lines) == 5...(5 + SpeakerRoster.clipLength))
        // Nothing long enough: the longest line still beats no clip at all.
        #expect(SpeakerRoster.clip(from: [said(1, 3, 4, "Hi"), said(1, 6, 7.5, "Sure")]) == 6...7.5)
    }

    // MARK: - Name clues

    @Test func introductionsNameTheSpeaker() {
        let lines = [
            said(1, 0, 2, "Hi everyone, I'm Maya and I run design."),
            said(2, 3, 5, "Jonas here, from support."),
        ]
        let clues = SpeakerNameClues.clues(in: lines, candidates: ["Maya Chen", "Jonas Weber"])
        #expect(clues[1] == SpeakerNameClue(name: "Maya Chen", reason: .introduced))
        #expect(clues[2] == SpeakerNameClue(name: "Jonas Weber", reason: .introduced))
    }

    @Test func whoeverAnswersTheirNameIsLikelyThem() {
        let lines = [
            said(nil, 0, 2, "Priya, what do you think?", speaker: .me),
            said(3, 2, 4, "I think it works."),
        ]
        let clues = SpeakerNameClues.clues(in: lines, candidates: ["Priya Raman"])
        #expect(clues[3] == SpeakerNameClue(name: "Priya Raman", reason: .addressed))
    }

    @Test func cluesIgnoreAccentsAndCase() {
        let lines = [said(1, 0, 2, "this is zoe speaking")]
        #expect(SpeakerNameClues.clues(in: lines, candidates: ["Zoë Park"])[1]?.name == "Zoë Park")
    }

    @Test func ambiguousEvidenceSuggestsNothing() {
        // Both voices answered after the name was said once each.
        let lines = [
            said(nil, 0, 1, "Maya?", speaker: .me),
            said(1, 1, 2, "Yes?"),
            said(nil, 2, 3, "Sorry, Maya, I meant the other thing.", speaker: .me),
            said(2, 3, 4, "Oh."),
        ]
        #expect(SpeakerNameClues.clues(in: lines, candidates: ["Maya Chen"]).isEmpty)
    }

    @Test func talkingAboutSomeoneIsNotBeingThem() {
        let lines = [
            said(1, 0, 2, "Jonas, can you take this?"),
            said(2, 2, 4, "Sure, I'll ask Jonas about the numbers later."),
        ]
        // Voice 2 answered the name but then talks about Jonas, which cancels out.
        #expect(SpeakerNameClues.clues(in: lines, candidates: ["Jonas Weber"])[2] == nil)
    }

    @Test func namesInsideOtherWordsDoNotCount() {
        let lines = [said(1, 0, 2, "I'm Annabelle's manager")]
        #expect(SpeakerNameClues.clues(in: lines, candidates: ["Anna Berg"]).isEmpty)
    }

    // MARK: - Clips

    @Test func clipPlaysThenAnyOtherSeekEndsIt() {
        let playback = PlaybackController.preview(at: 0, of: 60)
        playback.playClip(10...14)
        #expect(playback.isPlaying)
        #expect(playback.clip == 10...14)
        #expect(playback.currentTime == 10)
        playback.seek(to: 30)
        #expect(playback.clip == nil)
        #expect(playback.isPlaying)
        playback.stopClip()
        // Not a clip any more, so stopping a clip leaves the listener's playback alone.
        #expect(playback.isPlaying)
        playback.unload()
    }

    @Test func stoppingAClipPauses() {
        let playback = PlaybackController.preview(at: 0, of: 60)
        playback.playClip(10...14)
        playback.stopClip()
        #expect(!playback.isPlaying)
        #expect(playback.clip == nil)
        playback.unload()
    }

    // MARK: - Optional model controller

    @Test func installReportsProgressThenInstalled() async {
        let models = FakeOptionalModels(script: .install(size: 1_000))
        let controller = OptionalModelController(model: .speakerIdentification)
        controller.install(using: models)
        #expect(controller.isDownloading)
        await settle { !controller.isDownloading }
        #expect(controller.availability == .installed(size: 1_000))
        #expect(controller.failure == nil)
    }

    @Test func installWhenAlreadyInstalledDownloadsNothing() async {
        let models = FakeOptionalModels(script: .hang, installed: [.speakerIdentification: 5])
        let controller = OptionalModelController(model: .speakerIdentification)
        await controller.refresh(using: models)
        controller.install(using: models)
        #expect(!controller.isDownloading)
        #expect(controller.availability == .installed(size: 5))
        #expect(models.installCalls == 0)
    }

    @Test func failedDownloadKeepsTheErrorForRetry() async {
        let models = FakeOptionalModels(script: .fail("No connection"))
        let controller = OptionalModelController(model: .enhancedTranscription)
        controller.install(using: models)
        await settle { !controller.isDownloading }
        #expect(controller.availability == .notInstalled)
        #expect(controller.failure == "No connection")
    }

    /// An install stream can end without an error and still leave nothing on disk.
    @Test func streamEndingWithoutInstallIsAFailure() async {
        let models = FakeOptionalModels(script: .finishWithoutInstalling)
        let controller = OptionalModelController(model: .enhancedTranscription)
        controller.install(using: models)
        await settle { !controller.isDownloading }
        #expect(controller.availability == .notInstalled)
        #expect(controller.failure != nil)
    }

    @Test func cancelStopsTheDownloadAndSettles() async {
        let models = FakeOptionalModels(script: .hang)
        let controller = OptionalModelController(model: .speakerIdentification)
        controller.install(using: models)
        await settle { controller.availability == .downloading(0.5) }
        await controller.cancel(using: models)
        #expect(!controller.isDownloading)
        #expect(controller.availability == .notInstalled)
        #expect(controller.failure == nil)
        await settle { models.cancellations == 1 }
        #expect(models.cancellations == 1)

        // Nothing left over blocks a second attempt.
        controller.install(using: models)
        #expect(controller.isDownloading)
        await controller.cancel(using: models)
        #expect(controller.availability == .notInstalled)
    }

    @Test func removeGoesBackToNotInstalled() async {
        let models = FakeOptionalModels(script: .hang, installed: [.enhancedTranscription: 9])
        let controller = OptionalModelController(model: .enhancedTranscription)
        await controller.refresh(using: models)
        await controller.remove(using: models)
        #expect(controller.availability == .notInstalled)
        #expect(!controller.isRemoving)
    }

    @Test func clearingFailureKeepsTheState() async {
        let models = FakeOptionalModels(script: .fail("Disk full"))
        let controller = OptionalModelController(model: .enhancedTranscription)
        controller.install(using: models)
        await settle { !controller.isDownloading }
        controller.clearFailure()
        #expect(controller.failure == nil)
        #expect(controller.availability == .notInstalled)
    }

    private func settle(_ condition: () -> Bool) async {
        for _ in 0..<400 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

private nonisolated final class FakeOptionalModels: OptionalModelManaging {
    enum Script: Sendable {
        case install(size: Int64)
        case fail(String)
        case finishWithoutInstalling
        /// Reports halfway and then never finishes.
        case hang
    }

    private struct State {
        var installed: [OptionalModel: Int64]
        var installCalls = 0
        var cancellations = 0
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
    }

    private let script: Script
    private let state: Mutex<State>

    init(script: Script, installed: [OptionalModel: Int64] = [:]) {
        self.script = script
        state = Mutex(State(installed: installed))
    }

    var installCalls: Int { state.withLock { $0.installCalls } }
    var cancellations: Int { state.withLock { $0.cancellations } }

    func isInstalled(_ model: OptionalModel) async -> Bool {
        state.withLock { $0.installed[model] != nil }
    }

    func installedSize(of model: OptionalModel) async -> Int64? {
        state.withLock { $0.installed[model] }
    }

    func install(_ model: OptionalModel) -> AsyncThrowingStream<Double, Error> {
        state.withLock { $0.installCalls += 1 }
        return AsyncThrowingStream { continuation in
            continuation.onTermination = { termination in
                if case .cancelled = termination {
                    self.state.withLock { $0.cancellations += 1 }
                }
            }
            continuation.yield(0.5)
            switch script {
            case .install(let size):
                state.withLock { $0.installed[model] = size }
                continuation.finish()
            case .fail(let message):
                continuation.finish(throwing: Failure(errorDescription: message))
            case .finishWithoutInstalling:
                continuation.finish()
            case .hang:
                break
            }
        }
    }

    func remove(_ model: OptionalModel) async throws {
        _ = state.withLock { $0.installed.removeValue(forKey: model) }
    }
}
