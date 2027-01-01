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

    @Test("Only files are taken from the pasteboard")
    func files() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let site = try #require(NSURL(string: "https://example.org"))
        pasteboard.writeObjects([site, NSURL(fileURLWithPath: "/usr")])
        #expect(AppDelegate.files(on: pasteboard).map(\.path) == ["/usr"])
    }
}
