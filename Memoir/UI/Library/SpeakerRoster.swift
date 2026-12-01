import Foundation

/// One identified voice in a meeting, with what it takes to recognize who it is without
/// scrolling the transcript: how much they spoke, a few things they said, and a clip to hear.
nonisolated struct SpeakerProfile: Identifiable, Equatable {
    let voice: Int
    /// `.me` once the user picked this voice as their own.
    let speaker: Speaker
    let name: String?
    let talkTime: TimeInterval
    /// Of all the speech in the meeting, 0...1.
    let share: Double
    let firstStart: TimeInterval
    /// A few of their most substantial lines, in the order they were said.
    let samples: [TranscriptLine]
    /// A few seconds of this voice, enough to recognize it.
    let clip: ClosedRange<TimeInterval>?

    var id: Int { voice }
    var speakerID: SpeakerID { SpeakerID(speaker: speaker, voice: voice) }

    /// The user's own voice needs no name, so it never counts as left to do.
    var isNamed: Bool { speaker == .me || !(name ?? "").isEmpty }

    var label: String {
        if speaker == .me { return Speaker.me.label }
        if let name, !name.isEmpty { return name }
        return "Speaker \(voice)"
    }
}

/// The user's microphone in a call meeting, where it is one source rather than a numbered
/// voice. Only there does the strip need a separate chip to make the shares add up.
nonisolated struct SpeakerUserShare: Equatable {
    let talkTime: TimeInterval
    /// Of all the speech in the meeting, 0...1.
    let share: Double
    let firstStart: TimeInterval
}

nonisolated enum SpeakerRoster {
    static let sampleCount = 3
    /// Long enough to recognize a voice, short enough to step through a room of people quickly.
    static let clipLength: TimeInterval = 8
    private static let minimumClip: TimeInterval = 2

    /// Every numbered voice, in the order they first speak, which is also their numbering.
    /// `lines` must carry names, as `Meeting.sortedLines` does.
    static func profiles(from lines: [TranscriptLine]) -> [SpeakerProfile] {
        var byVoice: [Int: [TranscriptLine]] = [:]
        var total: TimeInterval = 0
        for line in lines {
            let length = max(0, line.end - line.start)
            total += length
            if let voice = line.voice { byVoice[voice, default: []].append(line) }
        }
        return byVoice.map { voice, lines in
            let talkTime = lines.reduce(0) { $0 + max(0, $1.end - $1.start) }
            return SpeakerProfile(
                voice: voice,
                // A voice is either all `.me` or none of it, since picking the user moves every line.
                speaker: lines[0].speaker,
                name: lines.lazy.compactMap(\.name).first,
                talkTime: talkTime,
                share: total > 0 ? talkTime / total : 0,
                firstStart: lines.map(\.start).min() ?? 0,
                samples: samples(from: lines),
                clip: clip(from: lines)
            )
        }
        .sorted { ($0.firstStart, $0.voice) < ($1.firstStart, $1.voice) }
    }

    /// How much the user spoke, when their lines carry no voice number. Nil in an in-person
    /// meeting, where the user is a numbered voice and `profiles(from:)` already has them.
    static func userShare(from lines: [TranscriptLine]) -> SpeakerUserShare? {
        var total: TimeInterval = 0
        var mine: [TranscriptLine] = []
        for line in lines {
            total += max(0, line.end - line.start)
            if line.speaker == .me, line.voice == nil { mine.append(line) }
        }
        guard let first = mine.map(\.start).min() else { return nil }
        let talkTime = mine.reduce(0) { $0 + max(0, $1.end - $1.start) }
        return SpeakerUserShare(talkTime: talkTime, share: total > 0 ? talkTime / total : 0, firstStart: first)
    }

    /// The lines with the most words say the most about who is talking. Kept in spoken order
    /// so they read like an excerpt rather than a ranking.
    static func samples(from lines: [TranscriptLine]) -> [TranscriptLine] {
        lines.enumerated()
            .sorted { wordCount($0.element) > wordCount($1.element) || (wordCount($0.element) == wordCount($1.element) && $0.offset < $1.offset) }
            .prefix(sampleCount)
            .map(\.element)
            .sorted { $0.start < $1.start }
    }

    /// The wordiest line that runs at least a couple of seconds, cut to `clipLength`. A short
    /// "Yes." is mostly silence and breath, while a sentence carries the voice.
    static func clip(from lines: [TranscriptLine]) -> ClosedRange<TimeInterval>? {
        let usable = lines.filter { $0.end - $0.start >= minimumClip }
        let pick = usable.max { wordCount($0) < wordCount($1) }
            ?? lines.max { ($0.end - $0.start) < ($1.end - $1.start) }
        guard let pick, pick.end > pick.start else { return nil }
        return pick.start...min(pick.end, pick.start + clipLength)
    }

    private static func wordCount(_ line: TranscriptLine) -> Int {
        line.text.split(whereSeparator: \.isWhitespace).count
    }
}

/// Someone who keeps speaking in a project's meetings.
nonisolated struct SpeakerRegular: Equatable, Hashable {
    let name: String
    /// How many of the project's meetings they were named in.
    let meetings: Int
}

nonisolated enum SpeakerRegulars {
    /// The names given to speakers across a project's meetings, the most frequent first.
    /// `meetings` holds each meeting's speaker names, newest meeting first: a tie goes to whoever
    /// spoke most recently, since a team changes over time. A name counts once per meeting, and
    /// spellings that differ only in case or accents are one person, shown as last written.
    static func rank(_ meetings: [[String]]) -> [SpeakerRegular] {
        var order: [String] = []
        var spelling: [String: String] = [:]
        var counts: [String: Int] = [:]
        for names in meetings {
            var inMeeting = Set<String>()
            for name in names {
                let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
                let key = SpeakerNameSuggestions.normalized(name)
                guard !key.isEmpty, inMeeting.insert(key).inserted else { continue }
                if counts[key] == nil {
                    order.append(key)
                    spelling[key] = name
                }
                counts[key, default: 0] += 1
            }
        }
        return order.enumerated()
            .sorted { (counts[$0.element]!, -$0.offset) > (counts[$1.element]!, -$1.offset) }
            .map { SpeakerRegular(name: spelling[$0.element]!, meetings: counts[$0.element]!) }
    }

    /// `names` with the project's regulars first, most frequent first, and everyone else after
    /// them in their original order. For a calendar invite, where who actually speaks matters
    /// more than the order the organizer typed the guests in.
    static func ordered(_ names: [String], by regulars: [SpeakerRegular]) -> [String] {
        let rank = Dictionary(
            regulars.enumerated().map { (SpeakerNameSuggestions.normalized($0.element.name), $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
        return names.enumerated()
            .sorted { lhs, rhs in
                let left = rank[SpeakerNameSuggestions.normalized(lhs.element)] ?? .max
                let right = rank[SpeakerNameSuggestions.normalized(rhs.element)] ?? .max
                return (left, lhs.offset) < (right, rhs.offset)
            }
            .map(\.element)
    }
}

/// A name the transcript itself points to for a voice.
nonisolated struct SpeakerNameClue: Equatable {
    enum Reason: Equatable {
        /// "Hi, I'm Maya" or "Maya here".
        case introduced
        /// Someone said the name, and this voice answered.
        case addressed
    }

    let name: String
    let reason: Reason
}

/// Guesses who is who from what was said: people introduce themselves, and whoever is called
/// by name usually speaks next.
///
/// Only the names offered as candidates are looked for, so a common word is never taken for a
/// name. Each name goes to at most one voice, and only if no other voice scores as high.
nonisolated enum SpeakerNameClues {
    private static let introductionWeight = 3

    static func clues(in lines: [TranscriptLine], candidates: [String]) -> [Int: SpeakerNameClue] {
        let names = unique(candidates)
        guard !names.isEmpty else { return [:] }
        let patterns = names.map(NamePattern.init)

        // Per name: voice -> score, and the voices that introduced themselves with it.
        var scores: [[Int: Int]] = Array(repeating: [:], count: names.count)
        var introduced: [Set<Int>] = Array(repeating: [], count: names.count)

        for line in lines {
            guard let voice = line.voice, line.speaker != .me else { continue }
            for (index, pattern) in patterns.enumerated() {
                if pattern.isIntroduction(in: line.text) {
                    scores[index][voice, default: 0] += introductionWeight
                    introduced[index].insert(voice)
                } else if pattern.isMentioned(in: line.text) {
                    // People rarely say their own name in passing, so this voice is probably
                    // talking about someone else.
                    scores[index][voice, default: 0] -= 1
                }
            }
        }

        let blocks = TranscriptGrouping.blocks(lines)
        for (previous, block) in zip(blocks, blocks.dropFirst()) {
            guard let voice = block.speaker.voice, block.speaker.speaker != .me,
                  let cue = previous.lines.last?.text else { continue }
            for (index, pattern) in patterns.enumerated() where pattern.isMentioned(in: cue) {
                scores[index][voice, default: 0] += 1
            }
        }

        var best: [Int: (clue: SpeakerNameClue, score: Int)] = [:]
        for (index, name) in names.enumerated() {
            let ranked = scores[index].sorted { $0.value > $1.value }
            guard let top = ranked.first, top.value > 0 else { continue }
            // A tie means the transcript does not say which of them it is.
            if ranked.count > 1, ranked[1].value == top.value { continue }
            let clue = SpeakerNameClue(name: name, reason: introduced[index].contains(top.key) ? .introduced : .addressed)
            if best[top.key].map({ top.value > $0.score }) ?? true {
                best[top.key] = (clue, top.value)
            }
        }
        return best.mapValues(\.clue)
    }

    private static func unique(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert(SpeakerNameSuggestions.normalized($0)).inserted }
    }
}

/// Matches a person by full or first name as whole words, ignoring case and accents, since
/// transcription spells "Zoë" as often as "Zoe".
private nonisolated struct NamePattern {
    private let mention: NSRegularExpression?
    private let introduction: NSRegularExpression?

    init(name: String) {
        let words = name.split(whereSeparator: \.isWhitespace).map(String.init)
        var forms = [words.joined(separator: " ")]
        // A one-letter first name would match "I" or "a".
        if words.count > 1, let first = words.first, first.count > 1 { forms.append(first) }
        let alternatives = forms
            .map { NSRegularExpression.escapedPattern(for: Self.fold($0)) }
            .joined(separator: "|")
        let name = "(?:\(alternatives))"
        mention = try? NSRegularExpression(pattern: "\\b\(name)\\b")
        introduction = try? NSRegularExpression(
            pattern: "\\b(?:i['’]m|i am|this is|it['’]s|my name is|name['’]s)\\s+\(name)\\b|\\b\(name)\\s+here\\b"
        )
    }

    func isMentioned(in text: String) -> Bool { Self.matches(mention, text) }
    func isIntroduction(in text: String) -> Bool { Self.matches(introduction, text) }

    private static func matches(_ regex: NSRegularExpression?, _ text: String) -> Bool {
        guard let regex else { return false }
        let folded = fold(text)
        return regex.firstMatch(in: folded, range: NSRange(folded.startIndex..., in: folded)) != nil
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}
