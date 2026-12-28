import AppCore
import AppKit
import TestSupport
import Testing
import UniformTypeIdentifiers

@testable import PaneUI

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_ListServices {
    /// `.string` is UTF-8 plain text; the others conform to public.text. The last two are the names of old services.
    private nonisolated static let textTypes: [NSPasteboard.PasteboardType] = [
        .string, .init(UTType.swiftSource.identifier), .rtf, .init("NSStringPboardType"),
        .init("NeXT Rich Text Format v1.0 pasteboard type"),
    ]

    @Test("A list never offers or takes text, and passes every other type on", arguments: textTypes)
    func text(_ type: NSPasteboard.PasteboardType) {
        let pane = TestPane()
        defer { pane.close() }
        func requestor(_ sent: NSPasteboard.PasteboardType?, _ returned: NSPasteboard.PasteboardType?) -> Any? {
            pane.table.validRequestor(forSendType: sent, returnType: returned)
        }
        #expect(requestor(type, nil) == nil)
        #expect(requestor(nil, type) == nil)
        #expect(requestor(type, type) == nil)
        #expect(requestor(type, .fileURL) == nil)
        #expect(requestor(.fileURL, type) == nil)

        #expect(requestor(.fileURL, nil) as? NSWindow === pane.window)
        #expect(requestor(nil, .fileURL) as? NSWindow === pane.window)
        #expect(requestor(.fileURL, .fileURL) as? NSWindow === pane.window)
    }
}
