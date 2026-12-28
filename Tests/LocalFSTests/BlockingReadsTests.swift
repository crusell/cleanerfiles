import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import LocalFS

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// Serialised, because the tests together would need more threads than Dispatch gives one process.
@Suite(.tags(.unit, .local), .scratchDirectory(in: temporaryDirectory, on: { DiskFileSystem() }), .serialized)
struct Unit_Local_BlockingReads {
    enum Call: CaseIterable, Sendable {
        case list, open, read
    }

    /// More calls block than the shared concurrency pool has threads, as they do behind a privacy prompt.
    @Test(arguments: Call.allCases, ListingMethod.allCases)
    func blockedCallsDoNotHoldUpAListing(_ call: Call, _ method: ListingMethod) async throws {
        let scratch = try #require(ScratchDirectory.current)
        let blocked = try scratch.path.appending("blocked")
        let file = try blocked.appending("file")
        let free = try scratch.path.appending("free")
        for directory in [blocked, free] {
            try await scratch.fileSystem.createDirectory(directory)
            try await scratch.fileSystem.writeFile(directory.appending("file"), Data("x".utf8))
        }

        let gate = Gate(blocking: call == .list ? blocked : file)
        let fileSystem = LocalFS(listing: method, willBlock: { gate.pass($0) })
        let count = ProcessInfo.processInfo.activeProcessorCount + 2
        var sources: [any ByteSource] = []
        if call == .read {
            for _ in 0..<count { sources.append(try await fileSystem.openRead(file, offset: 0)) }
        }
        gate.close(for: .seconds(20))
        try await withThrowingTaskGroup(of: Void.self) { group in
            defer { gate.open() }
            for index in 0..<count {
                let source = call == .read ? sources[index] : nil
                group.addTask {
                    switch call {
                    case .list: #expect(try await fileSystem.entries(blocked).count == 1)
                    case .open: await (try fileSystem.openRead(file, offset: 0)).close()
                    case .read: #expect(try await source?.read(upTo: 10) == Data("x".utf8))
                    }
                }
            }
            var arrivals = gate.arrivals.makeAsyncIterator()
            for _ in 0..<count { _ = await arrivals.next() }
            #expect(try await fileSystem.entries(free).map(\.name.display) == ["file"])
            #expect(!gate.timedOut, "The listing had to wait for the blocked calls")
            gate.open()
            try await group.waitForAll()
        }
        for source in sources { await source.close() }
        #expect(gate.ranOutsideTasks.values.allSatisfy { $0 }, "A blocking call ran on a thread of the shared pool")
    }

    /// `O_NONBLOCK` is for the opening only: a read must wait for the data of a network volume, not fail.
    @Test func readsOfAnOpenFileWait() async throws {
        let scratch = try #require(ScratchDirectory.current)
        let path = try scratch.path.appending("file")
        try await scratch.fileSystem.writeFile(path, Data("x".utf8))
        let descriptor = try openFile(path)
        defer { close(descriptor) }
        #expect(fcntl(descriptor, F_GETFL) & O_NONBLOCK == 0)
    }

    @Test(arguments: [2, UInt64(Int64.max) - 5, UInt64(Int64.max), UInt64(Int64.max) + 1, .max])
    func anOffsetPastTheEndReadsNothing(_ offset: UInt64) async throws {
        let scratch = try #require(ScratchDirectory.current)
        let path = try scratch.path.appending("file")
        try await scratch.fileSystem.writeFile(path, Data("x".utf8))
        let source = try await LocalFS().openRead(path, offset: offset)
        #expect(try await source.read(upTo: 10) == nil)
        await source.close()
    }

    @Test func openingAFIFONeverBlocks() async throws {
        let path = try #require(ScratchDirectory.current).path.appending("fifo")
        try #require(mkfifo(DiskFileSystem.filePath(path), 0o600) == 0)
        await #expect(throws: VFSError.unsupported(operation: "openRead")) {
            try await LocalFS().openRead(path, offset: 0)
        }
        #expect(try await LocalFS().stat(path, followSymlinks: false).kind == .other)
    }

    #if canImport(Darwin)
        /// `open` itself refuses a socket.
        @Test func aSocketCannotBeRead() async throws {
            let path = try #require(ScratchDirectory.current).path.appending("s")
            let socket = socket(AF_UNIX, SOCK_STREAM, 0)
            defer { close(socket) }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(DiskFileSystem.filePath(path).utf8)
            try #require(bytes.count < MemoryLayout.size(ofValue: address.sun_path))
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            try #require(result == 0)
            await #expect(throws: VFSError.unsupported(operation: "openRead")) {
                try await LocalFS().openRead(path, offset: 0)
            }
        }
    #endif

    @Test func aClosedOrDroppedSourceLeavesNoDescriptor() async throws {
        let scratch = try #require(ScratchDirectory.current)
        let path = try scratch.path.appending("file")
        try await scratch.fileSystem.writeFile(path, Data("content".utf8))

        var source: (any ByteSource)? = try await LocalFS().openRead(path, offset: 0)
        #expect(try openDescriptors(path) == 1)
        await source?.close()
        #expect(try openDescriptors(path) == 0)
        await source?.close()
        await #expect(throws: VFSError.self) { try await source?.read(upTo: 1) }

        source = try await LocalFS().openRead(path, offset: 0)
        #expect(try openDescriptors(path) == 1)
        source = nil
        // A worker thread closes it.
        let limit = ContinuousClock.now + .seconds(10)
        while try openDescriptors(path) > 0, ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try openDescriptors(path) == 0)
    }

    /// How many descriptors of this process refer to the file.
    private func openDescriptors(_ path: VFSPath) throws -> Int {
        var file = stat()
        try #require(lstat(DiskFileSystem.filePath(path), &file) == 0)
        return (0..<getdtablesize()).count { descriptor in
            var info = stat()
            return fstat(descriptor, &info) == 0 && info.st_dev == file.st_dev && info.st_ino == file.st_ino
        }
    }
}

/// Stands in for a privacy prompt: calls for one path wait on their thread until it opens.
private final class Gate: Sendable {
    private struct State {
        var isClosed = false
        var timedOut = false
    }

    let ranOutsideTasks = Recorder<Bool>()
    let arrivals: AsyncStream<Void>
    private let arrived: AsyncStream<Void>.Continuation
    private let path: VFSPath
    private let state = Mutex(State())
    private let semaphore = DispatchSemaphore(value: 0)

    init(blocking path: VFSPath) {
        self.path = path
        (arrivals, arrived) = AsyncStream.makeStream()
    }

    var timedOut: Bool { state.withLock { $0.timedOut } }

    func pass(_ path: VFSPath) {
        ranOutsideTasks.append(withUnsafeCurrentTask { $0 == nil })
        guard path == self.path, state.withLock({ $0.isClosed }) else { return }
        arrived.yield()
        semaphore.wait()
        semaphore.signal()  // the next one
    }

    /// The limit runs on a queue of its own: when all threads of the shared pool are blocked, nothing else would end
    /// the test.
    func close(for limit: DispatchTimeInterval) {
        state.withLock { $0.isClosed = true }
        DispatchQueue(label: "gate").asyncAfter(deadline: .now() + limit) { [weak self] in
            self?.state.withLock { $0.timedOut = $0.isClosed }
            self?.open()
        }
    }

    /// The arrivals end too, so that a test which waits for them goes on.
    func open() {
        let wasClosed = state.withLock { state in
            defer { state.isClosed = false }
            return state.isClosed
        }
        guard wasClosed else { return }
        semaphore.signal()
        arrived.finish()
    }
}
