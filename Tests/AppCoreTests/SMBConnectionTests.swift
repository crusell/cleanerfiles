import ConnectionStore
import EngineProtocol
import Foundation
import LocalFS
import Synchronization
import TestSupport
import Testing
import VFS

@testable import AppCore

/// Mounts as macOS would, once the test has said what a mount gives. A mount waits until then, and ends with `cancelled`
/// when its task is cancelled (local-files.md section 12.1).
final class FakeShares: ShareMounter {
    let mounts = Recorder<ConnectionSpec>()
    let answer = Mutex<Result<VFSPath, VFSError>?>(nil)
    /// What the system has mounted, by connection.
    let mounted = Mutex<[ConnectionID: VFSPath]>([:])

    func mount(_ connection: ConnectionSpec) async throws -> VFSPath {
        mounts.append(connection)
        while true {
            if let answer = answer.withLock({ $0 }) {
                let path = try answer.get()
                mounted.withLock { $0[connection.id] = path }
                return path
            }
            do { try await Task.sleep(for: .milliseconds(5)) } catch { throw VFSError.cancelled }
        }
    }

    func mountPoints(of connections: [ConnectionSpec]) async -> [ConnectionID: VFSPath] {
        let mounted = mounted.withLock { $0 }
        return mounted.filter { id, _ in connections.contains { $0.id == id } }
    }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_SMBConnection {
    private let app: RemotePaneFixture
    private let shares = FakeShares()
    private let mountPoint = try! path("Volumes", "Public")

    init() async throws {
        app = try await RemotePaneFixture()
        app.shares = shares
        try await app.makeLocalFolder(mountPoint)
    }

    private func share(folder: String? = "/Reports") -> ConnectionSpec {
        var spec = ConnectionSpec(name: "NAS", protocol: .smb, host: "nas.local")
        var smb = SMBOptions()
        smb.share = "Public"
        spec.options = .smb(smb)
        spec.initialPath = folder
        spec.localFolder = "/site"
        return spec
    }

    private func mounted() -> [VFSPath: MountedVolume] {
        [mountPoint: MountedVolume(name: "Public", canEject: true)]
    }

    private func location(_ components: String...) throws -> Location {
        Location(fileSystem: .local, path: try VFSPath(components: components.map(name)))
    }

    @Test("The pane goes to the initial folder in the mount, the other pane to Local Folder, and no engine connects")
    func opensInTheMount() async throws {
        let spec = try await app.save(share())
        try await app.makeLocalFolder(path("Volumes", "Public", "Reports"))
        let window = try app.launch()
        shares.answer.withLock { $0 = .success(mountPoint) }
        await window.open(spec, isSaved: true)

        #expect(
            window.model.pane(window.model.activePane).currentTab.location
                == (try location("Volumes", "Public", "Reports")))
        #expect(window.model.pane(window.model.activePane.other).currentTab.location == (try location("site")))
        #expect(shares.mounts.values.map(\.id) == [spec.id])
        #expect(window.remote?.state(of: spec.id) == .connected)
        try await app.engine.settle()
        #expect(app.connects == 0)
        #expect(window.model.shareFailure == nil)
    }

    @Test("A missing initial folder opens the top of the share, and the status bar says so")
    func missingFolder() async throws {
        let spec = try await app.save(share())
        let window = try app.launch()
        shares.answer.withLock { $0 = .success(mountPoint) }
        await window.open(spec, isSaved: true)

        let folder = window.folder(window.model.activePane)
        #expect(folder.tab.location == (try location("Volumes", "Public")))
        try await observed({ folder.summary.note }, where: { $0 == .notInShare(folder: "/Reports") })
    }

    @Test("While macOS mounts, the pane shows Connecting at its folder, and Esc ends the mount without a message")
    func escWhileMounting() async throws {
        let spec = try await app.save(share())
        let window = try app.launch()
        let folder = window.folder(window.model.activePane)
        let before = folder.tab.location
        let opening = Task { await window.open(spec, isSaved: true) }
        try await observed({ folder.summary.state }, where: { $0 == .connecting })
        #expect(window.remote?.state(of: spec.id) == .connecting)
        #expect(folder.tab.location == before)

        window.model.cancel()
        await opening.value
        #expect(folder.tab.location == before && folder.summary.state != .connecting)
        #expect(window.remote?.state(of: spec.id) == nil && window.model.shareFailure == nil)
    }

    @Test("A cancelled sign-in keeps the folder and shows nothing, and another error shows its message")
    func failures() async throws {
        let spec = try await app.save(share())
        let window = try app.launch()
        let before = window.model.pane(window.model.activePane).currentTab.location

        shares.answer.withLock { $0 = .failure(.cancelled) }
        await window.open(spec, isSaved: true)
        #expect(window.model.pane(window.model.activePane).currentTab.location == before)
        #expect(window.model.shareFailure == nil)

        shares.answer.withLock { $0 = .failure(.timedOut) }
        await window.open(spec, isSaved: true)
        #expect(window.model.pane(window.model.activePane).currentTab.location == before)
        #expect(window.model.shareFailure?.name == "NAS" && window.model.shareFailure?.error == .timedOut)
        #expect(window.remote?.state(of: spec.id) == nil)
        window.dismissShareFailure()
        #expect(window.model.shareFailure == nil)
    }

    @Test("A restored tab on a share and a launch never mount")
    func launchNeverMounts() async throws {
        _ = try await app.save(share())
        let first = try app.launch()
        first.model.pane(.first).currentTab.open(try location("Volumes", "Public"))
        let last = first.model
        let window = try app.launch(last)
        try await app.shows(.emptyFolder, window.folder(.first))
        try await app.engine.settle()
        #expect(shares.mounts.values.isEmpty && app.connects == 0)
    }

    @Test("The state of the row follows the volumes, also for a share that another app has mounted")
    func rowState() async throws {
        let spec = try await app.save(share())
        let window = try app.launch()
        let remote = try #require(window.remote)
        #expect(remote.state(of: spec.id) == nil)
        shares.mounted.withLock { $0[spec.id] = mountPoint }
        app.volumes.set(mounted())
        try await observed({ remote.state(of: spec.id) }, where: { $0 == .connected })
        #expect(remote.isOpen(spec.id))
        app.volumes.set([:])
        try await observed({ remote.state(of: spec.id) }, where: { $0 == nil })
    }

    @Test("Disconnect, in a pane on the share or on the row, ejects the volume as Eject does")
    func disconnectEjects() async throws {
        let spec = try await app.save(share(folder: nil))
        let window = try app.launch()
        shares.answer.withLock { $0 = .success(mountPoint) }
        app.volumes.set(mounted())
        await window.open(spec, isSaved: true)
        #expect(window.model.state(of: .disconnect).isEnabled)

        window.model.perform(.disconnect)
        try await until { app.ejected.values == [mountPoint] }
        // The pane leaves the volume before it goes.
        #expect(window.model.pane(window.model.activePane).currentTab.location.path == app.home)
        #expect(!window.model.state(of: .disconnect).isEnabled)
        let remote = try #require(window.remote)
        try await observed({ remote.state(of: spec.id) }, where: { $0 == nil })

        // Mounted again, by Finder this time.
        app.volumes.set(mounted())
        try await observed({ remote.state(of: spec.id) }, where: { $0 == .connected })
        remote.disconnect(spec.id)
        try await until { app.ejected.values == [mountPoint, mountPoint] }
        try await app.engine.settle()
        #expect(app.disconnects == 0)
    }
}
