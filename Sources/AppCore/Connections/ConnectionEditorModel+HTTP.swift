import ConnectionStore
import VFS

/// The options of S3 and WebDAV (protocols.md sections 7.7 and 8.7).
extension ConnectionEditorModel {
    /// Fills in what the preset has (protocols.md section 7.2). The bucket and the session token stay.
    public func choose(_ provider: S3Options.Provider) {
        guard let s3 = draft.options.s3, s3.provider != provider else { return }
        var new = draft
        new.options = .s3(S3Preset.preset(for: provider).apply(to: s3))
        change(to: new)
    }

    public func set<Value>(_ option: WritableKeyPath<WebDAVOptions, Value>, to value: Value) {
        var new = draft
        new.options.changeWebDAV { $0[keyPath: option] = value }
        change(to: new)
    }
}

extension ConnectionSpec {
    /// A login cannot begin without these values, but the connection can be saved without them: a user for FTP that is
    /// not anonymous and for WebDAV, and for S3 the access key ID, a region and an endpoint.
    var lacksValue: Bool {
        let lacksUser = (user ?? "").isEmpty
        return switch options {
        case .ftp(let ftp): !ftp.anonymous && lacksUser
        case .webdav(let webdav): lacksUser || webdav.url.isEmpty
        case .s3(let s3): lacksUser || s3.region.isEmpty || s3.effectiveEndpoint.isEmpty
        case .sftp, .scp, .smb: false
        }
    }

    /// With the host of its URL, and no port of its own, for S3 and WebDAV: lists and searches show the host.
    var derivingHost: ConnectionSpec {
        guard `protocol`.isAddressedByURL else { return self }
        var copy = self
        copy.host = addressURL?.host() ?? ""
        copy.port = nil
        return copy
    }
}

extension S3Options {
    /// Also the endpoint, where the preset's template has the region and the endpoint still follows it: empty while
    /// the region is, so that it follows the next one.
    mutating func change(region new: String) {
        let preset = S3Preset.preset(for: provider)
        if provider != .aws, endpoint.isEmpty || endpoint == preset.endpoint(region: region) {
            endpoint = preset.endpoint(region: new) ?? ""
        }
        region = new
    }
}

extension ConnectionOptions {
    mutating func changeS3(_ body: (inout S3Options) -> Void) {
        guard var options = s3 else { return }
        body(&options)
        self = .s3(options)
    }

    mutating func changeWebDAV(_ body: (inout WebDAVOptions) -> Void) {
        guard var options = webdav else { return }
        body(&options)
        self = .webdav(options)
    }
}
