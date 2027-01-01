import AppKit
import EngineProtocol
import InMemoryFS
import SwiftUI
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import AppUI

/// A text that is missing from the String Catalog shows as its key.
private func expectText(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(!text.isEmpty && !text.contains("inspector."), "\(text)", sourceLocation: sourceLocation)
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_InspectorViews {
    @Test func everyTextIsInTheCatalog() {
        for access in InspectorAccess.allCases { expectText(InspectorTexts.text(access)) }
        for who in InspectorAccess.Who.allCases {
            expectText(InspectorTexts.label(who, nil))
            expectText(InspectorTexts.label(who, POSIXPermissions(mode: 0o644, owner: "ann", group: "staff")))
        }
        expectText(InspectorTexts.missing)
        expectText(InspectorTexts.reason(nil))
        expectText(InspectorTexts.offline(since: nil))
        expectText(InspectorTexts.offline(since: .now))
        #expect(
            InspectorTexts.label(.owner, POSIXPermissions(mode: 0, owner: "ann")) == "Owner (\u{2068}ann\u{2069})")
    }

    @Test(arguments: [(UInt16(0o644), "644"), (0o4751, "4751"), (0o100_600, "600"), (0, "000"), (0o7, "007")])
    func theModeAsANumber(_ mode: UInt16, _ text: String) {
        #expect(InspectorTexts.octal(mode) == text)
    }

    @Test func aSizeSaysHowManyItemsAndWhetherItIsComplete() {
        var size = InspectorSize(bytes: nil, canCalculate: true)
        #expect(InspectorTexts.size(size) == nil)
        size.add(TreeSize(bytes: 2_000_000, items: 1, unreadableDirectories: 0))
        #expect(InspectorTexts.size(size)?.hasSuffix(", 1 item") == true)
        size.add(TreeSize(bytes: 0, items: 2, unreadableDirectories: 1))
        #expect(InspectorTexts.size(size)?.hasPrefix("At least ") == true)
        #expect(InspectorTexts.size(size)?.hasSuffix(", 3 items") == true)
    }

    @Test func nothingInAPathIsHidden() throws {
        let path = try VFSPath(components: ["in\u{202E}voice\nold", "file"].map { FileName(raw: Data($0.utf8)) })
        let item = InspectorItem(location: Location(fileSystem: .local, path: path), entry: nil)
        #expect(InspectorTexts.place(of: item) == "\u{2068}/in\\u{202E}voice\\u{0A}old\u{2069}")
        #expect(
            InspectorTexts.place(of: InspectorItem(location: Location(fileSystem: .local, path: .root), entry: nil))
                == "\u{2068}/\u{2069}")
    }

    @Test func tagsAreSeparatedByCommas() {
        #expect(InspectorTexts.tags(from: " Red, Green tag ,,Red, ") == ["Red", "Green tag"])
        #expect(InspectorTexts.tags(from: " ").isEmpty)
        #expect(InspectorTexts.text(tags: ["Red", "Green tag"]) == "Red, Green tag")
    }
}
