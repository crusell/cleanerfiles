import VFS

/// The provider presets of protocols.md section 7.2: what choosing one fills in.
public struct S3Preset: Sendable, Equatable {
    public let provider: S3Options.Provider
    /// With `<region>` or `<account id>` in place of what the user has to give; nil for Generic, whose endpoint is
    /// entered. Amazon's is derived from the region and read-only.
    public let endpointTemplate: String?
    /// Empty where it is required and has no default.
    public let region: String
    public let pathStyle: Bool
    public let sendACLHeaders: Bool

    public static func preset(for provider: S3Options.Provider) -> S3Preset {
        switch provider {
        case .aws:
            S3Preset(
                provider: provider, endpointTemplate: "https://s3.<region>.amazonaws.com", region: "us-east-1",
                pathStyle: false, sendACLHeaders: false)
        case .cloudflareR2:
            S3Preset(
                provider: provider, endpointTemplate: "https://<account id>.r2.cloudflarestorage.com",
                region: "auto", pathStyle: true, sendACLHeaders: false)
        case .backblazeB2:
            S3Preset(
                provider: provider, endpointTemplate: "https://s3.<region>.backblazeb2.com", region: "",
                pathStyle: true, sendACLHeaders: false)
        case .wasabi:
            S3Preset(
                provider: provider, endpointTemplate: "https://s3.<region>.wasabisys.com", region: "us-east-1",
                pathStyle: true, sendACLHeaders: false)
        case .generic:
            S3Preset(
                provider: provider, endpointTemplate: nil, region: "us-east-1", pathStyle: true,
                sendACLHeaders: false)
        }
    }

    /// The endpoint for this region, or nil while something in the template is unknown.
    public func endpoint(region: String) -> String? {
        guard let endpointTemplate, !region.isEmpty else { return nil }
        let endpoint = endpointTemplate.replacing("<region>", with: region)
        return endpoint.contains("<") ? nil : endpoint
    }

    /// `options` as this preset has them: provider, endpoint, region, addressing and ACL headers. The bucket and the
    /// session token stay.
    public func apply(to options: S3Options) -> S3Options {
        var options = options
        options.provider = provider
        options.region = region
        // Amazon's follows the region (`S3Options.effectiveEndpoint`).
        options.endpoint = provider == .aws ? "" : endpoint(region: region) ?? ""
        options.pathStyle = pathStyle
        options.sendACLHeaders = sendACLHeaders
        return options
    }
}
