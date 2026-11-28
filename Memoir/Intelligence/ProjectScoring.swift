import Foundation

/// Decides which project, if any, to propose for an unfiled meeting. Pure: the caller gathers
/// the profiles and topic similarities, and asks the language model when told to.
///
/// A wrong suggestion costs more trust than a missing one, so every threshold here leans
/// towards silence. The cheap and certain signal (the same recurring event) settles things
/// on its own; everything else has to add up to a clear winner, or goes to the model.
nonisolated enum ProjectScoring {
    nonisolated enum Decision: Sendable, Equatable {
        case suggest(UUID, ProjectSuggestionReason)
        /// Plausible but not clear. Best first, at most `shortlistSize`.
        case askModel([Score])
        case none
    }

    nonisolated enum SeriesMatch: Sendable, Equatable {
        case none
        /// Same custom title and mostly the same people. An occurrence the organizer edited on
        /// its own gets a new event identifier, so this catches those, but two unrelated
        /// meetings can also share a title like "Weekly sync".
        case title
        /// Same calendar event.
        case event
    }

    nonisolated struct Score: Sendable, Equatable {
        var projectID: UUID
        /// 0...1, the weighted signals renormalized over the ones the meeting has.
        var total: Double
        var people: Double
        var topic: Double
        var name: Double
        var series: SeriesMatch
        /// The signal that contributed most, for the tooltip.
        var reason: ProjectSuggestionReason
    }

    // The numbers below were checked against `ProjectFixtures` (four projects of one small
    // product team, people shared across them) scored with the real sentence embeddings in
    // `ProjectScoringCalibrationTests`, which prints the table. With them, only a meeting
    // where people, topic and name all agree suggests on its own; a meeting with the right
    // people but a weaker topic, a one-on-one spanning two projects, or a team meeting about
    // something else goes to the model; an unrelated meeting stays below the plausible
    // score. Where a value could move either way it was moved towards silence. Change them
    // together with those fixtures.

    /// Below this a project is not worth mentioning, not even to the model. The best
    /// unrelated project in the fixtures scored 0.14, a plausible one from 0.34 up.
    static let plausibleScore = 0.30
    /// A project this strong suggests itself without the model...
    static let winningScore = 0.70
    /// ...but only this far ahead of the next one.
    static let winningMargin = 0.15

    static let peopleWeight = 0.35
    static let topicWeight = 0.45
    static let nameWeight = 0.20

    /// What a title series match is worth: above `winningScore`, so it wins unless another
    /// project comes within the margin, where a real event match would win regardless.
    static let titleSeriesScore = 0.80
    /// Attendee overlap (see `peopleOverlap`) a title match needs to count as the same series.
    static let titleSeriesPeople = 0.5

    /// Raw topic similarity (the 0...1 library search score) mapped to 0 and 1. Sentence
    /// embeddings put everything that sounds like work close together: in the fixtures the
    /// best three meetings of an unrelated project averaged 0.36 to 0.46, those of the right
    /// project 0.50 to 0.62, lifted mostly by keyword overlap on names and jargon. The floor
    /// sits near the top of the unrelated band rather than below it.
    static let topicFloor = 0.40
    static let topicCeiling = 0.60
    /// A project's topic score is the mean of its best few meetings, so one look-alike meeting
    /// in an otherwise unrelated project does not carry it.
    static let topicMeetings = 3

    /// After this many declines for one meeting Memoir stops suggesting for it.
    static let maximumDeclines = 2
    static let shortlistSize = 4

    // MARK: Decision

    /// `similarities` are raw topic scores of filed meetings by id (see
    /// `RetrievalIndex.similarities`), nil when the meeting has nothing to compare by.
    static func decide(
        meeting: MeetingProfile,
        candidates: [ProjectCandidate],
        declined: [UUID],
        similarities: [UUID: Double]? = nil
    ) -> Decision {
        guard declined.count < maximumDeclines else { return .none }
        let declined = Set(declined)
        let eligible = candidates.filter { !declined.contains($0.project.id) }
        guard !eligible.isEmpty else { return .none }

        let ranked = scores(meeting: meeting, candidates: eligible, similarities: similarities)

        // The same recurring event is the one signal certain enough to stand alone. In more
        // than one project it says the user files this series in different places, which only
        // the content can settle.
        let events = ranked.filter { $0.series == .event }
        if events.count == 1 { return .suggest(events[0].projectID, .series) }
        if events.count > 1 { return .askModel(Array(events.prefix(shortlistSize))) }

        let plausible = ranked.filter { $0.total >= plausibleScore }
        guard let best = plausible.first else { return .none }
        let runnerUp = plausible.dropFirst().first?.total ?? 0
        if best.total >= winningScore, best.total - runnerUp >= winningMargin {
            return .suggest(best.projectID, best.reason)
        }
        return .askModel(Array(plausible.prefix(shortlistSize)))
    }

    /// Every candidate scored, best first. Ties keep the candidates' order.
    static func scores(
        meeting: MeetingProfile,
        candidates: [ProjectCandidate],
        similarities: [UUID: Double]?
    ) -> [Score] {
        let attendees = attendeeSet(meeting.digest.attendees)
        let nameTerms = Set(PassageRanker.terms(nameText(meeting)))
        let similarities = similarities ?? [:]

        // Weights are renormalized over the signals the meeting has, so a meeting without
        // attendees is judged on its topic alone rather than marked down for missing people.
        let hasPeople = !attendees.isEmpty
        let hasTopic = !similarities.isEmpty
        let hasName = !nameTerms.isEmpty
        // The name alone matches too easily ("Hiring", "Website") to suggest anything.
        let canScore = hasPeople || hasTopic
        let weightSum = (hasPeople ? peopleWeight : 0) + (hasTopic ? topicWeight : 0) + (hasName ? nameWeight : 0)

        let scored = candidates.enumerated().map { offset, candidate in
            let people = hasPeople
                ? candidate.meetings.map { peopleOverlap(attendees, attendeeSet($0.digest.attendees)) }.max() ?? 0
                : 0
            let topic = hasTopic ? topicScore(candidate, similarities: similarities) : 0
            let name = hasName ? nameScore(project: candidate.project.name, terms: nameTerms) : 0
            let series = seriesMatch(meeting, attendees: attendees, in: candidate)

            let contributions: [(ProjectSuggestionReason, Double)] = [
                (.people, hasPeople ? peopleWeight * people : 0),
                (.topic, hasTopic ? topicWeight * topic : 0),
                (.name, hasName ? nameWeight * name : 0),
            ]
            var total = canScore && weightSum > 0 ? contributions.map(\.1).reduce(0, +) / weightSum : 0
            var reason = contributions.max { $0.1 < $1.1 }?.0 ?? .topic
            if series != .none {
                reason = .series
                if series == .title { total = max(total, titleSeriesScore) }
            }
            let score = Score(
                projectID: candidate.project.id, total: total, people: people, topic: topic,
                name: name, series: series, reason: reason
            )
            return (offset, score)
        }
        return scored
            .sorted { $0.1.total != $1.1.total ? $0.1.total > $1.1.total : $0.0 < $1.0 }
            .map(\.1)
    }

    // MARK: Signals

    static func seriesMatch(_ meeting: MeetingProfile, attendees: Set<String>, in candidate: ProjectCandidate) -> SeriesMatch {
        if let event = meeting.calendarEventID, !event.isEmpty,
           candidate.meetings.contains(where: { $0.calendarEventID == event }) {
            return .event
        }
        let title = normalized(meeting.digest.title)
        guard meeting.hasCustomTitle, !title.isEmpty else { return .none }
        let sameSeries = candidate.meetings.contains { other in
            other.hasCustomTitle
                && normalized(other.digest.title) == title
                && peopleOverlap(attendees, attendeeSet(other.digest.attendees)) >= titleSeriesPeople
        }
        return sameSeries ? .title : .none
    }

    /// 0...1 overlap of two attendee sets (Dice coefficient), or 0 unless they share at least
    /// two people or are the same single person. One shared colleague says little: the same
    /// manager or teammate turns up across most of someone's projects.
    static func peopleOverlap(_ a: Set<String>, _ b: Set<String>) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        let shared = a.intersection(b).count
        guard shared >= 2 || a == b else { return 0 }
        return 2 * Double(shared) / Double(a.count + b.count)
    }

    static func topicScore(_ candidate: ProjectCandidate, similarities: [UUID: Double]) -> Double {
        let best = candidate.meetings
            .compactMap { similarities[$0.id] }
            .sorted(by: >)
            .prefix(topicMeetings)
        guard !best.isEmpty else { return 0 }
        let mean = best.reduce(0, +) / Double(best.count)
        return min(1, max(0, (mean - topicFloor) / (topicCeiling - topicFloor)))
    }

    /// Share of the project name's terms that the meeting's title or summary contains.
    static func nameScore(project name: String, terms meetingTerms: Set<String>) -> Double {
        let nameTerms = Set(PassageRanker.terms(name))
        guard !nameTerms.isEmpty else { return 0 }
        let matched = nameTerms.filter { term in
            meetingTerms.contains(term) || meetingTerms.contains { PassageRanker.sharesStem($0, term) }
        }
        return Double(matched.count) / Double(nameTerms.count)
    }

    // MARK: Text

    /// The meeting as topic similarity should see it, or nil when there is nothing to compare:
    /// a placeholder title ("Zoom Meeting at 10:30") without a summary says nothing.
    static func topicDigest(_ profile: MeetingProfile) -> MeetingDigest? {
        var digest = profile.digest
        let hasTitle = profile.hasCustomTitle || digest.summary != nil
        if !hasTitle { digest.title = "" }
        let hasSummary = !(digest.summary.map(Prompts.summaryText) ?? "").isEmpty
        guard hasSummary || !digest.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        digest.attendees = []
        return digest
    }

    private static func nameText(_ meeting: MeetingProfile) -> String {
        guard let digest = topicDigest(meeting) else { return "" }
        let summary = digest.summary.map { ([$0.overview] + $0.keyPoints).joined(separator: " ") } ?? ""
        return digest.title + "\n" + summary
    }

    static func attendeeSet(_ names: [String]) -> Set<String> {
        Set(names.map(normalized).filter { !$0.isEmpty })
    }

    static func normalized(_ text: String) -> String {
        TranscriptFormat.collapseWhitespace(text)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
}
