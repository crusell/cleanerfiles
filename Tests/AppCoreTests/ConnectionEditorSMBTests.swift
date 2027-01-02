import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

/// SMB, which macOS mounts (ui.md section 7, DS 10.2).
extension Unit_App_ConnectionEditor {
    nonisolated static let smbFields: [ConnectionEditorField] = [.share]

    @Test("SMB has a form with Share, and without what macOS decides or nothing uses")
    func smbForm() {
        #expect(ConnectionProtocol.allCases.filter { !$0.canBeTested } == [.smb], "A test would mount the share")
        #expect(
            Field.fields(of: ConnectionSpec(protocol: .smb, host: "h"))
                == [.name, .protocol, .group, .host, .port, .share, .user, .initialPath, .localFolder])
        #expect(Field.share.control == .text && Field.share.section == .server)
        for other in ConnectionProtocol.allCases where other != .smb {
            var spec = ConnectionSpec(protocol: other, host: "h")
            spec.options = .defaults(for: other)
            #expect(!Field.fields(of: spec).contains(.share), "\(other)")
        }
    }

    @Test("Share and User may be empty, and a share is one name")
    func smbShare() {
        let model = fixture.model(ConnectionSpec(protocol: .smb, host: "nas.local"), isSaved: false)
        #expect(model.text(of: .share).isEmpty && model.text(of: .user).isEmpty)
        #expect(model.isComplete && model.invalid.isEmpty)

        model.type("Public Files", in: .share)
        model.commit(.share)
        var smb = SMBOptions()
        smb.share = "Public Files"
        #expect(model.draft.options == .smb(smb))
        for wrong in ["a/b", "..", "."] {
            model.type(wrong, in: .share)
            model.commit(.share)
            #expect(model.invalid.contains(.share), "\(wrong)")
        }
        model.type("", in: .share)
        model.commit(.share)
        #expect(model.invalid.isEmpty && model.draft.options == .smb(SMBOptions()))
    }

    @Test("Changing Protocol to SMB and back keeps Server, Port and User")
    func smbAndBack() {
        var spec = ConnectionSpec(name: "NAS", protocol: .sftp, host: "nas.local")
        spec.user = "jo"
        let model = fixture.model(spec, isSaved: false)
        model.choose(.smb)
        #expect(model.draft.protocol == .smb && model.draft.options == .smb(SMBOptions()))
        #expect(model.draft.host == "nas.local" && model.draft.user == "jo")
        model.type("Public", in: .share)
        model.commit(.share)
        model.choose(.sftp)
        #expect(model.draft.protocol == .sftp && model.draft.host == "nas.local" && model.draft.user == "jo")
        #expect(model.draft.options.ssh != nil)
    }
}
