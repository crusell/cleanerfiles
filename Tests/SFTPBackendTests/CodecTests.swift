import Foundation
import TestSupport
import Testing
import VFS

@testable import SFTPBackend

@Suite struct Unit_SFTP_Codec {
    // MARK: Round trip

    @Test(arguments: requests)
    func requestsRoundTrip(_ request: SFTPRequest) throws {
        try expectRoundTrip(request)
    }

    @Test(arguments: replies)
    func repliesRoundTrip(_ reply: SFTPReply) throws {
        try expectRoundTrip(reply)
    }

    @Test func theSamplesHaveEveryPacketType() {
        #expect(Set(requests.map(\.typeByte)) == requestTypes)
        #expect(Set(replies.map(\.typeByte)) == replyTypes)
    }

    // MARK: Vectors and captures

    @Test func theVectorsDecodeAndEncodeToTheSameBytes() throws {
        let vectors = try vectors().filter { $0.error == nil }
        #expect(vectors.count == 49)
        var types: [Direction: Set<UInt8>] = [:]
        for vector in vectors {
            let bytes = try vector.bytes()
            let outcome = try outcome(vector.direction, [bytes])
            #expect(outcome.failure == nil, "\(vector.name)")
            #expect(outcome.packets == [bytes], "\(vector.name)")
            types[vector.direction, default: []].insert(bytes[4])
        }
        #expect(types == [.c2s: requestTypes, .s2c: replyTypes])
    }

    @Test func theVectorsWithAnErrorFail() throws {
        let incomplete: Set = ["largest-allowed-packet-header-only", "stream-ends-in-packet"]
        let vectors = try vectors().filter { $0.error != nil }
        #expect(vectors.filter { incomplete.contains($0.name) }.count == 2)
        #expect(vectors.filter { !incomplete.contains($0.name) }.count == 10)
        for vector in vectors {
            let outcome = try outcome(vector.direction, [try vector.bytes()])
            #expect(outcome.packets.isEmpty, "\(vector.name)")
            if incomplete.contains(vector.name) {
                #expect(outcome.failure == nil, "\(vector.name)")
            } else {
                let details = try #require(vector.expectedDetails, "\(vector.name)")
                #expect(details.contains { outcome.failure == .protocolViolation(detail: $0) }, "\(vector.name)")
            }
        }
    }

    @Test(arguments: captures)
    func theCapturesDecodeAndEncodeToTheSameBytes(_ capture: String) throws {
        for direction in [Direction.c2s, .s2c] {
            let bytes = try captured(capture, direction)
            let outcome = try outcome(direction, [bytes])
            #expect(outcome.failure == nil)
            #expect(outcome.packets.count > 2)
            // Equal to the whole file, so nothing was left over either.
            #expect(Data(outcome.packets.joined()) == bytes)
        }
    }

    @Test func everyCaptureIsTested() throws {
        let files = try FileManager.default.contentsOfDirectory(atPath: Fixtures.url("sftp").path)
        #expect(
            Set(files.filter { $0.hasSuffix(".bin") })
                == Set(captures.flatMap { ["\($0).c2s.bin", "\($0).s2c.bin"] }))
    }

    // MARK: Fragments

    @Test func vectorsSplitAnywhereGiveTheSameResult() throws {
        for vector in try vectors() {
            try expectSameWhenSplit(vector.direction, try vector.bytes(), "\(vector.name)")
        }
    }

    @Test(arguments: ["openssh10.0-spike-put", "sftpgo2.7-spike-put"])
    func streamsSplitAnywhereGiveTheSameResult(_ capture: String) throws {
        for direction in [Direction.c2s, .s2c] {
            try expectSameWhenSplit(direction, try captured(capture, direction), "\(capture) \(direction)")
        }
    }

    // MARK: Limits

    @Test func aPacketOfTheLargestLengthDecodes() throws {
        #expect(sftpPacketLimit == 256 * 1024 + 1024)
        // 9 bytes for the type, the id and the length of the payload.
        let reply = SFTPReply.data(id: 1, data: Data(repeating: 7, count: sftpPacketLimit - 9))
        let bytes = reply.encoded()
        #expect(bytes.prefix(4) == Data(u32(UInt32(sftpPacketLimit))))
        #expect(try decodeOne(SFTPReply.self, bytes) == reply)
    }

    @Test func aStringEndsWithItsPacketAtTheLatest() throws {
        let fits = raw(102, u32(1), u32(4), bytes("abcd"))
        #expect(try decodeOne(SFTPReply.self, fits) == .handle(id: 1, handle: bytes("abcd")))

        // The next packet has the byte that is missing.
        let tooLong = raw(102, u32(1), u32(5), bytes("abcd"))
        #expect(throws: VFSError.self) { try decodeOne(SFTPReply.self, tooLong + fits) }
    }

    /// The smallest entry of a NAME packet has two empty strings and no attributes: 12 bytes.
    @Test func theCountOfNamesFitsThePacket() throws {
        let entries = [UInt8](repeating: 0, count: 3 * 12)
        let empty = SFTPName(filename: [], longname: [], attributes: SFTPAttributes())
        #expect(
            try decodeOne(SFTPReply.self, raw(104, u32(1), u32(3), entries))
                == .name(id: 1, names: [empty, empty, empty]))
        #expect(throws: countTooLarge) { try decodeOne(SFTPReply.self, raw(104, u32(1), u32(4), entries)) }
    }

    /// The smallest extended attribute is a pair of empty strings: 8 bytes.
    @Test func theCountOfExtendedAttributesFitsThePacket() throws {
        let pairs = [UInt8](repeating: 0, count: 3 * 8)
        let empty = SFTPExtensionPair(name: [], value: [])
        #expect(
            try decodeOne(SFTPReply.self, raw(105, u32(1), u32(0x8000_0000), u32(3), pairs))
                == .attributes(id: 1, attributes: SFTPAttributes(extended: [empty, empty, empty])))
        #expect(throws: countTooLarge) {
            try decodeOne(SFTPReply.self, raw(105, u32(1), u32(0x8000_0000), u32(4), pairs))
        }
    }

    /// None of these makes the decoder allocate much, which is asserted by the size of the input: each is at most
    /// 32 bytes, the reader copies bytes only after it has checked that the packet holds them, a count is checked
    /// against the bytes that are left, and no capacity is ever reserved from a value on the wire. So what is
    /// allocated is bounded by the input, not by the lengths and counts that it claims.
    @Test(arguments: hostile)
    func hostileInputIsAProtocolViolation(_ input: Hostile) throws {
        #expect(input.bytes.count <= 32)
        switch input.direction {
        case .c2s: try expectLastingFailure(SFTPRequest.self, input.bytes)
        case .s2c: try expectLastingFailure(SFTPReply.self, input.bytes)
        }
    }

    // MARK: Slices

    @Test func dataThatDoesNotStartAtIndexZero() throws {
        let payload = Data(bytes("--payload")).dropFirst(2)
        #expect(payload.startIndex != 0)
        let write = SFTPRequest.write(id: 1, handle: [9], offset: 3, data: payload)
        let encoded = write.encoded()
        #expect(encoded == raw(6, u32(1), u32(1), [9], u32(0), u32(3), u32(7), bytes("payload")))

        let input = (Data([1, 2, 3]) + encoded).dropFirst(3)
        #expect(input.startIndex != 0)
        #expect(try decodeOne(SFTPRequest.self, input) == write)
    }

    // MARK: Extensions

    @Test(arguments: extendedRequests)
    func extendedRequestsRoundTrip(_ request: SFTPExtendedRequest) throws {
        let decoded = try decodeOne(SFTPRequest.self, request.request(id: 7).encoded())
        guard case .extended(let id, let name, let body) = decoded else {
            Issue.record("not an extended request")
            return
        }
        #expect(id == 7)
        #expect(try SFTPExtendedRequest(name: name, body: body) == request)
    }

    @Test func theSamplesHaveEveryExtension() {
        let names = extendedRequests.compactMap {
            if case .extended(_, let name, _) = $0.request(id: 0) { name } else { nil }
        }
        #expect(Set(names) == Set(SFTPExtension.allCases.map { bytes($0.rawValue) }))
    }

    @Test(arguments: [
        SFTPLimits(packetLength: 1, readLength: 2, writeLength: 3, openHandles: 4),
        SFTPLimits(packetLength: .max, readLength: 0, writeLength: .max, openHandles: 0),
    ])
    func limitsRoundTrip(_ limits: SFTPLimits) throws {
        #expect(try SFTPLimits(body: extendedReplyBody(limits.body)) == limits)
    }

    @Test(arguments: [statistics(Array(1...11)), statistics([.max, 0, .max, 0, .max, 0, .max, 0, .max, 0, .max])])
    func fileSystemStatisticsRoundTrip(_ statistics: SFTPFileSystemStatistics) throws {
        #expect(try SFTPFileSystemStatistics(body: extendedReplyBody(statistics.body)) == statistics)
    }

    @Test func theCapturedExtensionPacketsDecodeToTypedValues() throws {
        var requests: [UInt32: (name: [UInt8], body: [UInt8])] = [:]
        for case .extended(let id, let name, let body) in try packets(SFTPRequest.self, "openssh10.0-openssh", .c2s) {
            requests[id] = (name, body)
        }
        let expected: [UInt32: SFTPExtendedRequest] = [
            1: .limits,
            12: .fsync(handle: [0, 0, 0, 0]),
            25: .hardlink(existing: bytes("/data/up/cap/small.txt"), link: bytes("/data/up/cap/hard")),
            32: .copyData(from: [0, 0, 0, 0], offset: 0, length: 0, to: [0, 0, 0, 1], targetOffset: 0),
            35: .statvfs(path: bytes("/data/up/cap")),
            36: .posixRename(from: bytes("/data/up/cap/ten.bin"), to: bytes("/data/up/cap/renamed.bin")),
        ]
        for (id, value) in expected {
            let (name, body) = try #require(requests[id])
            #expect(try SFTPExtendedRequest(name: name, body: body) == value)
            #expect(value.request(id: id) == .extended(id: id, name: name, body: body))
        }
        // users-groups-by-id@openssh.com, which we do not support.
        for id: UInt32 in [21, 28] {
            let (name, body) = try #require(requests[id])
            #expect(try SFTPExtendedRequest(name: name, body: body) == nil)
        }

        var replies: [UInt32: [UInt8]] = [:]
        for case .extendedReply(let id, let body) in try packets(SFTPReply.self, "openssh10.0-openssh", .s2c) {
            replies[id] = body
        }
        let limitsBody = try #require(replies[1])
        let limits = try SFTPLimits(body: limitsBody)
        #expect(
            limits
                == SFTPLimits(packetLength: 262144, readLength: 261120, writeLength: 261120, openHandles: 1_048_571))
        #expect(limits.body == limitsBody)
        let statisticsBody = try #require(replies[35])
        let statistics = try SFTPFileSystemStatistics(body: statisticsBody)
        #expect(statistics.blockSize == 4096)
        #expect(statistics.fragmentSize == 4096)
        #expect(statistics.maximumNameLength == 255)
        #expect(statistics.body == statisticsBody)
    }

    /// A second check of the layouts, against bytes that were written by hand.
    @Test func theExtensionVectorsDecodeToTypedValues() throws {
        let expected: [String: SFTPExtendedRequest] = [
            "ext-posix-rename": .posixRename(from: bytes("/a"), to: bytes("/b")),
            "ext-hardlink": .hardlink(existing: bytes("/a"), link: bytes("/b")),
            "ext-statvfs": .statvfs(path: bytes("/")),
            "ext-fsync": .fsync(handle: [0, 0, 0, 1]),
            "ext-limits": .limits,
            "ext-copy-data": .copyData(from: [0, 0, 0, 1], offset: 0, length: 0, to: [0, 0, 0, 1], targetOffset: 0),
        ]
        let vectors = try Dictionary(uniqueKeysWithValues: vectors().map { ($0.name, $0) })
        for (name, value) in expected {
            let encoded = try #require(vectors[name]).bytes()
            guard case .extended(let id, let wireName, let body) = try decodeOne(SFTPRequest.self, encoded) else {
                Issue.record("\(name) is not an extended request")
                continue
            }
            #expect(try SFTPExtendedRequest(name: wireName, body: body) == value, "\(name)")
            #expect(value.request(id: id).encoded() == encoded, "\(name)")
        }

        func replyBody(_ name: String) throws -> [UInt8] {
            let encoded = try #require(vectors[name]).bytes()
            guard case .extendedReply(_, let body) = try decodeOne(SFTPReply.self, encoded) else {
                Issue.record("\(name) is not an extended reply")
                return []
            }
            return body
        }
        // 1019 handles is the value of this vector, not of the capture.
        #expect(
            try SFTPLimits(body: replyBody("ext-reply-limits"))
                == SFTPLimits(packetLength: 262144, readLength: 261120, writeLength: 261120, openHandles: 1019))
        // 0 to 10, so this is the order of the fields.
        #expect(
            try SFTPFileSystemStatistics(body: replyBody("ext-reply-statvfs")) == statistics(Array(0...10)))
    }

    /// The captures and the vectors have the same value in some of these fields, so they do not show their order.
    @Test func theNumbersOfLimitsAndCopyDataHaveTheOrderOfTheWire() throws {
        func u64(_ value: UInt8) -> [UInt8] { zeros(7) + [value] }

        let limits = SFTPLimits(packetLength: 1, readLength: 2, writeLength: 3, openHandles: 4)
        let limitsBody = u64(1) + u64(2) + u64(3) + u64(4)
        #expect(try SFTPLimits(body: limitsBody) == limits)
        #expect(limits.body == limitsBody)

        let copy = SFTPExtendedRequest.copyData(from: [8], offset: 1, length: 2, to: [9], targetOffset: 3)
        let copyBody = u32(1) + [8] + u64(1) + u64(2) + u32(1) + [9] + u64(3)
        #expect(try SFTPExtendedRequest(name: bytes("copy-data"), body: copyBody) == copy)
        #expect(copy.request(id: 1) == .extended(id: 1, name: bytes("copy-data"), body: copyBody))
    }

    @Test(arguments: malformedBodies)
    func aMalformedExtensionBodyIsAProtocolViolation(_ input: MalformedBody) {
        #expect(throws: input.error) {
            switch input.kind {
            case .request(let name): _ = try SFTPExtendedRequest(name: bytes(name.rawValue), body: input.body)
            case .limits: _ = try SFTPLimits(body: input.body)
            case .statistics: _ = try SFTPFileSystemStatistics(body: input.body)
            }
        }
    }

    @Test func anUnknownExtensionNameIsNotARequest() throws {
        #expect(try SFTPExtendedRequest(name: bytes("x@example.org"), body: [1]) == nil)
        #expect(try SFTPExtendedRequest(name: notUTF8, body: []) == nil)
        #expect(try SFTPExtendedRequest(name: [], body: []) == nil)
    }

    // MARK: Negotiation

    @Test(arguments: capturedExtensions)
    func theCapturedVersionPacketsGiveTheSupportedSet(_ capture: String, _ supported: Set<SFTPExtension>) throws {
        let first = try packets(SFTPReply.self, capture, .s2c).first
        guard case .version(let version, let extensions) = first else {
            Issue.record("the first packet is not VERSION")
            return
        }
        let server = try SFTPServerExtensions(version: version, extensions: extensions, serverVersion: nil)
        #expect(server.supported == supported)
        #expect(server.takesSymlinkTargetFirst)
    }

    @Test func anExtensionIsSupportedOnlyWithItsNameAndVersion() throws {
        func server(_ offered: [(String, String)]) throws -> SFTPServerExtensions {
            try SFTPServerExtensions(
                version: 3,
                extensions: offered.map { SFTPExtensionPair(name: bytes($0.0), value: bytes($0.1)) }, serverVersion: nil
            )
        }
        let none = try server([])
        #expect(none.supported.isEmpty)
        #expect(!none.takesSymlinkTargetFirst)

        let wrongVersion = try server([("statvfs@openssh.com", "1")])
        #expect(wrongVersion.supported.isEmpty)
        #expect(wrongVersion.takesSymlinkTargetFirst)

        let unknown = try server([("x@openssh.com", "1")])
        #expect(unknown.supported.isEmpty)
        #expect(unknown.takesSymlinkTargetFirst)

        let others = try server([("copy-data", "1"), ("copy-data", "1"), ("a@openssh.com.example.org", "1")])
        #expect(others.supported == [.copyData])
        #expect(!others.takesSymlinkTargetFirst)
    }

    @Test(arguments: [2, 4] as [UInt32])
    func aServerWithAnotherProtocolVersionIsRefused(_ version: UInt32) {
        let error = #expect(throws: VFSError.self) {
            try SFTPServerExtensions(version: version, extensions: [], serverVersion: nil)
        }
        #expect(isProtocolViolation(error))
    }

    // MARK: Symbolic links

    @Test(arguments: [
        ("SSH-2.0-OpenSSH_10.0p2 Debian-7", true, true),
        ("SSH-2.0-OpenSSH_10.0p2 Debian-7", false, true),
        ("SSH-2.0-SFTPGo_2.7.6", true, true),
        ("SSH-2.0-SFTPGo_2.7.6", false, false),
        (nil, true, true),
        (nil, false, false),
    ])
    func theOrderOfSymlinkArgumentsFollowsTheServer(
        _ serverVersion: String?, _ offersExtension: Bool, _ isOpenSSHOrder: Bool
    ) throws {
        let pairs =
            offersExtension ? [SFTPExtensionPair(name: bytes("x@openssh.com"), value: bytes("1"))] : []
        let server = try SFTPServerExtensions(version: 3, extensions: pairs, serverVersion: serverVersion)
        let request = server.symlinkRequest(id: 1, target: bytes("target"), link: bytes("link"))
        #expect(
            request
                == (isOpenSSHOrder
                    ? .symlink(id: 1, first: bytes("target"), second: bytes("link"))
                    : .symlink(id: 1, first: bytes("link"), second: bytes("target"))))
    }

    @Test func theSymlinkRequestIsTheOneThatOpenSSHSends() throws {
        let captured = try packets(SFTPRequest.self, "openssh10.0-openssh", .c2s).first {
            if case .symlink(24, _, _) = $0 { true } else { false }
        }
        let server = try SFTPServerExtensions(version: 3, extensions: [], serverVersion: "SSH-2.0-OpenSSH_10.0p2")
        let request = server.symlinkRequest(
            id: 24, target: bytes("small.txt"), link: bytes("/data/up/cap/link"))
        #expect(try #require(captured).encoded() == request.encoded())
    }
}

// MARK: Samples

private let requestTypes = Set<UInt8>([1, 200]).union(3...20)
private let replyTypes = Set<UInt8>([2, 201]).union(101...105)

private let pair = SFTPExtensionPair(name: bytes("a@example.org"), value: [0, 0xff])
private let notUTF8: [UInt8] = [0xff, 0xfe, 0x0a]

private let attributeSamples = [
    SFTPAttributes(),
    SFTPAttributes(size: .max),
    SFTPAttributes(owner: .init(uid: 501, gid: 20)),
    SFTPAttributes(permissions: 0o100644),
    SFTPAttributes(times: .init(accessed: 1, modified: .max)),
    SFTPAttributes(extended: []),
    SFTPAttributes(extended: [pair, SFTPExtensionPair(name: [], value: [])]),
    SFTPAttributes(
        size: 0, owner: .init(uid: 0, gid: .max), permissions: 0, times: .init(accessed: 3, modified: 4),
        extended: [pair]),
]

private let requests: [SFTPRequest] =
    [
        .initialize(version: 3, extensions: []),
        .initialize(version: 3, extensions: [pair, pair]),
        .open(id: 1, path: notUTF8, flags: [.write, .create, .truncate], attributes: SFTPAttributes()),
        .open(id: 1, path: [], flags: SFTPOpenFlags(rawValue: 0xffff_ffc0), attributes: SFTPAttributes(size: 1)),
        .close(id: 2, handle: [0, 1]),
        .close(id: 2, handle: []),
        .read(id: 3, handle: [1], offset: .max, length: .max),
        .write(id: 4, handle: [1], offset: 1 << 40, data: Data([1, 2, 3])),
        .write(id: 4, handle: [], offset: 0, data: Data()),
        .lstat(id: 5, path: bytes("/lstat")),
        .fstat(id: 6, handle: bytes("fstat")),
        .fsetstat(id: 7, handle: [1], attributes: SFTPAttributes(permissions: 1)),
        .opendir(id: 8, path: bytes("/opendir")),
        .readdir(id: 9, handle: bytes("readdir")),
        .remove(id: 10, path: bytes("/remove")),
        .mkdir(id: 11, path: bytes("/mkdir"), attributes: SFTPAttributes(permissions: 0o755)),
        .rmdir(id: 12, path: bytes("/rmdir")),
        .realpath(id: 13, path: bytes(".")),
        .realpath(id: 13, path: []),
        .stat(id: 14, path: bytes("/stat")),
        .rename(id: 15, from: bytes("/from"), to: notUTF8),
        .readlink(id: 16, path: bytes("/readlink")),
        .symlink(id: 17, first: bytes("first"), second: bytes("second")),
        .extended(id: .max, name: bytes("x@example.org"), body: [1, 2, 3]),
        .extended(id: 0, name: [], body: []),
    ] + attributeSamples.map { .setstat(id: 18, path: bytes("/setstat"), attributes: $0) }

private let replies: [SFTPReply] =
    [
        .version(version: 3, extensions: []),
        .version(version: .max, extensions: [pair, pair]),
        .status(id: 1, code: .failure, text: nil),
        .status(id: 1, code: .endOfFile, text: SFTPStatusText(message: bytes("End"))),
        .status(id: 1, code: .ok, text: SFTPStatusText(message: [], language: [])),
        .status(
            id: 1, code: SFTPStatusCode(rawValue: 4000), text: SFTPStatusText(message: notUTF8, language: bytes("en"))),
        .handle(id: 2, handle: [0, 1]),
        .handle(id: 2, handle: []),
        .data(id: 3, data: Data([1, 2, 3])),
        .data(id: 3, data: Data()),
        .name(id: 4, names: []),
        .name(
            id: 4,
            names: attributeSamples.map {
                SFTPName(filename: notUTF8, longname: bytes("-rw-r--r--"), attributes: $0)
            }),
        .extendedReply(id: 5, body: [1, 2, 3]),
        .extendedReply(id: 5, body: []),
    ] + attributeSamples.map { .attributes(id: 6, attributes: $0) }

private let extendedRequests: [SFTPExtendedRequest] = [
    .posixRename(from: bytes("/from"), to: notUTF8),
    .posixRename(from: [], to: []),
    .statvfs(path: notUTF8),
    .statvfs(path: []),
    .fsync(handle: [0, 0xff]),
    .fsync(handle: []),
    .hardlink(existing: notUTF8, link: bytes("/link")),
    .hardlink(existing: [], link: []),
    .limits,
    .copyData(from: notUTF8, offset: .max, length: .max, to: [1], targetOffset: .max),
    .copyData(from: [], offset: 0, length: 0, to: [], targetOffset: 0),
]

/// The statistics with these values in the order of the fields on the wire.
private func statistics(_ values: [UInt64]) -> SFTPFileSystemStatistics {
    SFTPFileSystemStatistics(
        blockSize: values[0], fragmentSize: values[1], blocks: values[2], freeBlocks: values[3],
        availableBlocks: values[4], files: values[5], freeFiles: values[6], availableFiles: values[7],
        fileSystemID: values[8], flags: values[9], maximumNameLength: values[10])
}

/// What the server of each capture offers of what we support.
private let capturedExtensions: [(String, Set<SFTPExtension>)] = [
    ("openssh10.0-openssh", Set(SFTPExtension.allCases)),
    ("sftpgo2.7-openssh", [.statvfs]),
]

struct MalformedBody: CustomTestStringConvertible, Sendable {
    enum Kind: Sendable {
        case request(SFTPExtension)
        case limits
        case statistics
    }

    let testDescription: String
    let kind: Kind
    let body: [UInt8]
    let error: VFSError
}

private let endsWithinField = VFSError.protocolViolation(detail: "SFTP packet ends within a field")
private let bytesAfterLastField = VFSError.protocolViolation(detail: "SFTP packet with bytes after its last field")

/// Two empty strings and three numbers.
private let emptyCopyData = [UInt8](repeating: 0, count: 2 * 4 + 3 * 8)

private let malformedBodies: [MalformedBody] = [
    .init(testDescription: "limits reply, one byte short", kind: .limits, body: zeros(31), error: endsWithinField),
    .init(testDescription: "limits reply, one byte long", kind: .limits, body: zeros(33), error: bytesAfterLastField),
    .init(testDescription: "statvfs reply, one byte short", kind: .statistics, body: zeros(87), error: endsWithinField),
    .init(
        testDescription: "statvfs reply, one byte long", kind: .statistics, body: zeros(89),
        error: bytesAfterLastField),
    .init(
        testDescription: "string longer than the body", kind: .request(.posixRename),
        body: u32(5) + bytes("abcd"), error: endsWithinField),
    .init(
        testDescription: "string of 4 GiB", kind: .request(.statvfs), body: u32(.max) + bytes("abcd"),
        error: endsWithinField),
    .init(
        testDescription: "one string of two", kind: .request(.hardlink), body: u32(1) + bytes("a"),
        error: endsWithinField),
    .init(
        testDescription: "bytes after the last field", kind: .request(.fsync), body: u32(1) + bytes("ab"),
        error: bytesAfterLastField),
    .init(
        testDescription: "limits request with a body", kind: .request(.limits), body: [0],
        error: bytesAfterLastField),
    .init(
        testDescription: "copy-data, one byte short", kind: .request(.copyData),
        body: Array(emptyCopyData.dropLast()), error: endsWithinField),
    .init(
        testDescription: "copy-data, one byte long", kind: .request(.copyData), body: emptyCopyData + [0],
        error: bytesAfterLastField),
]

let captures = ["openssh10.0", "sftpgo2.7"].flatMap { server in
    ["openssh", "spike-get", "spike-put"].map { "\(server)-\($0)" }
}

struct Hostile: CustomTestStringConvertible, Sendable {
    let name: String
    var direction = Direction.s2c
    let bytes: Data
    var testDescription: String { name }
}

private let hostile = [
    Hostile(name: "packet one byte above the limit, length only", bytes: Data(u32(UInt32(sftpPacketLimit) + 1))),
    Hostile(name: "packet of 4 GiB, length only", bytes: Data(u32(.max))),
    Hostile(name: "length 0", bytes: Data(u32(0))),
    Hostile(name: "packet without an id", bytes: raw(102)),
    Hostile(name: "string one byte too long", bytes: raw(102, u32(1), u32(5), bytes("abcd"))),
    Hostile(name: "string of 4 GiB", bytes: raw(102, u32(1), u32(.max), bytes("abcd"))),
    Hostile(name: "payload one byte too long", bytes: raw(103, u32(1), u32(5), bytes("abcd"))),
    Hostile(name: "payload of 4 GiB", bytes: raw(103, u32(1), u32(.max), bytes("abcd"))),
    Hostile(name: "2^32 - 1 names", bytes: raw(104, u32(1), u32(.max), [UInt8](repeating: 0, count: 12))),
    Hostile(name: "2^32 - 1 extended attributes", bytes: raw(105, u32(1), u32(0x8000_0000), u32(.max), u32(0), u32(0))),
    Hostile(name: "unknown attribute flag", bytes: raw(105, u32(1), u32(0x10))),
    Hostile(name: "extension name without a value", bytes: raw(2, u32(3), u32(1), bytes("a"))),
    Hostile(name: "bytes after the last field", bytes: raw(102, u32(1), u32(1), bytes("ab"))),
    Hostile(name: "unknown reply", bytes: raw(99)),
    Hostile(name: "unknown request", direction: .c2s, bytes: raw(21)),
    Hostile(name: "a request as a reply", bytes: SFTPRequest.close(id: 1, handle: [1]).encoded()),
    Hostile(name: "a reply as a request", direction: .c2s, bytes: SFTPReply.handle(id: 1, handle: [1]).encoded()),
]

// MARK: Helpers

enum Direction: String, Decodable, Sendable { case c2s, s2c }

private struct Vector: Decodable {
    let name: String
    let direction: Direction
    let hex: String
    let error: String?

    /// The details of the failures that `error` stands for, or nil if it is unknown. A count that does not fit is
    /// `truncated` too.
    var expectedDetails: [String]? {
        switch error?.prefix(while: { $0 != "(" }) {
        case "tooLong": ["SFTP packet too long"]
        case "badLength": ["SFTP packet without a type"]
        case "truncated":
            ["SFTP packet ends within a field", "SFTP packet is too short for its count of entries"]
        case "trailingBytes": ["SFTP packet with bytes after its last field"]
        case "unknownType": ["SFTP packet of an unknown type"]
        default: nil
        }
    }

    func bytes() throws -> Data {
        let digits = Array(hex.utf8)
        return Data(
            try stride(from: 0, to: digits.count, by: 2).map {
                try #require(UInt8(String(decoding: digits[$0..<$0 + 2], as: UTF8.self), radix: 16))
            })
    }
}

private func vectors() throws -> [Vector] {
    try JSONDecoder().decode([Vector].self, from: Fixtures.data("sftp/vectors.json"))
}

func captured(_ name: String, _ direction: Direction) throws -> Data {
    try Fixtures.data("sftp/\(name).\(direction.rawValue).bin")
}

private let countTooLarge = VFSError.protocolViolation(detail: "SFTP packet is too short for its count of entries")

private func isProtocolViolation(_ error: VFSError?) -> Bool {
    if case .protocolViolation = error { true } else { false }
}

private func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

private func zeros(_ count: Int) -> [UInt8] { [UInt8](repeating: 0, count: count) }

private func u32(_ value: UInt32) -> [UInt8] {
    [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) }
}

/// A packet as it is on the wire, built without the codec.
private func raw(_ type: UInt8, _ fields: [UInt8]...) -> Data {
    let body = [type] + fields.joined()
    return Data(u32(UInt32(body.count)) + body)
}

/// The packets of one direction of a capture.
private func packets<Packet: SFTPPacket>(_: Packet.Type, _ capture: String, _ direction: Direction) throws -> [Packet] {
    var decoder = SFTPPacketDecoder<Packet>()
    decoder.append(try captured(capture, direction))
    var packets: [Packet] = []
    while let packet = try decoder.next() { packets.append(packet) }
    return packets
}

/// `body` as it arrives: in an encoded reply and through the decoder.
private func extendedReplyBody(_ body: [UInt8]) throws -> [UInt8] {
    let reply = try decodeOne(SFTPReply.self, SFTPReply.extendedReply(id: 1, body: body).encoded())
    guard case .extendedReply(_, let decoded) = reply else {
        Issue.record("not an extended reply")
        return []
    }
    return decoded
}

/// The only packet in `bytes`, or nil if it is not complete.
private func decodeOne<Packet: SFTPPacket>(_: Packet.Type, _ bytes: Data) throws -> Packet? {
    var decoder = SFTPPacketDecoder<Packet>()
    decoder.append(bytes)
    let packet = try decoder.next()
    #expect(try decoder.next() == nil)
    return packet
}

private func expectRoundTrip<Packet: SFTPPacket>(_ packet: Packet) throws {
    let encoded = packet.encoded()
    #expect(encoded.prefix(4) == Data(u32(UInt32(encoded.count - 4))))
    #expect(encoded[4] == packet.typeByte)
    #expect(try decodeOne(Packet.self, encoded) == packet)
}

private func expectLastingFailure<Packet: SFTPPacket>(_: Packet.Type, _ bytes: Data) throws {
    var decoder = SFTPPacketDecoder<Packet>()
    decoder.append(bytes)
    let first = #expect(throws: VFSError.self) { try decoder.next() }
    #expect(isProtocolViolation(first))
    // More input does not make it recover.
    decoder.append(raw(102, u32(1), u32(0)))
    let second = #expect(throws: VFSError.self) { try decoder.next() }
    #expect(second == first)
}

/// What a decoder makes of a stream. The packets are encoded again, so that both directions have the same type;
/// equal bytes are equal packets.
private struct Outcome: Equatable {
    var packets: [Data] = []
    var failure: VFSError?
}

private func outcome(_ direction: Direction, _ chunks: [Data]) throws -> Outcome {
    switch direction {
    case .c2s: try outcome(SFTPRequest.self, chunks)
    case .s2c: try outcome(SFTPReply.self, chunks)
    }
}

private func outcome<Packet: SFTPPacket>(_: Packet.Type, _ chunks: [Data]) throws -> Outcome {
    var decoder = SFTPPacketDecoder<Packet>()
    var outcome = Outcome()
    do {
        for chunk in chunks {
            decoder.append(chunk)
            while let packet = try decoder.next() { outcome.packets.append(packet.encoded()) }
        }
    } catch let error as VFSError {
        outcome.failure = error
    }
    return outcome
}

private func expectSameWhenSplit(_ direction: Direction, _ bytes: Data, _ name: Comment) throws {
    let whole = try outcome(direction, [bytes])
    for index in 0...bytes.count {
        #expect(try outcome(direction, [bytes.prefix(index), bytes.dropFirst(index)]) == whole, name)
    }
    #expect(try outcome(direction, bytes.map { Data([$0]) }) == whole, name)
}
