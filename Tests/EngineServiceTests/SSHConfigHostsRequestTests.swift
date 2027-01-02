import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import EngineService

// Only a debug engine reads `debug-home`. A release engine would read the configuration of the user.
#if DEBUG
    @Suite(.tags(.unit), .engineFixture, .timeLimit(.minutes(1)))
    struct Unit_Engine_SSHConfigHosts {
        private let engine = EngineFixture.current!.makeEngine()
        private let session: EngineSession
        /// The support folder that the app sends with `hello`.
        private let support = EngineFixture.current!.support
        /// The `.ssh` folder of the home that the engine takes instead of the user's.
        private var ssh: String { "\(support)/debug-home/.ssh" }

        /// Makes `debug-home` for every case: without it the engine reads the user's own `~/.ssh/config`.
        init() throws {
            session = engine.makeSession(transport: AppDouble())
            try FileManager.default.createDirectory(
                atPath: "\(support)/debug-home", withIntermediateDirectories: true)
        }

        @Test func theAliasesComeInOrderWithThoseOfAnIncludedFile() async throws {
            try write("config", "Host one\n  HostName one.test\nInclude more\nHost three\n")
            try write("more", "Host two\n")
            await sayHello()

            #expect(await ask(.listSSHConfigHosts) == .sshConfigHosts(["one", "two", "three"]))
        }

        @Test func wildcardPatternsAreLeftOut() async throws {
            try write("config", "Host *\nHost web-? !old *.test plain\n")
            await sayHello()

            #expect(await ask(.listSSHConfigHosts) == .sshConfigHosts(["plain"]))
        }

        @Test func noFileGivesAnEmptyList() async {
            await sayHello()

            #expect(await ask(.listSSHConfigHosts) == .sshConfigHosts([]))
        }

        @Test func beforeHelloItIsRefused() async throws {
            try write("config", "Host one\n")

            guard case .failure(.protocolViolation) = await ask(.listSSHConfigHosts) else {
                Issue.record("The request was not refused")
                return
            }
        }

        // MARK: helpers

        private func write(_ name: String, _ content: String) throws {
            try FileManager.default.createDirectory(atPath: ssh, withIntermediateDirectories: true)
            try Data(content.utf8).write(to: URL(filePath: "\(ssh)/\(name)"))
        }

        private func sayHello() async {
            let hello = Hello(
                sshAuthSock: nil, supportDirectory: support, cacheDirectory: "\(support)/cache",
                settings: EngineSettings())
            _ = await ask(.hello(hello))
        }

        private func ask(_ request: Request) async -> Reply {
            await cancellableWait(cancelled: .failure(.cancelled)) { waiter in
                session.receive(RequestMessage(id: RequestID(), request: request)) {
                    waiter.resume(returning: $0)
                }
            }
        }
    }
#endif
