import Foundation
import Testing

/// Reads the files of `Tests/Servers`, for the suites that check them without a server.
enum ServerFiles {
    struct Proxy: Decodable {
        let name: String
        let listen: String
        let upstream: String
    }

    static let folder = packageRoot.appending(path: "Tests/Servers")

    static func text(_ path: String) throws -> String {
        try String(contentsOf: folder.appending(path: path), encoding: .utf8)
    }

    static func proxies() throws -> [Proxy] {
        try JSONDecoder().decode([Proxy].self, from: Data(try text("toxiproxy.json").utf8))
    }

    /// The part of `compose.yaml` about one service.
    static func composeService(_ name: String) throws -> String {
        let parts = try text("compose.yaml").components(separatedBy: "\n  \(name):\n")
        try #require(parts.count == 2, "\(name)")
        return parts[1].components(separatedBy: "\n\n")[0]
    }
}
