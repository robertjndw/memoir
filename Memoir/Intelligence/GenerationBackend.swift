import Foundation
import FoundationModels

/// What a single generation is for, which decides the shape of its output.
nonisolated enum GenerationKind: Sendable {
    case summary
    case condense
    case projectChoice(labels: [String])
}

/// The model-specific half of summaries and project choice. `Summarizer` and `ProjectChooser`
/// own the planning (budgets, map-reduce, retries) and hand each single request to one of
/// these, so the on-device model and a custom server go through the same steps.
nonisolated protocol GenerationBackend: Sendable {
    func budget(sample: String) async -> ContextBudget
    /// Tokens the instructions and the output format of one request take up.
    func overhead(_ kind: GenerationKind, instructions: String, budget: ContextBudget) async -> Int
    /// `emit` gets the summary as far as it is written, each call replacing the last.
    func summarize(
        instructions: String,
        prompt: String,
        maximumTokens: Int,
        emit: @escaping @Sendable (MeetingSummary) -> Void
    ) async throws -> MeetingSummary
    func condense(instructions: String, prompt: String, maximumTokens: Int) async throws -> String
    /// One of `labels`. The caller treats anything else as no choice.
    func choose(instructions: String, prompt: String, labels: [String], maximumTokens: Int) async throws -> String
}

/// The on-device system model, with guided generation doing the structuring.
nonisolated struct AppleGenerationBackend: GenerationBackend {
    let model: SystemLanguageModel

    func budget(sample: String) async -> ContextBudget {
        await ContextBudget.make(model: model, sample: sample)
    }

    func overhead(_ kind: GenerationKind, instructions: String, budget: ContextBudget) async -> Int {
        let schema: GenerationSchema? = switch kind {
        case .summary: GeneratedSummary.generationSchema
        case .condense: nil
        case .projectChoice(let labels): try? ProjectChooser.schema(labels: labels)
        }
        return await budget.overhead(model: model, instructions: instructions, schema: schema)
    }

    func summarize(
        instructions: String,
        prompt: String,
        maximumTokens: Int,
        emit: @escaping @Sendable (MeetingSummary) -> Void
    ) async throws -> MeetingSummary {
        let session = LanguageModelSession(model: model, instructions: instructions)
        let stream = session.streamResponse(
            to: prompt,
            generating: GeneratedSummary.self,
            options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: maximumTokens)
        )
        var latest: MeetingSummary?
        var lastRaw: GeneratedContent?
        for try await snapshot in stream {
            try Task.checkCancellation()
            lastRaw = snapshot.rawContent
            let partial = MeetingSummary(snapshot.content)
            if partial != latest {
                latest = partial
                emit(partial)
            }
        }
        if let lastRaw, let complete = try? GeneratedSummary(lastRaw) {
            return MeetingSummary(complete)
        }
        guard let latest else { throw IntelligenceError.failed("") }
        return latest
    }

    func condense(instructions: String, prompt: String, maximumTokens: Int) async throws -> String {
        let session = LanguageModelSession(model: model, instructions: instructions)
        return try await session.respond(
            to: prompt,
            options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: maximumTokens)
        ).content
    }

    func choose(instructions: String, prompt: String, labels: [String], maximumTokens: Int) async throws -> String {
        let session = LanguageModelSession(model: model, instructions: instructions)
        let response = try await session.respond(
            to: prompt,
            schema: try ProjectChooser.schema(labels: labels),
            options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: maximumTokens)
        )
        return try response.content.value(String.self, forProperty: ProjectChooser.choiceProperty)
    }
}
