import Foundation
import SwiftData
import Testing
@testable import Memoir

/// The models exactly as v0.1.0-alpha.5 shipped them, the oldest store users still have on
/// disk. Only the stored properties and relationships matter here, so behaviour is left out.
/// SwiftData names an entity after the bare class name, so these nested classes produce the
/// same "Meeting", "TranscriptSegment" and "ChatMessage" entities as the app's models.
/// Never edit this to follow a model change: it stands for stores that already exist. A
/// release that changes the schema again gets its own frozen copy next to this one.
enum SchemaAlpha5 {
    @Model
    final class Meeting {
        @Attribute(.unique) var id: UUID
        var title: String
        var hasCustomTitle: Bool
        var startDate: Date
        var duration: TimeInterval
        var statusRaw: String
        var sourceAppName: String?
        var sourceAppBundleID: String?
        var calendarEventID: String?
        var attendees: [String]
        var localeIdentifier: String
        var hasAudio: Bool
        var summaryData: Data?
        var mutedRangesData: Data?
        var completedActionItems: [String] = []
        var speakerNamesData: Data?

        @Relationship(deleteRule: .cascade, inverse: \TranscriptSegment.meeting)
        var segments: [TranscriptSegment] = []
        @Relationship(deleteRule: .cascade, inverse: \ChatMessage.meeting)
        var messages: [ChatMessage] = []

        init(id: UUID, title: String, startDate: Date) {
            self.id = id
            self.title = title
            hasCustomTitle = false
            self.startDate = startDate
            duration = 0
            statusRaw = "ready"
            attendees = []
            localeIdentifier = "en_US"
            hasAudio = false
        }
    }

    @Model
    final class TranscriptSegment {
        var id: UUID
        var speakerRaw: String
        var start: TimeInterval
        var end: TimeInterval
        var text: String
        var voiceIndex: Int?
        var meeting: Meeting?

        init(id: UUID, speakerRaw: String, start: TimeInterval, end: TimeInterval, text: String, voiceIndex: Int?) {
            self.id = id
            self.speakerRaw = speakerRaw
            self.start = start
            self.end = end
            self.text = text
            self.voiceIndex = voiceIndex
        }
    }

    @Model
    final class ChatMessage {
        var id: UUID
        var roleRaw: String
        var text: String
        var date: Date
        var meeting: Meeting?

        init(roleRaw: String, text: String, date: Date) {
            id = UUID()
            self.roleRaw = roleRaw
            self.text = text
            self.date = date
        }
    }

    static var schema: Schema {
        Schema([Meeting.self, TranscriptSegment.self, ChatMessage.self])
    }
}

@MainActor
@Suite struct StoreMigrationTests {
    private let meetingID = UUID()
    private let startDate = Date(timeIntervalSinceReferenceDate: 780_000_000)
    private let summary = MeetingSummary(
        title: "Roadmap",
        overview: "Agreed on the next quarter.",
        keyPoints: ["Onboarding first"],
        decisions: ["Ship in March"],
        actionItems: [.init(task: "Draft the plan", owner: "Maya")]
    )

    @Test func frozenModelsUseTheAppsEntityNames() {
        let frozen = Set(SchemaAlpha5.schema.entities.map(\.name))
        let current = Set(ModelContainer.memoir(inMemory: true).schema.entities.map(\.name))
        #expect(frozen == ["Meeting", "TranscriptSegment", "ChatMessage"])
        #expect(frozen.isSubset(of: current))
    }

    @Test func alpha5StoreOpensWithTheCurrentSchema() throws {
        let folder = URL.temporaryDirectory.appending(path: "MemoirMigration-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Memoir.store")

        try writeAlpha5Store(at: url)

        let container = try ModelContainer.memoir(at: url)
        let context = container.mainContext

        let meetings = try context.fetch(FetchDescriptor<Meeting>())
        #expect(meetings.count == 1)
        let meeting = try #require(meetings.first)
        #expect(meeting.id == meetingID)
        #expect(meeting.title == "Roadmap Sync")
        #expect(meeting.hasCustomTitle)
        #expect(meeting.startDate == startDate)
        #expect(meeting.duration == 1800)
        #expect(meeting.status == .ready)
        #expect(meeting.sourceAppName == "Zoom")
        #expect(meeting.sourceAppBundleID == "us.zoom.xos")
        #expect(meeting.calendarEventID == "event-1")
        #expect(meeting.attendees == ["Maya Chen", "Jonas Weber"])
        #expect(meeting.localeIdentifier == "de_DE")
        #expect(meeting.hasAudio)
        #expect(meeting.summary == summary)
        #expect(meeting.mutedRanges == [MutedRange(start: 10, end: 20)])
        #expect(meeting.completedActionItems == ["Draft the plan"])
        #expect(meeting.speakerNames == [1: "Maya Chen"])

        let lines = meeting.sortedLines
        #expect(lines.map(\.text) == ["Morning.", "Let's start."])
        #expect(lines.map(\.voice) == [nil, 1])
        #expect(lines.last?.name == "Maya Chen")
        #expect(try context.fetchCount(FetchDescriptor<TranscriptSegment>()) == 2)

        let messages = try context.fetch(FetchDescriptor<ChatMessage>(sortBy: [SortDescriptor(\.date)]))
        #expect(messages.map(\.text) == ["What did we decide?", "Across all meetings?"])
        #expect(messages.map(\.role) == [.user, .assistant])
        #expect(messages.first?.meeting?.id == meetingID)
        #expect(messages.last?.meeting == nil)
        #expect(meeting.messages.map(\.text) == ["What did we decide?"])

        #expect(meeting.project == nil)
        #expect(meeting.suggestedProjectID == nil)
        #expect(meeting.suggestionReasonRaw == nil)
        #expect(meeting.declinedProjectIDs.isEmpty)
        #expect(messages.allSatisfy { $0.project == nil })
        #expect(try context.fetchCount(FetchDescriptor<Project>()) == 0)

        let project = Project(name: "Apollo", color: .green)
        context.insert(project)
        meeting.project = project
        meeting.declinedProjectIDs = [UUID()]
        try context.save()

        // A fresh context reads from the file, not from objects still in memory.
        let reread = ModelContext(container)
        let stored = try #require(try reread.fetch(FetchDescriptor<Meeting>()).first)
        #expect(stored.project?.name == "Apollo")
        #expect(stored.project?.color == .green)
        #expect(stored.project?.meetings.map(\.id) == [meetingID])
        #expect(stored.declinedProjectIDs.count == 1)
        let library = FetchDescriptor<ChatMessage>(predicate: #Predicate { $0.meeting == nil && $0.project == nil })
        #expect(try reread.fetch(library).map(\.text) == ["Across all meetings?"])
    }

    /// Writes one meeting with a transcript and both kinds of chat. The container is gone when
    /// this returns, so the reopen reads the file the way a new app launch would.
    private func writeAlpha5Store(at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let schema = SchemaAlpha5.schema
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, url: url)])
        let context = ModelContext(container)

        let meeting = SchemaAlpha5.Meeting(id: meetingID, title: "Roadmap Sync", startDate: startDate)
        meeting.hasCustomTitle = true
        meeting.duration = 1800
        meeting.sourceAppName = "Zoom"
        meeting.sourceAppBundleID = "us.zoom.xos"
        meeting.calendarEventID = "event-1"
        meeting.attendees = ["Maya Chen", "Jonas Weber"]
        meeting.localeIdentifier = "de_DE"
        meeting.hasAudio = true
        meeting.summaryData = try JSONEncoder().encode(summary)
        meeting.mutedRangesData = try JSONEncoder().encode([MutedRange(start: 10, end: 20)])
        meeting.completedActionItems = ["Draft the plan"]
        meeting.speakerNamesData = try JSONEncoder().encode([1: "Maya Chen"])
        context.insert(meeting)

        let segments = [
            SchemaAlpha5.TranscriptSegment(id: UUID(), speakerRaw: "me", start: 0, end: 4, text: "Morning.", voiceIndex: nil),
            SchemaAlpha5.TranscriptSegment(id: UUID(), speakerRaw: "others", start: 5, end: 9, text: "Let's start.", voiceIndex: 1),
        ]
        for segment in segments {
            context.insert(segment)
            segment.meeting = meeting
        }

        let meetingChat = SchemaAlpha5.ChatMessage(roleRaw: "user", text: "What did we decide?", date: startDate.addingTimeInterval(60))
        context.insert(meetingChat)
        meetingChat.meeting = meeting
        let libraryChat = SchemaAlpha5.ChatMessage(roleRaw: "assistant", text: "Across all meetings?", date: startDate.addingTimeInterval(120))
        context.insert(libraryChat)

        try context.save()
    }
}
