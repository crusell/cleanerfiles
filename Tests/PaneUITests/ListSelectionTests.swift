import AppCore
import AppKit
import Foundation
import TestSupport
import Testing
import VFS

@testable import PaneUI

/// One file for each letter.
private func files(_ letters: String) -> [Entry] {
    letters.map { Entry(name: name(String($0)), kind: .file, size: 1, isHidden: false, backendSpecific: [:]) }
}

/// A list view whose table is clicked, and a `Selection` that takes the same steps. A selection is written as the
/// letters of its names in display order.
@MainActor
private final class Clicks {
    let pane: TestPane
    private var model = Selection()

    init(_ mode: ViewMode) { pane = TestPane(mode: mode) }

    private var order: [FileName] { pane.controller.dataSource.rows.names }

    var selected: String { pane.selected.joined() }

    /// A click, ⇧-click or ⌘-click on the row of `target`, which the table and the model must agree about.
    func click(
        _ target: String, _ flags: NSEvent.ModifierFlags = [], selects expected: String, anchor: String?,
        at location: SourceLocation = #_sourceLocation
    ) {
        send(flags, to: target)
        switch flags {
        case .shift: model.extend(to: name(target), in: order)
        case .command: model.toggle(name(target), in: order)
        default: model.select(name(target))
        }
        #expect(selected == expected, "the table", sourceLocation: location)
        #expect(
            order.filter(model.names.contains).map(\.display).joined() == expected, "the model",
            sourceLocation: location)
        #expect(pane.tab.selection.names == model.names, sourceLocation: location)
        #expect(model.anchor == anchor.map(name), "the model's anchor", sourceLocation: location)
        #expect(pane.tab.selection.anchor == model.anchor, "the tab's anchor", sourceLocation: location)
    }

    /// Empties both, for steps that start anew. A plain click would not do: on a row that is selected already, the
    /// table drops the others only after a delay.
    func clear() {
        pane.table.deselectAll(nil)
        model = Selection()
        #expect(pane.tab.selection == model)
    }

    /// Sets both, as Back does.
    func set(_ selection: Selection) {
        pane.tab.selection = selection
        pane.controller.selectNames()
        model = selection
    }

    /// Sends a click on a row, or a drag from it, straight to the table, as the window would.
    func send(
        _ flags: NSEvent.ModifierFlags, to target: String, draggingOver others: [String] = [], clickCount: Int = 1
    ) {
        let targets = [target] + others
        let rows = targets.compactMap { pane.controller.dataSource.row(of: name($0)) }
        guard rows.count == targets.count else {
            Issue.record("Not all of \(targets) are listed")
            return
        }
        let table = pane.table
        func event(_ type: NSEvent.EventType, _ row: Int) -> NSEvent {
            NSEvent.mouseEvent(
                with: type, location: table.convert(NSPoint(x: 40, y: table.rect(ofRow: row).midY), to: nil),
                modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: pane.window.windowNumber, context: nil, eventNumber: 0, clickCount: clickCount,
                pressure: 1)!
        }
        let down = event(.leftMouseDown, rows[0])
        let following = rows.dropFirst().map { event(.leftMouseDragged, $0) } + [event(.leftMouseUp, rows.last!)]
        pane.controller.modifierFlags = { flags }
        PaneUITests.click(following: following) { table.mouseDown(with: down) }
    }
}

/// Takes these steps in a list of a to j, and ends the process.
@MainActor
private func inList(_ mode: ViewMode, _ steps: @MainActor (Clicks) -> Void) async -> Never {
    let clicks = Clicks(mode)
    await clicks.pane.load(files("abcdefghij"))
    steps(clicks)
    clicks.pane.close()
    exit(finished)
}

/// Lists k to t, takes `before`, inserts a to e above, takes `after`, and ends the process.
@MainActor
private func insertingAbove(
    _ mode: ViewMode, _ before: @MainActor (Clicks) -> Void, then after: @MainActor (Clicks) -> Void
) async -> Never {
    let clicks = Clicks(mode)
    let source = ListingFileSystem(InMemoryFileSystem(), batches: [files("klmnopqrst"), files("abcde")])
    clicks.pane.tab.listing.list(clicks.pane.tab.location.path, on: source)
    await clicks.pane.apply { source.release() }
    before(clicks)
    await clicks.pane.apply { source.release() }
    #expect(clicks.pane.table.numberOfRows == 15)
    after(clicks)
    clicks.pane.close()
    exit(finished)
}

/// Each test clicks in a process of its own. Once a table has been clicked, AppKit delivers events to the process, and
/// each one stops the run loop that is running: a window that another suite opens would then end the whole test run
/// there, with exit code 0.
@Suite(.serialized, .tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_ListSelection {
    @Test("A double-click on a folder enters it, and a single one does not", arguments: fileViewModes)
    func doubleClick(mode: ViewMode) async {
        await #expect(processExitsWith: .exitCode(finished)) { [mode = mode as ViewMode] in
            let clicks = await Clicks(mode)
            let folder = Entry(name: name("a"), kind: .directory, isHidden: false, backendSpecific: [:])
            await clicks.pane.load([folder] + files("b"))
            await MainActor.run {
                let start = clicks.pane.tab.location
                clicks.send([], to: "a")
                #expect(clicks.pane.tab.location == start)
                clicks.send([], to: "a", clickCount: 2)
                #expect(clicks.pane.tab.location.path.components == start.path.components + [name("a")])
                clicks.pane.close()
            }
            exit(finished)
        }
    }

    @Test("A double-click that takes the row out of the selection opens nothing", arguments: fileViewModes)
    func commandDoubleClick(mode: ViewMode) async {
        await #expect(processExitsWith: .exitCode(finished)) { [mode = mode as ViewMode] in
            let clicks = await Clicks(mode)
            let folder = Entry(name: name("a"), kind: .directory, isHidden: false, backendSpecific: [:])
            await clicks.pane.load([folder] + files("b"))
            await MainActor.run {
                let start = clicks.pane.tab.location
                clicks.send([], to: "a")
                clicks.send(.command, to: "b")
                clicks.send(.command, to: "b", clickCount: 2)
                #expect(clicks.pane.tab.selection.names == [name("a")])
                #expect(clicks.pane.tab.location == start)
                clicks.pane.close()
            }
            exit(finished)
        }
    }

    @Test("⇧-click selects the run from the clicked row", arguments: fileViewModes)
    func shiftClick(mode: ViewMode) async {
        await #expect(processExitsWith: .exitCode(finished)) { [mode = mode as ViewMode] in
            await inList(mode) { clicks in
                clicks.click("a", selects: "a", anchor: "a")
                clicks.click("c", .shift, selects: "abc", anchor: "a")
                clicks.click("b", .shift, selects: "ab", anchor: "a")
            }
        }
    }

    @Test(
        "⇧-click after ⌘-click keeps the rows selected elsewhere, on either side of the anchor",
        arguments: fileViewModes)
    func shiftClickAfterCommandClick(mode: ViewMode) async {
        await #expect(processExitsWith: .exitCode(finished)) { [mode = mode as ViewMode] in
            await inList(mode) { clicks in
                clicks.click("a", selects: "a", anchor: "a")
                clicks.click("c", .command, selects: "ac", anchor: "c")
                clicks.click("e", .shift, selects: "acde", anchor: "c")
                clicks.click("b", .shift, selects: "abc", anchor: "c")
                // a has become part of the run that holds the anchor, and goes with it.
                clicks.click("h", .shift, selects: "cdefgh", anchor: "c")

                clicks.click("a", selects: "a", anchor: "a")
                clicks.click("e", .command, selects: "ae", anchor: "e")
                clicks.click("g", .shift, selects: "aefg", anchor: "e")
                clicks.click("c", .shift, selects: "acde", anchor: "e")
            }
        }
    }

    @Test(
        "⌘-click that switches a row off moves the anchor to the next selected row, else to the one before",
        arguments: fileViewModes)
    func shiftClickAfterSwitchingOff(mode: ViewMode) async {
        await #expect(processExitsWith: .exitCode(finished)) { [mode = mode as ViewMode] in
            await inList(mode) { clicks in
                clicks.click("a", selects: "a", anchor: "a")
                clicks.click("b", .shift, selects: "ab", anchor: "a")
                clicks.click("j", .command, selects: "abj", anchor: "j")
                clicks.click("d", .command, selects: "abdj", anchor: "d")
                clicks.click("d", .command, selects: "abj", anchor: "j")
                clicks.click("f", .shift, selects: "abfghij", anchor: "j")

                // Not only the anchor: any row that is switched off moves it.
                clicks.clear()
                clicks.click("a", selects: "a", anchor: "a")
                clicks.click("c", .command, selects: "ac", anchor: "c")
                clicks.click("e", .command, selects: "ace", anchor: "e")
                clicks.click("a", .command, selects: "ce", anchor: "c")
                clicks.click("g", .shift, selects: "cdefg", anchor: "c")

                // There is no next one.
                clicks.clear()
                clicks.click("a", selects: "a", anchor: "a")
                clicks.click("c", .command, selects: "ac", anchor: "c")
                clicks.click("e", .command, selects: "ace", anchor: "e")
                clicks.click("e", .command, selects: "ac", anchor: "c")
                clicks.click("g", .shift, selects: "acdefg", anchor: "c")

                // One row is left.
                clicks.clear()
                clicks.click("a", selects: "a", anchor: "a")
                clicks.click("c", .command, selects: "ac", anchor: "c")
                clicks.click("c", .command, selects: "a", anchor: "a")
                clicks.click("e", .shift, selects: "abcde", anchor: "a")
            }
        }
    }

    @Test(
        "A click clears the focus row, also on the only selected row, and ⌘-click leaves it", arguments: fileViewModes)
    func clickClearsFocusRow(mode: ViewMode) async {
        await #expect(processExitsWith: .exitCode(finished)) { [mode = mode as ViewMode] in
            await inList(mode) { clicks in
                clicks.click("a", selects: "a", anchor: "a")
                clicks.pane.model.perform(.moveFocusRowDown)
                clicks.send(.command, to: "d")
                #expect(clicks.pane.tab.selection.focusRow == name("b"))
                clicks.send([], to: "f")
                clicks.send([], to: "a")
                clicks.pane.model.perform(.moveFocusRowDown)
                #expect(clicks.pane.tab.selection.focusRow != nil)
                clicks.send([], to: "a")
                #expect(clicks.pane.tab.selection == Selection(names: [name("a")], anchor: name("a")))
            }
        }
    }

    @Test("⇧-click with nothing selected starts at the first row", arguments: fileViewModes)
    func shiftClickWithoutSelection(mode: ViewMode) async {
        await #expect(processExitsWith: .exitCode(finished)) { [mode = mode as ViewMode] in
            await inList(mode) { clicks in
                clicks.click("d", .shift, selects: "abcd", anchor: "a")
                clicks.click("f", .shift, selects: "abcdef", anchor: "a")

                clicks.clear()
                clicks.click("d", selects: "d", anchor: "d")
                clicks.click("d", .command, selects: "", anchor: nil)
                clicks.click("g", .shift, selects: "abcdefg", anchor: "a")
                clicks.click("c", .shift, selects: "abc", anchor: "a")
            }
        }
    }

    @Test(
        "⇧-click after a batch was inserted above extends from the anchor, wherever it is in the selection",
        arguments: fileViewModes)
    func shiftClickAfterBatch(mode: ViewMode) async {
        await #expect(processExitsWith: .exitCode(finished)) { [mode = mode as ViewMode] in
            await insertingAbove(mode) { clicks in
                clicks.click("l", selects: "l", anchor: "l")
                clicks.click("n", .shift, selects: "lmn", anchor: "l")
            } then: { clicks in
                clicks.click("r", .shift, selects: "lmnopqr", anchor: "l")
                clicks.click("c", .shift, selects: "cdekl", anchor: "l")
                clicks.click("n", selects: "n", anchor: "n")
                clicks.click("p", .command, selects: "np", anchor: "p")
                clicks.click("s", .shift, selects: "npqrs", anchor: "p")
            }
        }
    }

    @Test("⇧-click after the selection was set elsewhere extends from its anchor", arguments: fileViewModes)
    func shiftClickAfterSelectionFromModel(mode: ViewMode) async {
        await #expect(processExitsWith: .exitCode(finished)) { [mode = mode as ViewMode] in
            await inList(mode) { clicks in
                clicks.click("i", selects: "i", anchor: "i")
                clicks.set(Selection(names: Set("bcde".map { name(String($0)) }), anchor: name("c")))
                #expect(clicks.selected == "bcde")
                clicks.click("g", .shift, selects: "cdefg", anchor: "c")
            }
        }
    }

    @Test("A ⇧-drag extends to the row under the mouse and back", arguments: fileViewModes)
    func shiftDrag(mode: ViewMode) async {
        await #expect(processExitsWith: .exitCode(finished)) { [mode = mode as ViewMode] in
            await insertingAbove(mode) { clicks in
                clicks.click("l", selects: "l", anchor: "l")
                clicks.click("n", .shift, selects: "lmn", anchor: "l")
            } then: { clicks in
                clicks.send(.shift, to: "p", draggingOver: ["r", "t", "q"])
                #expect(clicks.selected == "lmnopq")
                #expect(clicks.pane.tab.selection.anchor == name("l"))
            }
        }
    }
}
