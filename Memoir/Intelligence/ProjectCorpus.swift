import Foundation

/// The part of a corpus filed in one project. A project chat runs the library chat over this,
/// so every tool that walks the library only ever sees the project's meetings.
///
/// Lines of any other meeting come back empty even when asked for by id: an id the model
/// remembers from the conversation history must not reach outside the project either.
actor ProjectCorpus: TranscriptCorpus {
    let projectID: UUID
    private let base: any TranscriptCorpus
    /// Who is in the project, fixed on first use. A chat session lives on one snapshot of the
    /// store and is replaced when filing changes, so this never needs refreshing.
    private var members: Set<UUID>?

    init(base: any TranscriptCorpus, projectID: UUID) {
        self.base = base
        self.projectID = projectID
    }

    func meetings() async -> [MeetingDigest] {
        let meetings = await base.meetings().filter { $0.project?.id == projectID }
        if members == nil { members = Set(meetings.map(\.id)) }
        return meetings.filter { members?.contains($0.id) == true }
    }

    func lines(of meetingID: UUID) async -> [TranscriptLine] {
        if members == nil { _ = await meetings() }
        guard members?.contains(meetingID) == true else { return [] }
        return await base.lines(of: meetingID)
    }
}
