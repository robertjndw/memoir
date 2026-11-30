import Foundation

/// What can go wrong talking to a custom model server. Kept apart from `IntelligenceError`,
/// whose messages are about Apple Intelligence.
nonisolated enum RemoteModelError: LocalizedError, Equatable, Sendable {
    case notConfigured
    case unauthorized
    case modelNotFound(String)
    /// A 404 that is not about the model: almost always a base URL without its `/v1`.
    case endpointNotFound
    case rateLimited
    case contextTooLarge
    case timeout
    /// Nothing answered at all. Carries the system's description of why.
    case unreachable(String)
    case server(status: Int, message: String)
    case invalidResponse
    case emptyResponse

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            "The custom model is not set up yet. Add its server and model name in Settings."
        case .unauthorized:
            "The model server rejected the API key. Check the key in Settings."
        case .modelNotFound(let model):
            "The model server does not know the model \"\(model)\". Check the model name in Settings."
        case .endpointNotFound:
            "The model server was not found at this address. Check the server URL in Settings. It usually ends in /v1."
        case .rateLimited:
            "The model server is receiving too many requests or the account is out of quota. Try again in a moment."
        case .contextTooLarge:
            "This was too much text for the model to handle at once. Lower the context window in Settings if this keeps happening."
        case .timeout:
            "The model server took too long to respond. Try again."
        case .unreachable(let reason):
            reason.isEmpty ? "The model server could not be reached." : "The model server could not be reached. \(reason)"
        case .server(0, let message):
            message.isEmpty ? "The model server reported an error." : "The model server reported an error: \(message)"
        case .server(let status, let message):
            message.isEmpty ? "The model server reported an error (\(status))." : "The model server reported an error (\(status)): \(message)"
        case .invalidResponse:
            "The model server sent an answer Memoir could not read. Check that it speaks the OpenAI chat completions API."
        case .emptyResponse:
            "The model returned an empty answer. Try again, or try another model."
        }
    }

    /// Worth an automatic retry after a short pause.
    var isTransient: Bool {
        switch self {
        case .rateLimited, .timeout: true
        case .server(let status, _): [500, 502, 503, 529].contains(status)
        default: false
        }
    }

    /// The server or the account is the problem, so every further request fails the same way.
    var affectsEveryRequest: Bool {
        switch self {
        case .notConfigured, .unauthorized, .modelNotFound, .endpointNotFound, .unreachable: true
        default: false
        }
    }

    /// The server understood the request and refused a part of it, typically an optional
    /// feature such as tools or a response format it does not implement.
    var isRejectedRequest: Bool {
        if case .server(let status, _) = self { return [400, 422, 501].contains(status) }
        return false
    }

    private static func saysContextOverflow(_ message: String) -> Bool {
        let lowered = message.lowercased()
        return [
            "context length", "context_length", "context window", "context size", "maximum context",
            "too many tokens", "prompt is too long", "input is too long", "reduce the length", "token limit",
        ].contains(where: lowered.contains)
    }

    /// An error reported inside a response that started out fine, so without a status of its own.
    static func inBand(_ message: String) -> RemoteModelError {
        saysContextOverflow(message) ? .contextTooLarge : .server(status: 0, message: String(message.prefix(300)))
    }

    static func from(status: Int, message: String, model: String) -> RemoteModelError {
        let lowered = message.lowercased()
        if [400, 413, 422].contains(status), saysContextOverflow(message) {
            return .contextTooLarge
        }
        switch status {
        case 401, 403: return .unauthorized
        case 404: return lowered.contains("model") ? .modelNotFound(model) : .endpointNotFound
        case 408, 504: return .timeout
        case 413: return .contextTooLarge
        case 429: return .rateLimited
        default: return .server(status: status, message: String(message.prefix(300)))
        }
    }

    static func from(_ error: URLError) -> any Error {
        switch error.code {
        case .cancelled: CancellationError()
        case .timedOut: RemoteModelError.timeout
        default: RemoteModelError.unreachable(error.localizedDescription)
        }
    }
}
