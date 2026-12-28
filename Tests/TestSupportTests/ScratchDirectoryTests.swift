import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

private struct Failure: Error {}

private let shared = InMemoryFileSystem()

/// Creates a file and a directory with a file in the current scratch directory, and returns its path.
private func fill() async throws -> VFSPath {
    let scratch = try #require(ScratchDirectory.current)
    let fs = scratch.fileSystem
    #expect(try await fs.stat(scratch.path, followSymlinks: false).kind == .directory)
    try await fs.writeFile(scratch.path.appending("file"), Data("x".utf8))
    try await fs.createDirectory(scratch.path.appending("sub"))
    try await fs.writeFile(scratch.path.appending("sub").appending("file"), Data("y".utf8))
    return scratch.path
}

private func isEmpty(_ fs: InMemoryFileSystem) async throws -> Bool {
    for try await batch in fs.list(.root) where !batch.isEmpty {
        return false
    }
    return true
}

/// The one channel of an FTP or SCP session: a listing holds it until its end has been read.
private actor Channel {
    private var pending: [[Entry]]?

    func next(_ fileSystem: any FileSystem, _ directory: VFSPath) async throws -> [Entry]? {
        var batches: [[Entry]] = []
        if let pending {
            batches = pending
        } else {
            for try await batch in fileSystem.list(directory) { batches.append(batch) }
        }
        guard !batches.isEmpty else {
            pending = nil
            return nil
        }
        let batch = batches.removeFirst()
        pending = batches
        return batch
    }

    func requireFree() throws {
        if pending != nil { throw VFSError.serverBusy }
    }
}

@Suite(.tags(.unit, .vfs))
struct Unit_VFS_ScratchDirectory {
    /// Each test of the suite gets a directory of its own.
    @Suite(.scratchDirectory(on: { shared }))
    struct NormalUse {
        @Test(arguments: [1, 2])
        func hasADirectory(_: Int) async throws {
            _ = try await fill()
        }
    }

    @Test func createsAndDeletesTheDirectory() async throws {
        let fs = InMemoryFileSystem()
        let trait = ScratchDirectoryTrait(on: { fs })
        #expect(trait.isRecursive)
        let test = try #require(Test.current)
        let paths = Mutex<[VFSPath]>([])
        for _ in 0..<2 {
            try await trait.provideScope(for: test, testCase: Test.Case.current) {
                let path = try await fill()
                paths.withLock { $0.append(path) }
            }
        }
        #expect(Set(paths.withLock { $0 }).count == 2)
        #expect(try await isEmpty(fs))
        #expect(ScratchDirectory.current == nil)
    }

    @Test func createsItInTheGivenDirectory() async throws {
        let fs = InMemoryFileSystem()
        let parent = try VFSPath.root.appending("parent")
        try await fs.createDirectory(parent)
        let trait = ScratchDirectoryTrait(in: parent, on: { fs })
        try await trait.provideScope(for: #require(Test.current), testCase: Test.Case.current) {
            #expect(ScratchDirectory.current?.path.parent == parent)
        }
    }

    @Test func deletesTheDirectoryOverOneChannel() async throws {
        let fs = InMemoryFileSystem()
        let channel = Channel()
        var oneChannel = ForwardingFileSystem(fs)
        oneChannel.listOverride = { base, directory in
            AsyncThrowingStream { try await channel.next(base, directory) }
        }
        oneChannel.removeOverride = { base, path in
            try await channel.requireFree()
            try await base.remove(path)
        }
        let wrapped = oneChannel
        let trait = ScratchDirectoryTrait(on: { wrapped })
        try await trait.provideScope(for: #require(Test.current), testCase: Test.Case.current) {
            _ = try await fill()
        }
        #expect(try await isEmpty(fs))
    }

    @Test func deletesTheDirectoryWhenTheTestThrows() async throws {
        let fs = InMemoryFileSystem()
        let trait = ScratchDirectoryTrait(on: { fs })
        let test = try #require(Test.current)
        await #expect(throws: Failure.self) {
            try await trait.provideScope(for: test, testCase: Test.Case.current) {
                _ = try await fill()
                throw Failure()
            }
        }
        #expect(try await isEmpty(fs))
    }

    @Test func deletesTheDirectoryWhenTheTestIsCancelled() async throws {
        let fs = InMemoryFileSystem()
        let trait = ScratchDirectoryTrait(on: { fs })
        let test = try #require(Test.current)
        let task = Task {
            try await trait.provideScope(for: test, testCase: nil) {
                _ = try await fill()
                withUnsafeCurrentTask { $0?.cancel() }
                try Task.checkCancellation()
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try await isEmpty(fs))
    }
}
