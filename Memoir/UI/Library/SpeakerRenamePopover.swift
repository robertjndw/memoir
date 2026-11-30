import SwiftData
import SwiftUI

/// Names one identified voice for the whole meeting. Return keeps the name, Escape or clicking
/// elsewhere leaves it as it was, like renaming in Finder.
struct SpeakerRenamePopover: View {
    let meeting: Meeting
    let voice: Int

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var draft: String
    @State private var selection: TextSelection?
    @FocusState private var isFieldFocused: Bool
    private let original: String

    init(meeting: Meeting, voice: Int) {
        self.meeting = meeting
        self.voice = voice
        let name = meeting.speakerNames[voice] ?? ""
        original = name
        _draft = State(initialValue: name)
        // Selected so typing replaces the old name right away.
        _selection = State(initialValue: TextSelection(range: name.startIndex..<name.endIndex))
    }

    /// New speakers are about to be numbered, which would put this name on someone else.
    private var isIdentifying: Bool { model.enhancing[meeting.id] != nil }

    /// The side this voice is on. `.me` once the user picked it as their own.
    private var speaker: Speaker? {
        meeting.segments.first { $0.voiceIndex == voice }?.speaker
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if speaker == .me {
                SuggestionButton(title: "This Isn't Me", hint: "Shows this speaker as Speaker \(voice) again") {
                    setUser(false)
                } icon: {
                    SpeakerAvatar(speaker: SpeakerID(speaker: .unknown, voice: voice), size: 18)
                }
            } else {
                naming
            }
            if isIdentifying {
                Text("Speakers are being identified. You can name them when that's done.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(isIdentifying)
        .frame(width: 240)
        .padding(12)
        .onAppear { isFieldFocused = true }
    }

    @ViewBuilder
    private var naming: some View {
        let isTyping = draft != original
        let suggestions = SpeakerNameSuggestions.suggestions(
            attendees: meeting.attendees,
            speakerNames: meeting.speakerNames,
            query: isTyping ? draft : ""
        )
        TextField("Name", text: $draft, selection: $selection, prompt: Text("Speaker \(voice)"))
            .textFieldStyle(.roundedBorder)
            .labelsHidden()
            .focused($isFieldFocused)
            .onSubmit { commit(draft) }
            .onExitCommand { dismiss() }
            .accessibilityLabel("Name for Speaker \(voice)")
        // Only where the recording could not tell who the user is. Gone while typing, when
        // the list below narrows to matching names.
        if speaker == .unknown, !isTyping, model.canPickUser(in: meeting) {
            SuggestionButton(title: "This Is Me", hint: "Shows this speaker as You") {
                setUser(true)
            } icon: {
                SpeakerAvatar(speaker: .me, size: 18)
            }
        }
        if !suggestions.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text("Attendees")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .accessibilityAddTraits(.isHeader)
                ForEach(suggestions, id: \.self) { name in
                    SuggestionButton(title: name, hint: "Uses this name for the speaker") {
                        commit(name)
                    } icon: {
                        PersonAvatar(name: name, size: 18)
                    }
                }
            }
        }
    }

    private func setUser(_ isUser: Bool) {
        guard !isIdentifying else { return }
        model.setUser(isUser, voice: voice, in: meeting)
        dismiss()
    }

    private func commit(_ name: String) {
        guard !isIdentifying else { return }
        model.renameSpeaker(voice, to: name, in: meeting)
        dismiss()
    }
}

/// A choice to pick with one click. Highlights on hover like a menu item, since that is
/// what the list behaves like.
private struct SuggestionButton<Icon: View>: View {
    let title: String
    let hint: String
    let action: () -> Void
    @ViewBuilder let icon: Icon

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Label {
                Text(title)
                    .lineLimit(1)
            } icon: {
                icon
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isHovered ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 6))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel(title)
        .accessibilityHint(hint)
    }
}

#if DEBUG
#Preview("Rename speaker") {
    @Previewable @State var model = AppModel.preview(samples: true)
    SpeakerRenamePopover(meeting: model.previewMeeting("Planning Sync"), voice: 2)
        .environment(model)
        .modelContainer(model.container)
}

#Preview("Rename in person") {
    @Previewable @State var model = AppModel.preview(samples: true)
    SpeakerRenamePopover(meeting: model.previewMeeting("Roadmap Workshop"), voice: 1)
        .environment(model)
        .modelContainer(model.container)
}

#Preview("Rename named speaker") {
    @Previewable @State var model = AppModel.preview(samples: true)
    SpeakerRenamePopover(meeting: model.previewMeeting("Planning Sync"), voice: 1)
        .environment(model)
        .modelContainer(model.container)
}
#endif
