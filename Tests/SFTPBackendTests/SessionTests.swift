import Foundation
import TestSupport
import Testing
import VFS

@testable import SFTPBackend

@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_SFTP_Session {
    // MARK: What is agreed

    @Test func theRequestsAreINITThenLimitsThenREALPATH() async throws {
        let channel = ScriptedChannel(answersHandshake: false)
        let session = try await open(Server(), on: channel)
        // Before the last use of the session, because releasing it ends the channel.
        #expect(!channel.hasEnded)
        #expect(channel.closeCount == 0)
        #expect(
            channel.requests == [
                .initialize(version: 3, extensions: []),
                .extended(id: 0, name: bytes("limits@openssh.com"), body: []),
                .realpath(id: 1, path: bytes(".")),
            ])
        #expect(session.extensions.supported == [.limits])
        #expect(session.home == bytes("/home/user"))
    }

    @Test(arguments: [(nil, false), ("SSH-2.0-OpenSSH_10.0", true)] as [(String?, Bool)])
    func withoutLimitsNoExtendedRequestIsSent(serverVersion: String?, takesSymlinkTargetFirst: Bool) async throws {
        let channel = ScriptedChannel(answersHandshake: false)
        var server = Server()
        server.extensions = []
        let session = try await open(server, on: channel, serverVersion: serverVersion)
        #expect(channel.requests.dropFirst() == [.realpath(id: 0, path: bytes("."))])
        #expect(session.limits == nil)
        #expect(session.readLength == 32 << 10)
        #expect(session.writeLength == 32 << 10)
        // The version string of the server reaches the negotiation.
        #expect(session.extensions.takesSymlinkTargetFirst == takesSymlinkTargetFirst)
    }

    @Test(
        arguments: [
            (261_120, 261_120, 261_120, 261_120),
            (262_144, 262_145, 262_144, 262_144),
            (1 << 20, .max, 262_144, 262_144),
            (0, 0, 32_768, 32_768),
            (0, 4096, 32_768, 4096),
            (100_000, 0, 100_000, 32_768),
        ] as [(UInt64, UInt64, Int, Int)])
    func requestSizesFollowTheLimits(read: UInt64, write: UInt64, readLength: Int, writeLength: Int) async throws {
        var server = Server()
        server.limits = { limitsReply($0, read: read, write: write) }
        let session = try await open(server, on: ScriptedChannel(answersHandshake: false))
        #expect(session.limits == SFTPLimits(packetLength: 0, readLength: read, writeLength: write, openHandles: 0))
        #expect(session.readLength == readLength)
        #expect(session.writeLength == writeLength)
    }

    @Test(arguments: [SFTPStatusCode.ok, .permissionDenied, .failure, .unsupported])
    func aStatusForLimitsMeansThatThereAreNone(_ code: SFTPStatusCode) async throws {
        let channel = ScriptedChannel(answersHandshake: false)
        var server = Server()
        server.limits = { .status(id: $0, code: code, text: nil) }
        let session = try await open(server, on: channel)
        #expect(channel.closeCount == 0)
        #expect(session.limits == nil)
        #expect(session.readLength == 32 << 10)
        #expect(session.writeLength == 32 << 10)
        #expect(session.home == bytes("/home/user"))
    }

    @Test func theHomeFolderIsKeptAsBytes() async throws {
        let home: [UInt8] = [0x2F, 0x68, 0xFF, 0xFE]
        var server = Server()
        server.home = { nameReply($0, [home]) }
        let session = try await open(server, on: ScriptedChannel(answersHandshake: false))
        #expect(session.home == home)
    }

    @Test func theCapturedVersionOfOpenSSHGivesItsExtensions() async throws {
        let stream = try captured("openssh10.0-openssh", .s2c)
        // The first packet, as the server sent it.
        let length = stream.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        let channel = ScriptedChannel(answersHandshake: false)
        let session = try await open(Server(), on: channel, version: stream.prefix(4 + length))
        #expect(session.extensions.supported == Set(SFTPExtension.allCases))
        #expect(session.limits != nil)
    }

    // MARK: Failures

    @Test(arguments: [2, 4] as [UInt32]) func aVersionOtherThan3IsAViolation(_ version: UInt32) async {
        let channel = ScriptedChannel(answersHandshake: false)
        var server = Server()
        server.version = version
        await expectViolation(of: server, on: channel)
        #expect(channel.requests.count == 1)
    }

    @Test(arguments: [-1, 1]) func aMalformedReplyToLimitsIsAViolation(extraBytes: Int) async {
        var server = Server()
        server.limits = { id in
            var body = SFTPLimits(packetLength: 0, readLength: 1, writeLength: 1, openHandles: 0).body
            if extraBytes < 0 { body.removeLast() } else { body.append(0) }
            return .extendedReply(id: id, body: body)
        }
        await expectViolation(of: server, on: ScriptedChannel(answersHandshake: false))
    }

    @Test(arguments: [ReplyType.handle, .data, .name, .attributes])
    func anotherReplyTypeToLimitsIsAViolation(_ type: ReplyType) async {
        var server = Server()
        server.limits = { type.reply($0) }
        await expectViolation(of: server, on: ScriptedChannel(answersHandshake: false))
    }

    @Test(arguments: [ReplyType.handle, .data, .attributes, .extendedReply])
    func anotherReplyTypeToREALPATHIsAViolation(_ type: ReplyType) async {
        var server = Server()
        server.home = { type.reply($0) }
        await expectViolation(of: server, on: ScriptedChannel(answersHandshake: false))
    }

    @Test(arguments: [[], ["/a", "/b"], [""]] as [[String]])
    func theHomeFolderIsExactlyOneName(_ names: [String]) async {
        var server = Server()
        server.home = { nameReply($0, names.map(bytes)) }
        await expectViolation(of: server, on: ScriptedChannel(answersHandshake: false))
    }

    @Test func aBadMessageStatusForTheHomeFolderIsAViolation() async {
        var server = Server()
        server.home = { .status(id: $0, code: .badMessage, text: nil) }
        await expectViolation(of: server, on: ScriptedChannel(answersHandshake: false))
    }

    /// Without a path of the user's there is no notFound and no permissionDenied.
    @Test(
        arguments: [
            (.ok, other(0)),
            (.endOfFile, other(1)),
            (.noSuchFile, other(2)),
            (.permissionDenied, other(3)),
            (.failure, other(4)),
            (.noConnection, .connectionLost),
            (.connectionLost, .connectionLost),
            (.unsupported, .unsupported(operation: "realpath")),
            (SFTPStatusCode(rawValue: .max), other(Int(UInt32.max))),
        ] as [(SFTPStatusCode, VFSError)])
    func aStatusForTheHomeFolderFails(code: SFTPStatusCode, expected: VFSError) async {
        var server = Server()
        server.home = {
            .status(id: $0, code: code, text: SFTPStatusText(message: bytes("no\u{1B}"), language: nil))
        }
        await expectFailure(expected, of: server)
    }

    @Test func aStatusWithoutTextHasAnEmptyMessage() async {
        var server = Server()
        server.home = { .status(id: $0, code: .failure, text: nil) }
        await expectFailure(.other(domain: "sftp", code: 4, message: ""), of: server)
    }

    @Test(
        arguments: Step.allCases,
        [nil, .serverBusy, .other(domain: "ssh", code: 255, message: "text")] as [VFSError?])
    func theEndOfTheChannelFailsTheEstablishment(at step: Step, readError: VFSError?) async throws {
        let channel = ScriptedChannel(answersHandshake: false)
        let task = try await opening(upTo: step, on: channel)
        if let readError { channel.fail(readError) } else { channel.end() }
        // End of file before VERSION is how a server without SFTP is found.
        let atEndOfFile =
            step == .version ? VFSError.unsupported(operation: "sftp subsystem") : .connectionLost
        await expect(readError ?? atEndOfFile) { try await task.valueInTime }
        #expect(channel.closeCount == 1)
    }

    @Test(arguments: Step.allCases) func aServerThatDoesNotAnswerTimesOut(at step: Step) async throws {
        let channel = ScriptedChannel(answersHandshake: false)
        let clock = ManualClock()
        let task = try await opening(upTo: step, on: channel, clock: clock)
        try await withDeadline(.seconds(30)) { await clock.waitForSleeper() }
        clock.advance(by: .seconds(30))
        await expect(.timedOut) { try await task.valueInTime }
        #expect(channel.closeCount == 1)
    }

    @Test(arguments: Step.allCases) func aCancelledCallerClosesTheChannel(at step: Step) async throws {
        let channel = ScriptedChannel(answersHandshake: false)
        let task = try await opening(upTo: step, on: channel)
        task.cancel()
        await expect(.cancelled) { try await task.valueInTime }
        #expect(channel.closeCount == 1)
    }

    @Test func aCallerThatIsCancelledAlreadySendsNothing() async {
        let channel = ScriptedChannel(answersHandshake: false)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await SFTPSession.open(on: channel, clock: ManualClock())
        }
        await expect(.cancelled) { try await task.valueInTime }
        #expect(channel.closeCount == 1)
        #expect(channel.requests.isEmpty)
    }
}

// MARK: - Helpers

/// The replies of a server that has limits@openssh.com. A test changes what it needs.
private struct Server: Sendable {
    var version: UInt32 = 3
    var extensions = [SFTPExtensionPair(name: bytes("limits@openssh.com"), value: bytes("1"))]
    var limits: @Sendable (UInt32) -> SFTPReply = { limitsReply($0, read: 261_120, write: 261_120) }
    var home: @Sendable (UInt32) -> SFTPReply = { nameReply($0, [bytes("/home/user")]) }
}

extension Unit_SFTP_Session {
    /// The steps of the establishment. The value is the number of requests until then.
    enum Step: Int, CaseIterable, Sendable {
        case version = 1
        case limits
        case home
    }

    enum ReplyType: Sendable {
        case handle, data, name, attributes, extendedReply

        func reply(_ id: UInt32) -> SFTPReply {
            switch self {
            case .handle: .handle(id: id, handle: [1])
            case .data: .data(id: id, data: Data([1]))
            case .name: nameReply(id, [bytes("/")])
            case .attributes: .attributes(id: id, attributes: SFTPAttributes())
            case .extendedReply: .extendedReply(id: id, body: [])
            }
        }
    }
}

private func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

private func limitsReply(_ id: UInt32, read: UInt64, write: UInt64) -> SFTPReply {
    .extendedReply(
        id: id, body: SFTPLimits(packetLength: 0, readLength: read, writeLength: write, openHandles: 0).body)
}

private func nameReply(_ id: UInt32, _ names: [[UInt8]]) -> SFTPReply {
    .name(id: id, names: names.map { SFTPName(filename: $0, longname: [], attributes: SFTPAttributes()) })
}

/// With the text `no` and an escape character, as it reaches the user.
private func other(_ code: Int) -> VFSError {
    .other(domain: "sftp", code: code, message: #"no\u{1B}"#)
}

/// The whole establishment against `server`. `version` replaces its VERSION packet.
private func open(
    _ server: Server, on channel: ScriptedChannel, serverVersion: String? = nil, version: Data? = nil
) async throws -> SFTPSession {
    channel.answer { request in
        switch request {
        case .extended(let id, _, _): server.limits(id)
        case .realpath(let id, _): server.home(id)
        default: nil
        }
    }
    let task = Task {
        try await SFTPSession.open(on: channel, serverVersion: serverVersion, clock: ManualClock())
    }
    try await channel.waitForRequests(1)
    channel.send(bytes: version ?? SFTPReply.version(version: server.version, extensions: server.extensions).encoded())
    return try await task.valueInTime
}

/// `SFTPSession.open`, waiting for the reply of `step`.
private func opening(
    upTo step: Unit_SFTP_Session.Step, on channel: ScriptedChannel, clock: ManualClock = ManualClock()
) async throws -> Task<SFTPSession, any Error> {
    let server = Server()
    if step == .home {
        channel.answer { request in
            guard case .extended(let id, _, _) = request else { return nil }
            return server.limits(id)
        }
    }
    let task = Task { try await SFTPSession.open(on: channel, clock: clock) }
    try await channel.waitForRequests(1)
    if step != .version { channel.send(.version(version: 3, extensions: server.extensions)) }
    try await channel.waitForRequests(step.rawValue)
    return task
}

private func expect<T>(
    _ error: VFSError, sourceLocation: SourceLocation = #_sourceLocation, from body: () async throws -> T
) async {
    await #expect(throws: error, sourceLocation: sourceLocation) { _ = try await body() }
}

/// The establishment fails, and the channel is closed by then.
private func expectFailure(
    _ error: VFSError, of server: Server, sourceLocation: SourceLocation = #_sourceLocation
) async {
    let channel = ScriptedChannel(answersHandshake: false)
    await expect(error, sourceLocation: sourceLocation) { try await open(server, on: channel) }
    #expect(channel.closeCount == 1, sourceLocation: sourceLocation)
}

private func expectViolation(
    of server: Server, on channel: ScriptedChannel, sourceLocation: SourceLocation = #_sourceLocation
) async {
    let error = await #expect(throws: VFSError.self, sourceLocation: sourceLocation) {
        _ = try await open(server, on: channel)
    }
    #expect(channel.closeCount == 1, sourceLocation: sourceLocation)
    guard case .protocolViolation = error else {
        Issue.record("Not a protocol violation: \(String(describing: error))", sourceLocation: sourceLocation)
        return
    }
}
