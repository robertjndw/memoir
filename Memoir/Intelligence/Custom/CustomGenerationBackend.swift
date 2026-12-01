import Foundation

/// Summaries and project choice on a custom model server. There is no guided generation
/// there, so the output format is asked for in words and read leniently.
nonisolated struct CustomGenerationBackend: GenerationBackend {
    let client: ChatCompletionsClient

    func budget(sample: String) async -> ContextBudget {
        ContextBudget(contextSize: client.configuration.contextSize, estimator: TokenEstimator())
    }

    func overhead(_ kind: GenerationKind, instructions: String, budget: ContextBudget) async -> Int {
        let format = switch kind {
        case .summary: Prompts.summaryJSONFormat
        case .documentSummary: Prompts.documentJSONFormat
        case .condense: ""
        case .projectChoice: Prompts.projectChoiceFormat
        }
        return budget.estimator.tokens(instructions) + budget.estimator.tokens(format) + 80
    }

    func summarize(
        instructions: String,
        prompt: String,
        maximumTokens: Int,
        format: String?,
        emit: @escaping @Sendable (MeetingSummary) -> Void
    ) async throws -> MeetingSummary {
        var latest: MeetingSummary?
        // The format itself is already in the instructions. This is only the reply's shape.
        let shape = format == nil ? Prompts.summaryJSONFormat : Prompts.documentJSONFormat
        let reply = try await client.send(
            [
                .init(role: .system, content: instructions + "\n\n" + shape),
                .init(role: .user, content: prompt),
            ],
            jsonObject: true
        ) { text in
            guard let partial = MeetingSummary(json: text), !partial.isBlank, partial != latest else { return }
            latest = partial
            emit(partial)
        }
        guard let summary = MeetingSummary(json: reply.content), !summary.isBlank else {
            throw ChatCompletions.visibleText(reply.content).isEmpty
                ? RemoteModelError.emptyResponse
                : RemoteModelError.invalidResponse
        }
        return summary
    }

    func condense(instructions: String, prompt: String, maximumTokens: Int) async throws -> String {
        let reply = try await client.send([
            .init(role: .system, content: instructions),
            .init(role: .user, content: prompt),
        ])
        let notes = ChatCompletions.visibleText(reply.content)
        guard !notes.isEmpty else { throw RemoteModelError.emptyResponse }
        return notes
    }

    func choose(instructions: String, prompt: String, labels: [String], maximumTokens: Int) async throws -> String {
        let reply = try await client.send([
            .init(role: .system, content: instructions + "\n\n" + Prompts.projectChoiceFormat),
            .init(role: .user, content: prompt),
        ])
        return Self.label(in: reply.content, labels: labels)
    }

    /// The answer when it is one of the labels and nothing but. A model that explains itself
    /// or names two projects did not clearly choose, which counts as none.
    static func label(in answer: String, labels: [String]) -> String {
        let words = ChatCompletions.visibleText(answer)
            .lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
        guard words.count == 1, labels.contains(words[0]) else { return ProjectChooser.noneLabel }
        return words[0]
    }
}
