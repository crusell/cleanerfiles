import Foundation
import Testing

/// The FTP servers write their passive ports into their replies, so the port of the server, that of its proxy and the
/// published one must be the same (`testing.md` section 8.1). This reads the files only; no server runs.
@Suite(.tags(.unit, .vfs, .ftp))
struct Unit_VFS_FTPServerFiles {
    private struct Proxy: Decodable {
        let name: String
        let listen: String
        let upstream: String
    }

    private struct SFTPGo: Decodable {
        struct FTPD: Decodable {
            struct Binding: Decodable {
                let forcePassiveIp: String
            }
            struct Range: Decodable {
                let start: Int
                let end: Int
            }
            let bindings: [Binding]
            let passivePortRange: Range
        }
        let ftpd: FTPD
    }

    /// Only this one has no proxies: it answers `PASV` with an address where nothing is.
    private static let direct = "vsftpd-badpasv"
    private static let servers = packageRoot.appending(path: "Tests/Servers")

    private func text(_ path: String) throws -> String {
        try String(contentsOf: Self.servers.appending(path: path), encoding: .utf8)
    }

    private func proxies() throws -> [Proxy] {
        try JSONDecoder().decode([Proxy].self, from: Data(try text("toxiproxy.json").utf8))
    }

    /// The settings in a file of the vsftpd image.
    private func settings(_ name: String) throws -> [String: String] {
        let lines = try text("images/vsftpd/conf/\(name)").split(separator: "\n").filter { !$0.hasPrefix("#") }
        return try Dictionary(
            lines.map { line in
                let equals = try #require(line.firstIndex(of: "="), "\(name): \(line)")
                return (String(line[..<equals]), String(line[line.index(after: equals)...]))
            }, uniquingKeysWith: { $1 })
    }

    /// The part of `compose.yaml` about one service.
    private func composeService(_ name: String) throws -> String {
        let parts = try text("compose.yaml").components(separatedBy: "\n  \(name):\n")
        try #require(parts.count == 2, "\(name)")
        return parts[1].components(separatedBy: "\n\n")[0]
    }

    /// The configuration of each vsftpd service, by service name, with the common settings as the entrypoint adds them.
    private func configurations() throws -> [String: [String: String]] {
        let folder = Self.servers.appending(path: "images/vsftpd/conf")
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".conf") }
        let common = try settings("common.inc")
        return try Dictionary(
            uniqueKeysWithValues: names.map { name in
                let own = try settings(name)
                return ("vsftpd-\(name.dropLast(".conf".count))", common.merging(own, uniquingKeysWith: { $1 }))
            })
    }

    /// The configuration of each ProFTPD service (nightly profile), by service name, with the common settings and without
    /// the comments.
    private func proFTPDConfigurations() throws -> [String: [[String]]] {
        let files = ["proftpd": "explicit", "proftpd-implicit": "implicit"]
        return try files.mapValues { name in
            let lines = try text("images/proftpd/conf/common.inc") + text("images/proftpd/conf/\(name).conf")
            return lines.split(separator: "\n")
                .map { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
                .filter { $0.first?.hasPrefix("#") == false }
        }
    }

    /// The passive ports of each service that has any.
    private func passivePorts() throws -> [String: ClosedRange<Int>] {
        var ports: [String: ClosedRange<Int>] = [:]
        for (service, settings) in try configurations() where settings["pasv_enable"] != "NO" {
            let first = try #require(settings["pasv_min_port"].flatMap(Int.init), "\(service)")
            let last = try #require(settings["pasv_max_port"].flatMap(Int.init), "\(service)")
            try #require(first <= last, "\(service)")
            if service != Self.direct { #expect(settings["pasv_address"] == "127.0.0.1", "\(service)") }
            ports[service] = first...last
        }
        for (service, lines) in try proFTPDConfigurations() {
            let range = try #require(lines.first { $0.first == "PassivePorts" }, "\(service)")
            let first = try #require(range.count == 3 ? Int(range[1]) : nil, "\(service)")
            let last = try #require(Int(range[2]), "\(service)")
            try #require(first <= last, "\(service)")
            #expect(lines.contains(["MasqueradeAddress", "127.0.0.1"]), "\(service)")
            ports[service] = first...last
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let ftpd = try decoder.decode(SFTPGo.self, from: Data(try text("config/sftpgo/sftpgo.json").utf8)).ftpd
        #expect(ftpd.bindings.map(\.forcePassiveIp) == ["127.0.0.1"])
        let range = ftpd.passivePortRange
        try #require(range.start <= range.end)
        ports["sftpgo"] = range.start...range.end
        return ports
    }

    /// The ports in `compose.yaml` as `(service, port on 127.0.0.1, port in the container)`, with the ranges expanded.
    private func published() throws -> [(service: String, host: Int, container: Int)] {
        var service = ""
        var ports: [(service: String, host: Int, container: Int)] = []
        for line in try text("compose.yaml").split(separator: "\n") {
            if let name = line.wholeMatch(of: /^  ([a-z0-9-]+):/) { service = String(name.1) }
            for port in line.matches(of: /"127\.0\.0\.1:(\d+)(?:-(\d+))?:(\d+)(?:-(\d+))?"/) {
                let host = try #require(Int(port.1))
                let container = try #require(Int(port.3))
                let count = (port.2.flatMap { Int($0) } ?? host) - host
                #expect(count == (port.4.flatMap { Int($0) } ?? container) - container, "\(line)")
                try #require(count >= 0, "\(line)")
                ports += (0...count).map { (service, host + $0, container + $0) }
            }
        }
        return ports
    }

    @Test func everyConfigurationIsThere() throws {
        let expected = [
            "tls12", "tls13", "noreuse", "implicit", "legacy", "badpasv", "active", "selfsigned", "wronghost",
            "expired",
        ]
        #expect(try configurations().keys.sorted() == expected.map { "vsftpd-\($0)" }.sorted())
        for name in expected {
            let service = try composeService("vsftpd-\(name)")
            #expect(service.contains("VSFTPD_CONF: \(name) }"), "\(name)")
            // Active mode works on Linux hosts only.
            #expect(service.contains("profiles: [linux]") == (name == "active"), "\(name)")
        }
    }

    @Test func theProFTPDServersAreNightlyAndRequireSessionReuse() throws {
        let proxies = try proxies()
        let expected = [("proftpd", 2131, "proftpd:21"), ("proftpd-implicit", 2991, "proftpd-implicit:990")]
        for (name, port, upstream) in expected {
            #expect(proxies.filter { $0.name == name }.map(\.upstream) == [upstream])
            #expect(proxies.filter { $0.name == name }.map(\.listen) == ["0.0.0.0:\(port)"])
        }
        for (service, lines) in try proFTPDConfigurations() {
            #expect(!lines.joined().contains("NoSessionReuseRequired"), "\(service)")
            #expect(try composeService(service).contains("profiles: [nightly]"), "\(service)")
        }
    }

    @Test func everyPassivePortHasAProxyWithTheSameNumber() throws {
        let proxies = try proxies()
        let published = try published()
        for (service, ports) in try passivePorts() where service != Self.direct {
            #expect(ports.count == 4, "\(service)")
            for port in ports {
                let found = proxies.filter { $0.upstream == "\(service):\(port)" }
                #expect(found.map(\.listen) == ["0.0.0.0:\(port)"], "\(service) \(port)")
                // The scripts and tests find a passive proxy by the end of its name.
                #expect(found.allSatisfy { $0.name.hasSuffix("-\(port)") }, "\(service) \(port)")
                #expect(
                    published.contains { $0 == ("toxiproxy", port, port) }, "toxiproxy does not publish \(port)")
            }
        }
    }

    @Test func everyProxyIsPublished() throws {
        let published = try published()
        for proxy in try proxies() {
            let port = try #require(proxy.listen.split(separator: ":").last.flatMap { Int($0) })
            #expect(published.contains { $0 == ("toxiproxy", port, port) }, "\(proxy.name)")
        }
    }

    @Test func noPortOrNameIsUsedTwice() throws {
        let proxies = try proxies()
        #expect(Set(proxies.map(\.listen)).count == proxies.count)
        #expect(Set(proxies.map(\.name)).count == proxies.count)
        let hosts = try published().map(\.host)
        #expect(Set(hosts).count == hosts.count)
        let passive = try passivePorts().values.flatMap { Array($0) }
        #expect(Set(passive).count == passive.count)
    }

    @Test func theServerWithTheWrongAddressIsReachedDirectly() throws {
        let direct = Self.direct
        #expect(try configurations()[direct]?["pasv_address"] == "10.0.0.1")
        #expect(try !proxies().contains { $0.name.hasPrefix(direct) || $0.upstream.hasPrefix(direct) })
        let ports = try #require(try passivePorts()[direct])
        let published = try published().filter { $0.service == direct }
        #expect(published.contains { $0.host == 2125 && $0.container == 21 })
        for port in ports { #expect(published.contains { $0.host == port && $0.container == port }, "\(port)") }
    }
}
