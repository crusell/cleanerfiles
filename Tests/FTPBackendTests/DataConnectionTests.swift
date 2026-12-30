import Foundation
import NIOCore
import NIOEmbedded
import NIOPosix
import Synchronization
import TestSupport
import Testing
import VFS

@testable import FTPBackend

/// The server is a plain socket, and nothing here speaks FTP.
@Suite(.tags(.ftp), .timeLimit(.minutes(1)))
struct Unit_FTP_DataConnection {
    private let pieceLimit = 64 * 1024

    // MARK: - Opening

    @Test func aRefusedConnectionIsReportedAsRefused() async throws {
        let listener = try LoopbackSocket.listen()
        listener.close()
        let connection = makeConnection(.download)
        await #expect(throws: VFSError.connectionRefused) {
            try await connection.connect(to: loopback(port: listener.port))
        }
        await #expect(throws: VFSError.connectionRefused) { try await connection.opened() }
    }

    @Test func endBeforeConnectPreventsTheConnection() async throws {
        let listener = try LoopbackSocket.listen()
        let connection = makeConnection(.download)
        connection.end(.cancelled)
        await #expect(throws: VFSError.cancelled) { try await connection.connect(to: loopback(port: listener.port)) }
        try await onDedicatedThread {
            _ = #expect(throws: LoopbackSocket.Failure.timedOut) {
                try listener.accept(deadline: .now + .milliseconds(200))
            }
        }
    }

    @Test func theListenerTakesOneConnectionFromThePeer() async throws {
        let connection = makeConnection(.download)
        // The port of the peer does not matter.
        let port = try await connection.listen(on: loopback(port: 1), for: loopback(port: 2))
        let server = try await dial(port)
        try await connection.opened()
        await #expect(throws: LoopbackSocket.Failure.system(ECONNREFUSED)) { try await dial(port) }
        try await onDedicatedThread {
            try server.write(Array("hello".utf8), deadline: .now + .seconds(5))
            server.close()
        }
        #expect(try await readAll(connection) == Array("hello".utf8))
    }

    /// Two connections wait when the listener looks. The second must not take the place of the first.
    @Test func theListenerTakesOnlyTheFirstOfTwoConnections() async throws {
        let connection = makeConnection(.download)
        let port = UInt16(try await connection.listen(on: loopback(port: 0), for: loopback(port: 0)))
        let isBlocked = Flag()
        let mayGoOn = Flag()
        connection.loop.execute {
            isBlocked.set()
            while !mayGoOn.isSet { usleep(1000) }
        }
        try await waitUntil { isBlocked.isSet }
        let (first, second) = try await onDedicatedThread {
            defer { mayGoOn.set() }
            let deadline = ContinuousClock.now + .seconds(5)
            return (
                try LoopbackSocket.connect(port: port, deadline: deadline),
                try LoopbackSocket.connect(port: port, deadline: deadline)
            )
        }
        try await connection.opened()
        try await onDedicatedThread {
            let deadline = ContinuousClock.now + .seconds(5)
            // Closed or reset.
            #expect((try? second.read(deadline: deadline))?.isEmpty != false)
            #expect(ContinuousClock.now < deadline)
            try first.write(Array("hello".utf8), deadline: deadline)
            first.close()
        }
        #expect(try await connection.read() == ByteBuffer(string: "hello"))
        #expect(try await connection.read() == nil)
    }

    @Test func theListenerClosesAConnectionFromElsewhereAndGoesOn() async throws {
        let connection = makeConnection(.download)
        let port = try await connection.listen(
            on: loopback(port: 0), for: try SocketAddress(ipAddress: "127.0.0.2", port: 0))
        for _ in 1...2 {
            let stranger = try await dial(port)
            try await onDedicatedThread { try expectClosed(stranger, within: .seconds(5)) }
        }
        let opening = connection.loop.flatSubmit { connection.handler.value.opened() }
        connection.end(.cancelled)
        await #expect(throws: VFSError.cancelled) { try await opening.get() }
    }

    @Test func endStopsListening() async throws {
        let connection = makeConnection(.download)
        let port = try await connection.listen(on: loopback(port: 0), for: loopback(port: 0))
        // The loop works in order, so the wait begins before the end.
        let opening = connection.loop.flatSubmit { connection.handler.value.opened() }
        connection.end(.timedOut)
        await #expect(throws: VFSError.timedOut) { try await opening.get() }
        await #expect(throws: LoopbackSocket.Failure.system(ECONNREFUSED)) { try await dial(port) }
    }

    // MARK: - Download

    @Test func aDownloadArrivesInOrderAndEndsWithNil() async throws {
        let content = transferPattern(3 << 20)
        let (connection, server) = try await open(.download)
        async let sent: Void = onDedicatedThread {
            try server.write(content, deadline: .now + .seconds(20))
            server.close()
        }
        #expect(try await readAll(connection) == content)
        try await sent
        #expect(try await connection.read() == nil)
    }

    /// NIO can read all that the kernel holds as soon as one piece is asked for, if the server has closed the connection
    /// by then. It does so only sometimes, and never on Linux.
    @Test func whatArrivedBeforeTheEndIsKept() async throws {
        let content = transferPattern(200_000)
        for _ in 0..<10 {
            let (connection, server) = try await open(.download)
            try await onDedicatedThread {
                try server.write(content, deadline: .now + .seconds(5))
                server.close()
            }
            let first = try #require(try await connection.read())
            // Time for NIO to read on.
            try await Task.sleep(for: .milliseconds(10))
            #expect(try await Array(first.readableBytesView) + readAll(connection) == content)
        }
    }

    /// The same without a socket, so that it happens each time.
    @Test func piecesThatNobodyAskedForAreKeptUntilTheEnd() throws {
        let channel = EmbeddedChannel()
        let handler = DataHandler(.download, loop: channel.embeddedEventLoop, tls: nil)
        try channel.pipeline.syncOperations.addHandler(handler)
        channel.pipeline.fireChannelActive()
        let first = handler.read()
        for text in ["a", "b", "c"] { channel.pipeline.fireChannelRead(ByteBuffer(string: text)) }
        channel.pipeline.fireUserInboundEventTriggered(ChannelEvent.inputClosed)
        channel.embeddedEventLoop.run()
        #expect(handler.isAtEnd)
        #expect(handler.held.count == 2)
        #expect(try first.wait() == ByteBuffer(string: "a"))
        #expect(try handler.read().wait() == ByteBuffer(string: "b"))
        #expect(try handler.read().wait() == ByteBuffer(string: "c"))
        #expect(try handler.read().wait() == nil)
    }

    @Test func aResetIsNeverTheEnd() async throws {
        let (connection, server) = try await open(.download)
        try await onDedicatedThread {
            try server.write([1, 2, 3], deadline: .now + .seconds(5))
            server.abort()
        }
        await #expect(throws: VFSError.connectionLost) { try await readAll(connection) }
        await #expect(throws: VFSError.connectionLost) { try await connection.read() }
    }

    @Test func theServerIsHeldBackWhileNobodyReads() async throws {
        let (connection, server) = try await open(.download)
        async let blocked: Void = onDedicatedThread {
            _ = #expect(throws: LoopbackSocket.Failure.timedOut) {
                try server.write([UInt8](repeating: 7, count: 64 << 20), deadline: .now + .milliseconds(1500))
            }
        }
        let first = try #require(try await connection.read())
        #expect(first.readableBytes <= pieceLimit)
        try await blocked
        let held = try await connection.loop.submit {
            connection.handler.value.held.reduce(0) { $0 + $1.readableBytes }
        }.get()
        #expect(held <= pieceLimit)
        connection.end(.cancelled)
    }

    @Test func endFailsAWaitingReadAndClosesTheConnection() async throws {
        let (connection, server) = try await open(.download)
        let reading = connection.loop.flatSubmit { connection.handler.value.read() }
        connection.end(.cancelled)
        await #expect(throws: VFSError.cancelled) { try await reading.get() }
        try await onDedicatedThread { try expectClosed(server, within: .seconds(1)) }
        // The first error stays.
        connection.end(.timedOut)
        await #expect(throws: VFSError.cancelled) { try await connection.read() }
    }

    /// The reply on the control connection can say that a file which seems complete is not.
    @Test func endAfterTheLastByteReplacesNil() async throws {
        let (connection, server) = try await open(.download)
        server.close()
        #expect(try await connection.read() == nil)
        connection.end(.connectionLost)
        await #expect(throws: VFSError.connectionLost) { try await connection.read() }
    }

    @Test func endOnTheLoopTakesEffectAtOnce() async throws {
        let (connection, server) = try await open(.download)
        let error = try await connection.loop.submit {
            connection.end(.cancelled)
            return connection.handler.value.error
        }.get()
        #expect(error == .cancelled)
        try await onDedicatedThread { try expectClosed(server, within: .seconds(1)) }
    }

    // MARK: - Upload

    @Test func anUploadWaitsForASlowServerAndArrivesWhole() async throws {
        let content = transferPattern(32 << 20)
        let (connection, server) = try await open(.upload)
        let written = Mutex(0)
        async let received = onDedicatedThread {
            // Until the client makes no more progress.
            var before = 0
            var now = 0
            repeat {
                before = now
                Thread.sleep(forTimeInterval: 0.3)
                now = written.withLock { $0 }
            } while now != before || now == 0
            #expect(now < content.count)
            var bytes: [UInt8] = []
            while case let piece = try server.read(deadline: .now + .seconds(20)), !piece.isEmpty { bytes += piece }
            return bytes
        }
        var rest = ByteBuffer(bytes: content)
        while let piece = rest.readSlice(length: min(256 * 1024, rest.readableBytes)), piece.readableBytes > 0 {
            try await connection.write(piece)
            written.withLock { $0 += piece.readableBytes }
        }
        try await connection.finish()
        #expect(try await received == content)
        // The connection is closed already.
        connection.end(.cancelled)
        try await connection.finish()
    }

    /// One write that a slow server takes bit by bit is not a stall.
    @Test func aWriteThatGoesOnShowsThatItMoves() async throws {
        let (connection, server) = try await open(.upload)
        let writing = Task { try await connection.write(ByteBuffer(repeating: 7, count: 64 << 20)) }
        _ = try await onDedicatedThread { try server.read(deadline: .now + .seconds(5)) }
        // Until the kernel takes no more.
        while await connection.hasMoved() { try await Task.sleep(for: .milliseconds(300)) }
        try await onDedicatedThread {
            var left = 8 << 20
            while left > 0 { left -= try server.read(upTo: left, deadline: .now + .seconds(5)).count }
        }
        try await waitUntil { await connection.hasMoved() }
        connection.end(.cancelled)
        await #expect(throws: VFSError.cancelled) { try await writing.value }
    }

    @Test func aLimitStartsAgainWhileBytesMove() async throws {
        let clock = ManualClock()
        let looks = Mutex(0)
        let (ended, end) = AsyncStream.makeStream(of: VFSError.self)
        let waiting = Task {
            try await withLimit(
                .seconds(60), by: clock,
                unless: {
                    looks.withLock {
                        $0 += 1
                        return $0 < 3
                    }
                },
                ending: {
                    end.yield($0)
                    end.finish()
                },
                { for await error in ended { throw error } })
        }
        for look in 1...3 {
            await clock.waitForSleeper()
            #expect(looks.withLock { $0 } == look - 1)
            clock.advance(by: .seconds(60))
        }
        await #expect(throws: VFSError.timedOut) { try await waiting.value }
        #expect(looks.withLock { $0 } == 3)
    }

    @Test func whatTheServerSendsDuringAnUploadIsDropped() async throws {
        let (connection, server) = try await open(.upload)
        try await onDedicatedThread {
            try server.write([UInt8](repeating: 7, count: 16 << 20), deadline: .now + .seconds(20))
        }
        #expect(try await connection.loop.submit { connection.handler.value.held.isEmpty }.get())
        try await connection.write(ByteBuffer(string: "hello"))
        connection.end(.cancelled)
    }

    @Test(arguments: [false, true])
    func anUploadFailsWhenTheServerCloses(withReset: Bool) async throws {
        let (connection, server) = try await open(.upload)
        try await connection.write(ByteBuffer(string: "hello"))
        try await onDedicatedThread {
            _ = try server.read(deadline: .now + .seconds(5))
            if withReset { server.abort() } else { server.close() }
        }
        await #expect(throws: VFSError.connectionLost) {
            while true { try await connection.write(ByteBuffer(repeating: 7, count: 1024)) }
        }
        await #expect(throws: VFSError.connectionLost) { try await connection.write(ByteBuffer(string: "hello")) }
        await #expect(throws: VFSError.connectionLost) { try await connection.finish() }
    }

    @Test func endFailsABlockedWriteAndAWaitingFinish() async throws {
        let size = 64 << 20
        let (connection, server) = try await open(.upload)
        let writing = connection.loop.flatSubmit {
            connection.handler.value.write(ByteBuffer(repeating: 7, count: size))
        }
        // The first bytes are here and the rest does not fit into the kernel.
        let first = try await onDedicatedThread { try server.read(deadline: .now + .seconds(5)).count }
        let finishing = connection.loop.flatSubmit { connection.handler.value.finish() }
        connection.end(.cancelled)
        let end = ContinuousClock.now + .seconds(1)
        await #expect(throws: VFSError.cancelled) { try await writing.get() }
        await #expect(throws: VFSError.cancelled) { try await finishing.get() }
        try await onDedicatedThread {
            var count = first
            while case let piece = try server.read(deadline: end), !piece.isEmpty { count += piece.count }
            #expect(count < size)
        }
        await #expect(throws: VFSError.cancelled) { try await connection.write(ByteBuffer(string: "hello")) }
    }
}

private func makeConnection(_ direction: DataConnection.Direction) -> DataConnection {
    DataConnection(direction, on: MultiThreadedEventLoopGroup.singleton.next(), tls: nil)
}

private func loopback(port: UInt16) throws -> SocketAddress {
    try SocketAddress(ipAddress: "127.0.0.1", port: Int(port))
}

/// A connection in passive mode and the socket of its server.
private func open(_ direction: DataConnection.Direction) async throws -> (DataConnection, LoopbackSocket) {
    let listener = try LoopbackSocket.listen()
    let connection = makeConnection(direction)
    try await connection.connect(to: loopback(port: listener.port))
    try await connection.opened()
    return (connection, try await onDedicatedThread { try listener.accept(deadline: .now + .seconds(5)) })
}

/// Connects as a server does in active mode.
@discardableResult
private func dial(_ port: Int) async throws -> LoopbackSocket {
    try await onDedicatedThread { try LoopbackSocket.connect(port: UInt16(port), deadline: .now + .seconds(5)) }
}

@discardableResult
private func readAll(_ connection: DataConnection) async throws -> [UInt8] {
    var bytes: [UInt8] = []
    while let piece = try await connection.read() {
        #expect(piece.readableBytes > 0 && piece.readableBytes <= 64 * 1024)
        bytes += piece.readableBytesView
    }
    return bytes
}

private func expectClosed(_ socket: LoopbackSocket, within limit: Duration) throws {
    do {
        #expect(try socket.read(deadline: .now + limit).isEmpty)
    } catch LoopbackSocket.Failure.reset {}
}
