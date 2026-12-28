#if DEBUG
    import Foundation
    import VFS

    /// The connection of the XPC tests: an in-memory file system in the engine. It exists only in debug builds.
    public enum DebugConnection {
        /// The top-level domain is reserved (RFC 2606), so no real connection has this host.
        private static let host = "in-memory.invalid"

        /// What the root of the in-memory file system holds, and how it behaves.
        public struct Setup: Codable, Sendable, Equatable {
            public var fileCount: Int  // empty files in the root, named by fileName(_:)
            public var tree: [Node]  // further items in the root
            public var batchDelayMilliseconds: Int  // wait before each batch of a listing
            public var isReadOnly: Bool
            public var prompts: [Prompt]  // asked in this order before the connection opens
            public var promptTimeoutMilliseconds: Int?  // nil for the limit of the engine

            public init(
                fileCount: Int = 0, tree: [Node] = [], batchDelayMilliseconds: Int = 0, isReadOnly: Bool = false,
                prompts: [Prompt] = [], promptTimeoutMilliseconds: Int? = nil
            ) {
                self.fileCount = fileCount
                self.tree = tree
                self.batchDelayMilliseconds = batchDelayMilliseconds
                self.isReadOnly = isReadOnly
                self.prompts = prompts
                self.promptTimeoutMilliseconds = promptTimeoutMilliseconds
            }
        }

        /// Only `password`, `trust` and `accept` open the connection.
        public enum Prompt: String, Codable, Sendable {
            case credential, hostKey, certificate
        }

        public static let password = "debug password"

        public indirect enum Node: Codable, Sendable, Equatable {
            case file(FileName, size: Int)  // zero bytes as content
            case directory(FileName, [Node])
            case symlink(FileName, target: String)
            case deniedDirectory(FileName)  // listing it fails with permissionDenied

            fileprivate var isInRange: Bool {
                switch self {
                case .file(_, let size): (0...16 * 1024 * 1024).contains(size)
                case .directory(_, let children): children.allSatisfy(\.isInRange)
                case .symlink, .deniedDirectory: true
                }
            }
        }

        /// `stat` of this name in the root gives an entry whose size is the number of batches that listings of this
        /// connection have handed to the engine. Listings do not show it.
        public static let batchCounterName = "batch-counter"

        public static func spec(id: ConnectionID = ConnectionID(), _ setup: Setup) -> ConnectionSpec {
            var spec = ConnectionSpec(id: id, protocol: .sftp, host: host)
            spec.user = (try? JSONEncoder().encode(setup)).map { String(decoding: $0, as: UTF8.self) }
            return spec
        }

        /// Its root holds `fileCount` files, named by `fileName(_:)`.
        public static func spec(id: ConnectionID = ConnectionID(), fileCount: Int) -> ConnectionSpec {
            spec(id: id, Setup(fileCount: fileCount))
        }

        /// nil when `spec` is an ordinary connection, when its text cannot be read, when the count is not in
        /// 0...1_000_000, when the delay is negative or when a file is not between 0 bytes and 16 MiB.
        public static func setup(of spec: ConnectionSpec) -> Setup? {
            guard spec.host == host, let text = spec.user,
                let setup = try? JSONDecoder().decode(Setup.self, from: Data(text.utf8)),
                (0...1_000_000).contains(setup.fileCount), setup.batchDelayMilliseconds >= 0,
                setup.tree.allSatisfy(\.isInRange)
            else { return nil }
            return setup
        }

        public static func fileName(_ index: Int) -> String {
            let digits = String(index)
            return "file-" + String(repeating: "0", count: max(0, 6 - digits.count)) + digits
        }
    }
#endif
