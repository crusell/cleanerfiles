import Foundation
import Testing

/// The S3 and WebDAV servers as the files of `Tests/Servers` describe them (`testing.md` section 6). This reads the
/// files only; no server runs.
@Suite(.tags(.unit, .vfs))
struct Unit_VFS_HTTPServerFiles {
    private struct Proxy: Decodable {
        let name: String
        let listen: String
        let upstream: String
    }

    private static let servers = packageRoot.appending(path: "Tests/Servers")

    private func text(_ path: String) throws -> String {
        try String(contentsOf: Self.servers.appending(path: path), encoding: .utf8)
    }

    /// The part of `compose.yaml` about one service, one entry a line.
    private func composeService(_ name: String) throws -> [Substring] {
        let parts = try text("compose.yaml").components(separatedBy: "\n  \(name):\n")
        try #require(parts.count == 2, "\(name)")
        return parts[1].components(separatedBy: "\n\n")[0].split(separator: "\n")
    }

    /// A tag, then the digest that pins it.
    private func isPinned(_ image: Substring) -> Bool {
        image.wholeMatch(of: /[a-z0-9.\/_-]+:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}/) != nil
    }

    @Test(arguments: [
        ("seaweedfs", 9001, "seaweedfs:8333"),
        ("garage", 9002, "garage:3900"),
        ("httpd", 8081, "httpd:8081"),
        ("httpd-digest", 8082, "httpd:8082"),
        ("httpd-tls", 8443, "httpd:8443"),
        ("httpd-selfsigned", 8444, "httpd:8444"),
        ("httpd-wronghost", 8445, "httpd:8445"),
        ("httpd-expired", 8446, "httpd:8446"),
        ("httpd-tls12", 8447, "httpd:8447"),
        ("httpd-tls13", 8448, "httpd:8448"),
        ("nginx-dav", 8083, "nginx-dav:8083"),
        ("hacdias", 8084, "hacdias:8084"),
        ("sftpgo-dav", 8086, "sftpgo:10080"),
        ("nextcloud", 8085, "nextcloud:80"),
    ])
    func theProxyLeadsToItsServer(name: String, port: Int, upstream: String) throws {
        let proxies = try JSONDecoder().decode([Proxy].self, from: Data(try text("toxiproxy.json").utf8))
            .filter { $0.name == name }
        #expect(proxies.map(\.listen) == ["0.0.0.0:\(port)"])
        #expect(proxies.map(\.upstream) == [upstream])
    }

    @Test func onlyTheSecondServersAreNightly() throws {
        for name in ["garage", "nextcloud"] {
            #expect(try composeService(name).contains("    profiles: [nightly]"), "\(name)")
        }
        for name in ["seaweedfs", "httpd", "nginx-dav", "hacdias", "sftpgo"] {
            #expect(try !composeService(name).contains { $0.hasPrefix("    profiles:") }, "\(name)")
        }
    }

    @Test func everyImageFromElsewhereIsPinned() throws {
        // Those named cfmtest- are built here.
        let images = try text("compose.yaml").split(separator: "\n")
            .compactMap { $0.wholeMatch(of: /\s+image: (\S+)/)?.1 }
            .filter { !$0.hasPrefix("cfmtest-") }
        #expect(images.count >= 5)
        for image in images { #expect(isPinned(image), "compose.yaml: \(image)") }

        for folder in try FileManager.default.contentsOfDirectory(atPath: Self.servers.appending(path: "images").path)
        where !folder.hasPrefix(".") {
            let lines = try text("images/\(folder)/Dockerfile").split(separator: "\n")
            let stages = lines.compactMap { $0.wholeMatch(of: /FROM \S+ AS (\S+)/)?.1 }
            let bases = lines.compactMap {
                $0.prefixMatch(of: /FROM (\S+)/)?.1 ?? $0.prefixMatch(of: /COPY --from=(\S+)/)?.1
            }
            #expect(!bases.isEmpty, "\(folder)")
            for base in bases where !stages.contains(base) { #expect(isPinned(base), "\(folder): \(base)") }
        }
    }

    /// The Alpine image is not used, and with 512 MB the server was killed while it stored a file of 1 GiB.
    @Test func httpdIsTheDebianImageWithEnoughMemory() throws {
        let bases = try text("images/httpd/Dockerfile").split(separator: "\n").filter { $0.hasPrefix("FROM ") }
        #expect(!bases.isEmpty)
        for base in bases {
            #expect(base.hasPrefix("FROM httpd:"), "\(base)")
            #expect(!base.contains("alpine"), "\(base)")
        }
        #expect(try composeService("httpd").contains("    mem_limit: 1500m"))
    }

    /// The Nextcloud image passes over a hook that is not executable, and does not fail.
    @Test func theNextcloudHookIsExecutable() {
        let hook = Self.servers.appending(path: "config/nextcloud/post-installation/skeleton.sh")
        #expect(FileManager.default.isExecutableFile(atPath: hook.path))
    }

    @Test func seaweedFSTakesVirtualHostsAndBackslashesAndSendsNothingHome() throws {
        let words = try text("config/seaweedfs/start.sh").split(whereSeparator: \.isWhitespace)
        for option in ["-s3.domainName=s3.localhost", "-s3.allowBackslashInKey", "-master.telemetry=false"] {
            #expect(words.contains(Substring(option)), "\(option)")
        }
    }
}
