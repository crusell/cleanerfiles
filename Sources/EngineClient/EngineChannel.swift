import EngineProtocol

/// Gets a question of the engine. `answer` must be called exactly once, from any thread.
typealias OnEngineRequest =
    @Sendable (RequestID, EngineRequest, _ answer: @escaping @Sendable (EngineRequestAnswer) -> Void) -> Void

/// The way to the engine, so that unit tests need no XPC session.
protocol EngineChannel: Sendable {
    /// Has sent the request when it returns, so calls one after another keep their order. `reply` is called exactly once,
    /// from any thread, also when sending fails or the channel breaks. It can run inside this call, because a dead
    /// session fails at once: never call `send` while holding a lock that `reply` needs.
    func send(_ request: Request, id: RequestID, reply: @escaping @Sendable (Result<Reply, any Error>) -> Void)

    /// More than one call is fine.
    func cancel()
}
