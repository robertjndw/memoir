import SwiftUI

/// Live input while recording, bound to the app model.
struct LiveWaveform: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        LiveWaveformBars(
            levels: model.levels,
            microphoneActive: !model.isMicrophoneMuted && !model.unavailableSources.contains(.microphone),
            systemActive: !model.unavailableSources.contains(.system)
        )
    }

    /// Same colours as the speakers in the transcript and the playback scrubber.
    static func color(for source: AudioSource) -> Color {
        speakerColor(SpeakerID(speaker: source == .microphone ? .me : .others))
    }
}

/// Scrolling level bars in the style of Voice Memos, drawn with the same bars as the playback
/// scrubber. Both sources share each slot: the louder one sits behind, the quieter one in
/// front, so a turn reads as one colour and crosstalk shows both. Silence is a row of dots.
struct LiveWaveformBars: View {
    let levels: AudioLevels
    var microphoneActive = true
    var systemActive = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var history = LevelHistory()

    var body: some View {
        // Driven per frame so the bars glide instead of jumping one slot every sample. With
        // Reduce Motion it only redraws once per sample and the bars step.
        TimelineView(.animation(minimumInterval: reduceMotion ? LevelHistory.interval : nil)) { timeline in
            let progress = history.advance(
                to: timeline.date,
                levels: AudioLevels(
                    microphone: microphoneActive ? levels.microphone : 0,
                    system: systemActive ? levels.system : 0
                )
            )
            let offset = reduceMotion ? 0 : progress
            let samples = history.samples
            Canvas { context, size in
                Self.draw(samples: samples, offset: offset, in: &context, size: size)
            }
        }
        .mask {
            // Older bars fade out on the left instead of being cut off.
            LinearGradient(
                stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.3)],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
        .accessibilityHidden(true)
    }

    private static let barWidth = WaveformScrubber.barWidth
    private static let step = WaveformScrubber.barWidth + WaveformScrubber.gap
    /// Below this (after the boost) a source counts as silent. Room noise and the other side
    /// bleeding into the microphone sit around here, and drawing them puts a dot of the wrong
    /// colour on top of whoever is talking.
    private static let silence: CGFloat = 0.08

    /// `samples` is newest first, starting with the one still being collected. `offset` is how
    /// far that one is through its interval, 0...1, and slides everything left by that much.
    private static func draw(samples: [AudioLevels], offset: Double, in context: inout GraphicsContext, size: CGSize) {
        let mid = size.height / 2
        let slots = Int(size.width / step) + 2
        let microphone = LiveWaveform.color(for: .microphone)
        let system = LiveWaveform.color(for: .system)

        for index in 0..<slots {
            // The sample in progress starts one slot past the right edge and slides in.
            let x = size.width - barWidth - (CGFloat(index) + CGFloat(offset) - 1) * step
            guard x > -barWidth, x < size.width else { continue }
            let sample = index < samples.count ? samples[index] : AudioLevels()
            var bars = [
                (level: displayLevel(sample.microphone), color: microphone),
                (level: displayLevel(sample.system), color: system),
            ]
            .filter { $0.level >= silence }
            bars.sort { $0.level > $1.level }

            if bars.isEmpty {
                let dot = CGRect(x: x, y: mid - barWidth / 2, width: barWidth, height: barWidth)
                context.fill(Path(ellipseIn: dot), with: .color(.secondary.opacity(0.5)))
                continue
            }
            for bar in bars {
                let height = max(barWidth, bar.level * size.height)
                let rect = CGRect(x: x, y: mid - height / 2, width: barWidth, height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2), with: .color(bar.color.opacity(0.9)))
            }
        }
    }

    /// Speech sits low on a linear scale, so boost it a bit.
    private static func displayLevel(_ level: Float) -> CGFloat {
        pow(CGFloat(min(max(level, 0), 1)), 0.7)
    }
}

/// Turns the ~16 Hz level stream into evenly spaced bars. Not observable on purpose: it is
/// updated while the timeline renders, and observing it would invalidate the view from inside
/// its own update.
@MainActor
final class LevelHistory {
    /// One bar per interval. With the scrubber's bar spacing this scrolls at about 60 pt/s.
    static let interval: TimeInterval = 0.075
    /// Enough for a window-wide waveform; older samples are dropped.
    static let capacity = 400

    /// Newest first. The first entry is the sample still being collected.
    private(set) var samples: [AudioLevels] = [AudioLevels()]
    private var sampleStart: Date?

    /// Returns how far the current sample is through its interval, 0...1.
    func advance(to date: Date, levels: AudioLevels) -> Double {
        guard let start = sampleStart else {
            sampleStart = date
            samples[0] = levels
            return 0
        }
        var elapsed = date.timeIntervalSince(start)
        // After the popover was closed, start a fresh sample rather than backfilling the gap.
        if elapsed > 1 || elapsed < 0 {
            push(levels)
            sampleStart = date
            return 0
        }
        // Keep the peak within each interval, so short syllables between frames still show.
        samples[0].microphone = max(samples[0].microphone, levels.microphone)
        samples[0].system = max(samples[0].system, levels.system)
        while elapsed >= Self.interval {
            push(levels)
            elapsed -= Self.interval
        }
        sampleStart = date.addingTimeInterval(-elapsed)
        return elapsed / Self.interval
    }

    private func push(_ levels: AudioLevels) {
        samples.insert(levels, at: 0)
        if samples.count > Self.capacity { samples.removeLast(samples.count - Self.capacity) }
    }
}

#if DEBUG
/// Drives the bars with a made-up conversation, since previews have no audio.
private struct SimulatedConversation: View {
    var microphoneActive = true
    var systemActive = true

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.06)) { timeline in
            LiveWaveformBars(
                levels: Self.levels(at: timeline.date.timeIntervalSinceReferenceDate),
                microphoneActive: microphoneActive,
                systemActive: systemActive
            )
        }
    }

    /// Takes turns, with some overlap at each switch.
    static func levels(at time: Double) -> AudioLevels {
        let turn = (sin(time / 2.2) + 1) / 2
        let syllables = abs(sin(time * 7.3) * sin(time * 3.1 + 1))
        let microphone = pow(turn, 3) * (0.35 + 0.65 * syllables)
        let system = pow(1 - turn, 3) * (0.35 + 0.65 * abs(sin(time * 6.1 + 2)))
        return AudioLevels(microphone: Float(microphone), system: Float(system))
    }
}

#Preview("Conversation") {
    VStack(spacing: 24) {
        SimulatedConversation().frame(height: 44)
        SimulatedConversation(microphoneActive: false).frame(height: 44)
        LiveWaveformBars(levels: AudioLevels()).frame(height: 44)
        SimulatedConversation().frame(width: 120, height: 32)
    }
    .padding(24)
    .frame(width: 340)
}
#endif
