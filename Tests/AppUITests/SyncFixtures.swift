import AppKit
import ConnectionStore
import Credentials
import EngineClient
import EngineProtocol
import Foundation
import InMemoryFS
import SwiftUI
import Synchronization
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import AppUI

/// An engine whose comparisons the test ends, which has one page for every plan, and which takes every job.
final class SyncEngineDouble: Sendable {
    private struct State {
        var requests: [Request] = []
        var entries: [SyncPlanEntry] = []
        var comparisons: [AsyncThrowingStream<SyncCompareUpdate, any Error>.Continuation] = []
        var jobs: [Job] = []
        var submitError: VFSError?
    }

    private let state = Mutex(State())

    var requests: [Request] { state.withLock { $0.requests } }
    var submits: [JobSpec] { requests.compactMap { if case .submit(let spec) = $0 { spec } else { nil } } }
    var discards: Int { requests.count { if case .discardSyncPlan = $0 { true } else { false } } }
    var comparisons: Int { state.withLock { $0.comparisons.count } }

    var entries: [SyncPlanEntry] {
        get { state.withLock { $0.entries } }
        set { state.withLock { $0.entries = newValue } }
    }

    var submitError: VFSError? {
        get { state.withLock { $0.submitError } }
        set { state.withLock { $0.submitError = newValue } }
    }

    /// The latest comparison.
    func send(_ update: SyncCompareUpdate) { state.withLock { $0.comparisons.last }?.yield(update) }
    func endComparison(_ error: VFSError? = nil) { state.withLock { $0.comparisons.last }?.finish(throwing: error) }

    var engine: JobEngine {
        JobEngine(
            send: { [self] request in
                try state.withLock { state in
                    state.requests.append(request)
                    switch request {
                    case .syncPlanPage: return .syncPlanPage(SyncPlanPage(entries: state.entries, hasMore: false))
                    case .listJobs: return .jobs(state.jobs)
                    case .submit(let spec):
                        if let error = state.submitError { throw error }
                        let job = Job(
                            id: JobID(), spec: spec, priorityClass: .user, queuePosition: 0, groupID: nil,
                            state: .running, pauseReason: nil,
                            counters: JobCounters(
                                expansionComplete: true, itemsTotal: 4, itemsDone: 1, itemsFailed: 0, itemsSkipped: 0,
                                bytesTotal: 100, bytesDone: 40, pendingDecisions: 0),
                            createdAt: Date(timeIntervalSince1970: 0), startedAt: nil, finishedAt: nil, summary: nil)
                        state.jobs.append(job)
                        return .jobID(job.id)
                    default: return .done
                    }
                }
            }, status: { .idle }, renewSession: {}, allowRelaunch: {},
            syncCompare: { [self] _ in
                let (stream, continuation) = AsyncThrowingStream.makeStream(of: SyncCompareUpdate.self)
                state.withLock { $0.comparisons.append(continuation) }
                return stream
            })
    }
}

enum SyncSamples {
    static let server = ConnectionID()

    static func entry(
        _ index: Int, _ name: String, _ difference: SyncPlanEntry.Difference, left: Entry.Kind? = nil,
        right: Entry.Kind? = nil, _ action: SyncPlanEntry.Action = .skip, contents: SyncPlanEntry.Contents? = nil,
        isConflict: Bool = false
    ) -> SyncPlanEntry {
        let name = FileName(raw: Data(name.utf8))
        func item(_ kind: Entry.Kind?) -> Entry? {
            kind.map {
                Entry(name: name, kind: $0, size: $0 == .file ? 10 : nil, isHidden: false, backendSpecific: [:])
            }
        }
        return SyncPlanEntry(
            index: index, relativePath: [name], kind: left ?? right ?? .file, left: item(left), right: item(right),
            contents: contents, difference: difference, action: action, isConflict: isConflict)
    }

    /// Three files and a folder are in it, so that it counts as five items.
    static func oldFolder(_ index: Int = 0, on side: SyncSide = .right) -> SyncPlanEntry {
        entry(
            index, "old", side == .right ? .rightOnly : .leftOnly, left: side == .left ? .directory : nil,
            right: side == .right ? .directory : nil, side == .right ? .deleteRight : .deleteLeft,
            contents: .init(items: 4, bytes: 300))
    }

    static func newFile(_ index: Int = 1) -> SyncPlanEntry {
        entry(index, "new", .leftOnly, left: .file, .copyToRight)
    }

    static func same(_ index: Int = 2) -> SyncPlanEntry {
        entry(index, "same", .identical, left: .file, right: .file)
    }

    static func capabilities(trash: Bool = true, times: Bool = true, checksums: Set<ChecksumAlgorithm> = [])
        -> Capabilities
    {
        var capabilities = Capabilities.inMemoryDefault
        capabilities.trash = trash
        capabilities.setModified = times
        capabilities.setModifiedOnWrite = times
        capabilities.checksums = checksums
        return capabilities
    }
}

/// One sync window without `MainWindows`: a session with an engine of the test. The left folder is on this Mac.
@MainActor final class SyncFixture {
    /// What the views have asked the window for, in order.
    enum Call: Equatable {
        case main, sync, transfers, close, closed
        case reconnect(ConnectionID)
    }

    let engine = SyncEngineDouble()
    let connections = ConnectionStates()
    let transfers: TransferQueueModel
    let session: SyncSessionModel
    private(set) var calls: [Call] = []
    private var login: CheckedContinuation<Void, any Error>?

    init(
        _ mode: SyncSpec.Mode = .oneWay, _ direction: SyncSpec.Direction = .leftToRight, server: Bool = false,
        trash: Bool = true, left: Capabilities? = nil, right: Capabilities? = nil
    ) async throws {
        transfers = TransferQueueModel(engine: engine.engine)
        if server {
            connections.add(SyncSamples.server)
            #expect(connections.change(SyncSamples.server, to: .connected))
        }
        var setup = SyncSetup(
            left: TransferSamples.location("Users/a/Site"),
            right: TransferSamples.location(
                "srv/Backup", on: server ? .connection(SyncSamples.server) : .local))
        setup.mode = mode
        setup.direction = direction
        let leftFolder = setup.left
        let known = (
            left: left ?? SyncSamples.capabilities(trash: trash),
            right: right ?? SyncSamples.capabilities(trash: trash && !server)
        )
        var connect: (@MainActor () async throws -> Void)?
        session = SyncSessionModel(
            setup: setup, transfers: transfers, connections: connections, connect: { _ in try await connect?() },
            capabilities: { $0 == leftFolder ? known.left : known.right }, clock: ManualClock())
        connect = { [weak self] in
            try await withCheckedThrowingContinuation { self?.login = $0 }
        }
        try await wait("What the folders can do") { self.session.capabilities.count == 2 }
    }

    var context: SyncWindowContext {
        var context = SyncWindowContext()
        context.serverName = { $0 == SyncSamples.server ? "web01" : nil }
        context.connectionState = { [connections] in connections.states[$0] }
        context.reconnect = { [weak self] in self?.calls.append(.reconnect($0)) }
        context.showMainWindow = { [weak self] in self?.calls.append(.main) }
        context.showSyncWindow = { [weak self] in self?.calls.append(.sync) }
        context.showTransfers = { [weak self] in self?.calls.append(.transfers) }
        context.close = { [weak self] in self?.calls.append(.close) }
        context.closed = { [weak self] in self?.calls.append(.closed) }
        return context
    }

    /// The content of the window, never ordered in.
    func panel() -> NSPanel {
        let panel = NSWindow.neverShown(SyncContent(session: session, context: context).frame(width: 980, height: 700))
        panel.layoutIfNeeded()
        return panel
    }

    func compare() async throws {
        let before = engine.comparisons
        session.compare()
        try await wait("The comparison") { engine.comparisons > before }
    }

    /// Compares with this result.
    func showPreview(_ entries: [SyncPlanEntry], reconnected: Bool = false) async throws {
        engine.entries = entries
        try await compare()
        engine.send(
            .plan(
                SyncPlan(
                    id: SyncPlanID(), spec: session.setup.spec, createdAt: Date(timeIntervalSince1970: 0),
                    reconnectedDuringCompare: reconnected, counts: .counting(entries))))
        engine.endComparison()
        try await wait("The preview") { session.preview?.isComplete == true }
    }

    func disconnect() { #expect(connections.change(SyncSamples.server, to: .disconnected(.idle))) }

    func endLogin(_ error: VFSError? = nil) async throws {
        try await wait("The login") { login != nil }
        // The state changes before the login returns, as in the app.
        if error == nil { #expect(connections.change(SyncSamples.server, to: .connected)) }
        if let error { login?.resume(throwing: error) } else { login?.resume() }
        login = nil
    }
}

/// The windows as the app builds them, with a library in a temporary folder and one main window that is never shown.
@MainActor final class SyncWindowsFixture {
    let engine = SyncEngineDouble()
    let windows: MainWindows
    let window: MainWindow
    let sessions: SyncSessions
    let remote: RemoteConnections
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
        "cfm-sync-window-\(UUID().uuidString)")
    private(set) var opened: [SyncSessionID] = []

    init() throws {
        let prompts = PromptQueue(clock: ManualClock())
        let coordinator = PromptCoordinator(
            prompts: prompts, connections: ConnectionStates(),
            credentials: CredentialStore(keychain: InMemoryKeychain()))
        coordinator.send = engine.engine.send
        let files = InMemoryFileSystem(id: .local)
        let directory = folder
        let services = FolderServices(
            fileSystem: { _ in files },
            watch: { _ in FolderWatch(changes: AsyncStream { $0.finish() }, polls: false) { .unchanged } },
            volumes: { AsyncStream { $0.finish() } }, isPrivacyDenial: { _ in false }, homeFolder: .root,
            library: { _ in try ConnectionLibrary(directory: directory) },
            search: { _ in AsyncStream { $0.finish() } })
        windows = MainWindows(
            arguments: [], services: services, transfers: TransferQueueModel(engine: engine.engine), prompts: prompts,
            coordinator: coordinator
        ) { _ in }
        window = windows.window(UUID())
        window.didOpen()
        sessions = try #require(windows.sync)
        remote = try #require(sessions.remote)
        windows.onOpenSync = { [weak self] in self?.opened.append($0) }
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    func open() throws -> SyncSessionID {
        window.model.perform(.synchroniseFolders)
        return try #require(opened.last)
    }

    func savePreset(_ name: String) async throws -> UUID {
        let location = Location(fileSystem: .local, path: .root)
        let id = try await remote.saveSyncPreset(
            SyncSetup(left: location, right: location).spec, as: name, replacing: false)
        try await wait("The preset") { remote.syncPreset(id)?.name == name }
        return id
    }
}
