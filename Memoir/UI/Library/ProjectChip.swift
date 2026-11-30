import SwiftData
import SwiftUI

/// The project line in the meeting header. Opens the project picker.
struct ProjectChip: View {
    let meeting: Meeting
    /// Owned by the detail view so Meeting > Choose Project… can open the picker too.
    @Binding var isPickerPresented: Bool

    @Environment(AppModel.self) private var model
    @Environment(\.meetingCommands) private var commands
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Query(sort: \Project.name) private var projects: [Project]

    /// What the chip shows. A project Memoir suggests gets its own case between `filed` and
    /// `add`, since a suggestion only applies to a meeting that is in no project.
    enum Appearance {
        case filed(Project)
        case suggested(Project)
        case add
        case hidden
    }

    private var appearance: Appearance {
        let suggestion = model.suggestedProject(for: meeting)
        let kind = ProjectChipKind.resolve(
            isFiled: meeting.project != nil,
            hasSuggestion: suggestion != nil,
            hasProjects: !projects.isEmpty,
            isPickerPresented: isPickerPresented
        )
        switch kind {
        case .filed:
            if let project = meeting.project { return .filed(project) }
            return .hidden
        case .suggested:
            if let suggestion { return .suggested(suggestion) }
            return .hidden
        case .add: return .add
        case .hidden: return .hidden
        }
    }

    var body: some View {
        content
            // The morph from suggestion to filed chip, or back to Add to Project on dismissal.
            // Without an animation the transition does not run, which is the Reduce Motion case.
            .transition(.blurReplace)
            .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: meeting.project?.id)
            .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: meeting.suggestedProjectID)
            .popover(isPresented: $isPickerPresented, arrowEdge: .bottom) {
                ProjectPickerPopover(meeting: meeting)
            }
    }

    @ViewBuilder private var content: some View {
        switch appearance {
        case .filed(let project):
            Button { isPickerPresented = true } label: {
                ChipLabel(title: project.name) {
                    Image(systemName: project.symbol)
                        .foregroundStyle(ProjectGlyphStyle(color: project.color))
                }
                .background(project.color.color.opacity(0.14), in: .capsule)
            }
            .buttonStyle(ChipButtonStyle())
            .help("Choose a project for this meeting")
            .accessibilityLabel("Project: \(project.name)")
            .accessibilityHint("Moves the meeting to a different project")
        case .suggested(let project):
            SuggestionChip(
                project: project,
                explanation: model.suggestionExplanation(for: meeting),
                accept: { commands.move(meeting, project.id) },
                dismiss: { model.dismissSuggestion(for: meeting) },
                choose: { isPickerPresented = true }
            )
        case .add:
            Button { isPickerPresented = true } label: {
                ChipLabel(title: String(localized: "Add to Project")) {
                    Image(systemName: "folder.badge.plus")
                }
                .foregroundStyle(.secondary)
                .overlay(Capsule().strokeBorder(.separator))
            }
            .buttonStyle(ChipButtonStyle())
            .help("Add this meeting to a project")
        case .hidden:
            EmptyView()
        }
    }
}

/// "Add to Apollo" in the intelligence gradient, with a small x. Quiet on purpose: a tint and a
/// hairline rim rather than the animated glow, which stays for the model working. Accepting
/// is the whole chip; the x is its own control so it can be focused and read separately.
struct SuggestionChip: View {
    let project: Project
    let explanation: String?
    let accept: () -> Void
    let dismiss: () -> Void
    /// The manual picker, for when the guess is wrong but the meeting does belong somewhere.
    let choose: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 0) {
            Button(action: accept) {
                Label {
                    Text("Add to \(project.name)")
                        .lineLimit(1)
                } icon: {
                    Image(systemName: "sparkles")
                        .foregroundStyle(IntelligencePalette.linear)
                        .accessibilityHidden(true)
                }
                .font(.callout)
                .padding(.leading, 9)
                .padding(.trailing, 4)
                .padding(.vertical, 3)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Add to \(project.name)")
            .accessibilityHint(explanation ?? "")
            .accessibilityAction(named: "Dismiss Suggestion", dismiss)
            .accessibilityAction(named: "Choose Another Project", choose)

            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 16, height: 16)
                    .padding(.trailing, 5)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("Dismiss this suggestion")
            .accessibilityLabel("Dismiss suggestion")
        }
        .background(IntelligencePalette.linear.opacity(isHovered ? 0.22 : 0.14), in: .capsule)
        .overlay(Capsule().strokeBorder(IntelligencePalette.linear.opacity(0.45), lineWidth: 0.5))
        .onHover { isHovered = $0 }
        .help(explanation ?? String(localized: "Add this meeting to \(project.name)"))
        .contextMenu {
            Button("Choose Another Project…", action: choose)
            Button("Dismiss Suggestion", action: dismiss)
        }
    }
}

private struct ChipLabel<Icon: View>: View {
    let title: String
    @ViewBuilder var icon: Icon

    var body: some View {
        Label {
            Text(title)
                .lineLimit(1)
        } icon: {
            icon
        }
        .font(.callout)
        .padding(.horizontal, 9)
        .padding(.vertical, 3)
        .contentShape(.capsule)
    }
}

/// Plain, but dims on press and shades on hover so it reads as clickable.
private struct ChipButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HoverCapsule(isPressed: configuration.isPressed) { configuration.label }
    }
}

private struct HoverCapsule<Content: View>: View {
    let isPressed: Bool
    @ViewBuilder var content: Content
    @State private var isHovered = false

    var body: some View {
        content
            .background(isHovered ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: .capsule)
            .opacity(isPressed ? 0.6 : 1)
            .onHover { isHovered = $0 }
    }
}

/// Type to filter the projects, Return files the meeting in the highlighted one. A name that
/// no project has yet can be created and filed in one go. Modelled on `SpeakerRenamePopover`.
struct ProjectPickerPopover: View {
    let meeting: Meeting

    @Environment(AppModel.self) private var model
    @Environment(\.meetingCommands) private var commands
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \Project.name) private var projects: [Project]
    @State private var query: String
    @State private var highlighted = 0
    @FocusState private var isFieldFocused: Bool

    /// `query` is for previews of what typing shows.
    init(meeting: Meeting, query: String = "") {
        self.meeting = meeting
        _query = State(initialValue: query)
    }

    var body: some View {
        let rows = ProjectPicking.rows(
            projects: projects.map { ($0.id, $0.name) },
            query: query,
            isFiled: meeting.project != nil
        )
        VStack(alignment: .leading, spacing: 8) {
            TextField("Project", text: $query, prompt: Text(projects.isEmpty ? "New Project Name" : "Find or Create a Project"))
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .focused($isFieldFocused)
                .onSubmit {
                    if rows.indices.contains(highlighted) { pick(rows[highlighted]) }
                }
                .onExitCommand { dismiss() }
                .onKeyPress(.downArrow) {
                    highlighted = min(highlighted + 1, rows.count - 1)
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    highlighted = max(highlighted - 1, 0)
                    return .handled
                }
                .accessibilityLabel("Project name")
            if !rows.isEmpty {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(rows.enumerated()), id: \.element) { index, row in
                        rowView(row, isHighlighted: index == highlighted)
                            .onHover { if $0 { highlighted = index } }
                    }
                }
            }
        }
        .frame(width: 250)
        .padding(12)
        .onAppear { isFieldFocused = true }
        .onChange(of: query) { highlighted = 0 }
    }

    @ViewBuilder
    private func rowView(_ row: ProjectPicking.Row, isHighlighted: Bool) -> some View {
        switch row {
        case .project(let id):
            if let project = projects.first(where: { $0.id == id }) {
                PickerRow(isHighlighted: isHighlighted, isChecked: meeting.project?.id == id, action: { pick(row) }) {
                    Label {
                        Text(project.name)
                    } icon: {
                        Image(systemName: project.symbol)
                            .foregroundStyle(ProjectGlyphStyle(color: project.color))
                            .frame(width: Self.iconWidth)
                    }
                }
                .accessibilityLabel(project.name)
                .accessibilityAddTraits(meeting.project?.id == id ? .isSelected : [])
            }
        case .create(let name):
            PickerRow(isHighlighted: isHighlighted, isChecked: false, action: { pick(row) }) {
                Label {
                    Text("Create \u{201C}\(name)\u{201D}")
                } icon: {
                    Image(systemName: "plus.circle").frame(width: Self.iconWidth)
                }
            }
            .accessibilityHint("Creates the project and adds the meeting to it")
        case .remove:
            PickerRow(isHighlighted: isHighlighted, isChecked: false, action: { pick(row) }) {
                Label {
                    Text("Remove from Project")
                } icon: {
                    Image(systemName: "folder.badge.minus").frame(width: Self.iconWidth)
                }
                .foregroundStyle(.secondary)
            }
        }
    }

    /// Symbols differ in width, and the names should line up like in a menu.
    private static let iconWidth: CGFloat = 20

    private func pick(_ row: ProjectPicking.Row) {
        switch row {
        case .project(let id):
            commands.move(meeting, id)
        case .create(let name):
            let project = model.createProject(name: name)
            commands.move(meeting, project.id)
        case .remove:
            commands.move(meeting, nil)
        }
        dismiss()
    }
}

/// One row of the picker. Highlights like a menu item, since the list behaves like one.
private struct PickerRow<Content: View>: View {
    let isHighlighted: Bool
    let isChecked: Bool
    let action: () -> Void
    @ViewBuilder var content: Content

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                content
                    .lineLimit(1)
                Spacer(minLength: 4)
                if isChecked {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isHighlighted ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 6))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

#if DEBUG
#Preview("Chip, filed") {
    @Previewable @State var model = AppModel.preview(samples: true)
    @Previewable @State var isPresented = false
    ProjectChip(meeting: model.previewMeeting("Design Review"), isPickerPresented: $isPresented)
        .padding()
        .environment(model)
        .modelContainer(model.container)
}

#Preview("Chip, suggested, light") {
    @Previewable @State var model = AppModel.preview(samples: true)
    @Previewable @State var isPresented = false
    ProjectChip(meeting: model.previewMeeting("Voice Note"), isPickerPresented: $isPresented)
        .padding()
        .environment(model)
        .modelContainer(model.container)
        .preferredColorScheme(.light)
}

#Preview("Chip, suggested, dark") {
    @Previewable @State var model = AppModel.preview(samples: true)
    @Previewable @State var isPresented = false
    ProjectChip(meeting: model.previewMeeting("Voice Note"), isPickerPresented: $isPresented)
        .padding()
        .environment(model)
        .modelContainer(model.container)
        .preferredColorScheme(.dark)
}

#Preview("Chip, add") {
    @Previewable @State var model = AppModel.preview(samples: true) {
        $0.previewMeeting("Voice Note").suggestedProjectID = nil
    }
    @Previewable @State var isPresented = false
    ProjectChip(meeting: model.previewMeeting("Voice Note"), isPickerPresented: $isPresented)
        .padding()
        .environment(model)
        .modelContainer(model.container)
}

#Preview("Chip, all colors") {
    @Previewable @State var model = AppModel.preview(samples: true) { model in
        for color in ProjectColor.presets {
            let meeting = Meeting(title: color.storedValue)
            model.context.insert(meeting)
            meeting.project = model.createProject(name: color.storedValue.capitalized, color: color, symbol: "star")
        }
    }
    @Previewable @State var isPresented = false
    VStack(alignment: .leading, spacing: 6) {
        ForEach(ProjectColor.presets, id: \.self) { color in
            ProjectChip(meeting: model.previewMeeting(color.storedValue), isPickerPresented: $isPresented)
        }
    }
    .padding()
    .environment(model)
    .modelContainer(model.container)
}

#Preview("Picker") {
    @Previewable @State var model = AppModel.preview(samples: true)
    ProjectPickerPopover(meeting: model.previewMeeting("Design Review"))
        .environment(model)
        .modelContainer(model.container)
}

#Preview("Picker, typing") {
    @Previewable @State var model = AppModel.preview(samples: true)
    ProjectPickerPopover(meeting: model.previewMeeting("Voice Note"), query: "Fin")
        .environment(model)
        .modelContainer(model.container)
}

#Preview("Picker, no projects") {
    @Previewable @State var model = AppModel.preview { $0.context.insert(Meeting(title: "Weekly Sync")) }
    ProjectPickerPopover(meeting: model.previewMeeting("Weekly Sync"))
        .environment(model)
        .modelContainer(model.container)
}
#endif
