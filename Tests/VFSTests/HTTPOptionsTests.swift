import Foundation
import TestSupport
import Testing
import VFS

/// The option records of S3 and WebDAV (protocols.md sections 7.7 and 8.7).
@Suite(.tags(.unit, .vfs))
struct Unit_VFS_HTTPOptions {
    /// Not the `Any` of `JSONSerialization`: on Linux its Booleans do not equal those of Swift.
    private enum Value: Decodable, Equatable {
        case flag(Bool)
        case text(String)

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let flag = try? container.decode(Bool.self) {
                self = .flag(flag)
            } else {
                self = .text(try container.decode(String.self))
            }
        }
    }

    private func keys(_ value: some Encodable) throws -> [String: Value] {
        try JSONDecoder().decode([String: Value].self, from: JSONEncoder().encode(value))
    }

    private func decode(_ json: String) throws -> ConnectionSpec {
        try JSONDecoder().decode(ConnectionSpec.self, from: Data(json.utf8))
    }

    @Test("The S3 options have the names of section 7.7, and the defaults of the Amazon S3 preset")
    func s3Defaults() throws {
        #expect(
            try keys(S3Options()) == [
                "s3.provider": .text("aws"), "s3.endpoint": .text(""), "s3.region": .text("us-east-1"),
                "s3.bucket": .text(""), "s3.pathStyle": .flag(false), "s3.sendACLHeaders": .flag(false),
                "s3.useSessionToken": .flag(false),
            ])
        #expect(
            S3Options.Provider.allCases.map(\.rawValue) == ["aws", "cloudflareR2", "backblazeB2", "wasabi", "generic"])
        #expect(ConnectionSpec(protocol: .s3, host: "").options == .s3(S3Options()))
    }

    @Test("The WebDAV options have the names and defaults of section 8.7")
    func webDAVDefaults() throws {
        #expect(
            try keys(WebDAVOptions()) == [
                "webdav.url": .text(""), "webdav.authentication": .text("automatic"),
                "webdav.profile": .text("automatic"),
            ])
        #expect(WebDAVOptions.Authentication.allCases.map(\.rawValue) == ["automatic", "basic", "digest"])
        #expect(
            WebDAVOptions.Profile.allCases.map(\.rawValue) == [
                "automatic", "generic", "apache", "nginx", "nextcloud", "owncloud", "sabredav",
            ])
        #expect(ConnectionSpec(protocol: .webdav, host: "").options == .webdav(WebDAVOptions()))
    }

    @Test("Every option survives coding")
    func roundTrip() throws {
        var s3 = S3Options()
        s3.provider = .generic
        s3.endpoint = "http://127.0.0.1:9001"
        s3.region = "garage"
        s3.bucket = "test"
        s3.pathStyle = true
        s3.sendACLHeaders = true
        s3.useSessionToken = true
        var spec = ConnectionSpec(protocol: .s3, host: "127.0.0.1")
        spec.options = .s3(s3)
        #expect(try JSONDecoder().decode(ConnectionSpec.self, from: JSONEncoder().encode(spec)) == spec)

        var webDAV = WebDAVOptions()
        webDAV.url = "https://dav.example.com/remote.php/dav/files/me"
        webDAV.authentication = .digest
        webDAV.profile = .nextcloud
        spec = ConnectionSpec(protocol: .webdav, host: "dav.example.com")
        spec.options = .webdav(webDAV)
        #expect(try JSONDecoder().decode(ConnectionSpec.self, from: JSONEncoder().encode(spec)) == spec)
    }

    /// Records saved before the options existed have none.
    @Test("A record without options, or with some, takes the defaults for the rest")
    func missingOptions() throws {
        let id = ConnectionID()
        let bare = #"{"id":"\#(id.uuidString)","name":"n","protocol":"s3","host":"h"}"#
        #expect(try decode(bare).options == .s3(S3Options()))
        let partial =
            #"{"id":"\#(id.uuidString)","name":"n","protocol":"webdav","host":"h","options":{"webdav.url":"https://h/d"}}"#
        var webDAV = WebDAVOptions()
        webDAV.url = "https://h/d"
        #expect(try decode(partial).options == .webdav(webDAV))
    }

    @Test("Amazon S3 derives its endpoint from the region; the others use the one entered")
    func effectiveEndpoint() {
        var s3 = S3Options()
        s3.region = "eu-north-1"
        s3.endpoint = "https://ignored.example.com"
        #expect(s3.effectiveEndpoint == "https://s3.eu-north-1.amazonaws.com")
        s3.provider = .wasabi
        #expect(s3.effectiveEndpoint == "https://ignored.example.com")
    }

    @Test("A connection to an http:// URL is unencrypted and sends its secret unencrypted")
    func plainHTTP() {
        var s3 = S3Options()
        s3.provider = .generic
        s3.endpoint = "http://127.0.0.1:9001"
        var spec = ConnectionSpec(protocol: .s3, host: "127.0.0.1")
        spec.options = .s3(s3)
        #expect(spec.isUnencrypted && spec.sendsPasswordUnencrypted)
        #expect(spec.addressURL == URL(string: "http://127.0.0.1:9001"))
        s3.endpoint = "HTTPS://127.0.0.1:9001"
        spec.options = .s3(s3)
        #expect(!spec.isUnencrypted && !spec.sendsPasswordUnencrypted)

        var webDAV = WebDAVOptions()
        webDAV.url = "http://dav.example.com/files"
        spec = ConnectionSpec(protocol: .webdav, host: "dav.example.com")
        spec.options = .webdav(webDAV)
        #expect(spec.isUnencrypted && spec.sendsPasswordUnencrypted)
        webDAV.url = "https://dav.example.com/files"
        spec.options = .webdav(webDAV)
        #expect(!spec.isUnencrypted)
        #expect(ConnectionSpec(protocol: .sftp, host: "h").addressURL == nil)
        #expect(spec.endpoint == ("dav.example.com", 443))
        webDAV.url = "http://[::1]:8080/files"
        spec.options = .webdav(webDAV)
        #expect(spec.endpoint == ("::1", 8080))
        // As the host goes over the network, not percent-encoded.
        webDAV.url = "https://räksmörgås.example/dav"
        spec.options = .webdav(webDAV)
        #expect(spec.endpoint == ("xn--rksmrgs-5wao1o.example", 443))
        #expect(spec.addressHost == "xn--rksmrgs-5wao1o.example")
        var sftp = ConnectionSpec(protocol: .sftp, host: "h")
        sftp.port = 2222
        #expect(sftp.endpoint == ("h", 2222))
    }

    @Test("The endpoint, region, bucket and URL are checked")
    func validation() {
        func invalid(_ change: (inout S3Options) -> Void) -> [ConnectionField] {
            var s3 = S3Options()
            change(&s3)
            var spec = ConnectionSpec(name: "n", protocol: .s3, host: "")
            spec.options = .s3(s3)
            return spec.invalidFields()
        }
        #expect(invalid { _ in } == [])
        #expect(invalid { $0.provider = .generic } == [], "Not entered yet, which the editor asks for")
        #expect(
            invalid {
                $0.provider = .generic
                $0.endpoint = "http://127.0.0.1:9001"
            } == [])
        for endpoint in ["ftp://h", "https://", "https://h/path", "https://h?x=1", "https://u@h", "h:9000"] {
            #expect(
                invalid {
                    $0.provider = .generic
                    $0.endpoint = endpoint
                } == [.endpoint], "\(endpoint)")
        }
        #expect(invalid { $0.region = "" } == [], "Not entered yet")
        #expect(
            invalid {
                $0.provider = .backblazeB2
                $0.region = ""
            } == [], "Not entered yet")
        #expect(invalid { $0.region = "EU North" } == [.endpoint, .region])
        #expect(invalid { $0.bucket = "a/b" } == [.bucket])
        #expect(invalid { $0.bucket = "my.bucket-1" } == [])

        func invalidURL(_ url: String) -> [ConnectionField] {
            var webDAV = WebDAVOptions()
            webDAV.url = url
            var spec = ConnectionSpec(name: "n", protocol: .webdav, host: "")
            spec.options = .webdav(webDAV)
            return spec.invalidFields()
        }
        #expect(invalidURL("https://dav.example.com/remote.php/dav") == [])
        #expect(invalidURL("http://127.0.0.1:8080/") == [])
        #expect(invalidURL("") == [], "Not entered yet")
        for url in ["dav://h", "https://", "https://h/x?y", "https://h/#f", "https://u:p@h/"] {
            #expect(invalidURL(url) == [.url], "\(url)")
        }
    }
}
