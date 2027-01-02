import Diagnostics
import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import FTPBackend

private let passive = """
    C: EPSV
    S: 229 Entering (|||{dataport}|)

    """
private let retrieve = passive + "C: RETR a\nS: 150 Opening\n"
private let store = passive + "C: STOR a\nS: 150 Go on\n"

/// Each transcript also proves that the client sends nothing else.
@Suite(.tags(.ftp), .timeLimit(.minutes(1)))
struct Transcript_FTP_PassiveMode {
    private let name = Array("a".utf8)
    private let hello = Data("hello".utf8)

    // MARK: - Opening

    @Test func aDownloadUsesEPSV() async throws {
        try await playTransfer(retrieve + "D: hello\nD: close\nS: 226 Done" + transferPWD) { session in
            let source = try await session.download("RETR", name)
            #expect(try await source.read(upTo: 2) == Data("he".utf8))
            #expect(try await readAll(source) == Array("llo\r\n".utf8))
            #expect(try await source.read(upTo: 1) == nil)
            await source.close()
            try await expectInStep(session)
        }
    }

    @Test func aCommandWithoutAnArgumentIsSentAlone() async throws {
        try await playTransfer(passive + "C: LIST\nS: 150 Opening\nD: close\nS: 226 Done") { session in
            let listing = try await session.download("LIST")
            #expect(try await readAll(listing).isEmpty)
        }
    }

    /// 192.0.2.1 leads nowhere and 10.0.0.1 is private. The second transfer does not try EPSV again.
    @Test func theAddressInAPASVReplyIsIgnored() async throws {
        let received = try await playTransfer(
            """
            C: EPSV
            S: 500 Unknown command
            C: PASV
            S: 227 Entering Passive Mode (10,0,0,1,{p1,p2})
            C: STOR a
            S: 150 Go on
            R: 5
            R: end
            S: 226 Done
            C: PASV
            S: 227 Entering Passive Mode (192,0,2,1,{p1,p2})
            C: RETR a
            S: 150 Opening
            D: hello
            D: close
            S: 226 Done
            """
        ) { session in
            let sink = try await session.upload("STOR", name)
            try await sink.write(hello)
            try await sink.finish()
            #expect(try await readAll(session.download("RETR", name)) == Array("hello\r\n".utf8))
        }
        #expect(received == Array(hello))
    }

    @Test func aRefusedPASVLeavesTheSessionUsable() async throws {
        try await playTransfer("C: EPSV\nS: 500 No\nC: PASV\nS: 502 No" + transferPWD) { session in
            await #expect(throws: VFSError.unsupported(operation: "PASV")) {
                _ = try await session.download("RETR", name)
            }
            try await expectInStep(session)
        }
    }

    @Test(arguments: [
        "C: EPSV\nS: 229 Entering (|||80|)",
        "C: EPSV\nS: 500 No\nC: PASV\nS: 227 Entering (127,0,0,1,0,80)",
    ])
    func aPortBelow1024IsRefused(script: String) async throws {
        try await playTransfer(script) { session in
            await #expect(
                throws: VFSError.protocolViolation(detail: "no usable port in the reply to PASV or EPSV")
            ) { _ = try await session.download("RETR", name) }
        }
    }

    @Test func aRefusedDataConnectionLeavesTheSessionUsable() async throws {
        // The kernel gives this port to nobody, unlike one that was just closed. A lower one is not accepted.
        try await playTransfer("C: EPSV\nS: 229 Entering (|||1024|)\n" + transferPWD) { session in
            await #expect(throws: VFSError.connectionRefused) { _ = try await session.download("RETR", name) }
            try await expectInStep(session)
        }
    }

    @Test func aRefusedTransferLeavesTheSessionUsable() async throws {
        try await playTransfer(passive + "C: RETR a\nS: 550 No such file\nR: end" + transferPWD) { session in
            await #expect(throws: VFSError.other(domain: "ftp", code: 550, message: "No such file")) {
                _ = try await session.download("RETR", name)
            }
            try await expectInStep(session)
        }
    }

    @Test func cancellingBeforeTheFirstReplyLosesTheSession() async throws {
        let server = try transferServer(passive + "C: RETR {client}\nD: read")
        let session = try await transferSession(port: server.port)
        // The name makes the server dial this listener, which shows that it has read the command.
        let listener = try LoopbackSocket.listen()
        let name = Array("127,0,0,1,\(listener.port / 256),\(listener.port % 256)".utf8)
        let task = Task { _ = try await session.download("RETR", name) }
        _ = try await onDedicatedThread { try listener.accept(deadline: .now + .seconds(10)) }
        let time = try await ContinuousClock().measure {
            task.cancel()
            await #expect(throws: VFSError.cancelled) { try await task.value }
            try await server.finish()
        }
        #expect(time < .seconds(1))
        await #expect(throws: VFSError.connectionLost) { _ = try await session.command(CommandLine("PWD")) }
    }

    @Test(arguments: ["a\r\nDELE b", "a\n", "\r"])
    func aLineBreakInTheArgumentSendsNothing(argument: String) async throws {
        try await playTransfer("C: PWD\nS: 257 \"/\"") { session in
            await #expect(throws: VFSError.nameInvalid(argument)) {
                _ = try await session.download("RETR", Array(argument.utf8))
            }
            await #expect(throws: VFSError.nameInvalid(argument)) {
                _ = try await session.upload("STOR", Array(argument.utf8))
            }
            try await expectInStep(session)
        }
    }

    /// Between two control connections, or after a login that failed. The other tests of FTPS are in SecureTransferTests.
    @Test(arguments: [FTPDataMode.passive, .active])
    func withoutTLSAnFTPSSessionOpensNothing(mode: FTPDataMode) async throws {
        let server = try FTPSTransferServer(refusesLogin: { $0 == 1 }, answer: { _, _ in .init() })
        try await server.run { server in
            try await withSecureSession(server, mode: mode) { session in
                try await session.takeTurn()
                await #expect(throws: VFSError.authenticationFailed(reason: "Login incorrect")) {
                    try await session.reconnect()
                }
                await session.endTurn()
                let commands = server.commands
                await #expect(throws: VFSError.connectionLost) { _ = try await session.download("RETR", name) }
                await #expect(throws: VFSError.connectionLost) { _ = try await session.upload("STOR", name) }
                #expect(await !session.isWaitingForReply)
                #expect(server.commands == commands)
                #expect(server.openedDataConnections == 0)
            }
        }
    }

    // MARK: - The end of a download

    @Test(arguments: [
        ("426 Aborted", VFSError.connectionLost),
        ("451 Disk error", .other(domain: "ftp", code: 451, message: "Disk error")),
    ])
    func aRefusalAfterTheDataIsAnError(reply: String, error: VFSError) async throws {
        try await playTransfer(retrieve + "D: hello\nD: close\nS[delay=100]: \(reply)" + transferPWD) { session in
            let source = try await session.download("RETR", name)
            for _ in 1...2 { await #expect(throws: error) { _ = try await readAll(source) } }
            await source.close()
            try await expectInStep(session)
        }
    }

    @Test func aFinalReplyBeforeTheLastByteDoesNotCutTheData() async throws {
        try await playTransfer(retrieve + "D: hello\nS: 226 Done\nD[delay=200]: world\nD: close") { session in
            let source = try await session.download("RETR", name)
            #expect(try await readAll(source) == Array("hello\r\nworld\r\n".utf8))
        }
    }

    /// So a transfer that goes on later starts there, and not before what had arrived.
    @Test func aRefusalDoesNotCutTheData() async throws {
        try await playTransfer(
            retrieve + "D: hello\nS: 426 Aborted\nD[delay=200]: world\nD: close" + transferPWD
        ) { session in
            let source = try await session.download("RETR", name)
            var received = Data()
            await #expect(throws: VFSError.connectionLost) {
                while let piece = try await source.read(upTo: 100) { received += piece }
            }
            #expect(received == Data("hello\r\nworld\r\n".utf8))
            try await expectInStep(session)
        }
    }

    /// The server never closes the data connection. The reason is that of its reply all the same.
    @Test func aRefusalWithoutAnEndOfTheDataEndsTheWait() async throws {
        let clock = ManualClock()
        try await playTransfer(
            retrieve + "D: hello\nS: 451 Disk error\nR: end" + transferPWD, keepsAlive: false,
            limits: FTPTimeLimits(keepAlive: .seconds(600)), clock: clock
        ) { session in
            let source = try await session.download("RETR", name)
            #expect(try await source.read(upTo: 100)?.count == 7)
            try await waitUntil { await !session.isWaitingForReply }
            await #expect(throws: VFSError.other(domain: "ftp", code: 451, message: "Disk error")) {
                // Two looks at most, each after 10 s. A data stall needs 60 s.
                let ended = Recorder<Void>()
                let reading = Task {
                    defer { ended.append(()) }
                    return try await source.read(upTo: 100)
                }
                var looks = 0
                while ended.values.isEmpty, looks < 5 {
                    // With the 60 s of the read, or it is the limit of `abandon`, which begins for a moment when the read
                    // has ended, and would close the control connection.
                    if clock.sleeps.contains(.seconds(10)), clock.sleeps.contains(.seconds(60)) {
                        clock.advance(by: .seconds(10))
                        looks += 1
                    }
                    try await Task.sleep(for: .milliseconds(10))
                }
                _ = try await reading.value
            }
            try await expectInStep(session)
        }
    }

    @Test func aDownloadWithoutAFinalReplyTimesOut() async throws {
        let clock = ManualClock()
        try await playTransfer(retrieve + "D: hello\nD: close", keepsAlive: false, limits: onlyReply, clock: clock) {
            session in
            let source = try await session.download("RETR", name)
            await #expect(throws: VFSError.timedOut) {
                _ = try await running(clock, by: .seconds(30)) { _ = try await readAll(source) }
            }
            await #expect(throws: VFSError.timedOut) { _ = try await source.read(upTo: 1) }
            await #expect(throws: VFSError.timedOut) { _ = try await session.command(CommandLine("PWD")) }
        }
    }

    @Test func aLostControlConnectionEndsTheData() async throws {
        let clock = ManualClock()
        // The server closes only after the first bytes have been read.
        try await playTransfer(retrieve + "D: hello\nC: NOOP\nS: close\nR: end", clock: clock) { session in
            let source = try await session.download("RETR", name)
            #expect(try await source.read(upTo: 100)?.count == 7)
            await clock.waitForSleeper()
            clock.advance(by: .seconds(30))
            await #expect(throws: VFSError.connectionLost) { _ = try await readAll(source) }
        }
    }

    /// The server can keep the offset of a `REST`, and the next download would miss its first bytes.
    @Test func aCancelAfterRESTEndsTheSession() async throws {
        let clock = CancellingClock()
        try await playTransfer(passive + "C: REST 3\nS: 350 OK", clock: clock) { session in
            await #expect(throws: VFSError.cancelled) {
                try await Task {
                    // Two each for `EPSV`, the data connection and `REST`.
                    clock.cancelThisTask(atReading: 6)
                    _ = try await session.download("RETR", name, after: [FTPCommand("REST", Array("3".utf8))])
                }.value
            }
            await #expect(throws: VFSError.connectionLost) { _ = try await session.command(CommandLine("PWD")) }
        }
    }

    // MARK: - The end of an upload

    @Test func anUploadIsCompleteOnlyAfter226() async throws {
        let received = try await playTransfer(store + "R: 5\nR: end\nS[delay=300]: 226 Done" + transferPWD) {
            session in
            let sink = try await session.upload("STOR", name)
            try await sink.write(hello)
            let time = try await ContinuousClock().measure { try await sink.finish() }
            #expect(time > .milliseconds(200))
            // Too late to do any harm.
            await sink.abort()
            try await expectInStep(session)
        }
        #expect(received == Array(hello))
    }

    @Test func anUploadWithoutAFinalReplyTimesOut() async throws {
        let clock = ManualClock()
        try await playTransfer(store + "R: 5\nR: end", keepsAlive: false, limits: onlyReply, clock: clock) { session in
            let sink = try await session.upload("STOR", name)
            try await sink.write(hello)
            await #expect(throws: VFSError.timedOut) {
                try await running(clock, by: .seconds(30)) { try await sink.finish() }
            }
            await #expect(throws: VFSError.timedOut) { _ = try await session.command(CommandLine("PWD")) }
        }
    }

    /// The kernel takes several MiB, so a client that closes too early would lose the rest.
    @Test func anUploadToASlowServerArrivesWhole() async throws {
        let content = transferPattern(32 << 20)
        let received = try await playTransfer(
            store + "R[delay=5]: \(content.count)\nR: end\nS: 226 Done"
        ) { session in
            let sink = try await session.upload("STOR", name)
            for start in stride(from: 0, to: content.count, by: 1 << 20) {
                try await sink.write(Data(content[start..<start + 1 << 20]))
            }
            try await sink.finish()
        }
        #expect(received == content)
    }

    @Test func aSuccessBeforeTheEndOfTheUploadIsAFailure() async throws {
        try await playTransfer(store + "R: 5\nS: 226 Done\nR: end" + transferPWD) { session in
            let sink = try await session.upload("STOR", name)
            try await sink.write(hello)
            try await waitUntil { await !session.isWaitingForReply }
            await #expect(throws: VFSError.connectionLost) { try await sink.finish() }
            try await expectInStep(session)
        }
    }

    @Test func aRefusalInTheMiddleEndsTheUpload() async throws {
        try await playTransfer(store + "R: 5\nS: 552 Quota\nR: end" + transferPWD) { session in
            let sink = try await session.upload("STOR", name)
            try await sink.write(hello)
            try await waitUntil { await !session.isWaitingForReply }
            await #expect(throws: VFSError.quotaExceeded) { try await sink.write(hello) }
            await #expect(throws: VFSError.quotaExceeded) { try await sink.write(hello) }
            await #expect(throws: VFSError.quotaExceeded) { try await sink.finish() }
            await sink.abort()
            try await expectInStep(session)
        }
    }

    /// The data connection breaks before the server says why.
    @Test func theReasonOfTheServerIsPreferredToALostConnection() async throws {
        try await playTransfer(store + "R: 5\nD: abort\nS[delay=300]: 552 Quota" + transferPWD) { session in
            let sink = try await session.upload("STOR", name)
            await #expect(throws: VFSError.quotaExceeded) {
                while true { try await sink.write(hello) }
            }
            await #expect(throws: VFSError.quotaExceeded) { try await sink.finish() }
            try await expectInStep(session)
        }
    }

    // MARK: - Giving up

    @Test(arguments: ["426 Aborted", "226 Done"])
    func closeAbandonsADownload(late: String) async throws {
        try await playTransfer(retrieve + "D: hello\nR: end\nS[delay=100]: \(late)" + transferPWD) { session in
            let source = try await session.download("RETR", name)
            #expect(try await source.read(upTo: 100)?.count == 7)
            await source.close()
            try await expectInStep(session)
            await #expect(throws: VFSError.cancelled) { _ = try await source.read(upTo: 1) }
        }
    }

    @Test(arguments: ["426 Aborted", "226 Done"])
    func abortAbandonsAnUpload(late: String) async throws {
        let received = try await playTransfer(store + "R: 5\nR: end\nS[delay=100]: \(late)" + transferPWD) { session in
            let sink = try await session.upload("STOR", name)
            try await sink.write(hello)
            await sink.abort()
            try await expectInStep(session)
            await #expect(throws: VFSError.cancelled) { try await sink.write(hello) }
            await #expect(throws: VFSError.cancelled) { try await sink.finish() }
        }
        #expect(received == Array(hello))
    }

    @Test func abortWithoutAReplyLosesTheSession() async throws {
        let clock = ManualClock()
        try await playTransfer(store + "R: 5\nR: end", keepsAlive: false, clock: clock) { session in
            let sink = try await session.upload("STOR", name)
            try await sink.write(hello)
            let aborting = Task { await sink.abort() }
            await clock.waitForSleeper()
            clock.advance(by: .seconds(9))
            #expect(await session.isWaitingForReply)
            clock.advance(by: .seconds(1))
            await aborting.value
            await #expect(throws: VFSError.connectionLost) { _ = try await session.command(CommandLine("PWD")) }
        }
    }

    /// The turn must come back, or every later command would wait for ever.
    @Test func aTransferThatIsDroppedIsAbandoned() async throws {
        let end = "R: end\nS: 426 Aborted" + transferPWD
        try await playTransfer(retrieve + end + "\n" + store + end) { session in
            _ = try await session.download("RETR", name)
            try await expectInStep(session)
            _ = try await session.upload("STOR", name)
            try await expectInStep(session)
        }
    }

    /// The first one goes on.
    @Test func aSecondReadAtTheSameTimeIsRefused() async throws {
        let clock = ManualClock()
        let listener = try LoopbackSocket.listen()
        try await playTransfer(
            announcing(listener) + "C: RETR a\nS: 150 Opening\nS: 226 Done", keepsAlive: false, clock: clock
        ) { session in
            let source = try await session.download("RETR", name)
            let first = Task { try await source.read(upTo: 100) }
            // The keep-alive of the session, which is idle after the 226, and the limit of the first read.
            await clock.waitForSleepers(2)
            await #expect(throws: VFSError.other(domain: "ftp", code: 0, message: "two reads at once")) {
                _ = try await source.read(upTo: 100)
            }
            try await onDedicatedThread { [hello] in
                let data = try listener.accept(deadline: .now + .seconds(5))
                try data.write(Array(hello), deadline: .now + .seconds(5))
                data.close()
            }
            #expect(try await first.value == hello)
            #expect(try await source.read(upTo: 100) == nil)
        }
    }

    // MARK: - Cancellation

    @Test func cancellingAWaitingDownloadKeepsTheSession() async throws {
        try await cancelAWaitingDownload(passive, mode: .passive)
    }

    @Test(arguments: [false, true])
    func cancellingAWaitingUploadKeepsTheSession(inFinish: Bool) async throws {
        try await cancelAWaitingUpload(passive, mode: .passive, inFinish: inFinish)
    }

    @Test func cancellingADownloadInFlightLosesTheSession() async throws {
        try await cancelADownloadInFlight(passive, mode: .passive)
    }

    @Test func cancellingAnUploadInFlightLosesTheSession() async throws {
        try await cancelAnUploadInFlight(passive, mode: .passive)
    }

    /// The server has not taken all that was written. What it gets in the end is the beginning of the file.
    @Test func whatACancelledUploadLeavesHasNoGap() async throws {
        let content = transferPattern(32 << 20)
        let listener = try LoopbackSocket.listen()
        try await playTransfer(announcing(listener) + "C: STOR a\nS: 150 Go on") { session in
            let sink = try await session.upload("STOR", name)
            let writing = Task {
                for start in stride(from: 0, to: content.count, by: 1 << 20) {
                    try await sink.write(Data(content[start..<start + 1 << 20]))
                }
            }
            let (data, first) = try await onDedicatedThread {
                let data = try listener.accept(deadline: .now + .seconds(5))
                return (data, try data.read(deadline: .now + .seconds(5)))
            }
            writing.cancel()
            await #expect(throws: VFSError.cancelled) { try await writing.value }
            await #expect(throws: VFSError.cancelled) { try await sink.write(hello) }
            let received = try await onDedicatedThread {
                var bytes = first
                while case let piece = try data.read(upTo: 1 << 16, deadline: .now + .seconds(1)), !piece.isEmpty {
                    bytes += piece
                }
                return bytes
            }
            #expect(received.count < content.count)
            #expect(received == Array(content.prefix(received.count)))
        }
    }

    /// The file may be complete, but the caller no longer waits for the reply.
    @Test func cancellingTheWaitForTheFinalReplyKeepsTheSession() async throws {
        let clock = ManualClock()
        var limits = FTPTimeLimits()
        limits.keepAlive = .seconds(5)
        let listener = try LoopbackSocket.listen()
        // The final reply comes only when the client has given up.
        let script = announcing(listener) + "C: STOR a\nS: 150 Go on\nC: NOOP\nS: 226 Done\nS: 200 Zzz" + transferPWD
        try await playTransfer(script, limits: limits, clock: clock) { session in
            let sink = try await session.upload("STOR", name)
            try await sink.write(hello)
            let finishing = Task { try await sink.finish() }
            let received = try await onDedicatedThread {
                let data = try listener.accept(deadline: .now + .seconds(5))
                var bytes: [UInt8] = []
                while case let piece = try data.read(deadline: .now + .seconds(5)), !piece.isEmpty { bytes += piece }
                return bytes
            }
            #expect(received == Array(hello))
            finishing.cancel()
            await #expect(throws: VFSError.cancelled) { try await finishing.value }
            #expect(await session.isWaitingForReply)
            // The keep-alive and the limit of a transfer that was given up.
            await clock.waitForSleepers(2)
            clock.advance(by: .seconds(5))
            try await expectInStep(session)
            await #expect(throws: VFSError.cancelled) { try await sink.finish() }
        }
    }

    // MARK: - Time

    @Test func aDownloadWithoutDataStalls() async throws {
        let clock = ManualClock()
        try await playTransfer(retrieve + "R: end\nS: 426 Aborted" + transferPWD, keepsAlive: false, clock: clock) {
            session in
            let source = try await session.download("RETR", name)
            // A slow caller does not count.
            clock.advance(by: .seconds(100))
            let reading = Task { try await source.read(upTo: 1) }
            await clock.waitForSleeper()
            clock.advance(by: .seconds(59))
            #expect(clock.sleeperCount == 1)
            clock.advance(by: .seconds(1))
            await #expect(throws: VFSError.timedOut) { _ = try await reading.value }
            try await expectInStep(session)
        }
    }

    @Test func anUploadThatTheServerDoesNotTakeStalls() async throws {
        let clock = ManualClock()
        try await playTransfer(store, keepsAlive: false, clock: clock) { session in
            let sink = try await session.upload("STOR", name)
            let written = Mutex(0)
            let writing = Task {
                while true {
                    try await sink.write(Data(count: 64 * 1024))
                    written.withLock { $0 += 1 }
                }
            }
            // Until the kernel takes no more.
            var before = -1
            while case let now = written.withLock({ $0 }), now != before {
                before = now
                try await Task.sleep(for: .milliseconds(300))
            }
            #expect(clock.sleeperCount == 1)
            clock.advance(by: .seconds(60))
            await #expect(throws: VFSError.timedOut) { try await writing.value }
            await clock.waitForSleeper()
            clock.advance(by: .seconds(10))
            await #expect(throws: VFSError.connectionLost) { _ = try await session.command(CommandLine("PWD")) }
        }
    }

    @Test func aTransferSendsNOOP() async throws {
        let clock = ManualClock()
        try await playTransfer(
            retrieve + """
                C: NOOP
                S: 200 Zzz
                C: NOOP
                D: hello
                D: close
                S: 226 Done
                S: 200 Zzz
                """ + transferPWD, clock: clock
        ) { session in
            let source = try await session.download("RETR", name)
            for _ in 1...2 {
                await clock.waitForSleeper()
                clock.advance(by: .seconds(30))
            }
            #expect(try await readAll(source) == Array("hello\r\n".utf8))
            try await expectInStep(session)
        }
    }

    /// An upload, because it cannot end before the time has passed. An idle session sends NOOP in any case.
    @Test func withoutTheOptionATransferSendsNoNOOP() async throws {
        let clock = ManualClock()
        try await playTransfer(
            store + "R: 5\nR: end\nS: 226 Done" + transferPWD, keepsAlive: false, clock: clock
        ) { session in
            let sink = try await session.upload("STOR", name)
            #expect(clock.sleeperCount == 0)
            clock.advance(by: .seconds(90))
            try await sink.write(hello)
            try await sink.finish()
            try await expectInStep(session)
        }
    }

    @Test func aSecondCommandWaitsForTheEndOfTheTransfer() async throws {
        try await playTransfer(retrieve + "D: hello\nD: close\nS[delay=100]: 226 Done" + transferPWD) { session in
            let source = try await session.download("RETR", name)
            let second = Task { try await expectInStep(session) }
            try await waitUntil { await session.waitingCommands == 1 }
            _ = try await readAll(source)
            try await second.value
        }
    }

    // MARK: - Helpers

    /// Only the reply limit can run out.
    private var onlyReply: FTPTimeLimits {
        let never = Duration.seconds(1_000_000)
        return FTPTimeLimits(connect: never, login: never, keepAlive: never, dataStall: never, abort: never)
    }

    /// The reply to EPSV that sends the data connection to a socket of the test.
    private func announcing(_ listener: LoopbackSocket) -> String {
        "C: EPSV\nS: 229 Entering (|||\(listener.port)|)\n"
    }

    /// Lets the time pass while `body` runs.
    private func running(
        _ clock: ManualClock, by step: Duration, _ body: @escaping @Sendable () async throws -> Void
    ) async throws {
        let isDone = Flag()
        let task = Task {
            defer { isDone.set() }
            try await body()
        }
        while !isDone.isSet {
            try await Task.sleep(for: .milliseconds(20))
            clock.advance(by: step)
        }
        try await task.value
    }
}

/// Cancels a task when that task reads the time, which is between two commands.
private final class CancellingClock: Clock {
    private let state = Mutex((task: 0, left: 0))

    func cancelThisTask(atReading count: Int) {
        let task = withUnsafeCurrentTask { $0.hashValue }
        state.withLock { $0 = (task, count) }
    }

    var now: SuspendingClock.Instant {
        withUnsafeCurrentTask { task in
            let isDue = state.withLock { state in
                guard state.task == task.hashValue else { return false }
                state.left -= 1
                return state.left == 0
            }
            if isDue { task?.cancel() }
        }
        return SuspendingClock().now
    }
    var minimumResolution: Duration { SuspendingClock().minimumResolution }

    func sleep(until deadline: SuspendingClock.Instant, tolerance: Duration?) async throws {
        try await SuspendingClock().sleep(until: deadline, tolerance: tolerance)
    }
}
