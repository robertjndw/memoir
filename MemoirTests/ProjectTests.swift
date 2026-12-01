import Foundation
import SwiftData
import Testing
@testable import Memoir

@MainActor
@Suite(.serialized) struct ProjectTests {
    private func makeModel() -> AppModel {
        let suite = "MemoirTests.projects"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return AppModel(settings: AppSettings(defaults: defaults), container: .memoir(inMemory: true), services: .inert)
    }

    private func addMeeting(_ title: String, to model: AppModel) -> Meeting {
        let meeting = Meeting(title: title)
        meeting.status = .ready
        model.context.insert(meeting)
        return meeting
    }

    private func addMessage(_ text: String, meeting: Meeting? = nil, project: Project? = nil, to model: AppModel) {
        let message = ChatMessage(role: .user, text: text)
        model.context.insert(message)
        message.meeting = meeting
        message.project = project
    }

    @Test func createTrimsTheNameAndPicksUnusedColors() throws {
        let model = makeModel()
        let apollo = model.createProject(name: "  Apollo \n")
        let gemini = model.createProject(name: "Gemini")
        let mercury = model.createProject(name: "Mercury", color: .red, symbol: "star")

        #expect(apollo.name == "Apollo")
        #expect(apollo.color == .red)
        #expect(apollo.symbol == Project.defaultSymbol)
        #expect(gemini.color == .orange)
        #expect(mercury.color == .red)
        #expect(mercury.symbol == "star")
        #expect(model.createProject(name: "Vostok").color == .yellow)
        #expect(model.project(with: apollo.id) === apollo)
        #expect(model.project(with: UUID()) == nil)
        #expect(try model.context.fetchCount(FetchDescriptor<Project>()) == 4)
    }

    @Test func nextColorSpreadsOverThePaletteOnceAllAreTaken() {
        #expect(ProjectColor.next(avoiding: []) == .red)
        #expect(ProjectColor.next(avoiding: [.red, .yellow]) == .orange)
        let allButBlue = ProjectColor.presets.filter { $0 != .blue }
        #expect(ProjectColor.next(avoiding: allButBlue) == .blue)
        #expect(ProjectColor.next(avoiding: ProjectColor.presets + [.red]) == .orange)
    }

    @Test func updateChangesOnlyWhatIsGiven() {
        let model = makeModel()
        let project = model.createProject(name: "Apollo", color: .blue)

        model.updateProject(project, name: "  Artemis ")
        #expect(project.name == "Artemis")
        #expect(project.color == .blue)

        model.updateProject(project, name: "   ", color: .pink, symbol: "moon")
        #expect(project.name == "Artemis")
        #expect(project.color == .pink)
        #expect(project.symbol == "moon")
    }

    @Test func customColorIsStoredAsHexAndReadBack() {
        let model = makeModel()
        let project = model.createProject(name: "Apollo", color: .blue)

        model.updateProject(project, color: .custom(red: 46, green: 139, blue: 87))
        #expect(project.colorRaw == "#2E8B57")
        #expect(project.color == .custom(red: 46, green: 139, blue: 87))
    }

    @Test func storedColorValues() {
        // Presets keep the names stores were written with before custom colours.
        #expect(ProjectColor(storedValue: "teal") == .teal)
        #expect(ProjectColor.teal.storedValue == "teal")
        #expect(ProjectColor(storedValue: "#00ff80") == .custom(red: 0, green: 255, blue: 128))
        #expect(ProjectColor(storedValue: "#12345") == nil)
        #expect(ProjectColor(storedValue: "chartreuse") == nil)
        // Retired presets keep their look as a custom colour.
        #expect(ProjectColor(storedValue: "indigo") == .custom(red: 88, green: 86, blue: 214))

        let project = Project(name: "Apollo", color: .red)
        project.colorRaw = "garbage"
        #expect(project.color == .blue)
    }

    @Test func customColorsDoNotTakeAPreset() {
        let custom = ProjectColor.custom(red: 255, green: 0, blue: 0)
        #expect(ProjectColor.next(avoiding: [custom, custom]) == .red)
    }

    @Test func paleAndDeepCustomColors() {
        #expect(ProjectColor.custom(red: 255, green: 255, blue: 200).isPale)
        #expect(!ProjectColor.custom(red: 20, green: 40, blue: 120).isPale)
        #expect(ProjectColor.custom(red: 20, green: 20, blue: 20).isDeep)
        #expect(!ProjectColor.custom(red: 200, green: 90, blue: 40).isDeep)
        #expect(!ProjectColor.gray.isDeep)
    }

    @Test func assignFilesTheMeetingAndClearsTheSuggestion() {
        let model = makeModel()
        let project = model.createProject(name: "Apollo")
        let meeting = addMeeting("Kickoff", to: model)
        meeting.suggestedProjectID = project.id
        meeting.suggestionReasonRaw = "series"

        model.assign(meeting, to: project)

        #expect(meeting.project === project)
        #expect(project.meetings.map(\.id) == [meeting.id])
        #expect(meeting.suggestedProjectID == nil)
        #expect(meeting.suggestionReasonRaw == nil)
        #expect(meeting.declinedProjectIDs.isEmpty)
    }

    @Test func movingOutOfAProjectDeclinesIt() {
        let model = makeModel()
        let apollo = model.createProject(name: "Apollo")
        let gemini = model.createProject(name: "Gemini")
        let meeting = addMeeting("Kickoff", to: model)

        model.assign(meeting, to: apollo)
        model.assign(meeting, to: gemini)
        #expect(meeting.project === gemini)
        #expect(apollo.meetings.isEmpty)
        #expect(meeting.declinedProjectIDs == [apollo.id])

        model.assign(meeting, to: nil)
        #expect(meeting.project == nil)
        #expect(meeting.declinedProjectIDs == [apollo.id, gemini.id])

        // Filing it again by hand takes back the decline of that one project.
        model.assign(meeting, to: apollo)
        #expect(meeting.declinedProjectIDs == [gemini.id])
        model.assign(meeting, to: apollo)
        #expect(meeting.declinedProjectIDs == [gemini.id])
    }

    @Test func deleteKeepsMeetingsAndRemovesTheProjectsChat() throws {
        let model = makeModel()
        let apollo = model.createProject(name: "Apollo")
        let gemini = model.createProject(name: "Gemini")
        let filed = addMeeting("Kickoff", to: model)
        let suggested = addMeeting("Retro", to: model)
        model.assign(filed, to: apollo)
        suggested.suggestedProjectID = apollo.id
        suggested.suggestionReasonRaw = "series"
        let other = addMeeting("Standup", to: model)
        other.suggestedProjectID = gemini.id
        addMessage("About Apollo", project: apollo, to: model)
        addMessage("About Gemini", project: gemini, to: model)
        addMessage("About the kickoff", meeting: filed, to: model)
        addMessage("About everything", to: model)
        try model.context.save()

        model.deleteProject(apollo)

        #expect(model.project(with: apollo.id) == nil)
        #expect(try model.context.fetchCount(FetchDescriptor<Meeting>()) == 3)
        #expect(filed.project == nil)
        #expect(suggested.suggestedProjectID == nil)
        #expect(suggested.suggestionReasonRaw == nil)
        #expect(other.suggestedProjectID == gemini.id)
        let texts = try model.context.fetch(FetchDescriptor<ChatMessage>()).map(\.text)
        #expect(Set(texts) == ["About Gemini", "About the kickoff", "About everything"])
        #expect(filed.messages.map(\.text) == ["About the kickoff"])
    }

    @Test func libraryChatLeavesProjectMessagesOut() throws {
        let model = makeModel()
        let project = model.createProject(name: "Apollo")
        let meeting = addMeeting("Kickoff", to: model)
        addMessage("About Apollo", project: project, to: model)
        addMessage("About the kickoff", meeting: meeting, to: model)
        addMessage("About everything", to: model)
        try model.context.save()

        #expect(model.chat(for: .library).messages.map(\.text) == ["About everything"])
        #expect(model.chat(for: .meeting(meeting.id)).messages.map(\.text) == ["About the kickoff"])
    }

    @Test func digestCarriesTheProject() async {
        let model = makeModel()
        let project = model.createProject(name: "Apollo")
        let meeting = addMeeting("Kickoff", to: model)
        #expect(meeting.digest.project == nil)

        model.assign(meeting, to: project)
        #expect(meeting.digest.project == ProjectRef(id: project.id, name: "Apollo"))

        model.updateProject(project, name: "Artemis")
        #expect(meeting.digest.project?.name == "Artemis")
        let digests = await StoreCorpus(container: model.container).meetings()
        #expect(digests.first?.project?.name == "Artemis")
    }

    @Test func speakerRegularsComeFromTheProjectOrItsSuggestion() throws {
        let model = makeModel()
        let apollo = model.createProject(name: "Apollo")
        let older = addMeeting("Standup", to: model)
        older.startDate = .now.addingTimeInterval(-2 * 86400)
        older.speakerNames = [1: "Maya Chen", 2: "Jonas Weber"]
        older.project = apollo
        let newer = addMeeting("Standup", to: model)
        newer.startDate = .now.addingTimeInterval(-86400)
        newer.speakerNames = [1: "Jonas Weber"]
        newer.project = apollo
        let elsewhere = addMeeting("Lunch", to: model)
        elsewhere.speakerNames = [1: "Sam Okafor"]

        let current = addMeeting("Standup", to: model)
        current.speakerNames = [3: "Priya Raman"]
        #expect(model.speakerRegulars(for: current) == nil)

        // Not filed yet, but Memoir suggests Apollo.
        current.suggestedProjectID = apollo.id
        let suggested = try #require(model.speakerRegulars(for: current))
        #expect(suggested.project.id == apollo.id)
        // The meeting's own names do not count towards the project's regulars.
        #expect(suggested.regulars == [
            SpeakerRegular(name: "Jonas Weber", meetings: 2),
            SpeakerRegular(name: "Maya Chen", meetings: 1),
        ])

        current.project = apollo
        #expect(model.speakerRegulars(for: current)?.regulars.count == 2)
    }
}
