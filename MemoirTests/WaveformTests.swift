import AVFoundation
import Foundation
import SwiftUI
import Testing
@testable import Memoir

struct WaveformTests {
    private let me = SpeakerID(speaker: .me)
    private let others = SpeakerID(speaker: .others)
    private var spans: [SpeakerSpan] {
        [SpeakerSpan(start: 0, end: 5, speaker: me), SpeakerSpan(start: 10, end: 20, speaker: others)]
    }

    @Test func speakerLookupBridgesShortPausesOnly() {
        #expect(SpeakerSpan.speaker(at: 2, in: spans) == me)
        // Within the grace period after a line ends, the turn still belongs to that speaker.
        #expect(SpeakerSpan.speaker(at: 6, in: spans) == me)
        #expect(SpeakerSpan.speaker(at: 8, in: spans) == nil)
        #expect(SpeakerSpan.speaker(at: 10, in: spans) == others)
        #expect(SpeakerSpan.speaker(at: 30, in: spans) == nil)
        #expect(SpeakerSpan.speaker(at: 1, in: []) == nil)
    }

    @Test func resampleKeepsPeaks() {
        let values: [Float] = [0, 0.1, 0.9, 0.2, 0, 0, 0.3, 0.1]
        #expect(WaveformScrubber.resample(values, to: 4) == [0.1, 0.9, 0, 0.3])
        #expect(WaveformScrubber.resample(values, to: 1) == [0.9])
        // Wider than the data: each source value is repeated rather than reading out of bounds.
        #expect(WaveformScrubber.resample([0.5, 1], to: 4) == [0.5, 0.5, 1, 1])
        #expect(WaveformScrubber.resample([], to: 3) == [0, 0, 0])
    }

    @Test func normalizationScalesToLoudest() {
        let normalized = WaveformLoader.normalized([0, 0.25, 0.5])
        #expect(normalized.first == 0)
        #expect(normalized.last == 1)
        // Quiet passages are lifted above their linear share.
        #expect(normalized[1] > 0.5)
        #expect(WaveformLoader.normalized([0, 0]) == [0, 0])
    }

    /// Same format as the recorder's mixdown: mono AAC in an m4a container. The second half is
    /// silent, so the waveform must show speech up front and a flat line after.
    @Test func loadsPeaksFromAnAACFile() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "waveform-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let rate = 48_000.0
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1]
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings)
            let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
            let frames = AVAudioFrameCount(rate * 2)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            let samples = try #require(buffer.floatChannelData?[0])
            for index in 0..<Int(frames) {
                samples[index] = index < Int(rate) ? Float(sin(Double(index) * 2 * .pi * 440 / rate)) * 0.5 : 0
            }
            try file.write(from: buffer)
        }

        let peaks = try #require(await WaveformLoader.peaks(for: url, count: 20))
        #expect((19...22).contains(peaks.count))
        #expect(peaks.max() == 1)
        #expect(peaks.prefix(8).allSatisfy { $0 > 0.5 })
        #expect(peaks.suffix(5).allSatisfy { $0 < 0.1 })
    }

    @Test func completedActionItemsAreCheckedInMarkdown() {
        let summary = MeetingSummary(
            actionItems: [.init(task: "Write docs", owner: "Sam"), .init(task: "Ship", owner: nil)]
        )
        #expect(summary.markdown(completed: ["Ship"]) == "## Action Items\n- [ ] Write docs (Sam)\n- [x] Ship")

        let export = MeetingExporter.markdown(
            title: "T", date: .now, duration: 0, attendees: [], summary: summary, lines: [],
            completedActionItems: ["Write docs"]
        )
        #expect(export.contains("- [x] Write docs (Sam)\n- [ ] Ship"))
    }
}

struct LiveWaveformTests {
    private let start = Date(timeIntervalSinceReferenceDate: 1_000)
    private let interval = LevelHistory.interval

    /// The first level recorded sets the grid, so each test records its first at slot 0.
    private func date(slot: Double) -> Date {
        start.addingTimeInterval(slot * interval)
    }

    private func levels(_ microphone: Float, _ system: Float) -> AudioLevels {
        AudioLevels(microphone: microphone, system: system)
    }

    /// The waveform may appear long after recording started. It must show what was recorded
    /// up to now, not start from empty.
    @Test func historyIsFullWhenFirstDrawnLate() {
        let history = LevelHistory()
        for slot in 0..<100 {
            history.record(levels(Float(slot) / 100, 0), at: date(slot: slot == 0 ? 0 : Double(slot) + 0.5))
        }
        let frame = history.frame(at: date(slot: 99.25))
        #expect(frame.slot(at: 0).levels.microphone == 0.99)
        #expect(frame.slot(at: 50).levels.microphone == 0.49)
        #expect(abs(frame.offset - 0.25) < 0.001)
    }

    @Test func keepsThePeakWithinASlot() {
        let history = LevelHistory()
        history.record(levels(0.2, 0.6), at: date(slot: 0))
        history.record(levels(0.7, 0.1), at: date(slot: 0.5))
        history.record(levels(0.3, 0.2), at: date(slot: 1.1))
        let frame = history.frame(at: date(slot: 1.2))
        #expect(frame.slot(at: 0).levels == levels(0.3, 0.2))
        #expect(frame.slot(at: 1).levels == levels(0.7, 0.6))
    }

    @Test func shortGapsHoldTheLastLevelAndLongOnesStaySilent() {
        let history = LevelHistory()
        history.record(levels(0.5, 0), at: date(slot: 0))
        // Two slots skipped: a busy main thread, not silence.
        history.record(levels(0.6, 0), at: date(slot: 3.5))
        var frame = history.frame(at: date(slot: 3.6))
        #expect(frame.slot(at: 1).levels.microphone == 0.5)
        #expect(frame.slot(at: 2).levels.microphone == 0.5)
        #expect(frame.slot(at: 3).levels.microphone == 0.5)

        // A second with nothing heard is drawn as nothing.
        history.record(levels(0.4, 0), at: date(slot: 20.5))
        frame = history.frame(at: date(slot: 20.6))
        #expect(frame.slot(at: 0).levels.microphone == 0.4)
        #expect((1...16).allSatisfy { frame.slot(at: $0).levels == AudioLevels() })
        #expect(frame.slot(at: 17).levels.microphone == 0.6)
    }

    /// Between levels the frame keeps scrolling on the clock. A late level is drawn the same
    /// before and after it arrives, and a stream that stopped scrolls away into silence.
    @Test func framesScrollPastTheLatestLevel() {
        let history = LevelHistory()
        history.record(levels(0.5, 0), at: date(slot: 0))
        let early = history.frame(at: date(slot: 1.3))
        #expect(early.slot(at: 0).levels.microphone == 0.5)
        #expect(early.slot(at: 1).levels.microphone == 0.5)

        let late = history.frame(at: date(slot: 30))
        #expect(late.slot(at: 0).levels == AudioLevels())
        #expect(late.slot(at: 30).levels.microphone == 0.5)
        // A frame stamped just before the latest level does not scroll backwards.
        #expect(history.frame(at: date(slot: -1)).offset == 0)
    }

    @Test func silencedSourcesAreRecordedAsZero() {
        let history = LevelHistory()
        history.record(levels(0.8, 0.5), at: date(slot: 0), silencing: [.microphone])
        history.record(levels(0.8, 0.5), at: date(slot: 1.5))
        let frame = history.frame(at: date(slot: 1.6))
        #expect(frame.slot(at: 1).levels == levels(0, 0.5))
        #expect(frame.slot(at: 0).levels == levels(0.8, 0.5))
    }

    @Test func resetForgetsTheLastRecording() {
        let history = LevelHistory()
        history.record(levels(0.8, 0.5), at: date(slot: 0))
        history.reset()
        #expect(history.slots.isEmpty)
        #expect(history.frame(at: date(slot: 1)).slot(at: 0) == LevelSlot())
    }

    @Test func barTakesTheLouderSourceAndIgnoresBleed() {
        let silent = LevelSlot()
        #expect(LevelSlot(levels: levels(0.01, 0.02), after: silent).lead == nil)

        let bleed = LevelSlot(levels: levels(0.25, 0.7), after: silent)
        #expect(bleed.lead == .system)
        #expect(!bleed.crosstalk)

        let talkingOver = LevelSlot(levels: levels(0.6, 0.7), after: silent)
        #expect(talkingOver.lead == .system)
        #expect(talkingOver.crosstalk)
    }

    @Test func crosstalkDoesNotFlicker() {
        var slot = LevelSlot(levels: levels(0.7, 0.6), after: LevelSlot())
        #expect(slot.lead == .microphone)
        #expect(slot.crosstalk)

        // Near equal with the louder side alternating: the colour stays put.
        for pair in [levels(0.6, 0.7), levels(0.7, 0.65), levels(0.62, 0.7)] {
            slot = LevelSlot(levels: pair, after: slot)
            #expect(slot.lead == .microphone)
            #expect(slot.crosstalk)
        }

        // Once showing, crosstalk holds a little below the ratio that starts it...
        let ratio = (LevelSlot.crosstalkRatio + LevelSlot.crosstalkReleaseRatio) / 2
        let between = levels(pow(0.8 * ratio, 1 / 0.7), pow(0.8, 1 / 0.7))
        slot = LevelSlot(levels: between, after: slot)
        #expect(slot.crosstalk)
        #expect(slot.lead == .system)
        // ...but does not start there.
        #expect(!LevelSlot(levels: between, after: LevelSlot()).crosstalk)

        // Clearly louder: one colour again.
        slot = LevelSlot(levels: levels(0.1, 0.8), after: slot)
        #expect(slot.lead == .system)
        #expect(!slot.crosstalk)
    }

    @Test func unvoicedOthersAreGrey() {
        #expect(LiveWaveform.color(for: .system) == unvoicedSpeakerColor)
        #expect(LiveWaveform.color(for: .system) != .primary)
        #expect(speakerColor(SpeakerID(speaker: .others, voice: 1)) == SpeakerPalette.colors[0])
    }
}
