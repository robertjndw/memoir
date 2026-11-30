import Foundation
import Testing
import UniformTypeIdentifiers
@testable import Memoir

struct ProjectLibraryTests {
    private let apollo = UUID()
    private let finance = UUID()
    private let fintech = UUID()

    private var projects: [(id: UUID, name: String)] {
        [(apollo, "Apollo"), (finance, "Finance"), (fintech, "Q3 Fintech")]
    }

    @Test func emptyQueryListsEverythingAndOffersRemovalWhenFiled() {
        #expect(ProjectPicking.rows(projects: projects, query: " ", isFiled: false)
            == [.project(apollo), .project(finance), .project(fintech)])
        #expect(ProjectPicking.rows(projects: projects, query: "", isFiled: true).last == .remove)
    }

    @Test func prefixMatchesComeFirstAndNewNamesCanBeCreated() {
        #expect(ProjectPicking.rows(projects: projects, query: "fin", isFiled: true)
            == [.project(finance), .project(fintech), .create("fin")])
    }

    @Test func exactNameIsNotOfferedAgain() {
        #expect(ProjectPicking.rows(projects: projects, query: " finance ", isFiled: false) == [.project(finance)])
        #expect(ProjectPicking.rows(projects: projects, query: "APÖLLO", isFiled: false) == [.project(apollo)])
    }

    @Test func noMatchOnlyOffersCreation() {
        #expect(ProjectPicking.rows(projects: projects, query: "Gemini", isFiled: true) == [.create("Gemini")])
        #expect(ProjectPicking.rows(projects: [], query: "Gemini", isFiled: false) == [.create("Gemini")])
    }

    @Test func neighborPrefersTheRowBelow() {
        let ids = [UUID(), UUID(), UUID()]
        #expect(LibraryNavigation.neighbor(of: ids[0], in: ids) == ids[1])
        #expect(LibraryNavigation.neighbor(of: ids[2], in: ids) == ids[1])
        #expect(LibraryNavigation.neighbor(of: ids[0], in: [ids[0]]) == nil)
        #expect(LibraryNavigation.neighbor(of: UUID(), in: ids) == nil)
    }

    @Test func dragItemRoundTripsThroughItsOwnType() throws {
        let item = MeetingDragItem(meetingID: UUID())
        let data = try JSONEncoder().encode(item)
        #expect(try JSONDecoder().decode(MeetingDragItem.self, from: data) == item)
        #expect(UTType.memoirMeeting.conforms(to: .data))
        #expect(!UTType.memoirMeeting.conforms(to: .text))
    }
}
