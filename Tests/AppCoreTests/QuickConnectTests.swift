import TestSupport
import Testing
import VFS

@testable import AppCore

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_QuickConnect {
    private static let secret = "Zq7secretXv"

    private func parsed(_ text: String) throws -> ConnectionSpec {
        guard case .connection(let spec) = QuickConnect(text) else {
            Issue.record("\(text) gave \(QuickConnect(text))")
            throw CancellationError()
        }
        return spec
    }

    private func spec(_ name: String, host: String = "example.org", user: String? = nil) -> ConnectionSpec {
        var spec = ConnectionSpec(name: name, protocol: .sftp, host: host)
        spec.user = user
        return spec
    }

    // MARK: - The table of protocols.md section 2.2

    @Test(arguments: [
        ("sftp://example.org", ConnectionProtocol.sftp, UInt16?.none),
        ("scp://example.org", .scp, nil),
        ("ftp://example.org", .ftp, nil),
        ("ftpes://example.org", .ftpsExplicit, nil),
        ("ftpes://example.org:990", .ftpsExplicit, 990),
        ("ftps://example.org", .ftpsExplicit, nil),
        ("ftps://example.org:2121", .ftpsExplicit, 2121),
        ("ftps://example.org:990", .ftpsImplicit, 990),
        ("  SFTP://example.org\n", .sftp, nil),
    ])
    func aSchemeGivesItsProtocol(text: String, protocol: ConnectionProtocol, port: UInt16?) throws {
        let connection = try parsed(text)

        var expected = ConnectionSpec(id: connection.id, protocol: `protocol`, host: "example.org")
        expected.port = port
        // Without a user.
        if var ftp = expected.options.ftp {
            ftp.anonymous = true
            expected.options = .ftp(ftp)
        }
        #expect(connection == expected)
    }

    @Test func userPortAndPathComeFromTheURL() throws {
        let connection = try parsed("sftp://jo%40home@example.org:2222/srv/My%20files/a?b#c")

        #expect(connection.user == "jo@home")
        #expect(connection.host == "example.org")
        #expect(connection.name == "example.org")
        #expect(connection.port == 2222)
        #expect(connection.initialPath == "/srv/My files/a?b#c")
    }

    @Test func theLastAtSignEndsTheUser() throws {
        let connection = try parsed("sftp://jo@home@example.org/")

        #expect(connection.user == "jo@home")
        #expect(connection.host == "example.org")
        #expect(connection.initialPath == nil)
    }

    @Test(arguments: [("ftp://example.org", true), ("ftps://example.org:990", true), ("ftp://me@example.org", false)])
    func anFTPAddressWithoutAUserIsAnonymous(address: String, isAnonymous: Bool) throws {
        #expect(try parsed(address).options.ftp?.anonymous == isAnonymous)
    }

    @Test(arguments: [("sftp://[::1]", UInt16?.none), ("sftp://me@[::1]:2022/a@b", 2022)])
    func anIPv6HostLosesItsBrackets(text: String, port: UInt16?) throws {
        let connection = try parsed(text)

        #expect(connection.host == "::1")
        #expect(connection.port == port)
    }

    @Test func anS3URLNamesTheBucketOfAmazonS3AndThePrefix() throws {
        let connection = try parsed("s3://AKIDEXAMPLE@my-bucket/some/prefix")

        var s3 = S3Options()
        s3.bucket = "my-bucket"
        #expect(connection.protocol == .s3 && connection.options == .s3(s3))
        #expect(connection.user == "AKIDEXAMPLE")
        #expect(connection.host == "s3.us-east-1.amazonaws.com" && connection.port == nil)
        #expect(connection.name == "my-bucket")
        #expect(connection.initialPath == "/my-bucket/some/prefix")
        #expect(try parsed("s3://my-bucket").initialPath == "/my-bucket")
        #expect(try parsed("s3://my-bucket/").initialPath == "/my-bucket")
    }

    @Test(arguments: [
        ("https://example.org", "https://example.org"),
        ("http://example.org", "http://example.org"),
        ("davs://example.org", "https://example.org"),
        ("dav://example.org:8080", "http://example.org:8080"),
        (
            "https://me@example.org:8443/remote.php/dav/My%20files/",
            "https://example.org:8443/remote.php/dav/My%20files/"
        ),
        ("http://[::1]:8080/dav", "http://[::1]:8080/dav"),
    ])
    func aWebDAVAddressBecomesItsURL(text: String, url: String) throws {
        let connection = try parsed(text)

        var options = WebDAVOptions()
        options.url = url
        #expect(connection.protocol == .webdav && connection.options == .webdav(options))
        #expect(connection.port == nil && connection.initialPath == nil)
        #expect(connection.host == (text.contains("::1") ? "::1" : "example.org"))
        #expect(connection.isUnencrypted == url.hasPrefix("http:"))
        #expect(connection.user == (text.contains("me@") ? "me" : nil))
    }

    @Test(arguments: [
        "sftp://", "sftp:///path", "s3:///prefix", "https://", "s3://bucket:9000", "s3://a/b/../c",
        "sftp://exa mple.org", "sftp://-host",
        "sftp://host:0", "sftp://host:65536", "sftp://host:", "sftp://host:22x", "sftp://host:+22", "sftp://::1",
        "sftp://[::1", "sftp://[::1]22", "sftp://[example.org]", "sftp://-me@host", "sftp://a%20b@host",
        "sftp://%zz@host", "sftp://host/%zz", "sftp://host/a/../b", "sftp://host/a%00b",
    ])
    func whatCannotBeUsedIsAnInvalidURL(text: String) {
        #expect(QuickConnect(text) == .invalidURL)
    }

    /// macOS mounts the share (local-files.md section 12.1). Without a share it shows the shares of the server.
    @Test(
        arguments: [
            ("smb://example.org", nil, "", nil, nil),
            ("smb://example.org/", nil, "", nil, nil),
            ("smb://example.org/Public", nil, "Public", nil, nil),
            ("smb://example.org/Public/", nil, "Public", nil, nil),
            ("smb://example.org/Public/Reports/2026", nil, "Public", "/Reports/2026", nil),
            ("SMB://WORK%3Bjo@example.org:4450/Public", "WORK;jo", "Public", nil, 4450),
            ("smb://example.org/My%20Share/a%20%25b", nil, "My Share", "/a %b", nil),
            ("smb://[fd00::1]/Public", nil, "Public", nil, nil),
        ] as [(String, String?, String, String?, UInt16?)])
    func anSMBAddressNamesTheShareAndTheFolderInIt(
        text: String, user: String?, share: String, folder: String?, port: UInt16?
    ) throws {
        let connection = try parsed(text)

        var smb = SMBOptions()
        smb.share = share
        #expect(connection.protocol == .smb && connection.options == .smb(smb))
        #expect(connection.host == (text.contains("fd00") ? "fd00::1" : "example.org"))
        #expect(connection.name == connection.host)
        #expect(connection.user == user && connection.port == port)
        #expect(connection.initialPath == folder)
    }

    @Test func theTypedPasswordOfAnSMBAddressIsDiscarded() throws {
        let connection = try parsed("smb://jo:\(Self.secret)@example.org/Public")
        #expect(connection.user == "jo")
        #expect(!String(reflecting: connection).contains(Self.secret))
    }

    @Test(arguments: ["smb:///Public", "smb://example.org/a%2Fb", "smb://example.org/../x", "smb://example.org/%zz"])
    func anSMBAddressWithoutAHostOrWithABadShareIsInvalid(text: String) {
        #expect(QuickConnect(text) == .invalidURL)
    }

    @Test(arguments: ["gopher://host", "x-y+z.1://host"])
    func anotherSchemeIsUnsupported(text: String) {
        #expect(QuickConnect(text) == .unsupportedScheme)
    }

    @Test(arguments: ["work", "me@example.org", "host:22", "example.org/path", "1ftp://host", "://host", "a b://c"])
    func textThatIsNotAURLIsASearch(text: String) {
        #expect(QuickConnect(" \(text) ") == .search(text))
    }

    @Test(arguments: ["", "  \n "])
    func blankTextIsEmpty(text: String) {
        #expect(QuickConnect(text) == .empty)
    }

    // MARK: - Passwords

    @Test(arguments: [
        ("sftp://user:S@host/x", "sftp://user@host/x"),
        ("sftp://user:@host/x", "sftp://user@host/x"),
        ("sftp://:S@host/x", "sftp://@host/x"),
        ("sftp://user:S@S@host/x", "sftp://user@host/x"),
        ("sftp://user:S:S@host:22/x", "sftp://user@host:22/x"),
        ("sftp://user:S%40%3A%2F@host/x", "sftp://user@host/x"),
        ("sftp://user:S/S@host/x", "sftp://user@host/x"),
        ("sftp://user:/S@host/x", "sftp://user@host/x"),
        ("sftp://user:S/S@S@host/a@b", "sftp://user@host/a@b"),
        ("sftp://user:S@S:S/S@host", "sftp://user@host"),
        ("sftp://user:S/S@[::1]/x", "sftp://user@[::1]/x"),
        ("sftp://user:\u{301}S@host/x", "sftp://user@host/x"),
        ("  sftp://user:S@host/x ", "  sftp://user@host/x "),
        ("smb://user:S@host/share", "smb://user@host/share"),
        ("sftp://user:S@", "sftp://user@"),
    ])
    func aPasswordIsDiscarded(typed: String, kept: String) {
        let text = typed.replacingOccurrences(of: "S", with: Self.secret)

        #expect(QuickConnect.withoutPassword(text) == kept)
        #expect(QuickConnect.withoutPassword(kept) == kept)

        let model = QuickConnectModel(saved: { [] })
        model.text = text
        #expect(model.text == kept)
        var everything = String(reflecting: QuickConnect(text)) + String(reflecting: model)
        dump(QuickConnect(text), to: &everything)
        dump(model, to: &everything)
        dump(model.choice, to: &everything)
        #expect(!everything.contains(Self.secret))
    }

    @Test(arguments: [
        "sftp://host:22/a@b", "sftp://user@host/a:b@c", "sftp://[::1]/a@b", "sftp://[fe80::1]:22/a:b@c",
        "sftp://user@host", "sftp://host:abc", "sftp://host:/pub", "sftp://host:abc/dir", "user:secret@host", "",
    ])
    func textWithoutAPasswordStaysAsItIs(text: String) {
        #expect(QuickConnect.withoutPassword(text) == text)
    }

    @Test(arguments: [
        ("sftp://user:p@S@host:22/a@b", "sftp://user@host:22/a@b"),
        ("sftp://user:@S@S:S@host", "sftp://user@host"),
        ("sftp://me@home:S@S@host", "sftp://me@home@host"),
        (" sftp://user:S@\u{301}S@host", " sftp://user@host"),
    ])
    func aPasswordWithAnAtSignIsDiscardedWhileItIsTyped(typed: String, kept: String) {
        let model = QuickConnectModel(saved: { [] })

        for character in typed.replacingOccurrences(of: "S", with: Self.secret).unicodeScalars {
            model.text.unicodeScalars.append(character)
        }

        #expect(model.text == kept)
        #expect(model.choice?.connection.host == "host")
    }

    @Test func aUserWithAnAtSignStaysWithoutAPassword() {
        let model = QuickConnectModel(saved: { [] })
        model.text = "sftp://user:\(Self.secret)@host"

        model.text = ""
        for character in "sftp://user@home@host" { model.text.append(character) }

        #expect(model.text == "sftp://user@home@host")
    }

    // MARK: - The model of the sheet

    private var saved: [ConnectionSpec] {
        [
            spec("Web server", host: "www.example.org"), spec("Backup", host: "nas.local", user: "admin"),
            ConnectionSpec(name: "Files", protocol: .webdav, host: "dav.example.com"),
        ]
    }

    @Test func anEmptyTextListsAllAndChoosesTheFirst() {
        let saved = saved
        let model = QuickConnectModel(saved: { saved })

        #expect(model.input == .empty)
        #expect(model.matches == saved)
        #expect(model.selection == saved[0].id)
        #expect(model.choice == .init(connection: saved[0], isSaved: true, saves: false))
    }

    @Test(arguments: [("web", [0]), ("NAS", [1]), ("admin", [1]), ("example", [0, 2]), ("nothing", [])])
    func textThatIsNotAURLFiltersByNameHostAndUser(text: String, found: [Int]) {
        let saved = saved
        let model = QuickConnectModel(saved: { saved })

        model.text = text

        #expect(model.matches == found.map { saved[$0] })
        #expect(model.selection == found.first.map { saved[$0].id })
        #expect(model.choice?.connection == found.first.map { saved[$0] })
    }

    @Test func theSelectionStaysWhileItMatches() {
        let saved = saved
        let model = QuickConnectModel(saved: { saved })
        model.selection = saved[2].id

        model.text = "example"
        #expect(model.selection == saved[2].id)

        model.text = "nas"
        #expect(model.selection == saved[1].id)
    }

    @Test func aSavedConnectionIsNeverSavedAgain() {
        let saved = saved
        let model = QuickConnectModel(saved: { saved })

        model.saves = true

        #expect(model.choice == .init(connection: saved[0], isSaved: true, saves: false))
    }

    @Test func aURLIsAdHocAndSavedOnlyWhenAsked() throws {
        let saved = saved
        let model = QuickConnectModel(saved: { saved })
        model.text = "sftp://me@example.org"

        #expect(model.matches.isEmpty)
        #expect(model.selection == nil)
        let choice = try #require(model.choice)
        #expect(!choice.isSaved)
        #expect(!choice.saves)
        #expect(!model.saves)
        // One identity for as long as the text stays.
        #expect(model.choice == choice)

        model.saves = true
        #expect(model.choice == .init(connection: choice.connection, isSaved: false, saves: true))
    }

    @Test(arguments: ["sftp://", "gopher://host/share"])
    func aURLThatCannotBeOpenedHasNoChoice(text: String) {
        let saved = saved
        let model = QuickConnectModel(saved: { saved })

        model.text = text

        #expect(model.matches.isEmpty)
        #expect(model.choice == nil)
    }
}
