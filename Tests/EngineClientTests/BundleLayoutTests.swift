import Foundation
import Testing

@Suite(.enabled(if: DebugBundle.url != nil || DebugBundle.isRequired, "needs BUNDLE_CONFIG=debug scripts/bundle.sh"))
struct XPC_Engine_BundleLayout {
    private static let engine = "Contents/XPCServices/CleanerFilesEngine.xpc"

    @Test(arguments: [
        "\(engine)/Contents/MacOS/CleanerFilesEngine", "Contents/Helpers/cfm-askpass", "Contents/MacOS/EngineProbe",
    ])
    func executable(path: String) throws {
        let bundle = try #require(DebugBundle.url)
        #expect(FileManager.default.isExecutableFile(atPath: bundle.appending(path: path).path))
    }

    @Test(arguments: [
        ("", "org.crusell.cleanerfiles"),
        (engine, "org.crusell.cleanerfiles.Engine"),
    ])
    func identifier(path: String, identifier: String) throws {
        let url = try #require(DebugBundle.url).appending(path: path)
        #expect(Bundle(url: url)?.bundleIdentifier == identifier)
    }
}
