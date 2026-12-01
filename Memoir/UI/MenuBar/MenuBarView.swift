import AppKit
import SwiftData
import SwiftUI

struct MenuBarView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        MenuHeightLimit(maxHeight: Self.availableHeight) {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 12) {
                    if let message = model.errorMessage {
                        MenuErrorBanner(message: message) { model.errorMessage = nil }
                            .transition(.blurReplace)
                    }
                    if !model.settings.hasCompletedOnboarding {
                        FinishSetupRow { openWindow(id: AppModel.WindowID.onboarding) }
                            .transition(.blurReplace)
                    }
                    content
                }
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 10)

                MenuBarFooter()
            }
            .frame(width: 320)
        }
        // Every animation that changes the height of the content belongs up here, where it
        // covers the footer too. One scoped to a subview animates the rows above the footer
        // while the footer itself jumps, so for a moment they draw over it.
        .animation(.smooth(duration: 0.3), value: model.recordingState)
        .animation(.smooth(duration: 0.3), value: model.errorMessage)
        .animation(.smooth(duration: 0.3), value: model.lastRecording)
        .animation(.smooth(duration: 0.3), value: model.upcomingMeeting)
        .animation(.smooth(duration: 0.3), value: isSummarizingFinished)
        .animation(.smooth(duration: 0.3), value: finishedHasSuggestion)
        // Keyed on the state rather than the click, so a failed start gives no feedback.
        .sensoryFeedback(.levelChange, trigger: model.isRecording)
        .onAppear {
            // Previews set up their state in advance, and the inert services would clear it
            // again (no calendar access, so no Up Next card).
            guard !ProcessInfo.processInfo.isRunningForPreviews else { return }
            model.refresh()
        }
    }

    /// The window opens below the menu bar and can't grow past the bottom of the screen; the
    /// margin leaves room for the gap under the menu bar and the window's shadow.
    private static var availableHeight: CGFloat {
        let screen = NSScreen.main ?? NSScreen.screens.first
        return (screen?.visibleFrame.height ?? 800) - 24
    }

    private var isSummarizingFinished: Bool {
        model.lastRecording.flatMap { model.summaryActivity[$0.meetingID] }?.isRunning == true
    }

    private var finishedHasSuggestion: Bool {
        guard let meeting = model.lastRecording.flatMap({ model.meeting(with: $0.meetingID) }) else { return false }
        return model.suggestedProject(for: meeting) != nil
    }

    @ViewBuilder private var content: some View {
        switch model.recordingState {
        case .idle:
            IdleView().transition(.blurReplace)
        case .starting:
            StatusRow(title: "Starting…").transition(.blurReplace)
        case .recording:
            RecordingView().transition(.blurReplace)
        case .finishing:
            StatusRow(title: "Saving recording…").transition(.blurReplace)
        }
    }
}

/// Sizes the menu to its content like `fixedSize(horizontal: false, vertical: true)`, which
/// the window needs to fit the content at all, but never taller than `maxHeight`. Past that
/// the content is offered `maxHeight` instead, so its flexible part (the Recent rows) gives
/// way and the footer stays on screen, rather than everything overflowing the window.
private nonisolated struct MenuHeightLimit: Layout {
    var maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        return content.sizeThatFits(contentProposal(width: proposal.width, for: content))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let content = subviews.first else { return }
        content.place(at: bounds.origin, anchor: .topLeading, proposal: contentProposal(width: bounds.width, for: content))
    }

    /// Ignores the proposed height on purpose, as `fixedSize` does.
    private func contentProposal(width: CGFloat?, for content: LayoutSubview) -> ProposedViewSize {
        let ideal = content.sizeThatFits(ProposedViewSize(width: width, height: nil))
        return ProposedViewSize(width: width, height: ideal.height > maxHeight ? maxHeight : nil)
    }
}

/// Small secondary heading, as in the Control Center and Wi-Fi menus.
struct MenuSectionHeader: View {
    let title: LocalizedStringKey

    init(_ title: LocalizedStringKey) { self.title = title }

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Row chrome shared by every clickable line: a rounded hover highlight like native menu items.
struct MenuRowStyle: ButtonStyle {
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(.primary.opacity(configuration.isPressed ? 0.14 : hovering ? 0.08 : 0))
            }
            .contentShape(.rect(cornerRadius: 8))
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.1), value: hovering)
    }
}

struct StatusRow: View {
    let title: LocalizedStringKey

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(title).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .accessibilityElement(children: .combine)
    }
}

struct MenuErrorBanner: View {
    let message: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
                .accessibilityHidden(true)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .help("Dismiss")
            .accessibilityLabel("Dismiss error")
        }
        .padding(.horizontal, 8)
        .accessibilityElement(children: .contain)
    }
}

struct FinishSetupRow: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "checklist")
                    .foregroundStyle(.tint)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                Text("Finish Setup")
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .buttonStyle(MenuRowStyle())
        .accessibilityLabel("Finish Setup")
        .accessibilityHint("Opens the setup window")
    }
}

#if DEBUG
#Preview("Idle") {
    @Previewable @State var model = AppModel.preview()
    MenuBarView()
        .environment(model)
        .modelContainer(model.container)
}

#Preview("Recording") {
    @Previewable @State var model = AppModel.preview(hasCompletedOnboarding: true) {
        $0.simulateRecording(
            Meeting(title: "Design Review"),
            lines: Meeting.sampleLines,
            volatile: [.others: "Works for me, I'll tell"]
        )
    }
    MenuBarView()
        .environment(model)
        .modelContainer(model.container)
}

#Preview("Starting") {
    @Previewable @State var model = AppModel.preview(hasCompletedOnboarding: true) { $0.simulate(.starting) }
    MenuBarView()
        .environment(model)
        .modelContainer(model.container)
}

#Preview("Saving") {
    @Previewable @State var model = AppModel.preview(hasCompletedOnboarding: true) { $0.simulate(.finishing(UUID())) }
    MenuBarView()
        .environment(model)
        .modelContainer(model.container)
}

#Preview("Error") {
    @Previewable @State var model = AppModel.preview(hasCompletedOnboarding: true) {
        $0.errorMessage = "Live transcription is unavailable: the speech model for English is not installed."
    }
    MenuBarView()
        .environment(model)
        .modelContainer(model.container)
}
#endif
