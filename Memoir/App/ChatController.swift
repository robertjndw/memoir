import Foundation
import Observation
import SwiftData

/// One persisted conversation: about a single meeting, one project, or the whole library.
@Observable
final class ChatController {
    let scope: ChatScope
    private(set) var messages: [ChatMessage] = []
    /// The answer being generated. Becomes a message once complete.
    private(set) var streamingText: String?
    private(set) var isResponding = false
    var errorMessage: String?

    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private let corpus: any TranscriptCorpus
    @ObservationIgnored private var session: (any ChatSessioning)?
    @ObservationIgnored private var responseTask: Task<Void, Never>?

    init(scope: ChatScope, model: AppModel, corpus: any TranscriptCorpus) {
        self.scope = scope
        self.model = model
        self.corpus = corpus
        messages = storedMessages()
    }

    private var meeting: Meeting? {
        if case .meeting(let id) = scope { model?.meeting(with: id) } else { nil }
    }

    private var project: Project? {
        if case .project(let id) = scope { model?.project(with: id) } else { nil }
    }

    private func storedMessages() -> [ChatMessage] {
        guard let model else { return [] }
        switch scope {
        case .meeting:
            return (meeting?.messages ?? []).sorted { $0.date < $1.date }
        case .project:
            return (project?.messages ?? []).sorted { $0.date < $1.date }
        case .library:
            // The library conversation is whatever belongs to neither a meeting nor a project.
            let descriptor = FetchDescriptor<ChatMessage>(
                predicate: #Predicate { $0.meeting == nil && $0.project == nil },
                sortBy: [SortDescriptor(\.date)]
            )
            return (try? model.context.fetch(descriptor)) ?? []
        }
    }

    func send(_ text: String) {
        let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !isResponding, let model else { return }
        errorMessage = nil
        isResponding = true
        streamingText = ""

        let history = messages.map(\.turn)
        append(.user, question)

        responseTask = Task {
            defer {
                isResponding = false
                streamingText = nil
            }
            do {
                var session = session
                if session == nil {
                    session = await model.services.intelligence.makeChatSession(
                        scope: scope, corpus: corpus, history: history
                    )
                    // Cleared while the session was being made: it was built on the old history.
                    guard !Task.isCancelled else { return }
                    self.session = session
                }
                guard let session else { return }
                var answer = ""
                for try await snapshot in session.respond(to: question) {
                    answer = snapshot
                    streamingText = snapshot
                }
                // A cancelled stream just ends instead of throwing, so without this check a
                // stopped answer would be saved half-written.
                guard !Task.isCancelled else { return }
                if answer.isEmpty {
                    errorMessage = String(localized: "Memoir had no answer to that. Try asking in a different way.")
                } else {
                    append(.assistant, answer)
                }
            } catch is CancellationError {
                // Stopped by the user. Keep what was said so far out of the history.
            } catch {
                errorMessage = error.localizedDescription
                // The session's own transcript may now be out of step with ours.
                session = nil
            }
        }
    }

    func stop() {
        responseTask?.cancel()
    }

    /// The session caches what it read from the store. Call this when a transcript or summary
    /// changed so the next question starts a fresh one, seeded with the conversation so far.
    func invalidateSession() {
        session = nil
    }

    func clear() {
        stop()
        guard let model else { return }
        for message in messages {
            model.context.delete(message)
        }
        messages = []
        session = nil
        errorMessage = nil
    }

    private func append(_ role: ChatTurn.Role, _ text: String) {
        guard let model else { return }
        // A message without an owner is part of the Ask Memoir conversation, so a scoped chat
        // whose owner is gone must not save anything.
        let message: ChatMessage
        switch scope {
        case .meeting:
            guard let meeting else { return }
            message = ChatMessage(role: role, text: text)
            model.context.insert(message)
            message.meeting = meeting
        case .project:
            guard let project else { return }
            message = ChatMessage(role: role, text: text)
            model.context.insert(message)
            message.project = project
        case .library:
            message = ChatMessage(role: role, text: text)
            model.context.insert(message)
        }
        messages.append(message)
    }
}
