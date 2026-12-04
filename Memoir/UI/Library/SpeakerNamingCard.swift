import SwiftData
import SwiftUI

/// Names the identified voices of a meeting one after another, without going looking for them
/// in the transcript. Each speaker shows a few things they said and a clip to hear, plus names
/// the transcript itself points to.
///
/// Return keeps the name and moves on to the next unnamed speaker, so a whole room is named by
/// typing and pressing Return. When the transcript points to a name, the field opens with it,
/// so a room that introduced itself is named with Return alone. Escape or clicking elsewhere
/// leaves the current name as it was, like renaming in Finder.
struct SpeakerNamingCard: View {
    let meeting: Meeting
    @Binding var voice: Int
    /// Nil when there is no audio to play excerpts from.
    var playback: PlaybackController?
    /// False when the card hangs off the speaker strip, whose chips already show who is who
    /// and which speaker the card is on.
    var showsRoster = true

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var recent: [String] = []
    @State private var regulars: (project: Project, regulars: [SpeakerRegular])?
    /// After the user plays one speaker, the next ones play as they come up, since they are
    /// going by voice.
    @State private var isListening = false
    @State private var direction: Edge = .trailing

    /// New speakers are about to be numbered, which would put this name on someone else.
    private var isIdentifying: Bool { model.enhancing[meeting.id] != nil }

    var body: some View {
        let lines = meeting.sortedLines
        let profiles = SpeakerRoster.profiles(from: lines)
        let regularNames = regulars?.regulars.map(\.name) ?? []
        let clues = SpeakerNameClues.clues(in: lines, candidates: meeting.attendees + regularNames + recent)
        VStack(alignment: .leading, spacing: 0) {
            if let profile = profiles.first(where: { $0.voice == voice }) {
                ZStack(alignment: .top) {
                    SpeakerNamingPage(
                        meeting: meeting,
                        profile: profile,
                        clue: clues[profile.voice],
                        recent: recent,
                        regulars: regulars,
                        playback: playback,
                        isIdentifying: isIdentifying,
                        commit: { commit($0, for: profile, in: profiles) },
                        setUser: { setUser($0, voice: profile.voice) },
                        play: { play(profile) },
                        cancel: { dismiss() }
                    )
                    .id(profile.voice)
                    .transition(pageTransition)
                }
                .clipped()
            }
            if profiles.count > 1 {
                Divider()
                footer(profiles)
            }
            if isIdentifying {
                Text("Speakers are being identified. You can name them when that's done.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding([.horizontal, .bottom], 14)
            }
        }
        .frame(width: 320)
        .disabled(isIdentifying)
        // Filing the meeting while the card is open changes which project the regulars come from.
        .task(id: [meeting.id, meeting.project?.id, meeting.suggestedProjectID]) {
            recent = model.recentSpeakerNames(excluding: meeting)
            regulars = model.speakerRegulars(for: meeting)
        }
        .onChange(of: voice) { _, voice in
            if isListening, let clip = profiles.first(where: { $0.voice == voice })?.clip {
                playback?.playClip(clip)
            } else {
                playback?.stopClip()
            }
        }
        .onDisappear { playback?.stopClip() }
    }

    private var pageTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        let opposite: Edge = direction == .trailing ? .leading : .trailing
        return .asymmetric(
            insertion: .move(edge: direction).combined(with: .opacity),
            removal: .move(edge: opposite).combined(with: .opacity)
        )
    }

    // MARK: - Footer

    private func footer(_ profiles: [SpeakerProfile]) -> some View {
        let index = profiles.firstIndex { $0.voice == voice } ?? 0
        let named = profiles.filter(\.isNamed).count
        return HStack(spacing: 10) {
            Button {
                go(to: profiles[(index - 1 + profiles.count) % profiles.count].voice, forward: false)
            } label: {
                Image(systemName: "chevron.left")
            }
            .keyboardShortcut("[", modifiers: .command)
            .help("Previous Speaker (Command-[)")
            .accessibilityLabel("Previous speaker")

            if showsRoster {
                HStack(spacing: 6) {
                    ForEach(profiles) { profile in
                        SpeakerDot(profile: profile, isCurrent: profile.voice == voice) {
                            go(to: profile.voice, forward: profile.voice > voice)
                        }
                    }
                }
            }

            Button {
                go(to: profiles[(index + 1) % profiles.count].voice, forward: true)
            } label: {
                Image(systemName: "chevron.right")
            }
            .keyboardShortcut("]", modifiers: .command)
            .help("Next Speaker (Command-])")
            .accessibilityLabel("Next speaker")

            Spacer(minLength: 0)

            Text("\(named) of \(profiles.count) named")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .contentTransition(.numericText())
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .animation(.snappy, value: named)
    }

    // MARK: - Actions

    private func go(to voice: Int, forward: Bool) {
        guard voice != self.voice else { return }
        direction = forward ? .trailing : .leading
        withAnimation(reduceMotion ? .easeInOut(duration: 0.15) : .smooth(duration: 0.35)) {
            self.voice = voice
        }
    }

    /// Saves the name and moves on to the next speaker still without one, or closes once
    /// everyone has a name.
    private func commit(_ name: String, for profile: SpeakerProfile, in profiles: [SpeakerProfile]) {
        guard !isIdentifying else { return }
        model.renameSpeaker(profile.voice, to: name, in: meeting)
        advance(from: profile.voice, in: profiles)
    }

    private func setUser(_ isUser: Bool, voice: Int) {
        guard !isIdentifying else { return }
        model.setUser(isUser, voice: voice, in: meeting)
        if isUser {
            advance(from: voice, in: SpeakerRoster.profiles(from: meeting.sortedLines))
        }
    }

    private func advance(from voice: Int, in profiles: [SpeakerProfile]) {
        guard let index = profiles.firstIndex(where: { $0.voice == voice }) else { return dismiss() }
        // Searched from the one after, wrapping around, so the order matches the transcript.
        let rest = profiles[(index + 1)...] + profiles[..<index]
        if let next = rest.first(where: { !$0.isNamed }) {
            go(to: next.voice, forward: true)
        } else {
            dismiss()
        }
    }

    private func play(_ profile: SpeakerProfile) {
        guard let playback, let clip = profile.clip else { return }
        if playback.clip == clip, playback.isPlaying {
            playback.stopClip()
            isListening = false
        } else {
            playback.playClip(clip)
            isListening = true
        }
    }
}

/// One speaker in the card. Its own view so typing only redraws the page, not the roster,
/// which is worked out from the whole transcript.
private struct SpeakerNamingPage: View {
    let meeting: Meeting
    let profile: SpeakerProfile
    let clue: SpeakerNameClue?
    let recent: [String]
    let regulars: (project: Project, regulars: [SpeakerRegular])?
    let playback: PlaybackController?
    let isIdentifying: Bool
    let commit: (String) -> Void
    let setUser: (Bool) -> Void
    let play: () -> Void
    let cancel: () -> Void

    @Environment(AppModel.self) private var model
    @State private var draft: String
    @State private var selection: TextSelection?
    /// What the field opened with: the speaker's name, or the transcript's guess. Only text
    /// that differs from it counts as typing, so a guess never narrows the suggestions.
    @State private var opening: String
    /// The transcript's guess when the field opened with it.
    @State private var guess: String?
    @State private var highlight = SpeakerNameChoice.Highlight()
    @FocusState private var isFieldFocused: Bool

    init(
        meeting: Meeting,
        profile: SpeakerProfile,
        clue: SpeakerNameClue?,
        recent: [String],
        regulars: (project: Project, regulars: [SpeakerRegular])?,
        playback: PlaybackController?,
        isIdentifying: Bool,
        commit: @escaping (String) -> Void,
        setUser: @escaping (Bool) -> Void,
        play: @escaping () -> Void,
        cancel: @escaping () -> Void
    ) {
        self.meeting = meeting
        self.profile = profile
        self.clue = clue
        self.recent = recent
        self.regulars = regulars
        self.playback = playback
        self.isIdentifying = isIdentifying
        self.commit = commit
        self.setUser = setUser
        self.play = play
        self.cancel = cancel
        let guess = SpeakerNameChoice.guess(name: profile.name, clue: clue, speakerNames: meeting.speakerNames)
        let name = guess ?? profile.name ?? ""
        _guess = State(initialValue: guess)
        _opening = State(initialValue: name)
        _draft = State(initialValue: name)
        // Selected so typing replaces the old name, or the guess, right away.
        _selection = State(initialValue: TextSelection(range: name.startIndex..<name.endIndex))
    }

    private var isPlaying: Bool {
        guard let playback, let clip = profile.clip else { return false }
        return playback.isPlaying(clip)
    }

    /// Their main clip or one of their lines, so the avatar shows who is talking either way.
    private var isSpeaking: Bool {
        guard let playback, playback.isPlaying, let clip = playback.clip else { return false }
        return clip == profile.clip || profile.samples.contains { SampleQuote.clip(for: $0) == clip }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if !profile.samples.isEmpty {
                samples
            }
            if profile.speaker == .me {
                SuggestionButton(title: "This Isn't Me", hint: "Shows this speaker as Speaker \(profile.voice) again") {
                    setUser(false)
                } icon: {
                    SpeakerAvatar(speaker: SpeakerID(speaker: .unknown, voice: profile.voice), size: 18)
                }
            } else {
                naming
            }
        }
        .padding(14)
        .onAppear { isFieldFocused = true }
        // Regulars and past names load after the card opens and can bring the clue with them.
        .onChange(of: clue) { retakeGuess() }
    }

    private func retakeGuess() {
        guard draft == opening else { return }
        let guess = SpeakerNameChoice.guess(name: profile.name, clue: clue, speakerNames: meeting.speakerNames)
        guard guess != self.guess else { return }
        let name = guess ?? profile.name ?? ""
        self.guess = guess
        opening = name
        draft = name
        selection = TextSelection(range: name.startIndex..<name.endIndex)
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            SpeakerAvatar(speaker: profile.speakerID, name: profile.name, size: 40)
                .background { if isSpeaking { SpeakingRing(color: ringColor) } }
            VStack(alignment: .leading, spacing: 2) {
                Text(profile.label)
                    .font(.headline)
                    .foregroundStyle(TranscriptLineRow.tint(for: profile.speakerID))
                    .lineLimit(1)
                Text(stats)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if playback != nil, profile.clip != nil {
                Button(action: play) {
                    Image(systemName: isPlaying ? "stop.fill" : "play.fill")
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 16, height: 16)
                }
                // The popover is already glass, and glass on glass muddies both.
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
                .controlSize(.large)
                .help(isPlaying ? "Stop" : "Hear \(profile.label)")
                .accessibilityLabel(isPlaying ? "Stop" : "Hear \(profile.label)")
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var ringColor: Color {
        SpeakerPalette.color(for: profile.speakerID) ?? .accentColor
    }

    private var stats: String {
        let share = profile.share.formatted(.percent.precision(.fractionLength(0)))
        return String(localized: "\(LibraryFormat.length(profile.talkTime)) · \(share) of speaking time")
    }

    // MARK: - Samples

    private var samples: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(profile.samples) { line in
                SampleQuote(line: line, color: ringColor, playback: playback)
            }
        }
    }

    // MARK: - Naming

    @ViewBuilder
    private var naming: some View {
        let isTyping = draft != opening
        let query = isTyping ? draft : ""
        let clue = clue.flatMap { clue in
            let available = SpeakerNameSuggestions.suggestions(
                attendees: [clue.name], speakerNames: meeting.speakerNames, query: query
            )
            return available.isEmpty ? nil : clue
        }
        let clueName = clue.map { [$0.name] } ?? []
        let ranked = regulars?.regulars ?? []
        let attendees = SpeakerNameSuggestions.suggestions(
            attendees: SpeakerRegulars.ordered(meeting.attendees, by: ranked),
            speakerNames: meeting.speakerNames,
            excluding: clueName,
            query: query
        )
        // Regulars who are also invited already show as attendees, nearer the top.
        let usual = SpeakerNameSuggestions.suggestions(
            attendees: ranked.map(\.name),
            speakerNames: meeting.speakerNames,
            excluding: meeting.attendees + clueName,
            query: query
        )
        let recent = SpeakerNameSuggestions.suggestions(
            attendees: recent,
            speakerNames: meeting.speakerNames,
            excluding: meeting.attendees + ranked.map(\.name) + clueName,
            query: query
        )

        let usualShown = isTyping ? usual : Array(usual.prefix(5))
        // Past names are a long tail, so only a few unless the user is looking for one.
        let recentShown = isTyping ? recent : Array(recent.prefix(4))
        let names = clueName + attendees + usualShown + recentShown
        let typed = isTyping ? SpeakerNameChoice.typedName(draft, among: names) : nil
        // Only while nobody is the user. Gone while typing, when the lists narrow to matching
        // names.
        let offersMe = profile.speaker != .me && !isTyping && model.canPickUser(in: meeting)
        let rows = (typed.map { [SpeakerNameRow.typed($0)] } ?? [])
            + names.map(SpeakerNameRow.name)
            + (offersMe ? [.me] : [])
        let fallback = SpeakerNameChoice.defaultRow(in: rows, typed: isTyping ? draft : nil, guess: guess)
        let highlighted = highlight.row(in: rows, default: fallback)

        TextField("Name", text: typing, selection: $selection, prompt: Text("Name"))
            .textFieldStyle(.roundedBorder)
            .labelsHidden()
            .focused($isFieldFocused)
            .onSubmit { choose(highlighted) }
            .onKeyPress(.downArrow) { move(by: 1, in: rows, default: fallback) }
            .onKeyPress(.upArrow) { move(by: -1, in: rows, default: fallback) }
            .onExitCommand(perform: cancel)
            .accessibilityLabel("Name for Speaker \(profile.voice)")
            .accessibilityHint("Press Return to use the highlighted name and go to the next speaker. Up and Down Arrow choose another suggestion.")

        VStack(alignment: .leading, spacing: 8) {
            if let typed {
                SuggestionButton(
                    title: typed,
                    detail: String(localized: "New name"),
                    hint: "Uses the name exactly as typed",
                    isHighlighted: highlighted == .typed(typed)
                ) {
                    commit(typed)
                } icon: {
                    PersonAvatar(name: typed, size: 18)
                }
            }
            if let clue {
                SuggestionButton(
                    title: clue.name,
                    detail: clue.reason.explanation,
                    hint: "Uses this name for the speaker",
                    isHighlighted: highlighted == .name(clue.name)
                ) {
                    commit(clue.name)
                } icon: {
                    PersonAvatar(name: clue.name, size: 18)
                } accessory: {
                    Image(systemName: "sparkles")
                        .foregroundStyle(.tint)
                        .symbolRenderingMode(.hierarchical)
                }
            }
            section(names: attendees, highlighted: highlighted) { Text("Attendees") }
            if let project = regulars?.project {
                // Same symbol and colour as the project chip in the header.
                section(names: usualShown, highlighted: highlighted, help: { help(for: $0, in: project) }) {
                    Label {
                        Text("Usually in \(project.name)")
                    } icon: {
                        Image(systemName: project.symbol)
                            .imageScale(.small)
                            .foregroundStyle(ProjectGlyphStyle(color: project.color))
                    }
                    .labelStyle(.titleAndIcon)
                }
            }
            section(names: recentShown, highlighted: highlighted) { Text("Named Before") }
            // Set apart from the names and worded as an action, so it never reads as a person
            // called "This Is Me".
            if offersMe {
                Divider()
                    .padding(.horizontal, 6)
                SuggestionButton(
                    title: "This Is Me",
                    hint: "Shows this speaker as You",
                    isHighlighted: highlighted == .me,
                    isAction: true
                ) {
                    setUser(true)
                } icon: {
                    Image(systemName: "person.crop.circle.badge.checkmark")
                        .foregroundStyle(.tint)
                }
            }
        }
    }

    /// Updates the text and starts the highlight over from the best match, in the same change
    /// so the list never draws a frame with the old highlight against the new text.
    private var typing: Binding<String> {
        Binding {
            draft
        } set: { text in
            guard text != draft else { return }
            draft = text
            highlight.reset()
        }
    }

    private func choose(_ row: SpeakerNameRow?) {
        switch row {
        case .name(let name), .typed(let name): commit(name)
        case .me: setUser(true)
        case nil: commit(draft)
        }
    }

    private func move(by offset: Int, in rows: [SpeakerNameRow], default fallback: SpeakerNameRow?) -> KeyPress.Result {
        guard !rows.isEmpty else { return .ignored }
        highlight.move(by: offset, in: rows, default: fallback)
        // Focus stays in the field, so VoiceOver would otherwise not say where the highlight went.
        let row = highlight.row(in: rows, default: fallback)
        AccessibilityNotification.Announcement(row.map(spokenTitle) ?? draft).post()
        return .handled
    }

    private func spokenTitle(_ row: SpeakerNameRow) -> String {
        switch row {
        case .name(let name): name
        case .typed(let name): String(localized: "\(name), new name")
        case .me: String(localized: "This Is Me")
        }
    }

    private func help(for name: String, in project: Project) -> String? {
        guard let count = regulars?.regulars.first(where: { $0.name == name })?.meetings else { return nil }
        return count == 1
            ? String(localized: "Spoke in a meeting in \(project.name)")
            : String(localized: "Spoke in \(count) meetings in \(project.name)")
    }

    @ViewBuilder
    private func section(
        names: [String],
        highlighted: SpeakerNameRow?,
        help: @escaping (String) -> String? = { _ in nil },
        @ViewBuilder title: () -> some View
    ) -> some View {
        if !names.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                title()
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .accessibilityAddTraits(.isHeader)
                ForEach(names, id: \.self) { name in
                    SuggestionButton(
                        title: name,
                        hint: "Uses this name for the speaker",
                        isHighlighted: highlighted == .name(name)
                    ) {
                        commit(name)
                    } icon: {
                        PersonAvatar(name: name, size: 18)
                    }
                    .help(help(name) ?? "")
                }
            }
        }
    }
}

extension SpeakerNameClue.Reason {
    var explanation: String {
        switch self {
        case .introduced: String(localized: "Introduced themselves")
        case .addressed: String(localized: "Answered when called by name")
        }
    }
}

/// Something the speaker said, set off with their colour like a quote. Clicking plays just
/// that line, like the play button plays their clip: it stops by itself, and the transcript
/// behind the card stays where it is.
private struct SampleQuote: View {
    let line: TranscriptLine
    let color: Color
    let playback: PlaybackController?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    /// Played as a clip rather than from here on, so it ends with the line and the card's
    /// clip handling (stopping on another speaker or on close) covers it too.
    static func clip(for line: TranscriptLine) -> ClosedRange<TimeInterval> {
        line.start...max(line.start, line.end)
    }

    private var isPlaying: Bool {
        playback?.isPlaying(Self.clip(for: line)) ?? false
    }

    var body: some View {
        if let playback {
            Button {
                if isPlaying {
                    playback.stopClip()
                } else {
                    playback.playClip(Self.clip(for: line))
                }
            } label: {
                quote
            }
            .buttonStyle(.plain)
            .onHover { isHovered = $0 }
            .help(isPlaying ? "Stop" : "Play This Line")
            .accessibilityHint(isPlaying ? "Stops playing this line" : "Plays this line")
        } else {
            quote
        }
    }

    private var quote: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(line.text)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Group {
                if isPlaying {
                    Image(systemName: "speaker.wave.2.fill")
                        .foregroundStyle(color)
                        .symbolEffect(.variableColor.iterative, isActive: !reduceMotion)
                        .accessibilityHidden(true)
                } else {
                    Text(LibraryFormat.timecode(line.start))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
            }
            .font(.caption)
        }
        .font(.callout)
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .padding(.vertical, 4)
        .overlay(alignment: .leading) {
            Capsule()
                .fill(color.opacity(0.7))
                .frame(width: 3)
                .padding(.vertical, 4)
        }
        .background(isHovered ? AnyShapeStyle(.quaternary.opacity(0.6)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 6))
        .contentShape(.rect)
        .animation(.easeOut(duration: 0.12), value: isHovered)
    }
}

/// Rings around the avatar while the speaker's clip plays.
struct SpeakingRing: View {
    let color: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if reduceMotion {
            Circle()
                .stroke(color, lineWidth: 2)
                .padding(-3)
        } else {
            ZStack {
                ripple(delay: 0)
                ripple(delay: 0.5)
            }
        }
    }

    private func ripple(delay: Double) -> some View {
        Circle()
            .stroke(color, lineWidth: 2)
            .phaseAnimator([false, true]) { circle, expanded in
                circle
                    .scaleEffect(expanded ? 1.45 : 1)
                    .opacity(expanded ? 0 : 0.8)
            } animation: { expanded in
                expanded ? .easeOut(duration: 1).delay(delay) : nil
            }
    }
}

/// A page indicator dot per speaker: filled once they have a name. Clicking jumps there.
private struct SpeakerDot: View {
    let profile: SpeakerProfile
    let isCurrent: Bool
    let action: () -> Void

    var body: some View {
        let color = profile.speaker == .me ? Color.accentColor : SpeakerPalette.color(for: profile.speakerID) ?? .gray
        Button(action: action) {
            Circle()
                .fill(profile.isNamed ? AnyShapeStyle(color) : AnyShapeStyle(.clear))
                .overlay { Circle().strokeBorder(color, lineWidth: 1.5) }
                .frame(width: isCurrent ? 10 : 7, height: isCurrent ? 10 : 7)
                .frame(width: 12, height: 12)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .animation(.snappy, value: isCurrent)
        .animation(.snappy, value: profile.isNamed)
        .help(profile.label)
        .accessibilityLabel(profile.label)
        .accessibilityValue(profile.isNamed ? "Named" : "Not named")
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}

/// A choice to pick with one click. Highlights on hover like a menu item, since that is
/// what the list behaves like. The row Return would pick is highlighted more strongly, in the
/// accent colour like a selected menu item, so hovering another row never makes it unclear.
private struct SuggestionButton<Icon: View, Accessory: View>: View {
    let title: String
    var detail: String?
    let hint: String
    var isHighlighted = false
    /// Does something other than name the speaker, so it reads as an action, not a person.
    var isAction = false
    let action: () -> Void
    @ViewBuilder let icon: Icon
    @ViewBuilder let accessory: Accessory

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Label {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(title)
                            .foregroundStyle(isAction ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                            .lineLimit(1)
                        if let detail {
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                } icon: {
                    icon
                }
                Spacer(minLength: 0)
                accessory
                if isHighlighted {
                    Image(systemName: "return")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(background, in: .rect(cornerRadius: 6))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel(detail.map { "\(title), \($0)" } ?? title)
        .accessibilityHint(hint)
        .accessibilityAddTraits(isHighlighted ? .isSelected : [])
    }

    private var background: AnyShapeStyle {
        if isHighlighted { return AnyShapeStyle(.tint.opacity(0.2)) }
        return isHovered ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear)
    }
}

extension SuggestionButton where Accessory == EmptyView {
    init(
        title: String,
        detail: String? = nil,
        hint: String,
        isHighlighted: Bool = false,
        isAction: Bool = false,
        action: @escaping () -> Void,
        @ViewBuilder icon: () -> Icon
    ) {
        self.init(
            title: title, detail: detail, hint: hint, isHighlighted: isHighlighted, isAction: isAction,
            action: action, icon: icon, accessory: { EmptyView() }
        )
    }
}

#if DEBUG
private struct CardPreview: View {
    let title: String
    @State var voice: Int
    var showsRoster = true
    @Environment(AppModel.self) private var model

    var body: some View {
        SpeakerNamingCard(
            meeting: model.previewMeeting(title),
            voice: $voice,
            playback: .preview(at: 0, of: 60),
            showsRoster: showsRoster
        )
    }
}

// The transcript points to Priya, so the field opens with her name ready for Return.
#Preview("Best guess") {
    @Previewable @State var model = AppModel.preview(samples: true)
    CardPreview(title: "Planning Sync", voice: 3)
        .environment(model)
        .modelContainer(model.container)
}

#Preview("Name speakers") {
    @Previewable @State var model = AppModel.preview(samples: true)
    CardPreview(title: "Planning Sync", voice: 2)
        .environment(model)
        .modelContainer(model.container)
}

// As it opens from the speaker strip, whose chips stand in for the dots.
#Preview("In person") {
    @Previewable @State var model = AppModel.preview(samples: true)
    CardPreview(title: "Roadmap Workshop", voice: 1, showsRoster: false)
        .environment(model)
        .modelContainer(model.container)
}

#Preview("Named speaker") {
    @Previewable @State var model = AppModel.preview(samples: true)
    CardPreview(title: "Planning Sync", voice: 1)
        .environment(model)
        .modelContainer(model.container)
}

/// The planning sync as a mixed file of the call makes it when Maya, voice 1, was taken for the
/// user, who became voice 4. With `undone`, after "This Isn't Me" gave voice 1 back.
@MainActor private func wrongUserOnACall(_ model: AppModel, undone: Bool) -> AppModel {
    for segment in model.previewMeeting("Planning Sync").segments {
        if segment.voiceIndex == nil {
            segment.speakerRaw = Speaker.others.rawValue
            segment.voiceIndex = 4
        } else if segment.voiceIndex == 1 {
            segment.speakerRaw = (undone ? Speaker.others : .me).rawValue
        }
    }
    return model
}

#Preview("Wrong user on a call") {
    @Previewable @State var model = wrongUserOnACall(AppModel.preview(samples: true), undone: false)
    CardPreview(title: "Planning Sync", voice: 1)
        .environment(model)
        .modelContainer(model.container)
}

#Preview("Picking yourself on a call") {
    @Previewable @State var model = wrongUserOnACall(AppModel.preview(samples: true), undone: true)
    CardPreview(title: "Planning Sync", voice: 4)
        .environment(model)
        .modelContainer(model.container)
}
#endif
