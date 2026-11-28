import Foundation

/// What the project picker lists for what has been typed.
nonisolated enum ProjectPicking {
    enum Row: Hashable {
        case project(UUID)
        /// Creates a project with this name and files the meeting there.
        case create(String)
        /// Takes the meeting out of its project.
        case remove
    }

    /// Matching projects, those starting with the query first so Return picks what the user
    /// was most likely typing. A name no project has yet is offered for creation at the end,
    /// even next to partial matches, or "Fin" could never become a new project beside
    /// "Finance".
    static func rows(projects: [(id: UUID, name: String)], query: String, isFiled: Bool) -> [Row] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return projects.map { .project($0.id) } + (isFiled ? [.remove] : [])
        }
        var prefixed: [Row] = []
        var containing: [Row] = []
        for project in projects {
            guard let range = project.name.localizedStandardRange(of: query) else { continue }
            if range.lowerBound == project.name.startIndex {
                prefixed.append(.project(project.id))
            } else {
                containing.append(.project(project.id))
            }
        }
        let exists = projects.contains { sameName($0.name, query) }
        return prefixed + containing + (exists ? [] : [.create(query)])
    }

    static func sameName(_ a: String, _ b: String) -> Bool {
        a.trimmingCharacters(in: .whitespacesAndNewlines)
            .compare(b.trimmingCharacters(in: .whitespacesAndNewlines), options: [.caseInsensitive, .diacriticInsensitive])
            == .orderedSame
    }
}

/// Which meeting takes over the selection in the content column.
nonisolated enum LibraryNavigation {
    /// The row below, or the one above when the last row goes, like in Mail and Notes. Nil when
    /// the meeting isn't shown or was the only one.
    static func neighbor(of id: UUID, in visible: [UUID]) -> UUID? {
        guard let index = visible.firstIndex(of: id) else { return nil }
        if index + 1 < visible.count { return visible[index + 1] }
        return index > 0 ? visible[index - 1] : nil
    }
}

/// Which chip the meeting header shows.
nonisolated enum ProjectChipKind: Equatable {
    case filed, suggested, add, hidden

    static func resolve(isFiled: Bool, hasSuggestion: Bool, hasProjects: Bool, isPickerPresented: Bool) -> ProjectChipKind {
        if isFiled { return .filed }
        if hasSuggestion { return .suggested }
        // Shown while the picker is open even without projects, so Choose Project... has
        // something to anchor to and the first project can be created from there.
        if hasProjects || isPickerPresented { return .add }
        return .hidden
    }
}
