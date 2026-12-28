import FTPBackend
import NIOCore
import NIOEmbedded
import TestSupport
import Testing
import VFS

struct Unit_FTP_ReplyParser {
    @Test func aSingleLineReply() throws {
        #expect(try parse("220 Service ready\r\n") == [Reply(220, "Service ready")])
        // Seen from servers: no text, no carriage return.
        #expect(try parse("200\r\n200 \r\n200 OK\n") == [Reply(200, ""), Reply(200, ""), Reply(200, "OK")])
    }

    @Test func aMultiLineReplyEndsAtItsCodeAndASpace() throws {
        let text = "230-Welcome\r\n 230 indented\r\n231 other code\r\n230-more\r\n\r\n230 Logged in\r\n"
        #expect(
            try parse(text) == [Reply(230, "Welcome", " 230 indented", "231 other code", "more", "", "Logged in")])
        #expect(try parse("211-\r\n211\r\n") == [Reply(211, "", "")])
    }

    @Test func bytesThatAreNotUTF8AreKept() throws {
        #expect(try parse([0x32, 0x35, 0x30, 0x20, 0xE9, 0xFF, 0x0D, 0x0A]).first?.lines == [[0xE9, 0xFF]])
    }

    /// The parser keeps the order in which the server sent them; the control connection makes sense of it.
    @Test func a226CanArriveBeforeThe150() throws {
        #expect(try parse("226 Done\r\n150 Opening\r\n") == [Reply(226, "Done"), Reply(150, "Opening")])
    }

    @Test(arguments: vectors)
    func aReplySplitAtAnyByteIsTheSame(_ vector: String) throws {
        let bytes = Array(vector.utf8)
        let whole = try parse(bytes)
        #expect(!whole.isEmpty)
        for split in 0...bytes.count {
            #expect(try decode([bytes[..<split], bytes[split...]]) == whole)
        }
        #expect(try decode(bytes.indices.map { bytes[$0...$0] }) == whole)
    }

    @Test func aReplyCutOffByTheEndOfTheConnectionIsDropped() throws {
        let channel = try decodingChannel()
        try channel.writeInbound(ByteBuffer(string: "226 Done\r\n211-Features\r\n UTF"))
        _ = try channel.finish()
        #expect(try replies(of: channel) == [Reply(226, "Done")])
    }

    // MARK: Limits

    @Test func aLineOfEightKiBIsTheLongest() throws {
        let longest = "220 " + String(repeating: "x", count: 8192 - 4)
        #expect(try parse(longest + "\r\n").count == 1)
        for tooLong in [longest + "x\r\n", longest + "x\n", "220-\r\n" + longest + "x\r\n"] {
            #expect(violates { try parse(tooLong) })
        }
        // Without its end, too, so that the buffer cannot grow for ever.
        #expect(violates { try parse(longest + "xx") })
    }

    @Test func aReplyOfAThousandLinesIsTheLongest() throws {
        func reply(lines: Int) -> String { "211-\r\n" + String(repeating: " x\r\n", count: lines - 2) + "211 End\r\n" }
        #expect(try parse(reply(lines: 1000)).first?.lines.count == 1000)
        #expect(violates { try parse(reply(lines: 1001)) })
    }

    @Test(arguments: [
        "\r\n", "hello\r\n", "22 x\r\n", "2200 x\r\n", "220x\r\n", "020 x\r\n", "620 x\r\n", " 220 x\r\n",
    ])
    func aLineThatIsNoReplyIsRefused(_ line: String) {
        #expect(violates { try parse(line) })
    }

    // MARK: Passive mode

    @Test(arguments: [
        ("Entering Passive Mode (192,168,1,2,195,80)", 50000), ("Entering Passive Mode 10,0,0,1,4,0", 1024),
        ("=127,0,0,1,255,255", 65535), ("Mode 2 (0,0,0,0,195,80).", 50000),
        ("Passive mode,10,0,0,1,4,0, ok", 1024),
    ])
    func thePortOfA227(_ text: String, _ port: Int) throws {
        #expect(try Reply(227, text).passivePort() == port)
    }

    @Test(arguments: [
        ("Entering Extended Passive Mode (|||50000|)", 50000), ("ok (!!!1024!)", 1024),
        ("Entering Extended Passive Mode (|1|192.0.2.1|50000|)", 50000),
        ("Entering Extended Passive Mode (|2|2001:db8::1|65535|)", 65535),
        ("Entering (EPSV) Mode (|||50000|) (now)", 50000),
    ])
    func thePortOfA229(_ text: String, _ port: Int) throws {
        #expect(try Reply(229, text).passivePort() == port)
    }

    @Test func thePortCanBeOnAnyLine() throws {
        #expect(try Reply(227, "Passive mode enabled", "Entering (1,2,3,4,195,80)").passivePort() == 50000)
        #expect(try Reply(229, "Passive (mode) enabled", "Entering (|||50000|)", "").passivePort() == 50000)
    }

    @Test(arguments: [
        Reply(227, ""), Reply(227, "Entering Passive Mode"), Reply(227, "(1,2,3,4,5)"), Reply(227, "(1,2,3,4,5,6,7)"),
        Reply(227, "(1,2,3,4,256,1)"), Reply(227, "(1,2,3,4,,1)"), Reply(227, "(1,2,3,4,99999999999999999999,1)"),
        Reply(227, "(2001:db8::1,195,80)"),
        // Below 1024 (security.md section 4.2).
        Reply(227, "(127,0,0,1,3,255)"), Reply(227, "(127,0,0,1,0,0)"), Reply(229, "(|||1023|)"),
        Reply(229, ""), Reply(229, "("), Reply(229, ")("), Reply(229, "()"), Reply(229, "(||||)"),
        Reply(229, "(|||65536|)"), Reply(229, "(|||99999999999999999999|)"), Reply(229, "(|||-5000|)"),
        Reply(229, "(|||+5000|)"), Reply(229, "(||5000|)"), Reply(229, "(|||5000)"), Reply(229, "(15000111)"),
    ])
    func aPassiveReplyWithoutAUsablePortIsRefused(_ reply: Reply) {
        #expect(violates { try reply.passivePort() })
    }

    // MARK: Features

    @Test func theFeatureList() throws {
        let reply = try #require(try parse(featReply).first)
        let features = Features(reply)
        #expect(features.supports("MDTM"))
        #expect(features.supports("utf8"))
        #expect(features["REST"] == ["STREAM"])
        #expect(features["AUTH"] == ["TLS", "SSL"])
        #expect(!features.supports("Features"))
        #expect(!features.supports("End"))
        #expect(!features.supports("HASH"))
        // Without the owner, which the server knows but does not send.
        #expect(features.mlstFacts == ["type", "size", "modify", "unix.mode"])
    }

    @Test func featuresInUnusualForms() {
        // The code in front of every line, and no space.
        #expect(Features(Reply(211, "Extensions", "SIZE", "MLST Type*;;Size", "End")).supports("SIZE"))
        #expect(Features(Reply(211, "", " MLST Type*;;Size", "End")).mlstFacts == ["type"])
        #expect(Features(Reply(211, "no features")) == Features(Reply(502, "Unknown command")))
        #expect(!Features(Reply(500, "a", " SIZE", "b")).supports("SIZE"))
        #expect(Features(Reply(211, "", " SIZE", "End")).mlstFacts.isEmpty)
    }

    /// The facts of one file, for the listing parser: the line keeps its bytes.
    @Test func theReplyToMLST() throws {
        let reply = try parse("250-Listing\r\n type=file;size=7; /a b\r\n250 End\r\n")
        #expect(reply == [Reply(250, "Listing", " type=file;size=7; /a b", "End")])
    }

    // MARK: Fuzzing

    @Test func mutatedRepliesNeverCrash() throws {
        var random = SeededGenerator(seed: 0x4D35_5430_33)
        let originals = vectors.map { Array($0.utf8) }
        var parsed = 0
        var refused = 0
        for _ in 0..<100_000 {
            var bytes = originals.randomElement(using: &random) ?? []
            for _ in 0..<Int.random(in: 1...4, using: &random) { mutate(&bytes, using: &random) }
            do {
                for reply in try parse(bytes) {
                    parsed += 1
                    if !(100...599).contains(reply.code) { Issue.record("code \(reply.code)") }
                    _ = Features(reply)
                    for code in [227, 229] {
                        if let port = try? Reply(code: code, lines: reply.lines).passivePort(),
                            !(1024...65535).contains(port)
                        {
                            Issue.record("port \(port)")
                        }
                    }
                }
            } catch VFSError.protocolViolation {
                refused += 1
            }
        }
        // Both ways out were taken often.
        #expect(parsed > 10_000)
        #expect(refused > 10_000)
    }

    private func mutate(_ bytes: inout [UInt8], using random: inout SeededGenerator) {
        let place = Int.random(in: 0...bytes.count, using: &random)
        switch Int.random(in: 0..<5, using: &random) {
        case 0 where place < bytes.count: bytes[place] ^= 1 << UInt8.random(in: 0..<8, using: &random)
        case 1: bytes.removeSubrange(place...)
        case 2: bytes.insert(UInt8.random(in: 0...255, using: &random), at: place)
        case 3: bytes.insert(contentsOf: Array("\r\n0(|,;* -".utf8).shuffled(using: &random).prefix(3), at: place)
        default: bytes.insert(contentsOf: bytes[place...].prefix(40), at: place)
        }
    }
}

private let featReply = """
    211-Features:\r
     AUTH TLS\r
     AUTH SSL\r
     MDTM\r
     MLST type*;size*;modify*;UNIX.mode*;UNIX.owner;\r
     REST STREAM\r
     UTF8\r
    211 End\r

    """

private let vectors = [
    "220 Service ready\r\n", "230-Welcome\r\n 230 indented\r\n230-more\r\n230 Logged in\r\n", featReply,
    "227 Entering Passive Mode (192,168,1,2,195,80)\r\n", "229 Entering Extended Passive Mode (|||50000|)\r\n",
    "229 Extended (|2|2001:db8::1|50000|)\r\n", "226 Done\r\n150 Opening\r\n", "200\n200 \n",
    "250-Listing\r\n type=file;size=7; /a b\r\n250 End\r\n", "257 \"/höme\" is current\r\n",
]

extension Reply {
    fileprivate init(_ code: Int, _ lines: String...) {
        self.init(code: code, lines: lines.map { Array($0.utf8) })
    }
}

private func parse(_ text: String) throws -> [Reply] { try parse(Array(text.utf8)) }

private func parse(_ bytes: [UInt8]) throws -> [Reply] {
    var parser = ReplyParser()
    var buffer = ByteBuffer(bytes: bytes)
    var replies: [Reply] = []
    while let reply = try parser.decode(buffer: &buffer) { replies.append(reply) }
    return replies
}

private func violates(_ body: () throws -> some Any) -> Bool {
    do {
        _ = try body()
        return false
    } catch VFSError.protocolViolation {
        return true
    } catch {
        return false
    }
}

private func decodingChannel() throws -> EmbeddedChannel {
    let channel = EmbeddedChannel()
    try channel.pipeline.syncOperations.addHandler(ByteToMessageHandler(ReplyParser()))
    return channel
}

/// What NIO makes of `parts` when they arrive one after the other.
private func decode(_ parts: [ArraySlice<UInt8>]) throws -> [Reply] {
    let channel = try decodingChannel()
    for part in parts { try channel.writeInbound(ByteBuffer(bytes: part)) }
    return try replies(of: channel)
}

private func replies(of channel: EmbeddedChannel) throws -> [Reply] {
    var replies: [Reply] = []
    while let reply = try channel.readInbound(as: Reply.self) { replies.append(reply) }
    return replies
}
