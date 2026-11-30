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
        colorRaw = color.rawValue
        self.symbol = symbol
        self.createdAt = createdAt
        sortIndex = 0
    }

    nonisolated static let defaultSymbol = "folder"

    var color: ProjectColor {
        get { ProjectColor(rawValue: colorRaw) ?? .blue }
        set { colorRaw = newValue.rawValue }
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

/// The colours a project can have, stored by raw value. Add new cases at the end and never
/// rename one, or stored projects fall back to blue.
nonisolated enum ProjectColor: String, CaseIterable, Codable, Sendable {
    case red
    case orange
    case yellow
    case green
    case mint
    case teal
    case cyan
    case blue
    case indigo
    case purple
    case pink
    case brown

    /// The first colour in the list no project has yet. Once every colour is taken, the one
    /// used least, so a long list of projects still spreads over the palette.
    static func next(avoiding used: some Sequence<ProjectColor>) -> ProjectColor {
        var counts = Dictionary(uniqueKeysWithValues: allCases.map { ($0, 0) })
        for color in used {
            counts[color, default: 0] += 1
        }
        // `min(by:)` returns the first of equal elements, so ties go to the earlier colour.
        return allCases.min { counts[$0, default: 0] < counts[$1, default: 0] } ?? .blue
    }
}
