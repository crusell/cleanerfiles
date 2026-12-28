#if os(macOS)
    import Foundation
    import Security
    import Testing

    /// The debug bundle that `BUNDLE_CONFIG=debug scripts/bundle.sh` built (docs/testing.md section 12).
    package enum DebugBundle {
        package static let isRequired = ProcessInfo.processInfo.environment["CFM_TEST_REQUIRE_BUNDLE"] == "1"

        /// The bundle named by `CFM_APP_BUNDLE` or else by `build/bundle.env`; nil if it is missing or a release bundle.
        package static let url: URL? = {
            let key = "CFM_APP_BUNDLE"
            let path = ProcessInfo.processInfo.environment[key] ?? pathInBundleEnv(key: key)
            guard let bundle = path.map({ URL(filePath: $0) }) else { return nil }
            let probe = bundle.appending(path: "Contents/MacOS/EngineProbe")
            return FileManager.default.fileExists(atPath: probe.path) ? bundle : nil
        }()

        private static func pathInBundleEnv(key: String) -> String? {
            let repository = URL(filePath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let file = repository.appending(path: "build/bundle.env")
            guard let line = try? String(contentsOf: file, encoding: .utf8).split(separator: "\n").first,
                line.hasPrefix("\(key)=")
            else { return nil }
            return String(line.dropFirst(key.count + 1))
        }

        /// From the signature itself. XPC refuses every ad hoc peer, so such a bundle is built without the peer check
        /// (docs/security.md section 13.1).
        package static let isSignedAdHoc: Bool = {
            var code: SecStaticCode?
            var information: CFDictionary?
            guard let url, SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
                SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
                    == errSecSuccess,
                let flags = (information as? [String: Any])?[kSecCodeInfoFlags as String] as? UInt32
            else { return false }
            return SecCodeSignatureFlags(rawValue: flags).contains(.adhoc)
        }()
    }

    extension Trait where Self == ConditionTrait {
        /// Skips without a debug bundle. With `CFM_TEST_REQUIRE_BUNDLE=1` the tests run and fail instead.
        package static var needsDebugBundle: Self {
            .enabled(
                if: DebugBundle.url != nil || DebugBundle.isRequired, "needs BUNDLE_CONFIG=debug scripts/bundle.sh")
        }
    }
#endif
