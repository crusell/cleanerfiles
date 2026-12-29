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
    chunkSize: Int = 100_000
) throws -> Listing {
    let batches = Recorder<[Entry]>()
    let components = path.split(separator: "/").map { FileName(raw: Data($0.utf8)) }
    let parser = MultistatusParser(
        path: try VFSPath(components: components), host: host, limit: limit, batchSize: batchSize)
    var rest = document
    let result = try parser.parse {
        defer { rest = rest.dropFirst(chunkSize) }
        return rest.isEmpty ? nil : Data(rest.prefix(chunkSize))
    } onBatch: {
        batches.append($0)
    }
    return Listing(entries: batches.values.flatMap { $0 }, batches: batches.values.map(\.count), result: result)
}

private func fixture(_ server: String, _ request: String) throws -> Data {
    try Fixtures.data("webdav/\(server)/\(request).xml")
}

private func root(of server: String) -> String {
    ownClouds.contains(server) ? "/remote.php/dav/files/user1" : ""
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
            let listing = try parse(fixture(server, request), path: root(of: server) + "/seed")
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
        let listing = try parse(fixture(server, "depth0-file"), path: root(of: server) + "/seed/a b.txt")
        #expect(listing.entries.isEmpty)
        let entry = listing.result.requested.entry(named: FileName(raw: Data("a b.txt".utf8)))
        #expect(entry.kind == .file)
        #expect(entry.size == 11)
        #expect(entry.modified == february)
    }

    // MARK: Quirks of spike S11

    @Test(arguments: servers)
    func missingPropertiesAreUnknown(_ server: String) throws {
        let listing = try parse(fixture(server, "depth1"), path: root(of: server) + "/seed")
        // Only Apache knows the creation date. Nextcloud says 1970.
        let created = Timestamp(seconds: 1_798_488_389, nanoseconds: 0, precision: .second, zoneKnown: true)
        #expect(listing.entries.allSatisfy { $0.created == (server.hasPrefix("httpd") ? created : nil) })
        let etag = { (name: String) in listing[name]?.backendSpecific["etag"] }
        #expect((etag("a b.txt") != nil) == !server.hasPrefix("nginx"))
        let hasFolderTags = ownClouds.contains(server) || server.hasPrefix("httpd")
        #expect((etag("sub dir") != nil) == hasFolderTags)
    }

    @Test(arguments: servers)
    func aNegativeQuotaIsUnknown(_ server: String) throws {
        let resource = try parse(fixture(server, "depth0-quota"), path: root(of: server)).result.requested
        #expect(resource.availableBytes == (server.hasPrefix("sabredav") ? 906_844_295_168 : nil))
        let used: [String: UInt64] = [
            "nextcloud-35.0.4": 5_434_354_964, "owncloud-10.16.8": 5_373_397_835, "sabredav-4.7.0": 71_051_829_248,
        ]
        #expect(resource.usedBytes == used[server])
    }

    @Test(arguments: [
        ("hacdias-6.0.2", 7), ("httpd-2.4.72", 7), ("nextcloud-35.0.4", 3), ("nginx-1.31.11", 7),
        ("owncloud-10.16.8", 5), ("rclone-1.76.1", 7), ("sabredav-4.7.0", 6), ("sftpgo-2.8.0", 6),
    ])
    func oddNamesKeepTheirBytes(_ server: String, _ count: Int) throws {
        let listing = try parse(fixture(server, "depth1-odd"), path: root(of: server) + "/seed-odd")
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
        let listing = try parse(fixture(server, "depth1-oc"), path: root(of: server) + "/seed")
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
        "<![CDATA[/dir/x%20y]]>",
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
        let parser = MultistatusParser(path: try VFSPath.root.appending("dir"), host: "dav.example", batchSize: 1)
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
        let parser = MultistatusParser(path: try VFSPath.root.appending("dir"), host: "dav.example")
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
            let path = root(of: server) + "/seed"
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
        let path = root(of: server) + "/seed/a b.txt"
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
            #expect(throws: VFSError.protocolViolation(detail: "XML with a document type or in another encoding")) {
                try parse(document, path: "/dir", chunkSize: size)
            }
        }
    }

    /// UTF-7 can write "<!" in letters, and nothing but the parser knows it.
    @Test(arguments: [("UTF-16", "<!"), ("UTF-7", "+ADwAIQ-")])
    func anEncodingThatCouldHideADocumentTypeIsRefused(_ encoding: String, _ start: String) throws {
        let text = """
            <?xml version="1.0" encoding="\(encoding)"?>\(start)DOCTYPE a [\(start)ENTITY a "/dir/a">]>\
            <multistatus xmlns="DAV:">\(response("/dir", "<resourcetype/>"))\(response("&a;", "<resourcetype/>"))\
            </multistatus>
            """
        let data = text.data(using: encoding == "UTF-16" ? .utf16 : .utf8)
        #expect(isRefused(try #require(data), path: "/dir"))
    }

    @Test func theLimitsHold() throws {
        #expect(try parse(document(["/dir/a"]), path: "/dir", limit: 2).entries.count == 1)
        #expect(throws: violation("with too many responses")) {
            try parse(document(["/dir/a", "/dir/b"]), path: "/dir", limit: 2)
        }
        // The multistatus is the first of 32.
        let nested = { (depth: Int) in
            document(
                body: String(repeating: "<a>", count: depth - 1) + String(repeating: "</a>", count: depth - 1)
                    + response("/dir", "<resourcetype/>"))
        }
        #expect(try parse(nested(32), path: "/dir").entries.isEmpty)
        #expect(throws: violation("nested too deeply")) { try parse(nested(33), path: "/dir") }
        let long = { (length: Int) in
            document(body: response("/dir", "<getetag>\(String(repeating: "x", count: length))</getetag>"))
        }
        #expect(try parse(long(65_536), path: "/dir").result.requested.details["etag"]?.count == 65_536)
        #expect(throws: violation("with a text that is too long")) { try parse(long(65_537), path: "/dir") }
    }

    private func violation(_ reason: String) -> VFSError {
        .protocolViolation(detail: "WebDAV multistatus \(reason)")
    }

    // MARK: Fuzzing

    @Test func mutatedDocumentsNeverCrash() async throws {
        let originals = try servers.flatMap { server in
            try ["depth0", "depth0-file", "depth0-quota", "depth1-odd"].map { request in
                let path = ["depth0": "/seed", "depth0-file": "/seed/a b.txt", "depth0-quota": ""][request]
                return (Array(try fixture(server, request)), root(of: server) + (path ?? "/seed-odd"))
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
    // These often leave a document that can be read.
    default: if place < bytes.count { bytes[place] = Array("%/.a0:- 2".utf8).randomElement(using: &random) ?? 0 }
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
