import SwiftData
import SwiftUI

/// Everyone who speaks in the meeting, above the transcript. Clicking someone, or Name
/// Speakers, opens the naming card, which steps through the rest without any scrolling.
struct SpeakerStrip: View {
    let meeting: Meeting
    let profiles: [SpeakerProfile]
    /// The user's share in a call meeting, shown as a chip that cannot be named.
    var user: SpeakerUserShare?
    /// Nil when there is no audio to play.
    var playback: PlaybackController?
    /// Set by the Name Speakers command. Cleared here once the card is open.
    @Binding var namingRequested: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isNaming = false
    @State private var voice = 0
    /// Where each chip is, so the card points at the speaker it shows and follows along as
    /// Return moves on to the next.
    @State private var chipFrames: [Int: CGRect] = [:]
    @Namespace private var selection

    private static let space = "speaker-strip"

    private enum Entry: Identifiable {
        case voice(SpeakerProfile)
        case user(SpeakerUserShare)

        var id: Int {
            switch self {
            case .voice(let profile): profile.voice
            // Voices are numbered from 1, so 0 never collides.
            case .user: 0
            }
        }
    }

    /// In the order people first speak, like the transcript. The user is kept out of `profiles`
    /// because the naming card steps through those.
    private var entries: [Entry] {
        var entries = profiles.map(Entry.voice)
        if let user {
            let index = profiles.firstIndex { $0.firstStart > user.firstStart } ?? profiles.endIndex
            entries.insert(.user(user), at: index)
        }
        return entries
    }

    var body: some View {
        let unnamed = profiles.filter { !$0.isNamed }
        HStack(spacing: 8) {
            ScrollView(.horizontal) {
                HStack(spacing: 2) {
                    ForEach(entries) { entry in
                        switch entry {
                        case .voice(let profile): chip(profile)
                        case .user(let user): userChip(user)
                        }
                    }
                }
                .padding(.horizontal, 10)
                // Inside the scroll view, so the ring around a playing avatar has room.
                .padding(.vertical, 6)
            }
            .scrollIndicators(.never)
            if let first = unnamed.first {
                Button {
                    open(at: first.voice)
                } label: {
                    Text(unnamed.count == 1 ? "Name Speaker" : "Name \(unnamed.count) Speakers")
                        .font(.callout)
                        .contentTransition(.numericText())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Name the speakers one after another")
                .padding(.trailing, 14)
                .transition(.blurReplace)
            }
        }
        .coordinateSpace(.named(Self.space))
        .animation(.smooth(duration: 0.3), value: unnamed.count)
        .popover(
            isPresented: $isNaming,
            attachmentAnchor: .rect(.rect(chipFrames[voice] ?? .zero)),
            arrowEdge: .bottom
        ) {
            SpeakerNamingCard(meeting: meeting, voice: $voice, playback: playback, showsRoster: false)
        }
        .onChange(of: namingRequested, initial: true) { _, requested in
            guard requested else { return }
            namingRequested = false
            open(at: (unnamed.first ?? profiles.first)?.voice)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Speakers")
    }

    private func chip(_ profile: SpeakerProfile) -> some View {
        let isSelected = isNaming && voice == profile.voice
        return Button {
            open(at: profile.voice)
        } label: {
            HStack(spacing: 7) {
                SpeakerAvatar(speaker: profile.speakerID, name: profile.name, size: 24)
                    .background { if isSelected, isPlaying(profile) { SpeakingRing(color: color(for: profile)) } }
                VStack(alignment: .leading, spacing: 0) {
                    Text(profile.label)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(TranscriptLineRow.tint(for: profile.speakerID))
                        .lineLimit(1)
                    Text(profile.share, format: .percent.precision(.fractionLength(0)))
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.leading, 4)
            .padding(.trailing, 10)
            .padding(.vertical, 4)
            .background {
                if isSelected {
                    Capsule()
                        .fill(.quaternary)
                        .matchedGeometryEffect(id: "selection", in: selection)
                }
            }
            .modifier(HoverCapsule())
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: { chipFrames[profile.voice] = $0 }
        .help(profile.speaker == .me ? "Change Speaker" : "Name \(profile.label)")
        .accessibilityLabel(profile.label)
        .accessibilityValue(profile.isNamed ? "" : String(localized: "Not named"))
        .accessibilityHint("Shows what this speaker said and lets you name them")
        .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: isSelected)
    }

    /// Not a button: the user never needs naming, and there is nothing to step through.
    private func userChip(_ user: SpeakerUserShare) -> some View {
        HStack(spacing: 7) {
            SpeakerAvatar(speaker: .me, size: 24)
            VStack(alignment: .leading, spacing: 0) {
                Text(Speaker.me.label)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(TranscriptLineRow.tint(for: .me))
                    .lineLimit(1)
                Text(user.share, format: .percent.precision(.fractionLength(0)))
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.leading, 4)
        .padding(.trailing, 10)
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Speaker.me.label)
        .accessibilityValue(Text(user.share, format: .percent.precision(.fractionLength(0))))
    }

    private func isPlaying(_ profile: SpeakerProfile) -> Bool {
        guard let playback, let clip = profile.clip else { return false }
        return playback.isPlaying && playback.clip == clip
    }

    private func color(for profile: SpeakerProfile) -> Color {
        SpeakerPalette.color(for: profile.speakerID) ?? .accentColor
    }

    private func open(at voice: Int?) {
        guard let voice else { return }
        self.voice = voice
        isNaming = true
    }
}

/// Plain until hovered, so the strip reads as people rather than a row of buttons.
private struct HoverCapsule: ViewModifier {
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .background(isHovered ? AnyShapeStyle(.quaternary.opacity(0.5)) : AnyShapeStyle(.clear), in: .capsule)
            .onHover { isHovered = $0 }
            .animation(.easeOut(duration: 0.12), value: isHovered)
    }
}

#if DEBUG
#Preview("Speakers") {
    @Previewable @State var model = AppModel.preview(samples: true)
    @Previewable @State var requested = false
    let meeting = model.previewMeeting("Roadmap Workshop")
    SpeakerStrip(
        meeting: meeting,
        profiles: SpeakerRoster.profiles(from: meeting.sortedLines),
        user: SpeakerRoster.userShare(from: meeting.sortedLines),
        playback: .preview(at: 0, of: 60),
        namingRequested: $requested
    )
    .environment(model)
    .modelContainer(model.container)
    .frame(width: 640)
}
#endif
