import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import SFTPBackend

extension Unit_SFTP_FileIO {
    // MARK: Opening

    @Test(
        arguments: [
            (.create, nil, [.write, .create, .exclusive], nil),
            (.create, 0o640, [.write, .create, .exclusive], 0o600),
            (.truncate, nil, [.write, .create, .truncate], nil),
            (.truncate, 0o640, [.write, .create, .truncate], 0o600),
            (.resume(at: 3), nil, .write, nil),
            (.resume(at: 3), 0o640, .write, nil),
        ] as [(WriteOptions.Mode, UInt16?, SFTPOpenFlags, UInt32?)])
    func sinkOpensWithTheFlagsAndAttributesOfItsMode(
        mode: WriteOptions.Mode, permissions: UInt16?, flags: SFTPOpenFlags, opened: UInt32?
    ) async throws {
        let setup = try await Setup()
        if mode != .create { setup.server.put(target.sftpBytes, Data("old".utf8)) }
        let sink = try await setup.open(WriteOptions(mode: mode, permissions: permissions))
        let requests = setup.requests
        #expect(
            requests.first
                == .open(
                    id: requests[0].id!, path: target.sftpBytes, flags: flags,
                    attributes: SFTPAttributes(permissions: opened)))
        if case .resume = mode { #expect(setup.kinds == ["OPEN", "FSTAT"]) } else { #expect(setup.kinds == ["OPEN"]) }
        #expect(setup.content == (mode == .resume(at: 3) ? Data("old".utf8) : Data()))
        try await sink.abortInTime()
        try await setup.expectClosed()
    }

    @Test func sinkThatCreatesRefusesAFileThatExists() async throws {
        let setup = try await Setup()
        setup.server.put(target.sftpBytes, Data("old".utf8))
        await #expect(throws: VFSError.self) { _ = try await setup.open(WriteOptions(mode: .create)) }
        #expect(setup.content == Data("old".utf8))
        #expect(setup.server.openHandles == 0)
    }

    @Test func sinkResumesAtTheLength() async throws {
        let setup = try await Setup()
        let data = pattern(23)
        setup.server.put(target.sftpBytes, data.prefix(9))
        let sink = try await setup.open(WriteOptions(mode: .resume(at: 9)))
        try await sink.write(data.dropFirst(9))
        try await sink.finish()
        #expect(setup.content == data)
        #expect(setup.writes.map(\.offset) == [9, 13, 17, 21])
        try await setup.expectClosed()
    }

    @Test(arguments: [0, 8, 10, UInt64.max])
    func sinkRefusesToResumeAtAnotherLength(_ offset: UInt64) async throws {
        let setup = try await Setup()
        setup.server.put(target.sftpBytes, pattern(9))
        await expect(.unsupported(operation: "resume")) {
            try await setup.open(WriteOptions(mode: .resume(at: offset)))
        }
        #expect(setup.content == pattern(9))
        try await setup.expectClosed()
        #expect(setup.kinds == ["OPEN", "FSTAT", "CLOSE"])
    }

    @Test func sinkRefusesToResumeWithoutALengthOrAfterAFailedFstat() async throws {
        let setup = try await Setup()
        setup.server.put(target.sftpBytes, pattern(9))
        setup.server.override = { request in
            guard case .fstat(let id, _) = request else { return nil }
            return .reply(.attributes(id: id, attributes: SFTPAttributes()))
        }
        await expect(.unsupported(operation: "resume")) {
            try await setup.open(WriteOptions(mode: .resume(at: 9)))
        }
        setup.refuse(.permissionDenied) { if case .fstat = $0 { true } else { false } }
        await expect(.permissionDenied(target)) { try await setup.open(WriteOptions(mode: .resume(at: 9))) }
        try await waitUntil { setup.server.openHandles == 0 }
        #expect(setup.closes == 2)
        #expect(setup.content == pattern(9))
        #expect(setup.server.violations == [])
    }

    /// The mode that was asked for can be on the partial file already.
    @Test func sinkRefusesToResumeAFileThatIsReadOnly() async throws {
        let setup = try await Setup()
        setup.server.put(target.sftpBytes, pattern(9), permissions: 0o444)
        setup.refuse(.permissionDenied) { if case .open = $0 { true } else { false } }
        await expect(.unsupported(operation: "resume")) {
            try await setup.open(WriteOptions(mode: .resume(at: 9)))
        }
        #expect(setup.content == pattern(9))
    }

    /// Whoever opens takes `cancelled` for "there is no file" and forgets the name.
    @Test func sinkWhoseCreationIsCancelledLeavesNoFile() async throws {
        let setup = try await Setup()
        setup.server.override = { if case .open = $0 { .hold } else { nil } }
        let opening = Task { try await setup.open() }
        try await waitUntil { setup.server.held.count == 1 }
        opening.cancel()
        await expect(.cancelled) { try await opening.valueInTime }
        #expect(setup.content == Data())
        setup.server.release(0)
        try await waitUntil { setup.content == nil }
        try await setup.expectClosed()
        #expect(setup.kinds == ["OPEN", "CLOSE", "REMOVE"])
    }

    /// The file is that of somebody else.
    @Test func sinkWhoseCreationIsCancelledAndRefusedRemovesNothing() async throws {
        let setup = try await Setup()
        setup.server.put(target.sftpBytes, pattern(9))
        setup.server.override = { if case .open = $0 { .hold } else { nil } }
        let opening = Task { try await setup.open() }
        try await waitUntil { setup.server.held.count == 1 }
        opening.cancel()
        await expect(.cancelled) { try await opening.valueInTime }
        setup.server.release(0)
        try await waitUntil { await setup.session.pipeline.load.outstanding == 0 }
        try await Task.sleep(for: .milliseconds(20))
        #expect(setup.content == pattern(9))
        #expect(setup.kinds == ["OPEN"])
    }

    @Test func sinkWhoseCreationIsCancelledBeforeItIsSentSendsNothing() async throws {
        let setup = try await Setup()
        setup.channel.blockWrites()
        let other = Task { try await setup.session.pipeline.request { .lstat(id: $0, path: []) } }
        try await setup.channel.waitForBlockedWrite()
        let opening = Task { try await setup.open() }
        try await waitUntil { await setup.session.pipeline.load.outstanding == 2 }
        opening.cancel()
        await expect(.cancelled) { try await opening.valueInTime }
        try await waitUntil { await setup.session.pipeline.load.outstanding == 1 }
        setup.channel.unblockWrites()
        _ = try await other.valueInTime
        #expect(setup.kinds == ["another"])
        #expect(setup.content == nil)
    }

    @Test func sinkClosesTheHandleWhenOpeningIsCancelled() async throws {
        let setup = try await Setup()
        setup.server.put(target.sftpBytes, pattern(9))
        setup.server.override = { if case .fstat = $0 { .hold } else { nil } }
        let opening = Task { try await setup.open(WriteOptions(mode: .resume(at: 9))) }
        try await waitUntil { setup.server.held.count == 1 }
        opening.cancel()
        await expect(.cancelled) { try await opening.valueInTime }
        try await setup.expectClosed()
    }

    /// WriteOptions.modified is applied "when the backend can", so the upload does not fail for it.
    @Test(arguments: [-1, Int64(UInt32.max) + 1])
    func sinkLeavesOutATimeThatTheProtocolCannotHold(_ seconds: Int64) async throws {
        let setup = try await Setup()
        let sink = try await setup.open(WriteOptions(mode: .create, modified: time(seconds), permissions: 0o640))
        try await sink.write(pattern(4))
        try await sink.finish()
        let sent = setup.requests.compactMap {
            if case .fsetstat(_, _, let attributes) = $0 { attributes } else { nil }
        }
        #expect(sent == [SFTPAttributes(permissions: 0o640)])
        #expect(setup.content == pattern(4))
    }

    // MARK: Writing

    @Test(arguments: [0, 1, 4, 5, 23])
    func sinkWritesInPiecesInTheirOrder(_ count: Int) async throws {
        let setup = try await Setup()
        let data = pattern(count)
        let sink = try await setup.open()
        // Not aligned to the pieces.
        try await sink.write(data.prefix(6))
        try await sink.write(data.dropFirst(6))
        try await sink.finish()
        #expect(setup.content == data)
        let writes = setup.writes
        #expect(writes.allSatisfy { 1...4 ~= $0.count })
        #expect(zip(writes, writes.dropFirst()).allSatisfy { $0.offset + UInt64($0.count) == $1.offset })
        #expect(writes.reduce(0) { $0 + $1.count } == count)
        try await setup.expectClosed()
    }

    /// Otherwise the whole file would wait in the pipeline, which has no bound.
    @Test(
        arguments: [
            (256 << 10, 10 << 20, SFTPPipeline.maximumRequests, 32),
            (16, 16 * 100, SFTPPipeline.maximumRequests, 64),
            (4, 40, 1, 1),
        ])
    func sinkStartsNoMoreThanItsWindow(writeLength: Int, count: Int, window: Int, expected: Int) async throws {
        let setup = try await Setup(writeLength: writeLength)
        setup.server.override = { if case .write = $0 { .hold } else { nil } }
        let sink = try await setup.open(window: window)
        let hasReturned = Mutex(false)
        let data = pattern(count)
        let writing = Task {
            try await sink.write(data)
            hasReturned.withLock { $0 = true }
        }
        try await waitUntil { setup.writeCount >= expected }
        for started in expected...expected + 3 {
            try await waitUntil { setup.writeCount >= started }
            // Time for more to follow, which would be wrong.
            try await Task.sleep(for: .milliseconds(20))
            #expect(setup.writeCount == started)
            #expect(await setup.session.pipeline.load.waiting == 0)
            #expect(!hasReturned.withLock { $0 })
            setup.server.release(0)
        }
        #expect(setup.channel.peakPayload <= 8 << 20)
        #expect(setup.channel.peakRequests <= 64)
        setup.server.override = nil
        try await waitUntil {
            setup.releaseAll()
            return hasReturned.withLock { $0 }
        }
        try await writing.valueInTime
        try await setup.whileReleasing { try await sink.finish() }
        #expect(setup.content == data)
        try await setup.expectClosed()
    }

    // MARK: Refused writes

    enum Finder: CaseIterable, Sendable { case write, finish, abort }

    @Test(arguments: Finder.allCases, [[2], [2, 4], [7]])
    func sinkLeavesAPrefixAfterARefusal(finder: Finder, refused: [Int]) async throws {
        for isInOrder in [true, false] {
            let setup = try await Setup()
            let data = pattern(31)
            setup.server.override = { request in
                guard case .write(let id, _, let offset, _) = request else { return nil }
                if refused.contains(Int(offset) / 4) { return .reply(.status(id: id, code: .failure, text: nil)) }
                return isInOrder ? nil : .hold
            }
            let sink = try await setup.open(window: finder == .write ? 3 : 64)
            try await setup.whileReleasing {
                switch finder {
                case .write:
                    await expect(failure) {
                        try await sink.write(data)
                        // Fills the window again, so that a refusal of the last piece is found.
                        try await sink.write(pattern(12))
                    }
                case .finish:
                    try await sink.write(data)
                    await expect(failure) { try await sink.finish() }
                case .abort:
                    try await sink.write(data)
                    // Else the ending takes back what was not sent yet.
                    try await waitUntil { setup.writeCount == 8 }
                    try await sink.abortInTime()
                }
            }
            // Before `abort` already, for whoever sees the error.
            #expect(setup.content == data.prefix(refused[0] * 4))
            #expect(!setup.gaps.contains(target))
            if finder != .abort {
                await expect(failure) { try await sink.write(data) }
                await expect(failure) { try await sink.finish() }
                try await sink.abortInTime()
            }
            #expect(setup.content == data.prefix(refused[0] * 4))
            try await setup.expectClosed()
            #expect(setup.kinds.filter { $0 == "FSETSTAT" }.count == 1)
            #expect(setup.kinds.last == "CLOSE")
        }
    }

    @Test(arguments: [true, false])
    func sinkRemovesTheFileThatCannotBeCut(removes: Bool) async throws {
        let setup = try await Setup()
        setup.refuse { request in
            switch request {
            case .write(_, _, let offset, _): offset == 4
            case .fsetstat: true
            case .remove: !removes
            default: false
            }
        }
        let sink = try await setup.open()
        try await sink.write(pattern(12))
        await expect(failure) { try await sink.finish() }
        try await sink.abortInTime()
        #expect((setup.content == nil) == removes)
        #expect(setup.gaps.contains(target) == !removes)
        try await setup.expectClosed()
        #expect(setup.kinds.suffix(4) == ["statvfs", "FSETSTAT", "REMOVE", "CLOSE"])
    }

    @Test func sinkReportsAFullDisk() async throws {
        for isOffered in [true, false] {
            let setup = try await Setup(extensions: isOffered ? [.limits, .fsync, .statvfs] : [.limits, .fsync])
            setup.server.override = { request in
                switch request {
                case .write(let id, _, 4, _): .reply(.status(id: id, code: .failure, text: nil))
                case .extended(let id, let name, _) where name == bytes("statvfs@openssh.com"):
                    .reply(.extendedReply(id: id, body: fullDisk.body))
                default: nil
                }
            }
            let sink = try await setup.open()
            try await sink.write(pattern(12))
            await expect(isOffered ? .insufficientSpace : failure) { try await sink.finish() }
            #expect(setup.kinds.suffix(isOffered ? 3 : 2) == (isOffered ? ["statvfs"] : []) + ["FSETSTAT", "CLOSE"])
            #expect(setup.content == pattern(4))
            try await setup.expectClosed()
        }
    }

    @Test func sinkKeepsTheRefusalWhenStatvfsFailsAndAsksOnlyAfterAFailure() async throws {
        let setup = try await Setup()
        setup.refuse {
            switch $0 {
            case .write(_, _, 4, _), .extended: true
            default: false
            }
        }
        let sink = try await setup.open()
        try await sink.write(pattern(12))
        await expect(failure) { try await sink.finish() }
        #expect(setup.kinds.suffix(3) == ["statvfs", "FSETSTAT", "CLOSE"])

        let other = try await Setup()
        other.refuse(.permissionDenied) { if case .write(_, _, 4, _) = $0 { true } else { false } }
        let second = try await other.open()
        try await second.write(pattern(12))
        await expect(.permissionDenied(target)) { try await second.finish() }
        #expect(other.kinds.suffix(2) == ["FSETSTAT", "CLOSE"])
    }

    // MARK: A lost connection

    @Test(arguments: [true, false])
    func sinkRecordsAGapWhenTheConnectionIsLostBeforeTheCut(inWrite: Bool) async throws {
        let setup = try await Setup()
        setup.server.override = { request in
            switch request {
            case .write(let id, _, 4, _): .reply(.status(id: id, code: .failure, text: nil))
            case .fsetstat: .drop
            default: nil
            }
        }
        let sink = try await setup.open(window: inWrite ? 2 : 64)
        let writing = Task {
            try await sink.write(pattern(40))
            try await sink.finish()
        }
        try await waitUntil { setup.kinds.last == "FSETSTAT" }
        setup.channel.fail(.connectionLost)
        // Not the refusal: this one is retried, and soon.
        await expect(.connectionLost) { try await writing.valueInTime }
        #expect(setup.gaps.contains(target))
        await expect(.connectionLost) { try await sink.finish() }
        try await sink.abortInTime()

        let next = try await Setup(server: setup.server, gaps: setup.gaps)
        setup.server.override = nil
        let length = UInt64(try #require(setup.content).count)
        await expect(.unsupported(operation: "resume")) {
            try await next.open(WriteOptions(mode: .resume(at: length)))
        }
        #expect(next.requests.isEmpty)
        _ = try await next.session.pipeline.request { .remove(id: $0, path: target.sftpBytes) }
        let new = try await next.open()
        #expect(!setup.gaps.contains(target))
        try await new.write(pattern(5))
        try await new.finish()
        #expect(next.content == pattern(5))
    }

    /// The refusal is known, but replies before it are not.
    @Test func sinkRecordsAGapWhenTheConnectionIsLostBeforeAllReplies() async throws {
        let setup = try await Setup()
        setup.server.override = { request in
            switch request {
            case .write(_, _, 0, _): .drop
            case .write(let id, _, 4, _): .reply(.status(id: id, code: .failure, text: nil))
            default: nil
            }
        }
        let sink = try await setup.open()
        try await sink.write(pattern(12))
        try await waitUntil { await setup.session.pipeline.load.outstanding == 1 }
        setup.channel.fail(.connectionLost)
        await expect(.connectionLost) { try await sink.finish() }
        #expect(setup.gaps.contains(target))
    }

    @Test func sinkRecordsNoGapWhenTheConnectionIsLostWithoutARefusal() async throws {
        let setup = try await Setup()
        setup.server.override = { if case .write(_, _, 8, _) = $0 { .drop } else { nil } }
        let sink = try await setup.open()
        try await sink.write(pattern(12))
        try await waitUntil { await setup.session.pipeline.load.outstanding == 1 }
        setup.channel.fail(.connectionLost)
        await expect(.connectionLost) { try await sink.finish() }
        try await sink.abortInTime()
        #expect(!setup.gaps.contains(target))

        let next = try await Setup(server: setup.server, gaps: setup.gaps)
        setup.server.override = nil
        let resumed = try await next.open(WriteOptions(mode: .resume(at: 8)))
        try await resumed.write(pattern(12).dropFirst(8))
        try await resumed.finish()
        #expect(next.content == pattern(12))
    }

    @Test func sinkEndsTheSessionAfterAReplyOfTheWrongType() async throws {
        let setup = try await Setup()
        setup.server.override = { request in
            guard case .write(let id, _, 4, _) = request else { return nil }
            return .reply(.handle(id: id, handle: [1]))
        }
        let sink = try await setup.open()
        try await sink.write(pattern(12))
        let error = await #expect(throws: VFSError.self) { try await sink.finish() }
        #expect(isProtocolViolation(error))
        try await setup.channel.waitForEnd()
        // The server did not say that it wrote the data.
        #expect(setup.gaps.contains(target))
    }

    // MARK: Abort

    @Test func sinkKeepsWhatWasWrittenOnAbort() async throws {
        let setup = try await Setup()
        let sink = try await setup.open(WriteOptions(mode: .create, modified: time(5), permissions: 0o640))
        try await sink.write(pattern(10))
        try await waitUntil { setup.writeCount == 3 }
        try await sink.abortInTime()
        try await sink.abortInTime()
        #expect(setup.content == pattern(10))
        await expect(.unsupported(operation: "write")) { try await sink.write(pattern(1)) }
        await expect(.unsupported(operation: "finish")) { try await sink.finish() }
        try await setup.expectClosed()
        #expect(!setup.kinds.contains("FSETSTAT"))
        let resumed = try await setup.open(WriteOptions(mode: .resume(at: 10)))
        try await resumed.finish()
    }

    /// A server may report only at CLOSE that a WRITE has failed, also when the upload is paused.
    @Test(arguments: [true, false])
    func sinkRecordsAGapWhenCloseIsRefusedAfterItsEnd(inFinish: Bool) async throws {
        let setup = try await Setup()
        setup.server.override = { if case .close = $0 { .drop } else { nil } }
        let sink = try await setup.open()
        try await sink.write(pattern(10))
        if inFinish {
            let finishing = Task { try await sink.finish() }
            try await waitUntil { setup.closes == 1 }
            finishing.cancel()
            await expect(.cancelled) { try await finishing.valueInTime }
        }
        let aborting = Task { await sink.abort() }
        try await waitUntil { setup.closes == 1 }
        let id = try #require(setup.requests.last?.id)
        setup.channel.send(.status(id: id, code: .failure, text: nil))
        try await withDeadline(.seconds(30)) { await aborting.value }
        #expect(setup.gaps.contains(target))
        #expect(setup.closes == 1)
        #expect(setup.kinds.last == "CLOSE")
    }

    enum Late: CaseIterable, Sendable { case ok, refusal, lost, refusalAndLost }

    @Test(arguments: Late.allCases)
    func sinkGivesUpAnAbortAfterItsLimit(_ late: Late) async throws {
        let setup = try await Setup()
        let sink = try await setup.abortedTooEarly()
        #expect(setup.gaps.contains(target))
        let sent = setup.requests.count
        await expect(.unsupported(operation: "resume")) {
            try await setup.open(WriteOptions(mode: .resume(at: 4)))
        }
        #expect(setup.requests.count == sent)

        // Another transfer goes on and completes.
        let other = try VFSPath.root.appending("other")
        setup.server.override = nil
        let transfer = try await setup.session.openWrite(
            other, options: WriteOptions(mode: .create), syncsOnFinish: true, gaps: setup.gaps)
        try await transfer.write(pattern(30))
        try await transfer.finish()
        #expect(setup.server.content(other.sftpBytes) == pattern(30))
        #expect(setup.closes == 1)

        let ids = setup.requests.compactMap { if case .write(let id, _, 0..<8, _) = $0 { id } else { nil } }.prefix(2)
        if late == .refusal || late == .refusalAndLost {
            setup.channel.send(.status(id: ids[1], code: .failure, text: nil))
        }
        switch late {
        case .ok, .refusal:
            for id in late == .ok ? ids : ids.prefix(1) {
                setup.channel.send(.status(id: id, code: .ok, text: nil))
            }
            try await waitUntil { setup.closes == 2 && setup.server.openHandles == 0 }
            try await setup.expectGap(late == .refusal)
        case .lost:
            setup.channel.fail(.connectionLost)
            try await waitUntil { !setup.gaps.contains(target) }
        case .refusalAndLost:
            setup.channel.fail(.connectionLost)
            try await setup.channel.waitForEnd()
            try await setup.expectGap(true)
        }
        #expect(!setup.kinds.contains("FSETSTAT"))
        #expect(!setup.kinds.contains("REMOVE"))
        #expect(setup.server.violations == [])
        try await sink.abortInTime()
    }

    /// The old sink learns of a refusal, or not, only after the path has a new file.
    @Test(arguments: [true, false])
    func sinkThatWasGivenUpLeavesANewFileAlone(isRefused: Bool) async throws {
        let setup = try await Setup()
        _ = try await setup.abortedTooEarly()
        let old = setup.requests.compactMap { if case .write(let id, _, _, _) = $0 { id } else { nil } }
        setup.server.override = nil
        _ = try await setup.session.pipeline.request { .remove(id: $0, path: target.sftpBytes) }
        let new = try await setup.open()
        #expect(!setup.gaps.contains(target))
        try await new.write(pattern(9))
        let sent = setup.requests.count
        for id in old { setup.channel.send(.status(id: id, code: isRefused ? .failure : .ok, text: nil)) }
        try await waitUntil { setup.closes == 1 }
        #expect(!setup.gaps.contains(target))
        try await new.finish()
        #expect(setup.content == pattern(9))
        #expect(setup.kinds.dropFirst(sent).allSatisfy { ["WRITE", "fsync", "CLOSE"].contains($0) })
        try await waitUntil { setup.server.openHandles == 0 }
        #expect(setup.server.violations == [])
    }

    @Test func sinkGapRecordTellsItsSinksApart() {
        let record = SFTPGapRecord()
        let (first, second) = (SFTPGapRecord(), SFTPGapRecord())
        let (a, b) = (ObjectIdentifier(first), ObjectIdentifier(second))
        #expect(!record.contains(target))
        record.markUnsettled(target, by: a)
        #expect(record.contains(target))
        // The same file: what the old sink sent can still reach it.
        record.opened(target, isNew: false)
        #expect(record.contains(target))
        record.settle(target, by: b, hasGap: false)
        #expect(record.contains(target))
        record.settle(target, by: a, hasGap: true)
        #expect(record.contains(target))
        record.settle(target, by: a, hasGap: false)
        #expect(record.contains(target))
        record.opened(target, isNew: false)
        #expect(!record.contains(target))
        record.markUnsettled(target, by: a)
        record.opened(target, isNew: true)
        #expect(!record.contains(target))
        record.settle(target, by: a, hasGap: true)
        #expect(!record.contains(target))
        record.markUnsettled(target, by: b)
        record.settle(target, by: b, hasGap: false)
        #expect(!record.contains(target))
        record.markGap(target)
        #expect(record.contains(target))
    }

    @Test func sinkAbortedWhileAWriteWaitsForTheWindow() async throws {
        let setup = try await Setup()
        setup.server.override = { if case .write = $0 { .hold } else { nil } }
        let sink = try await setup.open(window: 2)
        let writing = Task { try await sink.write(pattern(40)) }
        try await waitUntil { setup.server.held.count == 2 }
        let aborting = Task { await sink.abort() }
        try await setup.whileReleasing { await aborting.value }
        await expect(.unsupported(operation: "write")) { try await writing.valueInTime }
        try await setup.expectClosed()
        #expect(setup.content == pattern(8))
        #expect(setup.kinds.last == "CLOSE")
    }

    @Test func sinkAbortedWhileAWriteStartsPieces() async throws {
        let setup = try await Setup()
        let data = pattern(4 * 300)
        var interrupted = 0
        for round in 0..<200 {
            let path = try VFSPath.root.appending("round\(round)")
            let before = setup.requests.count
            let sink = try await setup.open(path: path)
            let writing = Task { try await sink.write(data) }
            for _ in 0..<round % 40 { await Task.yield() }
            try await sink.abortInTime()
            var failure: (any Error)?
            do { try await writing.valueInTime } catch { failure = error }
            try await waitUntil { setup.server.openHandles == 0 }
            let content = try #require(setup.server.content(path.sftpBytes))
            #expect(content == data.prefix(content.count))
            if let failure {
                interrupted += 1
                #expect(failure as? VFSError == .unsupported(operation: "write"))
            }
            let kinds = setup.kinds.dropFirst(before)
            #expect(kinds.last == "CLOSE")
            #expect(kinds.filter { $0 == "CLOSE" }.count == 1)
            let offsets = setup.requests.dropFirst(before).compactMap { request -> UInt64? in
                if case .write(_, _, let offset, _) = request { offset } else { nil }
            }
            #expect(offsets == (0..<offsets.count).map { UInt64($0) * 4 })
        }
        #expect(interrupted > 0)
        #expect(setup.server.violations == [])
    }

    @Test func sinkAbortedWhileFinishRuns() async throws {
        let setup = try await Setup()
        var interrupted = 0
        for round in 0..<200 {
            let path = try VFSPath.root.appending("round\(round)")
            let before = setup.requests.count
            let sink = try await setup.open(WriteOptions(mode: .create, modified: time(5)), path: path)
            try await sink.write(pattern(8))
            let finishing = Task { try await sink.finish() }
            for _ in 0..<round % 50 { await Task.yield() }
            try await sink.abortInTime()
            do {
                try await finishing.valueInTime
            } catch {
                interrupted += 1
                #expect(error as? VFSError == .unsupported(operation: "finish"))
            }
            try await waitUntil { setup.server.openHandles == 0 }
            let kinds = setup.kinds.dropFirst(before)
            #expect(kinds.last == "CLOSE")
            #expect(kinds.filter { $0 == "CLOSE" }.count == 1)
        }
        #expect(interrupted > 0)
        #expect(setup.server.violations == [])
    }

    @Test func sinkAbortTakesBackWhatWasNotSent() async throws {
        let setup = try await Setup()
        let sink = try await setup.open()
        setup.channel.blockWrites(after: 3)
        try await sink.write(pattern(40))
        try await setup.channel.waitForBlockedWrite()
        let aborting = Task { await sink.abort() }
        // The three have their replies, and the fourth is within the channel.
        try await waitUntil { await setup.session.pipeline.load.outstanding == 1 }
        setup.channel.unblockWrites()
        try await withDeadline(.seconds(30)) { await aborting.value }
        try await setup.expectClosed()
        #expect(setup.kinds == ["OPEN", "WRITE", "WRITE", "WRITE", "WRITE", "CLOSE"])
        #expect(setup.content == pattern(16))
    }

    @Test func sinkAbortTakesBackAStepOfFinish() async throws {
        let setup = try await Setup()
        let sink = try await setup.open(WriteOptions(mode: .create, modified: time(5)), syncsOnFinish: false)
        setup.channel.blockWrites()
        let other = Task { try await setup.session.pipeline.request { .lstat(id: $0, path: []) } }
        try await setup.channel.waitForBlockedWrite()
        let finishing = Task { try await sink.finish() }
        try await waitUntil { await setup.session.pipeline.load.outstanding == 2 }
        let aborting = Task { await sink.abort() }
        await expect(.unsupported(operation: "finish")) { try await finishing.valueInTime }
        // FSETSTAT is taken back, and CLOSE has its place.
        try await waitUntil { await setup.session.pipeline.load.outstanding == 2 }
        setup.channel.unblockWrites()
        _ = try await other.valueInTime
        try await withDeadline(.seconds(30)) { await aborting.value }
        try await setup.expectClosed()
        #expect(setup.kinds == ["OPEN", "another", "CLOSE"])
    }

    @Test func sinkRefusesOtherCallsWhileFinishRuns() async throws {
        let setup = try await Setup()
        setup.server.override = { if case .extended = $0 { .hold } else { nil } }
        let sink = try await setup.open()
        try await sink.write(pattern(8))
        let finishing = Task { try await sink.finish() }
        try await waitUntil { setup.server.held.count == 1 }
        await expect(.unsupported(operation: "finish")) { try await sink.finish() }
        await expect(.unsupported(operation: "write")) { try await sink.write(pattern(4)) }
        setup.server.release(0)
        try await finishing.valueInTime
        #expect(setup.content == pattern(8))
        try await setup.expectClosed()
    }

    // MARK: Cancellation

    @Test func sinkWriteThatWaitsForTheWindowCanBeCancelled() async throws {
        let setup = try await Setup()
        setup.server.override = { if case .write = $0 { .hold } else { nil } }
        let sink = try await setup.open(window: 2)
        let writing = Task { try await sink.write(pattern(40)) }
        try await waitUntil { setup.server.held.count == 2 }
        writing.cancel()
        // The replies are still held.
        await expect(.cancelled) { try await writing.valueInTime }
        #expect(await setup.session.pipeline.load.outstanding == 2)
        await expect(.cancelled) { try await sink.write(pattern(4)) }
        await expect(.cancelled) { try await sink.finish() }
        try await setup.whileReleasing { await sink.abort() }
        try await setup.expectClosed()
        #expect(setup.content == pattern(8))
        #expect(setup.kinds.last == "CLOSE")

        setup.server.override = nil
        let next = try await setup.open(WriteOptions(mode: .resume(at: 8)))
        try await next.write(pattern(40).dropFirst(8))
        try await next.finish()
        #expect(setup.content == pattern(40))
    }

    /// `unsupported` would tell the engine to start from zero.
    @Test func sinkWriteThatIsAbortedAndCancelledThrowsCancelled() async throws {
        let setup = try await Setup()
        setup.server.override = { if case .write = $0 { .hold } else { nil } }
        let sink = try await setup.open(window: 2)
        let writing = Task { try await sink.write(pattern(40)) }
        try await waitUntil { setup.server.held.count == 2 && setup.clock.sleeperCount == 1 }
        let aborting = Task { await sink.abort() }
        try await waitUntil { setup.clock.sleeperCount == 2 }
        writing.cancel()
        await expect(.cancelled) { try await writing.valueInTime }
        try await setup.whileReleasing { await aborting.value }
        try await setup.expectClosed()
    }

    @Test func sinkWriteInACancelledTaskSendsNothing() async throws {
        let setup = try await Setup()
        let sink = try await setup.open()
        let writing = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await sink.write(pattern(4))
        }
        await expect(.cancelled) { try await writing.valueInTime }
        await expect(.cancelled) { try await sink.finish() }
        try await sink.abortInTime()
        #expect(setup.writeCount == 0)
        try await setup.expectClosed()
    }

    @Test(arguments: ["WRITE", "fsync", "FSETSTAT", "CLOSE"])
    func sinkFinishCanBeCancelledInEachStep(_ step: String) async throws {
        let setup = try await Setup()
        setup.server.override = { kind(of: $0) == step ? .hold : nil }
        let sink = try await setup.open(WriteOptions(mode: .create, modified: time(5)))
        try await sink.write(pattern(10))
        let finishing = Task { try await sink.finish() }
        try await waitUntil { setup.server.held.count == (step == "WRITE" ? 3 : 1) }
        finishing.cancel()
        await expect(.cancelled) { try await finishing.valueInTime }
        await expect(.cancelled) { try await sink.finish() }
        try await setup.whileReleasing { await sink.abort() }
        try await setup.expectClosed()
        #expect(setup.kinds.last == "CLOSE")
        #expect(setup.content == pattern(10))
        #expect(!setup.gaps.contains(target))
        setup.server.override = nil
        let next = try await setup.open(WriteOptions(mode: .resume(at: 10)))
        try await next.finish()
    }

    /// The caller has its answer, and the cut is made all the same.
    @Test func sinkFinishCancelledDuringTheCut() async throws {
        let setup = try await Setup()
        setup.server.override = { request in
            switch request {
            case .write(let id, _, 4, _): .reply(.status(id: id, code: .failure, text: nil))
            case .extended: .hold
            default: nil
            }
        }
        let sink = try await setup.open()
        try await sink.write(pattern(12))
        let finishing = Task { try await sink.finish() }
        try await waitUntil { setup.server.held.count == 1 }
        finishing.cancel()
        await expect(.cancelled) { try await finishing.valueInTime }
        #expect(setup.content?.count == 12)
        try await setup.whileReleasing { await sink.abort() }
        #expect(setup.content == pattern(4))
        await expect(.cancelled) { try await sink.finish() }
        #expect(!setup.gaps.contains(target))
        try await setup.expectClosed()
    }

    // MARK: Finish

    @Test func sinkFinishSendsItsStepsInOrder() async throws {
        for (syncs, isOffered) in [(true, true), (false, true), (true, false)] {
            for hasAttributes in [true, false] {
                let setup = try await Setup(extensions: isOffered ? [.limits, .fsync] : [.limits])
                setup.server.override = { if case .write(_, _, 8, _) = $0 { .hold } else { nil } }
                let sink = try await setup.open(
                    WriteOptions(
                        mode: .create, modified: hasAttributes ? time(1_234_567) : nil,
                        permissions: hasAttributes ? 0o4751 : nil),
                    syncsOnFinish: syncs)
                try await sink.write(pattern(10))
                let finishing = Task { try await sink.finish() }
                try await waitUntil { setup.server.held.count == 1 }
                try await Task.sleep(for: .milliseconds(5))
                #expect(setup.kinds == ["OPEN", "WRITE", "WRITE", "WRITE"])
                setup.server.release(0)
                try await finishing.valueInTime
                #expect(
                    setup.kinds.dropFirst(4)
                        == (syncs && isOffered ? ["fsync"] : []) + (hasAttributes ? ["FSETSTAT"] : []) + ["CLOSE"])
                let attributes = try #require(setup.server.attributes(target.sftpBytes))
                if hasAttributes {
                    #expect(attributes.permissions == 0o100751)
                    #expect(attributes.times == .init(accessed: 1_234_567, modified: 1_234_567))
                }
                try await sink.abortInTime()
                await expect(.unsupported(operation: "finish")) { try await sink.finish() }
                await expect(.unsupported(operation: "write")) { try await sink.write(pattern(1)) }
                #expect(setup.content == pattern(10))
                try await setup.expectClosed()
            }
        }
    }

    @Test(arguments: [(1, nil), (nil, 0o600)] as [(Int64?, UInt16?)])
    func sinkFinishSetsOnlyWhatWasAskedFor(modified: Int64?, permissions: UInt16?) async throws {
        let setup = try await Setup()
        let sink = try await setup.open(
            WriteOptions(mode: .create, modified: modified.map(time), permissions: permissions))
        try await sink.finish()
        let sent = setup.requests.compactMap {
            if case .fsetstat(_, _, let attributes) = $0 { attributes } else { nil }
        }
        #expect(
            sent == [
                SFTPAttributes(
                    permissions: permissions.map(UInt32.init),
                    times: modified.map { _ in .init(accessed: 1, modified: 1) })
            ])
    }

    @Test(arguments: ["fsync", "CLOSE"])
    func sinkFinishFailsWithEachOfItsSteps(_ step: String) async throws {
        let setup = try await Setup()
        setup.server.override = { request in
            guard kind(of: request) == step, let id = request.id else { return nil }
            return .reply(.status(id: id, code: .failure, text: nil))
        }
        let sink = try await setup.open(WriteOptions(mode: .create, modified: time(5)))
        try await sink.write(pattern(10))
        await expect(failure) { try await sink.finish() }
        #expect(setup.gaps.contains(target))
        await expect(failure) { try await sink.finish() }
        await expect(failure) { try await sink.write(pattern(1)) }
        try await sink.abortInTime()
        try await waitUntil { setup.closes == 1 }
        #expect(setup.kinds.last == "CLOSE")
        #expect(setup.gaps.contains(target))
        // The double leaves a handle open whose CLOSE it refuses.
        #expect(setup.server.openHandles == (step == "CLOSE" ? 1 : 0))
        #expect(setup.server.violations == [])
    }

    /// Such as cloud storage behind SFTP.
    @Test(arguments: [SFTPStatusCode.failure, .permissionDenied, .unsupported])
    func sinkFinishClosesAFileWhoseAttributesAreRefused(_ code: SFTPStatusCode) async throws {
        let setup = try await Setup()
        setup.server.override = { request in
            guard case .fsetstat(let id, _, _) = request else { return nil }
            return .reply(.status(id: id, code: code, text: nil))
        }
        let sink = try await setup.open(WriteOptions(mode: .create, modified: time(5)))
        try await sink.write(pattern(10))
        await expect(.attributesNotSet) { try await sink.finish() }
        #expect(setup.kinds.last == "CLOSE")
        #expect(setup.content == pattern(10))
        #expect(!setup.gaps.contains(target))
        try await sink.abortInTime()
        try await setup.expectClosed()
    }

    /// SFTP counts the seconds from 1970 to 2106.
    @Test func sinkFinishSaysThatADateIsLost() async throws {
        let setup = try await Setup()
        let sink = try await setup.open(WriteOptions(mode: .create, modified: time(-1)))
        try await sink.write(pattern(10))
        await expect(.attributesNotSet) { try await sink.finish() }
        #expect(!setup.kinds.contains("FSETSTAT"))
        #expect(setup.content == pattern(10))
        try await setup.expectClosed()
    }

    /// OpenSSH answers fsync only after the data is on the disk.
    @Test func sinkFinishWaitsLongerForFsync() async throws {
        let setup = try await Setup()
        setup.server.override = { if case .extended = $0 { .hold } else { nil } }
        let sink = try await setup.open()
        try await sink.write(pattern(10))
        let finishing = Task { try await sink.finish() }
        try await waitUntil { setup.server.held.count == 1 }
        setup.clock.advance(by: .seconds(119))
        setup.server.release(0)
        try await finishing.valueInTime
        #expect(!setup.channel.hasEnded)
    }

    // MARK: Release

    @Test(arguments: [true, false])
    func sinkThatIsReleasedClosesItsHandle(isRefused: Bool) async throws {
        let setup = try await Setup()
        setup.refuse { if case .write(_, _, 4, _) = $0 { isRefused } else { false } }
        var sink: SFTPFileSink? = try await setup.open(WriteOptions(mode: .create, modified: time(5)))
        try await sink?.write(pattern(12))
        try await waitUntil { setup.writeCount == 3 }
        sink = nil
        try await setup.expectClosed()
        #expect(!setup.kinds.contains("FSETSTAT"))
        #expect(!setup.kinds.contains("REMOVE"))
        try await setup.expectGap(isRefused)
    }

    @Test func sinkThatIsReleasedAfterFinishDoesNothing() async throws {
        let setup = try await Setup()
        var sink: SFTPFileSink? = try await setup.open()
        try await sink?.write(pattern(12))
        try await sink?.finish()
        let sent = setup.requests.count
        sink = nil
        try await Task.sleep(for: .milliseconds(20))
        #expect(setup.requests.count == sent)
        #expect(!setup.gaps.contains(target))
    }
}

// MARK: - Helpers

private let target = try! VFSPath.root.appending("upload")
private let failure = VFSError.other(domain: "sftp", code: 4, message: "")
private let fullDisk = SFTPFileSystemStatistics(
    blockSize: 4096, fragmentSize: 4096, blocks: 100, freeBlocks: 5, availableBlocks: 0, files: 10, freeFiles: 5,
    availableFiles: 5, fileSystemID: 1, flags: 0, maximumNameLength: 255)

/// Without a zero, so that a gap shows.
private func pattern(_ count: Int) -> Data {
    Data((0..<count).map { UInt8($0 % 251 + 1) })
}

private func time(_ seconds: Int64) -> Timestamp {
    Timestamp(seconds: seconds, nanoseconds: 0, precision: .second, zoneKnown: true)
}

private func kind(of request: SFTPRequest) -> String {
    switch request {
    case .open: "OPEN"
    case .close: "CLOSE"
    case .write: "WRITE"
    case .fstat: "FSTAT"
    case .fsetstat: "FSETSTAT"
    case .remove: "REMOVE"
    case .extended(_, let name, _): String(decoding: name.prefix { $0 != UInt8(ascii: "@") }, as: UTF8.self)
    default: "another"
    }
}

extension SFTPFileSink {
    /// Not even the time limit of the suite ends an `abort` that waits.
    fileprivate func abortInTime() async throws {
        try await withDeadline(.seconds(30)) { await self.abort() }
    }
}

/// One session, by default with 4 bytes in a WRITE.
private struct Setup: Sendable {
    let server: ScriptedFileServer
    let session: SFTPSession
    let channel: ScriptedChannel
    let clock = ManualClock()
    let gaps: SFTPGapRecord
    /// Those of the start of the session.
    private let first: Int

    init(
        server: ScriptedFileServer = ScriptedFileServer(), writeLength: Int = 4,
        extensions: Set<SFTPExtension> = [.limits, .fsync, .statvfs], gaps: SFTPGapRecord = SFTPGapRecord()
    ) async throws {
        self.server = server
        self.gaps = gaps
        (session, channel) = try await server.session(writeLength: writeLength, extensions: extensions, clock: clock)
        first = channel.requests.count
    }

    var requests: [SFTPRequest] { Array(channel.requests.dropFirst(first)) }
    var kinds: [String] { requests.map(kind) }
    var writes: [(offset: UInt64, count: Int)] {
        requests.compactMap { if case .write(_, _, let offset, let data) = $0 { (offset, data.count) } else { nil } }
    }
    var writeCount: Int { writes.count }
    var closes: Int { kinds.filter { $0 == "CLOSE" }.count }
    var content: Data? { server.content(target.sftpBytes) }

    func open(
        _ options: WriteOptions = WriteOptions(mode: .create), path: VFSPath = target, syncsOnFinish: Bool = true,
        window: Int = SFTPPipeline.maximumRequests
    ) async throws -> SFTPFileSink {
        try await session.openWrite(path, options: options, syncsOnFinish: syncsOnFinish, gaps: gaps, window: window)
    }

    func refuse(_ code: SFTPStatusCode = .failure, _ matches: @escaping @Sendable (SFTPRequest) -> Bool) {
        server.override = { request in
            guard matches(request), let id = request.id else { return nil }
            return .reply(.status(id: id, code: code, text: nil))
        }
    }

    /// The last held reply goes first.
    func releaseAll() {
        server.release(in: server.held.indices.reversed())
    }

    /// Releases what is held until `body` returns.
    func whileReleasing(_ body: @escaping @Sendable () async throws -> Void) async throws {
        let releasing = Task {
            while !Task.isCancelled {
                releaseAll()
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        defer { releasing.cancel() }
        try await withDeadline(.seconds(30), body)
    }

    /// A sink with two WRITEs that have no reply, after an abort that has reached its limit. The server wrote nothing,
    /// and the test sends the replies.
    func abortedTooEarly() async throws -> SFTPFileSink {
        server.override = { if case .write = $0 { .drop } else { nil } }
        let sink = try await open()
        try await sink.write(pattern(8))
        try await waitUntil { writeCount == 2 && clock.sleeperCount == 1 }
        let hasReturned = Mutex(false)
        Task {
            await sink.abort()
            hasReturned.withLock { $0 = true }
        }
        try await waitUntil { clock.sleeperCount == 2 }
        clock.advance(by: .milliseconds(499))
        try await Task.sleep(for: .milliseconds(10))
        #expect(!hasReturned.withLock { $0 })
        #expect(!gaps.contains(target))
        clock.advance(by: .milliseconds(1))
        try await waitUntil { hasReturned.withLock { $0 } }
        #expect(!channel.hasEnded)
        #expect(closes == 0)
        return sink
    }

    /// After an ending that nobody waits for: until it is through, the record has the path in any case.
    func expectGap(_ hasGap: Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        if hasGap {
            try await Task.sleep(for: .milliseconds(20))
            #expect(gaps.contains(target), sourceLocation: sourceLocation)
        } else {
            try await waitUntil { !gaps.contains(target) }
        }
    }

    /// The one handle was closed, once.
    func expectClosed(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitUntil { server.openHandles == 0 }
        #expect(closes == 1, sourceLocation: sourceLocation)
        #expect(server.violations == [], sourceLocation: sourceLocation)
    }
}
