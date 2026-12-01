import SwiftUI

/// The meeting in the key window, published by `MeetingDetailView` for the menu commands.
struct FocusedMeeting {
    let meeting: Meeting
    /// Being recorded or still being saved, so it cannot be deleted.
    let isActive: Bool
    let commands: MeetingCommands
    let tab: Binding<MeetingDetailView.Tab>
    /// Focuses the title field. Titles are edited inline, not in a sheet.
    let rename: () -> Void
    /// Shows the transcript and puts the cursor in its find field.
    let find: () -> Void
    /// Shows the transcript and opens the card for naming its speakers. Nil when no speakers
    /// were told apart.
    let nameSpeakers: (() -> Void)?
    /// Opens the project picker on the header chip.
    let chooseProject: () -> Void
    /// The project Memoir proposes, nil when the meeting is filed or nothing fits.
    let suggestion: ProjectMenuItem?

    /// The projects for the Move to Project menu.
    var projects: [ProjectMenuItem] { commands.projects }
}

extension FocusedValues {
    @Entry var focusedMeeting: FocusedMeeting?
}

/// Meeting and View menu commands. The shortcuts live here so they work regardless of what
/// the toolbar shows.
struct MeetingMenuCommands: Commands {
    @FocusedValue(\.focusedMeeting) private var focused

    var body: some Commands {
        CommandGroup(before: .toolbar) {
            ForEach(MeetingDetailView.Tab.allCases) { tab in
                Button(LocalizedStringKey(tab.rawValue)) { focused?.tab.wrappedValue = tab }
                    .keyboardShortcut(tab.shortcut, modifiers: .command)
                    .disabled(focused == nil)
            }
            Divider()
        }

        CommandGroup(after: .textEditing) {
            Button("Find in Transcript") { focused?.find() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(focused == nil)
        }

        CommandMenu("Meeting") {
            Button("Rename") { focused?.rename() }
                .disabled(focused == nil)
            Button("Name Speakers…") { focused?.nameSpeakers?() }
                .disabled(focused?.nameSpeakers == nil)
            Button("Export as Markdown…") {
                if let focused { focused.commands.export(focused.meeting) }
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(focused == nil)
            Button("Reveal in Finder") {
                if let focused { focused.commands.reveal(focused.meeting) }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(focused == nil)
            Divider()
            if let focused {
                MoveToProjectMenu(meeting: focused.meeting, commands: focused.commands, suggestion: focused.suggestion)
            } else {
                Menu("Move to Project") {}
                    .disabled(true)
            }
            // Mail's shortcut for Move to Predicted Mailbox.
            Button("Add to Suggested Project") {
                if let focused, let suggestion = focused.suggestion {
                    focused.commands.move(focused.meeting, suggestion.id)
                }
            }
            .keyboardShortcut("m", modifiers: [.command, .control])
            .disabled(focused?.suggestion == nil)
            // Not "Move to Project…" as well, which would sit right under the submenu of the
            // same name.
            Button("Choose Project…") { focused?.chooseProject() }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(focused == nil)
            Divider()
            // No shortcut: Command-Delete has to keep deleting to the start of the line in text fields.
            // The Delete key works in the list.
            Button("Delete Meeting…") {
                if let focused { focused.commands.delete(focused.meeting) }
            }
            .disabled(focused == nil || focused?.isActive == true)
        }
    }
}

/// File menu commands of the library window.
struct LibraryMenuCommands: Commands {
    @FocusedValue(\.libraryActions) private var library

    var body: some Commands {
        // The library is a single Window, so there is no New Window item to keep.
        CommandGroup(replacing: .newItem) {
            Button("New Project") { library?.newProject() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(library == nil)
            Divider()
            Button("Summary Instructions…") { library?.editSummaryInstructions(.general) }
                .disabled(library?.summariesEnabled != true)
            Button(projectInstructionsTitle) {
                if let library, let project = library.selectedProject {
                    library.editSummaryInstructions(.project(project.id))
                }
            }
            .disabled(library?.selectedProject == nil || library?.summariesEnabled != true)
        }
    }

    /// Names the project, like Finder's Open "Name" items, so it is clear which one the item
    /// applies to next to the general one.
    private var projectInstructionsTitle: String {
        if let project = library?.selectedProject {
            String(localized: "Summary Instructions for \u{201C}\(project.name)\u{201D}…")
        } else {
            String(localized: "Summary Instructions for Project…")
        }
    }
}
