import SwiftUI

/// Live input while recording, bound to the app model.
struct LiveWaveform: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        LiveWaveformBars(history: model.levelHistory)
    }

    /// Same colours as the speakers in the transcript and the playback scrubber.
    static func color(for source: AudioSource) -> Color {
        speakerColor(SpeakerID(speaker: source == .microphone ? .me : .others))
    }
}

/// Scrolling level bars in the style of Voice Memos, drawn with the same bars as the playback
/// scrubber. Each bar takes the colour of whoever is louder. The other source only shows, as a
/// shorter bar in front, when it is close enough to count as talking over them. Silence is a
/// row of faint dots.
struct LiveWaveformBars: View {
    let history: LevelHistory

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Driven per frame so the bars glide instead of jumping one slot every sample. With
        // Reduce Motion it only redraws once per sample and the bars step.
        TimelineView(.animation(minimumInterval: reduceMotion ? LevelHistory.interval : nil)) { timeline in
            let frame = history.frame(at: timeline.date)
            let offset = reduceMotion ? 0 : frame.offset
            Canvas { context, size in
                Self.draw(frame, offset: offset, in: &context, size: size)
            }
        }
        .mask {
            // Older bars fade out on the left instead of being cut off. The short fade on the
            // right is for the bar sliding in, which would otherwise show as a clipped sliver.
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black, location: 0.3),
                    .init(color: .black, location: 0.96),
                    .init(color: .clear, location: 1),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
        .accessibilityHidden(true)
    }

    private static let barWidth = WaveformScrubber.barWidth
    private static let step = WaveformScrubber.barWidth + WaveformScrubber.gap
    /// Smaller than a bar is wide. At bar width the dots looked like a dotted divider.
    private static let dotSize: CGFloat = 1.5
    /// Quiet bars fade in from about the dots' weight up to full strength over this range of
    /// display level, so speech starting or trailing off does not pop between dot and bar.
    private static let fadeInRange: ClosedRange<Float> = LevelSlot.silence...0.3

    /// `offset` is how far the newest slot is through its interval, 0...1, and slides
    /// everything left by that much.
    private static func draw(_ frame: LevelHistory.Frame, offset: Double, in context: inout GraphicsContext, size: CGSize) {
        let mid = size.height / 2
        let slots = Int(size.width / step) + 2
        let microphone = LiveWaveform.color(for: .microphone)
        let system = LiveWaveform.color(for: .system)
        let dotStyle = GraphicsContext.Shading.color(.secondary.opacity(0.35))

        for index in 0..<slots {
            // The slot in progress starts one slot past the right edge and slides in.
            let x = size.width - barWidth - (CGFloat(index) + CGFloat(offset) - 1) * step
            guard x > -barWidth, x < size.width else { continue }
            let slot = frame.slot(at: index)

            guard let lead = slot.lead else {
                let dot = CGRect(x: x + (barWidth - dotSize) / 2, y: mid - dotSize / 2, width: dotSize, height: dotSize)
                context.fill(Path(ellipseIn: dot), with: dotStyle)
                continue
            }
            let levels = slot.displayLevels
            let louder = max(levels.microphone, levels.system)
            let quieter = min(levels.microphone, levels.system)
            let leadColor = lead == .microphone ? microphone : system
            let otherColor = lead == .microphone ? system : microphone

            // The lead is drawn at the louder height even when stickiness kept it on the
            // slightly quieter source (see `LevelSlot`); within the crosstalk ratio the
            // difference is a pixel or two and a steady colour matters more.
            fillBar(height: louder, color: leadColor, x: x, mid: mid, in: &context, size: size)
            if slot.crosstalk {
                fillBar(height: quieter, color: otherColor, x: x, mid: mid, in: &context, size: size)
            }
        }
    }

    private static func fillBar(height level: Float, color: Color, x: CGFloat, mid: CGFloat, in context: inout GraphicsContext, size: CGSize) {
        let height = max(barWidth, CGFloat(level) * size.height)
        let rect = CGRect(x: x, y: mid - height / 2, width: barWidth, height: height)
        let fade = (level - fadeInRange.lowerBound) / (fadeInRange.upperBound - fadeInRange.lowerBound)
        let opacity = 0.45 + 0.45 * Double(min(max(fade, 0), 1))
        context.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2), with: .color(color.opacity(opacity)))
    }
}

/// One bar of the live waveform: the peak levels heard during its interval, and which source
/// it belongs to. Decided when the levels come in rather than when drawing, so a bar never
/// changes colour once it has scrolled in.
nonisolated struct LevelSlot: Equatable, Sendable {
    /// Below this display level a source counts as silent. Room noise sits around here, and
    /// drawing it puts a bar of the wrong colour next to whoever is talking.
    static let silence: Float = 0.08
    /// The quieter source must reach this fraction of the louder one (in display level) before
    /// it is drawn too. The meter is linear in decibels, and this works out to the other side
    /// being within about 6 dB at normal speech levels. Bleed of the call into the microphone
    /// and background noise sit well below that, so only real crosstalk shows two colours.
    static let crosstalkRatio: Float = 0.8
    /// Once crosstalk is showing it stays until the quieter side drops below this. Without the
    /// gap, two people at similar volume would flick the second bar on and off every slot.
    static let crosstalkReleaseRatio: Float = 0.65

    private(set) var levels = AudioLevels()
    /// Whose colour the bar takes. Nil while both sources are silent.
    private(set) var lead: AudioSource?
    /// The other source is loud enough to draw as well.
    private(set) var crosstalk = false

    init() {}

    init(levels: AudioLevels, after previous: LevelSlot) {
        self.levels = levels
        let display = displayLevels
        let microphoneHeard = display.microphone >= Self.silence
        let systemHeard = display.system >= Self.silence
        switch (microphoneHeard, systemHeard) {
        case (false, false):
            return
        case (true, false):
            lead = .microphone
        case (false, true):
            lead = .system
        case (true, true):
            let louder: AudioSource = display.microphone >= display.system ? .microphone : .system
            let ratio = min(display.microphone, display.system) / max(display.microphone, display.system)
            crosstalk = ratio >= (previous.crosstalk ? Self.crosstalkReleaseRatio : Self.crosstalkRatio)
            // When the two are about equal the louder one alternates from slot to slot. Keeping
            // the previous lead there stops the colours from swapping back and forth.
            if ratio >= Self.crosstalkRatio, let previousLead = previous.lead {
                lead = previousLead
            } else {
                lead = louder
            }
        }
    }

    var displayLevels: (microphone: Float, system: Float) {
        (Self.displayLevel(levels.microphone), Self.displayLevel(levels.system))
    }

    /// Speech sits low on a linear scale, so boost it a bit.
    static func displayLevel(_ level: Float) -> Float {
        pow(min(max(level, 0), 1), 0.7)
    }
}

/// Turns the ~16 Hz level stream into evenly spaced bars on a fixed time grid. The app model
/// feeds it for the whole recording, so the waveform is already full when the popover opens.
///
/// Not observable on purpose: it changes about 16 times a second, and the waveform reads it
/// per frame from a TimelineView anyway. Observing it would invalidate every view that touches
/// it at the level rate for nothing.
final class LevelHistory {
    /// One bar per interval. With the scrubber's bar spacing this scrolls at about 60 pt/s.
    static let interval: TimeInterval = 0.075
    /// Enough for a window-wide waveform; older slots are dropped.
    static let capacity = 400
    /// The level stream only keeps its newest value, so a busy main thread can skip a few.
    /// Gaps up to this long hold the last level instead of dropping to silence for a bar or
    /// two. Anything longer means the stream ended or stalled, and stays empty.
    static let bridgedGap: TimeInterval = 0.3

    /// What to draw at one moment.
    struct Frame {
        /// Newest first. The first is the slot of the latest level.
        fileprivate let slots: [LevelSlot]
        /// Slots that have started since the latest level arrived.
        fileprivate let pending: Int
        /// How far the current slot is through its interval, 0...1.
        let offset: Double

        /// Index 0 is the slot the frame's time falls in.
        func slot(at index: Int) -> LevelSlot {
            if index < pending {
                // Matches what `record` fills a bridged gap with, so nothing jumps when the
                // late level arrives.
                return Double(pending) * LevelHistory.interval <= LevelHistory.bridgedGap
                    ? slots.first ?? LevelSlot() : LevelSlot()
            }
            let position = index - pending
            return position < slots.count ? slots[position] : LevelSlot()
        }
    }

    /// Newest first.
    private(set) var slots: [LevelSlot] = []
    /// Start of slot 0 on the grid.
    private var origin: Date?
    /// Grid position of `slots[0]`.
    private var newestSlot = 0
    #if DEBUG
    /// Previews have no level stream. When set, each frame first records the simulated
    /// conversation up to its own time, which needs no task running behind the preview.
    private var simulation: (silenced: () -> Set<AudioSource>, until: Date)?
    #endif

    func reset() {
        slots = []
        origin = nil
        newestSlot = 0
        #if DEBUG
        simulation = nil
        #endif
    }

    /// `silenced` sources are recorded as zero: a muted or missing source must not show
    /// whatever its meter still reports, and it has to be decided now, since the mute can
    /// change before the bar scrolls out.
    func record(_ levels: AudioLevels, at date: Date, silencing silenced: Set<AudioSource> = []) {
        let levels = AudioLevels(
            microphone: silenced.contains(.microphone) ? 0 : levels.microphone,
            system: silenced.contains(.system) ? 0 : levels.system
        )
        guard let origin else {
            self.origin = date
            newestSlot = 0
            slots = [LevelSlot(levels: levels, after: LevelSlot())]
            return
        }
        // A level stamped before the newest slot (clock change) is folded into it.
        let slot = max(Int((date.timeIntervalSince(origin) / Self.interval).rounded(.down)), newestSlot)
        if slot == newestSlot {
            // Keep the peak within each interval, so short syllables between samples still show.
            let peak = AudioLevels(
                microphone: max(slots[0].levels.microphone, levels.microphone),
                system: max(slots[0].levels.system, levels.system)
            )
            slots[0] = LevelSlot(levels: peak, after: slots.count > 1 ? slots[1] : LevelSlot())
            return
        }
        let missing = slot - newestSlot - 1
        if missing > 0 {
            let fill = Double(missing) * Self.interval <= Self.bridgedGap ? slots[0].levels : AudioLevels()
            for _ in 0..<min(missing, Self.capacity) { push(fill) }
        }
        push(levels)
        newestSlot = slot
    }

    func frame(at date: Date) -> Frame {
        #if DEBUG
        continueSimulation(until: date)
        #endif
        guard let origin else { return Frame(slots: [], pending: 0, offset: 0) }
        // Frames can be stamped a moment before the latest level; never scroll backwards.
        let position = max(date.timeIntervalSince(origin) / Self.interval, Double(newestSlot))
        let current = Int(position.rounded(.down))
        return Frame(slots: slots, pending: current - newestSlot, offset: position - Double(current))
    }

    private func push(_ levels: AudioLevels) {
        slots.insert(LevelSlot(levels: levels, after: slots.first ?? LevelSlot()), at: 0)
        if slots.count > Self.capacity { slots.removeLast(slots.count - Self.capacity) }
    }
}

#if DEBUG
extension LevelHistory {
    /// A made-up conversation, since previews have no audio. Takes turns, with some overlap
    /// at each switch.
    static func simulatedLevels(at date: Date) -> AudioLevels {
        let time = date.timeIntervalSinceReferenceDate
        let turn = (sin(time / 2.2) + 1) / 2
        let syllables = abs(sin(time * 7.3) * sin(time * 3.1 + 1))
        let microphone = pow(turn, 3) * (0.35 + 0.65 * syllables)
        let system = pow(1 - turn, 3) * (0.35 + 0.65 * abs(sin(time * 6.1 + 2)))
        return AudioLevels(microphone: Float(microphone), system: Float(system))
    }

    /// Fills the history as if the conversation had been running for a while, and keeps it
    /// going as frames are drawn, so previews open on a full waveform the way the app does
    /// mid-recording.
    func simulateConversation(silencing silenced: @escaping () -> Set<AudioSource> = { [] }) {
        reset()
        simulation = (silenced, Date.now.addingTimeInterval(-Double(Self.capacity) * Self.interval))
        continueSimulation(until: .now)
    }

    private func continueSimulation(until end: Date) {
        guard let (silenced, start) = simulation else { return }
        let silencedNow = silenced()
        var date = start
        // At the meter's rate, like the real stream.
        while date <= end {
            record(Self.simulatedLevels(at: date), at: date, silencing: silencedNow)
            date.addTimeInterval(0.06)
        }
        simulation = (silenced, date)
    }
}

private struct SimulatedConversation: View {
    var silenced: Set<AudioSource> = []
    @State private var history = LevelHistory()

    var body: some View {
        LiveWaveformBars(history: history)
            .onAppear { history.simulateConversation { [silenced] in silenced } }
    }
}

#Preview("Conversation") {
    VStack(spacing: 24) {
        SimulatedConversation().frame(height: 44)
        SimulatedConversation().frame(height: 36)
        SimulatedConversation(silenced: [.microphone]).frame(height: 36)
        LiveWaveformBars(history: LevelHistory()).frame(height: 36)
        SimulatedConversation().frame(width: 120, height: 32)
    }
    .padding(24)
    .frame(width: 340)
}
#endif
