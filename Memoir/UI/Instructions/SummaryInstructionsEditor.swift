import SwiftUI

/// How summaries are written, for every meeting or for one project, as plain values.
///
/// Works on a draft that only reaches `save` on Done, so Cancel and Escape leave everything as
/// it was. A project without instructions of its own opens on the general ones and gets its
/// own copy with the first change.
struct SummaryInstructionsEditor: View {
    enum Scope: Equatable {
        case allMeetings
        case project(name: String, symbol: String, color: ProjectColor)
    }

    let scope: Scope
    /// The general instructions for all meetings. For a project its own, or nil while it
    /// follows the general ones.
    let current: SummaryInstructions?
    /// What a project follows while it has nothing of its own. Unused for all meetings.
    var general = SummaryInstructions()
    /// Nil hands a project back to the general instructions.
    let save: (SummaryInstructions?) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draft: SummaryInstructions
    /// Always true for all meetings, which have nothing to follow.
    @State private var hasOwn: Bool
    @State private var pendingTemplate: SummaryTemplate?
    @State private var pane: TemplatePane
    @State private var templateSelection: TextSelection?
    @FocusState private var focus: Field?

    /// Write and Preview, as on a Markdown field on GitHub.
    private enum TemplatePane: Hashable {
        case write
        case preview
    }

    private enum Field: Hashable {
        case template
        case guidance
    }

    /// `showingPreview` is for Xcode previews. The sheet always opens on the template.
    init(
        scope: Scope,
        current: SummaryInstructions?,
        general: SummaryInstructions = SummaryInstructions(),
        showingPreview: Bool = false,
        save: @escaping (SummaryInstructions?) -> Void
    ) {
        _pane = State(initialValue: showingPreview ? .preview : .write)
        self.scope = scope
        self.current = current
        self.general = general
        self.save = save
        _draft = State(initialValue: current ?? general)
        _hasOwn = State(initialValue: scope == .allMeetings || current != nil)
    }

    private var animation: Animation? { reduceMotion ? nil : .smooth(duration: 0.25) }

    private var projectName: String? {
        if case .project(let name, _, _) = scope { name } else { nil }
    }

    private var canReset: Bool {
        projectName == nil ? draft != SummaryInstructions() : hasOwn
    }

    var body: some View {
        VStack(spacing: 0) {
            SummaryInstructionsHeader(scope: scope)
                .padding(.horizontal, 20)
                .padding(.top, 20)

            Form {
                if let projectName {
                    Section {
                        ProjectInstructionsStatus(projectName: projectName, scope: scope, hasOwn: hasOwn)
                    }
                }
                formatSection
                guidanceSection
            }
            .formStyle(.grouped)
            .animation(animation, value: hasOwn)
            // A safe area bar, so a long template scrolls under the buttons.
            .safeAreaBar(edge: .bottom, spacing: 0) { footer }
        }
        .frame(width: 540)
        .frame(minHeight: 560, idealHeight: 700)
        .confirmationDialog(
            "Replace your template?",
            isPresented: Binding(get: { pendingTemplate != nil }, set: { if !$0 { pendingTemplate = nil } }),
            presenting: pendingTemplate
        ) { template in
            Button("Replace") { apply(template) }
            Button("Cancel", role: .cancel) {}
        } message: { template in
            Text("The text you wrote is replaced with the \(template.name) template.")
        }
    }

    // MARK: - Format

    /// The template as the editor shows it. With none in effect that is the standard
    /// sections written as a template, so there is always something to start from.
    private var shownTemplate: String {
        draft.usesTemplate ? draft.template : SummaryTemplate.standard.text
    }

    /// Whether summaries get the standard sections. An empty template counts, since nothing
    /// is sent to the model then.
    private var isStandard: Bool {
        draft.activeTemplate == nil || draft.activeTemplate == SummaryTemplate.standard.text
    }

    private var formatSection: some View {
        Section {
            Picker(selection: $pane.animation(animation)) {
                Text("Template").tag(TemplatePane.write)
                Text("Preview").tag(TemplatePane.preview)
            } label: {
                Text("Format")
                Text(isStandard ? "The standard sections." : "Your own sections.")
            }
            .pickerStyle(.segmented)

            switch pane {
            case .write:
                InstructionsTextEditor(
                    text: templateText,
                    label: "Template",
                    placeholder: "## :text.alignleft: Topics\n(One short paragraph per topic)\n\n## :arrow.right.circle: Next Steps\n(Who does what, by when)",
                    minHeight: 220,
                    selection: $templateSelection
                )
                .focused($focus, equals: .template)
                .transition(.opacity)
            case .preview:
                TemplatePreview(markdown: draft.activeTemplate ?? SummaryTemplate.standard.text)
                    .transition(.opacity)
            }

            HStack(spacing: 8) {
                SymbolMenu(change: change)
                TemplateMenu(choose: choose)
                Spacer(minLength: 0)
            }
        } footer: {
            Text("A heading starts a section, and a line in parentheses says what to write there. For an icon, put a symbol name between colons before the title, with a color if you like: `## :flag red: Milestones`")
        }
    }

    /// Compared as typed, not trimmed: a blank line added below the standard sections would
    /// otherwise count as no change and be taken away again while typing. `done` tidies up.
    private var templateText: Binding<String> {
        Binding(
            get: { shownTemplate },
            set: { new in
                let text = String(new.prefix(SummaryInstructions.maximumLength))
                edit {
                    if text == SummaryTemplate.standard.text {
                        $0.usesTemplate = false
                    } else {
                        $0.usesTemplate = true
                        $0.template = text
                    }
                }
            }
        )
    }

    /// Asks first when the template holds something the user typed. One of the starters can
    /// be swapped freely, since nothing of theirs is lost.
    private func choose(_ template: SummaryTemplate) {
        let typed = shownTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        let starters = SummaryTemplate.all + [.standard]
        if typed.isEmpty || starters.contains(where: { $0.text == typed }) {
            apply(template)
        } else {
            pendingTemplate = template
        }
    }

    private func apply(_ template: SummaryTemplate) {
        // The selection belongs to the text that is about to go.
        templateSelection = nil
        withAnimation(animation) {
            templateText.wrappedValue = template.text
        }
    }

    /// Works on the heading the cursor is in. See `SectionSymbol.applying(_:at:in:)`.
    private func change(_ change: SectionSymbol.Change) {
        let text = shownTemplate
        var cursor = text.endIndex
        if case .selection(let range) = templateSelection?.indices, range.upperBound <= text.endIndex {
            cursor = range.lowerBound
        }
        let (edited, offset) = SectionSymbol.applying(change, at: cursor, in: text)
        templateText.wrappedValue = edited
        let shown = shownTemplate
        templateSelection = TextSelection(insertionPoint: shown.index(shown.startIndex, offsetBy: min(offset, shown.count)))
        pane = .write
        focus = .template
    }

    // MARK: - Guidance

    private var guidanceSection: some View {
        Section {
            InstructionsTextEditor(
                text: text(\.guidance),
                label: "Guidance",
                placeholder: "For example: Focus on technical decisions and risks. Keep the tone neutral. Leave out small talk and anything personal.",
                minHeight: 96
            )
            .focused($focus, equals: .guidance)
        } header: {
            Text("Guidance")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("Added to the rules Memoir always follows when it writes a summary.")
                Text("Changes apply to new summaries. Existing summaries change when you regenerate them.")
            }
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 10) {
            Button("Reset to Default") {
                withAnimation(animation) {
                    if projectName == nil {
                        draft = SummaryInstructions()
                    } else {
                        draft = general
                        hasOwn = false
                    }
                }
            }
            .disabled(!canReset)
            .help(projectName == nil
                ? Text("Use the standard sections with no extra guidance")
                : Text("Follow the general instructions again"))

            Spacer()

            Button("Cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Done", action: done)
                .keyboardShortcut(.defaultAction)
        }
        .controlSize(.large)
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 20)
        // Return belongs to the text in an editor, so Done also answers to Command-Return
        // there, as in Mail's compose window.
        .background {
            Button("Done", action: done)
                .keyboardShortcut(.return, modifiers: .command)
                .hidden()
                .accessibilityHidden(true)
        }
    }

    private func done() {
        var instructions = draft
        // Standard sections that were only retyped are still the standard ones, and those
        // are generated as fields, not from a template.
        if isStandard { instructions.usesTemplate = false }
        save(hasOwn ? instructions : nil)
        dismiss()
    }

    // MARK: - Editing

    /// Every change goes through here, so a project gets its own instructions with the first
    /// edit, not just by opening the sheet.
    private func edit(_ change: (inout SummaryInstructions) -> Void) {
        var edited = draft
        change(&edited)
        guard edited != draft else { return }
        draft = edited
        hasOwn = true
    }

    /// Cuts off at the limit instead of refusing the keystroke, so a paste that is too long
    /// still goes in without a beep.
    private func text(_ field: WritableKeyPath<SummaryInstructions, String>) -> Binding<String> {
        Binding(
            get: { draft[keyPath: field] },
            set: { new in
                edit { $0[keyPath: field] = String(new.prefix(SummaryInstructions.maximumLength)) }
            }
        )
    }
}

// MARK: - Header

private struct SummaryInstructionsHeader: View {
    let scope: SummaryInstructionsEditor.Scope

    var body: some View {
        HStack(spacing: 12) {
            icon
                .font(.title2)
                .frame(width: 40, height: 40)
                .background(tile, in: .rect(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("Summary Instructions")
                    .font(.title3.weight(.semibold))
                switch scope {
                case .allMeetings:
                    Text("All meetings")
                        .foregroundStyle(.secondary)
                case .project(let name, _, _):
                    Text(name)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var icon: some View {
        switch scope {
        case .allMeetings:
            // The symbol of the summary pane's empty state.
            Image(systemName: "text.alignleft")
                .foregroundStyle(.secondary)
        case .project(_, let symbol, let color):
            Image(systemName: symbol)
                .foregroundStyle(ProjectGlyphStyle(color: color))
        }
    }

    private var tile: AnyShapeStyle {
        switch scope {
        case .allMeetings: AnyShapeStyle(.fill.tertiary)
        case .project(_, _, let color): AnyShapeStyle(color.color.opacity(0.16))
        }
    }
}

/// Says whether the project follows the general instructions or has its own, since the
/// fields look the same either way.
private struct ProjectInstructionsStatus: View {
    let projectName: String
    let scope: SummaryInstructionsEditor.Scope
    let hasOwn: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: hasOwn ? "checkmark.circle.fill" : "link")
                .foregroundStyle(hasOwn ? AnyShapeStyle(glyphStyle) : AnyShapeStyle(.secondary))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if hasOwn {
                    Text("\(projectName) has its own instructions")
                    Text("Its meetings are summarized with these instead of the general ones.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Follows the general instructions")
                    Text("Change anything below to give \(projectName) its own.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .transition(.opacity)
            .id(hasOwn)
        }
        .accessibilityElement(children: .combine)
    }

    private var glyphStyle: ProjectGlyphStyle {
        if case .project(_, _, let color) = scope { ProjectGlyphStyle(color: color) } else { ProjectGlyphStyle(color: .blue) }
    }
}

// MARK: - Preview

/// The template drawn the way a summary written from it looks. The overview is not part of
/// a template but every summary opens with it, so it is shown for orientation.
private struct TemplatePreview: View {
    let markdown: String

    var body: some View {
        // Its own scroll view at a fixed height, so the sheet does not change size between
        // the two tabs however long the template is.
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Label {
                        Text("Summary")
                    } icon: {
                        Image(systemName: "sparkles")
                            .foregroundStyle(IntelligencePalette.linear)
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    Text("What the meeting was about, in a sentence or two")
                        .foregroundStyle(.secondary)
                }
                SummaryDocumentView(markdown: markdown, isTemplate: true)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(.vertical, 4)
        }
        .frame(height: 220)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Template preview")
    }
}

// MARK: - Templates

/// A short list of symbols that suit meeting sections, so an icon does not take knowing
/// SF Symbols names. Any other name can still be typed.
private struct SymbolMenu: View {
    let change: (SectionSymbol.Change) -> Void

    private static let symbols: [(name: String, title: LocalizedStringKey)] = [
        ("text.alignleft", "Topics"),
        ("list.bullet", "List"),
        ("checkmark.seal", "Decisions"),
        ("checklist", "Tasks"),
        ("arrow.right.circle", "Next Steps"),
        ("questionmark.circle", "Questions"),
        ("exclamationmark.triangle", "Risks"),
        ("exclamationmark.octagon", "Blockers"),
        ("lightbulb", "Ideas"),
        ("person.2", "People"),
        ("calendar", "Dates"),
        ("chart.bar", "Numbers"),
        ("flag", "Milestones"),
        ("bubble.left.and.bubble.right", "Feedback"),
    ]

    var body: some View {
        Menu {
            ForEach(Self.symbols, id: \.name) { symbol in
                Button {
                    change(.name(symbol.name))
                } label: {
                    Label(symbol.title, systemImage: symbol.name)
                }
            }
            Divider()
            Menu("Color") {
                Button("Gray") { change(.color(nil)) }
                Divider()
                // "Gray" above already means no colour, so the gray preset would be a second Gray.
                ForEach(ProjectColor.presets.filter { $0 != .gray }, id: \.self) { color in
                    Button {
                        change(.color(color))
                    } label: {
                        Label {
                            Text(color.name)
                        } icon: {
                            Image(systemName: "circle.fill")
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(color.color)
                        }
                    }
                }
            }
        } label: {
            Text("Section Icon")
        }
        .fixedSize()
        .help("Give the section the cursor is in an icon and a color")
    }
}

private struct TemplateMenu: View {
    let choose: (SummaryTemplate) -> Void

    var body: some View {
        Menu("Start from Template") {
            templateButton(.standard)
            Divider()
            ForEach(SummaryTemplate.all) { template in
                templateButton(template)
            }
        }
        .fixedSize()
    }

    private func templateButton(_ template: SummaryTemplate) -> some View {
        Button {
            choose(template)
        } label: {
            Label {
                Text(template.name)
                Text(template.detail)
            } icon: {
                Image(systemName: template.symbol)
            }
        }
    }
}

// MARK: - Text

/// A text editor that fits a grouped form, with a placeholder and a count that only shows up
/// near `SummaryInstructions.maximumLength`.
private struct InstructionsTextEditor: View {
    @Binding var text: String
    let label: LocalizedStringKey
    let placeholder: LocalizedStringKey
    let minHeight: CGFloat
    /// Only the template needs to know where the cursor is.
    var selection: Binding<TextSelection?>?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss

    /// The count only shows this close to the limit, so ordinary text never sees it.
    private static let countThreshold = 200

    private var remaining: Int { SummaryInstructions.maximumLength - text.count }

    @ViewBuilder private var editor: some View {
        if let selection {
            TextEditor(text: $text, selection: selection)
        } else {
            TextEditor(text: $text)
        }
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            editor
                .textEditorStyle(.plain)
                .scrollContentBackground(.hidden)
                .font(.body)
                .frame(minHeight: minHeight)
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        // Inset by the text view's line fragment padding, so it sits where
                        // typing starts.
                        Text(placeholder)
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                // The text view takes Escape for word completion, which leaves no way to cancel
                // the sheet from the keyboard while typing.
                .onKeyPress(.escape) {
                    dismiss()
                    return .handled
                }
                .accessibilityLabel(Text(label))
                .accessibilityHint(text.isEmpty ? Text(placeholder) : Text(verbatim: ""))

            if remaining <= Self.countThreshold {
                Group {
                    if remaining <= 0 {
                        Text("Character limit reached")
                    } else {
                        Text("\(remaining) characters left")
                    }
                }
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: remaining <= Self.countThreshold)
    }
}

// MARK: - Previews

#Preview("All meetings, default") {
    SummaryInstructionsEditor(scope: .allMeetings, current: SummaryInstructions()) { _ in }
}

#Preview("All meetings, template") {
    SummaryInstructionsEditor(
        scope: .allMeetings,
        current: SummaryInstructions(
            guidance: "Write in British English. Name the owner of every next step.",
            usesTemplate: true,
            template: SummaryTemplate.meetingNotes.text
        )
    ) { _ in }
}

#Preview("Template preview, colors") {
    SummaryInstructionsEditor(
        scope: .allMeetings,
        current: SummaryInstructions(
            usesTemplate: true,
            template: """
                ## :text.alignleft: Topics
                (One short paragraph per topic)

                ## :checkmark.seal green: Decisions
                (Bullet list of what was agreed)

                ## :exclamationmark.triangle orange: Risks
                (Bullet list, with who raised each one)

                ## :no.such.symbol: Typo
                (An unknown symbol name is pointed out)
                """
        ),
        showingPreview: true
    ) { _ in }
}

#Preview("Project following general") {
    SummaryInstructionsEditor(
        scope: .project(name: "Apollo", symbol: "airplane", color: .blue),
        current: nil,
        general: SummaryInstructions(guidance: "Write in British English.")
    ) { _ in }
}

#Preview("Project with its own") {
    SummaryInstructionsEditor(
        scope: .project(name: "Hiring", symbol: "person.2", color: .yellow),
        current: SummaryInstructions(
            guidance: "Stay factual. Do not speculate about the candidate.",
            usesTemplate: true,
            template: SummaryTemplate.interview.text
        ),
        general: SummaryInstructions(guidance: "Write in British English.")
    ) { _ in }
    .preferredColorScheme(.dark)
}

#Preview("Near the limit") {
    SummaryInstructionsEditor(
        scope: .allMeetings,
        current: SummaryInstructions(guidance: String(repeating: "Keep it short. ", count: 128))
    ) { _ in }
}
