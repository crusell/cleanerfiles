// The lines that a test and EngineProbe exchange, one JSON object per line. Debug builds only.
#if DEBUG
    import Foundation
    import VFS

    /// What the test answers to a question of the engine. A secret crosses a pipe of the test in clear text, which is
    /// only for secrets that a test has generated, in debug builds.
    public enum ProbeUserAnswer: Codable, Sendable, Equatable {
        case secret(Data)
        case noSecret
        case hostKey(HostKeyDecision)
        case certificate(CertificateDecision)
    }

    public struct ProbeCommand: Codable, Sendable, Equatable {
        public enum Call: Codable, Sendable, Equatable {
            case connect(ConnectionSpec)
            case list(Location)
            case stat(Location, followSymlinks: Bool)
            case capabilities(Location)
            case makeName(FileSystemID, String)
            case openRead(Location)
            case openWrite(Location)
            case cancel(RequestID)  // the task that runs the command with this id
            case disconnect(ConnectionID)
            /// To the question with this id. No answer follows.
            case answer(RequestID, ProbeUserAnswer)
        }

        public var id: RequestID
        public var call: Call

        public init(id: RequestID, call: Call) {
            self.id = id
            self.call = call
        }
    }

    public struct ProbeAnswer: Codable, Sendable, Equatable {
        public enum Content: Codable, Sendable, Equatable {
            case batch([Entry])  // of a listing; more follow
            /// The last answer to the command; `.done` ends a listing, and says that openRead or openWrite succeeded.
            case reply(Reply)
            /// The engine asks. `id` is that of the question and not of a command; `.answer` names it.
            case question(EngineRequest)
        }

        public var id: RequestID
        public var content: Content

        public init(id: RequestID, content: Content) {
            self.id = id
            self.content = content
        }
    }
#endif
