import Foundation
import Testing
import VFS

@testable import SSHTransport

/// Standard error of an `ssh` that ended with status 255, and what it means (protocols.md section 3.6).
struct RecordedFailure: CustomTestStringConvertible, Sendable {
    let lines: [String]
    let source: SSHFailure.Source
    let expected: VFSError

    var testDescription: String { "\(source): \(lines.last ?? "no text")" }

    /// As `ssh` writes it, with `\r\n` at the end of every line.
    var standardError: Data { Data(lines.map { "\($0)\r\n" }.joined().utf8) }

    init(_ expected: VFSError, _ lines: String..., source: SSHFailure.Source = .master) {
        self.lines = lines
        self.source = source
        self.expected = expected
    }
}

private func refused(_ line: String) -> VFSError { .authenticationFailed(reason: line) }
private func network(_ code: Int32, _ line: String) -> VFSError {
    .other(domain: "network", code: Int(code), message: line)
}
private func unknown(_ line: String) -> VFSError { .other(domain: "ssh", code: 255, message: line) }

private let denied = "alice@127.0.0.1: Permission denied (publickey,password)."
private let proxyClosed = "Connection closed by UNKNOWN port 65535"
private let sessionRefused = "mux_client_request_session: session request failed: Session open refused by peer"

@Suite(.tags(.unit, .ssh)) struct Unit_SSH_ErrorMapping {
    /// Recorded on macOS with `OpenSSH_10.5p1`, in spike S1 and since.
    static let recorded: [RecordedFailure] = [
        RecordedFailure(refused(denied), denied),
        RecordedFailure(.hostKeyRejected, "Host key verification failed."),
        RecordedFailure(.hostKeyRejected, "@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @"),
        RecordedFailure(.hostKeyRejected, "@       WARNING: REVOKED HOST KEY DETECTED!               @"),
        RecordedFailure(.timedOut, "ssh: connect to host 192.0.2.1 port 22: Operation timed out"),
        RecordedFailure(
            .timedOut, "Connection timed out during banner exchange", "Connection to 127.0.0.1 port 22015 timed out"),
        RecordedFailure(.connectionLost, "Timeout, server 127.0.0.1 not responding."),
        RecordedFailure(.connectionLost, "Connection to 127.0.0.1 closed by remote host."),
        RecordedFailure(
            .hostNotFound("nosuch.invalid"),
            "ssh: Could not resolve hostname nosuch.invalid: nodename nor servname provided, or not known"),
        RecordedFailure(.connectionRefused, "ssh: connect to host 127.0.0.1 port 22019: Connection refused"),
        RecordedFailure(.serverBusy, sessionRefused, source: .channel),

        // The jump host failed, so the line before the last one says why.
        RecordedFailure(.connectionRefused, "ssh: connect to host 127.0.0.1 port 1: Connection refused", proxyClosed),
        RecordedFailure(
            .hostNotFound("nosuch.invalid"),
            "ssh: Could not resolve hostname nosuch.invalid: nodename nor servname provided, or not known",
            proxyClosed),
        RecordedFailure(refused(denied), denied, proxyClosed),
        RecordedFailure(
            unknown("channel 0: open failed: connect failed: Name or service not known"),
            "channel 0: open failed: connect failed: Name or service not known", "stdio forwarding failed", proxyClosed),
        RecordedFailure(.connectionLost, "stdio forwarding failed", proxyClosed),
        RecordedFailure(.connectionLost, proxyClosed),

        // `ProxyCommand=/usr/bin/false`: the mux client found no master, or one that refused the session.
        RecordedFailure(.connectionLost, proxyClosed, source: .channel),
        RecordedFailure(.serverBusy, sessionRefused, proxyClosed, source: .channel),
        RecordedFailure(
            .connectionLost, "ssh: connect to host 127.0.0.1 port 1: Connection refused", proxyClosed,
            source: .channel),
    ]

    /// The rows of the table that nobody has recorded, in the words of the OpenSSH source.
    static let remembered: [RecordedFailure] = [
        RecordedFailure(
            refused("Received disconnect from 192.0.2.1 port 22:2: Too many authentication failures"),
            "Received disconnect from 192.0.2.1 port 22:2: Too many authentication failures",
            "Disconnected from 192.0.2.1 port 22"),
        RecordedFailure(.timedOut, "ssh: connect to host 192.0.2.1 port 22: Connection timed out"),
        RecordedFailure(.connectionLost, "kex_exchange_identification: read: Connection reset by peer"),
        RecordedFailure(.connectionLost, "Connection closed by 192.0.2.1 port 22"),
        RecordedFailure(.connectionLost, "client_loop: send disconnect: Broken pipe", source: .channel),
        RecordedFailure(
            network(ENETUNREACH, "ssh: connect to host 192.0.2.1 port 22: Network is unreachable"),
            "ssh: connect to host 192.0.2.1 port 22: Network is unreachable"),
        RecordedFailure(
            network(EHOSTUNREACH, "ssh: connect to host 192.0.2.1 port 22: No route to host"),
            "ssh: connect to host 192.0.2.1 port 22: No route to host"),
        RecordedFailure(
            unknown("Unable to negotiate with 192.0.2.1 port 22: no matching host key type found."),
            "Unable to negotiate with 192.0.2.1 port 22: no matching host key type found."),
    ]

    @Test(arguments: recorded + remembered)
    func theTextHasItsError(_ row: RecordedFailure) {
        #expect(SSHFailure.error(standardError: row.standardError, status: 255, source: row.source) == row.expected)
    }

    /// The banner of a server is on standard error too, and `ssh` ends with two lines at most of its own.
    @Test func aBannerIsNotTheReason() {
        let end = ["Received disconnect from 192.0.2.1 port 22:11: Not today", "Disconnected from 192.0.2.1 port 22"]
        let failure = RecordedFailure(unknown(end[1]), "Connection refused for guests", end[0], end[1])
        #expect(
            SSHFailure.error(standardError: failure.standardError, status: 255, source: .master) == failure.expected)
    }

    /// A mux client never logs in, so the remote command wrote such a line and ended with 255 itself.
    @Test(arguments: [
        denied, "Host key verification failed.", "ssh: connect to host 192.0.2.1 port 22: Connection refused",
        "ssh: connect to host 192.0.2.1 port 22: Operation timed out",
        "ssh: connect to host 192.0.2.1 port 22: No route to host",
        "ssh: Could not resolve hostname nosuch.invalid: Name or service not known",
    ])
    func aChannelHasNoLoginThatCouldFail(_ line: String) {
        let text = Data("\(line)\r\n".utf8)
        #expect(SSHFailure.error(standardError: text, status: 255, source: .channel) == unknown(line))
    }

    @Test func linesWithoutACarriageReturnCountTheSame() {
        let text = Data("ssh: Could not resolve hostname a.invalid: nodename\n\n".utf8)
        #expect(SSHFailure.error(standardError: text, status: 255, source: .master) == .hostNotFound("a.invalid"))
    }

    @Test(arguments: [
        "Failed to add the host to the list of known hosts (/x/known_hosts).",
        "Warning: Permanently added '192.0.2.1' (ED25519) to the list of known hosts.",
    ])
    func aWarningIsNotTheReason(_ warning: String) {
        let failure = RecordedFailure(.connectionRefused, "x: Connection refused", warning)
        #expect(
            SSHFailure.error(standardError: failure.standardError, status: 255, source: .master) == .connectionRefused)
        let alone = RecordedFailure(.connectionLost, warning)
        #expect(SSHFailure.error(standardError: alone.standardError, status: 255, source: .master) == .connectionLost)
    }

    @Test(arguments: [SSHFailure.Source.master, .channel])
    func noTextMeansThatTheConnectionWasLost(_ source: SSHFailure.Source) {
        #expect(SSHFailure.error(standardError: Data(), status: 255, source: source) == .connectionLost)
    }

    /// Whatever `ssh` says after it.
    @Test(arguments: [VFSError.cancelled, .hostKeyRejected]) func aRefusalOfTheUserIsTheReason(refusal: VFSError) {
        let text = Data("\(denied)\r\n".utf8)
        #expect(SSHFailure.error(standardError: text, status: 255, source: .master, refusal: refusal) == refusal)
    }

    @Test func textFromTheServerIsCleaned() {
        let text = Data("odd \u{1B}[31m text\r\n".utf8)
        #expect(
            SSHFailure.error(standardError: text, status: 255, source: .master) == unknown("odd \\u{1B}[31m text"))
        let long = Data("\(String(repeating: "x", count: 600)) Permission denied (password).\n".utf8)
        #expect(
            SSHFailure.error(standardError: long, status: 255, source: .master)
                == refused(String(repeating: "x", count: 512)))
    }
}
