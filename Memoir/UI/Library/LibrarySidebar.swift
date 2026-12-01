import SwiftData
import SwiftUI

/// What the library sidebar can select.
enum SidebarItem: Hashable {
    case meetings
    case ask
    case project(UUID)
}

/// A project waiting for its name in the sidebar.
struct NewProjectRequest: Equatable {
    /// Filed in the new project once it is named, when it was started from a Move to Project
    /// menu.
    var meetingID: UUID?
}

/// Library actions for the menu bar that work with or without an open meeting.
struct LibraryActions {
    let newProject: () -> Void
    let editSummaryInstructions: (SummaryInstructionsTarget) -> Void
    /// The project selected in the sidebar, for the File menu's project item.
    let selectedProject: ProjectMenuItem?
    /// False while the language model is off, as in Settings.
    let summariesEnabled: Bool
}

extension FocusedValues {
    @Entry var libraryActions: LibraryActions?
}

/// The source list: All Meetings, Ask Memoir and the projects, like the mailboxes in Mail.
struct LibrarySidebar: View {
    @Binding var selection: SidebarItem
    @Binding var newProject: NewProjectRequest?
    let editSummaryInstructions: (Project) -> Void
    /// Files the dragged meetings in a project.
    let file: (_ meetingIDs: [UUID], _ project: Project) -> Void

    @Environment(AppModel.self) private var model
    @Query(sort: \Project.name) private var projects: [Project]
    @State private var renamingID: UUID?
    @State private var editingID: UUID?
    @State private var deleteTarget: Project?

    var body: some View {
        List(selection: Binding(get: { selection }, set: { if let new = $0 { selection = new } })) {
            Label("All Meetings", systemImage: "waveform")
                .tag(SidebarItem.meetings)
            Label("Ask Memoir", systemImage: "sparkles")
                .tag(SidebarItem.ask)
            if !projects.isEmpty || newProject != nil {
                Section("Projects") {
                    ForEach(projects) { project in
                        projectRow(project)
                    }
                    if let request = newProject {
                        NewProjectRow(color: ProjectColor.next(avoiding: projects.map(\.color))) { name in
                            commitNewProject(named: name, for: request)
                        }
                    }
                }
            }
        }
        .navigationTitle("Memoir")
        .safeAreaBar(edge: .bottom, spacing: 0) {
            Button {
                newProject = NewProjectRequest()
            } label: {
                Label("New Project", systemImage: "plus.circle")
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("Create a project (Shift-Command-N)")
        }
        .task {
            // Reading the system's symbol list takes a few dozen milliseconds, which would
            // otherwise land on the main thread the first time Edit Project opens.
            Task.detached(priority: .utility) { _ = SymbolCatalog.shared }
        }
        .confirmationDialog(
            "Delete this project?",
            isPresented: Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } }),
            titleVisibility: .visible,
            presenting: deleteTarget
        ) { project in
            Button("Delete \"\(project.name)\"", role: .destructive) {
                if selection == .project(project.id) { selection = .meetings }
                model.deleteProject(project)
            }
        } message: { _ in
            Text("Its meetings stay in your library. The project's conversation is deleted.")
        }
    }

    private func projectRow(_ project: Project) -> some View {
        ProjectSidebarRow(
            project: project,
            isRenaming: renamingID == project.id,
            endRename: { name in
                if let name { model.updateProject(project, name: name) }
                renamingID = nil
            },
            drop: { ids in file(ids, project) }
        )
        .tag(SidebarItem.project(project.id))
        .contextMenu {
            Button("Rename") { renamingID = project.id }
            Button("Edit Project…") { editingID = project.id }
            Button("Summary Instructions…") { editSummaryInstructions(project) }
                .disabled(model.settings.intelligenceProvider == .off)
            Divider()
            Button("Delete Project…", role: .destructive) { deleteTarget = project }
        }
        .popover(
            isPresented: Binding(get: { editingID == project.id }, set: { if !$0 { editingID = nil } }),
            arrowEdge: .trailing
        ) {
            ProjectEditPopover(project: project)
        }
    }

    private func commitNewProject(named name: String?, for request: NewProjectRequest) {
        newProject = nil
        guard let name else { return }
        let project = model.createProject(name: name)
        if let meetingID = request.meetingID {
            file([meetingID], project)
        } else {
            selection = .project(project.id)
        }
    }
}

/// A project in the sidebar: its symbol in its colour, the name and how many meetings it has.
/// Meetings dragged from the list can be dropped on it.
private struct ProjectSidebarRow: View {
    let project: Project
    let isRenaming: Bool
    /// The new name, or nil when renaming was cancelled.
    let endRename: (String?) -> Void
    let drop: ([UUID]) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDropTarget = false

    var body: some View {
        Label {
            if isRenaming {
                ProjectNameField(initialName: project.name, placeholder: project.name, onEnd: endRename)
            } else {
                Text(project.name)
            }
        } icon: {
            Image(systemName: project.symbol)
                .foregroundStyle(ProjectGlyphStyle(color: project.color))
        }
        .badge(isRenaming ? 0 : project.meetings.count)
        .background {
            // The sidebar has no drop highlight of its own for custom drop targets, so this
            // stands in for the one Finder and Mail show on a folder under the pointer.
            RoundedRectangle(cornerRadius: 6)
                .fill(.tint.opacity(isDropTarget ? 0.25 : 0))
                .padding(.horizontal, -6)
                .padding(.vertical, -3)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isDropTarget)
        .dropDestination(for: MeetingDragItem.self) { items, _ in
            isDropTarget = false
            drop(items.map(\.meetingID))
        }
        .onDropSessionUpdated { session in
            switch session.phase {
            case .entering, .active: isDropTarget = true
            default: isDropTarget = false
            }
        }
    }
}

/// The row a new project is named in. Not part of the selection until it exists.
private struct NewProjectRow: View {
    let color: ProjectColor
    let onEnd: (String?) -> Void

    var body: some View {
        Label {
            ProjectNameField(initialName: "", placeholder: String(localized: "New Project"), onEnd: onEnd)
        } icon: {
            Image(systemName: Project.defaultSymbol)
                .foregroundStyle(ProjectGlyphStyle(color: color))
        }
    }
}

/// Inline name editing, as in Finder: Return or clicking elsewhere keeps the name, Escape or
/// an empty name leaves things as they were.
private struct ProjectNameField: View {
    let initialName: String
    let placeholder: String
    let onEnd: (String?) -> Void

    @State private var draft: String
    @State private var selection: TextSelection?
    @State private var hasEnded = false
    @FocusState private var isFocused: Bool

    init(initialName: String, placeholder: String, onEnd: @escaping (String?) -> Void) {
        self.initialName = initialName
        self.placeholder = placeholder
        self.onEnd = onEnd
        _draft = State(initialValue: initialName)
        // Selected so typing replaces the old name, as when renaming in Finder.
        _selection = State(initialValue: TextSelection(range: initialName.startIndex..<initialName.endIndex))
    }

    var body: some View {
        TextField("Project Name", text: $draft, selection: $selection, prompt: Text(placeholder))
            .textFieldStyle(.plain)
            .labelsHidden()
            .focused($isFocused)
            .onSubmit { end(keeping: true) }
            .onExitCommand { end(keeping: false) }
            .onChange(of: isFocused) { _, focused in
                if !focused { end(keeping: true) }
            }
            .task {
                // The row is not in the window yet on the first pass, and focus set then is lost.
                await Task.yield()
                isFocused = true
            }
            .accessibilityLabel("Project name")
    }

    private func end(keeping: Bool) {
        guard !hasEnded else { return }
        hasEnded = true
        let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        onEnd(keeping && !name.isEmpty ? name : nil)
    }
}

// No previews of the sidebar on its own: a sidebar List outside a split view crashes the
// canvas. The library previews show it, including while a project is being named.
