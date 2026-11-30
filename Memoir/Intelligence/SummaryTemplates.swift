import Foundation

/// A ready-made summary format to start a template from.
nonisolated struct SummaryTemplate: Sendable, Identifiable, Hashable {
    let id: String
    let name: String
    /// SF Symbol name.
    let symbol: String
    /// What it is for, in a few words.
    let detail: String
    /// Markdown outline. Headings are kept as written, the lines in parentheses under them
    /// tell the model what to put there.
    let text: String
}

nonisolated extension SummaryTemplate {
    static let all: [SummaryTemplate] = [meetingNotes, oneOnOne, standup, customerCall, interview]

    static let meetingNotes = SummaryTemplate(
        id: "meetingNotes",
        name: String(localized: "Meeting Notes"),
        symbol: "doc.text",
        detail: String(localized: "Topics, decisions and next steps"),
        text: """
            ## Topics
            (One short paragraph per topic that was discussed, in order)

            ## Decisions
            (Bullet list of what was agreed)

            ## Next Steps
            (Bullet list: who does what, by when)

            ## Open Questions
            (Bullet list of what was left unresolved)
            """
    )

    static let oneOnOne = SummaryTemplate(
        id: "oneOnOne",
        name: String(localized: "1:1"),
        symbol: "person.2",
        detail: String(localized: "Updates, feedback and commitments"),
        text: """
            ## Updates
            (Bullet list of what each person reported)

            ## Feedback
            (Feedback that was given, and to whom)

            ## Blockers
            (Bullet list of what is in the way)

            ## Commitments
            (Bullet list: who committed to what before the next 1:1)
            """
    )

    static let standup = SummaryTemplate(
        id: "standup",
        name: String(localized: "Stand-up"),
        symbol: "figure.stand.line.dotted.figure.stand",
        detail: String(localized: "Done, next and blocked, per person"),
        text: """
            ## Per Person
            (For each person: one line for done, one for next, one for blocked)

            ## Blockers
            (Bullet list of blockers and who can help)

            ## Follow-ups
            (Bullet list of things taken outside the stand-up)
            """
    )

    static let customerCall = SummaryTemplate(
        id: "customerCall",
        name: String(localized: "Customer Call"),
        symbol: "phone.bubble",
        detail: String(localized: "Needs, objections and follow-ups"),
        text: """
            ## Customer
            (Who was on the call and what their situation is)

            ## Needs and Pain Points
            (Bullet list, in the customer's own words where possible)

            ## Objections and Concerns
            (Bullet list)

            ## Commitments
            (Bullet list of what each side promised)

            ## Follow-ups
            (Bullet list: who does what, by when)
            """
    )

    static let interview = SummaryTemplate(
        id: "interview",
        name: String(localized: "Interview"),
        symbol: "person.crop.rectangle",
        detail: String(localized: "Background, strengths and concerns"),
        text: """
            ## Background
            (The candidate's experience as they described it)

            ## Strengths
            (Bullet list, each with the example that showed it)

            ## Concerns
            (Bullet list, each with the example that raised it)

            ## Candidate's Questions
            (Bullet list of what the candidate asked)

            ## Next Steps
            (What was agreed about the process)
            """
    )
}
