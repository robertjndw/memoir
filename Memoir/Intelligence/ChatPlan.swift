import Foundation

/// What one question is answered with: the instructions and the tools the model may call.
/// Worked out the same way for every model, so only the transport differs between them.
nonisolated struct ChatPlan: Sendable {
    nonisolated enum Tool: Sendable, Equatable {
        /// Only offered in a meeting chat, and always about that meeting.
        case searchTranscript
        case searchMeetings
        case listMeetings
    }

    var instructions: String
    var tools: [Tool]
    /// Tokens one tool result may take.
    var toolBudget: Int

    static func make(
        scope: ChatScope,
        index: RetrievalIndex,
        turns: [ChatTurn],
        compact: Bool,
        budget: ContextBudget
    ) async throws -> ChatPlan {
        let estimator = budget.estimator
        let history = AppleChatSession.historyText(turns, budget: budget.chatHistory(compact: compact), estimator: estimator)
        let toolBudget = budget.toolOutput(compact: compact)
        switch scope {
        case .meeting(let id):
            guard let digest = await index.digest(id) else { throw IntelligenceError.meetingNotFound }
            let summary = digest.summary
                .map(Prompts.summaryText)
                .flatMap { $0.isEmpty ? nil : estimator.truncate($0, toTokens: budget.meetingSummary(compact: compact)) }
            let header = Prompts.meetingHeader(digest)
            let lines = await index.lines(of: id)
            let transcript = TranscriptFormat.render(lines)
            let withoutTranscript = Prompts.meetingChatInstructions(
                meeting: header, summary: summary, transcript: nil, history: history, today: .now
            )
            if !compact, !lines.isEmpty, budget.canInlineTranscript(
                transcriptTokens: estimator.tokens(transcript),
                otherInstructionTokens: estimator.tokens(withoutTranscript)
            ) {
                let instructions = Prompts.meetingChatInstructions(
                    meeting: header, summary: summary, transcript: transcript, history: history, today: .now
                )
                return ChatPlan(instructions: instructions, tools: [], toolBudget: toolBudget)
            }
            return ChatPlan(instructions: withoutTranscript, tools: [.searchTranscript], toolBudget: toolBudget)

        case .library, .project:
            // A project chat is the library chat over the project's meetings only: the index
            // was built on a `ProjectCorpus`, so the tools cannot see anything else.
            let digests = await index.digests()
            let recent = digests.prefix(compact ? 3 : 8).map { "- " + RetrievalIndex.meetingLine($0) }
            var project: String?
            if case .project(let id) = scope {
                // Every digest here carries the project. With none, the name is simply unknown.
                project = digests.lazy.compactMap(\.project).first { $0.id == id }?.name ?? ""
            }
            let instructions = Prompts.libraryChatInstructions(
                meetingCount: digests.count,
                recentMeetings: recent.joined(separator: "\n"),
                project: project,
                history: history,
                today: .now
            )
            return ChatPlan(instructions: instructions, tools: [.searchMeetings, .listMeetings], toolBudget: toolBudget)
        }
    }
}
