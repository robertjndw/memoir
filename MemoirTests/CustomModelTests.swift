import Foundation
import Synchronization
import Testing
@testable import Memoir

// MARK: - A model server made of canned answers

/// Answers requests to `https://<host>/...` from a handler registered for that host, so tests
/// running side by side each talk to a server of their own.
private nonisolated final class StubServer: URLProtocol, @unchecked Sendable {
    nonisolated struct Response: Sendable {
        var status = 200
        var body: String
    }

    typealias Handler = @Sendable (_ request: URLRequest, _ body: [String: Any]) -> Response

    private static let handlers = Mutex<[String: Handler]>([:])

    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubServer.self]
        return URLSession(configuration: configuration)
    }()

    /// Registers `handler` and returns the base URL that reaches it.
    static func start(_ handler: @escaping Handler) -> String {
        let host = "stub-\(UUID().uuidString.lowercased()).test"
        handlers.withLock { $0[host] = handler }
        return "https://\(host)/v1"
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host(),
              let handler = Self.handlers.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        // The body of a request arrives here as a stream, never as `httpBody`.
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                guard read > 0 else { break }
                data.append(buffer, count: read)
            }
            stream.close()
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let response = handler(request, json)
        let http = HTTPURLResponse(url: url, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(response.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private nonisolated enum Wire {
    static func json(_ value: Any) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }

    /// A streamed answer, cut into pieces of `chunk` characters.
    static func stream(_ text: String, chunk: Int = 12) -> StubServer.Response {
        var events: [String] = []
        var rest = Substring(text)
        while !rest.isEmpty {
            let piece = rest.prefix(chunk)
            rest = rest.dropFirst(chunk)
            events.append("data: " + json(["choices": [["delta": ["content": String(piece)]]]]))
        }
        events.append("data: [DONE]")
        return .init(body: events.joined(separator: "\n\n") + "\n\n")
    }

    static func toolCall(name: String, arguments: String) -> StubServer.Response {
        let middle = arguments.index(arguments.startIndex, offsetBy: arguments.count / 2)
        let events = [
            ["choices": [["delta": ["tool_calls": [["index": 0, "id": "call_a", "function": ["name": name, "arguments": String(arguments[..<middle])]]]]]]],
            ["choices": [["delta": ["tool_calls": [["index": 0, "function": ["arguments": String(arguments[middle...])]]]]]]],
        ]
        return .init(body: events.map { "data: " + json($0) }.joined(separator: "\n\n") + "\n\ndata: [DONE]\n\n")
    }

    static func error(_ status: Int, _ message: String) -> StubServer.Response {
        .init(status: status, body: json(["error": ["message": message]]))
    }

    static func messages(_ body: [String: Any]) -> [[String: Any]] {
        body["messages"] as? [[String: Any]] ?? []
    }
}

private nonisolated final class Requests: Sendable {
    private let bodies = Mutex<[[String: String]]>([])

    /// Records what matters of a request body and returns how many came before it.
    func record(_ body: [String: Any], authorization: String? = nil) -> Int {
        let roles = Wire.messages(body).compactMap { $0["role"] as? String }.joined(separator: ",")
        let entry = [
            "model": body["model"] as? String ?? "",
            "roles": roles,
            "tools": body["tools"] == nil ? "no" : "yes",
            "format": body["response_format"] == nil ? "no" : "yes",
            "authorization": authorization ?? "",
            "lastContent": Wire.messages(body).last?["content"] as? String ?? "",
        ]
        return bodies.withLock {
            $0.append(entry)
            return $0.count - 1
        }
    }

    var all: [[String: String]] { bodies.withLock { $0 } }
}

/// A library of meetings that all happened just now, each with its script as the transcript.
private func library(_ meetings: [(title: String, script: [(Speaker, String)])]) -> (corpus: IntelligenceFixtures.FakeCorpus, digests: [MeetingDigest]) {
    let digests = meetings.map {
        MeetingDigest(id: UUID(), title: $0.title, date: .now, duration: 600, attendees: [], summary: nil)
    }
    let transcripts = Dictionary(uniqueKeysWithValues: zip(digests, meetings).map {
        ($0.id, IntelligenceFixtures.lines($1.script))
    })
    return (IntelligenceFixtures.FakeCorpus(digests: digests, transcripts: transcripts), digests)
}

private func router(_ baseURL: String, model: String = "test-model", key: String = "", contextSize: Int = 32_000) -> IntelligenceRouter {
    let router = IntelligenceRouter(apple: Services.inert.intelligence, session: StubServer.session)
    router.configure(IntelligenceConfiguration(
        provider: .custom,
        custom: CustomModelConfiguration(baseURL: baseURL, apiKey: key, model: model, contextSize: contextSize)
    ))
    return router
}

private nonisolated let summaryJSON = """
    {"overview": "The launch moves to May 13 for both platforms.", "title": "Fieldnote 2.3 release plan",
     "keyPoints": ["Android has a crash when attaching photos.", "iOS is ready."],
     "decisions": ["Launch on May 13."],
     "actionItems": [{"task": "Tell Daniel about the new date", "owner": "You"}, {"task": "Draft the release notes", "owner": null}]}
    """

// MARK: - Units

@Suite struct CustomModelConfigurationTests {
    @Test func endpointIsNormalized() {
        func endpoint(_ text: String) -> String? {
            CustomModelConfiguration(baseURL: text).endpoint?.absoluteString
        }
        #expect(endpoint("https://api.openai.com/v1") == "https://api.openai.com/v1")
        #expect(endpoint("  https://api.openai.com/v1/ ") == "https://api.openai.com/v1")
        #expect(endpoint("http://localhost:11434/v1/chat/completions") == "http://localhost:11434/v1")
        #expect(endpoint("https://openrouter.ai/api/v1/models/") == "https://openrouter.ai/api/v1")
        #expect(endpoint("localhost:11434/v1") == nil)
        #expect(endpoint("ftp://example.com/v1") == nil)
        #expect(endpoint("") == nil)
    }

    @Test func completeNeedsServerAndModel() {
        #expect(!CustomModelConfiguration(baseURL: "https://example.com/v1").isComplete)
        #expect(!CustomModelConfiguration(baseURL: "nonsense", model: "m").isComplete)
        #expect(CustomModelConfiguration(baseURL: "https://example.com/v1", model: " m ").isComplete)
    }
}

@Suite struct PartialJSONTests {
    @Test func readsACompleteObjectInsideOtherText() {
        let object = PartialJSON.object(in: "Here you go:\n```json\n{\"a\": [1, 2], \"b\": \"}\"}\n```\nDone.")
        #expect(object?["b"] as? String == "}")
        #expect((object?["a"] as? [Int]) == [1, 2])
    }

    @Test func closesAnObjectThatStopsInsideAString() {
        let object = PartialJSON.object(in: #"{"overview": "We met", "keyPoints": ["First point", "Second po"#)
        #expect(object?["overview"] as? String == "We met")
        #expect(object?["keyPoints"] as? [String] == ["First point", "Second po"])
    }

    @Test func dropsWhatCannotBeClosed() {
        #expect(PartialJSON.object(in: #"{"overview": "We met", "tit"#)?.keys.sorted() == ["overview"])
        #expect(PartialJSON.object(in: #"{"overview": "We met", "title":"#)?.keys.sorted() == ["overview"])
        #expect(PartialJSON.object(in: #"{"overview": "We met", "done": tr"#)?.keys.sorted() == ["overview"])
        #expect(PartialJSON.object(in: #"{"overview": "A \"quote\" and a slash \"#)?["overview"] as? String == "A \"quote\" and a slash ")
        #expect(PartialJSON.object(in: #"{"overview": "caf\u00"#)?["overview"] as? String == "caf")
    }

    @Test func nothingToReadIsNil() {
        #expect(PartialJSON.object(in: "no json here") == nil)
        #expect(PartialJSON.object(in: "{")?.isEmpty == true)
    }

    @Test func summaryReadsLeniently() {
        let summary = MeetingSummary(json: """
            <think>They want JSON.</think>
            {"title": "\\"Budget review\\"", "overview": " We agreed on the budget. ",
             "key_points": ["A", "a", 3], "decisions": ["None"],
             "action_items": ["Send the deck", {"task": "Book a room", "owner": "unknown"}, {"owner": "Priya"}]}
            """)
        #expect(summary?.title == "Budget review")
        #expect(summary?.overview == "We agreed on the budget.")
        #expect(summary?.keyPoints == ["A"])
        #expect(summary?.decisions.isEmpty == true)
        #expect(summary?.actionItems == [.init(task: "Send the deck", owner: nil), .init(task: "Book a room", owner: nil)])
    }
}

@Suite struct ChatCompletionsWireTests {
    @Test func reasoningIsHidden() {
        #expect(ChatCompletions.visibleText("<think>hmm</think>\nAnswer") == "Answer")
        #expect(ChatCompletions.visibleText("Before <think>still going") == "Before")
        #expect(ChatCompletions.visibleText("Plain") == "Plain")
    }

    @Test func streamReaderCollectsContentAndToolCalls() throws {
        var reader = ChatCompletions.StreamReader()
        #expect(try !reader.consume(": keep-alive"))
        #expect(try reader.consume(#"data: {"choices":[{"delta":{"role":"assistant","content":"Hel"}}]}"#))
        #expect(try reader.consume(#"data:{"choices":[{"delta":{"content":"lo"}}]}"#))
        #expect(try !reader.consume(#"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"searchMeetings","arguments":"{\"que"}}]}}]}"#))
        #expect(try !reader.consume(#"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"ry\":\"x\"}"}},{"index":1,"id":"c2","function":{"name":"listMeetings","arguments":"{}"}}]}}]}"#))
        #expect(try !reader.consume(#"data: {"choices":[],"usage":{"total_tokens":3}}"#))
        #expect(try !reader.consume("data: [DONE]"))
        #expect(reader.isDone)
        let reply = try reader.finish()
        #expect(reply.content == "Hello")
        #expect(reply.toolCalls == [
            .init(id: "c1", name: "searchMeetings", arguments: #"{"query":"x"}"#),
            .init(id: "c2", name: "listMeetings", arguments: "{}"),
        ])
    }

    @Test func streamReaderAcceptsAServerThatDoesNotStream() throws {
        var reader = ChatCompletions.StreamReader()
        _ = try reader.consume(#"{"choices":[{"message":{"role":"assistant","#)
        _ = try reader.consume(#""content":"Whole answer"}}]}"#)
        #expect(try reader.finish().content == "Whole answer")
    }

    @Test func streamReaderReportsErrorsInsideTheStream() {
        var reader = ChatCompletions.StreamReader()
        #expect(throws: RemoteModelError.contextTooLarge) {
            _ = try reader.consume(#"data: {"error":{"message":"This model's maximum context length is 8192 tokens."}}"#)
        }
        var empty = ChatCompletions.StreamReader()
        #expect(throws: RemoteModelError.invalidResponse) { _ = try empty.finish() }
    }

    @Test func statusesMapToErrors() {
        func error(_ status: Int, _ message: String = "") -> RemoteModelError {
            RemoteModelError.from(status: status, message: message, model: "m")
        }
        #expect(error(401) == .unauthorized)
        #expect(error(404, "The model `m` does not exist") == .modelNotFound("m"))
        #expect(error(404) == .endpointNotFound)
        #expect(error(429) == .rateLimited)
        #expect(error(400, "Please reduce the length of the messages.") == .contextTooLarge)
        #expect(error(400, "tools are not supported").isRejectedRequest)
        #expect(error(503).isTransient)
        #expect(error(401).affectsEveryRequest)
        #expect(!error(400, "bad").isTransient)
    }

    @Test func everyErrorHasAReadableMessage() {
        let errors: [RemoteModelError] = [
            .notConfigured, .unauthorized, .modelNotFound("m"), .endpointNotFound, .rateLimited, .contextTooLarge,
            .timeout, .unreachable(""), .unreachable("Offline."), .server(status: 500, message: ""),
            .server(status: 0, message: "boom"), .invalidResponse, .emptyResponse,
        ]
        for error in errors {
            let message = error.errorDescription ?? ""
            #expect(!message.isEmpty)
            #expect(!message.contains("\u{2014}") && !message.contains("\u{2013}"))
            // Passes through untouched, so the user reads this message and not a generic one.
            #expect(IntelligenceError.from(error) as? RemoteModelError == error)
        }
    }

    @Test func projectLabelMustStandAlone() {
        let labels = ["none", "1", "2"]
        #expect(CustomGenerationBackend.label(in: " 2.\n", labels: labels) == "2")
        #expect(CustomGenerationBackend.label(in: "<think>1 or 2?</think>None", labels: labels) == "none")
        #expect(CustomGenerationBackend.label(in: "Project 2", labels: labels) == "none")
        #expect(CustomGenerationBackend.label(in: "3", labels: labels) == "none")
        #expect(CustomGenerationBackend.label(in: "1 or 2", labels: labels) == "none")
    }
}

// MARK: - Against the canned server

@Suite struct CustomModelServerTests {
    private func summarize(
        _ router: IntelligenceRouter,
        lines: [TranscriptLine]? = nil,
        instructions: SummaryInstructions = SummaryInstructions()
    ) async throws -> (MeetingSummary?, [MeetingSummary]) {
        let request = SummaryRequest(
            lines: lines ?? IntelligenceFixtures.lines(IntelligenceFixtures.releaseMeeting),
            attendees: ["Priya"], date: .now, locale: Locale(identifier: "en_US"),
            instructions: instructions
        )
        var finished: MeetingSummary?
        var drafts: [MeetingSummary] = []
        for try await progress in router.summarize(request) {
            switch progress {
            case .partial(let draft): drafts.append(draft)
            case .finished(let summary): finished = summary
            case .condensing: break
            }
        }
        return (finished, drafts)
    }

    @Test func summarizesAndStreamsDrafts() async throws {
        let requests = Requests()
        let url = StubServer.start { request, body in
            _ = requests.record(body, authorization: request.value(forHTTPHeaderField: "Authorization"))
            return Wire.stream(summaryJSON)
        }
        let (summary, drafts) = try await summarize(router(url, key: " secret "))

        #expect(summary?.title == "Fieldnote 2.3 release plan")
        #expect(summary?.decisions == ["Launch on May 13."])
        #expect(summary?.actionItems.map(\.owner) == ["You", nil])
        // The summary grew on screen while it was written.
        #expect(drafts.count > 3)
        #expect(drafts.first?.keyPoints.isEmpty == true)
        #expect(drafts.last == summary)

        let sent = requests.all
        #expect(sent.count == 1)
        #expect(sent[0]["model"] == "test-model")
        #expect(sent[0]["roles"] == "system,user")
        #expect(sent[0]["format"] == "yes")
        #expect(sent[0]["authorization"] == "Bearer secret")
        #expect(sent[0]["lastContent"]?.contains("May 13th") == true)
    }

    private nonisolated static let templateReply = #"""
        {"overview": "The launch moves to May 13.", "title": "Release plan", "document": "```markdown\n## Topics\nThe Android crash moves the launch.\n\n## Decisions\n- Launch on May 13\n```"}
        """#

    @Test func aTemplateIsSentAndTheDocumentComesBack() async throws {
        let systems = Mutex<[String]>([])
        let url = StubServer.start { _, body in
            systems.withLock { $0.append(Wire.messages(body).first?["content"] as? String ?? "") }
            return Wire.stream(Self.templateReply, chunk: 5)
        }
        let instructions = SummaryInstructions(guidance: "Keep it short.", usesTemplate: true, template: "## Topics\n## Decisions")
        let (summary, drafts) = try await summarize(router(url), instructions: instructions)

        let sent = try #require(systems.withLock { $0 }.first)
        #expect(sent.contains("## Topics\n## Decisions"))
        #expect(sent.contains("Keep it short."))
        #expect(sent.hasSuffix(Prompts.documentJSONFormat))
        #expect(!sent.contains(Prompts.summaryJSONFormat))

        // The fence around the document and the escaped line breaks are gone.
        let document = "## Topics\nThe Android crash moves the launch.\n\n## Decisions\n- Launch on May 13"
        #expect(summary?.document == document)
        #expect(summary?.title == "Release plan")
        #expect(summary?.keyPoints.isEmpty == true)

        // The document was shown while it was written.
        let streamed = drafts.compactMap(\.document)
        #expect(streamed.count > 2)
        #expect(drafts.last == summary)
        #expect(streamed.first != document)
    }

    @Test func withoutATemplateTheStandardFormatIsSent() async throws {
        let systems = Mutex<[String]>([])
        let url = StubServer.start { _, body in
            systems.withLock { $0.append(Wire.messages(body).first?["content"] as? String ?? "") }
            return Wire.stream(summaryJSON)
        }
        // A template that is switched off stays out of the request.
        let instructions = SummaryInstructions(guidance: "", usesTemplate: false, template: "## Topics")
        let (summary, _) = try await summarize(router(url), instructions: instructions)
        let sent = try #require(systems.withLock { $0 }.first)
        #expect(sent.hasSuffix(Prompts.summaryJSONFormat))
        #expect(!sent.contains("## Topics"))
        #expect(summary?.document == nil)
    }

    @Test func longMeetingsAreCondensedWithTheTemplateInMind() async throws {
        let systems = Mutex<[String]>([])
        let url = StubServer.start { _, body in
            let system = Wire.messages(body).first?["content"] as? String ?? ""
            systems.withLock { $0.append(system) }
            return system.contains("You take notes")
                ? Wire.stream("- [00:10] Decision: launch on May 13")
                : Wire.stream(Self.templateReply)
        }
        let instructions = SummaryInstructions(usesTemplate: true, template: "## Risks")
        let (summary, _) = try await summarize(
            router(url, contextSize: 2_000), lines: IntelligenceFixtures.longMeeting, instructions: instructions
        )
        let all = systems.withLock { $0 }
        let condensing = all.filter { $0.contains("You take notes") }
        #expect(!condensing.isEmpty)
        #expect(condensing.allSatisfy { $0.contains("## Risks") })
        #expect(all.last?.contains("## Risks") == true)
        #expect(summary?.document?.contains("## Decisions") == true)
    }

    @Test func summarizesWithoutJSONModeWhenTheServerRefusesIt() async throws {
        let requests = Requests()
        let url = StubServer.start { _, body in
            _ = requests.record(body)
            if body["response_format"] != nil { return Wire.error(400, "'response_format.type' must be 'json_schema' or 'text'") }
            return Wire.stream("```json\n\(summaryJSON)\n```")
        }
        let (summary, _) = try await summarize(router(url))
        #expect(summary?.title == "Fieldnote 2.3 release plan")
        #expect(requests.all.map { $0["format"] } == ["yes", "no"])
        #expect(requests.all[0]["authorization"] == "")
    }

    @Test func longMeetingsAreCondensedFirst() async throws {
        let requests = Requests()
        let url = StubServer.start { _, body in
            _ = requests.record(body)
            let system = Wire.messages(body).first?["content"] as? String ?? ""
            return system.contains("You take notes")
                ? Wire.stream("- [00:10] Decision: launch on May 13")
                : Wire.stream(summaryJSON)
        }
        let (summary, _) = try await summarize(router(url, contextSize: 2_000), lines: IntelligenceFixtures.longMeeting)
        #expect(summary?.title == "Fieldnote 2.3 release plan")
        #expect(requests.all.count > 3)
        #expect(requests.all.last?["lastContent"]?.contains("Decision: launch on May 13") == true)
    }

    @Test func aRejectedKeyFailsWithItsOwnMessage() async {
        let requests = Requests()
        let url = StubServer.start { _, body in
            _ = requests.record(body)
            return Wire.error(401, "Incorrect API key provided")
        }
        await #expect(throws: RemoteModelError.unauthorized) {
            _ = try await summarize(router(url))
        }
        // Not retried: the key will not get better.
        #expect(requests.all.count == 1)
    }

    @Test func meetingChatRunsTheToolTheModelCalls() async throws {
        let requests = Requests()
        let url = StubServer.start { _, body in
            requests.record(body) == 0
                ? Wire.toolCall(name: "searchTranscript", arguments: #"{"query": "launch date"}"#)
                : Wire.stream("They moved the launch to May 13 [(0:42)].")
        }
        let (corpus, digests) = library([("Release sync", IntelligenceFixtures.releaseMeeting)])
        // A context too small for the transcript, so the model has to search.
        let session = await router(url, contextSize: 2_000).makeChatSession(
            scope: .meeting(digests[0].id), corpus: corpus, history: []
        )
        var answer = ""
        for try await text in session.respond(to: "When is the launch?") { answer = text }

        #expect(answer.contains("May 13"))
        #expect(!answer.contains("("))
        let sent = requests.all
        #expect(sent.map { $0["roles"] } == ["system,user", "system,user,assistant,tool"])
        #expect(sent.allSatisfy { $0["tools"] == "yes" })
        // The tool result is what the search of the transcript found.
        #expect(sent[1]["lastContent"]?.hasPrefix("Passages from the transcript") == true)
    }

    @Test func chatSearchesItselfWhenTheModelCannotCallTools() async throws {
        let requests = Requests()
        let url = StubServer.start { _, body in
            _ = requests.record(body)
            if body["tools"] != nil { return Wire.error(400, "this model does not support tools") }
            return Wire.stream("The launch is on May 13.")
        }
        let (corpus, _) = library([
            ("Release sync", IntelligenceFixtures.releaseMeeting), ("Hiring", IntelligenceFixtures.hiringSegment),
        ])
        let session = await router(url).makeChatSession(scope: .library, corpus: corpus, history: [])
        var answers: [String] = []
        for question in ["Which date did the launch move to?", "And who writes the release notes?"] {
            for try await text in session.respond(to: question) { answers.append(text) }
        }

        #expect(answers.last == "The launch is on May 13.")
        // Asked with tools once, and never again in this conversation.
        #expect(requests.all.map { $0["tools"] } == ["yes", "no", "no"])
        #expect(requests.all[1]["lastContent"]?.contains("Release sync") == true)
        #expect(requests.all[2]["lastContent"]?.hasSuffix("And who writes the release notes?") == true)
    }

    @Test func choosesAProjectOnlyFromAClearAnswer() async throws {
        let apollo = ProjectRef(id: UUID(), name: "Apollo")
        let zephyr = ProjectRef(id: UUID(), name: "Zephyr")
        let meeting = MeetingDigest(id: UUID(), title: "Apollo sync", date: .now, duration: 600, attendees: [], summary: nil)
        let request = ProjectChoiceRequest(meeting: meeting, candidates: [
            .init(project: apollo, examples: []), .init(project: zephyr, examples: []),
        ])
        let clear = StubServer.start { _, _ in Wire.stream("2") }
        #expect(try await router(clear).chooseProject(request) == zephyr.id)
        let vague = StubServer.start { _, _ in Wire.stream("It could be 1 or 2.") }
        #expect(try await router(vague).chooseProject(request) == nil)
    }

    @Test func listsTheModelsOfTheServer() async throws {
        let url = StubServer.start { request, _ in
            #expect(request.url?.path() == "/v1/models")
            return .init(body: #"{"object":"list","data":[{"id":"model-b"},{"id":"model-a"}]}"#)
        }
        let client = ChatCompletionsClient(configuration: .init(baseURL: url), session: StubServer.session)
        #expect(try await client.models() == ["model-a", "model-b"])
    }
}

// MARK: - Routing and settings

@Suite struct IntelligenceRouterTests {
    @Test func availabilityFollowsTheProvider() {
        let router = IntelligenceRouter(apple: Services.inert.intelligence, session: StubServer.session)
        // The inert engine stands in for Apple Intelligence and reports it as turned off.
        #expect(router.availability == .appleIntelligenceNotEnabled)

        router.configure(.init(provider: .off))
        #expect(router.availability == .turnedOff)

        router.configure(.init(provider: .custom, custom: .init(baseURL: "https://example.com/v1")))
        #expect(router.availability == .notConfigured)

        router.configure(.init(provider: .custom, custom: .init(baseURL: "https://example.com/v1", model: "m")))
        #expect(router.availability == .available)
    }

    @Test func nothingIsSentWhileTurnedOff() async {
        let router = IntelligenceRouter(apple: Services.inert.intelligence, session: StubServer.session)
        router.configure(.init(provider: .off, custom: .init(baseURL: "https://example.com/v1", model: "m")))
        let request = SummaryRequest(
            lines: IntelligenceFixtures.lines(IntelligenceFixtures.releaseMeeting), attendees: [], date: .now,
            locale: Locale(identifier: "en_US")
        )
        await #expect(throws: IntelligenceError.unavailable(.turnedOff)) {
            for try await _ in router.summarize(request) {}
        }
        let session = await router.makeChatSession(scope: .library, corpus: library([]).corpus, history: [])
        await #expect(throws: IntelligenceError.unavailable(.turnedOff)) {
            for try await _ in session.respond(to: "Anything?") {}
        }
    }
}

@MainActor
@Suite(.serialized) struct IntelligenceSettingsTests {
    private func makeDefaults() -> UserDefaults {
        let suite = "MemoirTests.intelligenceSettings"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @Test func defaultsToAppleIntelligence() {
        let settings = AppSettings(defaults: makeDefaults(), secrets: InMemorySecretStore())
        #expect(settings.intelligenceProvider == .appleIntelligence)
        #expect(settings.intelligenceConfiguration.custom.contextSize == CustomModelConfiguration.defaultContextSize)
    }

    @Test func customModelIsRememberedWithTheKeyKeptApart() {
        let defaults = makeDefaults()
        let secrets = InMemorySecretStore()
        let settings = AppSettings(defaults: defaults, secrets: secrets)
        var changes = 0
        settings.intelligenceChanged = { changes += 1 }

        settings.intelligenceProvider = .custom
        settings.customModelURL = "http://localhost:11434/v1"
        settings.customModelName = "local-model"
        settings.customModelAPIKey = "secret"
        settings.customModelContextSize = 100
        #expect(changes == 5)

        #expect(secrets.string(for: AppSettings.customModelKeyAccount) == "secret")
        #expect(!defaults.dictionaryRepresentation().values.contains { ($0 as? String) == "secret" })

        let restored = AppSettings(defaults: defaults, secrets: secrets)
        #expect(restored.intelligenceConfiguration == IntelligenceConfiguration(
            provider: .custom,
            custom: .init(baseURL: "http://localhost:11434/v1", apiKey: "secret", model: "local-model",
                          contextSize: CustomModelConfiguration.minimumContextSize)
        ))

        restored.customModelAPIKey = ""
        #expect(secrets.string(for: AppSettings.customModelKeyAccount) == nil)
    }

    @Test func theKeyIsOnlyReadOnceACustomModelIsUsed() {
        let secrets = InMemorySecretStore()
        secrets.set("secret", for: AppSettings.customModelKeyAccount)
        let settings = AppSettings(defaults: makeDefaults(), secrets: secrets)
        #expect(settings.customModelAPIKey.isEmpty)
        settings.intelligenceProvider = .custom
        #expect(settings.customModelAPIKey == "secret")
        #expect(settings.intelligenceConfiguration.custom.apiKey == "secret")
    }

    @Test func switchingTheModelReachesTheEngine() {
        let settings = AppSettings(defaults: makeDefaults(), secrets: InMemorySecretStore())
        let intelligence = RecordingIntelligence()
        var services = Services.inert
        services.intelligence = intelligence
        let model = AppModel(settings: settings, container: .memoir(inMemory: true), services: services)
        #expect(intelligence.configurations == [IntelligenceConfiguration()])

        settings.intelligenceProvider = .off
        #expect(intelligence.configurations.last?.provider == .off)
        #expect(model.intelligenceAvailability == .turnedOff)
    }
}

/// Reports whatever availability the last configuration asks for.
private nonisolated final class RecordingIntelligence: Intelligence {
    private let received = Mutex<[IntelligenceConfiguration]>([])

    var configurations: [IntelligenceConfiguration] { received.withLock { $0 } }

    func configure(_ configuration: IntelligenceConfiguration) {
        received.withLock { $0.append(configuration) }
    }

    var availability: IntelligenceAvailability {
        received.withLock { $0.last?.provider == .off ? .turnedOff : .available }
    }
    func prewarm() {}
    func summarize(_ request: SummaryRequest) -> AsyncThrowingStream<SummaryProgress, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func makeChatSession(scope: ChatScope, corpus: any TranscriptCorpus, history: [ChatTurn]) async -> any ChatSessioning {
        await Services.inert.intelligence.makeChatSession(scope: scope, corpus: corpus, history: history)
    }
    func chooseProject(_ request: ProjectChoiceRequest) async throws -> UUID? { nil }
}
