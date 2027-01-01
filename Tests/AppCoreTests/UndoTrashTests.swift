import EngineClient
import EngineProtocol
import Foundation
import LocalFS
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import AppCore

private struct Disk: SessionProvider {
    func status(of fileSystem: FileSystemID) -> SessionStatus {
        SessionStatus(
            isConnected: true, transferSlots: nil, canResumeRead: true, canResumeWrite: true, canRemoveMany: false)
    }

    func browseSession(_ fileSystem: FileSystemID) async throws -> any FileSystem { LocalFS() }

    func openTransferSession(_ fileSystem: FileSystemID) async throws -> TransferSession {
        TransferSession(fileSystem: LocalFS()) {}
    }
}

/// A window with the queue of the engine, without the process. Every item is on a test image, so it goes to the Trash of
/// that volume and never to the user's. One after the other: when two items are the first in the Trash of a new volume at
/// the same time, macOS can say of one that there is no Trash.
@Suite(.serialized, .tags(.localDisk, .local), .timeLimit(.minutes(2)), DiskImageTrait([.apfs]))
@MainActor
struct LocalDisk_Transfer_UndoTrash {
    private let disk = DiskFileSystem()

    private func withWindow(_ body: (WindowModel, TransferQueueModel) async throws -> Void) async throws {
        let journal = FileManager.default.temporaryDirectory.appending(path: "undo-trash-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: journal) }
        let (changes, continuation) = AsyncStream.makeStream(of: Job.self)
        let queue = try await TransferQueue.open(
            directory: journal, engineBuild: "1", systemBootedAt: .distantPast, sessions: Disk(),
            settings: EngineSettings(), clock: .system, performer: DataPath(),
            onJobChange: { continuation.yield($0) })
        let transfers = TransferQueueModel(
            engine: JobEngine(
                send: { request in
                    switch request {
                    case .submit(let spec): .jobID(try await queue.submit(spec))
                    case .listJobs: .jobs(try await queue.jobs())
                    case .jobItems(let id, let page): .jobItems(try await queue.items(of: id, page: page))
                    default: .done
                    }
                }, status: { JobEngineDouble.running }, renewSession: {}, allowRelaunch: {}))
        let root = Location(fileSystem: .local, path: .root)
        let window = WindowModel(
            first: PaneModel(tab: TabModel(location: root)), second: PaneModel(tab: TabModel(location: root)),
            transfers: transfers)
        let follower = Task { for await _ in changes { await transfers.load() } }
        defer { follower.cancel() }
        try await body(window, transfers)
    }

    /// A new folder on the image with files, which are then moved to the Trash by a job. Returns the first.
    private func trashFile(
        _ names: [String] = ["file"], in window: WindowModel, _ transfers: TransferQueueModel
    ) async throws -> VFSPath {
        let mountPoint = try #require(DiskImages.current?.mountPoints[.apfs])
        let folder = try DiskFileSystem.path(mountPoint).appending(UUID().uuidString)
        try await disk.createDirectory(folder)
        let files = try names.map { try folder.appending($0) }
        for file in files {
            try await disk.writeFile(file, Data("content".utf8))
            try requireOnTestImage(file)
        }
        _ = try await transfers.submit(
            JobSpec(operation: .trash(targets: files.map { Location(fileSystem: .local, path: $0) })),
            from: window.id)
        try await until { window.undo.undo?.count == files.count }
        for file in files { #expect(content(of: file) == nil) }
        return files[0]
    }

    private func content(of path: VFSPath) -> String? {
        FileManager.default.contents(atPath: DiskFileSystem.filePath(path)).map { String(decoding: $0, as: UTF8.self) }
    }

    @Test func theFileIsBackWithItsContentAndCanGoAgain() async throws {
        try await withWindow { window, transfers in
            let file = try await trashFile(in: window, transfers)
            #expect(window.state(of: .undo) == .enabled)
            window.perform(.undo)
            try await until { window.undo.redo == UndoOffer(kind: .trash, count: 1) }
            #expect(content(of: file) == "content")
            #expect(window.undo.undo == nil)

            window.perform(.redo)
            try await until { window.undo.undo == UndoOffer(kind: .trash, count: 1) }
            #expect(content(of: file) == nil)
            window.perform(.undo)
            try await until { window.undo.redo == UndoOffer(kind: .trash, count: 1) }
            #expect(content(of: file) == "content")
        }
    }

    @Test func withoutItsFolderUndoIsDisabledWithAReason() async throws {
        try await withWindow { window, transfers in
            let file = try await trashFile(in: window, transfers)
            let folder = try #require(file.parent)
            #expect(rmdir(DiskFileSystem.filePath(folder)) == 0)
            window.undo.checkObstacles()
            try await until { window.state(of: .undo) == .disabled(.cannotUndo(.folderIsMissing)) }
            try await disk.createDirectory(folder)
            window.undo.checkObstacles()
            try await until { window.state(of: .undo) == .enabled }
        }
    }

    /// Where the items of the last job are in the Trash of the image.
    private func placesInTrash(_ transfers: TransferQueueModel) async throws -> [VFSPath] {
        let job = try #require(transfers.order.last)
        let places = try await transfers.allItems(of: job).compactMap(\.resultPath)
        for place in places { try requireOnTestImage(place) }
        return places
    }

    /// As after Empty Trash. The step before it can still be undone.
    @Test func aStepWhoseItemsAreGoneMakesWayForTheOneBefore() async throws {
        try await withWindow { window, transfers in
            let first = try await trashFile(in: window, transfers)
            let offer = try #require(window.undo.undo)
            let second = try await trashFile(["one", "two"], in: window, transfers)
            for place in try await placesInTrash(transfers) { #expect(unlink(DiskFileSystem.filePath(place)) == 0) }
            window.undo.checkObstacles()
            try await until { window.undo.undo == offer }
            window.perform(.undo)
            try await until { window.undo.redo != nil }
            #expect(content(of: first) == "content" && content(of: second) == nil)
            #expect(window.undo.undo == nil)
        }
    }

    /// The Trash was emptied, and then another file got the same name in it.
    @Test func anotherFileInThePlaceOfTheItemStaysThere() async throws {
        try await withWindow { window, transfers in
            let file = try await trashFile(in: window, transfers)
            let place = try #require(try await placesInTrash(transfers).first)
            #expect(unlink(DiskFileSystem.filePath(place)) == 0)
            try await disk.writeFile(place, Data("another".utf8))
            window.perform(.undo)
            try await until { !window.undo.isUnderWay && transfers.count(.active) == 0 }
            try await until { window.undo.undo == nil }
            #expect(content(of: file) == nil && content(of: place) == "another")
            #expect(window.undo.redo == nil && transfers.order.count == 1)
        }
    }
}
