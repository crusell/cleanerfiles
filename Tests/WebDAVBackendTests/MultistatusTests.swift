import Foundation
import TestSupport
import Testing
import VFS

@testable import WebDAVBackend

/// Each has `depth1.xml` of one folder with the same 18 entries (spike S11).
private let servers = [
    "hacdias-6.0.2", "httpd-2.4.72", "nextcloud-35.0.4", "nginx-1.31.11", "owncloud-10.16.8", "rclone-1.76.1",
    "sabredav-4.7.0", "sftpgo-2.8.0",
]
private let ownClouds = ["nextcloud-35.0.4", "owncloud-10.16.8"]
private let february = Timestamp(seconds: 1_709_210_096, nanoseconds: 0, precision: .second, zoneKnown: true)

private struct Listing {
    var entries: [Entry] = []
    var batches: [Int] = []
    let result: MultistatusParser.Result

    subscript(_ name: String) -> Entry? { entries.first { $0.name.raw == Data(name.utf8) } }
}

private func parse(
    _ document: Data, path: String, host: String = "dav.example", limit: Int = 1_000_000, batchSize: Int = 1000,
    chunkSize: Int = 100_000,
    endsInSlash: Bool = true
) throws -> Listing {
    let batches = Recorder<[Entry]>()
    let components = path.split(separator: "/").map { FileName(raw: Data($0.utf8)) }
    let parser = MultistatusParser(
        path: try VFSPath(components: components), host: host, endsInSlash: endsInSlash, limit: limit,
        batchSize: batchSize)
    var rest = document
    let result = try parser.parse {
        defer { rest = rest.dropFirst(chunkSize) }
        return rest.isEmpty ? nil : Data(rest.prefix(chunkSize))
    } onBatch: {
        batches.append($0)
    }
    return Listing(entries: batches.values.flatMap { $0 }, batches: batches.values.map(\.count), result: result)
}

/// For `/dir/`, for the tests that give the chunks themselves.
private func dirParser(batchSize: Int = 1000) throws -> MultistatusParser {
    MultistatusParser(
        path: try VFSPath.root.appending("dir"), host: "dav.example", endsInSlash: true, batchSize: batchSize)
}

private let refusal = VFSError.protocolViolation(detail: "XML with a document type or in another encoding")

private func fixture(_ server: String, _ request: String) throws -> Data {
    try Fixtures.data("webdav/\(server)/\(request).xml")
}

/// The path that the fixture was asked for, from the first line of its headers: "PROPFIND <path> -> HTTP 207".
private func path(of request: String, _ server: String) throws -> String {
    let headers = String(decoding: try Fixtures.data("webdav/\(server)/\(request).headers"), as: UTF8.self)
    let words = headers.prefix { $0 != "\n" }.split(separator: " ")
    return try #require(words.dropFirst().first?.description.removingPercentEncoding)
}

/// A multistatus for `/dir/` and for each href, which are files of one byte.
private func document(_ hrefs: [String], prolog: String = "") -> Data {
    let responses = hrefs.map { response($0, "<resourcetype/><getcontentlength>1</getcontentlength>") }
    return document(body: response("/dir/", "<resourcetype><collection/></resourcetype>") + responses.joined(), prolog)
}

private func document(body: String, _ prolog: String = "") -> Data {
    Data("<?xml version=\"1.0\"?>\(prolog)<multistatus xmlns=\"DAV:\">\(body)</multistatus>".utf8)
}

private func response(_ href: String, _ properties: String, status: String = "HTTP/1.1 200 OK") -> String {
    """
    <response><href>\(href)</href><propstat><prop>\(properties)</prop><status>\(status)</status></propstat></response>
    """
}

@Suite(.tags(.unit)) struct Unit_WebDAV_Multistatus {
    private static let files = [
        "a b.txt", "100%.txt", "semi;colon.txt", "åäö.txt", "huge.bin", "empty.bin", "hash#tag.txt", "plus+sign.txt",
        ".hidden", "amp & <tag>.txt", "quote'single.txt", "日本語.txt", "100%25.txt", "what?.txt", "[brackets].txt",
    ]
    private static let folders = ["dir.with.dot", "sub dir", "mål"]

    @Test(arguments: servers)
    func everyServerGivesTheSameEntries(_ server: String) throws {
        // Asked with and without the slash at the end.
        for request in ["depth1", "depth1-noslash"] where !(server.hasPrefix("httpd") && request != "depth1") {
            let listing = try parse(fixture(server, request), path: path(of: request, server))
            #expect(
                Set(listing.entries.map(\.name.raw)) == Set((Self.files + Self.folders).map { Data($0.utf8) }))
            #expect(listing.entries.count == 18)
            #expect(Set(listing.entries.filter { $0.kind == .directory }.map(\.name.display)) == Set(Self.folders))
            #expect(listing.entries.allSatisfy { $0.modified == february })
            for entry in listing.entries {
                let size: UInt64? =
                    switch entry.name.display {
                    case "huge.bin": 5_368_709_121
                    case "empty.bin": 0
                    default: entry.kind == .directory ? nil : 11
                    }
                #expect(entry.size == size, "\(entry.name.display)")
                #expect(entry.isHidden == (entry.name.display == ".hidden"))
            }
            #expect(listing.result.requested.isCollection)
            #expect(listing.result.requested.modified == february)
            #expect(listing.result.unsafeNames == 0)
            #expect(listing.result.unreadable == 0)
        }
    }

    @Test(arguments: servers)
    func oneFileIsRead(_ server: String) throws {
        let listing = try parse(fixture(server, "depth0-file"), path: path(of: "depth0-file", server))
        #expect(listing.entries.isEmpty)
        let entry = listing.result.requested.entry(named: FileName(raw: Data("a b.txt".utf8)))
        #expect(entry.kind == .file)
        #expect(entry.size == 11)
        #expect(entry.modified == february)
    }

    // MARK: Quirks of spike S11

    @Test(arguments: servers)
    func missingPropertiesAreUnknown(_ server: String) throws {
        let listing = try parse(fixture(server, "depth1"), path: path(of: "depth1", server))
        // Only Apache knows the creation date, which is that of the recording. Nextcloud says 1970.
        #expect(listing.entries.allSatisfy { ($0.created != nil) == server.hasPrefix("httpd") })
        let etag = { (name: String) in listing[name]?.backendSpecific["etag"] }
        #expect((etag("a b.txt") != nil) == !server.hasPrefix("nginx"))
        let hasFolderTags = ownClouds.contains(server) || server.hasPrefix("httpd")
        #expect((etag("sub dir") != nil) == hasFolderTags)
    }

    @Test(arguments: servers)
    func aNegativeQuotaIsUnknown(_ server: String) throws {
        let resource = try parse(fixture(server, "depth0-quota"), path: path(of: "depth0-quota", server)).result
            .requested
        #expect(resource.availableBytes == (server.hasPrefix("sabredav") ? 906_844_295_168 : nil))
        if server.hasPrefix("nextcloud") {
            // Another number in each recording.
            #expect(resource.usedBytes != nil)
        } else {
            let used: [String: UInt64] = ["owncloud-10.16.8": 5_373_397_835, "sabredav-4.7.0": 71_051_829_248]
            #expect(resource.usedBytes == used[server])
        }
    }

    @Test(arguments: [
        ("hacdias-6.0.2", 7), ("httpd-2.4.72", 7), ("nextcloud-35.0.4", 3), ("nginx-1.31.11", 7),
        ("owncloud-10.16.8", 5), ("rclone-1.76.1", 7), ("sabredav-4.7.0", 6), ("sftpgo-2.8.0", 6),
    ])
    func oddNamesKeepTheirBytes(_ server: String, _ count: Int) throws {
        let listing = try parse(fixture(server, "depth1-odd"), path: path(of: "depth1-odd", server))
        #expect(listing.entries.count == count)
        #expect(listing["trailing "] != nil)
        #expect(listing["colon:x.txt"] != nil)
        // SabreDAV lists it under the href of the folder, which must stay a folder.
        let isSabreDAV = server.hasPrefix("sabredav")
        let bad = Data("bad".utf8) + [0xFF] + Data("byte.txt".utf8)
        #expect(listing.entries.contains { $0.name.raw == bad } == !isSabreDAV)
        #expect(listing.result.unsafeNames == (isSabreDAV ? 1 : 0))
        #expect(listing.result.requested.isCollection)
    }

    @Test(arguments: ownClouds)
    func theirOwnPropertiesAreKept(_ server: String) throws {
        let listing = try parse(fixture(server, "depth1-oc"), path: path(of: "depth1-oc", server))
        #expect(listing.entries.count == 18)
        let isNextcloud = server.hasPrefix("nextcloud")
        let details = try #require(listing["a b.txt"]?.backendSpecific)
        #expect(details["oc:permissions"] == (isNextcloud ? "RGDNVW" : "RDNVW"))
        #expect(details["oc:size"] == "11")
        #expect(details["oc:id"]?.hasSuffix("ocinstance") == true)
        #expect(details["oc:fileid"] != nil)
        #expect(listing.result.requested.details["oc:size"] == "5368709275")
    }

    // MARK: Forms that the fixtures do not have

    @Test(arguments: [
        "/dir/x%20y", "/dir/x y", "x%20y", "/dir/x%20y/", "http://dav.example/dir/x%20y",
        "HTTPS://user@DAV.example:8443/dir/x%20y", "//dav.example/dir/x%20y", "\n  /dir/x%20y\n", "/d%69r/x%20y",
        "<![CDATA[/dir/x%20y]]>", "./x%20y",
    ])
    func everyFormOfAnHrefIsRead(_ href: String) throws {
        #expect(try parse(document([href]), path: "/dir").entries.map(\.name.display) == ["x y"])
    }

    @Test func anHrefThatIsNotEncodedIsRead() throws {
        let hrefs = ["/dir/100%.txt", "/dir/50%zz", "/dir/a?b", "/dir/a#b", "/dir/å", "/dir/colon:x"]
        #expect(
            try parse(document(hrefs), path: "/dir").entries.map(\.name.display)
                == ["100%.txt", "50%zz", "a?b", "a#b", "å", "colon:x"])
    }

    @Test func aNameKeepsWhatIsNotIndentation() throws {
        // The second is a space that does not break, the last begins with a combining mark.
        let names = ["report", "report ", "report\u{A0}", "\u{301}x"]
        let listing = try parse(document(names.map { "/dir/" + $0 }), path: "/dir")
        #expect(listing.entries.map(\.name.raw) == names.map { Data($0.utf8) })
    }

    @Test(arguments: ["./", ".", "/dir", "http://dav.example/dir/"])
    func everyFormOfTheFolderItselfIsRead(_ href: String) throws {
        let body = response(href, "<resourcetype><collection/></resourcetype>") + response("a", "<resourcetype/>")
        let listing = try parse(document(body: body), path: "/dir")
        #expect(listing.result.requested.isCollection)
        #expect(listing.entries.map(\.name.display) == ["a"])
    }

    @Test(arguments: ["a.txt", "./a.txt", "/dir/a.txt"])
    func aRelativeHrefOfAFileIsReadFromItsFolder(_ href: String) throws {
        let body = response(href, "<getcontentlength>1</getcontentlength>")
        let listing = try parse(document(body: body), path: "/dir/a.txt", endsInSlash: false)
        #expect(listing.result.requested.size == 1)
        #expect(listing.entries.isEmpty)
    }

    @Test func aFolderWithoutTheAskedPropertiesIsNoError() throws {
        // As a server without quota answers when it is asked for nothing else.
        let body = response("/dir/", "<quota-available-bytes/>", status: "HTTP/1.1 404 Not Found")
        #expect(try parse(document(body: body), path: "/dir").result.requested.availableBytes == nil)
        let gone = "<response><href>/dir/</href><status>HTTP/1.1 404 Not Found</status></response>"
        #expect(throws: WebDAVRefusal(status: 404)) { try parse(document(body: gone), path: "/dir") }
    }

    @Test func aStatusOnItsOwnLineIsRead() throws {
        let body = response("/dir", "<getcontentlength>1</getcontentlength>", status: "\n  HTTP/1.1 200 OK\n")
        #expect(try parse(document(body: body), path: "/dir").result.requested.size == 1)
    }

    @Test func aHostWithAnIPv6AddressIsCompared() throws {
        let listing = try parse(document(["http://[::1]:80/dir/a", "http://[::2]/dir/b"]), path: "/dir", host: "::1")
        #expect(listing.entries.map(\.name.display) == ["a"])
        #expect(listing.result.unsafeNames == 1)
    }

    @Test(arguments: [
        ("2026-12-28T20:06:29Z", 1_798_488_389), ("2026-12-28T20:06:29.123Z", 1_798_488_389),
        ("2026-12-28T21:36:29+01:30", 1_798_488_389), ("2026-12-28T15:06:29.5-05:00", 1_798_488_389),
        ("2026-12-28", nil), ("2026-13-28T20:06:29Z", nil), ("2026-12-28T20:06:29", nil),
        ("2026-12-28T20:06:29+0100", nil), ("--T::+:", nil), ("1970-01-01T00:00:00Z", nil),
    ])
    func theCreationDateIsRead(_ text: String, _ seconds: Int64?) throws {
        let body = response("/dir", "<creationdate>\(text)</creationdate>")
        #expect(try parse(document(body: body), path: "/dir").result.requested.created?.seconds == seconds)
    }

    @Test(arguments: ["Thu, 29 Feb 2024 12:34:56 CET", "Thu, 30 Feb 2024 12:34:56 GMT", "today", "1 2 3 4 5 GMT"])
    func aDateThatMakesNoSenseIsUnknown(_ text: String) throws {
        let body = response("/dir", "<getlastmodified>\(text)</getlastmodified>")
        #expect(try parse(document(body: body), path: "/dir").result.requested.modified == nil)
    }

    @Test func onlyPropertiesThatWereFoundCount() throws {
        let own = response("/dir", "<resourcetype><collection/></resourcetype>")
        let refused = response("/dir/a", "<getcontentlength>1</getcontentlength>", status: "HTTP/1.1 403 Forbidden")
        let gone = "<response><href>/dir/b</href><status>HTTP/1.1 404 Not Found</status></response>"
        // The status before the properties, and a namespace that only looks like the right one.
        let mixed = """
            <response><href>/dir/c</href>
            <propstat><status>HTTP/1.1 200 OK</status><prop><getcontentlength>7</getcontentlength>
            <x:getcontentlength xmlns:x="dav:">8</x:getcontentlength></prop></propstat>
            <propstat><prop><getetag>no</getetag></prop><status>HTTP/1.1 404 Not Found</status></propstat></response>
            """
        let listing = try parse(document(body: own + refused + gone + mixed), path: "/dir")
        #expect(listing.entries.map(\.name.display) == ["c"])
        #expect(listing.entries.first?.size == 7)
        #expect(listing.entries.first?.backendSpecific == [:])
        #expect(listing.result.unreadable == 2)
    }

    @Test func entriesComeInBatches() throws {
        let hrefs = (1...5).map { "/dir/\($0)" }
        #expect(try parse(document(hrefs), path: "/dir", batchSize: 2).batches == [2, 2, 1])
        #expect(try parse(document([]), path: "/dir").batches == [])
    }

    @Test func anErrorOfTheConsumerEndsTheParse() throws {
        let parser = try dirParser(batchSize: 1)
        let calls = Recorder<Int>()
        var chunks = [document(["/dir/a", "/dir/b"])]
        #expect(throws: VFSError.cancelled) {
            _ = try parser.parse {
                chunks.popLast()
            } onBatch: {
                calls.append($0.count)
                throw VFSError.cancelled
            }
        }
        #expect(calls.values == [1])
    }

    @Test func anErrorOfTheSourceIsThrownAsItIs() throws {
        let parser = try dirParser()
        var chunks = [document(["/dir/a"]).prefix(200)]
        #expect(throws: VFSError.connectionLost) {
            _ = try parser.parse {
                guard let chunk = chunks.popLast() else { throw VFSError.connectionLost }
                return chunk
            } onBatch: { _ in
            }
        }
    }

    @Test(arguments: [1, 7, 512])
    func theSizeOfTheChunksDoesNotMatter(_ size: Int) throws {
        for server in servers {
            let data = try fixture(server, "depth1")
            let path = try path(of: "depth1", server)
            #expect(try parse(data, path: path, chunkSize: size).entries == parse(data, path: path).entries)
        }
    }

    // MARK: Documents that are refused

    @Test func aMultistatusWithoutTheRequestedFolderIsRefused() throws {
        #expect(throws: violation("without the requested resource")) { try parse(document(["/dir/a"]), path: "/other") }
        #expect(throws: violation("without the requested resource")) { try parse(document(body: ""), path: "/dir") }
    }

    @Test(arguments: servers)
    func aCutOffDocumentIsRefused(_ server: String) throws {
        let whole = try fixture(server, "depth0-file")
        let path = try path(of: "depth0-file", server)
        let end = try #require(whole.range(of: Data("</".utf8), options: .backwards))
        // The last ">" ends the root element.
        let last = try #require(whole[end.lowerBound...].firstIndex(of: UInt8(ascii: ">")))
        for length in 0...last {
            #expect(isRefused(whole.prefix(length), path: path), "\(length)")
        }
        #expect(try parse(whole.prefix(last + 1), path: path).result.requested.size == 11)
    }

    @Test(arguments: [
        "<multistatus", "", "text", "<a></b>", "<multistatus xmlns=\"DAV:\"></multistatus><b/>", "<D:multistatus/>",
        "<html xmlns=\"DAV:\"/>", "<multistatus/>", "<multistatus xmlns=\"DAV:\">&undeclared;</multistatus>",
    ])
    func anythingElseIsRefused(_ text: String) {
        #expect(isRefused(Data(text.utf8), path: "/dir"))
    }

    private func isRefused(_ document: Data, path: String) -> Bool {
        do {
            _ = try parse(document, path: path)
            return false
        } catch VFSError.protocolViolation {
            return true
        } catch {
            return false
        }
    }

    @Test(arguments: [
        "<!DOCTYPE a [<!ENTITY a \"b\">]>", "<!DOCTYPE a [<!ENTITY a SYSTEM \"file:///etc/passwd\">]>",
        "<!DOCTYPE a [<!ENTITY % a SYSTEM \"http://dav.example/x\"> %a;]>",
        "<!DOCTYPE a [<!ENTITY a \"&b;&b;\"><!ENTITY b \"&c;&c;\"><!ENTITY c \"lol\">]>",
        // On Linux the parser itself crashes on this one.
        "<!DOCTYPE a [<!NOTATION n SYSTEM \"x\">]>",
        "<!DOCTYPE a [<!NOTATION n SYSTEM \"x\"><!ENTITY a SYSTEM \"y\" NDATA n>]>",
        "<!DOCTYPE a>", "<!DOCTYPE a SYSTEM \"http://dav.example/a.dtd\">", "<!-- <a> --><!DOCTYPE a>",
    ])
    func aDocumentTypeIsRefused(_ prolog: String) throws {
        let document = document(["/dir/a"], prolog: prolog)
        for size in [1, 5, 100_000] {
            #expect(throws: refusal) {
                try parse(document, path: "/dir", chunkSize: size)
            }
        }
    }

    /// UTF-7 can write "<!" in letters, and nothing but the parser knows it.
    @Test(arguments: [
        ("UTF-16", "<!"), ("UTF-7", "+ADwAIQ-"), ("utf-7' x='utf-8", "+ADwAIQ-"), ("ISO-8859-1", "<!"),
    ])
    func anEncodingThatCouldHideADocumentTypeIsRefused(_ encoding: String, _ start: String) throws {
        let text = """
            <?xml version='1.0' encoding='\(encoding)'?>\(start)DOCTYPE a [\(start)NOTATION n SYSTEM "x">]>\
            <multistatus xmlns="DAV:">\(response("/dir", "<resourcetype/>"))</multistatus>
            """
        let data = try #require(text.data(using: encoding == "UTF-16" ? .utf16 : .utf8))
        for size in [1, 100_000] {
            #expect(throws: refusal) {
                try parse(data, path: "/dir", chunkSize: size)
            }
        }
    }

    @Test(arguments: [
        "<?xml version='1.0' encoding='utf-8'?>", "<?xml version=\"1.0\" encoding=\"US-ASCII\" standalone='yes' ?>",
        "\u{FEFF}<?xml version=\"1.0\"?>", "", "\n",
    ])
    func everyHarmlessStartIsRead(_ start: String) throws {
        let text = "\(start)<multistatus xmlns=\"DAV:\">\(response("/dir", "<resourcetype/>"))</multistatus>"
        for size in [1, 100_000] {
            #expect(try parse(Data(text.utf8), path: "/dir", chunkSize: size).entries.isEmpty)
        }
    }

    @Test(arguments: ["<a/>", "<!-- a -->", "<?a b?>", "<a b=\"c\"></a>"])
    func aServerThatSendsNothingNewWithoutEndIsRefused(_ filler: String) throws {
        let parser = try dirParser()
        let block = Data(String(repeating: filler, count: 65_536 / filler.utf8.count).utf8)
        var chunks = 0
        #expect(throws: VFSError.protocolViolation(detail: "XML without a new entry for too long")) {
            _ = try parser.parse {
                chunks += 1
                return chunks == 1 ? Data("<multistatus xmlns=\"DAV:\">".utf8) : block
            } onBatch: { _ in
            }
        }
        #expect(chunks < 80)
    }

    /// Longer than the server may stay without a new entry, and only one chunk at a time is kept.
    @Test func aLongListingIsReadAsAStream() throws {
        let parser = try dirParser()
        let etag = "<getetag>\(String(repeating: "x", count: 60_000))</getetag>"
        let count = 150
        var sent = 0
        let received = Recorder<Int>()
        let start = Data("<multistatus xmlns=\"DAV:\">\(response("/dir", "<resourcetype/>"))".utf8)
        _ = try parser.parse {
            defer { sent += 1 }
            switch sent {
            case 0: return start
            case 1...count: return Data(response("/dir/\(sent)", etag).utf8)
            case count + 1: return Data("</multistatus>".utf8)
            default: return nil
            }
        } onBatch: {
            received.append($0.count)
        }
        #expect(received.values == [count])
    }

    @Test func theLimitsHold() throws {
        #expect(try parse(document(["/dir/a"]), path: "/dir", limit: 2).entries.count == 1)
        #expect(throws: violation("with too many responses")) {
            try parse(document(["/dir/a", "/dir/b"]), path: "/dir", limit: 2)
        }
        let attributes = { (count: Int) in
            document(body: "<a\((0..<count).map { " a\($0)=\"\"" }.joined())/>" + response("/dir", "<resourcetype/>"))
        }
        for size in [7, 100_000] {
            #expect(try parse(attributes(2000), path: "/dir", chunkSize: size).entries.isEmpty)
            #expect(throws: VFSError.protocolViolation(detail: "XML with too many attributes")) {
                try parse(attributes(2001), path: "/dir", chunkSize: size)
            }
        }
        // The multistatus is the first of 32.
        let nested = { (depth: Int) in
            document(
                body: String(repeating: "<a>", count: depth - 1) + String(repeating: "</a>", count: depth - 1)
                    + response("/dir", "<resourcetype/>"))
        }
        #expect(try parse(nested(32), path: "/dir").entries.isEmpty)
        #expect(throws: VFSError.protocolViolation(detail: "XML nested too deeply")) {
            try parse(nested(33), path: "/dir")
        }
        let long = { (length: Int) in
            document(body: response("/dir", "<getetag>\(String(repeating: "x", count: length))</getetag>"))
        }
        #expect(try parse(long(65_536), path: "/dir").result.requested.details["etag"]?.count == 65_536)
        #expect(throws: VFSError.protocolViolation(detail: "XML with a text that is too long")) {
            try parse(long(65_537), path: "/dir")
        }
    }

    private func violation(_ reason: String) -> VFSError {
        .protocolViolation(detail: "WebDAV multistatus \(reason)")
    }

    // MARK: Fuzzing

    @Test func mutatedDocumentsNeverCrash() async throws {
        let originals = try servers.flatMap { server in
            try ["depth0", "depth0-file", "depth0-quota", "depth1-odd"].map { request in
                (Array(try fixture(server, request)), try path(of: request, server))
            }
        }
        let parts = 10
        let results = try await withThrowingTaskGroup(of: (Int, Int).self) { group in
            for part in 0..<parts {
                group.addTask {
                    var random = SeededGenerator(seed: 0x4D36_5430_39 + UInt64(part))
                    var parsed = 0
                    var refused = 0
                    for _ in 0..<100_000 / parts {
                        guard let (original, path) = originals.randomElement(using: &random) else { break }
                        var bytes = original
                        for _ in 0..<Int.random(in: 1...2, using: &random) { mutate(&bytes, using: &random) }
                        do {
                            for entry in try parse(Data(bytes), path: path).entries {
                                // Throws for a name that could lead out of the folder.
                                _ = try VFSPath.root.appending(entry.name)
                            }
                            parsed += 1
                        } catch VFSError.protocolViolation {
                            refused += 1
                        } catch is WebDAVRefusal {
                            // A status that is no success any more.
                            refused += 1
                        }
                    }
                    return (parsed, refused)
                }
            }
            return try await group.reduce(into: (0, 0)) { $0 = ($0.0 + $1.0, $0.1 + $1.1) }
        }
        // Both ways out were taken often.
        #expect(results.0 > 10_000, "\(results)")
        #expect(results.1 > 10_000)
        #expect(results.0 + results.1 == 100_000)
    }
}

private func mutate(_ bytes: inout [UInt8], using random: inout SeededGenerator) {
    let place = Int.random(in: 0...bytes.count, using: &random)
    switch Int.random(in: 0..<8, using: &random) {
    case 0 where place < bytes.count: bytes[place] ^= 1 << UInt8.random(in: 0..<8, using: &random)
    case 1 where Int.random(in: 0..<4, using: &random) == 0: bytes.removeSubrange(place...)
    case 2: bytes.insert(UInt8.random(in: 0...255, using: &random), at: place)
    case 3: bytes.insert(contentsOf: Array("<>/&;%2F.\"'!".utf8).shuffled(using: &random).prefix(3), at: place)
    case 4: bytes.removeSubrange(place..<min(place + 8, bytes.count))
    case 5: bytes.insert(contentsOf: bytes[place...].prefix(40), at: place)
    // Dates, sizes, statuses and percent-encoding: these often leave a document that can be read.
    default:
        guard let digit = bytes[place...].firstIndex(where: { (0x30...0x39).contains($0) }) else { return }
        bytes[digit] = Array("0123456789abF%-/. ".utf8).randomElement(using: &random) ?? 0
    }
}

@Suite(.tags(.unit, .security)) struct Unit_Security_ListingTraversal {
    @Test(arguments: [
        "/dir/..", "/dir/../x", "/dir/%2e%2e", "/dir/%2E%2e/x", "../x", "..", "/dir/.", "/dir/%2e", "/dir/a/../b", "/",
        "/etc/passwd", "/x", "/dirx", "/dir/a/b", "/dir/a%2Fb", "/dir/%2Fetc", "/dir/a%00b", "/dir//", "/dir//a", "",
        "http://other.example/dir/a", "//other.example/dir/a", "http://dav.example.evil/dir/a",
        "http://dav.example@evil/dir/a", "http:///dir/a", "file:///dir/a", "http://dav.example", "//",
    ])
    func anHrefOutsideTheFolderIsDroppedAndCounted(_ href: String) throws {
        let listing = try parse(document(["/dir/before", href, "/dir/..."]), path: "/dir")
        #expect(listing.entries.map(\.name.display) == ["before", "..."])
        #expect(listing.result.unsafeNames == 1)
    }

    @Test func theRequestedFolderIsNotCounted() throws {
        #expect(try parse(document(["/dir/a"]), path: "/dir").result.unsafeNames == 0)
    }
}
