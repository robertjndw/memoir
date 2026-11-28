import SwiftData
import SwiftUI

/// How the Meetings content column presents the library.
enum MeetingsLayout: String, CaseIterable, Identifiable {
    case list
    case calendar

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .list: "List"
        case .calendar: "Calendar"
        }
    }

    var symbol: String {
        switch self {
        case .list: "list.bullet"
        case .calendar: "calendar"
        }
    }
}

/// What the content column says when it has no meetings at all.
struct MeetingsEmptyState {
    var title: LocalizedStringResource
    var systemImage: String
    var description: LocalizedStringResource

    static let noRecordings = MeetingsEmptyState(
        title: "No Recordings",
        systemImage: "waveform",
        description: "Click the Memoir icon in the menu bar and choose Start Recording to capture your first meeting."
    )

    static func project(named name: String, symbol: String) -> MeetingsEmptyState {
        MeetingsEmptyState(
            title: "No Meetings in \(name)",
            systemImage: symbol,
            description: "Drag meetings onto \(name) in the sidebar, or use Move to Project."
        )
    }

    var view: some View {
        ContentUnavailableView {
            Label { Text(title) } icon: { Image(systemName: systemImage) }
        } description: {
            Text(description)
        }
    }
}

/// Content column for All Meetings and for a project: the meetings as a grouped list or a
/// month calendar.
struct MeetingsColumn: View {
    let meetings: [Meeting]
    let title: String
    var emptyState = MeetingsEmptyState.noRecordings
    @Binding var layout: MeetingsLayout
    @Binding var selection: UUID?
    @Binding var searchText: String
    @Binding var selectedDay: Date
    /// What the lists filter by. Trails `searchText` so typing doesn't rescan every transcript
    /// on each keystroke.
    @State private var query = ""

    var body: some View {
        // Both layouts stay inside one container so the search field and toolbar don't
        // reappear on every switch, and the crossfade has a stable parent to run in.
        ZStack {
            switch layout {
            case .list:
                MeetingListView(meetings: meetings, selection: $selection, searchText: query, emptyState: emptyState)
                    .transition(.opacity)
            case .calendar:
                CalendarPane(meetings: meetings, selection: $selection, selectedDay: $selectedDay, searchText: query, emptyState: emptyState)
                    .transition(.opacity)
            }
        }
        .searchable(text: $searchText, prompt: "Search Meetings")
        .navigationTitle(title)
        .task(id: searchText) {
            // Clearing the field should restore the list at once, and the task is cancelled when
            // the next key arrives.
            if !searchText.isEmpty {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
            }
            query = searchText
        }
        .toolbar {
            ToolbarItem {
                // A crossfade involves no movement, so it stays on with Reduce Motion.
                Picker("View As", selection: $layout.animation(.easeInOut(duration: 0.18))) {
                    ForEach(MeetingsLayout.allCases) { layout in
                        Label(layout.title, systemImage: layout.symbol)
                            .labelStyle(.iconOnly)
                            .tag(layout)
                    }
                }
                .pickerStyle(.segmented)
                .help("Show meetings as a list or a calendar")
            }
        }
    }
}

#if DEBUG
#Preview("List") {
    @Previewable @State var layout = MeetingsLayout.list
    @Previewable @State var selection: UUID?
    @Previewable @State var search = ""
    @Previewable @State var day = Calendar.current.startOfDay(for: .now)
    @Previewable @State var model = AppModel.preview(samples: true)
    QueriedMeetings { meetings in
        NavigationStack {
            MeetingsColumn(meetings: meetings, title: "All Meetings", layout: $layout, selection: $selection, searchText: $search, selectedDay: $day)
        }
    }
    .environment(model)
    .modelContainer(model.container)
    .frame(width: 380, height: 620)
}

#Preview("Calendar") {
    @Previewable @State var layout = MeetingsLayout.calendar
    @Previewable @State var selection: UUID?
    @Previewable @State var search = ""
    @Previewable @State var day = Calendar.current.startOfDay(for: .now.addingTimeInterval(-3 * 3600))
    @Previewable @State var model = AppModel.preview(samples: true)
    QueriedMeetings { meetings in
        NavigationStack {
            MeetingsColumn(meetings: meetings, title: "All Meetings", layout: $layout, selection: $selection, searchText: $search, selectedDay: $day)
        }
    }
    .environment(model)
    .modelContainer(model.container)
    .frame(width: 380, height: 620)
}

#Preview("Calendar, searching") {
    @Previewable @State var layout = MeetingsLayout.calendar
    @Previewable @State var selection: UUID?
    @Previewable @State var search = "roadmap"
    @Previewable @State var day = Calendar.current.startOfDay(for: .now)
    @Previewable @State var model = AppModel.preview(samples: true)
    QueriedMeetings { meetings in
        NavigationStack {
            MeetingsColumn(meetings: meetings, title: "All Meetings", layout: $layout, selection: $selection, searchText: $search, selectedDay: $day)
        }
    }
    .environment(model)
    .modelContainer(model.container)
    .frame(width: 380, height: 620)
}
#Preview("Empty project") {
    @Previewable @State var layout = MeetingsLayout.list
    @Previewable @State var selection: UUID?
    @Previewable @State var search = ""
    @Previewable @State var day = Calendar.current.startOfDay(for: .now)
    @Previewable @State var model = AppModel.preview(samples: true)
    NavigationStack {
        MeetingsColumn(
            meetings: [],
            title: "Apollo",
            emptyState: .project(named: "Apollo", symbol: "airplane"),
            layout: $layout, selection: $selection, searchText: $search, selectedDay: $day
        )
    }
    .environment(model)
    .modelContainer(model.container)
    .frame(width: 380, height: 620)
}
#endif
