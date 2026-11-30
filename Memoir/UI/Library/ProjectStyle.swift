import AppKit
import SwiftUI

nonisolated extension ProjectColor {
    /// System colours for the presets, so they follow light and dark mode. A custom colour is
    /// the same in both.
    var color: Color {
        switch self {
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .mint: .mint
        case .teal: .teal
        case .cyan: .cyan
        case .blue: .blue
        case .indigo: .indigo
        case .purple: .purple
        case .pink: .pink
        case .brown: .brown
        case .custom(let r, let g, let b): Color(.sRGB, red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255)
        }
    }

    /// For VoiceOver and tooltips on the colour swatches.
    var name: LocalizedStringResource {
        switch self {
        case .red: "Red"
        case .orange: "Orange"
        case .yellow: "Yellow"
        case .green: "Green"
        case .mint: "Mint"
        case .teal: "Teal"
        case .cyan: "Cyan"
        case .blue: "Blue"
        case .indigo: "Indigo"
        case .purple: "Purple"
        case .pink: "Pink"
        case .brown: "Brown"
        case .custom: "Custom Color"
        }
    }

    /// The nearest custom colour to one from the colour panel. Nil for a colour with no sRGB
    /// equivalent, such as a pattern.
    init?(_ color: NSColor) {
        guard let rgb = color.usingColorSpace(.sRGB) else { return nil }
        func channel(_ value: CGFloat) -> UInt8 { UInt8((min(max(value, 0), 1) * 255).rounded()) }
        self = .custom(red: channel(rgb.redComponent), green: channel(rgb.greenComponent), blue: channel(rgb.blueComponent))
    }
}

nonisolated extension ProjectColor {
    /// Too pale to read as a glyph on white. Text needs more than that, see `SpeakerNameStyle`.
    var isPale: Bool {
        switch self {
        case .yellow, .mint, .cyan: true
        case .custom(let r, let g, let b):
            // The presets were judged by eye. A custom colour gets the same test the glyphs
            // have to pass: 3:1 against white, which needs a relative luminance of 0.3 or less.
            Self.luminance(r, g, b) > 0.3
        default: false
        }
    }

    /// Too dark to read as a glyph on the dark sidebar. Only a custom colour can be: the system
    /// colours have dark mode variants of their own.
    var isDeep: Bool {
        guard case .custom(let r, let g, let b) = self else { return false }
        return Self.luminance(r, g, b) < 0.1
    }

    /// WCAG relative luminance of an sRGB colour.
    private static func luminance(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> Double {
        func linear(_ channel: UInt8) -> Double {
            let c = Double(channel) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }
}

/// A project colour for symbols. Glyphs only need 3:1, which the system colours mostly meet,
/// so unlike `SpeakerNameStyle` only the pale ones are darkened in light mode, the deep ones
/// lightened in dark mode, and the rest keep the exact colour the user picked.
struct ProjectGlyphStyle: ShapeStyle {
    let color: ProjectColor

    func resolve(in environment: EnvironmentValues) -> Color {
        switch environment.colorScheme {
        case .light where color.isPale: color.color.mix(with: .black, by: 0.3)
        case .dark where color.isDeep: color.color.mix(with: .white, by: 0.4)
        default: color.color
        }
    }
}

/// The symbols the Edit Project popover suggests before any search. Plain outlines, so they
/// sit well next to the other sidebar icons. Any other SF Symbol is a search away.
nonisolated enum ProjectSymbols {
    static let suggested: [String] = [
        "folder", "briefcase", "star", "flag", "bookmark", "tag", "lightbulb", "puzzlepiece",
        "chart.bar", "dollarsign.circle", "hammer", "paintbrush", "doc.text", "book", "graduationcap", "person.2",
        "building.2", "globe", "airplane", "cart", "heart", "leaf", "megaphone", "shippingbox",
    ]
}
