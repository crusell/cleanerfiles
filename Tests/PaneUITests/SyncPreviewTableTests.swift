import AppKit
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import PaneUI

/// An entry of a plan. `path` is below both roots, with a slash between the names.
private func entry(
    _ index: Int, _ path: String, _ difference: SyncPlanEntry.Difference, left: Entry.Kind? = nil,
    right: Entry.Kind? = nil, _ action: SyncPlanEntry.Action = .skip, _ reason: String = "",
    contents: SyncPlanEntry.Contents? = nil, error: VFSError? = nil, isConflict: Bool = false
) -> SyncPlanEntry {
    let names = path.split(separator: "/").map { FileName(raw: Data($0.utf8)) }
    func item(_ kind: Entry.Kind?) -> Entry? {
        kind.map {
            Entry(
                name: names.last!, kind: $0, size: $0 == .file ? 3_200_000 : nil,
                modified: Timestamp(seconds: 1_800_000_000, nanoseconds: 0, precision: .second, zoneKnown: true),
                isHidden: false, backendSpecific: [:])
        }
    }
    return SyncPlanEntry(
        index: index, relativePath: names, kind: left ?? right ?? .file, left: item(left), right: item(right),
        contents: contents, difference: difference, action: action, reason: reason, error: error,
        isConflict: isConflict)
}

@MainActor private func makePreview(_ entries: [SyncPlanEntry]) throws -> SyncPreview {
    let location = Location(fileSystem: .local, path: .root)
    let preview = SyncPreview(spec: SyncSpec(left: location, right: location), entries: entries)
    preview.filter = .all
    return preview
}

@MainActor private func makeRows(_ preview: SyncPreview) -> SyncPreviewRows {
    SyncPreviewRows(preview: preview, locale: Locale(identifier: "en_GB")) { "at \($0.seconds)" }
}

private func isolate(_ name: String) -> String { "\u{2068}\(name)\u{2069}" }

/// The rows show in this order, which is that of the names.
///
///     docs          both
///       new         copied
///       old         updated
///       same        identical
///     extra         a folder on the left only
///     locked        unreadable
///     question      conflict
private let entries = [
    entry(0, "docs", .identical, left: .directory, right: .directory),
    entry(1, "docs/new", .leftOnly, left: .file, .copyToRight),
    entry(2, "docs/old", .leftNewer, left: .file, right: .file, .copyToRight),
    entry(3, "docs/same", .identical, left: .file, right: .file),
    entry(
        4, "extra", .leftOnly, left: .directory, .copyToRight,
        contents: SyncPlanEntry.Contents(items: 14, bytes: 8_100_000)),
    entry(5, "locked", .unreadable, left: .file, right: .file, error: .readOnly, isConflict: true),
    entry(
        6, "question", .differentUndetermined, left: .file, right: .file, .skip, PlanReason.orderUnclear.rawValue,
        isConflict: true),
]

/// What a click does. `performClick` can end the run loop of the test runner, and with it the run, with exit code 0.
@MainActor private func click(_ button: NSButton) {
    button.setNextState()
    button.sendAction(button.action, to: button.target)
}

/// A table in a window outside the screen.
@MainActor private struct HostedTable {
    let preview: SyncPreview
    let controller: SyncPreviewTableController
    let window: OffscreenWindow

    init(_ entries: [SyncPlanEntry]) throws {
        preview = try makePreview(entries)
        controller = SyncPreviewTableController(rows: makeRows(preview), left: "Site", right: "example.com")
        window = OffscreenWindow(showing: controller, size: NSSize(width: 1_280, height: 600))
        controller.focusTable()
        window.update()
    }

    var table: NSTableView { controller.table }

    func press(_ key: TestKey) {
        window.sendEvent(key.event(in: window))
    }

    func select(_ rows: Int...) {
        table.selectRowIndexes(IndexSet(rows), byExtendingSelection: false)
    }

    func cell<Cell: SyncCell>(_ row: Int, _ column: SyncPreviewTableController.Column, as type: Cell.Type) throws
        -> Cell
    {
        let index = table.column(withIdentifier: column.identifier)
        return try #require(table.view(atColumn: index, row: row, makeIfNecessary: true) as? Cell)
    }

    func close() {
        window.close()
    }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_SyncPreviewTable {
    private func contents(_ preview: SyncPreview) -> [SyncPreviewRowContent] {
        let rows = makeRows(preview)
        return preview.rows.map { rows.content(of: $0) }
    }

    @Test("Every reason of a plan has a text of its own, and an unknown code none")
    func reasonTexts() throws {
        let texts = PlanReason.allCases.map { SyncTexts.reason($0.rawValue) ?? "" }
        #expect(Set(texts).count == PlanReason.allCases.count)
        #expect(texts.allSatisfy { !$0.isEmpty && !$0.hasPrefix("sync.") })
        #expect(SyncTexts.reason(PlanReason.containsExcluded.rawValue)?.contains(".DS_Store") == true)
        #expect(SyncTexts.reason("") == nil)
        #expect(SyncTexts.reason("fromALaterVersion") == nil)
        let preview = try makePreview([entry(0, "a", .leftNewer, left: .file, right: .file, .skip, "fromLater")])
        #expect(contents(preview)[0].reason == "Left is newer")
    }

    @Test("Every difference and every action has a text")
    func differenceTexts() {
        let differences: [SyncPlanEntry.Difference] = [
            .identical, .leftOnly, .rightOnly, .leftNewer, .rightNewer, .differentUndetermined, .typeMismatch,
            .caseCollision, .unreadable,
        ]
        let texts = differences.map { SyncTexts.difference($0) }
        #expect(Set(texts).count == differences.count)
        #expect(texts.allSatisfy { !$0.isEmpty && !$0.hasPrefix("sync.") })
        #expect(SyncTexts.difference(.leftOnly) == "Only on left")
        #expect(SyncTexts.difference(.unreadable, error: .readOnly) == VFSError.readOnly.transferReason)
        let actions: [SyncPlanEntry.Action] = [.copyToRight, .copyToLeft, .deleteLeft, .deleteRight, .skip]
        #expect(actions.map(SyncTexts.choice) == ["Copy →", "Copy ←", "Delete Left", "Delete Right", "Skip"])
    }

    @Test("A row shows its action, and offers only what the engine allows")
    func rowValues() throws {
        let preview = try makePreview(entries)
        let rows = contents(preview)
        #expect(rows.map(\.actionTitle) == ["Contents", "Copy", "Update", "Same", "Copy", "Unreadable", "Conflict"])
        #expect(rows.map(\.tone) == [.same, .copy, .update, .same, .copy, .conflict, .conflict])
        #expect(rows.map(\.depth) == [0, 1, 1, 1, 0, 0, 0])
        for (row, content) in zip(preview.rows, rows) where !content.choices.isEmpty {
            #expect(content.choices == preview.allowedActions(row.id))
        }
        #expect(rows[5].choices.isEmpty)
        #expect(!rows[6].choices.contains(.deleteLeft) || preview.entry(6).allows(.deleteLeft))
        #expect(rows[4].left?.size == "14 items, 8.1 MB")
        #expect(rows[4].right == nil)
        #expect(rows[1].left?.size == "3.2 MB")
        #expect(rows[1].left?.date == "at 1800000000")
        #expect(rows[6].reason == SyncTexts.reason(PlanReason.orderUnclear.rawValue))
    }

    @Test("A folder of one item says so in the singular")
    func oneItem() throws {
        let preview = try makePreview([
            entry(
                0, "extra", .rightOnly, right: .directory, .copyToLeft,
                contents: SyncPlanEntry.Contents(items: 1, bytes: 10))
        ])
        #expect(contents(preview)[0].right?.size.hasPrefix("1 item, ") == true)
        #expect(contents(preview)[0].left == nil)
    }

    @Test("A replaced item of another kind does not show as a plain copy")
    func replacing() throws {
        let preview = try makePreview([
            entry(0, "a", .typeMismatch, left: .file, right: .symlink, .copyToRight)
        ])
        #expect(contents(preview)[0].actionTitle == "Replace")
        #expect(contents(preview)[0].tone == .delete)
    }

    @Test("A conflict is unchecked and cannot be checked until it has an action")
    func checkStates() throws {
        let preview = try makePreview(entries)
        var rows = contents(preview)
        #expect(rows.map(\.check) == [.on, .on, .on, .off, .on, .off, .off])
        #expect(rows.map(\.canCheck) == [true, true, true, false, true, false, false])
        #expect(rows.allSatisfy { !$0.isChanged })

        preview.setAction(.copyToRight, for: [6])
        preview.setIncluded(false, for: [1])
        rows = contents(preview)
        #expect(rows[6].check == .on)
        #expect(rows[6].isChanged)
        #expect(rows[6].actionTitle == "Update")
        #expect(rows[1].check == .off)
        #expect(rows[1].canCheck)
        #expect(rows[1].isChanged)
        #expect(rows[0].check == .mixed)

        preview.setIncluded(false, for: [0])
        rows = contents(preview)
        #expect(rows[0].check == .off)
        #expect(rows[0].canCheck)
    }

    @Test("VoiceOver reads the name, the action, whether it was changed and the reason")
    func accessibilityLabels() throws {
        let preview = try makePreview(entries)
        #expect(contents(preview)[1].accessibilityLabel == "\(isolate("new")), Copy, Only on left")
        preview.setAction(.skip, for: [1])
        #expect(contents(preview)[1].accessibilityLabel == "\(isolate("new")), Skip, changed by you, Only on left")
    }

    @Test("A name cannot break or reorder what is around it")
    func names() throws {
        let preview = try makePreview([entry(0, "a\nb\u{202E}c", .leftOnly, left: .file, .copyToRight)])
        let name = try #require(contents(preview)[0].left?.name)
        #expect(name.hasPrefix("\u{2068}") && name.hasSuffix("\u{2069}"))
        #expect(!name.contains("\n") && !name.contains("\u{202E}"))
    }

    // MARK: The table

    @Test("← closes a folder or goes to it, and → opens it")
    func arrowKeys() throws {
        let hosted = try HostedTable(entries)
        defer { hosted.close() }
        try #require(hosted.window.firstResponder === hosted.table)
        #expect(hosted.table.numberOfRows == 7)

        hosted.select(2)
        hosted.press(.left)
        #expect(hosted.table.selectedRowIndexes == [0])
        hosted.press(.left)
        #expect(hosted.preview.rows.count == 4)
        #expect(hosted.table.numberOfRows == 4)
        hosted.press(.right)
        #expect(hosted.preview.rows.count == 7)
        #expect(hosted.table.numberOfRows == 7)
        #expect(hosted.table.selectedRowIndexes == [0])
        hosted.press(.down)
        #expect(hosted.table.selectedRowIndexes == [1])
    }

    @Test("Space unchecks and checks the selected rows")
    func space() throws {
        let hosted = try HostedTable(entries)
        defer { hosted.close() }
        hosted.select(1, 2)
        hosted.press(.space)
        #expect([1, 2].map { hosted.preview.entry($0).action } == [.skip, .skip])
        #expect(try hosted.cell(1, .check, as: SyncCheckCell.self).button.state == .off)
        hosted.press(.space)
        #expect([1, 2].map { hosted.preview.entry($0).action } == [.copyToRight, .copyToRight])
        #expect(try hosted.cell(2, .check, as: SyncCheckCell.self).button.state == .on)
        // A conflict has nothing to check.
        hosted.select(6)
        hosted.press(.space)
        #expect(!hosted.preview.isOverridden(6))
    }

    @Test("An action works for all selected rows when the row is one of them, and the cells show it")
    func actions() throws {
        let hosted = try HostedTable(entries)
        defer { hosted.close() }
        hosted.select(1, 2)
        var opened: NSMenu?
        hosted.controller.popUp = { menu, _, _ in opened = menu }
        hosted.press(.return)
        let menu = try #require(opened)
        #expect(menu.items.map(\.title) == hosted.preview.allowedActions(1).map(SyncTexts.choice))
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "Skip"))
        #expect([1, 2].map { hosted.preview.entry($0).action } == [.skip, .skip])
        let other = try hosted.cell(2, .action, as: SyncActionCell.self)
        #expect(other.title == "Skip")
        #expect(other.isBold)
        #expect(other.accessibilityValue() as? String == "Skip")
        // VoiceOver presses the cell.
        opened = nil
        #expect(other.accessibilityPerformPress())
        #expect(opened?.items.isEmpty == false)
        // An item with nothing to choose has no menu.
        opened = nil
        hosted.select(5)
        hosted.press(.return)
        #expect(opened == nil)
        hosted.select(1, 2)

        // A row outside the selection is changed alone.
        try click(hosted.cell(4, .check, as: SyncCheckCell.self).button)
        #expect(hosted.preview.overrides.map(\.entryIndex) == [1, 2, 4])
        // Everything in the folder that had an action is skipped now.
        #expect(try hosted.cell(0, .check, as: SyncCheckCell.self).button.state == .off)
        hosted.select(1)
        try click(hosted.cell(1, .check, as: SyncCheckCell.self).button)
        #expect(try hosted.cell(0, .check, as: SyncCheckCell.self).button.state == .mixed)
    }

    @Test("The table follows a change that something else makes")
    func follows() async throws {
        let hosted = try HostedTable(entries)
        defer { hosted.close() }
        hosted.select(6)
        hosted.preview.filter = .conflicts
        try await until { hosted.table.numberOfRows == 2 }
        #expect(hosted.table.selectedRowIndexes == [1])
        hosted.preview.setAction(.copyToRight, for: [6])
        try await until {
            (try? hosted.cell(1, .check, as: SyncCheckCell.self))?.button.state == .on
        }
    }

    private func until(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "The condition was not met in time")
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}
