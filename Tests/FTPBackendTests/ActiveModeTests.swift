import Foundation
import TestSupport
import Testing
import VFS

@testable import FTPBackend

private let active = "C: EPRT {client}\nS: 200 OK\n"
private let retrieve = active + "C: RETR a\nS: 150 Opening\n"
private let store = active + "C: STOR a\nS: 150 Go on\n"

/// What differs from passive mode. Each transcript also proves that the client sends nothing else.
@Suite(.tags(.ftp), .timeLimit(.minutes(1)))
struct Transcript_FTP_ActiveMode {
    private let name = Array("a".utf8)
    private let hello = Data("hello".utf8)

    // MARK: - Transfers

    /// The server dials before or after its first reply.
    @Test(arguments: ["S: 150 Opening\nD: hello\n", "D: hello\nS[delay=100]: 150 Opening\n"])
    func aDownloadUsesEPRT(opening: String) async throws {
        try await playTransfer(
            active + "C: RETR a\n" + opening + "D: close\nS: 226 Done" + transferPWD, mode: .active
        ) { session in
            #expect(try await readAll(session.download("RETR", name)) == Array("hello\r\n".utf8))
            try await expectInStep(session)
        }
    }

    @Test func anUploadIsCompleteOnlyAfter226() async throws {
        let received = try await playTransfer(
            store + "R[delay=100]: 5\nR: end\nS[delay=300]: 226 Done" + transferPWD, mode: .active
        ) { session in
            let sink = try await session.upload("STOR", name)
            try await sink.write(hello)
            let time = try await ContinuousClock().measure { try await sink.finish() }
            #expect(time > .milliseconds(200))
            try await expectInStep(session)
        }
        #expect(received == Array(hello))
    }

    /// The second transfer has a connection of its own and tries EPRT again.
    @Test func aRefusedEPRTIsFollowedByPORT() async throws {
        let received = try await playTransfer(
            """
            C: EPRT {client}
            S: 500 Unknown command
            C: PORT {client}
            S: 200 OK
            C: STOR a
            S: 150 Go on
            R: 5
            R: end
            S: 226 Done

            """ + retrieve + "D: hello\nD: close\nS: 226 Done", mode: .active
        ) { session in
            let sink = try await session.upload("STOR", name)
            try await sink.write(hello)
            try await sink.finish()
            #expect(try await readAll(session.download("RETR", name)) == Array("hello\r\n".utf8))
        }
        #expect(received == Array(hello))
    }

    // MARK: - Refusals

    @Test func refusedEPRTAndPORTLeaveTheSessionUsable() async throws {
        try await playTransfer(
            "C: EPRT {client}\nS: 500 No\nC: PORT {client}\nS: 502 No" + transferPWD, mode: .active
        ) { session in
            await #expect(throws: VFSError.unsupported(operation: "PORT")) {
                _ = try await session.download("RETR", name)
            }
            try await expectInStep(session)
        }
    }

    @Test(arguments: ["", "S: 150 Opening\n"])
    func aRefusalInsteadOfADialIsReportedAtOnce(first: String) async throws {
        // No limit can run out.
        let clock = ManualClock()
        try await playTransfer(
            active + "C: RETR a\n" + first + "S: 425 Cannot connect\n" + active + "C: STOR a\n" + first
                + "S: 451 Disk error" + transferPWD, mode: .active, clock: clock
        ) { session in
            await #expect(throws: VFSError.connectionLost) { _ = try await session.download("RETR", name) }
            await #expect(throws: VFSError.other(domain: "ftp", code: 451, message: "Disk error")) {
                _ = try await session.upload("STOR", name)
            }
            try await expectInStep(session)
        }
    }

    // MARK: - Waiting for the server

    /// The server answers `NOOP` and gives its final reply only when the client has given up.
    private let lateReply = "C: NOOP\nS: 426 Aborted\nS: 200 Zzz"

    @Test func aServerThatNeverDialsTimesOut() async throws {
        let clock = ManualClock()
        var limits = FTPTimeLimits()
        limits.keepAlive = .seconds(25)
        try await playTransfer(retrieve + lateReply + transferPWD, mode: .active, limits: limits, clock: clock) {
            session in
            let opening = Task { [name] in _ = try await session.download("RETR", name) }
            // The keep-alive, which starts after the first reply, and the limit.
            await clock.waitForSleepers(2)
            clock.advance(by: .seconds(19))
            #expect(clock.sleeperCount == 2)
            clock.advance(by: .seconds(1))
            await #expect(throws: VFSError.timedOut) { try await opening.value }
            clock.advance(by: .seconds(5))
            try await expectInStep(session)
        }
    }

    @Test func cancellingTheWaitForTheDialKeepsTheSession() async throws {
        let clock = ManualClock()
        var limits = FTPTimeLimits()
        limits.keepAlive = .seconds(5)
        try await playTransfer(retrieve + lateReply + transferPWD, mode: .active, limits: limits, clock: clock) {
            session in
            let opening = Task { [name] in _ = try await session.download("RETR", name) }
            await clock.waitForSleepers(2)
            let time = try await ContinuousClock().measure {
                opening.cancel()
                await #expect(throws: VFSError.cancelled) { try await opening.value }
                clock.advance(by: .seconds(5))
                try await expectInStep(session)
            }
            #expect(time < .seconds(1))
        }
    }

    // MARK: - Cancellation

    @Test func cancellingAWaitingDownloadKeepsTheSession() async throws {
        try await cancelAtAQuietPoint(retrieve + "D: hello\nR: end\nS: 426 Aborted", mode: .active) {
            session, isQuiet in
            let source = try await session.download("RETR", Array("a".utf8))
            #expect(try await source.read(upTo: 100)?.count == 7)
            isQuiet()
            _ = try await source.read(upTo: 100)
        }
    }

    @Test func cancellingAWaitingUploadKeepsTheSession() async throws {
        try await cancelAtAQuietPoint(store + "R: 5\nR: end\nS: 426 Aborted", mode: .active) { session, isQuiet in
            let sink = try await session.upload("STOR", Array("a".utf8))
            try await sink.write(Data("hello".utf8))
            isQuiet()
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            try await sink.write(Data("hello".utf8))
        }
    }

    @Test func cancellingADownloadInFlightLosesTheSession() async throws {
        let text = String(repeating: "x", count: 32 << 20)
        try await cancelInFlight(retrieve + "D: " + text, mode: .active) { session, isFlowing in
            let source = try await session.download("RETR", Array("a".utf8))
            var count = 0
            while count < 1 << 20 { count += try await source.read(upTo: 256 * 1024)?.count ?? 0 }
            isFlowing()
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            while try await source.read(upTo: 256 * 1024) != nil {}
        }
    }

    @Test func cancellingAnUploadInFlightLosesTheSession() async throws {
        try await cancelInFlight(store + "R[delay=1]: 1073741824", mode: .active) {
            session, isFlowing in
            let sink = try await session.upload("STOR", Array("a".utf8))
            let piece = Data(count: 1 << 20)
            for number in 1... {
                try await sink.write(piece)
                if number == 3 { isFlowing() }
            }
        }
    }
}
