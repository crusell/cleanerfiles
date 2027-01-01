import Foundation
import SSHTransport
import TestSupport
import Testing
import VFS

@testable import SCPBackend

private typealias Channel = SCPChannelDouble
private typealias Step = SCPChannelDouble.Step

private let marker = Data("0123456789abcdef0123456789abcdef".utf8)
private let started = marker + Data("\n".utf8)
private let content = SeededContent(seed: 9)
private let ok = Step.send("\0")
private let answer = Step.expect("\0")
private let lostBySSH = VFSError.other(domain: "ssh", code: 255, message: "text")
private let sizes = [0, 1, 10 << 20]

@Suite(.tags(.unit, .ssh), .timeLimit(.minutes(2)))
struct Unit_SCP_Wire {
    private let path: VFSPath

    init() throws {
        path = try VFSPath.root.appending("folder").appending("file")
    }

    // MARK: Whole transfers

    @Test(arguments: sizes)
    func aDownloadDeliversTheFile(size: Int) async throws {
        let channel = download(record: "C0640 \(size) name\n", data: SCPBytes(content, count: size))
        let source = try await start(channel)
        #expect(source.size == UInt64(size))
        #expect(source.permissions == 0o640)
        #expect(source.modified == nil)
        #expect(try await isContent(source, count: size))
        #expect(channel.isFinished)
        // As the conformance suite asks of every source.
        #expect(try await source.read(upTo: 10) == nil)
        await source.close()
        #expect(channel.closeCount == 1)
    }

    @Test(arguments: sizes)
    func anUploadSendsTheFile(size: Int) async throws {
        let channel = Channel([
            .send(started), ok, .expect("C0644 \(size) f\n"), ok, .expect(SCPBytes(content, count: size)), answer, ok,
        ])
        let sink = try await start(upload(size), channel)
        try await send(0..<size, to: sink)
        // `close()` gives scp only 500 ms, so it must not come before the answer.
        #expect(channel.closeCount == 0)
        try await sink.finish()
        #expect(channel.isFinished)
        await sink.abort()
        #expect(channel.closeCount == 1)
    }

    @Test func modificationTimesTravelInTRecords() async throws {
        let upChannel = Channel([
            .send(started), ok, .expect("T1700000000 0 1700000000 0\n"), ok, .expect("C4755 1 f\n"), ok, .expect("x"),
            answer, ok,
        ])
        let header = try SCPUploadHeader(
            WriteOptions(mode: .create, expectedSize: 1, modified: time(1_700_000_000), permissions: 0o4755))
        let sink = try await start(header, upChannel)
        try await sink.write(Data("x".utf8))
        try await sink.finish()
        #expect(upChannel.isFinished)

        let downChannel = Channel([
            .send(started), answer, .send("T1700000000 999999 1600000000 0\n"), answer, .send("C0644 1 f\n"), answer,
            .send("x"), ok, answer,
        ])
        let source = try await start(downChannel)
        #expect(source.modified == 1_700_000_000)
        #expect(try await all(source) == Data("x".utf8))
        #expect(downChannel.isFinished)
    }

    /// The exchanges that spike S12 recorded, the same on five servers.
    @Test(arguments: [Int.max, 1])
    func theRecordedExchanges(pieceSize: Int) async throws {
        let exchanges = try recordedExchanges()
        #expect(
            exchanges.map(\.title) == [
                "upload 0 bytes", "download 0 bytes", "upload 1024 bytes", "download 1024 bytes", "upload -p",
                "download -p",
            ])
        for exchange in exchanges {
            let channel = Channel([.send(started)] + exchange.steps, options: .init(pieceSize: pieceSize))
            let modified: Int64? = exchange.title.hasSuffix("-p") ? 1_700_000_000 : nil
            if exchange.title.hasPrefix("upload") {
                let header = try SCPUploadHeader(
                    WriteOptions(
                        mode: .truncate, expectedSize: UInt64(exchange.payload.count), modified: modified.map(time)))
                let sink = try await start(header, channel)
                try await sink.write(exchange.payload)
                try await sink.finish()
            } else {
                let source = try await start(channel)
                #expect(source.modified == modified)
                #expect(try await all(source) == exchange.payload)
            }
            #expect(channel.isFinished, "\(exchange.title)")
            #expect(channel.closeCount == 1)
        }
    }

    @Test(arguments: [1, 7, 4096])
    func deliveryInPieces(pieceSize: Int) async throws {
        let size = 10_000
        // Also pieces that are longer than what was asked for.
        for ignoresCount in [false, true] {
            let channel = download(
                record: "T5 0 5 0\n", "C0644 \(size) name\n", data: SCPBytes(content, count: size),
                options: .init(pieceSize: pieceSize, ignoresCount: ignoresCount))
            #expect(try await isContent(start(channel), count: size, chunk: 100))
            #expect(channel.isFinished)
        }
    }

    // MARK: Start-up text

    @Test(arguments: [
        "Welcome\n", "no newline", "\u{1}scp: No such file or directory\n\0C0644 1 f\n",
        "0123456789abcdef0123456789abcde\n", "0123456789abcdef0123456789abcdef", "0123456789abcdef0123456789abcdefX\n",
    ])
    func textBeforeTheMarkerIsSkipped(noise: String) async throws {
        for pieceSize in [1, 31, Int.max] {
            let channel = download(
                noise: Data(noise.utf8), record: "C0644 3 f\n", data: SCPBytes(Data("abc".utf8)),
                options: .init(pieceSize: pieceSize))
            #expect(try await all(start(channel)) == Data("abc".utf8))
        }
    }

    @Test(arguments: [Int.max, 1000, 31])
    func theNoiseHasALimit(pieceSize: Int) async throws {
        let limit = 64 << 10
        let atLimit = download(
            noise: Data(repeating: 0x61, count: limit), record: "C0644 0 f\n", data: SCPBytes(Data()),
            options: .init(pieceSize: pieceSize))
        #expect(try await all(start(atLimit)).isEmpty)

        let past = Channel(
            [.send(Data(repeating: 0x61, count: limit + 1) + started)], options: .init(pieceSize: pieceSize))
        await expectViolation { _ = try await start(past) }
        #expect(past.closeCount == 1)
        // Without a marker it does not wait for one for ever.
        let endless = Channel(
            [.send(Data(repeating: 0x0A, count: limit + 100))], options: .init(pieceSize: pieceSize))
        await expectViolation { _ = try await start(upload(1), endless) }
        #expect(endless.closeCount == 1)
    }

    /// Nothing of the shell's own start-up text counts as the reason of a failure.
    @Test func standardErrorBeforeTheMarkerIsIgnored() async throws {
        let noise = Data("bash: Permission denied\nno newline".utf8)
        let channel = Channel(
            [.send(started), answer, .end()],
            options: .init(status: 1, standardError: noise + started + Data("scp: No such file or directory\n".utf8)))
        await expect(.notFound(path)) { _ = try await start(channel) }

        #expect(
            SCPFailure.text(ofStandardError: noise + started + Data("a\nb".utf8), after: marker) == Data("a\nb".utf8))
        #expect(SCPFailure.text(ofStandardError: noise, after: marker) == noise)
        #expect(SCPFailure.text(ofStandardError: Data(), after: marker).isEmpty)
        #expect(SCPFailure.text(ofStandardError: started, after: marker).isEmpty)
    }

    // MARK: Limits and malformed records

    @Test(arguments: [Int.max, 1])
    func aLineHasALimit(pieceSize: Int) async throws {
        let limit = 8 << 10
        let options = Channel.Options(pieceSize: pieceSize)
        let record = "0644 0 "
        let atLimit = record + String(repeating: "n", count: limit - record.count)
        #expect(
            try await all(start(download(record: "C\(atLimit)\n", data: SCPBytes(Data()), options: options))).isEmpty)
        await expectViolation {
            _ = try await start(Channel([.send(started), answer, .send("C\(atLimit)n\n")], options: options))
        }
        // It must not wait for the newline.
        await expectViolation {
            _ = try await start(Channel([.send(started), answer, .send("C\(atLimit)n")], options: options))
        }

        let message = ": Permission denied"
        let text = String(repeating: "p", count: limit - message.count) + message
        await expect(.permissionDenied(path)) {
            _ = try await start(Channel([.send(started), answer, .send("\u{1}\(text)\n")], options: options))
        }
        await expectViolation {
            _ = try await start(upload(1), Channel([.send(started), .send("\u{1}p\(text)\n")], options: options))
        }
    }

    @Test func theLargestSizeIsAnnounced() async throws {
        let channel = Channel([.send(started), answer, .send("C0644 18446744073709551615 f\n"), answer])
        let source = try await start(channel)
        #expect(source.size == .max)
        await source.close()

        let up = Channel([.send(started), ok, .expect("C0644 18446744073709551615 f\n"), ok, .expect("ab")])
        let options = WriteOptions(mode: .truncate, expectedSize: .max)
        let sink = try await start(SCPUploadHeader(options), up)
        try await sink.write(Data("ab".utf8))
        await sink.abort()
        #expect(up.closeCount == 1)
    }

    @Test(arguments: [
        // Other records, and none.
        "D0755 0 f\n", "E\n", "\0", "X", "\n", " C0644 1 f\n", "c0644 1 f\n",
        // Two T records, and T without C.
        "T1 0 1 0\nT1 0 1 0\n", "T1 0 1 0\nD0755 0 f\n", "T1 0 1 0\n\0",
        "T\n", "T1\n", "T1 0 1\n", "T1 0 1 0 0\n", "T-1 0 1 0\n", "T1  1 0\n", "T1 0 1 x\n",
        "T9223372036854775808 0 1 0\n", "T18446744073709551616 0 1 0\n",
        "C\n", "C0644\n", "C0644 1\n", "C0644  f\n", "C0644 -1 f\n", "C0644 +1 f\n", "C0644 1x f\n", "C0644 0x1 f\n",
        "C0644 18446744073709551616 f\n", "C0644 99999999999999999999999999999999999999999999 f\n",
        "C644 1 f\n", "C00644 1 f\n", "C0648 1 f\n", "C-644 1 f\n", "C0644\t1 f\n", "C06441 f\n",
        // Truncated.
        "", "T1 0", "T1 0 1 0\n", "C", "C0644 1 f",
    ])
    func aRecordThatDoesNotFitIsRefused(records: String) async throws {
        for pieceSize in [1, Int.max] {
            // A server that does not wait for the answers.
            let channel = Channel(
                [.send(started + Data(records.utf8)), .end()],
                options: .init(pieceSize: pieceSize, ignoresWrites: true))
            await expectViolation { _ = try await start(channel) }
            #expect(channel.closeCount == 1)
        }
    }

    @Test(arguments: ["C0644 0 f\n", "\u{3}", "x"])
    func anUploadRefusesAnyOtherAnswer(answer: String) async throws {
        for step in 0..<3 {
            var steps: [Step] = [.send(started), ok, .expect("T1 0 1 0\n"), ok, .expect("C0644 0 f\n"), ok]
            steps = steps.prefix(1 + 2 * step) + [.send(answer)]
            let channel = Channel(steps)
            let header = try SCPUploadHeader(WriteOptions(mode: .create, expectedSize: 0, modified: time(1)))
            await expectViolation { _ = try await start(header, channel) }
            #expect(channel.closeCount == 1)
        }
        let channel = Channel([.send(started), ok, .expect("C0644 0 f\n"), ok, .expect("\0"), .send(answer)])
        let sink = try await start(upload(0), channel)
        await expectViolation { try await sink.finish() }
        #expect(channel.closeCount == 1)
    }

    // MARK: Downloads that go wrong

    @Test(
        arguments: [
            ([Step.end()], 0, "", nil),
            ([.end()], 255, "", .connectionLost),
            ([.end()], 1, "scp: something\n", .other(domain: "scp", code: 1, message: "scp: something")),
            ([.end()], 1, "scp: /x: Permission denied\n", .insufficientSpace),
            ([.end(.connectionLost)], 255, "", .connectionLost),
            ([.end(lostBySSH)], 255, "text", lostBySSH),
            ([.end(.timedOut)], 255, "scp: No space left on device", .timedOut),
            ([.send("x"), .end()], 0, "", nil),
            ([.send("\u{1}scp: read error\n")], 1, "", .other(domain: "scp", code: 1, message: "scp: read error")),
            ([.send("\u{2}scp: read error\n")], 1, "", .other(domain: "scp", code: 2, message: "scp: read error")),
            ([.send("\u{1}no newline"), .end()], 1, "", .other(domain: "scp", code: 1, message: "no newline")),
            ([.send("\u{1}scp: No space left on device\n")], 1, "", .insufficientSpace),
            ([.send("C0644 5 g\n")], 0, "", nil),
        ] as [([Step], Int32, String, VFSError?)])
    func aDownloadWithoutAGoodEndFails(end: [SCPChannelDouble.Step], status: Int32, text: String, error: VFSError?)
        async throws
    {
        // `Permission denied` needs a path, which the arguments cannot make.
        let error = text.contains("Permission") ? .permissionDenied(path) : error
        // After all of the data; and, where the server just stops, also within the data.
        for sent in [5, 3] {
            if sent < 5, case .send = end[0] { continue }
            let channel = Channel(
                [.send(started), answer, .send("C0644 5 f\n"), answer, .send(SCPBytes(content, count: sent))] + end,
                options: .init(status: status, standardError: started + Data(text.utf8)))
            let source = try await start(channel)
            #expect(try await source.read(upTo: 100)?.count == sent)
            let read = { _ = try await source.read(upTo: 100) }
            if let error { await expect(error, from: read) } else { await expectViolation(read) }
            await expect(.connectionLost, from: read)
            await source.close()
            #expect(channel.closeCount == 1)
        }
    }

    @Test(arguments: [false, true])
    func moreThanAnnouncedIsNotDelivered(ignoresCount: Bool) async throws {
        let channel = Channel(
            [.send(started), answer, .send("C0644 5 f\n"), answer, .send("12345678\0"), .end()],
            options: .init(ignoresCount: ignoresCount))
        let source = try await start(channel)
        #expect(try await source.read(upTo: 100) == Data("12345".utf8))
        await expectViolation { _ = try await source.read(upTo: 100) }
        #expect(channel.closeCount == 1)
    }

    // MARK: Uploads that go wrong

    @Test func aFullDiskAfterTheData() async throws {
        let channel = Channel(
            [
                .send(started), ok, .expect("C0644 3 f\n"), ok, .expect("abc"), answer,
                .send("\u{1}scp: /full/x: No space left on device\n"),
            ], options: .init(status: 1))
        let sink = try await start(upload(3), channel)
        try await sink.write(Data("abc".utf8))
        await expect(.insufficientSpace) { try await sink.finish() }
        #expect(channel.isFinished)
        await sink.abort()
        #expect(channel.closeCount == 1)
    }

    /// scp says why and ends, so the next write finds nobody.
    @Test(arguments: [VFSError.connectionLost, lostBySSH])
    func aWriteThatFailsLooksForTheReason(error: VFSError) async throws {
        let record = "C0644 3 f\n"
        let cases: [([Step], Int32, String, VFSError)] = [
            ([.send("\u{1}scp: /x: No space left on device\n"), .end()], 1, "", .insufficientSpace),
            ([.end()], 1, "scp: /x: Read-only file system\n", .readOnly),
            ([.end(lostBySSH)], 255, "Disk quota exceeded", .quotaExceeded),
            ([.end()], 127, "sh: scp: not found\n", .unsupported(operation: "scp")),
            ([.end()], 1, "scp: something\n", error),
            ([.end()], 0, "", error),
        ]
        for (end, status, text, expected) in cases {
            let channel = Channel(
                [.send(started), ok, .expect(record), ok] + end,
                options: .init(
                    status: status, standardError: started + Data(text.utf8),
                    writeFailure: (after: record.utf8.count, error: error)))
            let sink = try await start(upload(3), channel)
            await expect(expected) { try await sink.write(Data("abc".utf8)) }
            #expect(channel.closeCount == 1)
            await expect(.connectionLost) { try await sink.write(Data("abc".utf8)) }
            await expect(.connectionLost) { try await sink.finish() }
        }
        // The first byte of a download meets the same.
        let channel = Channel(
            [.send(started), .send("\u{1}scp: /x: not a regular file\n"), .end()],
            options: .init(status: 1, writeFailure: (after: 0, error: error)))
        await expect(.isADirectory(path)) { _ = try await start(channel) }
        #expect(channel.closeCount == 1)
    }

    @Test func otherErrorsOfTheChannelPassThrough() async throws {
        let read = Channel([.send(started), .end(.serverBusy())], options: .init(status: 127))
        await expect(.serverBusy()) { _ = try await start(upload(1), read) }
        #expect(read.closeCount == 1)
        let write = Channel([.send(started)], options: .init(status: 127, writeFailure: (after: 0, error: .timedOut)))
        await expect(.timedOut) { _ = try await start(write) }
        #expect(write.closeCount == 1)
    }

    @Test func theNumberOfBytesMustFit() async throws {
        for chunks in [["abcd"], ["ab", "cd"], ["abc", "d"]] {
            let channel = Channel([
                .send(started), ok, .expect("C0644 3 f\n"), ok, .expect("abc"), .expect("never"),
            ])
            let sink = try await start(upload(3), channel)
            for chunk in chunks.dropLast() { try await sink.write(Data(chunk.utf8)) }
            await expectWrongCount { try await sink.write(Data(chunks.last!.utf8)) }
            await expect(.connectionLost) { try await sink.finish() }
            #expect(channel.closeCount == 1)
        }
        for chunk in ["", "ab"] {
            // The double would report the final 0x00.
            let channel = Channel([.send(started), ok, .expect("C0644 3 f\n"), ok, .expect("abc")])
            let sink = try await start(upload(3), channel)
            try await sink.write(Data(chunk.utf8))
            await expectWrongCount { try await sink.finish() }
            await expect(.connectionLost) { try await sink.write(Data("c".utf8)) }
            #expect(channel.closeCount == 1)
        }
    }

    // MARK: The header

    @Test func theHeaderOfAnUpload() throws {
        let plain = try SCPUploadHeader(WriteOptions(mode: .truncate, expectedSize: 7))
        #expect(plain.size == 7)
        #expect(plain.permissions == 0o644)
        #expect(plain.modified == nil)
        func header(modified: Int64? = nil, permissions: UInt16? = nil) throws -> SCPUploadHeader {
            try SCPUploadHeader(
                WriteOptions(
                    mode: .create, expectedSize: 0, modified: modified.map(time), permissions: permissions))
        }
        #expect(try header(permissions: 0xFFFF).permissions == 0o7777)
        #expect(try header(permissions: 0o100600).permissions == 0o600)
        #expect(try header(permissions: 0).permissions == 0)
        #expect(try header(modified: 0).modified == 0)
        #expect(try header(modified: -1).modified == nil)
        #expect(try header(modified: .max).modified == .max)
        #expect(throws: VFSError.unsupported(operation: "upload of unknown size")) {
            try SCPUploadHeader(WriteOptions(mode: .create))
        }
        #expect(throws: VFSError.unsupported(operation: "resume")) {
            try SCPUploadHeader(WriteOptions(mode: .resume(at: 0), expectedSize: 1))
        }
    }

    // MARK: The error table

    private static let rows = [
        "No such file or directory", "Permission denied", "Operation not permitted", "File exists",
        "Directory not empty", "Not a directory", "Is a directory", "not a regular file", "No space left on device",
        "Disk quota exceeded", "Quota exceeded", "Read-only file system",
    ]

    private func error(ofRow row: Int) -> VFSError {
        [
            .notFound(path), .permissionDenied(path), .permissionDenied(path), .alreadyExists(path),
            .directoryNotEmpty(path), .notADirectory(path), .isADirectory(path), .isADirectory(path),
            .insufficientSpace, .quotaExceeded, .quotaExceeded, .readOnly,
        ][row]
    }

    @Test(arguments: rows.indices)
    func everyRowOfTheTable(row: Int) async throws {
        let expected = error(ofRow: row)
        let text = Self.rows[row]
        let mixed = String(text.enumerated().map { Character($0 % 2 == 0 ? $1.uppercased() : $1.lowercased()) })
        for message in [text, mixed, text.uppercased()] {
            // A path in front that has the text of any other row.
            for other in Self.rows {
                for line in ["scp: /a/\(other): \(message)\n", "scp: \(message)\nscp: \(other)\n"] {
                    #expect(SCPFailure.known(Data(line.utf8), status: nil, path: path, command: "mv") == expected)
                    #expect(SCPFailure.error(Data(line.utf8), status: 1, path: path, command: "mv") == expected)
                }
            }
            // A warning and a fatal error, in both directions.
            for type in ["\u{1}", "\u{2}"] {
                let record = Step.send("\(type)scp: /a/b: \(message)\n")
                let down = Channel([.send(started), answer, record], options: .init(status: 1))
                await expect(expected) { _ = try await start(down) }
                let up = Channel([.send(started), ok, .expect("C0644 1 f\n"), record], options: .init(status: 1))
                await expect(expected) { _ = try await start(upload(1), up) }
                #expect(down.closeCount == 1)
                #expect(up.closeCount == 1)
            }
        }
    }

    /// Lines of the spike's errors.txt, with other paths.
    @Test func linesOfRealServers() {
        let lines: [(String, Int32, VFSError)] = [
            ("ls: cannot access '/a/nope/': No such file or directory", 2, .notFound(path)),
            ("rmdir: '/a/ne': Directory not empty", 1, .directoryNotEmpty(path)),
            ("rm: '/a/ne' is a directory", 1, .isADirectory(path)),
            ("chmod: /etc/passwd: Operation not permitted", 1, .permissionDenied(path)),
            ("sh: 1: cfm-no-such-command: not found", 127, .unsupported(operation: "df")),
            ("sh: cfm-no-such-command: command not found", 127, .unsupported(operation: "df")),
            ("", 127, .unsupported(operation: "df")),
            ("sh: Permission denied", 127, .unsupported(operation: "df")),
            ("", 1, .other(domain: "scp", code: 1, message: "")),
            ("a\u{1B}[1mb\nsecond", 3, .other(domain: "scp", code: 3, message: "a\\u{1B}[1mb")),
        ]
        for (line, status, expected) in lines {
            #expect(SCPFailure.error(Data(line.utf8), status: status, path: path, command: "df") == expected)
        }
        #expect(SCPFailure.known(Data("something".utf8), status: 1, path: path, command: "df") == nil)
        #expect(SCPFailure.known(Data([0xFF, 0xFE, 0x0A]), status: nil, path: path, command: "df") == nil)
    }

    @Test func onlyTheStatusSaysThatSCPIsMissing() async throws {
        let missing = Channel(
            [.send(started), answer, .end()],
            options: .init(status: 127, standardError: started + Data("sh: scp: not found\n".utf8)))
        await expect(.unsupported(operation: "scp")) { _ = try await start(missing) }

        let text = "scp: /a/b: not found"
        for (type, code) in [("\u{1}", 1), ("\u{2}", 2)] {
            let channel = Channel([.send(started), .send("\(type)\(text)\n")], options: .init(status: 127))
            await expect(.other(domain: "scp", code: code, message: text)) { _ = try await start(upload(1), channel) }
        }
        let status = Channel(
            [.send(started), answer, .end()], options: .init(status: 1, standardError: started + Data(text.utf8)))
        await expect(.other(domain: "scp", code: 1, message: text)) { _ = try await start(status) }
    }

    // MARK: Cancelling and closing

    private enum Phase: CaseIterable {
        case marker, header, firstWrite, uploadHeader, data, status, lastAnswer, write, finish, finishWrite
    }
    private enum Ending: CaseIterable { case cancel, close }

    @Test(arguments: Phase.allCases, Ending.allCases)
    private func aCallThatWaitsIsReleased(phase: Phase, ending: Ending) async throws {
        let toHeader: [Step] = [.send(started), answer, .send("C0644 3 f\n"), answer]
        let toData: [Step] = [.send(started), ok, .expect("C0644 3 f\n"), ok]
        let recordLength = 10
        let channel: Channel
        let work: Task<Void, any Error>
        var close: (@Sendable () async -> Void)?
        switch phase {
        case .marker, .header, .firstWrite:
            // Nobody has the source yet, so only cancelling can end these.
            guard ending == .cancel else { return }
            channel = Channel(
                phase == .marker ? [.send("noise")] : [.send(started), answer],
                options: .init(blocksWritesAfter: phase == .firstWrite ? 0 : nil))
            work = Task { [path] in _ = try await SCPDownload.start(path, on: channel, startMarker: marker) }
        case .uploadHeader:
            guard ending == .cancel else { return }
            channel = Channel([.send(started), ok, .expect("C0644 3 f\n")])
            let header = try upload(3)
            work = Task { [path] in _ = try await SCPUpload.start(header, to: path, on: channel, startMarker: marker) }
        case .data, .status, .lastAnswer:
            let data: [Step] = [[], [.send("abc")], [.send("abc"), ok]][
                [.data, .status, .lastAnswer].firstIndex(of: phase)!]
            channel = Channel(toHeader + data, options: .init(blocksWritesAfter: phase == .lastAnswer ? 2 : nil))
            let source = try await start(channel)
            if phase != .data { #expect(try await source.read(upTo: 3)?.count == 3) }
            close = { await source.close() }
            work = Task { _ = try await source.read(upTo: 3) }
        case .write, .finish, .finishWrite:
            let limit: Int? = [.write: recordLength, .finishWrite: recordLength + 3][phase]
            channel = Channel(toData + [.expect("abc"), answer], options: .init(blocksWritesAfter: limit))
            let sink = try await start(upload(3), channel)
            if phase != .write { try await sink.write(Data("abc".utf8)) }
            close = { await sink.abort() }
            work = Task {
                if phase == .write { try await sink.write(Data("abc".utf8)) } else { try await sink.finish() }
            }
        }

        try await waitUntil { channel.waiting == 1 }
        let error = try await withDeadline(.seconds(1)) { [close] in
            if ending == .cancel { work.cancel() } else { await close?() }
            return await #expect(throws: VFSError.self) { try await work.value }
        }
        #expect(error == (ending == .cancel ? .cancelled : .connectionLost))
        await close?()
        #expect(channel.closeCount == 1)
        #expect(channel.waiting == 0)
    }

    @Test func callsAfterTheEnd() async throws {
        let down = Channel([.send(started), answer, .send("C0644 3 f\n"), answer, .send("abc"), ok])
        let source = try await start(down)
        await source.close()
        await source.close()
        await expect(.connectionLost) { _ = try await source.read(upTo: 3) }
        #expect(down.closeCount == 1)

        let up = Channel([.send(started), ok, .expect("C0644 0 f\n"), ok, answer, ok])
        let sink = try await start(upload(0), up)
        try await sink.finish()
        await expect(.connectionLost) { try await sink.finish() }
        await expect(.connectionLost) { try await sink.write(Data()) }
        await sink.abort()
        #expect(up.closeCount == 1)
    }

    /// Nobody should do this, but it must neither trap nor deliver a byte twice.
    @Test func twoReadsAtOnce() async throws {
        let channel = Channel([.send(started), answer, .send("C0644 3 f\n"), answer])
        let source = try await start(channel)
        let first = Task { try await source.read(upTo: 3) }
        try await waitUntil { channel.waiting == 1 }
        await #expect(throws: VFSError.self) { try await source.read(upTo: 3) }
        await source.close()
        await expect(.connectionLost) { _ = try await first.value }
    }

    /// The final 0x00 of a `finish` must not get into data that is still on its way.
    @Test func twoWritesAtOnce() async throws {
        let channel = Channel(
            [.send(started), ok, .expect("C0644 3 f\n"), ok, .expect("abc")], options: .init(blocksWritesAfter: 10))
        let sink = try await start(upload(3), channel)
        let first = Task { try await sink.write(Data("abc".utf8)) }
        try await waitUntil { channel.waiting == 1 }
        try await withDeadline(.seconds(1)) {
            await expectWrongCount { try await sink.finish() }
            await expectWrongCount { try await sink.write(Data()) }
        }
        #expect(channel.waiting == 1)
        await sink.abort()
        await expect(.connectionLost) { try await first.value }
    }

    /// `SSHChannel` does not say which errors it throws.
    @Test func aCancellationErrorOfTheChannelMeansCancelled() async throws {
        await expect(.cancelled) {
            _ = try await SCPDownload.start(path, on: CancelledChannel(), startMarker: marker)
        }
    }

    // MARK: Hostile servers

    @Test(arguments: 0..<8)
    func randomAndChangedStreams(seed: UInt64) async throws {
        var random = SeededGenerator(seed: seed)
        var complete = 0
        var failed = 0
        for round in 0..<400 {
            let isDownload = round % 2 == 0
            let size = Int.random(in: 0...40, using: &random)
            let valid =
                isDownload
                ? Data("T1700000000 0 1700000000 0\nC0644 \(size) f\n".utf8) + content.bytes(at: 0, count: size) + [0]
                : Data([0, 0, 0, 0])
            let stream = changed(valid, using: &random)
            let ends: [VFSError?] = [nil, .connectionLost, lostBySSH]
            let texts = ["", "scp: /x: Permission denied\n", "\u{FFFD}\u{1}", "not found"]
            let channel = Channel(
                [.send(started + stream), .end(ends.randomElement(using: &random)!)],
                options: .init(
                    status: [0, 1, 127, 255].randomElement(using: &random)!,
                    standardError: started + Data(texts.randomElement(using: &random)!.utf8),
                    pieceSize: Int.random(in: 1...60, using: &random), ignoresCount: Bool.random(using: &random),
                    ignoresWrites: true))
            do {
                try await withDeadline(.seconds(30)) { [path] in
                    if isDownload {
                        let source = try await SCPDownload.start(path, on: channel, startMarker: marker)
                        var count: UInt64 = 0
                        while let data = try await source.read(upTo: 16) {
                            #expect(!data.isEmpty && data.count <= 16)
                            count += UInt64(data.count)
                        }
                        #expect(count == source.size)
                    } else {
                        let options = WriteOptions(
                            mode: .create, expectedSize: UInt64(size),
                            modified: Timestamp(seconds: 5, nanoseconds: 0, precision: .second, zoneKnown: true))
                        let sink = try await SCPUpload.start(
                            SCPUploadHeader(options), to: path, on: channel, startMarker: marker)
                        try await sink.write(content.bytes(at: 0, count: size))
                        try await sink.finish()
                        #expect(stream.prefix(4) == Data([0, 0, 0, 0]))
                    }
                }
                complete += 1
            } catch {
                failed += 1
                #expect(error is VFSError, "round \(round): \(error)")
            }
            #expect(channel.closeCount == 1)
            #expect(channel.waiting == 0)
        }
        #expect(complete > 20)
        #expect(failed > 100)
    }
}

// MARK: - Helpers

private struct CancelledChannel: SSHChannel {
    func write(_ data: Data) async throws { throw CancellationError() }
    func read(upTo count: Int) async throws -> Data? { throw CancellationError() }
    func readError() async -> Data { Data() }
    func close() async -> Int32 { 255 }
}

extension Unit_SCP_Wire {
    private func start(_ channel: Channel) async throws -> SCPDownload {
        try await SCPDownload.start(path, on: channel, startMarker: marker)
    }

    private func start(_ header: SCPUploadHeader, _ channel: Channel) async throws -> SCPUpload {
        try await SCPUpload.start(header, to: path, on: channel, startMarker: marker)
    }
}

/// A server that sends one file. The last record is the one before the data.
private func download(
    noise: Data = Data(), record records: String..., data: SCPBytes, options: Channel.Options = .init()
) -> Channel {
    Channel(
        [.send(noise + started), answer] + records.flatMap { [.send($0), answer] } + [.send(data), ok, answer],
        options: options)
}

private func upload(_ size: Int) throws -> SCPUploadHeader {
    try SCPUploadHeader(WriteOptions(mode: .truncate, expectedSize: UInt64(size)))
}

private func time(_ seconds: Int64) -> Timestamp {
    Timestamp(seconds: seconds, nanoseconds: 0, precision: .second, zoneKnown: true)
}

private func send(_ range: Range<Int>, to sink: SCPUpload) async throws {
    for offset in stride(from: range.lowerBound, to: range.upperBound, by: 256 << 10) {
        try await sink.write(content.bytes(at: UInt64(offset), count: min(256 << 10, range.upperBound - offset)))
    }
}

/// Compares while it reads, so that no second copy of a large file is held.
private func isContent(_ source: SCPDownload, count: Int, chunk: Int = 256 << 10) async throws -> Bool {
    var offset = 0
    while let data = try await source.read(upTo: chunk) {
        guard !data.isEmpty, data.count <= chunk, data == content.bytes(at: UInt64(offset), count: data.count) else {
            return false
        }
        offset += data.count
    }
    return offset == count
}

private func all(_ source: SCPDownload) async throws -> Data {
    var result = Data()
    while let data = try await source.read(upTo: 1000) { result.append(data) }
    return result
}

private func expect(
    _ error: VFSError, sourceLocation: SourceLocation = #_sourceLocation, from body: () async throws -> Void
) async {
    await #expect(throws: error, sourceLocation: sourceLocation) { try await body() }
}

private func expectViolation(
    sourceLocation: SourceLocation = #_sourceLocation, _ body: () async throws -> Void
) async {
    let error = await #expect(throws: VFSError.self, sourceLocation: sourceLocation) { try await body() }
    guard let error else { return }
    if case .protocolViolation = error { return }
    Issue.record("\(error) is not a protocol violation", sourceLocation: sourceLocation)
}

/// Or that two calls overlapped.
private func expectWrongCount(
    sourceLocation: SourceLocation = #_sourceLocation, _ body: () async throws -> Void
) async {
    let error = await #expect(throws: VFSError.self, sourceLocation: sourceLocation) { try await body() }
    guard let error else { return }
    if case .other("scp", 0, _) = error { return }
    Issue.record("\(error) does not say that the count is wrong", sourceLocation: sourceLocation)
}

/// The stream with a few changes, or nothing but random bytes.
private func changed(_ stream: Data, using random: inout SeededGenerator) -> Data {
    var bytes = [UInt8](stream)
    let interesting: [UInt8] = [0, 1, 2, 10, 32, 48, 57, 67, 68, 69, 84, 255]
    switch Int.random(in: 0..<10, using: &random) {
    case 0: return stream
    case 1:
        return Data((0..<Int.random(in: 0...80, using: &random)).map { _ in UInt8.random(in: 0...255, using: &random) })
    case 2:
        return Data(
            (0..<Int.random(in: 0...80, using: &random)).map { _ in interesting.randomElement(using: &random)! })
    default: break
    }
    for _ in 0..<Int.random(in: 1...3, using: &random) where !bytes.isEmpty {
        let index = bytes.indices.randomElement(using: &random)!
        switch Int.random(in: 0..<6, using: &random) {
        case 0: bytes[index] ^= 1 << UInt8.random(in: 0..<8, using: &random)
        case 1: bytes[index] = interesting.randomElement(using: &random)!
        case 2: bytes.insert(interesting.randomElement(using: &random)!, at: index)
        case 3: bytes.remove(at: index)
        case 4: bytes.removeSubrange(index...)
        default: bytes.insert(contentsOf: bytes[index...].prefix(30), at: index)
        }
    }
    return Data(bytes)
}

// MARK: - The recorded exchanges

private struct RecordedExchange {
    let title: String
    var steps: [Step] = []
    var payload = Data()
}

/// `Fixtures/scp/transcript.txt`: `>` is what the client sent, `<` what the server sent, as Python writes bytes.
private func recordedExchanges() throws -> [RecordedExchange] {
    var exchanges: [RecordedExchange] = []
    for line in String(decoding: try Fixtures.data("scp/transcript.txt"), as: UTF8.self).split(separator: "\n") {
        if line.hasPrefix("# ") {
            exchanges.append(RecordedExchange(title: String(line.dropFirst(2))))
            continue
        }
        var bytes = try pythonBytes(line.dropFirst(2))
        let shortened = Data("...<1024 bytes>".utf8)
        if bytes.suffix(shortened.count) == shortened {
            bytes = bytes.dropLast(shortened.count) + content.bytes(at: 0, count: 1024 - 32)
            try #require(bytes.count == 1024)
            exchanges[exchanges.count - 1].payload = bytes
        }
        exchanges[exchanges.count - 1].steps.append(line.hasPrefix(">") ? .expect(SCPBytes(bytes)) : .send(bytes))
    }
    return exchanges
}

private func pythonBytes(_ literal: Substring) throws -> Data {
    var rest = Array(literal.utf8.dropFirst(2).dropLast())[...]
    var result = Data()
    while let byte = rest.popFirst() {
        guard byte == UInt8(ascii: "\\") else {
            result.append(byte)
            continue
        }
        let escaped = try #require(rest.first)
        rest = rest.dropFirst()
        switch escaped {
        case UInt8(ascii: "n"): result.append(0x0A)
        case UInt8(ascii: "r"): result.append(0x0D)
        case UInt8(ascii: "t"): result.append(0x09)
        case UInt8(ascii: "x"):
            result.append(try #require(UInt8(String(decoding: rest.prefix(2), as: UTF8.self), radix: 16)))
            rest = rest.dropFirst(2)
        default: result.append(escaped)
        }
    }
    return result
}
