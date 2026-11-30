import Foundation
import FoundationModels

/// What a single generation is for, which decides the shape of its output.
nonisolated enum GenerationKind: Sendable {
    case summary
    /// A summary in the user's own format instead of the standard sections.
    case documentSummary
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
    /// `asDocument` asks for the user's format, which the instructions then describe.
    func summarize(
        instructions: String,
        prompt: String,
        maximumTokens: Int,
        asDocument: Bool,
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
        case .documentSummary: GeneratedDocumentSummary.generationSchema
        case .condense: nil
        case .projectChoice(let labels): try? ProjectChooser.schema(labels: labels)
        }
        return await budget.overhead(model: model, instructions: instructions, schema: schema)
    }

    func summarize(
        instructions: String,
        prompt: String,
        maximumTokens: Int,
        asDocument: Bool,
        emit: @escaping @Sendable (MeetingSummary) -> Void
    ) async throws -> MeetingSummary {
        let session = LanguageModelSession(model: model, instructions: instructions)
        let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: maximumTokens)
        if asDocument {
            return try await Self.collect(
                session.streamResponse(to: prompt, generating: GeneratedDocumentSummary.self, options: options),
                partial: MeetingSummary.init, complete: { MeetingSummary(try GeneratedDocumentSummary($0)) }, emit: emit
            )
        }
        return try await Self.collect(
            session.streamResponse(to: prompt, generating: GeneratedSummary.self, options: options),
            partial: MeetingSummary.init, complete: { MeetingSummary(try GeneratedSummary($0)) }, emit: emit
        )
    }

    /// Emits each snapshot that changed the summary and returns the finished one. The last
    /// raw content is read again as the complete type, which catches what the partial type
    /// lets through half-written.
    private static func collect<Content: Generable>(
        _ stream: LanguageModelSession.ResponseStream<Content>,
        partial: (Content.PartiallyGenerated) -> MeetingSummary,
        complete: (GeneratedContent) throws -> MeetingSummary,
        emit: (MeetingSummary) -> Void
    ) async throws -> MeetingSummary {
        var latest: MeetingSummary?
        var lastRaw: GeneratedContent?
        for try await snapshot in stream {
            try Task.checkCancellation()
            lastRaw = snapshot.rawContent
            let summary = partial(snapshot.content)
            if summary != latest {
                latest = summary
                emit(summary)
            }
        }
        if let lastRaw, let summary = try? complete(lastRaw) {
            return summary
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
