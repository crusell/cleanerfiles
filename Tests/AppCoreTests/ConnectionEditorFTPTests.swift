import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

private let ftpProtocols: [ConnectionProtocol] = [.ftp, .ftpsExplicit, .ftpsImplicit]

private func ftp(_ protocol: ConnectionProtocol = .ftp, anonymous: Bool = false, user: String? = "demo")
    -> ConnectionSpec
{
    var spec = ConnectionSpec(name: "Example", protocol: `protocol`, host: "example.org")
    spec.user = user
    var options = FTPOptions()
    options.anonymous = anonymous
    spec.options = .ftp(options)
    return spec
}

/// FTP and FTPS (protocols.md section 6.9).
extension Unit_App_ConnectionEditor {
    nonisolated static let ftpFields: [ConnectionEditorField] = [
        .anonymous, .mode, .encoding, .serverTimeZone, .listCommand, .keepAliveDuringTransfers,
    ]

    @Test("FTP and both FTPS have a form, with their fields in order", arguments: ftpProtocols)
    func ftpForm(_ protocol: ConnectionProtocol) {
        #expect(`protocol`.hasForm && ConnectionProtocol.withForm.contains(`protocol`))
        let head: [Field] = [.name, .protocol, .group, .host, .port]
        let folders: [Field] = [.initialPath, .localFolder, .reconnectAutomatically, .maxTransferSessions]
        let options: [Field] = [.mode, .encoding, .serverTimeZone, .listCommand, .keepAliveDuringTransfers]
        #expect(Field.fields(of: ftp(`protocol`)) == head + [.user, .anonymous, .password] + folders + options)
        #expect(Field.fields(of: ftp(`protocol`, anonymous: true)) == head + [.anonymous] + folders + options)
    }

    @Test("Each FTP option has its control, section and default")
    func ftpDefaults() {
        let model = fixture.model(ftp(), isSaved: false)
        let expected: [(Field, Field.Control, Field.Section)] = [
            (.anonymous, .toggle, .authentication), (.mode, .popUp, .options), (.encoding, .popUp, .options),
            (.serverTimeZone, .text, .options), (.listCommand, .popUp, .options),
            (.keepAliveDuringTransfers, .toggle, .options),
        ]
        #expect(expected.map(\.0) == Self.ftpFields)
        for (field, control, section) in expected {
            #expect(field.control == control && field.section == section, "\(field)")
        }
        let options = model.draft.options.ftp
        #expect(options?.anonymous == false && !model.isOn(.anonymous))
        #expect(options?.mode == .passive && options?.encoding == .utf8 && options?.listCommand == .automatic)
        #expect(model.text(of: .serverTimeZone) == "UTC")
        #expect(options?.keepAliveDuringTransfers == true && model.isOn(.keepAliveDuringTransfers))
    }

    @Test("Each FTP option is stored, and undo takes it back", arguments: Unit_App_ConnectionEditor.ftpFields)
    func ftpOption(_ field: ConnectionEditorField) async throws {
        let undo = editorUndoManager()
        let model = try await fixture.saved(ftp(.ftpsExplicit), undo: undo)
        let original = model.draft
        var expected = FTPOptions()
        switch field {
        case .anonymous:
            model.step { model.set(field, to: true) }
            expected.anonymous = true
        case .mode:
            model.step { model.choose(FTPOptions.Mode.active) }
            expected.mode = .active
        case .encoding:
            model.step { model.choose(FTPOptions.Encoding.shiftJIS) }
            expected.encoding = .shiftJIS
        case .serverTimeZone:
            model.enter("Europe/Stockholm", in: field)
            expected.serverTimeZone = "Europe/Stockholm"
        case .listCommand:
            model.step { model.choose(FTPOptions.ListCommand.list) }
            expected.listCommand = .list
        case .keepAliveDuringTransfers:
            model.step { model.set(field, to: false) }
            expected.keepAliveDuringTransfers = false
        default: Issue.record("Not an FTP option")
        }
        await model.finish()
        #expect(model.draft.options == .ftp(expected))
        #expect(await fixture.stored(original.id) == model.draft)
        undo.undo()
        await model.finish()
        #expect(model.draft == original)
        #expect(await fixture.stored(original.id) == original)
    }

    @Test("An unknown time zone stays in the field and is not saved", arguments: ["Mars/Olympus", ""])
    func unknownTimeZone(_ text: String) async throws {
        let model = try await fixture.saved(ftp())
        let before = model.draft
        model.enter(text, in: .serverTimeZone)
        await model.finish()
        #expect(model.invalid == [.serverTimeZone] && model.text(of: .serverTimeZone) == text)
        #expect(model.draft == before && !model.isComplete)
        #expect(await fixture.stored(before.id) == before)
        model.enter("UTC", in: .serverTimeZone)
        #expect(model.invalid.isEmpty && model.isComplete)
    }

    @Test("Anonymous hides User and Password and keeps their values")
    func anonymousKeepsValues() async throws {
        let model = try await fixture.saved(ftp())
        try await fixture.base.keep("kept", for: model.draft)
        try await fixture.refresh(model)
        model.set(.anonymous, to: true)
        await model.finish()
        #expect(!model.fields.contains(.user) && !model.fields.contains(.password))
        #expect(model.draft.user == "demo" && model.secretState(of: .password) == .none)
        model.set(.anonymous, to: false)
        await model.finish()
        #expect(model.text(of: .user) == "demo" && model.secretState(of: .password) == .stored)
        #expect(fixture.base.stored == ["kept"])
    }

    @Test("A stored password follows a changed host also while Anonymous is on")
    func anonymousRebind() async throws {
        let model = try await fixture.saved(ftp())
        try await fixture.base.keep("kept", for: model.draft)
        model.set(.anonymous, to: true)
        model.enter("other.org", in: .host)
        model.set(.anonymous, to: false)
        await model.finish()
        #expect(try await fixture.lookup(model.draft) == "kept" && model.secretState(of: .password) == .stored)
    }

    @Test("The FTP record is kept between FTP and FTPS, and dropped for SFTP")
    func ftpProtocolChange() async throws {
        var spec = ftp()
        spec.port = 2121
        var options = FTPOptions()
        options.mode = .active
        options.encoding = .cp437
        options.serverTimeZone = "Europe/London"
        options.listCommand = .listAll
        options.keepAliveDuringTransfers = false
        spec.options = .ftp(options)
        let model = try await fixture.saved(spec)
        for `protocol` in [ConnectionProtocol.ftpsExplicit, .ftpsImplicit, .ftp] {
            model.choose(`protocol`)
            #expect(model.draft.options == .ftp(options) && model.draft.port == 2121, "\(`protocol`)")
        }
        model.choose(ConnectionProtocol.sftp)
        #expect(model.draft.options == .sftp(SFTPOptions()))
        model.choose(ConnectionProtocol.ftp)
        #expect(model.draft.options == .ftp(FTPOptions()))
    }

    @Test(
        "Without a user FTP is complete only when anonymous, so it cannot be tested or connected",
        arguments: ftpProtocols)
    func withoutUser(_ protocol: ConnectionProtocol) async throws {
        let model = try await fixture.saved(ftp(`protocol`, user: nil))
        #expect(!model.isComplete && model.invalid.isEmpty)
        model.type("demo", in: .user)
        #expect(model.isComplete)
        model.type("", in: .user)
        #expect(!model.isComplete)
        model.set(.anonymous, to: true)
        #expect(model.isComplete)
        await model.finish()
    }

    @Test("Test Connection starts for FTP and both FTPS", arguments: ftpProtocols)
    func ftpTested(_ protocol: ConnectionProtocol) async throws {
        let fixture = try await ConnectionsFixture()
        _ = try await fixture.select(try await fixture.save(ftp(`protocol`, user: nil)).id)
        fixture.model.startTest()
        #expect(fixture.model.test.state == .idle)
        _ = try await fixture.select(try await fixture.save(ftp(`protocol`)).id)
        fixture.model.startTest()
        #expect(fixture.model.test.state == .testing)
        fixture.model.test.cancel()
    }

    @Test("Implicit FTPS is at port 990, with it written or not, and explicit FTPS stays at 21")
    func ftpsPorts() {
        #expect(ConnectionProtocol.ftpsImplicit.defaultPort == 990)
        #expect(ConnectionProtocol.ftpsExplicit.defaultPort == 21 && ConnectionProtocol.ftp.defaultPort == 21)
        for port in [nil, 990] as [UInt16?] {
            var spec = ftp(.ftpsImplicit)
            spec.port = port
            let model = fixture.model(spec, isSaved: true)
            #expect(model.isComplete && (model.draft.port ?? model.draft.protocol.defaultPort) == 990)
        }
    }
}
