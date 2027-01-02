import AppKit
import EngineProtocol
import Foundation
import SwiftUI
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import AppUI

/// The view of the table; its rows and keys are tested in PaneUITests.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_SyncPreviewTable {
    @Test("The view shows the table of the preview")
    func view() async throws {
        let spec = SyncSpec(
            left: Location(fileSystem: .local, path: .root), right: Location(fileSystem: .local, path: .root))
        let name = FileName(raw: Data("a".utf8))
        let item = Entry(name: name, kind: .file, size: 10, isHidden: false, backendSpecific: [:])
        let preview = SyncPreview(
            spec: spec,
            entries: [
                SyncPlanEntry(
                    index: 0, relativePath: [name], kind: .file, left: item, right: nil, difference: .leftOnly,
                    action: .copyToRight, isConflict: false)
            ])
        let window = NSWindow.neverShown(SyncPreviewTable(preview: preview, spec: spec).frame(width: 900, height: 300))
        defer { window.contentViewController = nil }
        func table(in view: NSView) -> NSTableView? {
            view as? NSTableView ?? view.subviews.lazy.compactMap(table).first
        }
        let deadline = ContinuousClock.now + .seconds(20)
        var shown: NSTableView?
        while shown == nil {
            try #require(ContinuousClock.now < deadline, "No table")
            window.layoutIfNeeded()
            shown = window.contentView.flatMap(table)
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(shown?.numberOfRows == 1)
        #expect(shown?.tableColumns.count == 5)
    }
}
