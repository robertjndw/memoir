import SwiftUI

/// Actions that need window-level UI (confirmation, save panel), supplied by `LibraryView`.
struct MeetingCommands {
    /// Selects the meeting and focuses its title in the detail column. Titles are only ever
    /// edited there, so a row's Rename behaves like the Meeting menu's.
    var rename: (Meeting) -> Void = { _ in }
    var export: (Meeting) -> Void = { _ in }
    var reveal: (Meeting) -> Void = { _ in }
    var delete: (Meeting) -> Void = { _ in }
    /// Files the meeting in the project with this ID, or takes it out of its project for nil.
    /// Goes through the library so the selection can move on when the meeting leaves the
    /// project being shown.
    var move: (Meeting, UUID?) -> Void = { _, _ in }
    /// Starts naming a new project in the sidebar. With a meeting, it is filed there once the
    /// name is committed.
    var newProject: (Meeting?) -> Void = { _ in }
    /// Opens the instructions this meeting's summary is written with: its project's own, or
    /// the general ones.
    var summaryInstructions: (Meeting) -> Void = { _ in }
    /// Every project, for the Move to Project menus. A snapshot rather than models because the
    /// menu bar commands get this through `FocusedMeeting` and cannot query the store.
    var projects: [ProjectMenuItem] = []
}

extension EnvironmentValues {
    @Entry var meetingCommands = MeetingCommands()
}
