import Foundation
import Testing

/// The debug bundle that `BUNDLE_CONFIG=debug scripts/bundle.sh` built (docs/testing.md section 12).
enum DebugBundle {
    static let isRequired = ProcessInfo.processInfo.environment["CFM_TEST_REQUIRE_BUNDLE"] == "1"

    /// The bundle named by `CFM_APP_BUNDLE` or else by `build/bundle.env`; nil if it is missing or a release bundle.
    static let url: URL? = {
        let key = "CFM_APP_BUNDLE"
        let path = ProcessInfo.processInfo.environment[key] ?? pathInBundleEnv(key: key)
        guard let bundle = path.map({ URL(filePath: $0) }) else { return nil }
        let probe = bundle.appending(path: "Contents/Helpers/EngineProbe")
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
}

@Suite(.enabled(if: DebugBundle.url != nil || DebugBundle.isRequired, "needs BUNDLE_CONFIG=debug scripts/bundle.sh"))
struct XPC_Engine_BundleLayout {
    private static let engine = "Contents/XPCServices/CleanerFilesEngine.xpc"

    @Test(arguments: [
        "\(engine)/Contents/MacOS/CleanerFilesEngine", "Contents/Helpers/cfm-askpass", "Contents/Helpers/EngineProbe",
    ])
    func executable(path: String) throws {
        let bundle = try #require(DebugBundle.url)
        #expect(FileManager.default.isExecutableFile(atPath: bundle.appending(path: path).path))
    }

    @Test(arguments: [
        ("Contents/Info.plist", "org.crusell.cleanerfiles"),
        ("\(engine)/Contents/Info.plist", "org.crusell.cleanerfiles.Engine"),
    ])
    func identifier(path: String, identifier: String) throws {
        let data = try Data(contentsOf: #require(DebugBundle.url).appending(path: path))
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        #expect(plist?["CFBundleIdentifier"] as? String == identifier)
    }
}
