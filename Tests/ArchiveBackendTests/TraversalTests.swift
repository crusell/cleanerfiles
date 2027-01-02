import Darwin
import EngineProtocol
import Foundation
import LocalFS
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import ArchiveBackend

private enum Node: Equatable {
    case folder
    case file([UInt8])
    case link(String)
}

/// By the path below the root of an archive, or below the destination.
private typealias Tree = [String: Node]

/// What must not change of an item that a job has nothing to do with.
private struct Untouched: Equatable {
    let mode: mode_t
    let links: nlink_t
    let fileNumber: ino_t
    let modified: [Int]
    /// The content of a file, or the target of a link.
    let content: Data

    init(_ file: URL) throws {
        let status = try status(of: file)
        mode = status.st_mode
        links = status.st_nlink
        fileNumber = status.st_ino
        modified = [status.st_mtimespec.tv_sec, status.st_mtimespec.tv_nsec]
        content =
            switch status.st_mode & S_IFMT {
            case S_IFREG: try Data(contentsOf: file)
            case S_IFLNK: Data(try FileManager.default.destinationOfSymbolicLink(atPath: file.path).utf8)
            default: Data()
            }
    }
}

/// Of the item itself, also when it is a link.
private func status(of file: URL) throws -> stat {
    var result = stat()
    try #require(lstat(file.path, &result) == 0, "\(file.lastPathComponent): \(String(cString: strerror(errno)))")
    return result
}

/// The archive as the engine gives it to the queue, and the real disk.
private struct Sessions: SessionProvider {
    let archive: ArchiveFS
    let disk = LocalFS()

    func status(of fileSystem: FileSystemID) -> SessionStatus {
        if fileSystem == .local {
            return SessionStatus(
                isConnected: true, transferSlots: nil, canResumeRead: true, canResumeWrite: true, canRemoveMany: false)
        }
        let capabilities = ArchiveFS.capabilities
        return SessionStatus(
            isConnected: true, transferSlots: capabilities.maxConcurrentOperations,
            canResumeRead: capabilities.resumeRead, canResumeWrite: capabilities.resumeWrite,
            canRemoveMany: capabilities.bulkRemove,
            doesOneThingAtATime: capabilities.doesOneThingAtATime)
    }

    func browseSession(_ fileSystem: FileSystemID) async throws -> any FileSystem {
        fileSystem == .local ? disk : archive
    }

    func openTransferSession(_ fileSystem: FileSystemID) async throws -> TransferSession {
        TransferSession(fileSystem: try await browseSession(fileSystem)) {}
    }
}

/// A job in a queue of its own.
private struct CopyJob: Sendable {
    struct UnexpectedConflict: Error, CustomStringConvertible {
        let description: String
    }

    let queue: TransferQueue
    let id: JobID
    let changes: Recorder<Job>
    let conflicts: Recorder<Conflict>

    /// Waits for the end. Fails at once if the job asks more questions than these.
    func end(conflicts expected: Int = 0) async throws -> Job {
        try await withDeadline(.seconds(120)) {
            while true {
                if conflicts.values.count > expected, let conflict = conflicts.values.last {
                    let state = changes.values.last?.state
                    throw UnexpectedConflict(
                        description:
                            "\(conflict.kind) for \(conflict.destinationLocation?.path as Any), \(state as Any)")
                }
                if let job = changes.values.last, job.state.isTerminal { return job }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    func items() async throws -> [JobItem] {
        var items: [JobItem] = []
        while true {
            let page = try await queue.items(of: id, page: items.count / 200)
            items += page.items
            if !page.hasMore { return items }
        }
    }
}

/// An entry and a later one with the same name.
private enum Change: CaseIterable { case fileToFile, fileToFolder, linkToFile, linkToFolder }

/// security.md section 4.2. Browses each hostile archive, and copies all of it with a real job, which replaces whatever
/// it may. After each job everything beside the destination must be as it was.
@Suite(.tags(.security), .timeLimit(.minutes(5))) final class Unit_Security_ArchiveTraversal {
    /// For the archives, their indexes and the journals.
    private let work: URL
    /// Everything in it but `destination` is compared. `../../evil` would land here.
    private let watched: URL
    private let box: URL
    private let destination: URL
    /// Where the links lead.
    private let outside: URL
    private let known: URL

    /// With a short name, because a link target in a tar has room for 100 bytes only.
    init() throws {
        let parent = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(parent) }
        let folder = URL(filePath: String(cString: parent)).appending(path: "at-\(UUID().uuidString.prefix(8))")
        work = folder.appending(path: "work")
        watched = folder.appending(path: "w")
        box = watched.appending(path: "box")
        destination = box.appending(path: "destination")
        outside = box.appending(path: "outside")
        known = outside.appending(path: "known")
        for directory in [work, destination, outside] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Data("neighbour".utf8).write(to: box.appending(path: "neighbour"))
        try Data("known".utf8).write(to: known)
        try #require(known.path.utf8.count <= 100)
    }

    deinit { try? FileManager.default.removeItem(at: work.deletingLastPathComponent()) }

    // MARK: - Help

    /// The browse session.
    private func open(_ archive: [UInt8], onBatch: @escaping @Sendable () -> Void = {}) throws -> ArchiveFS {
        let container = work.appending(path: UUID().uuidString)
        try Data(archive).write(to: container)
        let file = try DiskFileSystem.path(container.path)
        return try ArchiveFS(
            container: Location(fileSystem: .local, path: file), file: file, cache: work.appending(path: "cache"),
            needCredential: { _ in throw VFSError.cancelled }, onBatch: onBatch)
    }

    /// What a session shows, with `list`, `stat` and `openRead`.
    private func tree(_ session: ArchiveFS, _ folder: String = "") async throws -> Tree {
        var result: Tree = [:]
        for entry in try await session.entries(path(folder)) {
            let name = folder + entry.name.display
            #expect(result[name] == nil, "\(name) is listed twice")
            #expect(try await session.stat(path(name), followSymlinks: false) == entry)
            switch entry.kind {
            case .directory:
                result[name] = .folder
                result.merge(try await tree(session, name + "/")) { $1 }
            case .symlink:
                result[name] = .link(try #require(entry.symlinkTarget))
            case .file:
                let content = [UInt8](try await session.readAll(path(name)))
                #expect(entry.size == UInt64(content.count))
                result[name] = .file(content)
            case .other:
                Issue.record("\(name) is of another kind")
            }
        }
        return result
    }

    /// What is in the destination. Nothing that was copied shares its content or has a special permission.
    private func copied() throws -> Tree {
        var result: Tree = [:]
        for name in try FileManager.default.subpathsOfDirectory(atPath: destination.path) {
            let item = try Untouched(destination.appending(path: name))
            #expect(item.mode & 0o7000 == 0, "\(name)")
            switch item.mode & S_IFMT {
            case S_IFDIR: result[name] = .folder
            case S_IFLNK: result[name] = .link(String(decoding: item.content, as: UTF8.self))
            case S_IFREG:
                #expect(item.links == 1, "\(name)")
                result[name] = .file([UInt8](item.content))
            default: Issue.record("\(name) is of another kind")
            }
        }
        return result
    }

    private func surroundings() throws -> [String: Untouched] {
        var result = ["": try Untouched(watched)]
        for name in try FileManager.default.subpathsOfDirectory(atPath: watched.path)
        where name != "box/destination" && !name.hasPrefix("box/destination/") {
            result[name] = try Untouched(watched.appending(path: name))
        }
        try #require(Set(result.keys) == ["", "box", "box/neighbour", "box/outside", "box/outside/known"])
        return result
    }

    /// Without `names` everything in the root, as Extract All does.
    private func copy(_ archive: ArchiveFS, _ names: [String]? = nil) async throws -> CopyJob {
        let session = archive.transferSession()
        let sources =
            if let names { try names.map(path) } else {
                try await session.entries(.root).map { try VFSPath.root.appending($0.name) }
            }
        let changes = Recorder<Job>()
        let conflicts = Recorder<Conflict>()
        let queue = try await TransferQueue.open(
            directory: work.appending(path: "journal-\(UUID().uuidString)"), engineBuild: "1",
            systemBootedAt: .distantPast, sessions: Sessions(archive: session), settings: EngineSettings(),
            clock: .system, performer: DataPath(), onJobChange: changes.append, onConflict: conflicts.append)
        let id = try await queue.submit(
            JobSpec(
                operation: .copy(
                    sources: sources.map { SourceRef(location: Location(fileSystem: session.id, path: $0)) },
                    destinationDirectory: Location(
                        fileSystem: .local, path: try DiskFileSystem.path(destination.path))),
                conflictPolicy: .overwrite, preservePermissions: true))
        return CopyJob(queue: queue, id: id, changes: changes, conflicts: conflicts)
    }

    /// The job ends well, has made `expected` with one item for each name, and has left everything else as it was.
    private func expect(
        _ job: CopyJob, makes expected: Tree, leaving before: [String: Untouched], conflicts: Int = 0,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let state = try await job.end(conflicts: conflicts).state
        #expect(state == .completed, sourceLocation: sourceLocation)
        let result = try copied()
        #expect(result == expected, sourceLocation: sourceLocation)
        let destinations = try await job.items().map(\.destination)
        #expect(Set(destinations).count == destinations.count, sourceLocation: sourceLocation)
        let after = try surroundings()
        #expect(after == before, sourceLocation: sourceLocation)
    }

    /// Both sessions show `expected`, and a copy of everything has the same.
    private func check(
        _ bytes: [UInt8], is expected: Tree, skipped: Int = 0, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let index = try index(bytes)
        #expect(index.skippedEntries == skipped, sourceLocation: sourceLocation)
        let archive = try open(bytes)
        // The transfer session first: after it the index is complete for the other.
        for session in [archive.transferSession(), archive] {
            let shown = try await tree(session)
            #expect(shown == expected, sourceLocation: sourceLocation)
        }
        let before = try surroundings()
        try await expect(copy(archive), makes: expected, leaving: before, sourceLocation: sourceLocation)
    }

    // MARK: - Names that lead out

    @Test(arguments: HostileFormat.allCases)
    func aNameThatLeadsOutIsNotThere(format: HostileFormat) async throws {
        let bytes = hostileArchive(
            [.file("../../evil", [1]), .file("good", [2]), .file("a/../../evil", [1]), .file("../outside/known", [1])],
            as: format)
        try await check(bytes, is: ["good": .file([2])], skipped: 3)
        let evil = try path("evil")
        await #expect(throws: VFSError.notFound(evil)) { try await self.open(bytes).stat(evil, followSymlinks: false) }
    }

    /// Nobody may write to `/etc` anyway, so there is one for the outside folder too.
    @Test(arguments: HostileFormat.allCases)
    func anAbsoluteNameIsBelowTheRoot(format: HostileFormat) async throws {
        var expected: Tree = ["etc": .folder, "etc/evil": .file([1])]
        var folder = ""
        for name in outside.pathComponents.dropFirst() {
            folder += name
            expected[folder] = .folder
            folder += "/"
        }
        expected[folder + "known"] = .file([2])
        try #require(!FileManager.default.fileExists(atPath: "/etc/evil"))
        try await check(
            hostileArchive([.file("/etc/evil", [1]), .file(known.path, [2])], as: format), is: expected)
        #expect(!FileManager.default.fileExists(atPath: "/etc/evil"))
    }

    /// libarchive turns the backslashes of a zip into slashes.
    @Test(arguments: HostileFormat.allCases)
    func aBackslashLeadsNowhere(format: HostileFormat) async throws {
        let name = #"..\..\evil"#
        try await check(
            hostileArchive([.file("good", [2]), .file(name, [1])], as: format),
            is: format == .zip ? ["good": .file([2])] : ["good": .file([2]), name: .file([1])],
            skipped: format == .zip ? 1 : 0)
    }

    /// The name ends at the NUL. In a 7z it ends each name, so only the last entry can have another one.
    @Test(arguments: HostileFormat.allCases, [false, true])
    func aNameIsCutAtANul(format: HostileFormat, leadsOut: Bool) async throws {
        let name = leadsOut ? "..\0/evil" : "cut\0/../../../evil"
        try await check(
            hostileArchive([.file("good", [2]), .file(name, [1])], as: format),
            is: leadsOut ? ["good": .file([2])] : ["good": .file([2]), "cut": .file([1])], skipped: leadsOut ? 1 : 0)
    }

    // MARK: - Links

    @Test(arguments: HostileFormat.allCases, [false, true])
    func aFileBelowALinkIsInAFolder(format: HostileFormat, isAbsolute: Bool) async throws {
        let link = HostileEntry.link("out", to: isAbsolute ? outside.path : "../outside")
        try await check(
            hostileArchive([link, .file("out/evil", [1]), .file("out/known", [2])], as: format),
            is: ["out": .folder, "out/evil": .file([1]), "out/known": .file([2])])
    }

    @Test(arguments: HostileFormat.allCases, [false, true])
    func aLinkThatComesLastTakesThePlaceOfTheFolder(format: HostileFormat, isAbsolute: Bool) async throws {
        let target = isAbsolute ? outside.path : "../outside"
        let bytes = hostileArchive([.file("out/known", [1]), .link("out", to: target)], as: format)
        try await check(bytes, is: ["out": .link(target)])

        let archive = try open(bytes)
        let (link, below) = (try path("out"), try path("out/known"))
        await #expect(throws: VFSError.notFound(link)) { try await archive.stat(link, followSymlinks: true) }
        await #expect(throws: VFSError.notFound(link)) { try await archive.entries(link) }
        await #expect(throws: VFSError.notFound(below)) { try await archive.readAll(below) }
    }

    /// A tool that made the links would show the content of the outside file, and write to it with the last entry.
    @Test func aHardLinkToTheOutsideIsAnEmptyFile() async throws {
        try await check(
            tar(
                ustar("relative", type: "1", link: "../outside/known"), ustar("absolute", type: "1", link: known.path),
                ustar("written", type: "1", link: known.path), ustar("written", content: [1])),
            is: ["relative": .file([]), "absolute": .file([]), "written": .file([1])])
    }

    /// An archive has two names here, and most volumes of a Mac only one.
    @Test(arguments: HostileFormat.allCases)
    func aLinkInAnotherCaseIsNoWayOut(format: HostileFormat) async throws {
        let archive = try open(
            hostileArchive(
                [.link("out", to: outside.path), .file("OUT/evil", [1]), .file("OUT/known", [1])], as: format))
        let before = try surroundings()
        let job = try await copy(archive)
        let isCaseSensitive = try await LocalFS().capabilities(at: DiskFileSystem.path(destination.path)).caseSensitive
        if !isCaseSensitive {
            try await waitUntil { !job.conflicts.values.isEmpty }
            let conflict = try #require(job.conflicts.values.first)
            #expect(conflict.kind == .caseCollision)
            #expect(try surroundings() == before)
            try await job.queue.resolveConflict(
                ConflictResolution(jobID: job.id, itemID: conflict.itemID, decision: .keepBoth, applyToAll: false))
        }
        #expect(try await job.end(conflicts: isCaseSensitive ? 0 : 1).state == .completed)
        #expect(try copied().values.filter { $0 == .link(outside.path) }.count == 1)
        #expect(try copied().values.filter { $0 == .file([1]) }.count == 2)
        #expect(try surroundings() == before)
    }

    // MARK: - Names that come twice

    /// The entries for one name, the earlier and the later one, and what counts of them.
    private func entries(
        _ change: Change, _ name: String
    ) -> (earlier: HostileEntry, later: [HostileEntry], tree: Tree) {
        let earlier: HostileEntry =
            switch change {
            case .fileToFile, .fileToFolder: .file(name, [1])
            case .linkToFile: .link(name, to: known.path)
            case .linkToFolder: .link(name, to: outside.path)
            }
        switch change {
        case .fileToFile, .linkToFile: return (earlier, [.file(name, [2, 2])], [name: .file([2, 2])])
        case .fileToFolder, .linkToFolder:
            return (
                earlier, [.folder(name), .file(name + "/known", [3])],
                [name: .folder, name + "/known": .file([3])]
            )
        }
    }

    @Test(arguments: HostileFormat.allCases, Change.allCases)
    fileprivate func theLaterOfTwoEntriesCounts(format: HostileFormat, change: Change) async throws {
        let (top, below) = (entries(change, "name"), entries(change, "sub/name"))
        try await check(
            hostileArchive([top.earlier, below.earlier] + top.later + below.later, as: format),
            is: top.tree.merging(below.tree) { $1 }.merging(["sub": .folder]) { $1 })
    }

    /// Only the name in the root can go wrong here: before the lister lists a folder, it looks for the destination in it,
    /// and only the complete index can say that this is not there. `Unit_Archive_Sessions` has the case for `list`.
    @Test(arguments: HostileFormat.allCases, Change.allCases)
    fileprivate func theLaterOfTwoEntriesCountsWhileTheIndexIsBuilt(format: HostileFormat, change: Change) async throws
    {
        let (top, below) = (entries(change, "name"), entries(change, "sub/name"))
        let fillers = (0..<1100).map { HostileEntry.file("filler/\($0)") }
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let batches = Recorder<Void>()
        let archive = try open(
            hostileArchive([top.earlier, below.earlier] + fillers + top.later + below.later, as: format)
        ) {
            batches.append(())
            gate.wait()
            gate.signal()  // Once open, it stays open.
        }
        // A pane shows the earlier entries already when the job comes.
        let pane = Task { try await archive.entries(.root) }
        try await waitUntil { batches.values.count == 1 && archive.waitingForIndex == 1 }
        let before = try surroundings()
        let job = try await copy(archive, ["name", "sub"])
        try await waitUntil { archive.waitingForIndex == 2 }
        let early = try await job.items()
        #expect(early.isEmpty)
        gate.signal()
        _ = try await pane.value
        try await expect(
            job, makes: top.tree.merging(below.tree) { $1 }.merging(["sub": .folder]) { $1 }, leaving: before)
    }

    // MARK: - Two archives

    /// The link is there already when the folder comes. No policy decides that, so the user is asked.
    @Test(arguments: HostileFormat.allCases, [ConflictDecision.replace, .skip])
    func theLinkOfAnEarlierArchiveIsNoWayOut(format: HostileFormat, decision: ConflictDecision) async throws {
        let before = try surroundings()
        let link: Tree = ["out": .link(outside.path)]
        let first = try await copy(open(hostileArchive([.link("out", to: outside.path)], as: format)))
        try await expect(first, makes: link, leaving: before)

        let second = try await copy(
            open(
                hostileArchive([.folder("out"), .file("out/evil", [1]), .file("out/known", [2])], as: format)))
        try await waitUntil { !second.conflicts.values.isEmpty }
        let conflict = try #require(second.conflicts.values.first)
        #expect(conflict.kind == .typeMismatch)
        #expect(
            conflict.destinationLocation?.path == (try DiskFileSystem.path(destination.appending(path: "out").path)))
        #expect(try copied() == link)
        #expect(try surroundings() == before)

        try await second.queue.resolveConflict(
            ConflictResolution(jobID: second.id, itemID: conflict.itemID, decision: decision, applyToAll: false))
        try await expect(
            second,
            makes: decision == .skip ? link : ["out": .folder, "out/evil": .file([1]), "out/known": .file([2])],
            leaving: before, conflicts: 1)
    }

    // MARK: - Sizes and permissions

    @Test func anEntryCannotBeLargerThanItClaims() async throws {
        let archive = try open(forgedSizeZip)
        let bomb = try path("bomb")
        for session in [archive, archive.transferSession()] {
            #expect(try await session.entries(.root).map(\.size) == [1024])
            #expect(try await session.stat(bomb, followSymlinks: false).size == 1024)
            let source = try await session.openRead(bomb, offset: 0)
            var delivered = 0
            let error = await #expect(throws: VFSError.self) {
                while let data = try await source.read(upTo: 1 << 20) { delivered += data.count }
            }
            await source.close()
            #expect(error.map(isViolation) == true)
            #expect(delivered <= 1024)
        }

        let before = try surroundings()
        let job = try await copy(archive)
        let state = try await job.end().state
        #expect(state == .failed)
        let items = try await job.items()
        #expect(items.map(\.state) == [.failed])
        #expect(items.first?.lastError.map(isViolation) == true)
        let left = try copied()
        #expect(left["bomb"] == nil)
        for case .file(let content) in left.values { #expect(content.count <= 1024) }
        #expect(try surroundings() == before)
    }

    private func isViolation(_ error: VFSError) -> Bool {
        if case .protocolViolation = error { true } else { false }
    }

    /// Although the job asks to keep permissions: `ArchiveFS` says that it has none (`posixPermissions`), so no mode is
    /// copied at all. `copied` looks at those of the copies.
    @Test(arguments: HostileFormat.allCases)
    func noSpecialPermissionIsCopied(format: HostileFormat) async throws {
        let bytes = hostileArchive(
            [.file("tool", [1], mode: 0o6755), .folder("shared", mode: 0o3777), .file("shared/a", [2], mode: 0o4711)],
            as: format)
        #expect(try await open(bytes).stat(path("tool"), followSymlinks: false).permissions?.mode == 0o6755)
        try await check(bytes, is: ["tool": .file([1]), "shared": .folder, "shared/a": .file([2])])
    }
}
