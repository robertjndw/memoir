import SwiftUI

/// Colours for the two live inputs, shared by the waves and the legend. One cool, one warm, so
/// they stay apart where they overlap. The microphone keeps the accent colour, like "You" in
/// the transcript.
enum LiveSourceStyle {
    static func colors(for source: AudioSource) -> [Color] {
        switch source {
        case .microphone: [.accentColor, .accentColor.mix(with: .cyan, by: 0.5)]
        case .system: [.pink.mix(with: .purple, by: 0.35), .orange]
        }
    }

    static func gradient(for source: AudioSource) -> LinearGradient {
        LinearGradient(colors: colors(for: source), startPoint: .leading, endPoint: .trailing)
    }
}

/// Live input while recording, bound to the app model.
struct LiveWaveform: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VoiceWaves(
            levels: model.levels,
            microphoneActive: !model.isMicrophoneMuted && !model.unavailableSources.contains(.microphone),
            systemActive: !model.unavailableSources.contains(.system)
        )
    }
}

/// One wave per source on a shared centre line. They move in opposite directions so you can
/// tell them apart when both are talking. A silent source still moves a little; a muted or
/// missing one turns into a flat grey line.
struct VoiceWaves: View {
    let levels: AudioLevels
    var microphoneActive = true
    var systemActive = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var motion = WaveMotion()

    var body: some View {
        // Levels only arrive at ~16 Hz, so easing towards them every frame hides the steps.
        TimelineView(.animation(paused: reduceMotion)) { timeline in
            let _ = motion.advance(
                to: timeline.date,
                levels: levels,
                microphoneActive: microphoneActive,
                systemActive: systemActive,
                animated: !reduceMotion
            )
            let system = motion.system
            let microphone = motion.microphone
            let isDark = colorScheme == .dark
            Canvas { context, size in
                // plusLighter would wash out to white on a light background.
                if isDark { context.blendMode = .plusLighter }
                WaveRenderer(size: size, glow: isDark).draw(system, shape: .system, colors: LiveSourceStyle.colors(for: .system), in: &context)
                WaveRenderer(size: size, glow: isDark).draw(microphone, shape: .microphone, colors: LiveSourceStyle.colors(for: .microphone), in: &context)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Per-frame easing state. Not observable on purpose: it is updated while the timeline renders,
/// and observing it would invalidate the view from inside its own update.
@MainActor
final class WaveMotion {
    struct Layer {
        /// 0...1, eased towards the source level.
        var amplitude: Double = 0
        /// 1 while the source is recorded, 0 while muted or missing.
        var presence: Double = 1
        var phase: Double = 0
    }

    /// Floor for an active source, so silence doesn't look like a dead input.
    static let restingAmplitude = 0.14

    private(set) var microphone = Layer()
    private(set) var system = Layer()
    private var lastDate: Date?

    func advance(to date: Date, levels: AudioLevels, microphoneActive: Bool, systemActive: Bool, animated: Bool) {
        // Clamped so the phase doesn't jump after the popover was closed for a while.
        let elapsed = lastDate.map { min(max(date.timeIntervalSince($0), 0), 0.1) } ?? 0
        lastDate = date
        Self.step(&microphone, level: levels.microphone, active: microphoneActive, elapsed: elapsed, animated: animated)
        Self.step(&system, level: levels.system, active: systemActive, elapsed: elapsed, animated: animated)
    }

    private static func step(_ layer: inout Layer, level: Float, active: Bool, elapsed: Double, animated: Bool) {
        // Speech sits low on the meter's scale, so lift it a little.
        let target = active ? max(restingAmplitude, pow(Double(min(max(level, 0), 1)), 0.7)) : 0
        let presenceTarget: Double = active ? 1 : 0
        guard animated else {
            layer.amplitude = target
            layer.presence = presenceTarget
            return
        }
        // Fast attack, slower release, same as the level meter.
        let rate = target > layer.amplitude ? 16.0 : 5.0
        layer.amplitude += (target - layer.amplitude) * (1 - exp(-rate * elapsed))
        layer.presence += (presenceTarget - layer.presence) * (1 - exp(-6 * elapsed))
        // Louder means faster, otherwise speech and silence look too similar.
        layer.phase += elapsed * (1.2 + 5 * layer.amplitude)
    }
}

/// A few summed sines under an envelope that goes to zero at both ends.
nonisolated struct WaveShape {
    struct Component {
        let frequency: Double
        let weight: Double
        /// Multiplies the phase; the sign of the first component sets the drift direction.
        let speed: Double
        let offset: Double
    }

    let components: [Component]

    static let microphone = WaveShape(components: [
        Component(frequency: 1.6, weight: 1, speed: 1, offset: 0),
        Component(frequency: 2.7, weight: 0.55, speed: -1.4, offset: 1.3),
        Component(frequency: 4.1, weight: 0.3, speed: 2.1, offset: 2.2),
    ])

    static let system = WaveShape(components: [
        Component(frequency: 1.3, weight: 1, speed: -0.9, offset: 0.7),
        Component(frequency: 2.2, weight: 0.6, speed: 1.2, offset: 2.9),
        Component(frequency: 3.5, weight: 0.35, speed: -1.8, offset: 4),
    ])

    /// -1...1 at `x` in 0...1, including the envelope.
    func value(at x: Double, phase: Double) -> Double {
        var sum = 0.0
        var total = 0.0
        for component in components {
            sum += component.weight * sin(2 * .pi * component.frequency * x + phase * component.speed + component.offset)
            total += component.weight
        }
        let envelope = pow(sin(.pi * x), 1.5)
        // The sines partly cancel, so the raw sum rarely gets near 1. The gain makes up for it
        // and tanh keeps it from clipping.
        return envelope * tanh(1.8 * sum / total)
    }
}

private struct WaveRenderer {
    let size: CGSize
    let glow: Bool

    /// Leaves headroom for the stroke and glow at full level.
    private var maxDisplacement: CGFloat { size.height / 2 * 0.82 }

    func draw(_ layer: WaveMotion.Layer, shape: WaveShape, colors: [Color], in context: inout GraphicsContext) {
        let mid = size.height / 2
        let count = max(48, Int(size.width / 2))
        let amplitude = CGFloat(layer.amplitude) * maxDisplacement
        // Second, mirrored strand with a phase offset. The fill between the two is the ribbon.
        let echoPhase = layer.phase + 2.1

        var main: [CGPoint] = []
        var echo: [CGPoint] = []
        main.reserveCapacity(count + 1)
        echo.reserveCapacity(count + 1)
        for index in 0...count {
            let t = Double(index) / Double(count)
            let x = CGFloat(t) * size.width
            main.append(CGPoint(x: x, y: mid - amplitude * CGFloat(shape.value(at: t, phase: layer.phase))))
            echo.append(CGPoint(x: x, y: mid + amplitude * 0.6 * CGFloat(shape.value(at: t, phase: echoPhase))))
        }

        let presence = layer.presence
        let shading = gradient(colors, opacity: 1)

        if presence > 0.01 {
            var ribbon = Path()
            ribbon.addLines(main)
            ribbon.addLines(echo.reversed())
            ribbon.closeSubpath()
            context.fill(ribbon, with: gradient(colors, opacity: (glow ? 0.22 : 0.16) * presence))

            let mainPath = line(main)
            if glow {
                context.drawLayer { glowContext in
                    glowContext.addFilter(.blur(radius: 5))
                    glowContext.opacity = 0.55 * presence
                    glowContext.stroke(mainPath, with: shading, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                }
            }
            var strokes = context
            strokes.opacity = presence
            strokes.stroke(line(echo), with: gradient(colors, opacity: 0.45), style: StrokeStyle(lineWidth: 1, lineCap: .round))
            strokes.stroke(mainPath, with: shading, style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
        }

        if presence < 0.99 {
            var hairline = context
            hairline.opacity = 1 - presence
            hairline.stroke(line(main), with: gradient([.secondary, .secondary], opacity: 0.5), style: StrokeStyle(lineWidth: 1, lineCap: .round))
        }
    }

    private func line(_ points: [CGPoint]) -> Path {
        var path = Path()
        path.addLines(points)
        return path
    }

    /// Fades to clear at both ends, so the centre line has no hard start or stop.
    private func gradient(_ colors: [Color], opacity: Double) -> GraphicsContext.Shading {
        let first = colors.first ?? .primary
        let last = colors.last ?? first
        let stops: [Gradient.Stop] = [
            .init(color: first.opacity(0), location: 0),
            .init(color: first.opacity(opacity), location: 0.2),
            .init(color: last.opacity(opacity), location: 0.8),
            .init(color: last.opacity(0), location: 1),
        ]
        return .linearGradient(
            Gradient(stops: stops),
            startPoint: CGPoint(x: 0, y: size.height / 2),
            endPoint: CGPoint(x: size.width, y: size.height / 2)
        )
    }
}

#if DEBUG
/// Drives the waves with a made-up conversation, since previews have no audio.
private struct SimulatedConversation: View {
    var microphoneActive = true
    var systemActive = true

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.06)) { timeline in
            VoiceWaves(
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
        VoiceWaves(levels: AudioLevels()).frame(height: 44)
        SimulatedConversation().frame(width: 120, height: 32)
    }
    .padding(24)
    .frame(width: 340)
}
#endif
