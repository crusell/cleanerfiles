import EngineProtocol
import Foundation
import Synchronization
import TestSupport

@testable import EngineService

/// The app at the other end of a session, as `PromptBroker` sees it. The test gives the answers.
final class AppDouble: EngineTransport {
    struct Gone: Error {}

    typealias Question = (id: RequestID, request: EngineRequest)

    /// Everything the engine sent, in order.
    let log = Recorder<EngineMessage>()
    private let replies = Mutex<[RequestID: @Sendable (Result<Data, any Error>) -> Void]>([:])
    private let (questions, questionSink) = AsyncStream.makeStream(of: Question.self)
    private let (voids, voidSink) = AsyncStream.makeStream(of: RequestID.self)

    var cancelled: [RequestID] {
        log.values.compactMap { if case .event(.requestCancelled(let id)) = $0 { id } else { nil } }
    }

    func send(_ message: EngineMessage) {
        log.append(message)
        if case .event(.requestCancelled(let id)) = message { voidSink.yield(id) }
    }

    func ask<Answer: Codable & Sendable>(
        _ id: RequestID, _ request: EngineRequest, reply: @escaping @Sendable (Result<Answer, any Error>) -> Void
    ) {
        log.append(.request(id: id, request))
        replies.withLock {
            $0[id] = { result in
                reply(
                    result.flatMap { data in Result { try JSONDecoder().decode(Message<Answer>.self, from: data).body }
                    })
            }
        }
        questionSink.yield((id, request))
    }

    func nextQuestion() async -> Question { await questions.first { _ in true }! }
    func nextCancelled() async -> RequestID? { await voids.first { _ in true } }

    func answer(_ id: RequestID, _ answer: some Codable & Sendable) throws {
        let data = try JSONEncoder().encode(Message(answer))
        replies.withLock { $0.removeValue(forKey: id) }?(.success(data))
    }

    func fail(_ id: RequestID) {
        replies.withLock { $0.removeValue(forKey: id) }?(.failure(Gone()))
    }
}

extension EngineMessage {
    var isRequest: Bool { if case .request = self { true } else { false } }
}
