import Foundation
import TestSupport
import Testing
import VFS

@testable import SFTPBackend

/// `openRead` and `SFTPFileSource`. The server states a READ length of 1000 bytes unless a test says otherwise.
extension Unit_SFTP_FileIO {
    // MARK: The bytes

    @Test(arguments: [0, 1, 1000, 1001, 12_345], [1, 999, 1000, 4096])
    func sourceDeliversEveryByteFromTheOffset(size: Int, count: Int) async throws {
        let file = try await RemoteFile(size: size)
        for offset in Set([0, size / 2, size, size + 1, size + 5000]) {
            let source = try await file.session.openRead(filePath, offset: UInt64(offset))
            #expect(try await readAll(source, upTo: count) == file.content.dropFirst(offset))
            for _ in 1...2 { #expect(try await source.read(upTo: count) == nil) }
            await source.close()
        }
        try await file.expectAllClosed()
        #expect(file.reads.allSatisfy { $0.length <= 1000 })
    }

    @Test func sourceAsksForExactlyWhatIsLeftAndThenProbesOnce() async throws {
        let file = try await RemoteFile(size: 2500)
        file.server.override = { if case .read = $0 { .hold } else { nil } }
        let source = try await file.session.openRead(filePath, offset: 0)
        try await waitUntil { file.server.held.count == 4 }
        try await file.settle()
        #expect(
            file.reads == [
                Read(0, 1000), Read(1000, 1000), Read(2000, 500), Read(2500, 1000),
            ])
        file.server.release(in: 0..<4)
        #expect(try await readAll(source, upTo: 1000) == file.content)
        #expect(file.reads.count == 4)
        await source.close()
        try await file.expectAllClosed()
    }

    /// A server answers in the order of the requests. On a slow link a chunk that is asked for late would hold up all
    /// that came before it, and after a break that would be fetched again.
    @Test func sourceAsksForTheChunksInTheOrderOfTheFile() async throws {
        for _ in 0..<50 {
            let file = try await RemoteFile(size: 40_500)
            let source = try await file.session.openRead(filePath, offset: 0)
            _ = try await readAll(source, upTo: 1000)
            await source.close()
            let offsets = file.reads.map(\.offset)
            try #require(offsets == offsets.sorted())
        }
    }

    @Test func sourceAtAnOffsetThatNoFileHasIsAtItsEnd() async throws {
        let file = try await RemoteFile(size: 10)
        let source = try await file.session.openRead(filePath, offset: .max)
        #expect(try await source.read(upTo: 10) == nil)
        await source.close()
        try await file.expectAllClosed()
        #expect(file.reads == [])
    }

    enum Order: CaseIterable, Sendable {
        case reversed, shuffled

        func places(_ count: Int) -> [Int] {
            switch self {
            case .reversed: (0..<count).reversed()
            // 17 and the 42 of the test have no common factor, so every place comes once.
            case .shuffled: (0..<count).map { $0 * 17 % count }
            }
        }
    }

    @Test(arguments: Order.allCases)
    func sourceDeliversInOrderWhateverTheOrderOfTheReplies(_ order: Order) async throws {
        let file = try await RemoteFile(size: 40_500)
        file.server.override = { if case .read = $0 { .hold } else { nil } }
        let source = try await file.session.openRead(filePath, offset: 0)
        // 41 chunks and the probe at the end.
        try await waitUntil { file.server.held.count == 42 }
        let offsets = file.server.held.compactMap { Read($0)?.offset }
        let places = order.places(42).map { place in offsets.firstIndex(of: offsets.sorted()[place])! }
        #expect(Set(places).count == 42)
        file.server.release(in: places)
        #expect(try await readAll(source, upTo: 1000) == file.content)
        await source.close()
        try await file.expectAllClosed()
    }

    @Test func sourceDeliversAChunkWhileLaterOnesAreMissing() async throws {
        let file = try await RemoteFile(size: 3000)
        file.server.override = { if case .read(_, _, let offset, _) = $0, offset > 0 { .hold } else { nil } }
        let source = try await file.session.openRead(filePath, offset: 0)
        let first = try await Task { try await source.read(upTo: 5000) }.valueInTime
        #expect(first == file.content.prefix(1000))
        // What is given out does not start at another index, whatever part of a chunk it is.
        #expect(first?.startIndex == 0)
        await source.close()
        file.server.release(in: file.server.held.indices)
        try await file.expectAllClosed()
    }

    @Test func sourceKeepsTheRestOfAChunkForTheNextRead() async throws {
        let file = try await RemoteFile(size: 1500)
        let source = try await file.session.openRead(filePath, offset: 0)
        var parts: [Data] = []
        while let part = try await source.read(upTo: 400) { parts.append(part) }
        #expect(parts.map(\.count) == [400, 400, 200, 400, 100])
        #expect(parts.allSatisfy { $0.startIndex == 0 })
        #expect(parts.reduce(Data(), +) == file.content)
        await source.close()
        try await file.expectAllClosed()
    }

    // MARK: Short reads and changed files

    @Test func sourceAsksForTheRemainderOfAShortRead() async throws {
        let file = try await RemoteFile(size: 2000)
        file.answerReads { [content = file.content] id, read in
            let end = min(read.offset + min(read.length, 300), content.count)
            return read.offset < end ? .data(id: id, data: Data(content[read.offset..<end])) : endOfFile(id)
        }
        let source = try await file.session.openRead(filePath, offset: 0, window: 1)
        #expect(try await readAll(source, upTo: 1000) == file.content)
        #expect(
            file.reads == [
                Read(0, 1000), Read(300, 700), Read(600, 400), Read(900, 100),
                Read(1000, 1000), Read(1300, 700), Read(1600, 400), Read(1900, 100),
                Read(2000, 1000),
            ])
        await source.close()
        try await file.expectAllClosed()
    }

    /// FSTAT says `stated`, and the file has 3700 bytes: it has grown, it has shrunk, or the server does not know.
    @Test(arguments: [nil, 0, 500, 1000, 3700, 9000, 100_000] as [UInt64?])
    func sourceReadsAFileOfAnotherSizeToItsRealEnd(stated: UInt64?) async throws {
        let file = try await RemoteFile(size: 3700)
        file.answerFstat(SFTPAttributes(size: stated))
        for offset in [0, 700, 3700] {
            let source = try await file.session.openRead(filePath, offset: UInt64(offset))
            #expect(try await readAll(source, upTo: 1000) == file.content.dropFirst(offset))
            for _ in 1...2 { #expect(try await source.read(upTo: 1000) == nil) }
            await source.close()
        }
        try await file.expectAllClosed()
    }

    @Test func sourceProbesBeyondTheSizeWithOneRequestAtATime() async throws {
        let file = try await RemoteFile(size: 3700)
        file.answerFstat(SFTPAttributes(size: 0))
        let source = try await file.session.openRead(filePath, offset: 0)
        try await waitUntil { file.reads.count == 1 }
        try await file.settle()
        #expect(file.reads == [Read(0, 1000)])
        #expect(try await readAll(source, upTo: 1000) == file.content)
        #expect(file.reads == [Read(0, 1000), Read(1000, 1000), Read(2000, 1000), Read(3000, 1000), Read(3700, 300)])
        await source.close()
        try await file.expectAllClosed()
    }

    // MARK: The bound

    struct Bound: Sendable {
        let readLength: Int
        var window = SFTPPipeline.maximumRequests
        /// How many READs the source may have sent before anybody reads.
        let chunks: Int
    }

    /// The server answers at once, so the pipeline has nothing outstanding and would let any number of READs through.
    @Test(arguments: [
        Bound(readLength: 256 << 10, chunks: 32),
        // Of OpenSSH.
        Bound(readLength: 261_120, chunks: 32),
        Bound(readLength: 1000, chunks: 64),
        Bound(readLength: 1000, window: 5, chunks: 5),
        Bound(readLength: 1000, window: 1, chunks: 1),
        Bound(readLength: 256 << 10, window: 1, chunks: 1),
    ])
    func sourceKeepsNoMoreThanItsBoundWhenNobodyReads(_ bound: Bound) async throws {
        let file = try await RemoteFile(
            size: bound.readLength * (bound.chunks + 10), readLength: bound.readLength)
        let source = try await file.session.openRead(filePath, offset: 0, window: bound.window)
        try await waitUntil { file.reads.count >= bound.chunks }
        try await file.settle()
        #expect(file.reads.count == bound.chunks)
        #expect(file.reads.map(\.length).reduce(0, +) <= 8 << 20)
        #expect(file.reads.allSatisfy { $0.length <= bound.readLength })

        // A part of a chunk makes no room, and the rest of it does.
        for (count, expected) in [(1, 0), (bound.readLength, 1), (bound.readLength, 2)] {
            #expect(try await source.read(upTo: count) != nil)
            try await waitUntil { file.reads.count >= bound.chunks + expected }
            try await file.settle()
            #expect(file.reads.count == bound.chunks + expected)
        }
        await source.close()
        try await file.expectAllClosed()
    }

    // MARK: Failures

    enum BadData: CaseIterable, Sendable {
        case empty, tooMuch, statusOK, handle, attributes

        func reply(_ id: UInt32, _ read: Read) -> SFTPReply {
            switch self {
            case .empty: .data(id: id, data: Data())
            case .tooMuch: .data(id: id, data: Data(count: read.length + 1))
            case .statusOK: .status(id: id, code: .ok, text: nil)
            case .handle: .handle(id: id, handle: [1])
            case .attributes: .attributes(id: id, attributes: SFTPAttributes())
            }
        }
    }

    @Test(arguments: BadData.allCases)
    func sourceEndsTheSessionForAReplyThatIsNoData(_ bad: BadData) async throws {
        let file = try await RemoteFile(size: 500)
        file.answerReads { bad.reply($0, $1) }
        let source = try await file.session.openRead(filePath, offset: 0, window: 1)
        for _ in 1...2 {
            let error = await #expect(throws: VFSError.self) { try await source.read(upTo: 1000) }
            #expect(isProtocolViolation(error))
        }
        try await file.channel.waitForEnd()
        await source.close()
        let error = await #expect(throws: VFSError.self) { try await file.roundTrip() }
        #expect(isProtocolViolation(error))
    }

    @Test func sourceSurfacesARefusedReadAfterTheBytesBeforeIt() async throws {
        let file = try await RemoteFile(size: 5000)
        // 300 bytes of the third chunk come, and then the server refuses the rest of it.
        file.answerReads { [content = file.content] id, read in
            switch read.offset {
            case 2000: .data(id: id, data: Data(content[2000..<2300]))
            case 2300: .status(id: id, code: .permissionDenied, text: nil)
            default: nil
            }
        }
        let source = try await file.session.openRead(filePath, offset: 0)
        var data = Data()
        await expect(.permissionDenied(filePath)) {
            while let part = try await source.read(upTo: 1000) { data.append(part) }
        }
        #expect(data == file.content.prefix(2300))
        for _ in 1...2 { await expect(.permissionDenied(filePath)) { try await source.read(upTo: 1000) } }
        await source.close()
        try await file.expectAllClosed()
    }

    @Test func sourceFailsWhenTheConnectionIsLost() async throws {
        let file = try await RemoteFile(size: 5000)
        file.server.override = { if case .read = $0 { .hold } else { nil } }
        let source = try await file.session.openRead(filePath, offset: 0)
        let task = Task { try await source.read(upTo: 1000) }
        try await waitUntil { file.server.held.count == 6 }
        file.channel.end()
        await expect(.connectionLost) { try await task.valueInTime }
        await expect(.connectionLost) { try await source.read(upTo: 1000) }
        await source.close()
    }

    // MARK: Cancelling and closing

    @Test func sourceGivesACancelledReadItsAnswerAtOnce() async throws {
        let file = try await RemoteFile(size: 100_000)
        file.server.override = { if case .read = $0 { .hold } else { nil } }
        let source = try await file.session.openRead(filePath, offset: 0)
        let task = Task { try await source.read(upTo: 1000) }
        try await waitUntil { file.server.held.count == 64 }
        // So that the read waits by now; the answer is the same if it does not. The window is full, so no round trip.
        try await Task.sleep(for: .milliseconds(20))
        task.cancel()
        await expect(.cancelled) { try await task.valueInTime }
        await expect(.cancelled) { try await source.read(upTo: 1000) }
        await source.close()
        // The session takes no new request, CLOSE included, while it has 64 replies to discard.
        file.server.release(in: 0..<64)
        try await file.expectAllClosed()
    }

    @Test func sourceGivesNothingToATaskThatIsCancelledAlready() async throws {
        let file = try await RemoteFile(size: 1000)
        let source = try await file.session.openRead(filePath, offset: 0)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await source.read(upTo: 1000)
        }
        await expect(.cancelled) { try await task.valueInTime }
        await source.close()
        try await file.expectAllClosed()
    }

    enum Release: CaseIterable, Sendable {
        case close, closeTwice, closeAtTheSameTime, closeInACancelledTask, closeDuringARead, closeAtTheEnd
    }

    @Test(arguments: Release.allCases, [true, false])
    func sourceSendsExactlyOneClose(_ release: Release, answersReads: Bool) async throws {
        let file = try await RemoteFile(size: 5000)
        if !answersReads, release != .closeAtTheEnd {
            file.server.override = { if case .read = $0 { .hold } else { nil } }
        }
        let source = try await file.session.openRead(filePath, offset: 0)
        switch release {
        case .close: await source.close()
        case .closeTwice: for _ in 1...2 { await source.close() }
        case .closeAtTheSameTime:
            await withTaskGroup { group in for _ in 1...10 { group.addTask { await source.close() } } }
        case .closeInACancelledTask:
            await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                await source.close()
            }.value
        case .closeDuringARead:
            let task = Task { try await source.read(upTo: 1000) }
            if !answersReads { try await file.settle() }
            await source.close()
            // With an answer from the server the read may have been faster.
            if !answersReads { await expect(.cancelled) { try await task.valueInTime } }
            _ = await task.result
        case .closeAtTheEnd:
            #expect(try await readAll(source, upTo: 1000) == file.content)
            await source.close()
        }
        await expect(.cancelled) { try await source.read(upTo: 1000) }
        try await file.expectAllClosed()
    }

    @Test(arguments: [true, false])
    func sourceThatIsReleasedWithoutCloseSendsOneToo(answersReads: Bool) async throws {
        let file = try await RemoteFile(size: 5000)
        if !answersReads { file.server.override = { if case .read = $0 { .hold } else { nil } } }
        var source: SFTPFileSource? = try await file.session.openRead(filePath, offset: 0)
        if answersReads { #expect(try await source?.read(upTo: 1000) != nil) }
        source = nil
        try await file.expectAllClosed()
    }

    @Test func sourceIsClosedWithoutWaitingForTheReply() async throws {
        let clock = ManualClock()
        let file = try await RemoteFile(size: 5000, clock: clock)
        file.server.override = { if case .close = $0 { .drop } else { nil } }
        let source = try await file.session.openRead(filePath, offset: 0)
        try await Task { await source.close() }.valueInTime
        try await waitUntil { file.closes == 1 }
        await source.close()
        // The clock has not moved, and the session lives.
        try await file.settle()
        #expect(clock.now.offset == .zero)
        #expect(file.closes == 1)
        #expect(!file.channel.hasEnded)
    }

    // MARK: Opening

    @Test func sourceOfAMissingFileIsNotFound() async throws {
        let file = try await RemoteFile(size: 1)
        let missing = try VFSPath.root.appending("missing")
        await expect(.notFound(missing)) { try await file.session.openRead(missing, offset: 0) }
        try await file.settle()
        #expect(file.server.openHandles == 0)
        #expect(file.closes == 0)
    }

    @Test func sourceOfADirectoryIsRefused() async throws {
        let file = try await RemoteFile(size: 1)
        file.answerFstat(SFTPAttributes(size: 4096, permissions: 0o040755))
        await expect(.isADirectory(filePath)) { try await file.session.openRead(filePath, offset: 0) }
        try await file.expectAllClosed()
        #expect(file.reads == [])
    }

    @Test func sourceIsClosedWhenItsAttributesAreRefused() async throws {
        let file = try await RemoteFile(size: 1)
        file.server.override = { request in
            guard case .fstat(let id, _) = request else { return nil }
            return .reply(.status(id: id, code: .permissionDenied, text: nil))
        }
        await expect(.permissionDenied(filePath)) { try await file.session.openRead(filePath, offset: 0) }
        try await file.expectAllClosed()
    }

    @Test func sourceIsClosedWhenOpeningIsCancelledAfterOpen() async throws {
        let file = try await RemoteFile(size: 1)
        file.server.override = { if case .fstat = $0 { .hold } else { nil } }
        let task = Task { try await file.session.openRead(filePath, offset: 0) }
        try await waitUntil { file.server.held.count == 1 }
        task.cancel()
        await expect(.cancelled) { try await task.valueInTime }
        file.server.release(0)
        try await file.expectAllClosed()
        #expect(file.reads == [])
    }
}

// MARK: - Helpers

private let filePath = try! VFSPath.root.appending("file")

private func endOfFile(_ id: UInt32) -> SFTPReply { .status(id: id, code: .endOfFile, text: nil) }

/// Until nil. Checks what every read gives.
private func readAll(_ source: SFTPFileSource, upTo count: Int) async throws -> Data {
    try await Task {
        var data = Data()
        while let part = try await source.read(upTo: count) {
            #expect((1...count).contains(part.count))
            data.append(part)
        }
        return data
    }.valueInTime
}

extension Unit_SFTP_FileIO {
    /// The offset and the length of a READ.
    struct Read: Equatable, Sendable {
        let offset: Int
        let length: Int

        init(_ offset: Int, _ length: Int) {
            self.offset = offset
            self.length = length
        }

        init?(_ request: SFTPRequest) {
            guard case .read(_, _, let offset, let length) = request else { return nil }
            self.init(Int(offset), Int(length))
        }
    }
}

/// A server with one file, and a session on it.
private struct RemoteFile: Sendable {
    let server = ScriptedFileServer()
    let content: Data
    let session: SFTPSession
    let channel: ScriptedChannel

    init(size: Int, readLength: Int = 1000, clock: ManualClock = ManualClock()) async throws {
        // Differs from one chunk to the next, so that a chunk in the wrong place is seen.
        content = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 ^ $0 >> 8 ^ $0 >> 16) })
        server.put(filePath.sftpBytes, content)
        (session, channel) = try await server.session(readLength: readLength, clock: clock)
    }

    /// Every READ so far.
    var reads: [Unit_SFTP_FileIO.Read] { channel.requests.compactMap(Unit_SFTP_FileIO.Read.init) }
    var closes: Int { channel.requests.count { if case .close = $0 { true } else { false } } }

    /// Instead of the file, unless it returns nil.
    func answerReads(_ answer: @escaping @Sendable (UInt32, Unit_SFTP_FileIO.Read) -> SFTPReply?) {
        server.override = { request in
            guard let id = request.id, let read = Unit_SFTP_FileIO.Read(request) else { return nil }
            return answer(id, read).map { .reply($0) }
        }
    }

    func answerFstat(_ attributes: SFTPAttributes) {
        server.override = { request in
            guard case .fstat(let id, _) = request else { return nil }
            return .reply(.attributes(id: id, attributes: attributes))
        }
    }

    func roundTrip() async throws {
        _ = try await session.pipeline.request { .lstat(id: $0, path: []) }
    }

    /// Gives everything that is under way the time to arrive, to show that nothing more is sent. The session must answer.
    func settle() async throws {
        try await Task {
            for _ in 1...10 {
                try await roundTrip()
                try await Task.sleep(for: .milliseconds(2))
            }
        }.valueInTime
    }

    /// One CLOSE for each OPEN, no handle left, and the session answers.
    func expectAllClosed(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let opens = channel.requests.count { if case .open = $0 { true } else { false } }
        try await waitUntil { closes >= opens }
        try await settle()
        #expect(closes == opens, sourceLocation: sourceLocation)
        #expect(server.openHandles == 0, sourceLocation: sourceLocation)
        #expect(server.violations == [], sourceLocation: sourceLocation)
        #expect(!channel.hasEnded, sourceLocation: sourceLocation)
    }
}
