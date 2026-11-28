import SwiftData
import SwiftUI

/// A project as the menus show it.
struct ProjectMenuItem: Identifiable, Hashable {
    let id: UUID
    let name: String
    let symbol: String
    let color: ProjectColor

    init(_ project: Project) {
        id = project.id
        name = project.name
        symbol = project.symbol
        color = project.color
    }
}

/// The Move to Project submenu, shared by the row context menu, the More menu and the
/// Meeting menu. The current project carries the checkmark, like the mailbox in Mail's
/// Move To menu.
struct MoveToProjectMenu: View {
    let meeting: Meeting
    let commands: MeetingCommands
    /// What Memoir proposes for an unfiled meeting, listed first. Passed in because the menu bar
    /// commands cannot reach the model.
    var suggestion: ProjectMenuItem?
    /// For menus whose other items have icons.
    var systemImage: String?

    var body: some View {
        Menu {
            items
        } label: {
            if let systemImage {
                Label("Move to Project", systemImage: systemImage)
            } else {
                Text("Move to Project")
            }
        }
    }

    @ViewBuilder private var items: some View {
        if let suggestion {
            Button { commands.move(meeting, suggestion.id) } label: {
                Label("Suggested: \(suggestion.name)", systemImage: "sparkles")
            }
            Divider()
        }
        // An inline picker gives the checkmarks and their accessibility for free.
        Picker("Move to Project", selection: Binding(
            get: { meeting.project?.id },
            set: { commands.move(meeting, $0) }
        )) {
            ForEach(commands.projects) { project in
                Label(project.name, systemImage: project.symbol)
                    .tag(UUID?.some(project.id))
            }
            Text("None")
                .tag(UUID?.none)
        }
        .pickerStyle(.inline)
        .labelsHidden()
        Divider()
        Button("New Project…") { commands.newProject(meeting) }
    }
}

#if DEBUG
#Preview("Move to Project") {
    @Previewable @State var model = AppModel.preview(samples: true)
    QueriedProjects { projects in
        MoveToProjectMenu(
            meeting: model.previewMeeting("Design Review"),
            commands: MeetingCommands(projects: projects.map(ProjectMenuItem.init))
        )
        .fixedSize()
        .padding()
    }
    .environment(model)
    .modelContainer(model.container)
}
#endif
