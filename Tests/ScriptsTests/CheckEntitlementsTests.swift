import Foundation
import Testing

/// Runs `scripts/check-entitlements` on a minimal bundle that has one ad hoc signed helper.
struct Unit_Security_CheckEntitlements {
    private func check(helper: String?, entitlements: [String: Any] = [:]) throws -> (status: Int32, output: String) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cfm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = directory.appending(path: "Test.app")
        let helpers = app.appending(path: "Contents/Helpers")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        if let helper {
            let file = helpers.appending(path: helper)
            try FileManager.default.copyItem(at: URL(filePath: "/usr/bin/true"), to: file)
            let plist = directory.appending(path: "test.entitlements")
            try PropertyListSerialization.data(fromPropertyList: entitlements, format: .xml, options: 0).write(
                to: plist)
            let signing = try run(
                URL(filePath: "/usr/bin/codesign"),
                ["--force", "--sign", "-", "--entitlements", plist.path, file.path]
            )
            try #require(signing.status == 0, "\(signing.output)")
        }
        return try run(repository.appending(path: "scripts/check-entitlements"), [app.path])
    }

    @Test func acceptsAnItemThatMatchesItsEntry() throws {
        let result = try check(helper: "cfm-askpass")
        #expect(result.status == 0, "\(result.output)")
    }

    @Test func rejectsAnEntitlementOutsideTheEntry() throws {
        let key = "com.apple.security.get-task-allow"
        let result = try check(helper: "cfm-askpass", entitlements: [key: true])
        #expect(result.status == 1)
        #expect(result.output.contains(key))
    }

    @Test func rejectsAnItemWithoutAnEntry() throws {
        let result = try check(helper: "stranger")
        #expect(result.status == 1)
        #expect(result.output.contains("Contents/Helpers/stranger"))
    }

    @Test func rejectsABundleWithoutExecutables() throws {
        #expect(try check(helper: nil).status == 1)
    }
}

struct Unit_Security_InfoPlists {
    private func plist(_ name: String) throws -> [String: Any] {
        let data = try Data(contentsOf: repository.appending(path: "scripts/\(name)"))
        return try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    @Test(arguments: [
        ("Info.plist", "org.crusell.cleanerfiles"),
        ("Engine-Info.plist", "org.crusell.cleanerfiles.Engine"),
        ("Askpass-Info.plist", "org.crusell.cleanerfiles.askpass"),
    ])
    func identifiers(file: String, identifier: String) throws {
        #expect(try plist(file)["CFBundleIdentifier"] as? String == identifier)
    }

    @Test(arguments: ["Info.plist", "Engine-Info.plist"])
    func baseLanguageIsBritishEnglish(file: String) throws {
        #expect(try plist(file)["CFBundleDevelopmentRegion"] as? String == "en-GB")
    }

    /// `local-files.md` section 11.1: the app and the engine explain each folder prompt in the same words.
    @Test(arguments: [
        "NSDesktopFolderUsageDescription",
        "NSDocumentsFolderUsageDescription",
        "NSDownloadsFolderUsageDescription",
        "NSRemovableVolumesUsageDescription",
        "NSNetworkVolumesUsageDescription",
        "NSFileProviderDomainUsageDescription",
    ])
    func usageDescriptionIsTheSameInTheAppAndTheEngine(key: String) throws {
        let text = try #require(try plist("Info.plist")[key] as? String)
        #expect(!text.isEmpty)
        #expect(try plist("Engine-Info.plist")[key] as? String == text)
    }

    /// `ui.md` section 12: for files and folders only, and nothing comes back. `NSRequiredContext` must be there, or the
    /// user would first have to switch the entry on.
    @Test func theServicesEntryTakesFilesOnly() throws {
        let services = try #require(try plist("Info.plist")["NSServices"] as? [[String: Any]])
        let entry = try #require(services.first)
        #expect(services.count == 1)
        #expect(
            Set(entry.keys) == ["NSMenuItem", "NSMessage", "NSPortName", "NSRequiredContext", "NSSendFileTypes"])
        #expect(entry["NSMenuItem"] as? [String: String] == ["default": "Open in CleanerFiles"])
        #expect(entry["NSMessage"] as? String == "openInCleanerFiles")
        #expect(entry["NSPortName"] as? String == "CleanerFiles")
        #expect((entry["NSRequiredContext"] as? [String: Any])?.isEmpty == true)
        #expect(entry["NSSendFileTypes"] as? [String] == ["public.item"])
        #expect(try plist("Engine-Info.plist")["NSServices"] == nil)
    }

    @Test func onlyTheEngineAllowsPlainHTTP() throws {
        let engine = try plist("Engine-Info.plist")["NSAppTransportSecurity"] as? [String: Bool]
        #expect(engine == ["NSAllowsArbitraryLoads": true])
        #expect(try plist("Info.plist")["NSAppTransportSecurity"] == nil)
    }
}
