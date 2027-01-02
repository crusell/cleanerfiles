import ConnectionStore
import Credentials
import Diagnostics
import EngineProtocol
import Foundation
import Security
import TestSupport
import Testing
import VFS

@testable import AppCore

/// The editor on a library in a temporary folder, with the engine and the Keychain of `CoordinatorFixture`.
@MainActor
final class EditorFixture {
    let base = CoordinatorFixture()
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cfm-editor-\(UUID().uuidString)")
    let library: ConnectionLibrary
    private(set) var edits = 0

    init() throws {
        library = try ConnectionLibrary(directory: folder)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    /// The editor of a connection that the library has.
    func saved(_ spec: ConnectionSpec, undo: UndoManager? = nil) async throws -> ConnectionEditorModel {
        try await library.save(spec)
        return model(try #require(await stored(spec.id)), isSaved: true, undo: undo)
    }

    func model(_ spec: ConnectionSpec, isSaved: Bool, undo: UndoManager? = nil) -> ConnectionEditorModel {
        let model = ConnectionEditorModel(spec, isSaved: isSaved, library: library, coordinator: base.coordinator)
        model.undoManager = undo
        model.onEdit = { [weak self] in self?.edits += 1 }
        return model
    }

    func stored(_ id: ConnectionID) async -> ConnectionSpec? {
        await library.contents.connections.first { $0.id == id }
    }

    func lookup(_ spec: ConnectionSpec) async throws -> String {
        let request = CredentialRequest(kind: .password, fileSystem: .connection(spec.id), prompt: "")
        return switch try await base.store.secret(for: #require(spec.credentialReference(for: request))) {
        case .found(let secret): secret.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
        case .notFound: "not found"
        case .endpointChanged: "endpoint changed"
        }
    }

    /// Refreshes while the engine knows these host keys. nil means that it fails.
    func refresh(_ model: ConnectionEditorModel, hosts: [KnownHost]? = []) async throws {
        let refresh = Task { await model.refresh() }
        let call = try await base.engine.next(.listKnownHosts)
        if let hosts { call.reply(.knownHosts(hosts)) } else { call.fail(.connectionLost) }
        await refresh.value
    }

    func secret(_ text: String) -> Secret {
        Secret(bytes: text.utf8) { [erased = base.erased] _ in erased.append(text) }
    }
}

extension ConnectionEditorModel {
    /// Types and commits, as one step for the undo manager.
    func enter(_ text: String, in field: ConnectionEditorField) {
        type(text, in: field)
        step { commit(field) }
    }

    /// One pass of the event loop.
    func step(_ body: () -> Void) {
        undoManager?.beginUndoGrouping()
        body()
        undoManager?.endUndoGrouping()
    }

    fileprivate var ssh: SSHOptions? { draft.options.ssh }
}

@MainActor func editorUndoManager() -> UndoManager {
    let manager = UndoManager()
    manager.groupsByEvent = false
    return manager
}

private func host(_ pattern: String) -> KnownHost {
    KnownHost(hostPattern: pattern, keyType: "ssh-ed25519", fingerprint: "SHA256:\(pattern)", trustedAt: nil)
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_ConnectionEditor {
    typealias Field = ConnectionEditorField
    let fixture: EditorFixture

    init() throws { fixture = try EditorFixture() }

    // MARK: - The form

    @Test("Every field has the control of its type and the documented default")
    func defaults() throws {
        let model = fixture.model(ConnectionSpec(protocol: .sftp, host: ""), isSaved: false)
        let texts: [(Field, Field.Control, Field.Section, String)] = [
            (.name, .text, .identity, ""), (.host, .text, .server, ""),
            (.port, .integer(1...65535), .server, ""), (.user, .text, .server, ""),
            (.privateKeyPath, .file, .authentication, ""), (.initialPath, .remotePath, .folders, ""),
            (.localFolder, .folder, .folders, ""), (.maxTransferSessions, .integer(1...8), .options, "4"),
            (.agentSocketPath, .file, .options, ""), (.jumpHost, .text, .options, ""),
            (.password, .secret, .authentication, ""), (.passphrase, .secret, .authentication, ""),
        ]
        let toggles: [(Field, Bool)] = [
            (.reconnectAutomatically, true), (.useUserConfig, true), (.fallBackToSCP, true),
            (.fsyncAfterUpload, false),
        ]
        for (field, control, section, text) in texts {
            #expect(field.control == control && field.section == section && model.text(of: field) == text, "\(field)")
        }
        for (field, isOn) in toggles {
            #expect(field.control == .toggle && field.section == .options && model.isOn(field) == isOn, "\(field)")
        }
        for (field, section) in [
            (Field.protocol, Field.Section.identity), (.group, .identity), (.authentication, .authentication),
        ] {
            #expect(field.control == .popUp && field.section == section, "\(field)")
        }
        // Those of FTP, S3 and WebDAV are in ConnectionEditorFTPTests and ConnectionEditorHTTPTests.
        #expect(
            texts.count + toggles.count + 3 + Self.ftpFields.count + Self.httpFields.count + Self.smbFields.count
                == Field.allCases.count)
        #expect(model.draft.protocol == .sftp && model.draft.groupID == nil && model.ssh?.authentication == .agent)
        #expect(model.invalid.isEmpty)
    }

    @Test("Every stored value of a connection has a field, apart from identity, place, star and sync")
    func everyOption() throws {
        var (ftp, s3, webDAV) = (ConnectionSpec.populated(), ConnectionSpec.populated(), ConnectionSpec.populated())
        var smb = ConnectionSpec.populated()
        (smb.protocol, smb.options) = (.smb, .smb(SMBOptions()))
        (ftp.protocol, ftp.options) = (.ftp, .ftp(FTPOptions()))
        (s3.protocol, s3.options) = (.s3, .s3(S3Options()))
        (webDAV.protocol, webDAV.options) = (.webdav, .webdav(WebDAVOptions()))
        var names: Set<String> = ["httpAuthentication"]
        for spec in [ConnectionSpec.populated(), ftp, s3, webDAV, smb] {
            let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(spec))
            var keys = Set(try #require(encoded as? [String: Any]).keys)
            keys.formUnion(try #require((encoded as? [String: Any])?["options"] as? [String: Any]).keys)
            keys.subtract(["id", "sortIndex", "isFavourite", "syncWithICloud", "options"])
            names.formUnion(keys.map { $0 == "groupID" ? "group" : String($0.split(separator: ".").last ?? "") })
        }
        #expect(names == Set(Field.allCases.map(\.rawValue)).subtracting(["password", "passphrase"]))
    }

    @Test("The fields follow the protocol and the authentication")
    func fields() {
        let common: [Field] = [.name, .protocol, .group, .host, .port, .user]
        let folders: [Field] = [.initialPath, .localFolder, .reconnectAutomatically, .maxTransferSessions]
        let ssh: [Field] = [.useUserConfig, .agentSocketPath, .jumpHost]
        let sftpOnly: [Field] = [.fallBackToSCP, .fsyncAfterUpload]
        let secrets: [(SSHAuthentication, [Field])] = [
            (.agent, []), (.askEachTime, []), (.password, [.password]), (.key, [.privateKeyPath, .passphrase]),
        ]
        for (authentication, extra) in secrets {
            var spec = sftp(authentication)
            #expect(Field.fields(of: spec) == common + [.authentication] + extra + folders + ssh + sftpOnly)
            guard authentication != .askEachTime, case .sftp(let options) = spec.options else { continue }
            spec.protocol = .scp
            spec.options = .scp(options.ssh)
            #expect(Field.fields(of: spec) == common + [.authentication] + extra + folders + ssh)
        }
    }

    // MARK: - Editing

    @Test("Each text field stores its value, and empty text stores none")
    func values() async throws {
        let model = try await fixture.saved(sftp(.key))
        let home = NSHomeDirectory()
        let typed: [(Field, String)] = [
            (.name, "Web"), (.host, "web.example.com"), (.port, "2222"), (.user, "deploy"),
            (.privateKeyPath, home + "/.ssh/cfm_test"), (.initialPath, "/var/www"), (.localFolder, home + "/Sites"),
            (.maxTransferSessions, "8"), (.agentSocketPath, home + "/agent.sock"), (.jumpHost, "me@jump:22"),
        ]
        for (field, text) in typed { model.enter(text, in: field) }
        for field in [Field.reconnectAutomatically, .useUserConfig, .fallBackToSCP] { model.set(field, to: false) }
        model.set(.fsyncAfterUpload, to: true)
        await model.finish()

        var stored = try #require(await fixture.stored(model.draft.id))
        #expect(stored == model.draft)
        #expect(stored.name == "Web" && stored.host == "web.example.com" && stored.port == 2222)
        #expect(stored.user == "deploy" && stored.initialPath == "/var/www" && stored.localFolder == "~/Sites")
        #expect(stored.maxTransferSessions == 8 && !stored.reconnectAutomatically)
        guard case .sftp(let options) = stored.options else { throw NotMet() }
        #expect(options.ssh.privateKeyPath == "~/.ssh/cfm_test" && options.ssh.agentSocketPath == "~/agent.sock")
        #expect(options.ssh.jumpHost == "me@jump:22" && !options.ssh.useUserConfig)
        #expect(!options.fallBackToSCP && options.fsyncAfterUpload)
        #expect(model.text(of: .localFolder) == "~/Sites" && model.text(of: .port) == "2222")
        #expect(!model.isOn(.useUserConfig) && model.isOn(.fsyncAfterUpload))

        for field in [Field.port, .user, .privateKeyPath, .initialPath, .localFolder, .agentSocketPath, .jumpHost] {
            model.enter("", in: field)
        }
        await model.finish()
        stored = try #require(await fixture.stored(model.draft.id))
        #expect(stored.port == nil && stored.user == nil && stored.initialPath == nil && stored.localFolder == nil)
        #expect(stored.options.ssh?.privateKeyPath == nil && stored.options.ssh?.agentSocketPath == "")
        #expect(stored.options.ssh?.jumpHost == "")
        #expect(model.invalid.isEmpty && !model.couldNotStore)
    }

    @Test(
        "An invalid value is not stored, is reported, and its text stays",
        arguments: [
            (Field.name, " "), (.host, "-oProxyCommand=x"), (.host, ""), (.port, "0"), (.port, "65536"),
            (.port, "ssh"), (.user, "a b"), (.privateKeyPath, "id"), (.initialPath, "var"), (.localFolder, "Sites"),
            (.maxTransferSessions, "9"), (.maxTransferSessions, "0"), (.maxTransferSessions, ""),
            (.agentSocketPath, "x"), (.jumpHost, "-x"),
        ])
    fileprivate func invalid(_ field: ConnectionEditorField, _ text: String) async throws {
        let model = try await fixture.saved(sftp(.key))
        let before = model.draft
        let good = model.text(of: field)
        model.enter(text, in: field)
        await model.finish()
        #expect(model.invalid == [field] && model.text(of: field) == text)
        #expect(model.draft == before)
        #expect(await fixture.stored(before.id) == before)

        // Another field is still saved, and the old value is valid again.
        model.set(.fsyncAfterUpload, to: true)
        await model.finish()
        #expect(await fixture.stored(before.id) == model.draft && model.draft != before)
        model.enter(good, in: field)
        #expect(model.invalid.isEmpty && model.text(of: field) == good)
    }

    @Test("Nothing is validated or stored while typing")
    func typing() async throws {
        let model = try await fixture.saved(sftp())
        let before = model.draft
        model.type("99999", in: .port)
        model.type("99999", in: .port)
        #expect(model.text(of: .port) == "99999" && model.invalid.isEmpty && model.draft == before)
        #expect(fixture.edits == 1)
        try await fixture.base.engine.settle()
        #expect(await fixture.stored(before.id) == before)

        await model.finish()
        #expect(model.invalid == [.port])
    }

    @Test("A new connection is stored once it is complete, under the name of its host")
    func newConnection() async throws {
        let undo = editorUndoManager()
        let model = fixture.model(ConnectionSpec(protocol: .sftp, host: ""), isSaved: false, undo: undo)
        model.enter("deploy", in: .user)
        await model.finish()
        #expect(!model.isSaved && model.invalid.isEmpty)
        #expect(await fixture.library.contents.connections.isEmpty)
        model.replaceSecret(fixture.secret("early"), for: .password)
        // There is no step back to values that cannot be saved.
        undo.undo()
        #expect(model.draft.user == "deploy")

        model.enter("example.org", in: .host)
        model.enter("2222", in: .port)
        await model.finish()
        #expect(model.isSaved && model.draft.name == "example.org" && model.draft.port == 2222)
        #expect(await fixture.stored(model.draft.id) == model.draft)
        #expect(fixture.base.keychain.calls.allSatisfy { $0.kind == .read })

        model.enter("other.org", in: .host)
        await model.finish()
        #expect(model.draft.name == "example.org")
        #expect(await fixture.library.contents.connections.map(\.host) == ["other.org"])
    }

    @Test("A change of protocol keeps every value that both have")
    func protocols() async throws {
        var spec = sftp(.askEachTime)
        spec.port = 2222
        var options = SFTPOptions()
        options.ssh.authentication = .askEachTime
        options.ssh.jumpHost = "jump"
        options.ssh.useUserConfig = false
        options.fsyncAfterUpload = true
        spec.options = .sftp(options)
        let model = try await fixture.saved(spec)

        model.choose(ConnectionProtocol.scp)
        var ssh = options.ssh
        ssh.authentication = .agent
        #expect(model.draft.options == .scp(ssh) && model.draft.port == 2222 && model.draft.user == "demo")
        model.choose(SSHAuthentication.askEachTime)
        #expect(model.ssh?.authentication == .agent)
        model.choose(SSHAuthentication.key)
        model.choose(ConnectionProtocol.sftp)
        ssh.authentication = .key
        var expected = SFTPOptions()
        expected.ssh = ssh
        #expect(model.draft.options == .sftp(expected))
        model.choose(ConnectionProtocol.ftp)
        #expect(model.draft.options == .ftp(FTPOptions()) && model.draft.host == spec.host)
        await model.finish()
        #expect(await fixture.stored(spec.id) == model.draft)
    }

    @Test("Text in a field that the new protocol does not have is dropped with its error")
    func droppedText() async throws {
        let model = try await fixture.saved(sftp())
        model.enter("-x", in: .jumpHost)
        #expect(model.invalid == [.jumpHost])
        model.choose(ConnectionProtocol.ftp)
        #expect(model.invalid.isEmpty && model.text(of: .jumpHost) == "")
    }

    @Test("A value that the new protocol refuses is reported, and nothing is stored until it is corrected")
    func refusedByProtocol() async throws {
        var spec = ConnectionSpec(protocol: .ftp, host: "example.org")
        spec.user = "a'b"
        let model = try await fixture.saved(spec)
        model.choose(ConnectionProtocol.sftp)
        await model.finish()
        #expect(model.invalid == [.user] && model.couldNotStore)
        #expect(await fixture.stored(spec.id)?.protocol == .ftp)
        model.enter("ab", in: .user)
        await model.finish()
        #expect(model.invalid.isEmpty && !model.couldNotStore)
        #expect(await fixture.stored(spec.id) == model.draft)
    }

    @Test("A star and a group given elsewhere survive a save, and following them is no edit")
    func follow() async throws {
        let group = ConnectionGroup(name: "g")
        try await fixture.library.save(group)
        let model = try await fixture.saved(sftp())
        let id = model.draft.id
        let elsewhere = try await fixture.library.edit(id) { @Sendable record in
            record.isFavourite = true
            record.groupID = group.id
        }
        model.enter("other.org", in: .host)
        await model.finish()
        let stored = try #require(await fixture.stored(id))
        #expect(stored.isFavourite && stored.groupID == group.id && stored.host == "other.org")

        let edits = fixture.edits
        var renamed = try #require(elsewhere)
        renamed.name = "Elsewhere"
        model.follow(renamed)
        #expect(model.draft.isFavourite && model.draft.groupID == group.id && model.draft.name == "Example")
        #expect(fixture.edits == edits)
    }

    @Test("A connection deleted elsewhere is not brought back, and gets no secret")
    func deleted() async throws {
        let model = try await fixture.saved(sftp())
        try await fixture.library.deleteConnection(model.draft.id)
        model.enter("other.org", in: .host)
        model.replaceSecret(fixture.secret("late"), for: .password)
        await model.finish()
        #expect(await fixture.library.contents.connections.isEmpty)
        #expect(fixture.base.stored.isEmpty && model.secretState(of: .password) == .none)
    }

    @Test("A library that cannot be written is reported until a save succeeds")
    func couldNotStore() async throws {
        let model = try await fixture.saved(sftp())
        let files = FileManager.default
        let aside = fixture.folder.appendingPathExtension("aside")
        defer { try? files.removeItem(at: aside) }
        try files.moveItem(at: fixture.folder, to: aside)
        try Data().write(to: fixture.folder)
        model.enter("other.org", in: .host)
        await model.finish()
        #expect(model.couldNotStore && model.draft.host == "other.org")

        try files.removeItem(at: fixture.folder)
        try files.moveItem(at: aside, to: fixture.folder)
        model.enter("2222", in: .port)
        await model.finish()
        #expect(!model.couldNotStore)
        #expect(await fixture.stored(model.draft.id) == model.draft)
    }

    @Test("An edit sends the engine nothing")
    func noEngine() async throws {
        let model = try await fixture.saved(sftp())
        model.enter("other.org", in: .host)
        model.choose(ConnectionProtocol.scp)
        model.replaceSecret(fixture.secret("typed"), for: .password)
        await model.finish()
        try await fixture.base.engine.settle()
        #expect(fixture.base.engine.requests.isEmpty)
    }

    // MARK: - Secrets

    @Test("A typed password goes to Credentials and nowhere else")
    func marker() async throws {
        let marker = "cfm-marker-5e1f"
        let undo = editorUndoManager()
        let model = try await fixture.saved(sftp(), undo: undo)
        model.type(marker, in: .password)
        model.commit(.password)
        #expect(model.text(of: .password) == "" && fixture.edits == 0)
        model.replaceSecret(fixture.secret(marker), for: .password)
        #expect(fixture.edits == 1 && !undo.canUndo)
        await model.finish()
        model.enter("2222", in: .port)
        await model.finish()

        #expect(model.secretState(of: .password) == .stored && fixture.base.stored == [marker])
        // The model, its chain and the undo manager have let go of it.
        try await until { fixture.base.erased.values == [marker] }
        var dumped = ""
        dump(model, to: &dumped)
        #expect(!dumped.contains(marker) && !String(reflecting: model.draft).contains(marker))
        var files = [try await fixture.library.exportData()]
        for name in try FileManager.default.contentsOfDirectory(atPath: fixture.folder.path) {
            files.append(try Data(contentsOf: fixture.folder.appendingPathComponent(name)))
        }
        #expect(files.count > 1)
        #expect(files.allSatisfy { !$0.isEmpty && $0.range(of: Data(marker.utf8)) == nil })
    }

    @Test("A connect finds the stored password without a question")
    func passwordRoundTrip() async throws {
        let model = try await fixture.saved(sftp())
        model.replaceSecret(fixture.secret("typed"), for: .password)
        await model.finish()
        try await fixture.base.connect(model.draft)
        #expect(await fixture.base.ask(.password, model.draft).value == .secret("typed"))
        #expect(fixture.base.keychain.items.first?[kSecAttrLabel as String] as? String == "CleanerFiles: Example")
    }

    @Test(
        "A connect finds the stored passphrase of a key in ~ form without a question",
        arguments: ["/.ssh/cfm_test", "/.ssh/../.ssh/cfm_test"])
    func passphraseRoundTrip(path: String) async throws {
        let path = NSHomeDirectory() + path
        let model = try await fixture.saved(sftp(.key))
        model.enter(path, in: .privateKeyPath)
        model.replaceSecret(fixture.secret("typed"), for: .passphrase)
        await model.finish()
        #expect(model.ssh?.privateKeyPath?.hasPrefix("~/") == true && model.secretState(of: .passphrase) == .stored)
        try await fixture.base.connect(model.draft)
        let prompt = "Enter passphrase for key '\(path)': "
        #expect(await fixture.base.ask(.keyPassphrase, model.draft, prompt: prompt).value == .secret("typed"))
        #expect(fixture.base.keychain.items.first?[kSecAttrLabel as String] as? String == "CleanerFiles: cfm_test")

        model.forgetSecret(of: .passphrase)
        await model.finish()
        #expect(fixture.base.stored.isEmpty && model.secretState(of: .passphrase) == .none)
    }

    @Test("The editor and a question of the engine mean the same Keychain item")
    func sameReference() {
        for kind in ConnectionProtocol.allCases {
            var spec = ConnectionSpec(name: "Example", protocol: kind, host: "Example.org")
            for (port, user) in [(nil, nil), (2222, "demo")] as [(UInt16?, String?)] {
                (spec.port, spec.user) = (port, user)
                let request = CredentialRequest(
                    kind: .password, fileSystem: .connection(spec.id), prompt: "demo's password: ")
                #expect(spec.passwordReference == spec.credentialReference(for: request))
            }
        }
        for authentication in SSHAuthentication.allCases {
            let spec = sftp(authentication)
            for path in ["/keys/id_ed25519", "/keys/it's a 'key': ", "/keys/\u{301}é"] {
                let request = CredentialRequest(
                    kind: .keyPassphrase, fileSystem: .connection(spec.id),
                    prompt: "Enter passphrase for key '\(path)': ")
                let reference = spec.passphraseReference(keyPath: path)
                #expect(reference == spec.credentialReference(for: request))
                #expect((reference == nil) == (authentication == .askEachTime))
                #expect(spec.credentialName(keyPath: path) == spec.credentialName(for: request))
            }
        }
    }

    @Test("Nothing is stored for Ask Each Time, for a host with |, or without a key file")
    func notStored() async throws {
        for (spec, field) in [
            (sftp(.askEachTime), Field.password), (sftp(.password, host: "a|b"), .password), (sftp(.key), .passphrase),
            (sftp(.agent), .password),
        ] {
            let model = fixture.model(spec, isSaved: true)
            model.replaceSecret(fixture.secret("typed"), for: field)
            await model.finish()
            #expect(model.secretState(of: .password) == .none && model.secretState(of: .passphrase) == .none)
        }
        #expect(fixture.base.keychain.calls.isEmpty)
    }

    @Test("A password typed just before the address changes is found for the new address")
    func passwordThenHost() async throws {
        let model = try await fixture.saved(sftp())
        model.replaceSecret(fixture.secret("typed"), for: .password)
        model.enter("other.org", in: .host)
        await model.finish()
        #expect(try await fixture.lookup(model.draft) == "typed" && model.secretState(of: .password) == .stored)
    }

    @Test("A change of host, port, user or protocol takes the password along, and so do undo and redo")
    func rebind() async throws {
        let undo = editorUndoManager()
        let model = try await fixture.saved(sftp(), undo: undo)
        let original = model.draft
        try await fixture.base.keep("kept", for: original)
        let edits: [(ConnectionEditorModel) -> Void] = [
            { $0.enter("other.org", in: .host) }, { $0.enter("2222", in: .port) }, { $0.enter("root", in: .user) },
            { model in model.step { model.choose(ConnectionProtocol.scp) } },
        ]
        for edit in edits {
            edit(model)
            await model.finish()
            #expect(try await fixture.lookup(model.draft) == "kept")
        }
        let last = model.draft
        for _ in edits { undo.undo() }
        await model.finish()
        #expect(model.draft == original)
        #expect(try await fixture.lookup(original) == "kept")
        for _ in edits { undo.redo() }
        await model.finish()
        #expect(model.draft == last)
        #expect(try await fixture.lookup(last) == "kept")
    }

    @Test("The password follows the address also while the connection asks each time")
    func rebindWhileAsking() async throws {
        let model = try await fixture.saved(sftp())
        try await fixture.base.keep("kept", for: model.draft)
        model.choose(SSHAuthentication.askEachTime)
        model.enter("other.org", in: .host)
        model.choose(SSHAuthentication.password)
        await model.finish()
        #expect(try await fixture.lookup(model.draft) == "kept" && model.secretState(of: .password) == .stored)
    }

    @Test("A password bound to another address stays there")
    func noRebind() async throws {
        let model = try await fixture.saved(sftp())
        var elsewhere = model.draft
        elsewhere.host = "elsewhere.org"
        try await fixture.base.keep("kept", for: elsewhere)
        model.enter("other.org", in: .host)
        await model.finish()
        #expect(
            try await fixture.lookup(model.draft) == "endpoint changed" && model.secretState(of: .password) == .none)
        #expect(try await fixture.lookup(elsewhere) == "kept")
    }

    @Test("Without the keychain entitlement the password is reported as not saved, and the connection is saved")
    func missingEntitlement() async throws {
        let model = try await fixture.saved(sftp())
        fixture.base.keychain.setFixedStatus(errSecMissingEntitlement)
        model.replaceSecret(fixture.secret("typed"), for: .password)
        model.enter("other.org", in: .host)
        await model.finish()
        #expect(model.secretState(of: .password) == .notSaved(.missingEntitlement) && !model.couldNotStore)
        #expect(await fixture.stored(model.draft.id)?.host == "other.org")
        try await fixture.refresh(model)
        #expect(model.secretState(of: .password) == .notSaved(.missingEntitlement))

        model.forgetSecret(of: .password)
        await model.finish()
        #expect(model.secretState(of: .password) == .none)
    }

    @Test("A passphrase that was not saved is not reported for another key")
    func otherKey() async throws {
        let model = try await fixture.saved(sftp(.key))
        model.enter("/keys/a", in: .privateKeyPath)
        fixture.base.keychain.setFixedStatus(errSecInteractionNotAllowed)
        model.replaceSecret(fixture.secret("typed"), for: .passphrase)
        await model.finish()
        #expect(model.secretState(of: .passphrase) == .notSaved(.locked))
        model.enter("/keys/b", in: .privateKeyPath)
        await model.finish()
        #expect(model.secretState(of: .passphrase) == .none)
    }

    @Test("Forget Password leaves the password of another connection")
    func forgetPassword() async throws {
        let other = sftp()
        try await fixture.base.keep("other", for: other)
        let model = try await fixture.saved(sftp())
        try await fixture.base.keep("mine", for: model.draft)
        try await fixture.refresh(model)
        #expect(model.secretState(of: .password) == .stored && fixture.edits == 0)
        model.forgetSecret(of: .password)
        await model.finish()
        #expect(model.secretState(of: .password) == .none && fixture.base.stored == ["other"])
    }

    // MARK: - Undo

    @Test("Undo and redo take back one change each, and are saved")
    func undo() async throws {
        let undo = editorUndoManager()
        let model = try await fixture.saved(sftp(), undo: undo)
        let original = model.draft
        model.enter("Web", in: .name)
        model.enter("other.org", in: .host)
        model.replaceSecret(fixture.secret("typed"), for: .password)
        undo.undo()
        #expect(model.draft.name == "Web" && model.draft.host == "example.org")
        undo.undo()
        #expect(model.draft == original && !undo.canUndo)
        await model.finish()
        #expect(await fixture.stored(original.id) == original)
        #expect(model.secretState(of: .password) == .stored)

        undo.redo()
        undo.redo()
        await model.finish()
        #expect(model.draft.name == "Web" && model.draft.host == "other.org" && !undo.canRedo)
        #expect(await fixture.stored(original.id) == model.draft)
    }

    @Test("Undo of SFTP to SCP brings back what SCP does not have")
    func undoProtocol() async throws {
        let undo = editorUndoManager()
        var spec = sftp(.askEachTime)
        var options = SFTPOptions()
        options.ssh.authentication = .askEachTime
        options.fallBackToSCP = false
        options.fsyncAfterUpload = true
        spec.options = .sftp(options)
        let model = try await fixture.saved(spec, undo: undo)
        model.step { model.choose(ConnectionProtocol.scp) }
        undo.undo()
        #expect(model.draft.options == .sftp(options) && model.draft.protocol == .sftp)
    }

    @Test("A group is a step of its own, and no step touches a star or group given elsewhere")
    func undoGroup() async throws {
        let (first, second) = (ConnectionGroup(name: "1"), ConnectionGroup(name: "2"))
        try await fixture.library.save(first)
        try await fixture.library.save(second)
        let undo = editorUndoManager()
        let model = try await fixture.saved(sftp(), undo: undo)
        let id = model.draft.id
        model.step { model.choose(group: first.id) }
        model.enter("other.org", in: .host)
        await model.finish()
        #expect(await fixture.stored(id)?.groupID == first.id)

        let elsewhere = try await fixture.library.edit(id) { @Sendable record in
            record.groupID = second.id
            record.isFavourite = true
        }
        model.follow(try #require(elsewhere))
        undo.undo()
        await model.finish()
        var stored = try #require(await fixture.stored(id))
        #expect(stored.host == "example.org" && stored.groupID == second.id && stored.isFavourite)
        #expect(stored == model.draft)

        undo.undo()
        await model.finish()
        stored = try #require(await fixture.stored(id))
        #expect(stored.groupID == nil && stored.isFavourite && stored.host == "example.org")
    }

    @Test("The steps of a connection go when the editor is left, and those of others stay")
    func undoAfterwards() async throws {
        let undo = editorUndoManager()
        let first = try await fixture.saved(sftp(), undo: undo)
        let second = try await fixture.saved(sftp(), undo: undo)
        second.enter("Second", in: .name)
        first.enter("other.org", in: .host)
        first.enter("third.org", in: .host)
        undo.undo()
        first.type("Typed", in: .name)
        first.leave()
        #expect(!undo.canRedo)
        undo.undo()
        await first.finish()
        await second.finish()
        #expect(!undo.canUndo && second.draft.name != "Second")
        let stored = try #require(await fixture.stored(first.draft.id))
        #expect(stored.host == "other.org" && stored.name == "Typed")
    }

    @Test("A connection is complete when its values and its typed text are valid")
    func complete() async throws {
        let new = fixture.model(ConnectionSpec(protocol: .sftp, host: ""), isSaved: false)
        #expect(!new.isComplete)
        new.type("example.org", in: .host)
        #expect(new.isComplete && new.invalid.isEmpty)
        new.type("99999", in: .port)
        #expect(!new.isComplete)
        new.commit(.port)
        #expect(!new.isComplete)
        new.type("2222", in: .port)
        #expect(new.isComplete)
        await new.finish()
        #expect(new.isSaved && new.isComplete)
        new.type("", in: .name)
        #expect(!new.isComplete)
    }

    // MARK: - Host keys

    @Test("The host keys are those of the address, and Forget loads them again")
    func hostKeys() async throws {
        let model = try await fixture.saved(sftp(host: "Example.org"))
        let all = ["example.org", "[example.org]:2222", "other.org", "[example.org]:22"].map(host)
        try await fixture.refresh(model, hosts: all)
        #expect(model.hostKeys == [all[0]])
        model.enter("22", in: .port)
        #expect(model.hostKeys == [all[0]])
        model.enter("2222", in: .port)
        #expect(model.hostKeys == [all[1]])

        model.forget(all[1])
        try await fixture.base.engine.next(.forgetKnownHost(all[1])).reply(.done)
        try await fixture.base.engine.next(.listKnownHosts).reply(.knownHosts([all[0]]))
        try await until { model.hostKeys.isEmpty }

        model.enter("", in: .port)
        #expect(model.hostKeys == [all[0]])
        try await fixture.refresh(model, hosts: nil)
        #expect(model.hostKeys.isEmpty)
    }
}
