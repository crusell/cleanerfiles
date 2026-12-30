import Foundation
import NIOSSL
import TestSupport
import Testing
import VFS

@testable import FTPBackend

/// A TLS session belongs to one control connection, and a refused one leads to one new control connection and one repeat
/// (protocols.md section 6.2). The server resumes only sessions of the same control connection. Serialised, because some
/// tests measure time and hundreds of cases at once would slow each other down.
@Suite(.tags(.ftp), .serialized, .timeLimit(.minutes(2)))
struct Unit_FTP_SessionOwnership {
    /// More than one piece of an upload.
    private static let content = transferPattern(200_000)

    @Test(arguments: SecureWay.all)
    func eachControlConnectionOffersItsOwnSession(way: SecureWay) async throws {
        let server = try FTPSTransferServer(version: way.version) { _, _ in .init(content: Self.content) }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { first in
                try await withSecureSession(server, mode: way.mode) { second in
                    for count in 1...2 {
                        for session in [first, second] {
                            let received = try await way.transfer(session, Self.content)
                            #expect(received == (way.isUpload ? [] : Self.content))
                            #expect(await session.tls?.resumedConnections == count)
                        }
                    }
                }
            }
            #expect(server.commands.map { $0.count { $0 == way.command } } == [2, 2])
        }
    }

    // MARK: - The first refusal

    @Test(arguments: Case.all, [false, true])
    func aRefusedSessionLeadsToOneNewConnectionAndOneRepeat(refused: Case, endsControl: Bool) async throws {
        let way = refused.way
        let server = try FTPSTransferServer(version: way.version) { control, _ in
            control == 0 ? refused.answer(endsControl: endsControl) : .init(content: Self.content)
        }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                let received = try await transfer(way, session, server, Self.content)
                #expect(received == (way.isUpload ? [] : Self.content))
                #expect(await session.tls?.resumedConnections == 1)
                try await expectInStep(session)
                #expect(await !session.isWaitingForReply)
                try await waitUntil { server.closedDataConnections == server.openedDataConnections }
            }
            #expect(server.commands.map { $0.count { $0 == way.command } } == [1, 1])
            #expect(server.commands.last?.starts(with: ["USER demo", "PASS secret", "PBSZ 0", "PROT P"]) == true)
            expectUploads(server, way.isUpload ? [Self.content] : [])
        }
    }

    /// The new control connection knows nothing of what the old one was told.
    @Test(arguments: Case.all)
    func aRepeatSendsThePreparationsAgain(refused: Case) async throws {
        let way = refused.way
        let server = try FTPSTransferServer(version: way.version) { control, _ in
            control == 0 ? refused.answer() : .init(content: Self.content)
        }
        let folder = [FTPCommand("CWD", Array("/d".utf8))]
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                if way.isUpload {
                    let sink = try await session.upload("STOR", Array("a".utf8), after: folder)
                    // Data that was sent before the refusal would rule out the repeat.
                    try await waitUntil {
                        if server.commands.count == 2 { return true }
                        return await !session.isWaitingForReply
                    }
                    try await sink.write(Data(Self.content))
                    try await sink.finish()
                } else {
                    let source = try await session.download("RETR", Array("a".utf8), after: folder)
                    #expect(try await readAll(source) == Self.content)
                }
            }
            for commands in server.commands {
                let index = try #require(commands.firstIndex(of: way.command))
                #expect(commands[index - 1] == "CWD /d")
            }
            #expect(server.commands.count == 2)
        }
    }

    @Test(arguments: Case.all.filter(\.way.isUpload))
    func anEmptyUploadIsRepeated(refused: Case) async throws {
        let way = refused.way
        let server = try FTPSTransferServer(version: way.version) { control, _ in
            control == 0 ? refused.answer() : .init()
        }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                try await way.transfer(session, [])
                try await expectInStep(session)
            }
            #expect(server.commands.map { $0.count { $0 == way.command } } == [1, 1])
            // The refused one can have ended in order too.
            #expect(server.uploads.last == .init(bytes: [], endedInOrder: true))
        }
    }

    /// vsftpd says 150 first and 522 after the handshake.
    @Test(arguments: SecureWay.all, [Data(), Data(Self.content)])
    func aRefusalAfterTheTransferHasOpenedIsRepeated(way: SecureWay, data: Data) async throws {
        let isOpen = Flag()
        let server = try FTPSTransferServer(version: way.version) { control, _ in
            control == 0
                ? .init(waitsFor: isOpen, takesOnly: 0, last: "522 Session reuse required")
                : .init(content: Array(data))
        }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                let opened = try await Opened(way, session)
                #expect(server.commands.count == 1)
                isOpen.set()
                // The 522 has then ended the data connection and given the turn back.
                try await waitUntil { await !session.isWaitingForReply }
                #expect(server.commands.count == 1)
                #expect(try await opened.complete(data) == (way.isUpload ? [] : Array(data)))
                try await expectInStep(session)
            }
            #expect(server.commands.map { $0.count { $0 == way.command } } == [1, 1])
            expectUploads(server, way.isUpload ? [Array(data)] : [])
        }
    }

    @Test(arguments: SecureWay.all)
    func aWaitingCommandGetsItsTurnOnce(way: SecureWay) async throws {
        let isOpen = Flag()
        let server = try FTPSTransferServer(version: way.version) { control, _ in
            control == 0
                ? .init(waitsFor: isOpen, takesOnly: 0, last: "522 Session reuse required")
                : .init(content: Self.content)
        }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                let opened = try await Opened(way, session)
                let waiting = Task { try await session.command(CommandLine("NOOP")) }
                try await waitUntil { await session.waitingCommands == 1 }
                isOpen.set()
                #expect(try await waiting.value.code == 200)
                try await waitUntil { await !session.isWaitingForReply }
                try await opened.complete(Data(Self.content))
                try await expectInStep(session)
                #expect(await !session.isWaitingForReply)
                #expect(await session.waitingCommands == 0)
            }
            #expect(server.commands.count == 2)
            #expect(server.commands.joined().count { $0 == "NOOP" } == 1)
        }
    }

    // MARK: - The second refusal

    @Test(arguments: Case.all, [false, true])
    func aSecondRefusalIsTheErrorOfTheReply(refused: Case, endsControl: Bool) async throws {
        let way = refused.way
        let server = try FTPSTransferServer(version: way.version) { control, _ in
            refused.answer(endsControl: endsControl && control == 1)
        }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                await #expect(throws: refused.refusal.secondError) {
                    try await transfer(way, session, server, Self.content)
                }
                if endsControl {
                    for _ in 1...2 {
                        await #expect(throws: VFSError.connectionLost) {
                            _ = try await session.command(CommandLine("PWD"))
                        }
                    }
                    await #expect(throws: VFSError.connectionLost) { try await way.transfer(session, []) }
                } else {
                    try await expectInStep(session)
                }
                #expect(await !session.isWaitingForReply)
            }
            #expect(server.commands.map { $0.count { $0 == way.command } } == [1, 1])
        }
    }

    /// 421 ends the control connection, so there is no reply to show.
    @Test(arguments: SecureWay.all)
    func anAlertWithoutAReplyIsRepeatedToo(way: SecureWay) async throws {
        let server = try FTPSTransferServer(version: way.version) { _, _ in
            .init(handshake: .alert, last: "421 Bye", endsControl: true)
        }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                await #expect(throws: VFSError.other(domain: "tls", code: 0, message: "TLS handshake failed")) {
                    try await way.transfer(session, [])
                }
            }
            #expect(server.commands.map { $0.count { $0 == way.command } } == [1, 1])
        }
    }

    @Test(arguments: SecureWay.all)
    func aRefusedLoginOnTheNewConnectionIsReported(way: SecureWay) async throws {
        let server = try FTPSTransferServer(
            version: way.version, refusesLogin: { $0 == 1 },
            answer: { _, _ in .init(takesOnly: 0, last: "522 Session reuse required") })
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                await #expect(throws: VFSError.authenticationFailed(reason: "Login incorrect")) {
                    try await transfer(way, session, server, Self.content)
                }
                await #expect(throws: VFSError.connectionLost) { _ = try await session.command(CommandLine("PWD")) }
                #expect(await !session.isWaitingForReply)
            }
            #expect(server.commands.count == 2)
        }
    }

    // MARK: - No repeat

    /// The connection ends, or the next try would offer the same session again.
    @Test(arguments: SecureWay.uploads, ["522 Session reuse required", "425 No session"])
    func anUploadThatHasSentDataIsNotRepeated(way: SecureWay, last: String) async throws {
        let server = try FTPSTransferServer(version: way.version) { _, _ in .init(takesOnly: 1, last: last) }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                await #expect(throws: VFSError.connectionLost) { try await way.transfer(session, Self.content) }
                await #expect(throws: VFSError.connectionLost) { _ = try await session.command(CommandLine("PWD")) }
                #expect(await !session.isWaitingForReply)
            }
            #expect(server.commands.count == 1)
            #expect(server.commands[0].last == way.command)
        }
    }

    @Test(arguments: SecureWay.downloads)
    func aDownloadThatHasReceivedDataIsNotRepeated(way: SecureWay) async throws {
        let refused = VFSError.other(domain: "ftp", code: 522, message: "Session reuse required")
        let server = try FTPSTransferServer(version: way.version) { _, transfer in
            .init(
                content: Self.content, last: transfer == 0 ? "522 Session reuse required" : "425 No session",
                refusesAfterContent: true)
        }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                for error in [refused, .connectionLost] {
                    await #expect(throws: error) { try await way.transfer(session, []) }
                }
                try await expectInStep(session)
            }
            #expect(server.commands.count == 1)
        }
    }

    /// A server can stop an upload with an alert for another reason, which its reply tells.
    @Test(arguments: [
        (nil, true), (425, true), (426, true), (522, true), (451, false), (452, false), (550, false), (552, false),
    ])
    func anAlertAfterDataDoesNotHideTheReply(code: Int?, isRefusal: Bool) {
        let state = DataConnection.State(isConnected: true, hasCarriedData: true, hasAlert: true)
        #expect(FTPSession.hasRefusedSession(code, .upload, state) == isRefusal)
        #expect(!FTPSession.hasRefusedSession(code, .download, state))
        #expect(FTPSession.hasRefusedSession(code, .upload, .init(isConnected: true, hasAlert: true)))
    }

    /// The server has neither MLST nor SIZE, so a listing tells the size. Without it a file that was cut short would count
    /// as complete.
    @Test(arguments: [false, true])
    func anUploadFailsWithoutTheListingForItsSize(isCertificate: Bool) async throws {
        let server = try FTPSTransferServer { control, transfer in
            if control == 0, transfer == 0 { return .init() }
            return isCertificate
                ? .init(usesOtherCertificate: true) : .init(takesOnly: 0, last: "522 Session reuse required")
        }
        try await server.run { server in
            try await withSecureSession(server) { session in
                let files = FTPFileSystem(id: .connection(UUID()), session: session)
                let error = await #expect(throws: VFSError.self) {
                    let sink = try await files.openWrite(path("a"), options: WriteOptions(mode: .truncate))
                    try await sink.write(Data("hello".utf8))
                    try await sink.finish()
                }
                #expect(
                    error
                        == (isCertificate
                            ? .certificateRejected(reason: "the data connection has another certificate")
                            : .other(domain: "ftp", code: 522, message: "Session reuse required")))
            }
            #expect(server.uploads.map(\.endedInOrder) == [true])
        }
    }

    /// The server could not dial, which has nothing to do with TLS.
    @Test(arguments: SecureWay.all.filter { $0.mode == .active })
    func a425BeforeTheDataConnectionIsNoRefusedSession(way: SecureWay) async throws {
        let server = try FTPSTransferServer(version: way.version) { _, _ in .init(first: "425 Cannot connect") }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                await #expect(throws: VFSError.connectionLost) { try await way.transfer(session, []) }
                try await expectInStep(session)
            }
            #expect(server.commands.count == 1)
        }
    }

    /// There it is about the kind of address (RFC 2428).
    @Test func a522ToAnAddressCommandIsNoRefusedSession() async throws {
        let server = FTPSServer { ["EPSV", "PASV"].contains($1) ? .reply("522 Use (1)") : nil }
        try await server.run(isImplicit: false) { tls in
            let session = try await logIn(.ftpsExplicit, to: tls)
            await #expect(throws: VFSError.other(domain: "ftp", code: 522, message: "Use (1)")) {
                _ = try await session.download("RETR", Array("a".utf8))
            }
            await session.disconnect()
        }
        #expect(server.linesByConnection.count == 1)
    }

    @Test(arguments: [
        ("425 No session", VFSError.connectionLost), ("522 No", .other(domain: "ftp", code: 522, message: "No")),
    ])
    func withoutTLSNothingIsRepeated(reply: String, error: VFSError) async throws {
        try await playTransfer(
            "C: EPSV\nS: 229 Entering Extended Passive Mode (|||{dataport}|)\nC: RETR a\nS: \(reply)" + transferPWD
        ) { session in
            await #expect(throws: error) { _ = try await session.download("RETR", Array("a".utf8)) }
            try await expectInStep(session)
        }
    }

    // MARK: - The end of a repeat

    @Test(arguments: Stage.allCases.flatMap { stage in SecureWay.all.map { (stage, $0) } }, [false, true])
    func endingARepeatIsPromptAndSendsNothingMore(at: (stage: Stage, way: SecureWay), isCancelled: Bool) async throws {
        let (stage, way) = at
        let isOpen = Flag()
        let clock = ManualClock()
        let server = try FTPSTransferServer(
            version: way.version, ignoresLogin: { stage == .login && $0 == 1 },
            answer: { control, transfer in
                control == 0 && transfer == 0
                    ? .init(waitsFor: isOpen, takesOnly: 0, last: "522 Session reuse required")
                    : .init(handshake: .silent)
            })
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode, clock: clock) { session in
                let opened = try await Opened(way, session)
                // Has the turn when the repeat wants it.
                let other = Task { [stage] in
                    if stage == .turn { _ = try await session.download("LIST") }
                }
                if stage == .turn { try await waitUntil { await session.waitingCommands == 1 } }
                isOpen.set()
                if stage == .turn {
                    try await waitUntil { server.commands[0].last == "LIST" }
                } else {
                    try await waitUntil { await !session.isWaitingForReply }
                }
                let running = Task { try await opened.complete(Data(Self.content)) }
                switch stage {
                case .turn: try await waitUntil { await session.waitingCommands == 1 }
                case .login:
                    try await waitUntil { server.commands.count == 2 && server.commands[1].last == "PASS secret" }
                case .handshake:
                    try await waitUntil { server.openedDataConnections == 2 && server.commands[1].last == way.command }
                }

                // The keep-alive, which starts after the first reply, and the limit of the handshake. Before that reply an
                // end costs the control connection.
                if stage != .login { await clock.waitForSleepers(2) }

                let time = await ContinuousClock().measure {
                    if isCancelled { running.cancel() } else { await opened.end() }
                    await #expect(throws: VFSError.cancelled) { try await running.value }
                }
                #expect(time < .seconds(1))
                // The turn is free now, and a repeat that goes on would take it.
                other.cancel()
                _ = await other.result
                try await waitUntil { await !session.isWaitingForReply }
                if stage == .login {
                    await #expect(throws: VFSError.connectionLost) { _ = try await session.command(CommandLine("PWD")) }
                } else {
                    try await expectInStep(session)
                }
                #expect(server.commands.count == (stage == .turn ? 1 : 2))
                #expect(server.commands.joined().count { $0 == way.command } == (stage == .handshake ? 2 : 1))
                try await waitUntil { server.closedDataConnections == server.openedDataConnections }
            }
            #expect(server.uploads.allSatisfy { $0.bytes.isEmpty && !$0.endedInOrder })
        }
    }

    /// Ends the repeat at any moment, also when its transfer has just opened.
    @Test(arguments: SecureWay.all.filter { $0.version == .tlsv13 && $0.mode == .passive }, 0..<25)
    func endingARepeatAtAnyMomentLeavesNothingOpen(way: SecureWay, step: Int) async throws {
        let isOpen = Flag()
        let server = try FTPSTransferServer(version: way.version) { control, _ in
            control == 0
                ? .init(waitsFor: isOpen, takesOnly: 0, last: "522 Session reuse required")
                : .init(content: Self.content)
        }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                let opened = try await Opened(way, session)
                isOpen.set()
                try await waitUntil { await !session.isWaitingForReply }
                let running = Task { try await opened.complete(Data(Self.content)) }
                try await Task.sleep(for: .microseconds(500 * step))
                await opened.end()
                if case .failure(let error) = await running.result { #expect(error as? VFSError == .cancelled) }
                try await waitUntil { await !session.isWaitingForReply }
                do {
                    try await expectInStep(session)
                } catch {
                    #expect(error as? VFSError == .connectionLost)
                }
                try await waitUntil { server.closedDataConnections == server.openedDataConnections }
            }
            #expect(server.commands.count <= 2)
        }
    }

    // MARK: - Helpers

    /// How a server refuses a session.
    enum Refusal: CaseIterable, Sendable {
        case first522, first425, after522, after425, alert

        /// After the first refusal, and in a repeat.
        var secondError: VFSError {
            switch self {
            case .first522, .after522: .other(domain: "ftp", code: 522, message: "Session reuse required")
            case .first425, .after425: .other(domain: "ftp", code: 425, message: "No session")
            case .alert: .other(domain: "ftp", code: 426, message: "Aborted")
            }
        }
    }

    struct Case: Sendable, CustomTestStringConvertible {
        let way: SecureWay
        let refusal: Refusal

        /// In active mode a server that says 425 at once has not dialled.
        static let all = SecureWay.all.flatMap { way in
            Refusal.allCases.filter { way.mode == .passive || $0 != .first425 }.map { Case(way: way, refusal: $0) }
        }
        var testDescription: String { "\(refusal), \(way.testDescription)" }

        func answer(endsControl: Bool = false) -> FTPSTransferServer.Answer {
            var answer = FTPSTransferServer.Answer(takesOnly: 0, endsControl: endsControl)
            switch refusal {
            case .first522: answer.first = "522 Session reuse required"
            case .first425: answer.first = "425 No session"
            case .after522: answer.last = "522 Session reuse required"
            case .after425: answer.last = "425 No session"
            case .alert:
                answer.handshake = .alert
                // By itself no refused session.
                answer.last = "426 Aborted"
            }
            return answer
        }
    }

    /// Where a repeat is ended: before its turn, before its login or before its data connection is open.
    enum Stage: CaseIterable { case turn, login, handshake }

    /// A download or an upload that has begun.
    private enum Opened: Sendable {
        case source(any ByteSource)
        case sink(any ByteSink)

        init(_ way: SecureWay, _ session: FTPSession) async throws {
            let name = Array("a".utf8)
            self =
                way.isUpload
                ? .sink(try await session.upload("STOR", name)) : .source(try await session.download("RETR", name))
        }

        @discardableResult
        func complete(_ data: Data) async throws -> [UInt8] {
            switch self {
            case .source(let source): return try await readAll(source)
            case .sink(let sink):
                if !data.isEmpty { try await sink.write(data) }
                try await sink.finish()
                return []
            }
        }

        func end() async {
            switch self {
            case .source(let source): await source.close()
            case .sink(let sink): await sink.abort()
            }
        }
    }

    /// A whole transfer. An upload whose first attempt is refused has sent nothing by then: its first write waits for
    /// the refusal, or for the repeat if `upload` has already made it.
    @discardableResult
    private func transfer(
        _ way: SecureWay, _ session: FTPSession, _ server: FTPSTransferServer, _ content: [UInt8]
    ) async throws -> [UInt8] {
        let opened = try await Opened(way, session)
        if way.isUpload {
            try await waitUntil {
                if server.commands.count == 2 { return true }
                return await !session.isWaitingForReply
            }
        }
        return try await opened.complete(Data(content))
    }

    /// The uploads that ended in order. A refused one must not have carried a byte.
    private func expectUploads(_ server: FTPSTransferServer, _ whole: [[UInt8]]) {
        #expect(server.uploads.filter(\.endedInOrder).map(\.bytes) == whole)
        #expect(server.uploads.filter { !$0.endedInOrder }.allSatisfy { $0.bytes.isEmpty })
    }
}
