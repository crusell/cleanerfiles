#if DEBUG
    import Foundation
    import VFS

    /// The connection of the XPC tests: an in-memory file system in the engine. It exists only in debug builds.
    public enum DebugConnection {
        /// The top-level domain is reserved (RFC 2606), so no real connection has this host.
        private static let host = "in-memory.invalid"

        /// Its root holds `fileCount` files, named by `fileName(_:)`.
        public static func spec(id: ConnectionID = ConnectionID(), fileCount: Int) -> ConnectionSpec {
            var spec = ConnectionSpec(id: id, protocol: .sftp, host: host)
            spec.user = String(fileCount)
            return spec
        }

        /// nil when `spec` is an ordinary connection, or when the count is not in 0...1_000_000.
        public static func fileCount(of spec: ConnectionSpec) -> Int? {
            guard spec.host == host, let count = spec.user.flatMap({ Int($0) }), (0...1_000_000).contains(count)
            else { return nil }
            return count
        }

        public static func fileName(_ index: Int) -> String {
            let digits = String(index)
            return "file-" + String(repeating: "0", count: max(0, 6 - digits.count)) + digits
        }
    }
#endif
