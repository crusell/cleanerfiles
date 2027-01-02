import VFS

/// The values of the options of S3 and WebDAV. Names of providers and servers are the same in every language.
extension ConnectionEditorTexts {
    static func name(_ provider: S3Options.Provider) -> String {
        switch provider {
        case .aws: "Amazon S3"
        case .cloudflareR2: "Cloudflare R2"
        case .backblazeB2: "Backblaze B2"
        case .wasabi: "Wasabi"
        case .generic: text("connections.editor.provider.generic")
        }
    }

    static func name(_ authentication: WebDAVOptions.Authentication) -> String {
        switch authentication {
        case .automatic: text("connections.editor.httpAuthentication.automatic")
        case .basic: "Basic"
        case .digest: "Digest"
        }
    }

    static func name(_ profile: WebDAVOptions.Profile) -> String {
        switch profile {
        case .automatic: text("connections.editor.profile.automatic")
        case .generic: text("connections.editor.profile.generic")
        case .apache: "Apache"
        case .nginx: "nginx"
        case .nextcloud: "Nextcloud"
        case .owncloud: "ownCloud"
        case .sabredav: "SabreDAV"
        }
    }
}
