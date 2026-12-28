import Foundation

#if canImport(XPC)
    import Synchronization
    import XPC
#endif

/// Encodes `value` and decodes it as `type`, once with JSON and, on macOS, once with the encoder that
/// `XPCSession` uses on the wire. Throws only when `value` cannot be encoded or sent.
func wireResults<Value: Encodable & Sendable, Output: Decodable & Sendable>(
    of value: Value, as type: Output.Type
) throws -> [(encoder: String, result: Result<Output, any Error>)] {
    let data = try JSONEncoder().encode(value)
    let json = ("JSON", Result { try JSONDecoder().decode(type, from: data) })
    #if canImport(XPC)
        return [json, ("XPC", try XPCLoop.shared.result(of: value, as: type))]
    #else
        return [json]
    #endif
}

/// `value` after each encoder.
func roundTrips<Value: Codable & Sendable>(_ value: Value) throws -> [(encoder: String, value: Value)] {
    try wireResults(of: value, as: Value.self).map { ($0.encoder, try $0.result.get()) }
}

#if canImport(XPC)
    /// A session from this process to itself through an anonymous listener. There is one for the whole process
    /// and it is never released, because releasing an active `XPCSession` without `cancel` ends the process.
    // @unchecked: the session and the listener are only read, and `lock` allows one message at a time.
    private final class XPCLoop: @unchecked Sendable {
        static let shared = XPCLoop()

        private struct Empty: Codable {}
        private struct NothingReceived: Error {}

        private let decode: Mutex<(@Sendable (XPCReceivedMessage) -> Void)?>
        private let lock = Mutex(())
        private let listener: XPCListener
        private let session: Result<XPCSession, any Error>

        private init() {
            decode = Mutex(nil)
            listener = XPCListener(options: .inactive) { request in
                request.accept { (message: XPCReceivedMessage) -> (any Encodable)? in
                    let handler = XPCLoop.shared.decode.withLock { $0 }
                    handler?(message)
                    return Empty()
                }
            }
            session = Result { [listener] in
                try listener.activate()
                return try XPCSession(endpoint: listener.endpoint)
            }
        }

        func result<Output: Decodable & Sendable>(
            of value: some Encodable, as type: Output.Type
        ) throws -> Result<Output, any Error> {
            try lock.withLock { _ in
                let received = Received<Output>()
                decode.withLock {
                    $0 = { message in
                        let result = Result { try message.decode(as: type) }
                        received.result.withLock { $0 = result }
                    }
                }
                defer { decode.withLock { $0 = nil } }
                let _: Empty = try session.get().sendSync(value)
                guard let result = received.result.withLock({ $0 }) else { throw NothingReceived() }
                return result
            }
        }
    }

    private final class Received<Output: Sendable>: Sendable {
        let result = Mutex<Result<Output, any Error>?>(nil)
    }
#endif
