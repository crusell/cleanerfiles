/// The options of protocols.md section 7.7. The defaults are those of the Amazon S3 preset. A missing key takes its
/// default when decoded.
public struct S3Options: Hashable, Codable, Sendable {
    public enum Provider: String, Codable, CaseIterable, Sendable {
        case aws, cloudflareR2, backblazeB2, wasabi, generic
    }

    public var provider = Provider.aws
    /// As entered; Amazon S3 derives it from the region (`effectiveEndpoint`).
    public var endpoint = ""
    public var region = "us-east-1"
    /// Empty lists all buckets.
    public var bucket = ""
    public var pathStyle = false
    /// Sends `x-amz-acl: private` on uploads.
    public var sendACLHeaders = false
    public var useSessionToken = false

    public init() {}

    /// Amazon's endpoint, with `<region>` in place of the region.
    public static let amazonEndpointTemplate = "https://s3.<region>.amazonaws.com"

    /// What the connection signs for and talks to. Empty for Amazon S3 without a region.
    public var effectiveEndpoint: String {
        guard provider == .aws else { return endpoint }
        return region.isEmpty ? "" : Self.amazonEndpointTemplate.replacing("<region>", with: region)
    }

    private enum CodingKeys: String, CodingKey {
        case provider = "s3.provider"
        case endpoint = "s3.endpoint"
        case region = "s3.region"
        case bucket = "s3.bucket"
        case pathStyle = "s3.pathStyle"
        case sendACLHeaders = "s3.sendACLHeaders"
        case useSessionToken = "s3.useSessionToken"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        provider = try container.decodeIfPresent(Provider.self, forKey: .provider) ?? provider
        endpoint = try container.decodeIfPresent(String.self, forKey: .endpoint) ?? endpoint
        region = try container.decodeIfPresent(String.self, forKey: .region) ?? region
        bucket = try container.decodeIfPresent(String.self, forKey: .bucket) ?? bucket
        pathStyle = try container.decodeIfPresent(Bool.self, forKey: .pathStyle) ?? pathStyle
        sendACLHeaders = try container.decodeIfPresent(Bool.self, forKey: .sendACLHeaders) ?? sendACLHeaders
        useSessionToken = try container.decodeIfPresent(Bool.self, forKey: .useSessionToken) ?? useSessionToken
    }
}

/// The options of protocols.md section 8.7. A missing key takes its default when decoded.
public struct WebDAVOptions: Hashable, Codable, Sendable {
    public enum Authentication: String, Codable, CaseIterable, Sendable {
        /// Basic, Digest or NTLM, as the server asks.
        case automatic
        case basic, digest
    }

    public enum Profile: String, Codable, CaseIterable, Sendable {
        case automatic, generic, apache, nginx, nextcloud, owncloud, sabredav
    }

    /// `https` or `http`, with the path of the root folder.
    public var url = ""
    public var authentication = Authentication.automatic
    public var profile = Profile.automatic

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case url = "webdav.url"
        case authentication = "webdav.authentication"
        case profile = "webdav.profile"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        url = try container.decodeIfPresent(String.self, forKey: .url) ?? url
        authentication =
            try container.decodeIfPresent(Authentication.self, forKey: .authentication) ?? authentication
        profile = try container.decodeIfPresent(Profile.self, forKey: .profile) ?? profile
    }
}
