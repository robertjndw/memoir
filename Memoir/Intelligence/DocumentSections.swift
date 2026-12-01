import Foundation

/// The sections of a summary in the user's format: how the format splits into them, which of
/// them a written document has, and how a document the on-device model wrote is repaired.
/// Pure text work, so `AppleGenerationBackend` keeps only the calls to the model.
nonisolated enum DocumentSections {
    /// What one section may keep of a list the model did not finish. Matches the rule in
    /// `Prompts.documentRules`.
    static let maximumItems = 8

    /// The text cut at its top-level headings, each part with its heading and what follows.
    /// Text above the first heading stays with the first part. Without headings it is one part.
    static func split(_ markdown: String) -> [String] {
        let lines = markdown.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let top = lines.compactMap(headingLevel).min() else { return [markdown] }
        var parts: [[String]] = []
        var current: [String] = []
        var seenHeading = false
        for line in lines {
            if headingLevel(line) == top {
                if seenHeading {
                    parts.append(current)
                    current = []
                }
                seenHeading = true
            }
            current.append(line)
        }
        parts.append(current)
        return parts
            .map { $0.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// The first heading line of a part, and its level.
    static func heading(of part: String) -> (line: String, level: Int)? {
        for line in part.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if let level = headingLevel(line) { return (line, level) }
        }
        return nil
    }

    /// What the model wrote under the heading of a section at `level`: a heading of that
    /// level or higher it opened with is dropped, and it ends where the model went on to the
    /// next one. Subheadings stay, a format may ask for them.
    static func content(_ text: String, level: Int) -> String {
        func isSectionHeading(_ line: String) -> Bool { headingLevel(line).map { $0 <= level } ?? false }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while let first = lines.first, first.allSatisfy(\.isWhitespace) || isSectionHeading(first) {
            lines.removeFirst()
        }
        if let next = lines.firstIndex(where: isSectionHeading) {
            lines.removeSubrange(next...)
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The sections of `format` in order, each with what `document` has for it, or nil where
    /// the document has no heading of that title.
    static func match(_ document: String, to format: String) -> [(format: String, written: String?)] {
        var written: [String: String] = [:]
        for part in split(document) {
            guard let heading = heading(of: part) else { continue }
            let key = title(heading.line)
            if written[key] == nil { written[key] = part }
        }
        return split(format).map { part in
            (part, heading(of: part).flatMap { written[title($0.line)] })
        }
    }

    /// A document the output limit cut off: the half-written last line goes, and the section
    /// it ended in keeps its first `maximumItems` list items. Only for a document known to be
    /// cut, since a finished one may well end without punctuation.
    static func trimmingCutOff(_ part: String) -> String {
        var lines = part.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while let last = lines.last, last.allSatisfy(\.isWhitespace) { lines.removeLast() }
        if lines.count > 1, let last = lines.last, headingLevel(last) == nil,
           !(last.trimmingCharacters(in: .whitespaces).last.map(".!?)*".contains) ?? false) {
            lines.removeLast()
        }
        var items = 0
        var kept: [String] = []
        for line in lines {
            // Only top-level items count. Lines inside an item go with it.
            if line.wholeMatch(of: /(?:[-*+•]|\d{1,3}[.)])\s+.*/) != nil {
                items += 1
            }
            if items > maximumItems { break }
            kept.append(line)
        }
        return kept.joined(separator: "\n")
    }

    /// Timestamps and labels of the notes and transcript lines the model was given, copied
    /// into the document as if they were part of it: `[12:30] Decision: ...` and
    /// `Topic: ...` become `...`, and `Task (Maya): ...` becomes `**Maya**: ...`. Only at the
    /// start of a line, where the notes have them.
    static func strippingMaterialMarkers(_ document: String) -> String {
        document.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            guard let match = line.wholeMatch(of: /(\s*(?:(?:[-*+•]|\d{1,3}[.)])\s+)?)(\[\d{1,2}:\d{2}(?::\d{2})?\]\s*)?(.*)/)
            else { return String(line) }
            var rest = String(match.3)
            var changed = match.2 != nil
            if let task = rest.wholeMatch(of: /Task\s*\(([^)]+)\):\s*(.+)/) {
                rest = "**\(task.1)**: \(task.2)"
                changed = true
            } else if let label = rest.wholeMatch(of: /(?:Topic|Decision|Task):\s*(.+)/) {
                rest = String(label.1)
                changed = true
            }
            guard changed else { return String(line) }
            // The notes often continue lower-case after a label.
            return match.1 + rest.prefix(1).uppercased() + rest.dropFirst()
        }.joined(separator: "\n")
    }

    private static func title(_ headingLine: String) -> String {
        let text = headingLine.replacing(/^\s*#{1,6}\s+/, with: "")
        return SectionSymbol.split(text).title
            .trimmingCharacters(in: .whitespaces.union(.punctuationCharacters))
            .lowercased()
    }

    private static func headingLevel(_ line: String) -> Int? {
        line.trimmingCharacters(in: .whitespaces).wholeMatch(of: /(#{1,6})\s+.*/).map { $0.1.count }
    }
}
