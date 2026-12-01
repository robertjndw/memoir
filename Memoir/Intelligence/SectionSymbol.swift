import Foundation

/// The icon of a section in a summary template: an SF Symbol name between colons in front of
/// the heading's title, like an emoji shortcode, optionally followed by a colour.
///
///     ## :checkmark.seal: Decisions
///     ## :exclamationmark.triangle orange: Risks
///     ## :flag #FF6A3D: Milestones
///
/// The colours are the ones projects have, written as they are stored: a preset's name or
/// `#RRGGBB`. Without one the icon is gray.
///
/// The model never sees the tag. It is taken out of the format it is given and put back on
/// the headings it wrote, so an icon does not depend on the model copying the tag exactly.
nonisolated struct SectionSymbol: Hashable, Sendable {
    /// SF Symbol name. Not checked here, since that takes AppKit.
    var name: String
    var color: ProjectColor?

    /// The tag as it is written in a heading.
    var tag: String {
        color.map { ":\(name) \($0.storedValue):" } ?? ":\(name):"
    }

    /// The symbol and the title of a heading's text. The symbol is nil without a tag. A
    /// colour that does not exist makes the whole thing ordinary text, so a typo shows.
    static func split(_ heading: String) -> (symbol: SectionSymbol?, title: String) {
        guard let match = heading.wholeMatch(of: /:([a-z0-9]+(?:\.[a-z0-9]+)*)(?:\s+([a-z]+|#[0-9A-Fa-f]{6}))?:\s*(.*)/) else {
            return (nil, heading)
        }
        var color: ProjectColor?
        if let name = match.2 {
            guard let known = ProjectColor(storedValue: String(name)) else { return (nil, heading) }
            color = known
        }
        return (SectionSymbol(name: String(match.1), color: color), String(match.3))
    }

    /// The Markdown without any tags, as the model, exports and other apps get it. The tags
    /// only mean something in Memoir. Looser than `split`: a tag with a colour that does
    /// not exist is no symbol, but it is still not part of the title.
    static func stripping(_ markdown: String) -> String {
        mapHeadings(in: markdown) { marks, text in
            guard let match = text.wholeMatch(of: /:[a-z0-9]+(?:\.[a-z0-9]+)*(?:\s+(?:[A-Za-z]+|#[0-9A-Fa-f]{6}))?:\s*(.*)/) else { return nil }
            return "\(marks) \(match.1)"
        }
    }

    /// Gives the headings of a written summary the symbols their sections have in the
    /// template. Matched on the title, so a heading the model reworded goes without.
    static func applying(template: String, to document: String) -> String {
        var symbols: [String: SectionSymbol] = [:]
        _ = mapHeadings(in: template) { _, text in
            let (symbol, title) = split(text)
            if let symbol { symbols[key(title)] = symbol }
            return nil
        }
        guard !symbols.isEmpty else { return document }
        return mapHeadings(in: document) { marks, text in
            guard split(text).symbol == nil, let symbol = symbols[key(text)] else { return nil }
            return "\(marks) \(symbol.tag) \(text)"
        }
    }

    /// What the editor's menus do to the heading the cursor is in.
    enum Change {
        /// Keeps the colour the heading has.
        case name(String)
        /// Nil takes the colour away. A heading without a symbol gets a plain dot, so
        /// choosing a colour always shows something.
        case color(ProjectColor?)
    }

    /// Applies the change to the heading that `index` is in. On any other line a symbol goes
    /// in at `index` and a colour does nothing. Also returns where the cursor belongs
    /// afterwards, as a character offset.
    static func applying(_ change: Change, at index: String.Index, in text: String) -> (text: String, cursor: Int) {
        let line = text.lineRange(for: index..<index)
        let content = text[line].trimmingCharacters(in: .newlines)
        let offset = text.distance(from: text.startIndex, to: index)

        guard let match = content.wholeMatch(of: /\s*(#{1,6})\s+(.*?)\s*/) else {
            guard case .name(let name) = change else { return (text, offset) }
            let tag = SectionSymbol(name: name).tag + " "
            var edited = text
            edited.insert(contentsOf: tag, at: index)
            return (edited, offset + tag.count)
        }

        let (existing, title) = split(String(match.2))
        var symbol = existing ?? SectionSymbol(name: "circle.fill")
        switch change {
        case .name(let name): symbol.name = name
        case .color(let color): symbol.color = color
        }
        let heading = "\(match.1) \(symbol.tag) \(title)"
        let ending = text[line].hasSuffix("\n") ? "\n" : ""
        var edited = text
        edited.replaceSubrange(line, with: heading + ending)
        return (edited, text.distance(from: text.startIndex, to: line.lowerBound) + heading.count)
    }

    private static func key(_ title: String) -> String {
        title.trimmingCharacters(in: .whitespaces.union(.punctuationCharacters)).lowercased()
    }

    /// Calls `change` with the hashes and the text of every heading line. Nil keeps the line.
    private static func mapHeadings(in markdown: String, _ change: (Substring, String) -> String?) -> String {
        markdown.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            guard let match = line.wholeMatch(of: /\s*(#{1,6})\s+(.*?)\s*#*\s*/) else { return String(line) }
            return change(match.1, String(match.2)) ?? String(line)
        }.joined(separator: "\n")
    }
}

nonisolated extension MeetingSummary {
    /// The document without section symbols, for everything that is not the summary pane.
    var plainDocument: String? {
        document.map(SectionSymbol.stripping)
    }
}
