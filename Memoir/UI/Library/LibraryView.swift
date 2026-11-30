import AppKit
import SwiftData
import SwiftUI

struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.calendar) private var calendar
    @Query(sort: \Meeting.startDate, order: .reverse) private var meetings: [Meeting]
    @Query(sort: \Project.name) private var projects: [Project]

    @State private var sidebarSelection: SidebarItem
    @State private var columnVisibility = NavigationSplitViewVisibility.automatic
    @State private var newProject: NewProjectRequest?
    /// Every way into the summary instructions ends here, so the window shows one sheet at
    /// most whether it was the sidebar, the File menu or a summary that asked.
    @State private var instructionsTarget: SummaryInstructionsTarget?
    @AppStorage("meetingsLayout") private var meetingsLayout: MeetingsLayout = .list
    @State private var selectedID: UUID?
    @State private var searchText = ""
    @State private var selectedDay = Date.now

    @State private var renameTarget: Meeting?
    @State private var renameDraft = ""
    @State private var deleteTarget: Meeting?
    @State private var exportDocument = MarkdownDocument(text: "")
    @State private var exportName = ""
    @State private var isExporting = false
    @State private var exportError: String?

    /// The arguments are for previews. The app always opens on All Meetings.
    init(sidebar: SidebarItem = .meetings, namingNewProject: Bool = false) {
        _sidebarSelection = State(initialValue: sidebar)
        _newProject = State(initialValue: namingNewProject ? NewProjectRequest() : nil)
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            LibrarySidebar(
                selection: $sidebarSelection,
                newProject: $newProject,
                editSummaryInstructions: { instructionsTarget = .project($0.id) }
            ) { ids, project in
                for meeting in ids.compactMap(model.meeting(with:)) {
                    move(meeting, to: project)
                }
            }
            .navigationSplitViewColumnWidth(min: 160, ideal: 190, max: 240)
        } content: {
            contentColumn
                .navigationSplitViewColumnWidth(min: 300, ideal: 340, max: 480)
        } detail: {
            detail
        }
        .frame(minWidth: 860, minHeight: 520)
        .environment(\.meetingCommands, commands)
        .focusedSceneValue(\.libraryActions, LibraryActions(
            newProject: { startNewProject() },
            editSummaryInstructions: { instructionsTarget = $0 },
            selectedProject: selectedProject.map(ProjectMenuItem.init),
            summariesEnabled: model.settings.intelligenceProvider != .off
        ))
        .sheet(item: $instructionsTarget) { target in
            SummaryInstructionsSheet(target: target)
        }
        .onAppear(perform: applyPendingSelection)
        .onChange(of: model.librarySelection) { applyPendingSelection() }
        .onChange(of: model.libraryAskRequested, initial: true) { _, requested in
            guard requested else { return }
            sidebarSelection = .ask
            model.libraryAskRequested = false
        }
        .onChange(of: sidebarSelection) { _, item in
            // Like switching mailboxes in Mail: a meeting that isn't in the project stays
            // behind instead of lingering in the detail column.
            guard case .project(let id) = item, let selectedID,
                  model.meeting(with: selectedID)?.project?.id != id else { return }
            self.selectedID = nil
        }
        .onChange(of: projects.map(\.id)) { _, ids in
            if case .project(let id) = sidebarSelection, !ids.contains(id) { sidebarSelection = .meetings }
            if case .project(let id) = instructionsTarget, !ids.contains(id) { instructionsTarget = nil }
        }
        .onChange(of: meetingsLayout) { _, layout in
            if layout == .calendar { revealSelectionInCalendar() }
        }
        .onChange(of: meetings.map(\.id)) { _, ids in
            if let selectedID, !ids.contains(selectedID) { self.selectedID = nil }
            // Here rather than in the column, which only sees one project's meetings and would
            // throw out the cached texts of all the others.
            MeetingGrouping.searchTexts.prune(keeping: Set(ids))
        }
        .alert("Rename Meeting", isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })) {
            TextField("Title", text: $renameDraft)
            Button("Rename") {
                if let renameTarget { model.rename(renameTarget, to: renameDraft) }
                renameTarget = nil
            }
            Button("Cancel", role: .cancel) { renameTarget = nil }
        }
        .confirmationDialog(
            "Delete this meeting?",
            isPresented: Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } }),
            titleVisibility: .visible,
            presenting: deleteTarget
        ) { meeting in
            Button("Delete \"\(meeting.title)\"", role: .destructive) {
                if selectedID == meeting.id { selectedID = selectionAfterRemoving(meeting) }
                model.delete(meeting)
            }
        } message: { _ in
            Text("The recording, transcript and summary are permanently deleted.")
        }
        .fileExporter(
            isPresented: $isExporting,
            document: exportDocument,
            contentType: MarkdownDocument.markdownType,
            defaultFilename: exportName
        ) { result in
            if case .failure(let error) = result, (error as? CocoaError)?.code != .userCancelled {
                exportError = error.localizedDescription
            }
        }
        .alert("Couldn't Export Meeting", isPresented: Binding(get: { exportError != nil }, set: { if !$0 { exportError = nil } })) {
            Button("OK", role: .cancel) { exportError = nil }
        } message: {
            Text(exportError ?? "")
        }
    }

    // MARK: - Columns

    /// The project selected in the sidebar, if it still exists.
    private var selectedProject: Project? {
        guard case .project(let id) = sidebarSelection else { return nil }
        return projects.first { $0.id == id }
    }

    /// What the content column lists: everything, or the selected project's meetings.
    private var scopedMeetings: [Meeting] {
        guard let project = selectedProject else { return meetings }
        return meetings.filter { $0.project?.id == project.id }
    }

    @ViewBuilder
    private var contentColumn: some View {
        switch sidebarSelection {
        case .meetings, .project:
            // One branch for both, so search and layout carry over when switching projects.
            let project = selectedProject
            MeetingsColumn(
                meetings: scopedMeetings,
                title: project?.name ?? String(localized: "All Meetings"),
                emptyState: project.map { .project(named: $0.name, symbol: $0.symbol) } ?? .noRecordings,
                layout: $meetingsLayout,
                selection: $selectedID,
                searchText: $searchText,
                selectedDay: $selectedDay
            )
            .environment(\.showsMeetingProject, project == nil)
        case .ask:
            ContentUnavailableView(
                "Ask Memoir",
                systemImage: "sparkles",
                description: Text("Ask questions across all of your meetings. Answers are generated on this Mac.")
            )
        }
    }

    @ViewBuilder
    private var detail: some View {
        if sidebarSelection == .ask {
            ChatView(scope: .library, onSeek: nil)
                .navigationTitle("Ask Memoir")
        } else if let selectedID, let meeting = meetings.first(where: { $0.id == selectedID }) {
            MeetingDetailView(meeting: meeting)
                .id(meeting.id)
        } else if let project = selectedProject {
            projectDetail(project)
        } else {
            noMeetingSelected
        }
    }

    /// The detail column of a project with no meeting open. It belongs to the project as a
    /// whole, the way Ask Memoir has the column for the whole library.
    @ViewBuilder
    private func projectDetail(_ project: Project) -> some View {
        if project.meetings.isEmpty {
            // A composer here could only ever answer that there is nothing to go on. The content
            // column already says how to file meetings, so this stays plain.
            ContentUnavailableView(
                "Nothing to Ask Yet",
                systemImage: "sparkles",
                description: Text("Once \(project.name) has meetings, you can ask questions about them here.")
            )
            .navigationTitle("Ask \(project.name)")
            .toolbar { emptyProjectToolbar(project) }
        } else {
            ChatView(scope: .project(project.id), projectName: project.name, onSeek: nil)
                .navigationTitle("Ask \(project.name)")
        }
    }

    /// The same toolbar as the project chat, so the column keeps its toolbar section. A
    /// conversation from before the last meeting was moved out can still be cleared.
    @ToolbarContentBuilder
    private func emptyProjectToolbar(_ project: Project) -> some ToolbarContent {
        let chat = model.chat(for: .project(project.id))
        ToolbarItem(placement: .primaryAction) {
            Button("New Conversation", systemImage: "square.and.pencil", action: chat.clear)
                .keyboardShortcut("k", modifiers: .command)
                .help("Start a new conversation. The current one is cleared.")
                .disabled(chat.messages.isEmpty && !chat.isResponding)
        }
    }

    private var noMeetingSelected: some View {
        ContentUnavailableView("No Meeting Selected", systemImage: "waveform", description: Text("Choose a meeting to see its summary and transcript."))
            .toolbar { placeholderToolbar }
    }

    /// Mirrors the meeting actions in a disabled state, like Mail does with no message selected.
    /// Without any detail items the window has no toolbar section for this column, so the
    /// content column's items get pushed to the trailing edge until a meeting is opened.
    @ToolbarContentBuilder
    private var placeholderToolbar: some ToolbarContent {
        ToolbarItemGroup {
            Group {
                Button("Share", systemImage: "square.and.arrow.up") {}
                Button("More", systemImage: "ellipsis") {}
            }
            .disabled(true)
        }
    }

    // MARK: - Actions

    private var commands: MeetingCommands {
        MeetingCommands(
            rename: { meeting in
                renameDraft = meeting.title
                renameTarget = meeting
            },
            export: { meeting in
                exportDocument = MarkdownDocument(text: MeetingExporter.markdown(for: meeting))
                exportName = MeetingExporter.fileName(for: meeting.title)
                isExporting = true
            },
            reveal: { meeting in
                let folder = RecordingFiles.folder(for: meeting.id)
                if let url = meeting.audioURL, FileManager.default.fileExists(atPath: url.path) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } else if FileManager.default.fileExists(atPath: folder.path) {
                    NSWorkspace.shared.open(folder)
                } else {
                    NSWorkspace.shared.open(RecordingFiles.baseDirectory)
                }
            },
            delete: { meeting in
                guard model.activeMeetingID != meeting.id else { return }
                deleteTarget = meeting
            },
            move: { meeting, projectID in
                move(meeting, to: projectID.flatMap(model.project(with:)))
            },
            newProject: { meeting in startNewProject(filing: meeting) },
            summaryInstructions: { meeting in
                if let project = meeting.project, project.summaryInstructions != nil {
                    instructionsTarget = .project(project.id)
                } else {
                    instructionsTarget = .general
                }
            },
            projects: projects.map(ProjectMenuItem.init)
        )
    }

    /// Files the meeting. When that takes it out of the project on screen, the selection moves
    /// on to the next row as if it had been deleted.
    private func move(_ meeting: Meeting, to project: Project?) {
        if let shown = selectedProject, selectedID == meeting.id,
           meeting.project?.id == shown.id, project?.id != shown.id {
            selectedID = selectionAfterRemoving(meeting)
        }
        model.assign(meeting, to: project)
    }

    private func startNewProject(filing meeting: Meeting? = nil) {
        // The name is typed in the sidebar, so it has to be on screen.
        columnVisibility = .all
        newProject = NewProjectRequest(meetingID: meeting?.id)
    }

    /// The row that takes over the selection, like in Mail and Notes. Limited to what the
    /// column currently shows.
    private func selectionAfterRemoving(_ meeting: Meeting) -> UUID? {
        var visible = scopedMeetings.filter { MeetingGrouping.matches($0, query: searchText) }
        if meetingsLayout == .calendar {
            visible = visible.filter { calendar.isDate($0.startDate, inSameDayAs: selectedDay) }
        }
        return LibraryNavigation.neighbor(of: meeting.id, in: visible.map(\.id))
    }

    private func applyPendingSelection() {
        guard let id = model.librarySelection else { return }
        sidebarSelection = .meetings
        searchText = ""
        selectedID = id
        if meetingsLayout == .calendar { revealSelectionInCalendar() }
        model.librarySelection = nil
    }

    /// Moves the calendar to the selected meeting's day, so the highlighted row is actually on screen.
    private func revealSelectionInCalendar() {
        guard let selectedID else { return }
        // A recording that just started may not have reached the query yet, and it is today's.
        let start = meetings.first(where: { $0.id == selectedID })?.startDate ?? .now
        selectedDay = calendar.startOfDay(for: start)
    }
}

#if DEBUG
#Preview("Library") {
    @Previewable @State var model = AppModel.preview(samples: true)
    LibraryView()
        .environment(model)
        .modelContainer(model.container)
        .frame(width: 1080, height: 700)
}

#Preview("Selected meeting") {
    @Previewable @State var model = AppModel.preview(samples: true) {
        $0.librarySelection = $0.previewMeeting("Design Review").id
    }
    LibraryView()
        .environment(model)
        .modelContainer(model.container)
        .frame(width: 1080, height: 700)
}

// A private defaults suite so this layout choice doesn't leak into the other previews.
#Preview("Selected meeting, calendar") {
    @Previewable @State var model = AppModel.preview(samples: true) {
        $0.librarySelection = $0.previewMeeting("Design Review").id
    }
    let defaults: UserDefaults = {
        let defaults = UserDefaults(suiteName: "MemoirPreview.CalendarLayout") ?? .standard
        defaults.set(MeetingsLayout.calendar.rawValue, forKey: "meetingsLayout")
        return defaults
    }()
    LibraryView()
        .defaultAppStorage(defaults)
        .environment(model)
        .modelContainer(model.container)
        .frame(width: 1080, height: 700)
}

#Preview("Project selected") {
    @Previewable @State var model = AppModel.preview(samples: true)
    LibraryView(sidebar: .project(model.previewMeeting("Design Review").project!.id))
        .environment(model)
        .modelContainer(model.container)
        .frame(width: 1080, height: 700)
}

#Preview("Empty project") {
    @Previewable @State var model = AppModel.preview(samples: true) {
        $0.createProject(name: "Apollo", symbol: "airplane")
    }
    let apollo = (try? model.context.fetch(FetchDescriptor<Project>(predicate: #Predicate { $0.name == "Apollo" })))?.first
    LibraryView(sidebar: apollo.map { .project($0.id) } ?? .meetings)
        .environment(model)
        .modelContainer(model.container)
        .frame(width: 1080, height: 700)
}

#Preview("Naming a new project") {
    @Previewable @State var model = AppModel.preview(samples: true)
    LibraryView(namingNewProject: true)
        .environment(model)
        .modelContainer(model.container)
        .frame(width: 1080, height: 700)
}

#Preview("No projects") {
    @Previewable @State var model = AppModel.preview(samples: true) { model in
        for project in (try? model.context.fetch(FetchDescriptor<Project>())) ?? [] {
            model.deleteProject(project)
        }
    }
    LibraryView()
        .environment(model)
        .modelContainer(model.container)
        .frame(width: 1080, height: 700)
}

#Preview("While recording") {
    @Previewable @State var model = AppModel.preview(samples: true) {
        let live = Meeting(title: "Weekly Sync", startDate: .now.addingTimeInterval(-600))
        $0.simulateRecording(live, lines: Meeting.sampleLines)
        $0.librarySelection = live.id
    }
    LibraryView()
        .environment(model)
        .modelContainer(model.container)
        .frame(width: 1080, height: 700)
}

#Preview("Empty") {
    @Previewable @State var model = AppModel.preview()
    LibraryView()
        .environment(model)
        .modelContainer(model.container)
        .frame(width: 1080, height: 700)
}
#endif
