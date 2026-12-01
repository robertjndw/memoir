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
    /// tell the model what to put there, and `:name:` in a heading is its `SectionSymbol`.
    let text: String
}

nonisolated extension SummaryTemplate {
    static let all: [SummaryTemplate] = [meetingNotes, oneOnOne, standup, customerCall, interview]

    /// The icons of the standard sections. The summary pane draws those sections with these,
    /// and `standard` is written from them, so the two cannot drift apart.
    static let keyPointsSymbol = SectionSymbol(name: "list.bullet.circle.fill", color: .blue)
    static let decisionsSymbol = SectionSymbol(name: "checkmark.seal.fill", color: .green)
    static let actionItemsSymbol = SectionSymbol(name: "checklist", color: .orange)

    /// The sections every summary has without a template, written as one. It is what the
    /// editor shows while no template is in effect, and it is never sent to the model: the
    /// standard sections are generated as structured fields, which is what lets action
    /// items be ticked off.
    static let standard = SummaryTemplate(
        id: "standard",
        name: String(localized: "Standard"),
        symbol: "sparkles",
        detail: String(localized: "Key points, decisions and action items"),
        text: """
            ## \(keyPointsSymbol.tag) Key Points
            (What was discussed)

            ## \(decisionsSymbol.tag) Decisions
            (What was agreed)

            ## \(actionItemsSymbol.tag) Action Items
            (Who does what, as a checklist)
            """
    )

    static let meetingNotes = SummaryTemplate(
        id: "meetingNotes",
        name: String(localized: "Meeting Notes"),
        symbol: "doc.text",
        detail: String(localized: "Topics, decisions and next steps"),
        text: """
            ## :text.alignleft: Topics
            (One short paragraph per topic that was discussed, in order)

            ## :checkmark.seal: Decisions
            (Bullet list of what was agreed)

            ## :arrow.right.circle: Next Steps
            (Bullet list: who does what, by when)

            ## :questionmark.circle: Open Questions
            (Bullet list of what was left unresolved)
            """
    )

    static let oneOnOne = SummaryTemplate(
        id: "oneOnOne",
        name: String(localized: "1:1"),
        symbol: "person.2",
        detail: String(localized: "Updates, feedback and commitments"),
        text: """
            ## :arrow.triangle.2.circlepath: Updates
            (Bullet list of what each person reported)

            ## :bubble.left.and.bubble.right: Feedback
            (Feedback that was given, and to whom)

            ## :exclamationmark.octagon: Blockers
            (Bullet list of what is in the way)

            ## :hand.raised: Commitments
            (Bullet list: who committed to what before the next 1:1)
            """
    )

    static let standup = SummaryTemplate(
        id: "standup",
        name: String(localized: "Stand-up"),
        symbol: "figure.stand.line.dotted.figure.stand",
        detail: String(localized: "Done, next and blocked, per person"),
        text: """
            ## :person.2: Per Person
            (For each person: one line for done, one for next, one for blocked)

            ## :exclamationmark.octagon: Blockers
            (Bullet list of blockers and who can help)

            ## :arrow.uturn.right: Follow-ups
            (Bullet list of things taken outside the stand-up)
            """
    )

    static let customerCall = SummaryTemplate(
        id: "customerCall",
        name: String(localized: "Customer Call"),
        symbol: "phone.bubble",
        detail: String(localized: "Needs, objections and follow-ups"),
        text: """
            ## :building.2: Customer
            (Who was on the call and what their situation is)

            ## :heart.text.square: Needs and Pain Points
            (Bullet list, in the customer's own words where possible)

            ## :exclamationmark.bubble: Objections and Concerns
            (Bullet list)

            ## :hand.raised: Commitments
            (Bullet list of what each side promised)

            ## :arrow.uturn.right: Follow-ups
            (Bullet list: who does what, by when)
            """
    )

    static let interview = SummaryTemplate(
        id: "interview",
        name: String(localized: "Interview"),
        symbol: "person.crop.rectangle",
        detail: String(localized: "Background, strengths and concerns"),
        text: """
            ## :person.text.rectangle: Background
            (The candidate's experience as they described it)

            ## :hand.thumbsup: Strengths
            (Bullet list, each with the example that showed it)

            ## :exclamationmark.triangle: Concerns
            (Bullet list, each with the example that raised it)

            ## :questionmark.bubble: Candidate's Questions
            (Bullet list of what the candidate asked)

            ## :arrow.right.circle: Next Steps
            (What was agreed about the process)
            """
    )
}
