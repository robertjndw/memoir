import Foundation
import FoundationModels

/// Settles an ambiguous project suggestion with the language model. The model only ever
/// picks a label ("none", "1" ... "n"), constrained by the schema, and the label is mapped
/// back to a project here: a project name the model writes is never trusted, so it cannot
/// invent a project or be talked into one by a meeting title.
nonisolated struct ProjectChooser: Sendable {
    let model: SystemLanguageModel
    let request: ProjectChoiceRequest

    static let noneLabel = "none"
    static let choiceProperty = "choice"

    private struct Layout {
        var examplesPerProject: Int
        var summaryTokens: Int
        var exampleTokens: Int
    }

    private static let fullLayout = Layout(examplesPerProject: 3, summaryTokens: 160, exampleTokens: 60)
    private static let compactLayout = Layout(examplesPerProject: 2, summaryTokens: 80, exampleTokens: 30)

    /// "none" first, so it is what the model sees as the default way out.
    static func labels(count: Int) -> [String] {
        [noneLabel] + (0..<max(0, count)).map { String($0 + 1) }
    }

    static func schema(candidateCount: Int) throws -> GenerationSchema {
        let choice = DynamicGenerationSchema(
            name: "ProjectNumber",
            description: "The number of the project the new meeting belongs to, or none",
            anyOf: labels(count: candidateCount)
        )
        let root = DynamicGenerationSchema(
            name: "ProjectChoice",
            properties: [.init(name: choiceProperty, schema: choice)]
        )
        return try GenerationSchema(root: root, dependencies: [])
    }

    /// Anything but exactly one of the labels means no choice.
    static func projectID(for label: String, in candidates: [ProjectChoiceRequest.Candidate]) -> UUID? {
        let label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let number = Int(label), String(number) == label, candidates.indices.contains(number - 1) else { return nil }
        return candidates[number - 1].project.id
    }

    func run() async throws -> UUID? {
        var request = request
        request.candidates = Array(request.candidates.prefix(ProjectScoring.shortlistSize))
        guard !request.candidates.isEmpty else { return nil }

        let schema = try Self.schema(candidateCount: request.candidates.count)
        let instructions = Prompts.projectChoiceInstructions
        let sample = Prompts.projectChoicePrompt(
            request, examplesPerProject: Self.fullLayout.examplesPerProject,
            summaryTokens: Self.fullLayout.summaryTokens, exampleTokens: Self.fullLayout.exampleTokens,
            estimator: TokenEstimator()
        )
        let budget = await ContextBudget.make(model: model, sample: sample)
        let overhead = await budget.overhead(model: model, instructions: instructions, schema: schema)

        do {
            return try await choose(request, compact: false, schema: schema, budget: budget, overhead: overhead)
        } catch where IntelligenceError.isContextOverflow(error) {
            return try await choose(request, compact: true, schema: schema, budget: budget, overhead: overhead)
        }
    }

    private func choose(
        _ request: ProjectChoiceRequest,
        compact: Bool,
        schema: GenerationSchema,
        budget: ContextBudget,
        overhead: Int
    ) async throws -> UUID? {
        let prompt = Self.fittedPrompt(
            request,
            layout: compact ? Self.compactLayout : Self.fullLayout,
            limit: budget.projectChoiceInput(overhead: overhead, compact: compact),
            estimator: budget.estimator
        )
        // One retry: a suggestion that arrives late is worth less than none, and the next
        // summary gives the meeting another chance anyway.
        let response = try await Summarizer.withTransientRetry(delays: [.seconds(2)]) {
            let session = LanguageModelSession(model: model, instructions: Prompts.projectChoiceInstructions)
            return try await session.respond(
                to: prompt,
                schema: schema,
                options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: budget.projectChoiceOutput)
            )
        }
        let label = try response.content.value(String.self, forProperty: Self.choiceProperty)
        return Self.projectID(for: label, in: request.candidates)
    }

    /// Drops example meetings until the prompt fits, rather than cutting it off, which would
    /// lose the question and the closing fence.
    private static func fittedPrompt(
        _ request: ProjectChoiceRequest,
        layout: Layout,
        limit: Int,
        estimator: TokenEstimator
    ) -> String {
        var examples = layout.examplesPerProject
        while true {
            let prompt = Prompts.projectChoicePrompt(
                request, examplesPerProject: examples, summaryTokens: layout.summaryTokens,
                exampleTokens: layout.exampleTokens, estimator: estimator
            )
            if estimator.tokens(prompt) <= limit || examples <= 1 { return prompt }
            examples -= 1
        }
    }
}
