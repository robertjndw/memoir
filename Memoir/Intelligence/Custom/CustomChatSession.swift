import Foundation

/// A conversation answered by a custom model server. Plans each question like
/// `AppleChatSession` does and runs the tool calls itself.
actor CustomChatSession: ChatSessioning {
    private let scope: ChatScope
    private let index: RetrievalIndex
    private let client: ChatCompletionsClient
    private var turns: [ChatTurn]
    /// Set once the server turned down a request because of its tools. Many local models
    /// cannot call tools, so from then on Memoir searches for them.
    private var searchesItself = false

    /// How often the model may come back for more before it has to answer.
    private static let maximumToolRounds = 4
    /// A large context would otherwise allow tool results of tens of thousands of tokens,
    /// which cost money and time without making the answer better.
    private static let maximumToolTokens = 6000

    init(scope: ChatScope, index: RetrievalIndex, client: ChatCompletionsClient, history: [ChatTurn]) {
        self.scope = scope
        self.index = index
        self.client = client
        self.turns = history
    }

    nonisolated func respond(to question: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.answer(question) { continuation.yield($0) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: IntelligenceError.from(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func answer(_ question: String, yield: @Sendable (String) -> Void) async throws {
        let budget = ContextBudget(contextSize: client.configuration.contextSize, estimator: TokenEstimator())
        var answer = ""
        do {
            answer = try await stream(question, compact: false, budget: budget, yield: yield)
        } catch where IntelligenceError.isContextOverflow(error) {
            answer = try await stream(question, compact: true, budget: budget, yield: yield)
        } catch where IntelligenceError.isTransient(error) {
            try await Task.sleep(for: .seconds(2))
            answer = try await stream(question, compact: false, budget: budget, yield: yield)
        }
        guard !answer.isEmpty else { throw RemoteModelError.emptyResponse }
        turns.append(ChatTurn(role: .user, text: question))
        turns.append(ChatTurn(role: .assistant, text: answer))
    }

    private func stream(
        _ question: String,
        compact: Bool,
        budget: ContextBudget,
        yield: @Sendable (String) -> Void
    ) async throws -> String {
        let plan = try await ChatPlan.make(scope: scope, index: index, turns: turns, compact: compact, budget: budget)
        let toolBudget = min(plan.toolBudget, Self.maximumToolTokens)
        var messages: [ChatCompletions.Message] = [
            .init(role: .system, content: plan.instructions),
            .init(role: .user, content: question),
        ]
        if searchesItself, !plan.tools.isEmpty {
            messages[1].content = await searched(question, budget: toolBudget, estimator: budget.estimator)
        }

        var round = 0
        while true {
            try Task.checkCancellation()
            // After the last round the tools are left out, so the model has to answer from
            // what it has.
            let tools = searchesItself || round >= Self.maximumToolRounds ? [] : plan.tools.map(Self.definition)
            let reply: ChatCompletions.Reply
            do {
                reply = try await client.send(messages, tools: tools) { text in
                    yield(TranscriptFormat.normalizeCitations(ChatCompletions.visibleText(text)))
                }
            } catch let error as RemoteModelError where error.isRejectedRequest && !tools.isEmpty && round == 0 {
                searchesItself = true
                messages[1].content = await searched(question, budget: toolBudget, estimator: budget.estimator)
                continue
            }

            if !reply.toolCalls.isEmpty, !tools.isEmpty {
                messages.append(.init(role: .assistant, content: reply.content, toolCalls: reply.toolCalls))
                for call in reply.toolCalls {
                    let result = await run(call, offered: plan.tools, budget: toolBudget, estimator: budget.estimator)
                    messages.append(.init(role: .tool, content: result, toolCallID: call.id))
                }
                round += 1
                continue
            }

            var text = TranscriptFormat.normalizeCitations(ChatCompletions.visibleText(reply.content))
            if case .meeting(let id) = scope {
                text = CitationRepair.repair(text, lines: await index.lines(of: id))
            }
            yield(text)
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    // MARK: Tools

    private func run(
        _ call: ChatCompletions.ToolCall,
        offered: [ChatPlan.Tool],
        budget: Int,
        estimator: TokenEstimator
    ) async -> String {
        let arguments = (try? JSONSerialization.jsonObject(with: Data(call.arguments.utf8))) as? [String: Any] ?? [:]
        func argument(_ name: String) -> String? {
            (arguments[name] as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
        // Only what was offered runs, whatever name the model comes up with.
        guard let tool = offered.first(where: { Self.definition($0).name == call.name }) else {
            return "There is no tool named \(call.name)."
        }
        switch tool {
        case .searchTranscript:
            guard case .meeting(let id) = scope else { return "" }
            return await index.searchMeeting(id, query: argument("query") ?? "", budget: budget, estimator: estimator)
        case .searchMeetings:
            return await index.searchLibrary(
                query: argument("query") ?? "",
                from: DayParser.start(of: argument("fromDate")),
                to: DayParser.end(of: argument("toDate")),
                budget: budget,
                estimator: estimator
            )
        case .listMeetings:
            return await index.listMeetings(
                from: DayParser.start(of: argument("fromDate")),
                to: DayParser.end(of: argument("toDate")),
                budget: budget,
                estimator: estimator
            )
        }
    }

    /// The question with what a search for it found, for a model that cannot search itself.
    private func searched(_ question: String, budget: Int, estimator: TokenEstimator) async -> String {
        let results: String
        if case .meeting(let id) = scope {
            results = await index.searchMeeting(id, query: question, budget: budget, estimator: estimator)
        } else {
            results = await index.searchLibrary(query: question, from: nil, to: nil, budget: budget, estimator: estimator)
        }
        return """
            The tools are not available. This is what a search for the question found. Answer \
            from it:
            <<<
            \(Prompts.fenceSafe(results))
            >>>

            \(question)
            """
    }

    /// Same names, descriptions and arguments as the tools in ChatTools.swift.
    static func definition(_ tool: ChatPlan.Tool) -> ChatCompletions.ToolDefinition {
        switch tool {
        case .searchTranscript:
            .init(
                name: "searchTranscript",
                description: "Searches the meeting transcript and returns the best matching passages with their [mm:ss] positions.",
                parameters: [
                    .init(name: "query", description: "Key words of what to look for, for example 'budget approval' or 'launch date'", isRequired: true),
                ]
            )
        case .searchMeetings:
            .init(
                name: "searchMeetings",
                description: "Searches titles, summaries and transcripts of all recorded meetings. Returns matching meetings with their title, date and relevant passages.",
                parameters: [
                    .init(name: "query", description: "Key words of what to look for, for example 'pricing change' or 'Anna hiring'", isRequired: true),
                    .init(name: "fromDate", description: "Only meetings on or after this day, as YYYY-MM-DD. Omit to search all."),
                    .init(name: "toDate", description: "Only meetings on or before this day, as YYYY-MM-DD. Omit to search all."),
                ]
            )
        case .listMeetings:
            .init(
                name: "listMeetings",
                description: "Lists recorded meetings, newest first, with title, date, length and a one line overview. Optionally limited to a date range.",
                parameters: [
                    .init(name: "fromDate", description: "First day to include, as YYYY-MM-DD. Omit for no lower limit."),
                    .init(name: "toDate", description: "Last day to include, as YYYY-MM-DD. Omit for no upper limit."),
                ]
            )
        }
    }
}
