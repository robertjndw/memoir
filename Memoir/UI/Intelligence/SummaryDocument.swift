import AppKit
import SwiftUI

/// The Markdown of a summary in the user's own format, read into the few kinds of block the
/// summary pane draws. Not a Markdown parser: the model is told to keep to headings, lists
/// and inline styles, and anything else falls back to a paragraph.
nonisolated enum SummaryDocument {
    enum Block: Hashable, Sendable {
        case heading(level: Int, text: String)
        case paragraph(String)
        case bullet(text: String, depth: Int)
        case numbered(marker: String, text: String, depth: Int)
        case task(isDone: Bool, text: String, depth: Int)
        case rule
    }

    static func blocks(in markdown: String) -> [Block] {
        var blocks: [Block] = []
        // Whether the next plain line may continue the block before it.
        var isOpen = false

        for raw in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            let indent = raw.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else {
                isOpen = false
                continue
            }
            let depth = min(indent / 2, 3)

            if let match = line.wholeMatch(of: /(#{1,6})\s+(.*?)\s*#*/) {
                blocks.append(.heading(level: match.1.count, text: String(match.2)))
                isOpen = false
            } else if line.wholeMatch(of: /(-{3,}|\*{3,}|_{3,})/) != nil {
                blocks.append(.rule)
                isOpen = false
            } else if let match = line.wholeMatch(of: /[-*+•]\s+\[([ xX])\]\s+(.*)/) {
                blocks.append(.task(isDone: match.1 != " ", text: String(match.2), depth: depth))
                isOpen = true
            } else if let match = line.wholeMatch(of: /[-*+•]\s+(.*)/) {
                blocks.append(.bullet(text: String(match.1), depth: depth))
                isOpen = true
            } else if let match = line.wholeMatch(of: /(\d{1,3})[.)]\s+(.*)/) {
                blocks.append(.numbered(marker: "\(match.1).", text: String(match.2), depth: depth))
                isOpen = true
            } else if isOpen, let last = blocks.popLast() {
                blocks.append(last.appending(line))
            } else {
                blocks.append(.paragraph(line))
                isOpen = true
            }
        }
        return blocks
    }

    /// Bold, italics and inline code. Whitespace is kept, so nothing the model wrote moves.
    static func inline(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

private nonisolated extension SummaryDocument.Block {
    /// A wrapped line of the same paragraph or list item.
    func appending(_ line: String) -> Self {
        switch self {
        case .paragraph(let text): .paragraph(text + " " + line)
        case .bullet(let text, let depth): .bullet(text: text + " " + line, depth: depth)
        case .numbered(let marker, let text, let depth): .numbered(marker: marker, text: text + " " + line, depth: depth)
        case .task(let isDone, let text, let depth): .task(isDone: isDone, text: text + " " + line, depth: depth)
        case .heading, .rule: self
        }
    }
}

/// A summary in the user's format, drawn to sit with the standard sections: the same heading
/// weight and the same list markers.
struct SummaryDocumentView: View {
    let markdown: String
    /// Draws a template rather than a written summary: the lines in parentheses become
    /// placeholders, and a symbol name that does not exist is pointed out instead of skipped.
    var isTemplate = false

    var body: some View {
        let blocks = SummaryDocument.blocks(in: markdown)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { offset, block in
                view(for: block, isFirst: offset == 0)
                    .transition(.blurReplace)
            }
        }
        // Only new blocks animate in, so streamed text does not re-animate per update.
        .animation(.smooth(duration: 0.3), value: blocks.count)
    }

    @ViewBuilder private func view(for block: SummaryDocument.Block, isFirst: Bool) -> some View {
        switch block {
        case .heading(let level, let text):
            let (symbol, title) = SectionSymbol.split(text)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let symbol {
                    sectionSymbol(symbol)
                }
                Text(SummaryDocument.inline(title))
            }
            .font(level <= 2 ? .title3.weight(.semibold) : .headline)
            .padding(.top, isFirst ? 0 : (level <= 2 ? 18 : 8))
            .padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
        case .paragraph(let text):
            if isTemplate, let hint = text.wholeMatch(of: /\((.*)\)/) {
                Text(SummaryDocument.inline(String(hint.1)))
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
            } else {
                Text(SummaryDocument.inline(text))
                    .lineSpacing(2)
            }
        case .bullet(let text, let depth):
            row(depth: depth, text: text) {
                Image(systemName: "circle.fill")
                    .font(.system(size: 6, weight: .semibold))
            }
        case .numbered(let marker, let text, let depth):
            row(depth: depth, text: text) {
                Text(marker)
                    .font(.callout)
                    .monospacedDigit()
            }
        case .task(let isDone, let text, let depth):
            row(depth: depth, text: text) {
                Image(systemName: isDone ? "checkmark.circle.fill" : "circle")
                    .accessibilityLabel(isDone ? Text("Done") : Text("Not done"))
            }
        case .rule:
            Divider().padding(.vertical, 6)
        }
    }

    /// Gray like the symbols of the standard sections unless the template gives it a colour,
    /// so colour in a summary is always something the user chose.
    @ViewBuilder private func sectionSymbol(_ symbol: SectionSymbol) -> some View {
        if NSImage(systemSymbolName: symbol.name, accessibilityDescription: nil) != nil {
            Image(systemName: symbol.name)
                .foregroundStyle(symbol.color.map { AnyShapeStyle(ProjectGlyphStyle(color: $0)) } ?? AnyShapeStyle(.secondary))
                .accessibilityHidden(true)
        } else if isTemplate {
            Image(systemName: "questionmark.square.dashed")
                .foregroundStyle(.orange)
                .help("There is no symbol named \(symbol.name)")
                .accessibilityLabel("Unknown symbol \(symbol.name)")
        }
    }

    private func row(depth: Int, text: String, @ViewBuilder marker: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            marker()
                .foregroundStyle(.secondary)
                .frame(minWidth: 18)
            Text(SummaryDocument.inline(text))
        }
        .padding(.leading, CGFloat(depth) * 18)
        .accessibilityElement(children: .combine)
    }
}

extension MeetingSummary {
    nonisolated static let documentSample = MeetingSummary(
        title: "Q3 planning",
        overview: "The team reviewed Q3 priorities and agreed to ship the new onboarding flow before the end of the quarter, deferring the analytics rework.",
        document: """
            ## :text.alignleft: Topics
            Onboarding drop-off is the largest conversion problem, so the new flow moves ahead of everything else. The analytics rework needs a dedicated owner before it can start.

            ## :checkmark.seal green: Decisions
            - Ship onboarding in **September**.
            - Defer analytics to Q4.

            ## :arrow.right.circle: Next Steps
            1. Maya drafts the onboarding rollout plan by Friday.
            2. Someone has to find an owner for the analytics rework.

            ## :questionmark.circle orange: Open Questions
            - Who owns analytics once it starts?
            """
    )
}

#Preview("Document") {
    ScrollView {
        SummaryContent(summary: .documentSample)
            .frame(maxWidth: 680, alignment: .leading)
            .padding(32)
    }
    .frame(width: 720, height: 600)
}
