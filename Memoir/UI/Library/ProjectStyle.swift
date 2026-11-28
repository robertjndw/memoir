import SwiftUI

nonisolated extension ProjectColor {
    /// System colours, so they follow light and dark mode. For text, wrap them in
    /// `SpeakerNameStyle`: yellow, mint and cyan are too light on white as they are.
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
        }
    }
}

nonisolated extension ProjectColor {
    /// Too pale to read as a glyph on white. Text needs more than that, see `SpeakerNameStyle`.
    var isPale: Bool {
        switch self {
        case .yellow, .mint, .cyan: true
        default: false
        }
    }
}

/// A project colour for symbols. Glyphs only need 3:1, which the system colours mostly meet,
/// so unlike `SpeakerNameStyle` only the pale ones are darkened in light mode and the rest
/// keep the exact colour the user picked.
struct ProjectGlyphStyle: ShapeStyle {
    let color: ProjectColor

    func resolve(in environment: EnvironmentValues) -> Color {
        guard environment.colorScheme == .light, color.isPale else { return color.color }
        return color.color.mix(with: .black, by: 0.3)
    }
}

/// The symbols offered in the Edit Project popover. Plain outlines, so they sit well next to
/// the other sidebar icons.
nonisolated enum ProjectSymbols {
    static let all: [String] = [
        "folder", "briefcase", "star", "flag", "bookmark", "tag", "lightbulb", "puzzlepiece",
        "chart.bar", "dollarsign.circle", "hammer", "paintbrush", "doc.text", "book", "graduationcap", "person.2",
        "building.2", "globe", "airplane", "cart", "heart", "leaf", "megaphone", "shippingbox",
    ]
}
