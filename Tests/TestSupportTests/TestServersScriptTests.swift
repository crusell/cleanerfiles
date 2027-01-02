import Foundation
import Testing

/// What `scripts/test-servers` does before it touches a server. The rest needs Docker or the native programs and is
/// checked by the L3 tests.
@Suite(.tags(.unit, .vfs))
struct Unit_VFS_TestServersScript {
    /// A copy of the script and its files without what `up` generates, so that no test meets the servers of this checkout.
    private struct Checkout {
        let root: URL
        var servers: URL { root.appending(path: "Tests/Servers") }
        var environmentFile: URL { servers.appending(path: ".env.generated") }
        var native: URL { servers.appending(path: ".generated/native") }
        var programs: URL { servers.appending(path: ".generated/bin") }
        var standIns: URL { root.appending(path: "stand-ins") }
        var curlMarker: URL { root.appending(path: "curl-was-called") }

        func write(_ text: String, to file: URL) throws {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }

        /// Replaces a program by shell commands.
        func replace(_ program: String, by commands: String) throws {
            let earlier = (try? String(contentsOf: standIns, encoding: .utf8)) ?? ""
            try write("\(earlier)\(program)() (\n\(commands)\n)\n", to: standIns)
        }

        func run(_ arguments: [String]) async throws -> (status: Int32, output: String) {
            // No Docker answers here, so no test can reach a real one.
            try await runScript(
                root.appending(path: "scripts/test-servers"), arguments, standIns: standIns,
                environment: ["DOCKER_HOST": "unix:///nonexistent/docker.sock"])
        }
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// Runs `body` with a new copy, checks that nothing was downloaded, and removes the copy.
    private func withCheckout(_ body: (Checkout) async throws -> Void) async throws {
        let manager = FileManager.default
        let checkout = Checkout(root: manager.temporaryDirectory.appending(path: "servers-\(UUID().uuidString)"))
        defer { try? manager.removeItem(at: checkout.root) }

        try manager.createDirectory(
            at: checkout.root.appending(path: "scripts"), withIntermediateDirectories: true)
        try manager.createDirectory(at: checkout.servers, withIntermediateDirectories: true)
        try manager.copyItem(
            at: packageRoot.appending(path: "scripts/test-servers"),
            to: checkout.root.appending(path: "scripts/test-servers"))
        let servers = packageRoot.appending(path: "Tests/Servers")
        for name in try manager.contentsOfDirectory(atPath: servers.path)
        where name != ".generated" && name != ".env.generated" {
            try manager.copyItem(at: servers.appending(path: name), to: checkout.servers.appending(path: name))
        }
        try checkout.replace("curl", by: ": >'\(checkout.curlMarker.path)'; exit 1")

        try await body(checkout)
        #expect(!exists(checkout.curlMarker), "the script called curl")
    }

    @Test(arguments: [
        [], ["bogus"], ["up", "bogus"], ["up", "--native", "now"], ["status", "now"], ["record", "now"],
        ["hosts", "now"],
    ])
    func wrongArgumentsPrintTheUsage(arguments: [String]) async throws {
        try await withCheckout { checkout in
            let result = try await checkout.run(arguments)
            #expect(result.status == 2)
            #expect(result.output.contains("usage:"), "\(result.output)")
            #expect(result.output.contains("--native"), "\(result.output)")
        }
    }

    @Test(arguments: ["up", "status", "reset", "down", "record"])
    func withoutDockerItSaysSo(command: String) async throws {
        try await withCheckout { checkout in
            let result = try await checkout.run([command])
            #expect(result.status == 1)
            #expect(result.output.contains("Docker is not available"), "\(result.output)")
        }
    }

    /// What the resolver answers for each of the two names of virtual-hosted S3, and whether that is enough.
    struct Resolution: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let service: [String]
        let bucket: [String]
        let isEnough: Bool
    }

    private static let loopback = ["127.0.0.1"]
    private static let elsewhere = "192.0.2.1"  // TEST-NET-1 of RFC 5737

    @Test(arguments: [
        Resolution(testDescription: "both IPv4", service: loopback, bucket: loopback, isEnough: true),
        Resolution(
            testDescription: "both IPv4 and IPv6", service: ["127.0.0.1", "::1"], bucket: ["::1", "127.0.0.1"],
            isEnough: true),
        Resolution(testDescription: "neither", service: [], bucket: [], isEnough: false),
        Resolution(testDescription: "service name only", service: loopback, bucket: [], isEnough: false),
        Resolution(testDescription: "bucket name only", service: [], bucket: loopback, isEnough: false),
        Resolution(
            testDescription: "also another address", service: ["127.0.0.1", elsewhere], bucket: loopback,
            isEnough: false),
        Resolution(testDescription: "another address only", service: loopback, bucket: [elsewhere], isEnough: false),
    ])
    func hostsAsksForTheLinesUnlessBothNamesResolveHere(resolution: Resolution) async throws {
        try await withCheckout { checkout in
            // In place of the resolver: the script gives the name as the last argument.
            let answer = { (addresses: [String]) in addresses.map { "echo '\($0)'; " }.joined() }
            try checkout.replace(
                "perl",
                by: """
                    for name; do :; done
                    case $name in
                    s3.localhost) \(answer(resolution.service));;
                    cfmtest.s3.localhost) \(answer(resolution.bucket));;
                    esac
                    """)

            let result = try await checkout.run(["hosts"])
            let lines = result.output.split(separator: "\n")
            for line in ["127.0.0.1 s3.localhost", "127.0.0.1 cfmtest.s3.localhost"] {
                #expect(lines.contains(Substring(line)) == !resolution.isEnough, "\(result.output)")
            }
            #expect(result.status == (resolution.isEnough ? 0 : 1), "\(result.output)")
            #expect(result.output.contains("no /etc/hosts lines are needed") == resolution.isEnough, "\(result.output)")
            // It only prints: no command that would change the file.
            for command in ["sudo", ">>", "tee "] { #expect(!result.output.contains(command), "\(result.output)") }
        }
    }

    /// Both tiers test the same servers. SFTPGo 2.8.0 has no file for macOS: when compose.yaml gets a newer one, look again.
    @Test func theNativeVersionsAreThoseOfTheImages() throws {
        let servers = packageRoot.appending(path: "Tests/Servers")
        let images = try String(contentsOf: servers.appending(path: "compose.yaml"), encoding: .utf8)
        let rows = try String(contentsOf: servers.appending(path: "native/versions.txt"), encoding: .utf8)
            .split(separator: "\n").filter { !$0.hasPrefix("#") }.map { $0.split(separator: " ") }
        #expect(rows.count == 2)
        for row in rows {
            let (name, version) = (try #require(row.first), try #require(row.dropFirst().first))
            let image = "/\(name):\(name == "sftpgo" && version == "v2.7.6" ? "v2.8.0" : version)@"
            #expect(images.contains(image), "compose.yaml has no image \(image)")
        }
    }

    #if os(macOS)
        /// The SHA-256 of "abc", from FIPS 180-2.
        private static let hashOfABC = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        private static let wrongHash = String(repeating: "0", count: 64)

        /// Runs `up --native` with these rows and the files of both programs, which contain "abc".
        private func upNative(
            _ toxiproxy: String, _ sftpgo: String,
            _ check: (_ output: String, _ toxiproxy: URL, _ sftpgo: URL) -> Void
        ) async throws {
            try await withCheckout { checkout in
                let files = ["toxiproxy-1.0", "sftpgo-v2.0"].map { checkout.programs.appending(path: $0) }
                for file in files { try checkout.write("abc", to: file) }
                try checkout.write(
                    "# a comment\ntoxiproxy 1.0 \(toxiproxy)\nsftpgo v2.0 \(sftpgo)\n",
                    to: checkout.servers.appending(path: "native/versions.txt"))

                let result = try await checkout.run(["up", "--native"])
                #expect(result.status == 1)
                #expect(!result.output.contains("Docker"), "\(result.output)")
                #expect(!exists(checkout.environmentFile))
                #expect(!exists(checkout.native))
                check(result.output, files[0], files[1])
            }
        }

        @Test func allRowsAreCheckedBeforeAnyHash() async throws {
            try await upNative("https://example.invalid/toxiproxy \(Self.wrongHash)", "MISSING MISSING") {
                output, toxiproxy, sftpgo in
                #expect(output.contains("versions.txt"), "\(output)")
                #expect(output.contains("sftpgo"), "\(output)")
                #expect(output.contains("url"), "\(output)")
                #expect(output.contains("sha256"), "\(output)")
                #expect(!output.contains("toxiproxy"), "\(output)")
                #expect(exists(toxiproxy))
                #expect(exists(sftpgo))
            }
        }

        @Test func aWrongHashOfTheSecondProgramDeletesOnlyThatFile() async throws {
            try await upNative(
                "https://example.invalid/toxiproxy \(Self.hashOfABC)",
                "https://example.invalid/sftpgo \(Self.wrongHash)"
            ) { output, toxiproxy, sftpgo in
                #expect(output.contains("sftpgo"), "\(output)")
                #expect(output.contains(Self.wrongHash), "\(output)")
                #expect(output.contains(Self.hashOfABC), "\(output)")
                #expect(!output.contains("toxiproxy"), "\(output)")
                #expect(exists(toxiproxy))
                #expect(!exists(sftpgo))
            }
        }

        @Test func aWrongHashOfTheFirstProgramStopsBeforeTheSecond() async throws {
            try await upNative(
                "https://example.invalid/toxiproxy \(Self.wrongHash)",
                "https://example.invalid/sftpgo \(Self.hashOfABC)"
            ) { output, toxiproxy, sftpgo in
                #expect(output.contains("toxiproxy"), "\(output)")
                #expect(output.contains(Self.wrongHash), "\(output)")
                #expect(output.contains(Self.hashOfABC), "\(output)")
                #expect(!output.contains("sftpgo"), "\(output)")
                #expect(!exists(toxiproxy))
                #expect(exists(sftpgo))
            }
        }

        @Test func eachKindOfServerRefusesToStartBesideTheOther() async throws {
            try await withCheckout { checkout in
                try checkout.write("CFM_TEST_RUNTIME=compose\n", to: checkout.environmentFile)
                let native = try await checkout.run(["up", "--native"])
                #expect(native.status == 1)
                #expect(native.output.contains("scripts/test-servers down"), "\(native.output)")
                #expect(exists(checkout.environmentFile))
            }
            try await withCheckout { checkout in
                let record = checkout.native.appending(path: "sshd.pid")
                try checkout.write("1\n", to: record)
                let compose = try await checkout.run(["up"])
                #expect(compose.status == 1)
                #expect(compose.output.contains("scripts/test-servers down"), "\(compose.output)")
                #expect(exists(record))
            }
        }

        /// After a restart of the Mac a recorded process id can belong to any program.
        @Test func downLeavesAForeignProcessAlone() async throws {
            try await withCheckout { checkout in
                let foreign = Process()
                foreign.executableURL = URL(filePath: "/bin/sleep")
                foreign.arguments = ["60"]
                try foreign.run()
                defer { foreign.terminate() }
                try checkout.write(
                    "\(foreign.processIdentifier)\n", to: checkout.native.appending(path: "sshd.pid"))
                try checkout.write("CFM_TEST_RUNTIME=native\n", to: checkout.environmentFile)

                let result = try await checkout.run(["down"])
                #expect(result.status == 0, "\(result.output)")
                #expect(foreign.isRunning)
                #expect(!exists(checkout.native))
                #expect(!exists(checkout.environmentFile))
            }
        }
    #endif
}
