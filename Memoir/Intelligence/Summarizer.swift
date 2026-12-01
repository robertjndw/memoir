import Foundation
import FoundationModels

/// Summarizes one transcript. Short transcripts go straight into the structured summary call;
/// long ones are condensed part by part into notes first (map), and the notes are summarized
/// (reduce), repeating the condensing step while the notes still do not fit.
nonisolated struct Summarizer: Sendable {
    let backend: any GenerationBackend
    let request: SummaryRequest
    let emit: @Sendable (SummaryProgress) -> Void
    /// Tests use this to force the map-reduce path regardless of the device's context size.
    var contextSizeOverride: Int?

    init(
        backend: any GenerationBackend,
        request: SummaryRequest,
        emit: @escaping @Sendable (SummaryProgress) -> Void,
        contextSizeOverride: Int? = nil
    ) {
        self.backend = backend
        self.request = request
        self.emit = emit
        self.contextSizeOverride = contextSizeOverride
    }

    init(
        model: SystemLanguageModel,
        request: SummaryRequest,
        emit: @escaping @Sendable (SummaryProgress) -> Void,
        contextSizeOverride: Int? = nil
    ) {
        self.init(
            backend: AppleGenerationBackend(model: model), request: request, emit: emit,
            contextSizeOverride: contextSizeOverride
        )
    }

    /// Each context overflow shrinks the budgets by this factor and tries again.
    private static let overflowShrink = 0.7
    private static let minimumScale = 0.25
    /// Beyond this, condensing is not converging, so the notes are cut to fit instead.
    private static let maximumLevels = 4
    /// A level is abandoned once more than this share of its parts failed: the notes would
    /// cover too little of the meeting to present the result as a summary of it.
    private static let maximumFailedShare = 1.0 / 3.0
    /// Pauses before each retry of a transient error, so a busy model has time to recover.
    static let retryDelays: [Duration] = [.seconds(2), .seconds(5), .seconds(10)]

    /// The whole run as the stream `Intelligence.summarize` hands out.
    static func stream(
        backend: any GenerationBackend,
        request: SummaryRequest
    ) -> AsyncThrowingStream<SummaryProgress, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let summarizer = Summarizer(backend: backend, request: request) { continuation.yield($0) }
                    let summary = try await summarizer.run()
                    continuation.yield(.finished(summary))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: IntelligenceError.from(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// A template turns the summary into a document in the user's format.
    private var asDocument: Bool { request.instructions.activeTemplate != nil }
    private var summaryKind: GenerationKind { asDocument ? .documentSummary : .summary }

    func run() async throws -> MeetingSummary {
        let lines = request.lines.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !lines.isEmpty else { throw IntelligenceError.emptyTranscript }

        let language = Prompts.languageName(for: request.locale)
        let summaryInstructions = Prompts.summaryInstructions(language: language, custom: request.instructions)
        let condenseInstructions = Prompts.condenseInstructions(language: language, custom: request.instructions)
        let context = Prompts.meetingContext(date: request.date, attendees: request.attendees)

        let othersName = Prompts.otherSpeakerName(attendees: request.attendees)
        let rendered = lines.map { TranscriptFormat.render($0, othersName: othersName) }
        var budget = await backend.budget(sample: String(rendered.prefix(150).joined(separator: "\n").prefix(6000)))
        if let contextSizeOverride { budget.contextSize = contextSizeOverride }
        let summaryOverhead = await backend.overhead(summaryKind, instructions: summaryInstructions + context, budget: budget)
        let condenseOverhead = await backend.overhead(.condense, instructions: condenseInstructions, budget: budget)
        let estimator = budget.estimator

        var pieces = rendered
        var isNotes = false
        var scale = 1.0
        var level = 0
        var progress = ProgressTracker(emit: emit)

        while true {
            try Task.checkCancellation()
            let material = pieces.joined(separator: "\n")
            let inputBudget = budget.summaryInput(overhead: summaryOverhead, scale: scale)

            if estimator.tokens(material) <= inputBudget || level >= Self.maximumLevels {
                let fitted = estimator.truncate(material, toTokens: inputBudget)
                do {
                    progress.finish()
                    return try await summarize(
                        material: fitted,
                        isNotes: isNotes,
                        context: context,
                        instructions: summaryInstructions,
                        maximumTokens: budget.summaryOutput
                    )
                } catch where IntelligenceError.isContextOverflow(error) && scale > Self.minimumScale {
                    scale *= Self.overflowShrink
                    continue
                }
            }

            let chunkBudget = budget.condenseInput(overhead: condenseOverhead, scale: scale)
            let sized = pieces.map { estimator.truncate($0, toTokens: chunkBudget) }
            let groups = TranscriptChunker.pack(sized.map(estimator.tokens), budget: chunkBudget)
                .map { sized[$0].joined(separator: "\n") }
            progress.plan(groups.count)

            let notes = try await Self.mapParts(groups, progress: &progress) { group, part in
                try await condense(
                    group,
                    part: part,
                    of: groups.count,
                    isNotes: isNotes,
                    instructions: condenseInstructions,
                    maximumTokens: budget.condenseOutput,
                    estimator: estimator
                )
            }
            pieces = notes.isEmpty ? [estimator.truncate(material, toTokens: chunkBudget)] : notes
            isNotes = true
            level += 1
        }
    }

    // MARK: Steps

    private func summarize(
        material: String,
        isNotes: Bool,
        context: String,
        instructions: String,
        maximumTokens: Int
    ) async throws -> MeetingSummary {
        let asDocument = asDocument
        let prompt = Prompts.summaryPrompt(material: material, isNotes: isNotes, context: context, asDocument: asDocument)
        let emit = emit
        let template = request.instructions.activeTemplate
        let summary = try await Self.withTransientRetry {
            try await backend.summarize(
                instructions: instructions, prompt: prompt, maximumTokens: maximumTokens,
                format: template.map(SectionSymbol.stripping)
            ) {
                emit(.partial(Self.withSectionSymbols($0, from: template)))
            }
        }
        // Saving it would replace the previous summary with an overview alone. Not retried:
        // generation is greedy, so the same request comes back empty again.
        if asDocument, summary.document == nil {
            throw IntelligenceError.emptyDocument
        }
        return Self.withSectionSymbols(summary, from: template)
    }

    /// The model writes plain headings. The symbols of the template's sections go back on
    /// here, on partial results too, so they are there while the summary streams in. Hint
    /// lines it copied from the template and markers it copied from the material come out
    /// here as well, despite the rules against both.
    private static func withSectionSymbols(_ summary: MeetingSummary, from template: String?) -> MeetingSummary {
        guard let template, let document = summary.document else { return summary }
        var summary = summary
        let cleaned = DocumentSections.strippingMaterialMarkers(removingHints(of: template, from: document))
        summary.document = SectionSymbol.applying(template: template, to: cleaned)
        return summary
    }

    /// Only whole lines that match a hint of the template, so content that merely starts
    /// with a parenthesis stays.
    static func removingHints(of template: String, from document: String) -> String {
        let hints = Set(template.split(separator: "\n").compactMap { line -> String? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.hasPrefix("(") && trimmed.hasSuffix(")") ? trimmed : nil
        })
        guard !hints.isEmpty else { return document }
        var lines = document.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var index = 0
        while index < lines.count {
            guard hints.contains(lines[index].trimmingCharacters(in: .whitespaces)) else {
                index += 1
                continue
            }
            lines.remove(at: index)
            // The blank line that separated the hint from the content goes with it.
            if index < lines.count, lines[index].allSatisfy(\.isWhitespace), index > 0,
               lines[index - 1].allSatisfy(\.isWhitespace) || lines[index - 1].hasPrefix("#") {
                lines.remove(at: index)
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Condenses one part into note lines. A part that overflows the context is split in half
    /// and both halves are condensed, so one dense stretch cannot sink the whole summary.
    private func condense(
        _ text: String,
        part: Int,
        of total: Int,
        isNotes: Bool,
        instructions: String,
        maximumTokens: Int,
        estimator: TokenEstimator
    ) async throws -> [String] {
        do {
            let notes = try await Self.withTransientRetry {
                try await backend.condense(
                    instructions: instructions,
                    prompt: Prompts.condensePrompt(material: text, part: part, of: total, isNotes: isNotes),
                    maximumTokens: maximumTokens
                )
            }
            return notes
                .split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        } catch where IntelligenceError.isContextOverflow(error) {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            guard lines.count > 1 else {
                let shorter = estimator.truncate(text, toTokens: estimator.tokens(text) / 2)
                guard shorter.count < text.count, shorter.count > 20 else { throw error }
                return try await condense(shorter, part: part, of: total, isNotes: isNotes,
                                          instructions: instructions, maximumTokens: maximumTokens, estimator: estimator)
            }
            let middle = lines.count / 2
            var notes: [String] = []
            for half in [lines[..<middle], lines[middle...]] {
                notes += try await condense(half.joined(separator: "\n"), part: part, of: total, isNotes: isNotes,
                                            instructions: instructions, maximumTokens: maximumTokens, estimator: estimator)
            }
            return notes
        }
    }

    /// Condenses every part, skipping one that keeps failing so a single guardrail hit or
    /// refusal does not discard the notes of all the others. Cancellation always propagates.
    static func mapParts(
        _ groups: [String],
        progress: inout ProgressTracker,
        condense: (String, Int) async throws -> [String]
    ) async throws -> [String] {
        var notes: [String] = []
        var failed = 0
        for (offset, group) in groups.enumerated() {
            try Task.checkCancellation()
            do {
                notes += try await condense(group, offset + 1)
            } catch {
                // The framework can surface a stopped task as its own error type.
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                let mapped = IntelligenceError.from(error)
                // Not specific to this part, so the remaining parts would fail the same way.
                if IntelligenceError.affectsEveryPart(mapped) { throw mapped }
                failed += 1
                if Double(failed) > Double(groups.count) * maximumFailedShare { throw mapped }
            }
            progress.complete()
        }
        return notes
    }

    static func withTransientRetry<T>(
        delays: [Duration] = retryDelays,
        _ operation: () async throws -> T
    ) async throws -> T {
        var remaining = delays[...]
        while true {
            do {
                return try await operation()
            } catch where IntelligenceError.isTransient(error) {
                guard let delay = remaining.popFirst() else { throw error }
                try await Task.sleep(for: delay)
            }
        }
    }
}

/// Keeps `.condensing` monotonic while the total amount of work is still being discovered.
nonisolated struct ProgressTracker {
    let emit: @Sendable (SummaryProgress) -> Void
    private var planned = 0
    private var done = 0
    private var lastReported = 0.0

    init(emit: @escaping @Sendable (SummaryProgress) -> Void) {
        self.emit = emit
    }

    mutating func plan(_ steps: Int) {
        planned += steps
        report()
    }

    mutating func complete() {
        done += 1
        report()
    }

    /// The direct path never reports condensing at all.
    mutating func finish() {
        guard planned > 0, lastReported < 1 else { return }
        lastReported = 1
        emit(.condensing(1))
    }

    private mutating func report() {
        // One step is held back for the final summary, so condensing never claims 100% early.
        let fraction = min(Double(done) / Double(planned + 1), 0.99)
        guard fraction >= lastReported else { return }
        lastReported = fraction
        emit(.condensing(fraction))
    }
}
