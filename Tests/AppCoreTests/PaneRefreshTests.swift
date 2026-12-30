import Foundation
import InMemoryFS
import LocalFS
import TestSupport
import Testing
import VFS

@testable import AppCore

/// `FolderServices.system`, with a record of the folders that it was asked to watch.
private final class RecordedSystem: Sendable {
    struct Watch: Sendable {
        let path: VFSPath
        let watch: FolderWatch
        let changes: AsyncStream<DirectoryChange>.Continuation
    }

    let watches = Recorder<Watch>()
    let ended = Recorder<VFSPath>()

    var services: FolderServices {
        var services = FolderServices.system
        services.watch = { [watches, ended] path in
            let watch = try await FolderServices.system.watch(path)
            let (changes, continuation) = AsyncStream.makeStream(of: DirectoryChange.self)
            let forwarding = Task {
                for await change in watch.changes { continuation.yield(change) }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                forwarding.cancel()
                ended.append(path)
            }
            watches.append(Watch(path: path, watch: watch, changes: continuation))
            return FolderWatch(changes: changes, polls: watch.polls, locate: watch.locate)
        }
        return services
    }

    func watch(_ number: Int) async throws -> Watch {
        try await waitUntil { [watches] in watches.values.count >= number }
        return watches.values[number - 1]
    }
}

/// Starts `/usr/bin/touch` and waits for its end.
private nonisolated func touch(_ path: VFSPath) async throws {
    let process = Process()
    process.executableURL = URL(filePath: "/usr/bin/touch")
    process.arguments = [DiskFileSystem.filePath(path)]
    let status = try await withCheckedThrowingContinuation { continuation in
        process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            continuation.resume(throwing: error)
        }
    }
    #expect(status == 0)
}

@MainActor
@Suite(
    .tags(.localDisk, .local), .serialized, .timeLimit(.minutes(1)),
    .scratchDirectory(
        in: try! DiskFileSystem.path(FileManager.default.temporaryDirectory.path), on: { DiskFileSystem() }))
struct LocalDisk_Local_PaneRefresh {
    private let disk = DiskFileSystem()

    private func scratch() throws -> VFSPath { try #require(ScratchDirectory.current).path }

    private func makeFolder(_ name: String) async throws -> VFSPath {
        let folder = try scratch().appending(name)
        try await disk.createDirectory(folder)
        return folder
    }

    private func tab(_ path: VFSPath) -> TabModel { TabModel(location: Location(fileSystem: .local, path: path)) }

    /// The other pane shows the folder too, and nobody follows it.
    private func pane(_ path: VFSPath, _ services: FolderServices = .system) -> PaneFolder {
        let window = WindowModel(first: PaneModel(tab: tab(path)), second: PaneModel(tab: tab(path)))
        return PaneFolder(window: window, side: .first, services: services)
    }

    private func loaded(_ folder: PaneFolder) async throws {
        try await observed({ folder.summary.state }, where: { [.content, .emptyFolder].contains($0) })
    }

    @Test("A file that another process creates is listed within 500 ms")
    func newFile() async throws {
        let shown = try await makeFolder("shown")
        let folder = pane(shown)
        try await loaded(folder)
        let listing = folder.tab.listing
        for round in 1...6 {
            // At rest: nothing has come for 1 s.
            var quiet = false
            while !quiet {
                let changes = listing.changes
                quiet = await withTaskGroup(of: Bool.self) { group in
                    group.addTask {
                        for await _ in changes { return false }
                        return true
                    }
                    group.addTask {
                        try? await Task.sleep(for: .seconds(1))
                        return true
                    }
                    let first = await group.next()!
                    group.cancelAll()
                    return first
                }
            }
            #expect(listing.state == .loaded && !listing.isRefreshing)

            let file = "file \(round)"
            let path = try shown.appending(file)
            let changes = listing.changes
            async let touched: Void = touch(path)
            try await shownNames(changes) { $0.rows.indexByName[name(file)] != nil }
            let arrival = Date()
            try await touched
            let attributes = try FileManager.default.attributesOfItem(atPath: DiskFileSystem.filePath(path))
            let created = try #require(attributes[.creationDate] as? Date)
            let time = Int((arrival.timeIntervalSince(created) * 1_000).rounded(.up))
            print("New file, round \(round): listed after \(time) ms")
            #expect(time <= 500)
        }
    }

    @Test("A background tab and a hidden pane have no watcher, and refresh when they are shown")
    func backgroundTab() async throws {
        let (a, b) = (try await makeFolder("a"), try await makeFolder("b"))
        let system = RecordedSystem()
        let folder = pane(a, system.services)
        try await loaded(folder)
        let first = folder.tab
        folder.pane.addTab(tab(b))
        try await waitUntil { [ended = system.ended] in ended.values == [a] }
        _ = try await system.watch(2)

        try await touch(try a.appending("new"))
        try await Task.sleep(for: .seconds(1))
        #expect(first.listing.entries.isEmpty)
        #expect(system.watches.values.map(\.path) == [a, b])

        folder.pane.selectTab(at: 0)
        try await observed({ folder.summary.itemCount }, where: { $0 == 1 })
        #expect(first.listing.rows.names == ["new"])
        #expect(system.watches.values.map(\.path) == [a, b, a])
        #expect(system.ended.values == [a, b])

        folder.window.layout = .single
        folder.window.activePane = .second
        try await waitUntil { [ended = system.ended] in ended.values == [a, b, a] }
        #expect(folder.watchedFolder == nil)
        #expect(system.watches.values.count == 3)
    }

    @Test("The watcher does not delay the listing of a new folder")
    func timeToListing() async throws {
        let folders = [try await makeFolder("a"), try await makeFolder("b")]
        let folder = pane(folders[0])
        try await loaded(folder)
        let clock = ContinuousClock()
        var times: [Duration] = []
        for round in 1...11 {
            let changes = folder.tab.listing.changes
            let start = clock.now
            folder.tab.navigate(to: Location(fileSystem: .local, path: folders[round % 2]))
            try await shownNames(changes) { $0.state == .loading }
            times.append(clock.now - start)
            try await loaded(folder)
        }
        print("From navigation to listing: \(times)")
        // Other work on the Mac only adds time, and what the code itself waits for is in every round.
        #expect(try #require(times.min()) < .milliseconds(20))
    }

    @Test("A folder that is renamed is followed to its real path")
    func renamedFolder() async throws {
        let (before, after) = (try await makeFolder("before"), try scratch().appending("after"))
        let system = RecordedSystem()
        let folder = pane(before, system.services)
        try await loaded(folder)
        // Waits for the bookmark.
        #expect(try await system.watch(1).watch.locate() == .unchanged)

        try FileManager.default.moveItem(
            atPath: DiskFileSystem.filePath(before), toPath: DiskFileSystem.filePath(after))
        let real = try #require(realpath(DiskFileSystem.filePath(after), nil))
        defer { free(real) }
        let expected = try DiskFileSystem.path(String(cString: real))
        #expect(expected != after)
        try await observed({ folder.tab.location.path }, where: { $0 != before })
        #expect(folder.tab.location.path == expected)
        try await observed({ folder.watchedFolder }, where: { $0 == expected })
        #expect(folder.summary.note == nil)
    }

    @Test("A folder that is deleted leads to the folder above it, as the tab spells it")
    func deletedFolder() async throws {
        let gone = try await makeFolder("gone")
        let folder = pane(gone)
        try await loaded(folder)
        try await disk.remove(gone)
        try await observed({ folder.tab.location.path }, where: { $0 != gone })
        #expect(folder.tab.location.path == (try scratch()))
        try await observed({ folder.summary.note }, where: { $0 == .folderGone(name: "gone") })
        try await loaded(folder)
    }

    @Test("A report about the folder without a rename leaves the path of the tab as it was")
    func rootChangedWithoutRename() async throws {
        let shown = try await makeFolder("shown")
        let system = RecordedSystem()
        let folder = pane(shown, system.services)
        try await loaded(folder)
        try await system.watch(1).changes.yield(.rootChanged)
        #expect(try await system.watch(2).path == shown)
        try await observed({ folder.watchedFolder }, where: { $0 == shown })
        #expect(folder.tab.location.path == shown)
        #expect(folder.tab.history == NavigationHistory())
        #expect(folder.summary.note == nil)
    }
}

/// The refresh after a job, in a system whose watchers report nothing (local-files.md section 4).
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_PaneRefresh {
    private let files = InMemoryFileSystem(id: .local)
    private let listed: ListingFileSystem
    private let clock = ManualClock()

    init() async throws {
        for folder in [["a"], ["a", "b"]] { try await files.createDirectory(VFSPath(components: folder.map(name))) }
        listed = ListingFileSystem(files)
    }

    private func pane(columns: Bool = false) throws -> PaneFolder {
        let tab = TabModel(location: try location("a", "b"))
        if columns { tab.viewMode = .columns }
        let window = WindowModel(
            first: PaneModel(tab: tab), second: PaneModel(tab: TabModel(location: try location())))
        return PaneFolder(window: window, side: .first, services: testServices(listed), clock: clock)
    }

    /// Time for the updates of a listing to reach the pane.
    private func settle() async throws {
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(5))
            await mainActorTurns()
        }
    }

    private func finish(_ list: Int) async throws {
        await listed.waitUntilAsked(forBatch: 1, ofList: list)
        listed.release(3, ofList: list)
        try await settle()
    }

    @Test("Many jobs in a burst cost one refresh at a time, with a pause after each")
    func burst() async throws {
        let folder = try pane()
        try await finish(1)
        let changed: Set = [try location("a", "b")]
        for _ in 0..<50 { folder.directoriesChanged(changed) }
        try await finish(2)
        for _ in 0..<50 { folder.directoriesChanged(changed) }
        try await settle()
        clock.advance(by: .milliseconds(249))
        try await settle()
        #expect(listed.listCount == 2)
        clock.advance(by: .milliseconds(1))
        try await finish(3)
        clock.advance(by: .seconds(1))
        try await settle()
        #expect(listed.listCount == 3)
    }

    @Test("A column that is not the folder of the tab is read again too, with the same pause")
    func column() async throws {
        let folder = try pane(columns: true)
        // The columns wait a moment before they are read.
        await clock.waitForSleepers(2)
        clock.advance(by: .milliseconds(100))
        for list in 1...3 { try await finish(list) }
        let column = folder.tab.folderColumns[1]
        #expect(column.location == (try location("a")) && !column.isActive)
        #expect(column.listing.rows.names == ["b"])

        try await files.writeFile(path("a", "new"), Data())
        let changed: Set = [try location("a")]
        for _ in 0..<50 { folder.directoriesChanged(changed) }
        try await finish(4)
        #expect(column.listing.rows.names == ["b", "new"])
        for _ in 0..<50 { folder.directoriesChanged(changed) }
        clock.advance(by: .milliseconds(249))
        try await settle()
        #expect(listed.listCount == 4)
        clock.advance(by: .milliseconds(1))
        try await finish(5)
        #expect(listed.listCount == 5)
    }

    @Test("Another folder, a hidden pane and results need nothing")
    func nothingToDo() async throws {
        let folder = try pane()
        try await finish(1)
        folder.directoriesChanged([try location("a"), try location("a", "b", "c")])
        folder.window.layout = .single
        folder.window.activePane = .second
        try await settle()
        folder.directoriesChanged([try location("a", "b")])
        try await settle()
        #expect(listed.listCount == 1)
    }
}
