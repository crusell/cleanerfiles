import AppCore
import AppKit
import Security
import SwiftUI
import TestSupport
import Testing
import VFS

@testable import AppUI

/// The editor of one connection in a window that is never ordered in.
@MainActor struct EditorScreen {
    let panel: NSPanel

    init(_ fixture: ConnectionsFixture, _ editor: ConnectionEditorModel) {
        panel = NSWindow.neverShown(
            ConnectionEditorView(model: fixture.model, editor: editor, showsOptions: true) {}
                .frame(width: 640, height: 1600))
        panel.layoutIfNeeded()
    }

    /// The controls that AppKit has made, not what the field table says.
    var controls: [NSControl] {
        // Only an assistive app gets the labels.
        _ = panel.elements
        func all(_ view: NSView) -> [NSControl] {
            (view as? NSControl).map { [$0] } ?? view.subviews.flatMap(all)
        }
        return panel.contentView.map(all) ?? []
    }

    func control(_ label: String) -> NSControl? {
        controls.first { $0.accessibilityLabel() == label }
    }

    var texts: [String] { panel.elements.texts }

    /// SwiftUI draws its pop-up buttons itself, without an AppKit control, so they are read as VoiceOver gets them.
    func popUps(_ label: String) -> [String] {
        panel.elements.filter { $0.role == .popUpButton && $0.label == label }.map { $0.value ?? "" }
    }

    /// Types into the field as the user does, and presses Return.
    func enter(_ text: String, in label: String) throws {
        try type(text, in: label).insertNewline(nil)
    }

    @discardableResult
    func type(_ text: String, in label: String) throws -> NSTextView {
        let field = try #require(control(label) as? NSTextField, "No field \(label)")
        try #require(panel.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        return editor
    }
}

private func connection(_ protocol: ConnectionProtocol, _ authentication: SSHAuthentication) -> ConnectionSpec {
    var spec = ConnectionSpec(protocol: `protocol`, host: "example.org")
    var ssh = SSHOptions()
    ssh.authentication = authentication
    if `protocol` == .sftp {
        var options = SFTPOptions()
        options.ssh = ssh
        spec.options = .sftp(options)
    } else {
        spec.options = .scp(ssh)
    }
    return spec
}

private let forms: [(ConnectionProtocol, SSHAuthentication)] =
    SSHAuthentication.allCases.map { (.sftp, $0) }
    + SSHAuthentication.allCases.filter { $0 != .askEachTime }.map { (.scp, $0) }

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)), .serialized)
struct Unit_App_ConnectionEditorView {
    @Test("Every field has the control of its type with the documented default", arguments: forms)
    func controls(_ protocol: ConnectionProtocol, _ authentication: SSHAuthentication) async throws {
        let fixture = try await ConnectionsFixture()
        let spec = connection(`protocol`, authentication)
        let editor = try await fixture.editor(spec)
        let screen = EditorScreen(fixture, editor)
        for field in ConnectionEditorField.fields(of: spec) {
            let label = ConnectionEditorTexts.label(field)
            if field.control == .popUp {
                let expected =
                    switch field {
                    case .protocol: ConnectionEditorTexts.name(`protocol`)
                    case .authentication: ConnectionEditorTexts.name(authentication)
                    default: "None"
                    }
                #expect(screen.popUps(label) == [expected], "\(label): \(screen.popUps(label))")
                continue
            }
            let control = try #require(
                screen.control(label), "No control \(label): \(screen.controls.compactMap { $0.accessibilityLabel() })")
            switch field.control {
            case .text, .integer, .file, .folder, .remotePath:
                let text = try #require(control as? NSTextField, "\(label)")
                #expect(!(text is NSSecureTextField) && text.isEditable, "\(label)")
                let expected: String =
                    switch field {
                    case .name, .host: "example.org"
                    case .maxTransferSessions: "4"
                    default: ""
                    }
                #expect(text.stringValue == expected, "\(label)")
                if field == .port {
                    #expect((text.placeholderString ?? text.placeholderAttributedString?.string) == "22")
                }
            case .secret:
                let secure = try #require(control as? NSSecureTextField, "\(label)")
                #expect(secure.stringValue.isEmpty && secure.isEnabled, "\(label)")
            case .popUp:
                break
            case .toggle:
                let toggle = try #require(control as? NSSwitch, "\(label)")
                #expect(toggle.state == (field == .fsyncAfterUpload ? .off : .on), "\(label)")
            }
        }
        // The default of the authentication itself.
        #expect(SSHOptions().authentication == .agent)
    }

    @Test("A new connection shows Agent and the lock")
    func newConnection() async throws {
        let fixture = try await ConnectionsFixture()
        fixture.model.add(.sftp)
        try await wait("The editor") { fixture.model.editor != nil }
        let screen = EditorScreen(fixture, try #require(fixture.model.editor))
        #expect(screen.popUps("Authentication") == ["Agent"])
        #expect(screen.texts.contains("Encrypted"))
    }

    @Test("Protocol offers SFTP, SCP, FTP, FTPS, S3 and WebDAV, and SCP has no Ask Each Time")
    func choices() {
        let editable: [ConnectionProtocol] = [.sftp, .scp, .ftp, .ftpsExplicit, .ftpsImplicit, .s3, .webdav]
        #expect(ConnectionFieldView.protocols(with: .sftp) == editable)
        #expect(ConnectionFieldView.protocols(with: .smb) == editable + [.smb])
        #expect(ConnectionFieldView.authentications(of: .sftp).count == 4)
        #expect(!ConnectionFieldView.authentications(of: .scp).contains(.askEachTime))
    }

    @Test("Every field has a label, and every key that is used is in the catalog")
    func strings() throws {
        let sources = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Sources/AppUI")
            .standardizedFileURL
        struct Catalog: Decodable {
            struct Entry: Decodable {}
            let strings: [String: Entry]
        }
        let catalog = try JSONDecoder().decode(
            Catalog.self, from: Data(contentsOf: sources.appending(path: "Resources/Localizable.xcstrings")))
        /// Without the arguments.
        let keys = Set(catalog.strings.keys.map { String($0.prefix { $0 != " " }) })
        for field in ConnectionEditorField.allCases {
            let label = ConnectionEditorTexts.label(field)
            #expect(keys.contains("connections.editor.field.\(field.rawValue)"))
            #expect(!label.hasPrefix("connections."))
        }
        let folder = sources.appending(path: "Connections")
        var used = 0
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            let text = try String(contentsOf: file, encoding: .utf8)
            for match in text.matches(of: /"(connections\.editor\.[A-Za-z.]+)/) {
                used += 1
                #expect(keys.contains(String(match.1)), "\(match.1)")
            }
        }
        #expect(used > 80)
    }

    @Test("An invalid port is not saved, and its message shows")
    func invalidPort() async throws {
        let fixture = try await ConnectionsFixture()
        let spec = connection(.sftp, .agent)
        let editor = try await fixture.editor(spec)
        let screen = EditorScreen(fixture, editor)
        try screen.enter("70000", in: "Port")
        try await wait("The message") { screen.texts.contains("Port must be between 1 and 65535") }
        #expect(editor.invalid == [.port])
        await editor.finish()
        #expect(try await fixture.stored().map(\.port) == [nil])

        try screen.enter("2222", in: "Port")
        try await wait("No message") { editor.invalid.isEmpty }
        await editor.finish()
        #expect(try await fixture.stored().map(\.port) == [2222])
        #expect(!screen.texts.contains("Port must be between 1 and 65535"))
    }

    @Test("A field is committed when the focus leaves it, not while typing")
    func focus() async throws {
        let fixture = try await ConnectionsFixture()
        let editor = try await fixture.editor(connection(.sftp, .agent))
        let screen = EditorScreen(fixture, editor)
        try screen.type("Renamed", in: "Name")
        try await wait("The text") { editor.text(of: .name) == "Renamed" }
        #expect(editor.draft.name == "example.org")
        try screen.type("deploy", in: "User")
        try await wait("Committed") { editor.draft.name == "Renamed" }
    }

    @Test("A typed password reaches the keychain, and the field is empty")
    func secret() async throws {
        let fixture = try await ConnectionsFixture()
        let editor = try await fixture.editor(connection(.sftp, .password))
        let screen = EditorScreen(fixture, editor)
        try screen.enter("made-up-marker", in: "Password")
        try await wait("Stored") { editor.secretState(of: .password) == .stored }
        // Only the number and an equality, so that no failure shows the secret.
        #expect(fixture.keychain.items.count == 1)
        let isThere = fixture.keychain.items.first?[kSecValueData as String] as? Data == Data("made-up-marker".utf8)
        #expect(isThere)
        #expect(screen.panel.secureField?.stringValue.isEmpty == true)
        #expect(screen.panel.undoManager?.canUndo != true)
        #expect(!screen.texts.contains { $0.contains("made-up-marker") })
        try await wait("The button") { screen.panel.elements.hasButton("Forget Password") }
        #expect(screen.texts.contains("Stored in Keychain"))
        try screen.panel.elements.press(button: "Forget Password")
        try await wait("Forgotten") { editor.secretState(of: .password) == .none }
        #expect(fixture.keychain.items.isEmpty)
    }

    @Test("Without the entitlement the message shows, and the connection is saved")
    func missingEntitlement() async throws {
        let fixture = try await ConnectionsFixture()
        fixture.keychain.setFixedStatus(errSecMissingEntitlement)
        let editor = try await fixture.editor(connection(.sftp, .password))
        let screen = EditorScreen(fixture, editor)
        try screen.enter("made-up-marker", in: "Password")
        try await wait("The message") {
            screen.texts.contains { $0.hasPrefix("The password could not be saved in the Keychain.") }
        }
        try screen.enter("Renamed", in: "Name")
        await editor.finish()
        #expect(try await fixture.stored().map(\.name) == ["Renamed"])
    }

    @Test(
        "The banner says how Test Connection went, and never what a server said",
        arguments: [
            (nil, "Connection succeeded."), (.timedOut, "The server did not answer in time."),
            (.connectionRefused, "The server refused the connection."),
            (.other(domain: "made-up", code: 7, message: "server-marker"), "Something unexpected went wrong."),
        ] as [(VFSError?, String)])
    func result(_ error: VFSError?, _ text: String) async throws {
        let fixture = try await ConnectionsFixture()
        let editor = try await fixture.editor(connection(.sftp, .agent))
        fixture.engine.answer = { request in
            switch request {
            case .connect:
                if let error { throw error }
                return .done
            case .stat:
                return .entry(
                    Entry(
                        name: FileName(raw: Data()), kind: .directory, size: 0, modified: nil, isHidden: false,
                        backendSpecific: [:]))
            case .listKnownHosts: return .knownHosts([])
            default: return .done
            }
        }
        let screen = EditorScreen(fixture, editor)
        try screen.panel.elements.press(button: "Test Connection")
        try await wait("The banner") { screen.texts.contains(text) }
        let texts = screen.texts
        #expect(!texts.contains { $0.contains("server-marker") })
        if error == nil {
            #expect(texts.contains { $0.hasPrefix("Connected in ") && $0.hasSuffix(" s.") })
        } else {
            #expect(texts.contains("Connection failed."))
            #expect(texts.contains("Show Details"))
        }
        if error == .connectionRefused {
            #expect(texts.contains("The server refused the connection on this port."))
        }
    }

    @Test("The texts of the banner")
    func banners() {
        let locale = Locale(identifier: "en_GB")
        let success = ConnectionEditorTexts.success(after: .milliseconds(400), locale: locale)
        #expect(success.title == "Connection succeeded." && success.message == "Connected in 0.4 s.")
        #expect(ConnectionEditorTexts.success(after: nil, locale: locale).message == nil)
        let failure = ConnectionEditorTexts.failure(
            .other(domain: "made-up", code: 7, message: "server-marker"), of: .sftp)
        #expect(failure.message == "Something unexpected went wrong." && failure.detail == "other made-up 7")
        #expect(
            ConnectionEditorTexts.failure(.hostNotFound("server-marker"), of: .sftp).message
                == "The server could not be found.")
        // S3 answers a wrong key with 403 (protocols.md section 7.7).
        let refused = ConnectionEditorTexts.failure(.permissionDenied(.root), of: .s3).message
        #expect(refused?.contains("access key ID") == true && refused?.contains("secret key") == true)
        #expect(ConnectionEditorTexts.failure(.permissionDenied(.root), of: .webdav).message?.contains("key") == false)
        #expect(ConnectionEditorView.unencryptedText(.s3).contains("http://"))
        #expect(ConnectionEditorView.unencryptedText(.webdav).contains("password"))
        #expect(ConnectionEditorTexts.field(markedBy: .hostNotFound("x"))?.field == .host)
        #expect(ConnectionEditorTexts.field(markedBy: .timedOut) == nil)
    }

    @Test("SCP and a protocol without a form have their banner")
    func protocolBanners() async throws {
        let fixture = try await ConnectionsFixture()
        let scp = try await fixture.editor(connection(.scp, .agent))
        let scpScreen = EditorScreen(fixture, scp)
        #expect(scpScreen.texts.contains { $0.hasPrefix("SCP can’t list folders on its own.") })

        let other = try await fixture.editor(ConnectionSpec(protocol: .smb, host: "smb.example.org"))
        let screen = EditorScreen(fixture, other)
        #expect(screen.texts.contains("The settings of this protocol cannot be edited yet."))
        #expect(!screen.texts.contains("Encrypted"))
        #expect(screen.popUps("Protocol") == ["SMB"])
        // Nothing can be tested without a form, and it has no port of its own.
        #expect(scpScreen.panel.elements.hasButton("Test Connection"))
        #expect(!screen.panel.elements.hasButton("Test Connection"))
        #expect(ConnectionEditorTexts.placeholder(.port, of: .s3) == nil)
    }
}

private let ftpForms: [(ConnectionProtocol, Bool)] = [
    (.ftp, false), (.ftp, true), (.ftpsExplicit, false), (.ftpsImplicit, false),
]

private let unencryptedWarning = "Plain FTP sends passwords unencrypted."

private func ftpConnection(_ protocol: ConnectionProtocol, anonymous: Bool = false) -> ConnectionSpec {
    var spec = ConnectionSpec(protocol: `protocol`, host: "example.org")
    spec.user = "demo"
    var options = FTPOptions()
    options.anonymous = anonymous
    spec.options = .ftp(options)
    return spec
}

extension Unit_App_ConnectionEditorView {
    @Test("FTP and FTPS fields have their controls with the documented defaults", arguments: ftpForms)
    func ftpControls(_ protocol: ConnectionProtocol, _ anonymous: Bool) async throws {
        let fixture = try await ConnectionsFixture()
        let spec = ftpConnection(`protocol`, anonymous: anonymous)
        let screen = EditorScreen(fixture, try await fixture.editor(spec))
        let popUps = ["Mode": "Passive", "Encoding": "UTF-8", "List command": "Automatic"]
        for (label, value) in popUps {
            #expect(screen.popUps(label) == [value], "\(label): \(screen.popUps(label))")
        }
        let timeZone = try #require(screen.control("Server time zone") as? NSTextField)
        #expect(timeZone.stringValue == "UTC" && timeZone.isEditable)
        let keepAlive = try #require(screen.control("Keep-alive during transfers") as? NSSwitch)
        #expect(keepAlive.state == .on)
        let toggle = try #require(screen.control("Anonymous") as? NSSwitch)
        #expect(toggle.state == (anonymous ? .on : .off))
        #expect((screen.control("User") == nil) == anonymous)
        #expect((screen.control("Password") == nil) == anonymous)
        #expect(screen.control("Use ~/.ssh/config for this host") == nil)
        let port = try #require(screen.control("Port") as? NSTextField)
        #expect(
            (port.placeholderString ?? port.placeholderAttributedString?.string)
                == (`protocol` == .ftpsImplicit ? "990" : "21"))
    }

    @Test("Plain FTP has the warning and Not encrypted, FTPS has Encrypted", arguments: ftpForms)
    func warningBanner(_ protocol: ConnectionProtocol, _ anonymous: Bool) async throws {
        let fixture = try await ConnectionsFixture()
        let screen = EditorScreen(
            fixture, try await fixture.editor(ftpConnection(`protocol`, anonymous: anonymous)))
        let isPlain = `protocol` == .ftp
        #expect(screen.texts.contains(unencryptedWarning) == isPlain)
        #expect(screen.texts.contains("Not encrypted") == isPlain)
        #expect(screen.texts.contains("Encrypted") == !isPlain)
    }

    @Test("The warning has no control that closes it")
    func warningStays() async throws {
        let fixture = try await ConnectionsFixture()
        var buttons: [[String]] = []
        for `protocol` in [ConnectionProtocol.ftp, .ftpsExplicit] {
            let screen = EditorScreen(fixture, try await fixture.editor(ftpConnection(`protocol`)))
            buttons.append(screen.panel.elements.filter { $0.role == .button }.map { $0.label ?? "" })
        }
        #expect(buttons[0] == buttons[1])
    }

    @Test("A missing user of FTP is said in its field")
    func missingUser() {
        #expect(ConnectionEditorTexts.placeholder(.user, of: .ftp) == "Needed unless Anonymous is on")
        #expect(ConnectionEditorTexts.placeholder(.user, of: .sftp) == "From ~/.ssh/config or your user name")
        #expect(ConnectionEditorTexts.placeholder(.user, of: .s3) == nil)
    }

    @Test("Each option name is readable")
    func optionNames() {
        #expect(
            FTPOptions.Encoding.allCases.map(ConnectionEditorTexts.name) == [
                "UTF-8", "Windows-1252", "ISO 8859-1", "CP437", "Windows-1251", "Shift JIS", "GBK", "Big5", "EUC-KR",
            ])
        #expect(FTPOptions.Mode.allCases.map(ConnectionEditorTexts.name) == ["Passive", "Active"])
        #expect(FTPOptions.ListCommand.allCases.map(ConnectionEditorTexts.name) == ["Automatic", "LIST -a", "LIST"])
    }
}
