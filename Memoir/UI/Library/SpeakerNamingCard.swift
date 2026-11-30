import SwiftData
import SwiftUI

/// Names the identified voices of a meeting one after another, without going looking for them
/// in the transcript. Each speaker shows a few things they said and a clip to hear, plus names
/// the transcript itself points to.
///
/// Return keeps the name and moves on to the next unnamed speaker, so a whole room is named by
/// typing and pressing Return. Escape or clicking elsewhere leaves the current name as it was,
/// like renaming in Finder.
struct SpeakerNamingCard: View {
    let meeting: Meeting
    @Binding var voice: Int
    /// Nil when there is no audio to play excerpts from.
    var playback: PlaybackController?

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

            HStack(spacing: 6) {
                ForEach(profiles) { profile in
                    SpeakerDot(profile: profile, isCurrent: profile.voice == voice) {
                        go(to: profile.voice, forward: profile.voice > voice)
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
    @FocusState private var isFieldFocused: Bool
    private let original: String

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
        let name = profile.name ?? ""
        original = name
        _draft = State(initialValue: name)
        // Selected so typing replaces the old name right away.
        _selection = State(initialValue: TextSelection(range: name.startIndex..<name.endIndex))
    }

    private var isPlaying: Bool {
        guard let playback, let clip = profile.clip else { return false }
        return playback.isPlaying && playback.clip == clip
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
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            SpeakerAvatar(speaker: profile.speakerID, name: profile.name, size: 40)
                .background { if isPlaying { SpeakingRing(color: ringColor) } }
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
                .buttonStyle(.glass)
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
        return String(localized: "\(LibraryFormat.length(profile.talkTime)) · \(share) of the talking")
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
        let isTyping = draft != original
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

        TextField("Name", text: $draft, selection: $selection, prompt: Text("Speaker \(profile.voice)"))
            .textFieldStyle(.roundedBorder)
            .labelsHidden()
            .focused($isFieldFocused)
            .onSubmit { commit(draft) }
            .onExitCommand(perform: cancel)
            .accessibilityLabel("Name for Speaker \(profile.voice)")
            .accessibilityHint("Press Return to save and go to the next speaker")

        VStack(alignment: .leading, spacing: 8) {
            if let clue {
                SuggestionButton(title: clue.name, detail: clue.reason.explanation, hint: "Uses this name for the speaker") {
                    commit(clue.name)
                } icon: {
                    PersonAvatar(name: clue.name, size: 18)
                } accessory: {
                    Image(systemName: "sparkles")
                        .foregroundStyle(.tint)
                        .symbolRenderingMode(.hierarchical)
                }
            }
            // Only where the recording could not tell who the user is. Gone while typing, when
            // the lists below narrow to matching names.
            if profile.speaker == .unknown, !isTyping, model.canPickUser(in: meeting) {
                SuggestionButton(title: "This Is Me", hint: "Shows this speaker as You") {
                    setUser(true)
                } icon: {
                    SpeakerAvatar(speaker: .me, size: 18)
                }
            }
            section(names: attendees) { Text("Attendees") }
            if let project = regulars?.project {
                // Same symbol and colour as the project chip in the header.
                section(names: isTyping ? usual : Array(usual.prefix(5)), help: { help(for: $0, in: project) }) {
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
            // Past names are a long tail, so only a few unless the user is looking for one.
            section(names: isTyping ? recent : Array(recent.prefix(4))) { Text("Named Before") }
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
                    SuggestionButton(title: name, hint: "Uses this name for the speaker") {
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

/// Something the speaker said, set off with their colour like a quote. Clicking plays it in
/// context, and the transcript follows to where it was said.
private struct SampleQuote: View {
    let line: TranscriptLine
    let color: Color
    let playback: PlaybackController?

    @State private var isHovered = false

    var body: some View {
        if let playback {
            Button {
                playback.seek(to: line.start, play: true)
            } label: {
                quote
            }
            .buttonStyle(.plain)
            .onHover { isHovered = $0 }
            .help("Play from \(LibraryFormat.timecode(line.start))")
            .accessibilityHint("Plays the recording from here")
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
            Text(LibraryFormat.timecode(line.start))
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.tertiary)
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
/// what the list behaves like.
private struct SuggestionButton<Icon: View, Accessory: View>: View {
    let title: String
    var detail: String?
    let hint: String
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
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isHovered ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 6))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel(detail.map { "\(title), \($0)" } ?? title)
        .accessibilityHint(hint)
    }
}

extension SuggestionButton where Accessory == EmptyView {
    init(title: String, detail: String? = nil, hint: String, action: @escaping () -> Void, @ViewBuilder icon: () -> Icon) {
        self.init(title: title, detail: detail, hint: hint, action: action, icon: icon, accessory: { EmptyView() })
    }
}

#if DEBUG
private struct CardPreview: View {
    let title: String
    @State var voice: Int
    @Environment(AppModel.self) private var model

    var body: some View {
        SpeakerNamingCard(
            meeting: model.previewMeeting(title),
            voice: $voice,
            playback: .preview(at: 0, of: 60)
        )
    }
}

#Preview("Name speakers") {
    @Previewable @State var model = AppModel.preview(samples: true)
    CardPreview(title: "Planning Sync", voice: 3)
        .environment(model)
        .modelContainer(model.container)
}

#Preview("In person") {
    @Previewable @State var model = AppModel.preview(samples: true)
    CardPreview(title: "Roadmap Workshop", voice: 1)
        .environment(model)
        .modelContainer(model.container)
}

#Preview("Named speaker") {
    @Previewable @State var model = AppModel.preview(samples: true)
    CardPreview(title: "Planning Sync", voice: 1)
        .environment(model)
        .modelContainer(model.container)
}
#endif
