import AppKit
import Testing

@testable import AppUI

@MainActor
@Suite(.tags(.unit, .app))
struct Unit_App_ServicesEntry {
    @Test("The app has the method that the entry in Info.plist names")
    func method() {
        #expect(AppDelegate.instancesRespond(to: NSSelectorFromString("openInCleanerFiles:userData:error:")))
    }

    @Test("Only files are taken from the pasteboard, and a file that is named by its number gets its path")
    func files() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let byNumber = try #require((folder as NSURL).fileReferenceURL() as NSURL?)
        let site = try #require(NSURL(string: "https://example.org"))
        pasteboard.writeObjects([site, byNumber, NSURL(fileURLWithPath: "/usr")])
        #expect(
            AppDelegate.files(on: pasteboard).map { $0.standardizedFileURL.path }
                == [folder.standardizedFileURL.path, "/usr"])
    }
}
