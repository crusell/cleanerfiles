// The lines that a test and EngineProbe exchange, one JSON object per line. Debug builds only.
#if DEBUG
    import Foundation
    import VFS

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
        }

        public var id: RequestID
        public var content: Content

        public init(id: RequestID, content: Content) {
            self.id = id
            self.content = content
        }
    }
#endif
