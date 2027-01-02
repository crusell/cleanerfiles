import AppKit
import XCTest

private struct AppIsRunning: Error, CustomStringConvertible {
    let description = "CleanerFiles is running. Quit it first."
}

/// Drives the app that `BUNDLE_CONFIG=debug scripts/bundle.sh` has made, and no other copy on this Mac (testing.md
/// section 13).
@MainActor
final class SmokeTests: XCTestCase {
    private var bundle: URL!
    private var app: XCUIApplication!
    /// The folders of the two panes. With them as launch arguments the app neither restores nor stores windows.
    private var folders: URL!

    override func setUp() async throws {
        continueAfterFailure = false
        bundle = try Self.builtApp()
        // A launch would end the copy that somebody works in.
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "org.crusell.cleanerfiles")
        guard running.isEmpty else { throw AppIsRunning() }

        folders = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let (left, right) = (folders.appending(path: "left"), folders.appending(path: "right"))
        for folder in [left, right] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        app = XCUIApplication(url: bundle)
        app.launchArguments = [
            "-leftFolder", left.path(percentEncoded: false), "-rightFolder", right.path(percentEncoded: false),
        ]
    }

    override func tearDown() async throws {
        app?.terminate()
        if let folders { try FileManager.default.removeItem(at: folders) }
    }

    /// From `build/bundle.env`, which the script writes last.
    private static func builtApp() throws -> URL {
        let root = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../..").standardized
        let file = root.appending(path: "build/bundle.env")
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        let prefix = "CFM_APP_BUNDLE="
        let line = try XCTUnwrap(lines.first { $0.hasPrefix(prefix) }, "No bundle in \(file.path())")
        return URL(filePath: String(line.dropFirst(prefix.count)), directoryHint: .isDirectory)
    }

    /// The ten tests of roadmap task M8-T09 take its place.
    func testTheMainWindowOpens() {
        app.launch()
        XCTAssert(app.windows.firstMatch.waitForExistence(timeout: 5))
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "org.crusell.cleanerfiles")
        XCTAssertEqual(running.map { $0.bundleURL?.resolvingSymlinksInPath() }, [bundle.resolvingSymlinksInPath()])
    }
}
