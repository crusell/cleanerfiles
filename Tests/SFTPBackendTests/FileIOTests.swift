import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import SFTPBackend

/// The source and the sink add their tests as extensions, with names that start with `source` and `sink`.
@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_SFTP_FileIO {
    // MARK: Paths

    @Test func handlePathsAreAbsoluteWithTheRawBytes() throws {
        #expect(VFSPath.root.sftpBytes == bytes("/"))
        #expect(try VFSPath.root.appending("a").appending("b c").sftpBytes == bytes("/a/b c"))
        let name = FileName(raw: Data([0x66, 0xFF, 0xFE]))
        #expect(try VFSPath.root.appending("a").appending(name).sftpBytes == bytes("/a/") + [0x66, 0xFF, 0xFE])
    }

    // MARK: Status

    @Test(
        arguments: [
            (.noSuchFile, .notFound(someFile)),
            (.permissionDenied, .permissionDenied(someFile)),
            (.badMessage, .protocolViolation(detail: "SFTP server calls READ a bad message")),
            (.noConnection, .connectionLost),
            (.connectionLost, .connectionLost),
            (.unsupported, .unsupported(operation: "READ")),
            (.ok, refused(0)),
            (.endOfFile, refused(1)),
            (.failure, refused(4)),
            (SFTPStatusCode(rawValue: .max), refused(Int(UInt32.max))),
        ] as [(SFTPStatusCode, VFSError)])
    func statusCodesMapToVFSErrors(code: SFTPStatusCode, expected: VFSError) {
        let text = SFTPStatusText(message: bytes("no\u{1B}"), language: nil)
        #expect(VFSError(code, text, path: someFile, operation: "READ") == expected)
    }

    @Test func statusWithoutTextHasAnEmptyMessage() {
        #expect(
            VFSError(.failure, nil, path: someFile, operation: "READ")
                == .other(domain: "sftp", code: 4, message: ""))
    }

    @Test func statusOKPassesAndAnyOtherCodeThrows() async throws {
        let server = ScriptedFileServer()
        let (session, channel) = try await server.session()
        let pipeline = session.pipeline
        try await pipeline.checkStatus(.status(id: 0, code: .ok, text: nil), path: someFile, operation: "WRITE")
        await expect(.permissionDenied(someFile)) {
            try await pipeline.checkStatus(
                .status(id: 0, code: .permissionDenied, text: nil), path: someFile, operation: "WRITE")
        }
        #expect(!channel.hasEnded)
    }

    @Test func statusForOpenAndFstatIsThrown() async throws {
        let server = ScriptedFileServer()
        let (session, channel) = try await server.session()
        await expect(.notFound(someFile)) {
            try await session.pipeline.openFile(someFile, .read, operation: "OPEN")
        }
        server.override = { request in
            guard case .fstat(let id, _) = request else { return nil }
            return .reply(.status(id: id, code: .permissionDenied, text: nil))
        }
        await expect(.permissionDenied(someFile)) {
            try await session.pipeline.attributes(of: [0, 0, 0, 0], path: someFile, operation: "FSTAT")
        }
        #expect(!channel.hasEnded)
    }

    // MARK: Handles

    @Test func handleOpenedCarriesTheFlagsAndAttributesAndGivesItsAttributes() async throws {
        let server = ScriptedFileServer()
        let (session, channel) = try await server.session()
        let handle = try await session.pipeline.openFile(
            someFile, [.write, .create], SFTPAttributes(permissions: 0o600), operation: "OPEN")
        #expect(server.openHandles == 1)
        let attributes = try await session.pipeline.attributes(of: handle, path: someFile, operation: "FSTAT")
        #expect(attributes.size == 0)
        #expect(attributes.permissions == 0o100600)
        #expect(
            channel.requests.contains {
                guard case .open(_, let path, let flags, let attributes) = $0 else { return false }
                return path == someFile.sftpBytes && flags == [.write, .create]
                    && attributes == SFTPAttributes(permissions: 0o600)
            })
        session.pipeline.closeFile(handle, path: someFile)
        try await waitUntil { server.openHandles == 0 }
        #expect(server.violations == [])
    }

    @Test func handleIsClosedAlsoFromACancelledTask() async throws {
        let server = ScriptedFileServer()
        server.put(someFile.sftpBytes, Data())
        let (session, channel) = try await server.session()
        let handle = try await session.pipeline.openFile(someFile, .read, operation: "OPEN")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            session.pipeline.closeFile(handle, path: someFile)
        }
        await task.value
        try await waitUntil { server.openHandles == 0 }
        #expect(closes(in: channel) == [handle])
        #expect(server.violations == [])
    }

    @Test func handleIsClosedWhenTheCallerOfOpenFileIsCancelledBeforeTheReply() async throws {
        let server = ScriptedFileServer()
        server.put(someFile.sftpBytes, Data())
        let (session, channel) = try await server.session()
        server.override = { if case .open = $0 { .hold } else { nil } }
        let task = Task { try await session.pipeline.openFile(someFile, .read, operation: "OPEN") }
        try await waitUntil { server.held.count == 1 }
        task.cancel()
        // The caller has its answer before the server's arrives.
        await expect(.cancelled) { try await task.valueInTime }
        server.release(0)
        try await waitUntil { server.openHandles == 0 }
        #expect(closes(in: channel).count == 1)
        #expect(server.violations == [])
    }

    /// Whether the pipeline discards the reply or `openFile` closes the handle that it was given is a race that no hook
    /// decides, so this does not show which of the two closed it: only that one of them did, once.
    @Test func handleIsClosedWhenTheCallerIsCancelledInTheMomentOfTheReply() async throws {
        let server = ScriptedFileServer()
        server.put(someFile.sftpBytes, Data())
        let (session, channel) = try await server.session()
        let caller = Mutex<Task<[UInt8], any Error>?>(nil)
        server.override = { request in
            if case .open = request { caller.withLock { $0?.cancel() } }
            return nil
        }
        for round in 1...200 {
            // The task waits until it can be cancelled from the server.
            let (start, go) = AsyncStream.makeStream(of: Never.self)
            let task = Task {
                for await _ in start {}
                return try await session.pipeline.openFile(someFile, .read, operation: "OPEN")
            }
            caller.withLock { $0 = task }
            go.finish()
            await expect(.cancelled) { try await task.valueInTime }
            try await waitUntil { closes(in: channel).count >= round && server.openHandles == 0 }
        }
        // A request and its reply, so that a second CLOSE of the last round would have arrived.
        server.override = nil
        let handle = try await session.pipeline.openFile(someFile, .read, operation: "OPEN")
        _ = try await session.pipeline.attributes(of: handle, path: someFile, operation: "FSTAT")
        #expect(closes(in: channel).count == 200)
        #expect(server.openHandles == 1)
        #expect(server.violations == [])
    }

    // MARK: Replies of the wrong type

    @Test(arguments: [WrongReply.status, .data, .attributes, .extendedReply])
    func handleReplyOfTheWrongTypeToOpenEndsTheSession(_ reply: WrongReply) async throws {
        let (session, channel) = try await answering({ if case .open = $0 { true } else { false } }, with: reply)
        await expect(.protocolViolation(detail: "SFTP reply of the wrong type to OPEN")) {
            try await session.pipeline.openFile(someFile, .read, operation: "OPEN")
        }
        try await expectViolationEnded(session, channel)
    }

    @Test(arguments: [WrongReply.status, .handle, .data, .extendedReply])
    func handleReplyOfTheWrongTypeToFstatEndsTheSession(_ reply: WrongReply) async throws {
        let (session, channel) = try await answering({ if case .fstat = $0 { true } else { false } }, with: reply)
        await expect(.protocolViolation(detail: "SFTP reply of the wrong type to FSTAT")) {
            try await session.pipeline.attributes(of: [0, 0, 0, 0], path: someFile, operation: "FSTAT")
        }
        try await expectViolationEnded(session, channel)
    }

    @Test(arguments: [WrongReply.handle, .data, .attributes, .extendedReply])
    func handleReplyOfTheWrongTypeToCloseEndsTheSession(_ reply: WrongReply) async throws {
        let (session, channel) = try await answering({ if case .close = $0 { true } else { false } }, with: reply)
        session.pipeline.closeFile([0, 0, 0, 0], path: someFile)
        try await expectViolationEnded(session, channel)
    }

    // MARK: The server of these tests

    /// A WRITE that is refused between two that succeed leaves zeros where its bytes should be.
    @Test func serverFillsAHoleWithZeros() async throws {
        let server = ScriptedFileServer()
        let (session, _) = try await server.session()
        let handle = try await session.pipeline.openFile(someFile, [.write, .create], operation: "OPEN")
        server.override = { request in
            guard case .write(let id, _, 2, _) = request else { return nil }
            return .reply(.status(id: id, code: .failure, text: nil))
        }
        for offset in [0, 2, 4] as [UInt64] {
            _ = try await session.pipeline.request {
                .write(id: $0, handle: handle, offset: offset, data: Data([1, 2]))
            }
        }
        #expect(server.content(someFile.sftpBytes) == Data([1, 2, 0, 0, 1, 2]))
        #expect(server.violations == [])
    }

    @Test func serverKeepsTheFileBehindAHandleApartFromANewOneOfItsName() async throws {
        let server = ScriptedFileServer()
        server.put(someFile.sftpBytes, Data("old".utf8))
        let (session, _) = try await server.session()
        let old = try await session.pipeline.openFile(someFile, .write, operation: "OPEN")
        _ = try await session.pipeline.request { .remove(id: $0, path: someFile.sftpBytes) }
        let new = try await session.pipeline.openFile(someFile, [.write, .create], operation: "OPEN")
        _ = try await session.pipeline.request { .write(id: $0, handle: old, offset: 0, data: Data("gone".utf8)) }
        #expect(server.content(someFile.sftpBytes) == Data())
        #expect(old != new)
        #expect(server.violations == [])
    }

    @Test func serverGivesTheLowestFreeHandleAndRecordsASecondClose() async throws {
        let server = ScriptedFileServer()
        let (session, _) = try await server.session()
        let first = try await session.pipeline.openFile(someFile, [.write, .create], operation: "OPEN")
        session.pipeline.closeFile(first, path: someFile)
        try await waitUntil { server.openHandles == 0 }
        #expect(try await session.pipeline.openFile(someFile, .read, operation: "OPEN") == first)
        for _ in 1...2 { _ = try await session.pipeline.request { .close(id: $0, handle: first) } }
        #expect(server.violations == ["CLOSE of a handle that is not open"])
    }
}

// MARK: - Helpers

private let someFile = try! VFSPath.root.appending("file")

/// With the text `no` and an escape character, as it reaches the user.
private func refused(_ code: Int) -> VFSError {
    .other(domain: "sftp", code: code, message: #"no\u{1B}"#)
}

/// The handles of the CLOSE requests so far.
private func closes(in channel: ScriptedChannel) -> [[UInt8]] {
    channel.requests.compactMap { if case .close(_, let handle) = $0 { handle } else { nil } }
}

extension Unit_SFTP_FileIO {
    enum WrongReply: Sendable {
        /// STATUS OK, which is no answer to OPEN and FSTAT.
        case status
        case handle, data, attributes, extendedReply

        func reply(_ id: UInt32) -> SFTPReply {
            switch self {
            case .status: .status(id: id, code: .ok, text: nil)
            case .handle: .handle(id: id, handle: [1])
            case .data: .data(id: id, data: Data([1]))
            case .attributes: .attributes(id: id, attributes: SFTPAttributes())
            case .extendedReply: .extendedReply(id: id, body: [])
            }
        }
    }
}

/// A session on a server that answers the requests that `matches` with `reply`.
private func answering(
    _ matches: @escaping @Sendable (SFTPRequest) -> Bool, with reply: Unit_SFTP_FileIO.WrongReply
) async throws -> (session: SFTPSession, channel: ScriptedChannel) {
    let server = ScriptedFileServer()
    let opened = try await server.session()
    server.override = { request in
        guard matches(request), let id = request.id else { return nil }
        return .reply(reply.reply(id))
    }
    return opened
}

/// The session ends, and later requests fail with a protocolViolation.
private func expectViolationEnded(
    _ session: SFTPSession, _ channel: ScriptedChannel, sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    try await channel.waitForEnd()
    #expect(channel.closeCount == 1, sourceLocation: sourceLocation)
    let error = await #expect(throws: VFSError.self, sourceLocation: sourceLocation) {
        _ = try await session.pipeline.request { .lstat(id: $0, path: []) }
    }
    #expect(isProtocolViolation(error), sourceLocation: sourceLocation)
}
