import ConnectionStore
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

private func bucket(_ provider: S3Options.Provider = .generic, endpoint: String = "http://127.0.0.1:9001")
    -> ConnectionSpec
{
    var spec = ConnectionSpec(name: "Garage", protocol: .s3, host: "")
    spec.user = "GKEXAMPLEKEYID"
    var s3 = S3Preset.preset(for: provider).apply(to: S3Options())
    if provider == .generic { s3.endpoint = endpoint }
    spec.options = .s3(s3)
    // As the editor saves it.
    return spec.derivingHost
}

private func dav(_ url: String = "https://dav.example.com/files") -> ConnectionSpec {
    var spec = ConnectionSpec(name: "Files", protocol: .webdav, host: "")
    spec.user = "demo"
    var options = WebDAVOptions()
    options.url = url
    spec.options = .webdav(options)
    return spec.derivingHost
}

/// S3 and WebDAV (protocols.md sections 7.2, 7.7 and 8.7).
extension Unit_App_ConnectionEditor {
    nonisolated static let httpFields: [ConnectionEditorField] = [
        .provider, .url, .endpoint, .region, .httpAuthentication, .bucket, .pathStyle, .sendACLHeaders,
        .useSessionToken, .profile,
    ]

    @Test("S3 and WebDAV have a form, with their fields in order and a URL in place of host and port")
    func httpForms() {
        for proto in [ConnectionProtocol.s3, .webdav] {
            #expect(proto.hasForm && ConnectionProtocol.withForm.contains(proto))
        }
        #expect(!ConnectionProtocol.smb.hasForm)
        let head: [Field] = [.name, .protocol, .group]
        let folders: [Field] = [.initialPath, .localFolder, .reconnectAutomatically, .maxTransferSessions]
        #expect(
            Field.fields(of: bucket())
                == head + [.provider, .endpoint, .region, .user, .password, .bucket] + folders
                + [.pathStyle, .sendACLHeaders, .useSessionToken])
        #expect(
            Field.fields(of: dav())
                == head + [.url, .user, .httpAuthentication, .password] + folders + [.profile])
    }

    @Test("Each option of S3 and WebDAV has its control, section and default")
    func httpDefaults() {
        let expected: [(Field, Field.Control, Field.Section)] = [
            (.provider, .popUp, .server), (.url, .text, .server), (.endpoint, .text, .server),
            (.region, .text, .server), (.httpAuthentication, .popUp, .authentication), (.bucket, .text, .folders),
            (.pathStyle, .toggle, .options), (.sendACLHeaders, .toggle, .options),
            (.useSessionToken, .toggle, .options), (.profile, .popUp, .options),
        ]
        #expect(expected.map(\.0) == Self.httpFields)
        for (field, control, section) in expected {
            #expect(field.control == control && field.section == section, "\(field)")
        }
        let s3 = fixture.model(ConnectionSpec(protocol: .s3, host: ""), isSaved: false)
        #expect(s3.draft.options.s3?.provider == .aws)
        #expect(s3.text(of: .region) == "us-east-1" && s3.text(of: .bucket) == "")
        #expect(s3.text(of: .endpoint) == "https://s3.us-east-1.amazonaws.com")
        #expect(!s3.isOn(.pathStyle) && !s3.isOn(.sendACLHeaders) && !s3.isOn(.useSessionToken))
        let webDAV = fixture.model(ConnectionSpec(protocol: .webdav, host: ""), isSaved: false)
        #expect(webDAV.text(of: .url) == "")
        #expect(webDAV.draft.options.webdav?.authentication == .automatic)
        #expect(webDAV.draft.options.webdav?.profile == .automatic)
    }

    @Test(
        "A preset fills in endpoint, region, addressing and ACL headers as protocols.md section 7.2 says",
        arguments: S3Options.Provider.allCases)
    func presets(_ provider: S3Options.Provider) async throws {
        var start = bucket(provider == .generic ? .wasabi : .generic)
        start.options.changeS3 {
            $0.bucket = "kept"
            $0.useSessionToken = true
            $0.sendACLHeaders = true
        }
        let model = try await fixture.saved(start)
        model.choose(provider)
        await model.finish()
        let s3 = try #require(model.draft.options.s3)
        let expected: (endpoint: String, region: String, pathStyle: Bool) =
            switch provider {
            case .aws: ("https://s3.us-east-1.amazonaws.com", "us-east-1", false)
            case .cloudflareR2: ("", "auto", true)
            case .backblazeB2: ("", "", true)
            case .wasabi: ("https://s3.us-east-1.wasabisys.com", "us-east-1", true)
            case .generic: ("", "us-east-1", true)
            }
        #expect(s3.provider == provider)
        #expect(model.text(of: .endpoint) == expected.endpoint && s3.region == expected.region)
        #expect(s3.pathStyle == expected.pathStyle && !s3.sendACLHeaders)
        #expect(s3.bucket == "kept" && s3.useSessionToken)
        #expect(Field.endpoint.isReadOnly(in: model.draft) == (provider == .aws))
        #expect(await fixture.stored(start.id) == model.draft)
        let template = S3Preset.preset(for: provider).endpointTemplate
        switch provider {
        case .aws: #expect(template == "https://s3.<region>.amazonaws.com")
        case .cloudflareR2: #expect(template == "https://<account id>.r2.cloudflarestorage.com")
        case .backblazeB2: #expect(template == "https://s3.<region>.backblazeb2.com")
        case .wasabi: #expect(template == "https://s3.<region>.wasabisys.com")
        case .generic: #expect(template == nil)
        }
    }

    @Test("A region fills in the endpoint that follows it, and Amazon's endpoint cannot be typed")
    func regionAndEndpoint() async throws {
        let model = try await fixture.saved(bucket(.backblazeB2))
        #expect(!model.isComplete, "B2 has no region until one is given")
        model.enter("eu-central-003", in: .region)
        #expect(model.text(of: .endpoint) == "https://s3.eu-central-003.backblazeb2.com" && model.isComplete)
        model.enter("us-west-004", in: .region)
        #expect(model.text(of: .endpoint) == "https://s3.us-west-004.backblazeb2.com")
        model.enter("", in: .region)
        #expect(model.text(of: .endpoint) == "", "An endpoint that follows the region goes with it")
        model.enter("eu-central-003", in: .region)
        #expect(model.text(of: .endpoint) == "https://s3.eu-central-003.backblazeb2.com")
        model.enter("https://b2.example.com", in: .endpoint)
        model.enter("eu-central-003", in: .region)
        #expect(model.text(of: .endpoint) == "https://b2.example.com", "An endpoint of its own stays")

        model.choose(.aws)
        model.type("https://elsewhere.example.com", in: .endpoint)
        model.commit(.endpoint)
        model.enter("eu-north-1", in: .region)
        #expect(model.text(of: .endpoint) == "https://s3.eu-north-1.amazonaws.com")
        await model.finish()
        #expect(await fixture.stored(model.draft.id)?.options.s3?.endpoint == "")
    }

    @Test(
        "Each option of S3 and WebDAV is stored, and undo takes it back",
        arguments: [
            Field.bucket, .pathStyle, .sendACLHeaders, .useSessionToken, .httpAuthentication, .profile, .url, .endpoint,
        ])
    func httpOption(_ field: ConnectionEditorField) async throws {
        let undo = editorUndoManager()
        let isWebDAV = [Field.httpAuthentication, .profile, .url].contains(field)
        let model = try await fixture.saved(isWebDAV ? dav() : bucket(), undo: undo)
        let original = model.draft
        var expected = original.options
        switch field {
        case .bucket:
            model.enter("photos", in: field)
            expected.changeS3 { $0.bucket = "photos" }
        case .pathStyle, .sendACLHeaders, .useSessionToken:
            let isOn = model.isOn(field)
            model.step { model.set(field, to: !isOn) }
            expected.changeS3 {
                switch field {
                case .pathStyle: $0.pathStyle = !isOn
                case .sendACLHeaders: $0.sendACLHeaders = !isOn
                default: $0.useSessionToken = !isOn
                }
            }
        case .httpAuthentication:
            model.step { model.set(\.authentication, to: .digest) }
            expected.changeWebDAV { $0.authentication = .digest }
        case .profile:
            model.step { model.set(\.profile, to: .nextcloud) }
            expected.changeWebDAV { $0.profile = .nextcloud }
        case .url:
            model.enter("https://cloud.example.com/remote.php/dav/files/demo", in: field)
            expected.changeWebDAV { $0.url = "https://cloud.example.com/remote.php/dav/files/demo" }
        case .endpoint:
            model.enter("https://minio.example.com:9000", in: field)
            expected.changeS3 { $0.endpoint = "https://minio.example.com:9000" }
        default: Issue.record("Not an option of S3 or WebDAV")
        }
        await model.finish()
        #expect(model.draft.options == expected)
        #expect(await fixture.stored(original.id) == model.draft)
        undo.undo()
        await model.finish()
        #expect(model.draft == original)
        #expect(await fixture.stored(original.id) == original)
    }

    @Test("The host follows the URL, so that lists show it, and no port is kept")
    func derivedHost() async throws {
        var spec = dav()
        (spec.host, spec.port) = ("old.example.com", 8443)
        let model = try await fixture.saved(spec)
        model.enter("https://dav.example.com/other", in: .url)
        #expect(model.draft.host == "dav.example.com" && model.draft.port == nil)
        model.enter("http://[::1]:8080/dav", in: .url)
        #expect(model.draft.host == "::1" && model.draft.port == nil && model.draft.isUnencrypted)
        model.enter("https://räksmörgås.example/dav", in: .url)
        #expect(model.draft.host == "xn--rksmrgs-5wao1o.example", "The host as it goes over the network")
        #expect(model.draft.options.webdav?.url == "https://räksmörgås.example/dav" && model.invalid.isEmpty)
        let new = fixture.model(ConnectionSpec(protocol: .webdav, host: ""), isSaved: false)
        new.enter("https://cloud.example.com/dav", in: .url)
        #expect(new.draft.name == "cloud.example.com" && new.draft.host == "cloud.example.com")
    }

    @Test("A URL that is not https or http stays in the field and is not saved", arguments: ["dav://h/", "https://"])
    func invalidURL(_ text: String) async throws {
        let model = try await fixture.saved(dav())
        let before = model.draft
        model.enter(text, in: .url)
        await model.finish()
        #expect(model.invalid == [.url] && model.text(of: .url) == text && model.draft == before)
        #expect(!model.isComplete)
    }

    @Test("S3 needs an access key ID, a region and an endpoint, and WebDAV a URL and a user, to be tested")
    func httpComplete() async throws {
        var s3 = bucket()
        s3.user = nil
        #expect(!fixture.model(s3, isSaved: true).isComplete)
        #expect(fixture.model(bucket(), isSaved: true).isComplete)
        #expect(!fixture.model(bucket(endpoint: ""), isSaved: true).isComplete)
        var webDAV = dav()
        webDAV.user = nil
        #expect(!fixture.model(webDAV, isSaved: true).isComplete)
        #expect(!fixture.model(dav(""), isSaved: true).isComplete)
        #expect(fixture.model(dav(), isSaved: true).isComplete)
    }

    @Test("The access key ID is no user of another protocol, and the secret key is bound to the endpoint")
    func accessKeyID() async throws {
        let model = try await fixture.saved(sftp(.password))
        model.choose(ConnectionProtocol.s3)
        #expect(model.draft.user == nil && model.draft.options == .s3(S3Options()))
        model.enter("GKEXAMPLEKEYID", in: .user)
        model.choose(.generic)
        model.enter("http://127.0.0.1:9001", in: .endpoint)
        await model.finish()
        model.replaceSecret(fixture.secret("garage-secret"), for: .password)
        await model.finish()
        #expect(try await fixture.lookup(model.draft) == "garage-secret")
        // A new endpoint takes the secret with it.
        model.enter("http://127.0.0.1:9002", in: .endpoint)
        await model.finish()
        #expect(try await fixture.lookup(model.draft) == "garage-secret")
        model.choose(ConnectionProtocol.webdav)
        #expect(model.draft.user == nil)
    }
}
