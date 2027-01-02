import ConnectionStore
import EngineClient
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

/// With a library in a temporary folder and the engine of `CoordinatorFixture`.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
final class Unit_App_RemoteConnections {
    private let base = CoordinatorFixture()
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
        "cfm-remote-\(UUID().uuidString)")
    private let library: ConnectionLibrary
    private let remote: RemoteConnections
    private let pin = Data(repeating: 7, count: 32)

    private var window: WindowID { base.window }
    private var connects: [Request] { base.engine.requests.filter { if case .connect = $0 { true } else { false } } }

    init() throws {
        library = try ConnectionLibrary(directory: folder)
        remote = RemoteConnections(coordinator: base.coordinator, library: Task { [library] in library })
        // As `EngineClient` and the router do it: the status comes a little later.
        base.coordinator.allowRelaunch = { [engine = base.engine.engine, base] in
            engine.allowRelaunch()
            Task { @MainActor in base.router.receive(.status(.idle)) }
        }
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    /// Saved, with the pin.
    private func save(_ spec: ConnectionSpec = sftp()) async throws -> ConnectionSpec {
        try await library.save(spec)
        try await library.setCertificatePin(pin, for: spec.id)
        return try #require(await library.contents.connections.first { $0.id == spec.id })
    }

    /// The engine has the `connect`, which is answered when the connection is connected.
    private func finish(_ spec: ConnectionSpec, pin: Data?) async throws {
        let call = try await base.engine.next(.connect(spec, certificatePin: pin))
        base.report(spec, .connecting, .connected)
        call.reply(.done)
    }

    private func connectAdHoc(_ spec: ConnectionSpec) async throws {
        let task = Task { try await remote.connect(spec, isSaved: false, in: window) {} }
        try await finish(spec, pin: nil)
        try await task.value
    }

    private func expectQuestion(of spec: ConnectionSpec, offersRemember: Bool = true) async throws {
        let question = try await base.answer(.password, spec, with: "typed", remember: false)
        #expect(question.offersRemember == offersRemember)
    }

    // MARK: - Connect

    @Test(
        "A saved connection gets its pin, an ad-hoc one none and no offer to remember; the state is there first",
        arguments: [true, false])
    func connect(isSaved: Bool) async throws {
        let spec = try await save()
        let begun = Recorder<ConnectionState?>()
        #expect(remote.state(of: spec.id) == nil && !remote.isOpen(spec.id))
        let task = Task {
            try await remote.connect(spec, isSaved: isSaved, in: window) { begun.append(remote.state(of: spec.id)) }
        }
        let call = try await base.engine.next(.connect(spec, certificatePin: isSaved ? pin : nil))
        #expect(begun.values == [.connecting] && remote.isOpen(spec.id))
        base.report(spec, .connecting)
        try await expectQuestion(of: spec, offersRemember: isSaved)
        base.report(spec, .connected)
        call.reply(.done)
        try await task.value
        #expect(remote.state(of: spec.id) == .connected && begun.values.count == 1)
    }

    @Test("A saved connection is connected as it is stored now")
    func connectStored() async throws {
        let old = try await save()
        var spec = old
        spec.initialPath = "/srv"
        try await library.save(spec)
        let task = Task { try await remote.connect(old, isSaved: true, in: window) {} }
        try await finish(spec, pin: pin)
        try await task.value
    }

    @Test("The end of the caller ends the request")
    func cancel() async throws {
        let spec = sftp()
        let sent = Recorder<Request>()
        base.coordinator.send = { request in
            sent.append(request)
            try? await Task.sleep(for: .seconds(30))
            throw Task.isCancelled ? VFSError.cancelled : .timedOut
        }
        let task = Task { try await remote.connect(spec, isSaved: false, in: window) {} }
        try await until { !sent.values.isEmpty }
        task.cancel()
        await #expect(throws: VFSError.cancelled) { try await task.value }
        #expect(remote.state(of: spec.id)?.paneState == .disconnected)
    }

    // MARK: - Reconnect

    @Test("A question that waits is shown, and nothing is connected a second time")
    func review() async throws {
        let spec = try await save()
        try await base.connect(spec, origin: .background)
        let reply = base.ask(.password, spec)
        try await until { base.coordinator.needsAttention(spec.id) }
        remote.reconnect(spec.id, in: window)
        _ = try await base.waitForQuestion()
        try base.type("typed", remember: false)
        #expect(await reply.value == .secret("typed"))
        try await base.engine.settle()
        #expect(connects.count == 1)
    }

    @Test("Retry Now connects with what is stored, and its questions come to the window")
    func retryNow() async throws {
        var spec = try await save()
        Task { try? await remote.connect(spec, isSaved: true, in: base.other) {} }
        try await finish(spec, pin: pin)
        base.report(spec, .reconnecting(attempt: 2))
        #expect(remote.isOpen(spec.id))
        spec.name = "Renamed"
        try await library.save(spec)
        remote.reconnect(spec.id, in: window)
        _ = try await base.engine.next(.connect(spec, certificatePin: pin))
        base.report(spec, .connecting)
        try await expectQuestion(of: spec)
        #expect(base.engine.relaunches == 0)
    }

    @Test("An unknown connection is left alone")
    func unknown() async throws {
        base.router.receive(.status(.stopped))
        remote.reconnect(ConnectionID(), in: window)
        remote.restore(ConnectionID())
        try await base.engine.settle()
        #expect(base.engine.requests.isEmpty && base.engine.relaunches == 0)
        #expect(remote.states.states.isEmpty)
    }

    @Test("An ad-hoc connection that is kept is a saved one from its next connect on")
    func keep() async throws {
        let spec = sftp()
        try await connectAdHoc(spec)
        #expect(remote.connection(spec.id) == spec && remote.saved.isEmpty)
        base.report(spec, .disconnected(.idle))
        remote.reconnect(spec.id, in: window)
        try await finish(spec, pin: nil)

        await remote.save(spec)
        try await until { remote.saved.map(\.id) == [spec.id] }
        try await library.setCertificatePin(pin, for: spec.id)
        base.report(spec, .disconnected(.requested))
        remote.reconnect(spec.id, in: window)
        _ = try await base.engine.next(.connect(spec, certificatePin: pin))
        base.report(spec, .connecting)
        try await expectQuestion(of: spec, offersRemember: true)
    }

    // MARK: - Restore

    @Test("A restored connection connects in the background, so its question raises no sheet")
    func restore() async throws {
        let spec = try await save()
        remote.restore(spec.id)
        remote.restore(spec.id)
        _ = try await base.engine.next(.connect(spec, certificatePin: pin))
        base.report(spec, .connecting)
        let reply = base.ask(.password, spec)
        try await until { base.coordinator.needsAttention(spec.id) }
        #expect(base.question() == nil && base.question(in: base.other) == nil)
        #expect(connects.count == 1)
        reply.cancel()
        _ = await reply.value
    }

    enum NotRestored: CaseIterable { case optionIsOff, adHoc, open, disconnected }

    @Test("What is not restored", arguments: NotRestored.allCases)
    func notRestored(_ reason: NotRestored) async throws {
        var spec = sftp()
        spec.reconnectAutomatically = reason != .optionIsOff
        if reason != .adHoc { spec = try await save(spec) }
        switch reason {
        case .optionIsOff: break
        case .adHoc:
            try await connectAdHoc(spec)
            remote.states.remove(spec.id)
        case .open: try await base.connect(spec)
        case .disconnected:
            try await base.connect(spec).reply(.done)
            base.report(spec, .disconnected(.requested))
        }
        let before = connects.count
        remote.restore(spec.id)
        try await base.engine.settle()
        #expect(connects.count == before)
    }

    // MARK: - An engine that has stopped

    @Test("After the third crash the user's Reconnect launches the engine, and its questions still come to the window")
    func relaunch() async throws {
        let spec = try await save()
        Task { try? await remote.connect(spec, isSaved: true, in: window) {} }
        try await finish(spec, pin: pin)
        base.router.receive(.status(.stopped))
        #expect(remote.state(of: spec.id) == .disconnected(.engineRestarted))

        remote.reconnect(spec.id, in: window)
        _ = try await base.engine.next(.connect(spec, certificatePin: pin))
        #expect(base.engine.relaunches == 1)
        base.router.receive(.status(.starting))
        base.router.receive(.status(JobEngineDouble.running))
        base.report(spec, .connecting)
        try await expectQuestion(of: spec)
        try await base.engine.settle()
        #expect(connects.count == 2, "The new session does not connect it once more")
    }

    @Test("A restored tab does not launch an engine that has stopped, and after one crash nobody has to ask")
    func noRelaunch() async throws {
        let spec = try await save()
        base.router.receive(.status(.stopped))
        remote.restore(spec.id)
        try await base.engine.next(.connect(spec, certificatePin: pin)).fail(.connectionLost)
        try await until { remote.state(of: spec.id)?.paneState == .offline }

        base.router.receive(.status(.interrupted))
        remote.reconnect(spec.id, in: window)
        _ = try await base.engine.next(.connect(spec, certificatePin: pin))
        #expect(base.engine.relaunches == 0)
    }

    // MARK: - Disconnect and the library

    @Test("Disconnect")
    func disconnect() async throws {
        let spec = sftp()
        try await connectAdHoc(spec)
        remote.disconnect(spec.id)
        let call = try await base.engine.next(.disconnect(spec.id))
        base.report(spec, .disconnected(.requested))
        call.reply(.done)
        #expect(!remote.isOpen(spec.id) && remote.state(of: spec.id) == .disconnected(.requested))
        #expect(remote.connection(spec.id) == spec, "Reconnect still knows it")
    }

    @Test("The saved connections follow the library, in the order of the Connections window, and win")
    func follows() async throws {
        let group = ConnectionGroup(name: "Group")
        try await library.save(group)
        var (grouped, first) = (sftp(host: "a.example.org"), sftp(host: "b.example.org"))
        grouped.groupID = group.id
        try await connectAdHoc(first)
        try await library.save(grouped)
        first.name = "Renamed"
        try await library.save(first)
        try await until { remote.saved.map(\.id) == [first.id, grouped.id] }
        #expect(remote.connection(first.id)?.name == "Renamed")
        #expect(remote.connection(ConnectionID()) == nil)
        try await library.deleteConnection(grouped.id)
        try await until { remote.saved.map(\.id) == [first.id] }
    }
}
