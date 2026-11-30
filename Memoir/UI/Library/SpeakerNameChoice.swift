import Foundation

/// A row the naming card offers below the name field, in the order they are shown.
nonisolated enum SpeakerNameRow: Hashable {
    /// Exactly what the user typed. Offered while it is not itself a suggestion, so a new
    /// person called "Sam" can still be named when "Sam Okafor" is suggested.
    case typed(String)
    /// A suggested name: the transcript's guess, an attendee, a regular or someone named before.
    case name(String)
    /// Marks the voice as the user's own.
    case me
}

/// What Return does in the naming card. The field keeps focus throughout, so the highlighted
/// row stands in for keyboard focus in the list, like the selection in a menu.
///
/// Return picks the highlighted row. Until the user moves with the arrow keys, that is the
/// default: the best match for what they typed, or the transcript's guess before they type.
/// Up from the first row goes back to the field, where Return uses the text as it stands.
nonisolated enum SpeakerNameChoice {
    /// The name to start the field with: the transcript's guess, but only for a speaker who
    /// has no name yet and only while no other speaker has that name.
    static func guess(name: String?, clue: SpeakerNameClue?, speakerNames: [Int: String]) -> String? {
        guard (name ?? "").isEmpty, let clue else { return nil }
        let available = SpeakerNameSuggestions.suggestions(attendees: [clue.name], speakerNames: speakerNames)
        return available.isEmpty ? nil : clue.name
    }

    /// The typed text as a row of its own, or nil when there is nothing to tell apart: nothing
    /// typed, no suggestions to confuse it with, or a suggestion that is already this name.
    static func typedName(_ typed: String, among names: [String]) -> String? {
        let typed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty, !names.isEmpty else { return nil }
        let key = SpeakerNameSuggestions.normalized(typed)
        return names.contains { SpeakerNameSuggestions.normalized($0) == key } ? nil : typed
    }

    /// The row Return picks before the user moves the highlight. `typed` is nil while the field
    /// still holds what it opened with, and `guess` is set when that was the transcript's guess.
    static func defaultRow(in rows: [SpeakerNameRow], typed: String?, guess: String?) -> SpeakerNameRow? {
        guard let typed else {
            return guess.map(SpeakerNameRow.name).flatMap { rows.contains($0) ? $0 : nil }
        }
        // An emptied field means "no name"; picking a suggestion for it would be a surprise.
        guard !typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let match = rows.first { row in
            guard case .name(let name) = row else { return false }
            return isStrongMatch(name, for: typed)
        }
        return match ?? rows.first { if case .typed = $0 { true } else { false } }
    }

    /// Whether `name` starts with `typed`, or has a word that does, ignoring case and accents.
    /// "Pri" and "Ram" find "Priya Raman". A match inside a word ("iya") is too weak to pick
    /// for the user, though the list still shows it.
    static func isStrongMatch(_ name: String, for typed: String) -> Bool {
        let query = SpeakerNameSuggestions.normalized(typed)
        guard !query.isEmpty else { return false }
        let name = SpeakerNameSuggestions.normalized(name)
        if name.hasPrefix(query) { return true }
        return name.split(whereSeparator: { $0.isWhitespace || $0 == "-" }).contains { $0.hasPrefix(query) }
    }

    /// Where the arrow keys have moved the highlight.
    nonisolated struct Highlight: Equatable {
        private enum Choice: Equatable {
            case automatic
            /// Moved up past the first row, back to the field.
            case field
            case row(SpeakerNameRow)
        }

        private var choice = Choice.automatic

        /// The highlighted row. A chosen row that is no longer shown, because the lists changed
        /// underneath, falls back to the default rather than to nothing.
        func row(in rows: [SpeakerNameRow], default fallback: SpeakerNameRow?) -> SpeakerNameRow? {
            switch choice {
            case .automatic: fallback
            case .field: nil
            case .row(let row): rows.contains(row) ? row : fallback
            }
        }

        /// Moves by `offset` rows. Stops at the last row rather than wrapping, so holding Down
        /// never lands back at the top unnoticed.
        mutating func move(by offset: Int, in rows: [SpeakerNameRow], default fallback: SpeakerNameRow?) {
            guard !rows.isEmpty else { return }
            let current = row(in: rows, default: fallback).flatMap(rows.firstIndex(of:))
            let target = current.map { $0 + offset } ?? (offset > 0 ? offset - 1 : -1)
            choice = target < 0 ? .field : .row(rows[min(target, rows.count - 1)])
        }

        /// Typing starts over from the best match for the new text.
        mutating func reset() {
            choice = .automatic
        }
    }
}
