import Foundation
import TestSupport
import Testing

@Suite(.tags(.unit, .vfs))
struct Unit_VFS_ComposeStack {
    /// Stands for `docker`: it answers the ownership question, the list of paused services and `tc qdisc show`.
    private final class Docker: Sendable {
        private let commands = Recorder<[String]>()
        private let folders: String
        private let paused: String
        private let qdisc: String
        private let failingVerb: String?

        init(folders: String, paused: String = "", qdisc: String = "", failingVerb: String? = nil) {
            self.folders = folders
            self.paused = paused
            self.qdisc = qdisc
            self.failingVerb = failingVerb
        }

        var all: [[String]] { commands.values }
        var composed: [[String]] { commands.values.filter { $0.first == "compose" } }

        /// The part of each compose command from its verb on.
        var actions: [[String]] {
            composed.map { command in
                Array(command.drop { $0 != "--profile" }.dropFirst(2))
            }
        }

        func run(_ arguments: [String]) -> (status: Int32, output: String) {
            commands.append(arguments)
            if arguments.first == "ps" { return (0, folders) }
            if let failingVerb, arguments.contains(failingVerb) { return (1, "no such thing") }
            if arguments.contains("--status") { return (0, paused) }
            if arguments.suffix(5) == ["tc", "qdisc", "show", "dev", "eth0"] { return (0, qdisc) }
            return (0, "")
        }
    }

    private static let servers = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().appending(path: "Servers").path

    private static let owned = "\(servers)\n\(servers)\n"

    private static func endpoints(_ changes: [String: String] = [:]) -> TestEndpoints {
        let environment = ["CFM_TEST_RUNTIME": "compose", "CFM_TEST_COMPOSE_PROJECT": "cfmtest"]
            .merging(changes) { $1 }
        return TestEndpoints(environment: environment, envFile: URL(filePath: "/nonexistent/.env.generated"))
    }

    private func stack(_ docker: Docker) throws -> ComposeStack {
        try ComposeStack(endpoints: Self.endpoints()) { docker.run($0) }
    }

    private enum Action: String, CaseIterable {
        case pause, unpause, restart, exec, logs, dropPackets, removeFaults

        func perform(on stack: ComposeStack, service: String = "sshd-main") async throws {
            switch self {
            case .pause: try await stack.pause(service)
            case .unpause: try await stack.unpause(service)
            case .restart: try await stack.restart(service)
            case .exec: try await stack.exec(service, ["true"])
            case .logs: _ = try await stack.logs(service)
            case .dropPackets: try await stack.dropPackets()
            case .removeFaults: try await stack.removeFaults()
            }
        }
    }

    @Test(arguments: [
        ["CFM_TEST_COMPOSE_PROJECT": "forecast"],
        ["CFM_TEST_COMPOSE_PROJECT": ""],
        ["CFM_TEST_RUNTIME": "native"],
        ["CFM_TEST_RUNTIME": ""],
    ])
    func anotherProjectOrRuntimeIsRefused(changes: [String: String]) {
        let docker = Docker(folders: Self.owned)
        #expect(throws: (any Error).self) {
            try ComposeStack(endpoints: Self.endpoints(changes)) { docker.run($0) }
        }
        #expect(docker.all.isEmpty)
    }

    /// What `docker ps` prints: one line with the folder of each container.
    private static let foreign = [
        FileManager.default.temporaryDirectory.path + "\n",  // another folder that exists
        "/nonexistent/Tests/Servers\n",  // a folder that is gone
        "",  // no container
        "\(servers)\n\(FileManager.default.temporaryDirectory.path)\n",  // this checkout and another folder
        "\n",  // an empty label
        "\(servers)\n\n",
    ]

    @Test(arguments: foreign, Action.allCases)
    private func aStackThatIsNotOwnedIsLeftAlone(folders: String, action: Action) async throws {
        let docker = Docker(folders: folders, paused: "sftpgo\n", qdisc: "qdisc netem 1: root")
        let stack = try stack(docker)
        await #expect(throws: (any Error).self) { try await action.perform(on: stack) }
        #expect(docker.composed.isEmpty)
        #expect(
            docker.all == [
                [
                    "ps", "--all", "--filter", "label=com.docker.compose.project=cfmtest", "--format",
                    #"{{.Label "com.docker.compose.project.working_dir"}}"#,
                ]
            ])
    }

    @Test func aLinkToTheServersFolderIsOwned() async throws {
        let link = FileManager.default.temporaryDirectory.appending(path: "servers-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(filePath: Self.servers))
        defer { try? FileManager.default.removeItem(at: link) }
        let docker = Docker(folders: link.path + "\n")
        try await stack(docker).pause("sftpgo")
        #expect(docker.actions == [["pause", "sftpgo"]])
    }

    @Test func everyCommandActsOnTheProjectWithAnAllowedVerb() async throws {
        let docker = Docker(folders: Self.owned, paused: "sftpgo\n", qdisc: "qdisc netem 1: root")
        let stack = try stack(docker)
        for action in Action.allCases { try await action.perform(on: stack) }
        for command in docker.all where command.first != "ps" {
            #expect(command.prefix(3) == ["compose", "--project-name", "cfmtest"])
        }
        #expect(!docker.composed.isEmpty)
        for action in docker.actions {
            #expect(["ps", "pause", "unpause", "restart", "exec", "logs"].contains(action.first ?? ""))
        }
        // The ownership question comes before every compose command.
        for (index, command) in docker.all.enumerated() where command.first == "compose" {
            #expect(index > 0 && docker.all[index - 1].first == "ps")
        }
    }

    @Test func theCommandsAreAsExpected() async throws {
        let docker = Docker(folders: Self.owned)
        let stack = try stack(docker)
        try await stack.pause("sftpgo")
        try await stack.unpause("sftpgo")
        try await stack.restart("sftpgo")
        try await stack.exec("sshd-main", ["ls", "-l", "/"])
        try await stack.dropPackets()
        #expect(
            docker.composed.first == [
                "compose", "--project-name", "cfmtest", "--project-directory", Self.servers, "--file",
                Self.servers + "/compose.yaml", "--profile", "*", "pause", "sftpgo",
            ])
        #expect(
            docker.actions == [
                ["pause", "sftpgo"], ["unpause", "sftpgo"], ["restart", "sftpgo"],
                ["exec", "-T", "-u", "root", "sshd-main", "ls", "-l", "/"],
                [
                    "exec", "-T", "-u", "root", "sshd-main", "tc", "qdisc", "add", "dev", "eth0", "root", "netem",
                    "loss",
                    "100%",
                ],
            ])
    }

    @Test func logsAsksForTheLastLinesOfAService() async throws {
        let docker = Docker(folders: Self.owned)
        let stack = try stack(docker)
        _ = try await stack.logs("sshd-main")
        _ = try await stack.logs("sftpgo", lines: 7)
        #expect(
            docker.composed.first == [
                "compose", "--project-name", "cfmtest", "--project-directory", Self.servers, "--file",
                Self.servers + "/compose.yaml", "--profile", "*", "logs", "--no-color", "--no-log-prefix", "--tail",
                "200", "sshd-main",
            ])
        #expect(docker.actions.last == ["logs", "--no-color", "--no-log-prefix", "--tail", "7", "sftpgo"])
    }

    private static let listPaused = ["ps", "--status", "paused", "--services"]
    private static let show = ["exec", "-T", "-u", "root", "sshd-main", "tc", "qdisc", "show", "dev", "eth0"]
    private static let delete = ["exec", "-T", "-u", "root", "sshd-main", "tc", "qdisc", "del", "dev", "eth0", "root"]

    @Test func removeFaultsUnpausesBeforeItDeletesTheNetemRule() async throws {
        let docker = Docker(
            folders: Self.owned, paused: "sshd-main\nsftpgo\n", qdisc: "qdisc netem 8001: root loss 100%\n")
        try await stack(docker).removeFaults()
        #expect(
            docker.actions == [
                Self.listPaused, ["unpause", "sshd-main"], ["unpause", "sftpgo"], Self.show, Self.delete,
            ])
    }

    @Test func removeFaultsKeepsAQdiscThatIsNotNetem() async throws {
        let docker = Docker(folders: Self.owned, qdisc: "qdisc noqueue 0: root refcnt 2\n")
        try await stack(docker).removeFaults()
        #expect(docker.actions == [Self.listPaused, Self.show])
    }

    @Test(arguments: ["", "-a", "--all"], [Action.pause, .unpause, .restart, .exec, .logs])
    private func aServiceNameThatIsEmptyOrAnOptionIsRefused(service: String, action: Action) async throws {
        let docker = Docker(folders: Self.owned)
        let stack = try stack(docker)
        await #expect(throws: (any Error).self) { try await action.perform(on: stack, service: service) }
        #expect(docker.composed.isEmpty)
    }

    @Test func anErrorCarriesVerbServiceStatusAndOutput() async throws {
        let stack = try stack(Docker(folders: Self.owned, failingVerb: "restart"))
        let error = await #expect(throws: (any Error).self) { try await stack.restart("sftpgo") }
        #expect(error.map { "\($0)" } == "docker restart sftpgo gave status 1: no such thing")
    }
}
