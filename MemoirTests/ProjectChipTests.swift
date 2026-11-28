import Testing
@testable import Memoir

struct ProjectChipTests {
    private func kind(filed: Bool = false, suggestion: Bool = false, projects: Bool = true, picker: Bool = false) -> ProjectChipKind {
        ProjectChipKind.resolve(isFiled: filed, hasSuggestion: suggestion, hasProjects: projects, isPickerPresented: picker)
    }

    @Test func filedMeetingShowsItsProjectEvenWithAStaleSuggestion() {
        #expect(kind(filed: true, suggestion: true) == .filed)
    }

    @Test func unfiledMeetingWithASuggestionShowsIt() {
        #expect(kind(suggestion: true) == .suggested)
    }

    @Test func dismissedSuggestionFallsBackToAdd() {
        #expect(kind(suggestion: false) == .add)
    }

    @Test func noProjectsHidesTheChipUnlessThePickerIsOpen() {
        #expect(kind(projects: false) == .hidden)
        #expect(kind(projects: false, picker: true) == .add)
    }
}
