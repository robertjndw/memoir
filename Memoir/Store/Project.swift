import Foundation
import SwiftData

/// A folder for meetings. A meeting is in one project or none.
@Model
final class Project {
    /// Unique is safe here only because the entity is new. Anything added to an existing
    /// entity has to stay without constraints to keep the migration lightweight.
    @Attribute(.unique) var id: UUID
    var name: String
    var colorRaw: String
    /// SF Symbol name.
    var symbol: String
    var createdAt: Date
    /// Not used yet, projects are listed by name. Stored from the start so manual ordering
    /// later needs no migration.
    var sortIndex: Int
    /// `summaryInstructions` as JSON. Optional with no default so stores from before it
    /// existed get a lightweight migration.
    var summaryInstructionsData: Data?

    // Deleting a project keeps its meetings. `AppModel.deleteProject` also clears the link
    // on each meeting itself rather than relying on the nullify rule alone.
    @Relationship(deleteRule: .nullify, inverse: \Meeting.project)
    var meetings: [Meeting] = []
    @Relationship(deleteRule: .cascade, inverse: \ChatMessage.project)
    var messages: [ChatMessage] = []

    init(
        id: UUID = UUID(),
        name: String,
        color: ProjectColor,
        symbol: String = Project.defaultSymbol,
        createdAt: Date = .now
    ) {
        self.id = id
        self.name = name
        colorRaw = color.storedValue
        self.symbol = symbol
        self.createdAt = createdAt
        sortIndex = 0
    }

    nonisolated static let defaultSymbol = "folder"

    var color: ProjectColor {
        get { ProjectColor(storedValue: colorRaw) ?? .blue }
        set { colorRaw = newValue.storedValue }
    }

    /// How this project's meetings are summarized. Nil follows the general instructions in
    /// Settings.
    var summaryInstructions: SummaryInstructions? {
        get { summaryInstructionsData.flatMap { try? JSONDecoder().decode(SummaryInstructions.self, from: $0) } }
        set { summaryInstructionsData = newValue.flatMap { try? JSONEncoder().encode($0) } }
    }

    var ref: ProjectRef {
        ProjectRef(id: id, name: name)
    }
}

/// The colour of a project: one of the system colours, or any colour picked in the colour
/// panel. Stored in `colorRaw` as the preset's name or `#RRGGBB`, so projects saved before
/// custom colours existed load as they are. Never rename a preset, or stored projects fall
/// back to blue.
nonisolated enum ProjectColor: Hashable, Sendable {
    case red
    case orange
    case yellow
    case green
    case teal
    case blue
    case purple
    case pink
    case gray
    /// 8 bits a channel because that is all `#RRGGBB` keeps. Anything finer would make a
    /// colour unequal to itself once saved and read back.
    case custom(red: UInt8, green: UInt8, blue: UInt8)

    /// In swatch order. New presets go at the end, `next(avoiding:)` hands them out in this order.
    static let presets: [ProjectColor] = [.red, .orange, .yellow, .green, .teal, .blue, .purple, .pink, .gray]

    /// Presets dropped from the palette. A project saved with one loads as a custom colour
    /// close to the old system colour, so it looks the same and shows on the custom swatch.
    private static let retiredPresets: [String: ProjectColor] = [
        "mint": .custom(red: 0, green: 199, blue: 190),
        "cyan": .custom(red: 85, green: 190, blue: 240),
        "indigo": .custom(red: 88, green: 86, blue: 214),
        "brown": .custom(red: 162, green: 132, blue: 94),
    ]

    var isCustom: Bool {
        if case .custom = self { true } else { false }
    }

    var storedValue: String {
        switch self {
        case .red: "red"
        case .orange: "orange"
        case .yellow: "yellow"
        case .green: "green"
        case .teal: "teal"
        case .blue: "blue"
        case .purple: "purple"
        case .pink: "pink"
        case .gray: "gray"
        case .custom(let r, let g, let b): String(format: "#%02X%02X%02X", r, g, b)
        }
    }

    init?(storedValue: String) {
        if let preset = Self.presets.first(where: { $0.storedValue == storedValue }) ?? Self.retiredPresets[storedValue] {
            self = preset
            return
        }
        guard storedValue.count == 7, storedValue.hasPrefix("#"),
              let rgb = UInt32(storedValue.dropFirst(), radix: 16)
        else { return nil }
        self = .custom(red: UInt8(rgb >> 16 & 0xFF), green: UInt8(rgb >> 8 & 0xFF), blue: UInt8(rgb & 0xFF))
    }

    /// The first preset no project has yet. Once every preset is taken, the one used least, so
    /// a long list of projects still spreads over the palette. Custom colours never count:
    /// a new project always starts on a preset.
    static func next(avoiding used: some Sequence<ProjectColor>) -> ProjectColor {
        var counts = Dictionary(uniqueKeysWithValues: presets.map { ($0, 0) })
        for color in used where !color.isCustom {
            counts[color, default: 0] += 1
        }
        // `min(by:)` returns the first of equal elements, so ties go to the earlier colour.
        return presets.min { counts[$0, default: 0] < counts[$1, default: 0] } ?? .blue
    }
}
