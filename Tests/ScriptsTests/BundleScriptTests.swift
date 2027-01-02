import Foundation
import Testing

@Suite(.serialized)
struct Unit_Security_BundleScript {
    private static let script = repository.appending(path: "scripts/bundle.sh")
    private static let app = "Contents/MacOS/CleanerFiles"
    private static let probe = "Contents/MacOS/EngineProbe"
    private static let askpass = "Contents/Helpers/cfm-askpass"
    private static let engine = "Contents/XPCServices/CleanerFilesEngine.xpc/Contents/MacOS/CleanerFilesEngine"
    /// Not the usual one, because `swift test` has locked that.
    private static let scratch = repository.appending(path: ".build/bundle-script").path

    @Test(arguments: ["somewhere", "somewhere/", ".app"])
    func refusesToReplaceAPathThatIsNoApp(path: String) throws {
        let result = try run(Self.script, environment: ["BUNDLE_APP": path])
        #expect(result.status == 2)
        #expect(result.output.contains("BUNDLE_APP"))
    }

    /// Before anything is built. An ad hoc signature with the entitlement would keep the app from starting.
    @Test(arguments: [("-", "/dev/null", "needs a real identity"), ("No Such Identity", "/nowhere", "is not a file")])
    func refusesAProfileItCannotUse(identity: String, profile: String, message: String) throws {
        let result = try run(
            Self.script, environment: ["CODESIGN_IDENTITY": identity, "PROVISIONING_PROFILE": profile])
        #expect(result.status == 2)
        #expect(result.output.contains(message), "\(result.output)")
    }

    /// The script unsets the flag itself, so here a stand-in for `swift` gives it executables that have it anyway.
    @Test func refusesExecutablesBuiltWithTheFlag() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cfm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let compiler = directory.appending(path: "swift")
        try Data("#!/bin/sh\ndirname \"$0\"\n".utf8).write(to: compiler)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: compiler.path)
        for product in ["CleanerFiles", "CleanerFilesEngine", "cfm-askpass", "EngineProbe"] {
            let marker = product == "CleanerFilesEngine" ? "CFM_ADHOC_PEERS" : ""
            try Data(marker.utf8).write(to: directory.appending(path: product))
        }
        let app = directory.appending(path: "build/Test.app")
        let bundleEnv = directory.appending(path: "build/bundle.env")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try Data("CFM_APP_BUNDLE=\(app.path)\n".utf8).write(to: bundleEnv)

        let result = try run(
            Self.script,
            environment: [
                "PATH": "\(directory.path):/usr/bin:/bin", "BUNDLE_APP": app.path, "BUNDLE_CONFIG": "debug",
                "CODESIGN_IDENTITY": "No Such Identity",
            ])
        #expect(result.status == 1)
        #expect(result.output.contains("Built with CFM_ADHOC_PEERS"), "\(result.output)")
        #expect(result.output.contains(Self.engine))
        #expect(!FileManager.default.fileExists(atPath: app.path), "Nothing may use the refused bundle")
        #expect(!FileManager.default.fileExists(atPath: bundleEnv.path))
    }

    /// The compiler has the last word if the flag ever reaches a release build.
    @Test(arguments: ["EngineClient", "EngineService"])
    func theFlagIsAnErrorWithoutDebug(module: String) throws {
        let file = repository.appending(path: "Sources/\(module)/PeerRequirement.swift").path
        let error = "error: CFM_ADHOC_PEERS drops the XPC peer requirement"
        // Without the modules the file imports, so both runs fail; only the message counts.
        let arguments = ["swiftc", "-typecheck", "-D", "CFM_ADHOC_PEERS", file]
        let release = try run(URL(filePath: "/usr/bin/xcrun"), arguments)
        #expect(release.output.contains(error), "\(release.output)")
        let debug = try run(URL(filePath: "/usr/bin/xcrun"), arguments + ["-D", "DEBUG"])
        #expect(!debug.output.contains(error), "\(debug.output)")
    }

    // A stray CFM_ADHOC_PEERS in the environment must have no effect on the first three.

    @Test(.buildsABundle) func releaseBundleChecksItsPeers() throws {
        let result = try bundle(["BUNDLE_CONFIG": "release", "CODESIGN_IDENTITY": "-", "CFM_ADHOC_PEERS": "1"])
        #expect(result.status == 0, "\(result.output)")
        #expect(result.dropsPeerCheck == [Self.app: false, Self.engine: false, Self.askpass: false])
        #expect(
            result.resources == [
                "AppIcon.icns", "CleanerFiles_AppUI.bundle", "CleanerFiles_PaneUI.bundle",
                "SwiftTerm-LICENCE.txt", "swift-nio-ssl_NIOSSL.bundle", "swift-nio_NIOPosix.bundle",
            ])
    }

    /// Past the script, which unsets the flag: Package.swift itself gives it to debug builds only.
    @Test(.buildsABundle) func releaseBuildIgnoresTheFlag() throws {
        let options = ["-c", "release", "-j", "3", "--scratch-path", Self.scratch]
        let package = ["swift", "build", "--package-path", repository.path] + options
        let environment = ["CFM_ADHOC_PEERS": "1"]
        let xcrun = URL(filePath: "/usr/bin/xcrun")
        let build = try run(xcrun, package + ["--product", "CleanerFilesEngine"], environment: environment)
        #expect(build.status == 0, "\(build.output)")
        let folder = try run(xcrun, package + ["--show-bin-path"], environment: environment)
        let path = try #require(folder.output.split(separator: "\n").last)
        let engine = try Data(contentsOf: URL(filePath: "\(path)/CleanerFilesEngine"))
        #expect(engine.range(of: Data("CFM_ADHOC_PEERS".utf8)) == nil)
    }

    /// The identity does not exist, so the script ends at codesign, with the executables in place. No certificate and
    /// no keychain access is needed.
    @Test(.buildsABundle) func debugBundleWithARealIdentityChecksItsPeers() throws {
        let identity = "No Such Identity"
        let result = try bundle(["BUNDLE_CONFIG": "debug", "CODESIGN_IDENTITY": identity, "CFM_ADHOC_PEERS": "1"])
        #expect(result.status != 0)
        #expect(result.output.contains("\(identity): no identity found"), "\(result.output)")
        #expect(
            result.dropsPeerCheck
                == [Self.app: false, Self.engine: false, Self.askpass: false, Self.probe: false])
    }

    @Test(.buildsABundle) func adHocDebugBundleDropsThePeerCheck() throws {
        let result = try bundle(["BUNDLE_CONFIG": "debug", "CODESIGN_IDENTITY": "-"])
        #expect(result.status == 0, "\(result.output)")
        // The app is a client of the engine too.
        #expect(
            result.dropsPeerCheck == [Self.app: true, Self.engine: true, Self.askpass: false, Self.probe: true])
    }

    /// Runs the script. `dropsPeerCheck` says for every executable in the bundle whether it contains the name of the
    /// flag that drops the peer requirement (security.md section 13.1). `resources` is what the app has in its folder for
    /// resources.
    private func bundle(
        _ environment: [String: String]
    ) throws -> (status: Int32, output: String, dropsPeerCheck: [String: Bool], resources: [String]) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cfm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = directory.appending(path: "Test.app")
        let settings = ["BUNDLE_APP": app.path, "BUILD_FLAGS": "-j 3 --scratch-path \(Self.scratch)"]
        let result = try run(Self.script, environment: environment.merging(settings) { $1 })

        var dropsPeerCheck: [String: Bool] = [:]
        // Nothing is there after a failed build; the tests then show the output of the script.
        for path in (try? FileManager.default.subpathsOfDirectory(atPath: app.path)) ?? [] {
            let file = app.appending(path: path)
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                FileManager.default.isExecutableFile(atPath: file.path)
            else { continue }
            dropsPeerCheck[path] = try Data(contentsOf: file).range(of: Data("CFM_ADHOC_PEERS".utf8)) != nil
        }
        let resources = try? FileManager.default.contentsOfDirectory(atPath: app.path + "/Contents/Resources")
        return (result.status, result.output, dropsPeerCheck, (resources ?? []).sorted())
    }
}

extension Trait where Self == ConditionTrait {
    /// For tests that build a whole bundle, which takes minutes (testing.md section 3.3).
    fileprivate static var buildsABundle: Self {
        .enabled(
            if: ProcessInfo.processInfo.environment["CFM_TEST_BUNDLE_SCRIPT"] == "1",
            "builds a whole bundle; needs CFM_TEST_BUNDLE_SCRIPT=1")
    }
}
