import Foundation

/// The parts of the OpenAI chat completions API Memoir uses. Everything is kept to what the
/// many servers that imitate the API agree on.
nonisolated enum ChatCompletions {
    nonisolated enum Role: String, Sendable {
        case system, user, assistant, tool
    }

    nonisolated struct ToolCall: Sendable, Equatable {
        var id: String
        var name: String
        /// A JSON object, as text.
        var arguments: String
    }

    nonisolated struct Message: Sendable, Equatable {
        var role: Role
        var content: String
        /// Only on assistant messages.
        var toolCalls: [ToolCall] = []
        /// Only on tool messages: the call this is the result of.
        var toolCallID: String?

        var json: [String: Any] {
            var json: [String: Any] = ["role": role.rawValue, "content": content]
            if !toolCalls.isEmpty {
                json["tool_calls"] = toolCalls.map { call in
                    ["id": call.id, "type": "function", "function": ["name": call.name, "arguments": call.arguments]]
                }
            }
            if let toolCallID { json["tool_call_id"] = toolCallID }
            return json
        }
    }

    nonisolated struct ToolDefinition: Sendable {
        nonisolated struct Parameter: Sendable {
            var name: String
            var description: String
            var isRequired = false
        }

        var name: String
        var description: String
        /// All strings, which is all the tools here take.
        var parameters: [Parameter]

        var json: [String: Any] {
            var properties: [String: Any] = [:]
            for parameter in parameters {
                properties[parameter.name] = ["type": "string", "description": parameter.description]
            }
            return [
                "type": "function",
                "function": [
                    "name": name,
                    "description": description,
                    "parameters": [
                        "type": "object",
                        "properties": properties,
                        "required": parameters.filter(\.isRequired).map(\.name),
                    ],
                ],
            ]
        }
    }

    nonisolated struct Reply: Sendable, Equatable {
        var content = ""
        var toolCalls: [ToolCall] = []
    }

    /// What the model wrote without its reasoning, which some local models put into the
    /// answer between `<think>` tags. An unclosed tag hides everything after it, so reasoning
    /// does not flash by while it streams.
    static func visibleText(_ text: String) -> String {
        guard text.contains("<think>") else { return text }
        var visible = text.replacing(/(?s)<think>.*?<\/think>/, with: "")
        if let open = visible.range(of: "<think>") {
            visible.removeSubrange(open.lowerBound...)
        }
        return visible.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Puts a streamed response back together, one line of the body at a time.
    nonisolated struct StreamReader {
        private(set) var reply = Reply()
        private(set) var isDone = false
        /// Lines that were not server-sent events, in case the server ignored `stream` and
        /// answered with one plain JSON body.
        private var plainBody = ""
        private var sawEvent = false
        /// Position in `reply.toolCalls` of each `index` the server numbers its calls with.
        private var slots: [Int: Int] = [:]

        /// Returns true when the line added to the content.
        mutating func consume(_ line: String) throws -> Bool {
            guard line.hasPrefix("data:") else {
                // SSE comments and other fields carry nothing. Anything else may be a plain body.
                if !sawEvent, !line.hasPrefix(":"), !line.hasPrefix("event:") { plainBody += line }
                return false
            }
            sawEvent = true
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" {
                isDone = true
                return false
            }
            guard let chunk = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] else {
                return false
            }
            if let message = ChatCompletionsClient.errorMessage(in: chunk) {
                throw RemoteModelError.inBand(message)
            }
            guard let choice = (chunk["choices"] as? [[String: Any]])?.first,
                  let delta = choice["delta"] as? [String: Any] else { return false }
            for call in delta["tool_calls"] as? [[String: Any]] ?? [] {
                add(call)
            }
            guard let text = delta["content"] as? String, !text.isEmpty else { return false }
            reply.content += text
            return true
        }

        private mutating func add(_ call: [String: Any]) {
            let function = call["function"] as? [String: Any] ?? [:]
            let id = call["id"] as? String ?? ""
            let position: Int
            if let index = call["index"] as? Int {
                if let known = slots[index] {
                    position = known
                } else {
                    position = appendCall()
                    slots[index] = position
                }
            } else if !id.isEmpty || reply.toolCalls.isEmpty {
                // Servers that leave the index out send each call whole, with its own id.
                position = appendCall()
            } else {
                position = reply.toolCalls.count - 1
            }
            if !id.isEmpty { reply.toolCalls[position].id = id }
            if let name = function["name"] as? String, !name.isEmpty { reply.toolCalls[position].name = name }
            if let arguments = function["arguments"] as? String { reply.toolCalls[position].arguments += arguments }
        }

        private mutating func appendCall() -> Int {
            reply.toolCalls.append(ToolCall(id: "call_\(reply.toolCalls.count + 1)", name: "", arguments: ""))
            return reply.toolCalls.count - 1
        }

        /// Call after the last line. Reads the body of a server that did not stream.
        mutating func finish() throws -> Reply {
            if !sawEvent {
                guard let body = (try? JSONSerialization.jsonObject(with: Data(plainBody.utf8))) as? [String: Any] else {
                    throw RemoteModelError.invalidResponse
                }
                if let message = ChatCompletionsClient.errorMessage(in: body) {
                    throw RemoteModelError.inBand(message)
                }
                guard let message = (body["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any] else {
                    throw RemoteModelError.invalidResponse
                }
                reply.content = message["content"] as? String ?? ""
                for call in message["tool_calls"] as? [[String: Any]] ?? [] {
                    add(call)
                }
            }
            reply.toolCalls.removeAll { $0.name.isEmpty }
            return reply
        }
    }
}

/// Talks to one server that speaks the OpenAI chat completions API.
///
/// Requests leave out everything servers disagree about: no token limit (`max_tokens` and
/// `max_completion_tokens` each fail somewhere, and reasoning models spend the limit on
/// thinking) and no temperature (some models only take their default).
nonisolated struct ChatCompletionsClient: Sendable {
    let configuration: CustomModelConfiguration
    var session = ChatCompletionsClient.defaultSession

    /// Long on purpose: a local model can spend minutes reading a long transcript before the
    /// first token, and the request timeout is how long the server may stay silent.
    static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 300
        configuration.timeoutIntervalForResource = 3600
        return URLSession(configuration: configuration)
    }()

    private static let errorBodyLimit = 64 * 1024

    /// Sends one request and returns the complete reply. `onContent` gets the text written so
    /// far each time it grows. With `jsonObject`, the server is asked to guarantee JSON, and
    /// asked again without that guarantee if it does not know the option.
    func send(
        _ messages: [ChatCompletions.Message],
        tools: [ChatCompletions.ToolDefinition] = [],
        jsonObject: Bool = false,
        onContent: (String) -> Void = { _ in }
    ) async throws -> ChatCompletions.Reply {
        do {
            return try await perform(messages, tools: tools, jsonObject: jsonObject, onContent: onContent)
        } catch let error as RemoteModelError where jsonObject && error.isRejectedRequest {
            return try await perform(messages, tools: tools, jsonObject: false, onContent: onContent)
        }
    }

    /// The models the server offers, for picking one in Settings.
    func models() async throws -> [String] {
        let request = try request(path: "models", body: nil)
        do {
            let (data, response) = try await session.data(for: request)
            try Self.check(response, body: data, model: "")
            guard let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let entries = body["data"] as? [[String: Any]] else { throw RemoteModelError.invalidResponse }
            return entries.compactMap { $0["id"] as? String }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        } catch let error as URLError {
            throw RemoteModelError.from(error)
        }
    }

    /// Asks the model for one word, to find out whether the server, key and model work.
    func verify() async throws {
        let reply = try await send([.init(role: .user, content: "Reply with the single word OK.")])
        guard !reply.content.isEmpty else { throw RemoteModelError.emptyResponse }
    }

    private func perform(
        _ messages: [ChatCompletions.Message],
        tools: [ChatCompletions.ToolDefinition],
        jsonObject: Bool,
        onContent: (String) -> Void
    ) async throws -> ChatCompletions.Reply {
        var body: [String: Any] = [
            "model": configuration.trimmedModel,
            "messages": messages.map(\.json),
            "stream": true,
        ]
        if !tools.isEmpty { body["tools"] = tools.map(\.json) }
        if jsonObject { body["response_format"] = ["type": "json_object"] }
        var request = try request(path: "chat/completions", body: body)
        request.setValue("text/event-stream, application/json", forHTTPHeaderField: "Accept")

        do {
            let (bytes, response) = try await session.bytes(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                var data = Data()
                for try await byte in bytes {
                    data.append(byte)
                    if data.count >= Self.errorBodyLimit { break }
                }
                try Self.check(response, body: data, model: configuration.trimmedModel)
            }
            var reader = ChatCompletions.StreamReader()
            for try await line in bytes.lines {
                try Task.checkCancellation()
                if try reader.consume(line) { onContent(reader.reply.content) }
                if reader.isDone { break }
            }
            return try reader.finish()
        } catch let error as URLError {
            throw RemoteModelError.from(error)
        }
    }

    private func request(path: String, body: [String: Any]?) throws -> URLRequest {
        guard let endpoint = configuration.endpoint, body == nil || !configuration.trimmedModel.isEmpty else {
            throw RemoteModelError.notConfigured
        }
        var request = URLRequest(url: endpoint.appending(path: path))
        let key = configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return request
    }

    private static func check(_ response: URLResponse, body: Data, model: String) throws {
        guard let http = response as? HTTPURLResponse else { throw RemoteModelError.invalidResponse }
        guard !(200..<300).contains(http.statusCode) else { return }
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let message = json.flatMap(errorMessage) ?? ""
        throw RemoteModelError.from(status: http.statusCode, message: message, model: model)
    }

    /// Servers word their errors differently: `{"error": {"message": ...}}` is the original,
    /// `{"error": "..."}`, `{"message": ...}` and `{"detail": ...}` are the common variations.
    static func errorMessage(in json: [String: Any]) -> String? {
        if let error = json["error"] as? [String: Any] {
            return error["message"] as? String ?? error["code"] as? String ?? ""
        }
        if let error = json["error"] as? String { return error }
        // Only alongside no choices: a normal chunk never has these, but stay out of its way.
        guard json["choices"] == nil else { return nil }
        return json["message"] as? String ?? json["detail"] as? String
    }
}
