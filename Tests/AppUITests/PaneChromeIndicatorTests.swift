import Credentials
import EngineProtocol
import Foundation
import Observation
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import AppUI

/// What the real chrome of a pane says about a connection that the real coordinator has connected.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_UnencryptedWarning_Chrome {
    private let coordinator: PromptCoordinator
    private let chrome: PaneChrome

    init() {
        coordinator = PromptCoordinator(
            prompts: PromptQueue(clock: ManualClock()), connections: ConnectionStates(),
            credentials: CredentialStore(keychain: InMemoryKeychain()))
        coordinator.send = { _ in .done }
        chrome = PaneChrome(coordinator: coordinator)
    }

    private func spec(
        _ protocol: ConnectionProtocol, id: ConnectionID = ConnectionID(), anonymous: Bool = false
    ) -> ConnectionSpec {
        var spec = ConnectionSpec(id: id, protocol: `protocol`, host: "example.org")
        if anonymous {
            var options = FTPOptions()
            options.anonymous = true
            spec.options = .ftp(options)
        }
        return spec
    }

    private func connect(_ spec: ConnectionSpec) async throws {
        try await coordinator.connect(spec, isSaved: false, origin: .background)
    }

    @Test("Plain FTP is not encrypted, also for an anonymous login", arguments: [false, true])
    func plain(anonymous: Bool) async throws {
        let spec = spec(.ftp, anonymous: anonymous)
        try await connect(spec)
        #expect(chrome.isUnencrypted(.connection(spec.id)))
        let archive = Location(fileSystem: .connection(spec.id), path: .root)
        #expect(chrome.isUnencrypted(.archive(container: archive)))
    }

    @Test("FTPS and SFTP are encrypted", arguments: [ConnectionProtocol.ftpsExplicit, .ftpsImplicit, .sftp])
    func encrypted(_ protocol: ConnectionProtocol) async throws {
        let spec = spec(`protocol`)
        try await connect(spec)
        #expect(!chrome.isUnencrypted(.connection(spec.id)))
    }

    @Test("This Mac, a connection that was never connected and a pane without the engine say nothing")
    func nothing() async throws {
        let spec = spec(.ftp)
        try await connect(spec)
        #expect(!chrome.isUnencrypted(.local))
        #expect(!chrome.isUnencrypted(.connection(ConnectionID())))
        #expect(!PaneChrome().isUnencrypted(.connection(spec.id)))
    }

    @Test("It is known from the first connect, before the engine has it")
    func beforeLogin() async throws {
        let spec = spec(.ftp)
        let seen = Recorder<Bool>()
        coordinator.send = { [weak coordinator] _ in
            await MainActor.run {
                seen.append(PaneChrome(coordinator: coordinator).isUnencrypted(.connection(spec.id)))
            }
            return .done
        }
        #expect(!chrome.isUnencrypted(.connection(spec.id)))
        try await connect(spec)
        #expect(seen.values == [true])
    }

    @Test("A connect with other values changes it, and tells who observes")
    func reconnect() async throws {
        let id = ConnectionID()
        let changes = Recorder<Bool>()
        func observed() -> Bool {
            withObservationTracking {
                chrome.isUnencrypted(.connection(id))
            } onChange: {
                changes.append(true)
            }
        }
        #expect(!observed())
        for (count, step) in [(ConnectionProtocol.ftp, true), (.ftpsExplicit, false), (.ftp, true)].enumerated() {
            try await connect(spec(step.0, id: id))
            #expect(changes.values.count == count + 1)
            #expect(observed() == step.1)
        }
    }
}
