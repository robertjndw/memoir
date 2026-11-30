import Foundation
import Synchronization

/// Sends every request to the language model the user picked in Settings: none, the
/// on-device system model, or a server of their own.
nonisolated final class IntelligenceRouter: Intelligence {
    private let apple: any Intelligence
    private let session: URLSession
    private let configuration = Mutex(IntelligenceConfiguration())

    init(apple: any Intelligence = AppleIntelligence(), session: URLSession = ChatCompletionsClient.defaultSession) {
        self.apple = apple
        self.session = session
    }

    private enum Route {
        case apple
        case custom(ChatCompletionsClient)
        case unavailable(IntelligenceAvailability)
    }

    private var route: Route {
        let configuration = configuration.withLock { $0 }
        switch configuration.provider {
        case .off:
            return .unavailable(.turnedOff)
        case .appleIntelligence:
            return .apple
        case .custom:
            guard configuration.custom.isComplete else { return .unavailable(.notConfigured) }
            return .custom(ChatCompletionsClient(configuration: configuration.custom, session: session))
        }
    }

    func configure(_ configuration: IntelligenceConfiguration) {
        self.configuration.withLock { $0 = configuration }
    }

    var availability: IntelligenceAvailability {
        switch route {
        case .apple: apple.availability
        case .custom: .available
        case .unavailable(let reason): reason
        }
    }

    func prewarm() {
        if case .apple = route { apple.prewarm() }
    }

    func summarize(_ request: SummaryRequest) -> AsyncThrowingStream<SummaryProgress, Error> {
        switch route {
        case .apple:
            apple.summarize(request)
        case .custom(let client):
            Summarizer.stream(backend: CustomGenerationBackend(client: client), request: request)
        case .unavailable(let reason):
            AsyncThrowingStream { $0.finish(throwing: IntelligenceError.unavailable(reason)) }
        }
    }

    func makeChatSession(
        scope: ChatScope,
        corpus: any TranscriptCorpus,
        history: [ChatTurn]
    ) async -> any ChatSessioning {
        switch route {
        case .apple:
            return await apple.makeChatSession(scope: scope, corpus: corpus, history: history)
        case .custom(let client):
            // Scoped here for the same reason as in `AppleIntelligence`: no caller can hand a
            // project chat the whole library by mistake.
            let scoped: any TranscriptCorpus = if case .project(let id) = scope {
                ProjectCorpus(base: corpus, projectID: id)
            } else {
                corpus
            }
            return CustomChatSession(scope: scope, index: RetrievalIndex(corpus: scoped), client: client, history: history)
        case .unavailable(let reason):
            return UnavailableChatSession(reason: reason)
        }
    }

    func chooseProject(_ request: ProjectChoiceRequest) async throws -> UUID? {
        switch route {
        case .apple:
            return try await apple.chooseProject(request)
        case .custom(let client):
            do {
                return try await ProjectChooser(backend: CustomGenerationBackend(client: client), request: request).run()
            } catch {
                throw IntelligenceError.from(error)
            }
        case .unavailable(let reason):
            throw IntelligenceError.unavailable(reason)
        }
    }
}

private nonisolated struct UnavailableChatSession: ChatSessioning {
    let reason: IntelligenceAvailability

    func respond(to question: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish(throwing: IntelligenceError.unavailable(reason)) }
    }
}
