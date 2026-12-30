import EngineProtocol
import Foundation
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import EngineService
@testable import SSHTransport

private let fileSize = 4096

/// testing.md section 14, target P3 of transfers.md section 21: the upload of small files with the queue, the data path
/// and the pool of the engine, against `put -r` of `/usr/bin/sftp` to the same server. Both times include the login. The
/// two are measured in turn, so that other work on the Mac hits both alike. No entry in `Tests/Perf/baseline.json` yet:
/// that comes from the reference Mac.
@Suite(
    .serialized, .tags(.ssh), .timeLimit(.minutes(60)),
    .enabled(
        if: ProcessInfo.processInfo.environment["CFM_PERF"] == "1"
            && FileManager.default.isExecutableFile(atPath: "/usr/sbin/sshd")))
struct Perf_Transfer_SmallFiles {
    @Test func withoutDelay() async throws {
        try await measure(files: 20_000, repetitions: 3, delay: .zero, key: "p3")
    }

    /// Fewer files, so that the suite stays below ten minutes: `put -r` waits for more than three round trips per file.
    @Test func withADelay() async throws {
        try await measure(files: 400, repetitions: 5, delay: .milliseconds(20), key: "p3Delayed")
    }

    private func measure(files: Int, repetitions: Int, delay: Duration, key: String) async throws {
        try await LoopbackSSHServer.run(delay: delay) { server in
            let bench = try Bench(server, files: files)
            var tool: [Double] = []
            var engine: [Double] = []
            for run in 1...repetitions {
                let load = Self.load()
                tool.append(try await bench.sftp(run))
                engine.append(try await bench.engine(run))
                print(
                    "Perf_Transfer_SmallFiles: \(files) files, delay \(delay), run \(run): sftp \(tool[run - 1]) s, "
                        + "engine \(engine[run - 1]) s, load \(load) to \(Self.load())")
            }
            let (ofTool, ofEngine) = (tool.sorted()[repetitions / 2], engine.sorted()[repetitions / 2])
            print(
                "Perf_Transfer_SmallFiles: \(files) files, delay \(delay), median of \(repetitions): sftp \(ofTool) s, "
                    + "engine \(ofEngine) s, ratio \(ofEngine / ofTool)")
            try writePerfResults(
                ["\(key)SftpSeconds": ofTool, "\(key)EngineSeconds": ofEngine], of: "Perf_Transfer_SmallFiles")
            if ProcessInfo.processInfo.environment["CFM_PERF_STRICT"] == "1" {
                #expect(ofEngine <= ofTool * 1.2)
            }
        }
    }

    private static func load() -> String {
        var averages = [0.0, 0, 0]
        getloadavg(&averages, 3)
        return String(format: "%.1f", averages[0])
    }
}

/// A local folder `source` of `files` small files and what both clients need, all below the folder of the server.
private struct Bench {
    let server: LoopbackSSHServer
    let root: String
    let source: String
    let files: Int

    init(_ server: LoopbackSSHServer, files: Int) throws {
        self.server = server
        self.files = files
        root = "\(server.root)/c"
        source = "\(server.root)/source"
        for folder in [root, "\(root)/home", "\(root)/home/.ssh", "\(root)/run", source] {
            try FileManager.default.createDirectory(
                atPath: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let content = Data((0..<fileSize).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        for index in 0..<files {
            try content.write(to: URL(filePath: "\(source)/file-\(index)"))
        }
        let key = try String(contentsOfFile: "\(server.root)/host_key.pub", encoding: .utf8)
        try "[\(server.host)]:\(server.port) \(key)"
            .write(toFile: "\(root)/known_hosts", atomically: true, encoding: .utf8)
        try """
        Host *
          IdentityFile \(server.plainKeyPath)
          IdentitiesOnly yes
          IdentityAgent none
          UserKnownHostsFile \(root)/known_hosts
          GlobalKnownHostsFile /dev/null
          StrictHostKeyChecking yes
          BatchMode yes

        """.write(toFile: "\(root)/config", atomically: true, encoding: .utf8)
    }

    /// Seconds for `put -r` of the folder.
    func sftp(_ run: Int) async throws -> Double {
        let target = try makeTarget("sftp-\(run)")
        defer { try? FileManager.default.removeItem(atPath: target) }
        try "put -r \(source) \(target)/\n".write(toFile: "\(root)/batch", atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/sftp")
        process.arguments = [
            "-q", "-F", "\(root)/config", "-P", "\(server.port)", "-b", "\(root)/batch",
            "\(server.user)@\(server.host)",
        ]
        process.environment = ["HOME": "\(root)/home", "PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let start = ContinuousClock.now
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        let seconds = (ContinuousClock.now - start) / .seconds(1)
        #expect(status == 0)
        try check("\(target)/source")
        return seconds
    }

    /// Seconds from `connect` to the end of the job, with the default settings.
    func engine(_ run: Int) async throws -> Double {
        let target = try makeTarget("engine-\(run)")
        defer { try? FileManager.default.removeItem(atPath: target) }

        var spec = ConnectionSpec(name: "n", protocol: .sftp, host: server.host)
        spec.port = server.port
        spec.user = server.user
        var options = SFTPOptions()
        options.ssh.authentication = .key
        options.ssh.privateKeyPath = server.plainKeyPath
        spec.options = .sftp(options)
        let id = spec.id

        let registry = BackendRegistry()
        let context = BackendContext(ssh: SSHPoolHarness.settings(root, knownHosts: "known_hosts"))
        let pools = ConnectionPools(
            localFileSystem: { try registry.fileSystem(.local) },
            makeLink: { spec, _ in try registry.makeLink(for: spec, context) })
        let transport = AppDouble()
        let key = SessionKey()
        pools.begin(session: ObjectIdentifier(key), transport: transport, settings: EngineSettings())

        let (states, state) = AsyncStream.makeStream(of: JobState.self)
        let queue = TransferQueue(
            journal: try Journal(directory: URL(filePath: "\(root)/journal-\(run)"), engineBuild: "1"),
            sessions: pools, settings: EngineSettings(), clock: .system, performer: DataPath(),
            onJobChange: { if $0.state.isTerminal || $0.state == .paused { state.yield($0.state) } })
        pools.observe(
            statusChanged: { [weak queue] in Task { await queue?.sessionsChanged() } },
            jobFileSystems: { [.connection(id)] })

        let job = JobSpec(
            operation: .copy(
                sources: [SourceRef(location: Location(fileSystem: .local, path: try Self.path(source)))],
                destinationDirectory: Location(fileSystem: .connection(id), path: try Self.path(target))))
        let start = ContinuousClock.now
        try await pools.connect(spec, certificatePin: nil, prompts: PromptBroker(transport: transport))()
        try await queue.submit(job)
        let ended = await states.first { _ in true }
        let seconds = (ContinuousClock.now - start) / .seconds(1)

        _ = await queue.endInOrder()
        await pools.disconnect(id)()
        #expect(ended == .completed)
        try check("\(target)/source")
        return seconds
    }

    private final class SessionKey: Sendable {}

    private func makeTarget(_ name: String) throws -> String {
        let target = "\(server.tree)/\(name)"
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: false)
        return target
    }

    private func check(_ folder: String) throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: folder)
        #expect(names.count == files)
        let sizes = try names.map {
            try FileManager.default.attributesOfItem(atPath: "\(folder)/\($0)")[.size] as? Int
        }
        #expect(sizes.allSatisfy { $0 == fileSize })
    }

    private static func path(_ path: String) throws -> VFSPath {
        try path.split(separator: "/").reduce(.root) { try $0.appending(String($1)) }
    }
}
