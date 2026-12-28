import Diagnostics
import Synchronization
import TestSupport
import Testing

/// Collects what a sink or hook received.
private final class Box<Element: Sendable>: Sendable {
    private let storage = Mutex<[Element]>([])
    var elements: [Element] { storage.withLock { $0 } }
    func append(_ element: Element) { storage.withLock { $0.append(element) } }
}

private func capturedLines(_ body: (Log) -> Void) -> [Log.Line] {
    let box = Box<Log.Line>()
    body(Log(.sftpBackend) { box.append($0) })
    return box.elements
}

private func values(_ line: Log.Line) -> [LogValue] {
    line.segments.compactMap { segment in
        if case .value(let value) = segment { value } else { nil }
    }
}

@Suite(.tags(.unit, .security))
struct Unit_Security_Redaction {
    // MARK: Secret

    @Test func secretPrintsRedacted() {
        let secret = Secret(bytes: Array("hunter2".utf8))
        #expect(secret.description == "<redacted>")
        #expect(secret.debugDescription == "<redacted>")
        #expect("\(secret)" == "<redacted>")
        #expect(String(reflecting: secret) == "<redacted>")
        let children = Mirror(reflecting: secret).children.map { "\($0.value)" }
        #expect(children == ["<redacted>"])
        var dumped = ""
        dump(secret, to: &dumped)
        #expect(!dumped.contains("hunter2"))
    }

    @Test func secretIsNotCodable() {
        let value: Any = Secret(bytes: [1, 2, 3])
        let type: Any.Type = Secret.self
        #expect(!(value is any Encodable))
        #expect(!(type is any Decodable.Type))
    }

    @Test func secretGivesItsBytes() {
        let secret = Secret(bytes: [1, 2, 3])
        #expect(secret.withUnsafeBytes { Array($0) } == [1, 2, 3])
        #expect(Secret(bytes: [UInt8]()).withUnsafeBytes { $0.count } == 0)
    }

    @Test(arguments: [0, 3, 4096])
    func secretIsOverwrittenOnRelease(count: Int) {
        let bytes = [UInt8](repeating: 0xAA, count: count)
        let box = Box<[UInt8]>()
        do {
            let secret = Secret(bytes: bytes) { box.append(Array($0)) }
            withExtendedLifetime(secret) {
                #expect(secret.withUnsafeBytes { Array($0) } == bytes)
                #expect(box.elements.isEmpty)
            }
        }
        #expect(box.elements == [[UInt8](repeating: 0, count: count)])
    }

    // MARK: LogValue

    @Test(arguments: [LogValue.host("hunter2"), .user("hunter2"), .path("hunter2"), .serverText("hunter2")])
    func logValueHidesItsTextInOrdinaryStrings(value: LogValue) {
        var dumped = ""
        dump(value, to: &dumped)
        for text in ["\(value)", String(reflecting: value), "\([value])", dumped] {
            #expect(!text.contains("hunter2"))
        }
    }

    // MARK: Server text

    @Test(arguments: [
        ("plain text \\ {}", "plain text \\ {}"),
        ("\u{1B}[31mred", "\\u{1B}[31mred"),
        ("a\r\nb", "a\\u{0D}\\u{0A}b"),
        ("\u{00}\u{7F}\u{85}\u{9F}", "\\u{00}\\u{7F}\\u{85}\\u{9F}"),
        ("a\u{202E}b", "a\\u{202E}b"),
        ("\u{2028}\u{2029}\u{202A}", "\\u{2028}\\u{2029}\\u{202A}"),
        ("\u{2066}\u{2067}\u{2068}\u{2069}", "\\u{2066}\\u{2067}\\u{2068}\\u{2069}"),
        ("\u{061C}\u{200E}\u{200F}", "\\u{61C}\\u{200E}\\u{200F}"),
        ("é€😀\u{200D}\u{2027}\u{202F}\u{2065}\u{206A}", "é€😀\u{200D}\u{2027}\u{202F}\u{2065}\u{206A}"),
    ])
    func controlAndBidiCharactersAreEscaped(input: String, expected: String) {
        #expect(Array(ServerText.cleaned(input).utf8) == Array(expected.utf8))
    }

    @Test(arguments: [
        (String(repeating: "a", count: 600), String(repeating: "a", count: 512)),
        // A multi-byte scalar that would end at byte 513 is left out whole.
        (String(repeating: "a", count: 511) + "é", String(repeating: "a", count: 511)),
        (String(repeating: "a", count: 508) + "😀", String(repeating: "a", count: 508) + "😀"),
        (String(repeating: "a", count: 509) + "😀b", String(repeating: "a", count: 509)),
        // An escape is never cut: six bytes fit after 506, not after 507.
        (String(repeating: "a", count: 506) + "\u{1B}z", String(repeating: "a", count: 506) + "\\u{1B}"),
        (String(repeating: "a", count: 507) + "\u{1B}z", String(repeating: "a", count: 507)),
        (String(repeating: "\u{202E}", count: 100_000), String(repeating: "\\u{202E}", count: 64)),
    ])
    func serverTextIsCutTo512Bytes(input: String, expected: String) {
        let cleaned = ServerText.cleaned(input)
        #expect(Array(cleaned.utf8) == Array(expected.utf8))
        #expect(cleaned.utf8.count <= 512)
        #expect(ServerText.cleaned(cleaned) == cleaned)
    }

    @Test func cleaningIsIdempotent() {
        let once = ServerText.cleaned("\u{1B}\r\n\u{202E}\u{2028}é\\u{41}")
        #expect(ServerText.cleaned(once) == once)
    }

    // MARK: Logging call

    // The logging call accepts only literals and LogValues. Each of these lines fails to compile:
    //
    //     let name = "example.org"
    //     Log(.vfs).info(name)
    //     Log(.vfs).info("host \(name)")

    @Test func eachClassArrivesIntactWithItsPrivacy() {
        let lines = capturedLines { log in
            log.info(
                "h \(.host("h")) u \(.user("u")) p \(.path("p")) s \(.serverText("s")) n \(.public("n"))")
        }
        #expect(lines.count == 1)
        let found = values(lines[0])
        let classes = found.map { value in
            switch value {
            case .host: "host"
            case .user: "user"
            case .path: "path"
            case .serverText: "serverText"
            case .public: "public"
            }
        }
        #expect(classes == ["host", "user", "path", "serverText", "public"])
        #expect(found.map(\.text) == ["h", "u", "p", "s", "n"])
        #expect(found.map(\.privacy) == [.hashed, .hashed, .hashed, .private, .public])
    }

    @Test func lineCarriesLevelCategoryAndOrderedSegments() {
        let lines = capturedLines { log in
            log.debug("one")
            log.info("two")
            log.warning("three")
            log.error("four \(.public("5")) six")
        }
        #expect(lines.map(\.level) == [.debug, .info, .warning, .error])
        #expect(lines.allSatisfy { $0.category == .sftpBackend })
        #expect(Log.Category.sftpBackend.rawValue == "SFTPBackend")
        let segments = lines[3].segments.map { segment in
            switch segment {
            case .literal(let literal): literal
            case .value(let value): "[\(value.text)]"
            }
        }
        #expect(segments.joined() == "four [5] six")
    }

    @Test func valuesAreEscapedAndOnlyServerTextIsCut() {
        let long = "\u{1B}" + String(repeating: "a", count: 600)
        let lines = capturedLines { log in
            log.error(
                "\(.host(long)) \(.user(long)) \(.path(long)) \(.public(long)) \(.serverText(long))")
        }
        let texts = values(lines[0]).map(\.text)
        let whole = "\\u{1B}" + String(repeating: "a", count: 600)
        #expect(Array(texts.prefix(4)) == Array(repeating: whole, count: 4))
        #expect(texts[4] == String(whole.prefix(512)))
    }

    // MARK: os.Logger arguments

    @Test func nonPublicValuesLeaveTheTemplate() {
        let line = capturedLines { log in
            log.info(
                "\(.public("sftp")) \(.host("h")) \(.serverText("one")) \(.user("u")) \(.serverText("two")) end")
        }[0]
        let arguments = OSLogArguments(line)
        #expect(arguments.template == "sftp {1} {server} {2} {server} end")
        #expect(arguments.hashed == ["h", "u"])
        #expect(arguments.serverText == "one | two")
    }

    @Test func aFourthHashedValueIsNotPassedOn() {
        let line = capturedLines { log in
            log.info("\(.path("a")) \(.path("b")) \(.path("c")) \(.path("d")) \(.host("e"))")
        }[0]
        let arguments = OSLogArguments(line)
        #expect(arguments.template == "{1} {2} {3} <redacted> <redacted>")
        #expect(arguments.hashed == ["a", "b", "c"])
        #expect(arguments.serverText == nil)
    }

    /// Only shows that no shape of the platform sink crashes; what it writes cannot be read back here.
    @Test func platformSinkTakesEveryShape() {
        let log = Log(.diagnostics)
        log.debug("sink test")
        log.info("sink test \(.serverText("s"))")
        log.warning("sink test \(.host("a"))")
        log.error("sink test \(.host("a")) \(.serverText("s"))")
        log.error("sink test \(.host("a")) \(.user("b"))")
        log.error("sink test \(.host("a")) \(.user("b")) \(.serverText("s"))")
        log.error("sink test \(.host("a")) \(.user("b")) \(.path("c"))")
        log.error("sink test \(.host("a")) \(.user("b")) \(.path("c")) \(.serverText("s"))")
        log.error("sink test \(.host("a")) \(.user("b")) \(.path("c")) \(.path("d"))")
    }

    // MARK: Standard error

    @Test func standardErrorFormShowsNoSensitiveValue() throws {
        let line = capturedLines { log in
            log.warning(
                """
                \(.host("alpha.example")) \(.host("alpha.example")) \(.user("bob")) \(.path("/secret/x")) \
                \(.serverText("banner")) \(.public("22"))
                """)
        }[0]
        let rendered = line.standardErrorText
        for clear in ["alpha.example", "bob", "/secret/x", "banner"] {
            #expect(!rendered.contains(clear))
        }
        #expect(rendered.hasPrefix("warning SFTPBackend: "))
        #expect(rendered.hasSuffix(" <private> 22"))
        let hashes = rendered.matches(of: #/<hash:[0-9a-f]+>/#).map { String($0.output) }
        #expect(hashes.count == 4)
        #expect(hashes[0] == hashes[1])
        #expect(hashes[0] != hashes[2])
    }
}
