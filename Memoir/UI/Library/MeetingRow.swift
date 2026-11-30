import SwiftData
import SwiftUI

struct MeetingRow: View {
    let meeting: Meeting
    /// Whether the list shows this row highlighted. `backgroundProminence` stays standard in
    /// these inset lists (only sidebar-style lists set it), so the list says so.
    var isSelected = false
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.showsMeetingProject) private var showsProject

    private var isRecording: Bool { model.recordingMeetingID == meeting.id }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            MeetingIcon(bundleID: meeting.sourceAppBundleID, size: 30)
                .overlay(alignment: .bottomTrailing) {
                    if isRecording {
                        Image(systemName: "record.circle.fill")
                            .font(.system(size: 12))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .red)
                            .symbolEffect(.pulse, options: .repeating, isActive: !reduceMotion)
                            .background(.background, in: .circle)
                            .offset(x: 3, y: 3)
                            .accessibilityLabel("Recording")
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .animation(.smooth(duration: 0.25), value: isRecording)
            text
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(meeting.title)
                .font(.headline)
                .lineLimit(1)
            HStack(spacing: 4) {
                Text(details)
                    .layoutPriority(1)
                if showsProject, let project = meeting.project {
                    projectLabel(project)
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            if let overview = meeting.summary?.overview, !overview.isEmpty {
                Text(overview)
                    .font(.subheadline)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
    }

    /// The name and not just the glyph, which says little without hovering. It sits at the end
    /// of the details line so the title keeps the full width, and its name truncates before the
    /// time does.
    private func projectLabel(_ project: Project) -> some View {
        HStack(spacing: 4) {
            Text(verbatim: "\u{00B7}")
            Image(systemName: project.symbol)
                // On the selected row it takes the row's own secondary colour, as the text does,
                // since a project colour can vanish against the selection.
                .foregroundStyle(isSelected ? AnyShapeStyle(.secondary) : AnyShapeStyle(ProjectGlyphStyle(color: project.color)))
            Text(project.name)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("In \(project.name)")
    }

    private var details: String {
        var parts = [meeting.startDate.formatted(date: .omitted, time: .shortened)]
        if isRecording {
            parts.append(String(localized: "Recording"))
        } else if meeting.duration > 0 {
            parts.append(LibraryFormat.length(meeting.duration))
        }
        if let app = meeting.sourceAppName, !app.isEmpty {
            parts.append(app)
        }
        return parts.joined(separator: " \u{00B7} ")
    }
}

private struct MeetingActionsModifier: ViewModifier {
    let meeting: Meeting
    @Environment(\.meetingCommands) private var commands
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        let canDelete = model.activeMeetingID != meeting.id
        content
            // Onto a project in the sidebar. A custom type, so only those drop targets react.
            .draggable(MeetingDragItem(meetingID: meeting.id))
            .contextMenu {
                // No ellipsis: the title is edited in place, nothing further is asked.
                Button("Rename") { commands.rename(meeting) }
                Button("Reveal in Finder") { commands.reveal(meeting) }
                Button("Export as Markdown…") { commands.export(meeting) }
                MoveToProjectMenu(meeting: meeting, commands: commands, suggestion: model.suggestedProject(for: meeting).map(ProjectMenuItem.init))
                Divider()
                Button("Delete…", role: .destructive) { commands.delete(meeting) }
                    .disabled(!canDelete)
            }
            .swipeActions(edge: .trailing) {
                Button("Delete", systemImage: "trash", role: .destructive) { commands.delete(meeting) }
                    .disabled(!canDelete)
            }
            .swipeActions(edge: .leading) {
                Button("Rename", systemImage: "pencil") { commands.rename(meeting) }
                    .tint(.accentColor)
            }
    }
}

extension EnvironmentValues {
    /// Under All Meetings each row names its project. Inside a project that would only repeat
    /// the sidebar selection.
    @Entry var showsMeetingProject = false
}

extension View {
    func meetingActions(for meeting: Meeting) -> some View {
        modifier(MeetingActionsModifier(meeting: meeting))
    }
}

#if DEBUG
// VStack because a plain List of these rows crashes the canvas. The list, calendar and
// library previews show them in a real List.
#Preview("Rows") {
    @Previewable @State var model = AppModel.preview(samples: true) {
        let live = Meeting(title: "Weekly Sync", startDate: .now.addingTimeInterval(-600))
        live.sourceAppName = "FaceTime"
        live.sourceAppBundleID = "com.apple.FaceTime"
        $0.simulateRecording(live)
    }
    QueriedMeetings { meetings in
        VStack(alignment: .leading, spacing: 12) {
            ForEach(meetings) { MeetingRow(meeting: $0) }
        }
        .padding()
    }
    .environment(\.showsMeetingProject, true)
    .environment(model)
    .modelContainer(model.container)
    .frame(width: 340, alignment: .leading)
}
#endif
