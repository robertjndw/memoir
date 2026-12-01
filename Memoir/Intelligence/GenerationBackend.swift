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
    /// `format` is the user's format as the instructions give it, nil for the standard sections.
    func summarize(
        instructions: String,
        prompt: String,
        maximumTokens: Int,
        format: String?,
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
        // The document is plain text. The header call afterwards has a session of its own.
        case .documentSummary: nil
        case .condense: nil
        case .projectChoice(let labels): try? ProjectChooser.schema(labels: labels)
        }
        return await budget.overhead(model: model, instructions: instructions, schema: schema)
    }

    func summarize(
        instructions: String,
        prompt: String,
        maximumTokens: Int,
        format: String?,
        emit: @escaping @Sendable (MeetingSummary) -> Void
    ) async throws -> MeetingSummary {
        if let format {
            return try await summarizeAsDocument(
                format: format, instructions: instructions, prompt: prompt, maximumTokens: maximumTokens, emit: emit
            )
        }
        let session = LanguageModelSession(model: model, instructions: instructions)
        let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: maximumTokens)
        return try await Self.collect(
            session.streamResponse(to: prompt, generating: GeneratedSummary.self, options: options),
            partial: MeetingSummary.init, complete: { MeetingSummary(try GeneratedSummary($0)) }, emit: emit
        )
    }

    /// The document as plain text, then its overview and title from a short call of their
    /// own. See `GeneratedSummaryHeader` for why it is not one structured reply.
    ///
    /// On a busy meeting the on-device model can spend the whole output on the first sections
    /// and never reach the rest. Those are then written one at a time, each with a share of
    /// the output, and the section the limit cut off is trimmed back to whole items. Writing
    /// every section on its own from the start reads worse: the model copies more of the
    /// material verbatim when it sees only one section.
    private func summarizeAsDocument(
        format: String,
        instructions: String,
        prompt: String,
        maximumTokens: Int,
        emit: @escaping @Sendable (MeetingSummary) -> Void
    ) async throws -> MeetingSummary {
        func draft(_ text: String) -> MeetingSummary {
            MeetingSummary.cleaned(title: "", overview: "", document: text)
        }

        var whole = ""
        let session = LanguageModelSession(model: model, instructions: instructions)
        for try await snapshot in session.streamResponse(
            to: prompt, options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: maximumTokens)
        ) {
            try Task.checkCancellation()
            whole = snapshot.content
            let summary = draft(whole)
            if summary.document != nil { emit(summary) }
        }

        let sections = DocumentSections.match(draft(whole).document ?? "", to: format)
        var parts = sections.map(\.written)
        // Rebuilt from the format's sections even when all are there, which drops a section
        // the model wrote twice and anything it added outside the format.
        if sections.count > 1, parts.contains(where: { $0 != nil }) {
            whole = parts.compactMap { $0 }.joined(separator: "\n\n")
        }
        if sections.count > 1, parts.contains(nil) {
            if let cut = parts.lastIndex(where: { $0 != nil }), let text = parts[cut] {
                parts[cut] = DocumentSections.trimmingCutOff(text)
            }
            let share = max(250, maximumTokens / sections.count)
            for (index, section) in sections.enumerated() where parts[index] == nil {
                try Task.checkCancellation()
                // The heading is written here, not by the model: asked for one section, it
                // tends to open with the first heading of the format whichever section it is on.
                guard let heading = DocumentSections.heading(of: section.format) else { continue }
                // A fresh session, so what was written so far does not take the material's room.
                let session = LanguageModelSession(model: model, instructions: instructions)
                var text = ""
                func part() -> String {
                    let content = DocumentSections.content(text, level: heading.level)
                    return content.isEmpty ? heading.line : heading.line + "\n" + content
                }
                for try await snapshot in session.streamResponse(
                    to: Prompts.sectionPrompt(prompt, section: section.format),
                    options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: share)
                ) {
                    try Task.checkCancellation()
                    text = snapshot.content
                    var shown = parts
                    shown[index] = part()
                    emit(draft(shown.compactMap { $0 }.joined(separator: "\n\n")))
                }
                // Nothing at all for a section reads as a bug, so the heading stays even then.
                parts[index] = part()
            }
            // Headings alone are not a summary.
            let hasContent = zip(sections, parts).contains { section, part in
                guard let part, let heading = DocumentSections.heading(of: section.format) else { return false }
                return !DocumentSections.content(part, level: heading.level).isEmpty
            }
            whole = hasContent ? parts.compactMap { $0 }.joined(separator: "\n\n") : ""
        }
        // Empty is passed on rather than thrown here, so `Summarizer` handles it the same way
        // for every backend.
        guard let document = draft(whole).document else { return MeetingSummary() }

        let headerSession = LanguageModelSession(model: model, instructions: instructions)
        return try await Self.collect(
            headerSession.streamResponse(
                to: Prompts.headerPrompt(document: document),
                generating: GeneratedSummaryHeader.self,
                options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 300)
            ),
            partial: { MeetingSummary.cleaned(title: $0.title ?? "", overview: $0.overview ?? "", document: document) },
            complete: {
                let header = try GeneratedSummaryHeader($0)
                return MeetingSummary.cleaned(title: header.title, overview: header.overview, document: document)
            },
            emit: emit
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
