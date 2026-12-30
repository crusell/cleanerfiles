import Foundation
import TestSupport
import Testing
import VFS

@testable import S3Backend

/// Each has the answers of one server. `scripts/test-servers record` makes 15 of them anew, with other times, upload ids
/// and key prefixes each time; the others are from spike S10 (README.md of the fixtures).
private let servers = ["garage-2.6.0", "seaweedfs-4.59"]

private func fixture(_ server: String, _ name: String) throws -> Data {
    try Fixtures.data("s3/\(server)/\(name).xml")
}

/// The keys of spike S10 begin with the name of its run.
private func spikeFolder(of server: String) -> String {
    server.hasPrefix("garage") ? "ops-garage-path-1798457327/" : "ops-seaweedfs-path-1798457293/"
}

/// The folder in which `record` made its objects, from the key of an upload: "record-<id>/multi part+å.bin".
private func recordedFolder(of server: String) throws -> String {
    let created = try fixture(server, "CreateMultipartUpload-200")
    let key = try XMLTree(created, root: "InitiateMultipartUploadResult").required("Key")
    return String(try #require(key.split(separator: "/").first)) + "/"
}

private func listing(_ body: String) -> Data {
    Data("<?xml version=\"1.0\"?><ListBucketResult>\(body)</ListBucketResult>".utf8)
}

private func object(_ key: String) -> String { "<Contents><Key>\(key)</Key><Size>1</Size></Contents>" }

private func violation(_ reason: String) -> VFSError { .protocolViolation(detail: reason) }

@Suite(.tags(.unit)) struct Unit_S3_XML {
    // MARK: Listings

    @Test(arguments: servers)
    func aRecordedFolderIsListed(_ server: String) throws {
        let page = try ObjectListing(fixture(server, "ListObjectsV2-delimiter-200"))
        #expect(page.nextToken == nil)
        let (entries, unsafeNames) = page.entries(in: Data(try recordedFolder(of: server).utf8))
        #expect(unsafeNames == 0)
        let files = entries.filter { $0.kind == .file }
        #expect(Set(files.map(\.name.display)) == ["a b.txt", "c+d.txt", "plain.txt", "å.txt"])
        #expect(files.allSatisfy { $0.size == 11 && $0.modified?.precision == .second })
        #expect(entries.filter { $0.kind == .directory }.map(\.name.display) == ["folder +å"])
    }

    /// Names that are hard to carry, which `record` does not make.
    @Test(arguments: servers)
    func everyNameOfAFolderIsRead(_ server: String) throws {
        let page = try ObjectListing(fixture(server, "ListObjectsV2-names-200"))
        #expect(page.nextToken == nil)
        let (entries, unsafeNames) = page.entries(in: Data(spikeFolder(of: server).utf8))
        #expect(unsafeNames == 0)
        let files = [
            "%41.txt", "(paren)[br]{ce}!*$,~.txt", "100%.txt", "a+b c%20d.txt", "a+b.txt", "back\\slash.txt",
            "cr\r.txt", "ctl\u{1}.txt", "newline\n.txt", "nfd-e\u{301}.txt", "nfd-\u{E9}.txt", "pipe|caret^tick`.txt",
            "plain.txt", "q?x=1&y=2#z.txt", "quote'\"<&>.txt", "räksmörgås.txt", "semi;colon:at@eq=.txt",
            "tab\there.txt", "two  spaces ", "with space.txt",
        ]
        #expect(Set(entries.filter { $0.kind == .file }.map(\.name.raw)) == Set(files.map { Data($0.utf8) }))
        // SeaweedFS refuses the keys with "." and "..".
        let folders =
            ["deep", "double", "folder marker", "日本語"] + (server.hasPrefix("garage") ? ["dot", "dotdot"] : [])
        #expect(Set(entries.filter { $0.kind == .directory }.map(\.name.display)) == Set(folders))
        let plain = try #require(entries.first { $0.name.display == "plain.txt" })
        #expect(plain.size == (server.hasPrefix("garage") ? 21 : 24))
        #expect(plain.modified?.precision == .second)
        #expect(plain.modified?.nanoseconds == 0)
        // 2026-12-28 11:28:47 and 11:28:20 UTC.
        #expect(plain.modified?.seconds == (server.hasPrefix("garage") ? 1_798_457_327 : 1_798_457_300))
        #expect(plain.backendSpecific["etag"]?.first == "\"")
        #expect(plain.backendSpecific["storageClass"] == "STANDARD")
        #expect(entries.first { $0.kind == .directory }?.size == nil)
    }

    @Test(arguments: servers)
    func theTokenOfTheNextPageIsTakenAsItIs(_ server: String) throws {
        let page = try ObjectListing(fixture(server, "ListObjectsV2-page-200"))
        #expect(page.objects.count == 2)
        // Both name the last key of the page. Only SeaweedFS writes it as it is, and with the plus that a decoder would
        // turn into a space.
        let last = try recordedFolder(of: server) + "c+d.txt"
        #expect(page.objects.last?.key == Data(last.utf8))
        #expect(page.nextToken == (server.hasPrefix("garage") ? "]" + Data(last.utf8).base64EncodedString() : last))
    }

    @Test(arguments: servers)
    func theMarkerOfAFolderIsNoEntry(_ server: String) throws {
        let page = try ObjectListing(fixture(server, "ListObjectsV2-marker-200"))
        let prefix = Data((spikeFolder(of: server) + "folder marker/").utf8)
        #expect(page.objects.map(\.key) == [prefix])
        #expect(page.entries(in: prefix).entries.isEmpty)
        #expect(page.entries(in: prefix).unsafeNames == 0)
        #expect(try ObjectListing(fixture(server, "ListObjectsV2-empty-200")).objects.isEmpty)
    }

    @Test func anObjectBesideAFolderOfTheSameNameIsLeftOut() throws {
        let folder = "<CommonPrefixes><Prefix>a/logs/</Prefix></CommonPrefixes>"
        let page = try ObjectListing(listing(object("a/logs") + object("a/logs.txt") + folder))
        let (entries, unsafeNames) = page.entries(in: Data("a/".utf8))
        #expect(entries.map(\.name.display) == ["logs", "logs.txt"])
        #expect(entries.map(\.kind) == [.directory, .file])
        #expect(unsafeNames == 1)
    }

    @Test func namesAreDecodedOnlyIfTheDocumentSaysSo() throws {
        let key = object("a+b%2Bc%zz%4")
        #expect(try ObjectListing(listing(key)).objects.map(\.key) == [Data("a+b%2Bc%zz%4".utf8)])
        for encoded in [key + "<EncodingType>url</EncodingType>", "<EncodingType>url</EncodingType>" + key] {
            #expect(try ObjectListing(listing(encoded)).objects.map(\.key) == [Data("a b+c%zz%4".utf8)])
        }
        #expect(try ObjectListing(listing(key + "<EncodingType/>")).objects.map(\.key) == [Data("a+b%2Bc%zz%4".utf8)])
    }

    @Test(arguments: servers)
    func theBucketsAreListed(_ server: String) throws {
        let listing = try BucketListing(fixture(server, "ListBuckets-200"))
        #expect(Set(listing.entries.map(\.name.display)) == ["cfmtest", "cfmtest-second"])
        #expect(listing.entries.allSatisfy { $0.kind == .directory && $0.created?.precision == .second })
        #expect(listing.unsafeNames == 0)
    }

    // MARK: Errors

    @Test func everyRecordedErrorIsRead() throws {
        var count = 0
        for server in servers {
            let names = try FileManager.default.contentsOfDirectory(
                atPath: Fixtures.url("s3/\(server)/ListBuckets-200.xml").deletingLastPathComponent().path)
            for name in names where name.hasPrefix("Error-") && !name.hasSuffix("-200.xml") {
                let error = try S3Error(Fixtures.data("s3/\(server)/\(name)"))
                #expect(error.region == (server.hasPrefix("garage") ? "garage" : nil), "\(name)")
                // The file is named after its code, except where the server has its own idea.
                let own = [
                    "UnknownKey", "WrongSecret", "UnsignedHeader", "WrongRegion", "Component", "Skew", "KeyTooLong",
                ]
                if !own.contains(where: name.contains) { #expect(name.contains(error.code), "\(name)") }
                count += 1
            }
        }
        #expect(count == 23)
    }

    @Test func anErrorWithStatus200IsThrown() throws {
        let slow = Data("<?xml version=\"1.0\"?>\n<Error><Code>SlowDown</Code><Message>x</Message></Error>".utf8)
        #expect(throws: try S3Error(slow)) { try resultETag(slow) }
        #expect(throws: try S3Error(slow)) { try ObjectListing(slow) }
        #expect(throws: try S3Error(slow)) { try deleteFailures(slow) }
        #expect(try S3Error(slow).code == "SlowDown")
        #expect(throws: violation("S3 document of another kind")) { try S3Error(listing("")) }
    }

    /// S3 sends white space so that the connection stays open while it works.
    @Test(arguments: [" ", "\n", "  \r\n\t  ", String(repeating: " ", count: 5000)])
    func whiteSpaceBeforeTheDocumentIsSkipped(_ space: String) throws {
        let start = space + "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        let done = "<CompleteMultipartUploadResult><ETag>a</ETag></CompleteMultipartUploadResult>"
        #expect(try resultETag(Data((start + done).utf8)) == "a")
        let failed = Data((start + "<Error><Code>InternalError</Code></Error>").utf8)
        #expect(throws: try S3Error(failed)) { try resultETag(failed) }
        #expect(throws: violation("XML with a document type or in another encoding")) {
            try resultETag(Data((space + "<?xml version=\"1.0\" encoding=\"UTF-7\"?>" + done).utf8))
        }
    }

    // MARK: Multipart uploads, copies and deletes

    @Test(arguments: servers)
    func theDocumentsOfAnUploadAreRead(_ server: String) throws {
        let id = try uploadID(fixture(server, "CreateMultipartUpload-200"))
        #expect(!id.isEmpty)

        // The first page of two parts.
        let parts = try PartListing(fixture(server, "ListParts-200"))
        #expect(parts.parts.map(\.number) == [1])
        #expect(parts.parts.map(\.size) == [6])
        #expect(parts.parts.map(\.etag) == ["\"7d3fedcaf1bbe1100d0d2b19f56cfdd4\""])
        #expect(parts.nextMarker == 1)

        let etag = try resultETag(fixture(server, "CompleteMultipartUpload-200"))
        #expect(etag == "\"496e3d87d1723822c46f1ffe2e15c1a6-1\"")
        #expect(try resultETag(fixture(server, "CopyObject-200")) == "\"5eb63bbbe01eeed093cb22bb8f5acdc3\"")
        #expect(try resultETag(fixture(server, "UploadPartCopy-200")) == "\"07e6b17d45fcad70190d4e11a5bdab37\"")
        #expect(try deleteFailures(fixture(server, "DeleteObjects-200")).isEmpty)
    }

    /// What `scripts/test-cloud` recorded. Tokens and upload ids are replaced.
    @Test(arguments: ["aws-2026-12-30", "b2-2026-12-30"])
    func theDocumentsOfAProviderAreRead(_ provider: String) throws {
        let folder = try recordedFolder(of: provider)
        let page = try ObjectListing(fixture(provider, "ListObjectsV2-delimiter-200"))
        #expect(page.nextToken == nil)
        let (entries, unsafeNames) = page.entries(in: Data(folder.utf8))
        #expect(unsafeNames == 0)
        #expect(entries.filter { $0.kind == .file }.map(\.name.display) == ["a b+å.txt", "plain.txt"])
        #expect(entries.filter { $0.kind == .file }.map(\.size) == [1, 5 << 20])
        #expect(entries.filter { $0.kind == .directory }.map(\.name.display) == ["inner"])
        #expect(entries.allSatisfy { $0.kind == .directory || $0.modified?.seconds != nil })
        #expect(try ObjectListing(fixture(provider, "ListObjectsV2-page-200")).nextToken == "REDACTED")
        #expect(try ObjectListing(fixture(provider, "ListObjectsV2-empty-200")).isEmpty)

        #expect(try uploadID(fixture(provider, "CreateMultipartUpload-200")) == "REDACTED")
        let parts = try PartListing(fixture(provider, "ListParts-200"))
        let etag = "\"5f363e0e58a95f06cbe9bbc662c5dfb6\""
        #expect(parts.parts.map(\.number) == [1] && parts.parts.map(\.size) == [5 << 20])
        #expect(parts.parts.map(\.etag) == [etag])
        #expect(try resultETag(fixture(provider, "UploadPartCopy-200")) == etag)
        #expect(try resultETag(fixture(provider, "CopyObject-200")) == etag)
        #expect(try resultETag(fixture(provider, "CompleteMultipartUpload-200")) == multipartETag([etag]))
        #expect(try deleteFailures(fixture(provider, "DeleteObjects-200")).isEmpty)

        var codes = [
            "NoSuchKey-404": "NoSuchKey", "NoSuchUpload-404": "NoSuchUpload",
            "WrongSecret-403": "SignatureDoesNotMatch",
        ]
        if provider.hasPrefix("aws") { codes["WrongRegion-301"] = "PermanentRedirect" }
        for (name, code) in codes {
            let error = try S3Error(fixture(provider, "Error-\(name)"))
            #expect(error.code == code)
            // AWS names the region in a header only.
            #expect(error.region == nil)
        }
    }

    @Test func keysThatWereNotDeletedAreTold() throws {
        let document = Data(
            """
            <DeleteResult><Deleted><Key>a</Key></Deleted><Error><Key>b+c</Key><Code>AccessDenied</Code></Error>
            <Error><Key>d</Key><Code>InternalError</Code></Error></DeleteResult>
            """.utf8)
        let failures = try deleteFailures(document)
        #expect(failures.map(\.key) == [Data("b+c".utf8), Data("d".utf8)])
        #expect(failures.map(\.error.code) == ["AccessDenied", "InternalError"])
    }

    // MARK: Requests

    @Test func theRequestsAreWritten() throws {
        let start = "xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">"
        #expect(
            String(decoding: completeUploadBody([(1, "\"ab\""), (2, "c")]), as: UTF8.self)
                == "<CompleteMultipartUpload \(start)<Part><PartNumber>1</PartNumber><ETag>&#34;ab&#34;</ETag></Part>"
                + "<Part><PartNumber>2</PartNumber><ETag>c</ETag></Part></CompleteMultipartUpload>")
        #expect(
            deleteObjectsBody([Data("a&<b>\t\n å😀".utf8)]).map { String(decoding: $0, as: UTF8.self) }
                == "<Delete \(start)<Quiet>true</Quiet><Object><Key>a&#38;&#60;b&#62;&#9;&#10; å😀</Key></Object>"
                + "</Delete>")
    }

    @Test(arguments: [Data("a\u{1}".utf8), Data([0xFF]), Data("\u{FFFF}".utf8), Data("cr\r".utf8)])
    func aKeyThatXMLCannotHoldIsNotSent(_ key: Data) {
        #expect(deleteObjectsBody([Data("a".utf8), key]) == nil)
    }

    @Test func aWrittenKeyIsReadBackAsItWas() throws {
        // "e" with a mark must stay two letters.
        let key = Data("a\nb\tc  e\u{301}&#38;]]> ".utf8)
        let body = try #require(deleteObjectsBody([key]))
        #expect(try XMLTree(body, root: "Delete").all("Object").map { $0["Key"].map { Data($0.utf8) } } == [key])
    }

    // MARK: Documents that are refused

    @Test func whatIsMissingIsRefused() {
        #expect(throws: violation("S3 document of another kind")) { try ObjectListing(Data("<html/>".utf8)) }
        #expect(throws: violation("S3 document without Size")) {
            try ObjectListing(listing("<Contents><Key>a</Key></Contents>"))
        }
        #expect(throws: violation("S3 document with a Size that is no number")) {
            try ObjectListing(listing("<Contents><Key>a</Key><Size>-1</Size></Contents>"))
        }
        // The rest of the folder would be missing without a word.
        #expect(throws: violation("S3 document without NextContinuationToken")) {
            try ObjectListing(listing("<IsTruncated>true</IsTruncated>"))
        }
    }

    @Test(arguments: servers)
    func aCutOffDocumentIsRefused(_ server: String) throws {
        let whole = try fixture(server, "ListObjectsV2-page-200")
        // The last ">" ends the root element.
        let last = try #require(whole.lastIndex(of: UInt8(ascii: ">")))
        for length in 0...last {
            #expect(isRefused(whole.prefix(length)), "\(length)")
        }
        #expect(!isRefused(whole.prefix(last + 1)))
    }

    private func isRefused(_ document: Data) -> Bool {
        do {
            _ = try ObjectListing(document)
            return false
        } catch VFSError.protocolViolation {
            return true
        } catch {
            return false
        }
    }

    @Test(arguments: [
        "<!DOCTYPE a>", "<!DOCTYPE a [<!ENTITY a \"b\">]>", "<!DOCTYPE a [<!ENTITY a SYSTEM \"file:///etc/passwd\">]>",
        "<!DOCTYPE a [<!ENTITY a \"&b;&b;\"><!ENTITY b \"&c;&c;\"><!ENTITY c \"lol\">]>",
        // On Linux the parser itself crashes on this one.
        "<!DOCTYPE a [<!NOTATION n SYSTEM \"x\">]>",
        "<?xml version='1.0' encoding='UTF-7'?>+ADwAIQ-DOCTYPE a [+ADwAIQ-ENTITY a \"b\">]>",
    ])
    func aDocumentTypeIsRefused(_ prolog: String) {
        #expect(throws: violation("XML with a document type or in another encoding")) {
            try ObjectListing(Data("\(prolog)<ListBucketResult/>".utf8))
        }
    }

    @Test func theLimitsHold() throws {
        let fill = { (count: Int) in listing(String(repeating: "<a/>", count: count)) }
        // The root is the first.
        #expect(try ObjectListing(fill(XMLTree.maximumElements - 1)).objects.isEmpty)
        #expect(throws: violation("XML with too many elements")) {
            try ObjectListing(fill(XMLTree.maximumElements))
        }
        // The limit of a text is not for the indentation of a long list.
        let indented = listing(String(repeating: "\n        " + object("a"), count: 10_000))
        #expect(try ObjectListing(indented).objects.count == 10_000)
        let attributes = { (count: Int) in
            Data("<ListBucketResult\((0..<count).map { " a\($0)=\"\"" }.joined())/>".utf8)
        }
        #expect(try ObjectListing(attributes(2000)).objects.isEmpty)
        #expect(throws: violation("XML with too many attributes")) { try ObjectListing(attributes(2001)) }
        let quotes = Data("<?xml \(String(repeating: "\"", count: 2000))?><ListBucketResult/>".utf8)
        #expect(throws: violation("XML with a document type or in another encoding")) { try ObjectListing(quotes) }
        let nested = { (depth: Int) in
            listing(String(repeating: "<a>", count: depth - 1) + String(repeating: "</a>", count: depth - 1))
        }
        #expect(try ObjectListing(nested(32)).objects.isEmpty)
        #expect(throws: violation("XML nested too deeply")) { try ObjectListing(nested(33)) }
        let long = { (length: Int) in listing(object(String(repeating: "x", count: length))) }
        #expect(try ObjectListing(long(65_536)).objects.first?.key.count == 65_536)
        #expect(throws: violation("XML with a text that is too long")) { try ObjectListing(long(65_537)) }
        #expect(throws: violation("XML that is too long")) {
            try ObjectListing(listing("<!--\(String(repeating: "x", count: XMLTree.maximumSize))-->"))
        }
        #expect(throws: violation("XML that is too long")) {
            try ObjectListing(Data(String(repeating: " ", count: XMLTree.maximumSize + 1).utf8))
        }
    }

    // MARK: Fuzzing

    @Test func mutatedDocumentsNeverCrash() async throws {
        let readers: [(String, @Sendable (Data) throws -> Void)] = [
            ("ListObjectsV2-page-200", { _ = try ObjectListing($0).entries(in: Data()) }),
            ("ListObjectsV2-marker-200", { _ = try ObjectListing($0).entries(in: Data("ops".utf8)) }),
            ("ListBuckets-200", { _ = try BucketListing($0) }), ("Error-NoSuchKey-404", { _ = try S3Error($0) }),
            ("CreateMultipartUpload-200", { _ = try uploadID($0) }), ("ListParts-200", { _ = try PartListing($0) }),
            ("CompleteMultipartUpload-200", { _ = try resultETag($0) }), ("CopyObject-200", { _ = try resultETag($0) }),
            ("DeleteObjects-200", { _ = try deleteFailures($0) }),
        ]
        let originals = try servers.flatMap { server in
            try readers.map { (Array(try fixture(server, $0.0)), $0.1) }
        }
        let parts = 10
        let results = try await withThrowingTaskGroup(of: (Int, Int).self) { group in
            for part in 0..<parts {
                group.addTask {
                    var random = SeededGenerator(seed: 0x4D36_5430_34 + UInt64(part))
                    var parsed = 0
                    var refused = 0
                    for _ in 0..<100_000 / parts {
                        guard let (original, read) = originals.randomElement(using: &random) else { break }
                        var bytes = original
                        for _ in 0..<Int.random(in: 1...2, using: &random) { mutate(&bytes, using: &random) }
                        do {
                            try read(Data(bytes))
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
        #expect(results.1 > 10_000, "\(results)")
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
    // Dates, sizes and percent-encoding: these often leave a document that can be read.
    default:
        guard let digit = bytes[place...].firstIndex(where: { (0x30...0x39).contains($0) }) else { return }
        bytes[digit] = Array("0123456789abF%-/. ".utf8).randomElement(using: &random) ?? 0
    }
}

@Suite(.tags(.unit, .security)) struct Unit_Security_ListingTraversal {
    @Test(arguments: [
        "a/..", "a/.", "a/", "a//b", "a//", "a/../b", "/etc/passwd", "/a/b", "/", "..", "b", "ab", "a", "a/b/c",
        "a/%2e%2e", "a/%2E", "a/b%2Fc", "a%2F%2Fb", "a/b%00c", "%2Fa%2Fb", "", "a\\b",
    ])
    func aKeyThatNoPathCanHoldIsDroppedAndCounted(_ key: String) throws {
        let keys = ["a/before", key, "a/..."].map { object($0) }.joined()
        guard !key.isEmpty else {
            #expect(throws: VFSError.protocolViolation(detail: "S3 document without Key")) {
                try ObjectListing(listing(keys))
            }
            return
        }
        let page = try ObjectListing(listing(keys + "<EncodingType>url</EncodingType>"))
        let (entries, unsafeNames) = page.entries(in: Data("a/".utf8))
        #expect(entries.map(\.name.display) == ["before", "..."])
        // The key of the folder itself is its marker.
        #expect(unsafeNames == (key == "a/" ? 0 : 1))
    }

    @Test(arguments: ["a/../", "a/./", "a//", "a/", "/", "../", "b/", "a/b/c/", "a/b%2F..%2F", "a/%00/"])
    func aFolderThatNoPathCanHoldIsDroppedAndCounted(_ prefix: String) throws {
        let folders = ["a/before/", prefix].map { "<CommonPrefixes><Prefix>\($0)</Prefix></CommonPrefixes>" }.joined()
        let page = try ObjectListing(listing(folders + "<EncodingType>url</EncodingType>"))
        let (entries, unsafeNames) = page.entries(in: Data("a/".utf8))
        #expect(entries.map(\.name.display) == ["before"])
        #expect(unsafeNames == 1)
    }

    @Test(arguments: ["..", ".", "a/b", "/", "/etc"])
    func aBucketThatNoPathCanHoldIsDroppedAndCounted(_ name: String) throws {
        let buckets = [name, "good"].map { "<Bucket><Name>\($0)</Name></Bucket>" }.joined()
        let document = "<ListAllMyBucketsResult><Buckets>\(buckets)</Buckets></ListAllMyBucketsResult>"
        let listing = try BucketListing(Data(document.utf8))
        #expect(listing.entries.map(\.name.display) == ["good"])
        #expect(listing.unsafeNames == 1)
    }
}
