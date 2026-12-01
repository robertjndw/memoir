import SwiftUI

/// Turns assistant text into styled, optionally clickable text.
enum ChatTextFormatter {
    static let seekScheme = "memoir-seek"

    /// Inert link scheme for chips that must not seek. The markdown parser only gives us a run to
    /// style when the citation is a link, so unclickable chips borrow one and drop it afterwards.
    private static let inertScheme = "memoir-chip"

    static func attributed(_ text: String, linkCitations: Bool) -> AttributedString {
        let segments = CitationParser.segments(in: bulleted(text))

        var source = ""
        for segment in segments {
            switch segment {
            case .text(let plain):
                source += plain
            case .timestamp(let label, let seconds):
                let scheme = linkCitations ? seekScheme : inertScheme
                source += "[\(chipLabel(label))](\(scheme)://\(Int(seconds)))"
            }
        }

        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        guard var result = try? AttributedString(markdown: source, options: options) else {
            return fallback(segments, linkCitations: linkCitations)
        }
        let chips = result.runs.compactMap { run -> (Range<AttributedString.Index>, Bool)? in
            guard let scheme = run.link?.scheme else { return nil }
            if scheme == seekScheme { return (run.range, true) }
            if scheme == inertScheme { return (run.range, false) }
            return nil
        }
        for (range, clickable) in chips {
            styleChip(&result, range: range, clickable: clickable)
        }
        return result
    }

    static func seconds(from url: URL) -> TimeInterval? {
        guard url.scheme == seekScheme, let host = url.host(), let value = Int(host) else { return nil }
        return TimeInterval(value)
    }

    // Inline-only parsing leaves list markers as literal characters, so swap them for bullets.
    private static func bulleted(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            let trimmed = line.drop { $0 == " " }
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                return "\u{2022} " + trimmed.dropFirst(2)
            }
            return String(line)
        }.joined(separator: "\n")
    }

    private static func fallback(_ segments: [CitationSegment], linkCitations: Bool) -> AttributedString {
        var result = AttributedString()
        for segment in segments {
            switch segment {
            case .text(let plain):
                result += AttributedString(plain)
            case .timestamp(let label, let seconds):
                var piece = AttributedString(chipLabel(label))
                if linkCitations {
                    piece.link = URL(string: "\(seekScheme)://\(Int(seconds))")
                }
                styleChip(&piece, range: piece.startIndex..<piece.endIndex, clickable: linkCitations)
                result += piece
            }
        }
        return result
    }

    /// Narrow no-break spaces pad the background so it does not hug the digits, and keep the
    /// citation from wrapping away from its own padding.
    private static func chipLabel(_ label: String) -> String {
        "\u{202F}\(label)\u{202F}"
    }

    private static func styleChip(_ text: inout AttributedString, range: Range<AttributedString.Index>, clickable: Bool) {
        if !clickable {
            text[range].link = nil
        }
        text[range].font = .callout.weight(.medium).monospacedDigit()
        text[range].underlineStyle = nil
        if clickable {
            text[range].foregroundColor = Color.accentColor
            text[range].backgroundColor = Color.accentColor.opacity(0.14)
        } else {
            text[range].foregroundColor = Color.secondary
            text[range].backgroundColor = Color.secondary.opacity(0.14)
        }
    }
}
