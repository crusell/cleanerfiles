import AppCore
import Foundation
import TestSupport
import Testing
import VFS

private func name(_ text: String) -> FileName {
    FileName(raw: Data(text.utf8))
}

private let a = name("a")
private let b = name("b")
private let c = name("c")
private let d = name("d")
private let e = name("e")
private let gone = name("gone")

private let rows = [a, b, c, d]

@Suite(.tags(.unit, .app))
struct Unit_App_Selection {
    @Test("Select replaces the selection, moves the anchor and clears the focus row")
    func select() {
        var selection = Selection(names: [a, b], anchor: a, focusRow: b)
        selection.select(c)
        #expect(selection == Selection(names: [c], anchor: c))
    }

    @Test("Extend keeps the anchor by name through a re-sort")
    func extendAfterResort() {
        var selection = Selection()
        selection.select(a)
        selection.extend(to: c, in: rows)
        #expect(selection.names == [a, b, c])

        selection.extend(to: d, in: [d, c, b, a])
        #expect(selection.names == [a, b, c, d])
        #expect(selection.anchor == a)
    }

    @Test("The focus row is a name, so it survives a re-sort")
    func focusRowAfterResort() {
        var selection = Selection()
        selection.select(a)
        selection.moveFocusRow(.down, in: rows)
        #expect(selection.focusRow == b)

        selection.moveFocusRow(.down, in: [d, c, b, a])
        #expect(selection.focusRow == a)
    }

    @Test("Extend runs down and up from the anchor and shrinks around it")
    func extend() {
        var selection = Selection()
        selection.select(b)
        selection.extend(to: d, in: rows)
        #expect(selection.names == [b, c, d])

        selection.extend(to: c, in: rows)
        #expect(selection.names == [b, c])

        selection.extend(to: a, in: rows)
        #expect(selection.names == [a, b])
        #expect(selection.anchor == b)
    }

    @Test("Extend clears the focus row")
    func extendClearsFocusRow() {
        var selection = Selection()
        selection.select(a)
        selection.moveFocusRow(.down, in: rows)
        selection.extend(to: c, in: rows)
        #expect(selection.focusRow == nil)
    }

    @Test("Extend without a listed anchor selects the target", arguments: [nil, gone])
    func extendWithoutAnchor(anchor: FileName?) {
        var selection = Selection(names: [a], anchor: anchor, focusRow: b)
        selection.extend(to: c, in: rows)
        #expect(selection == Selection(names: [c], anchor: c))
    }

    @Test("Extend to a name that is not listed does nothing", arguments: [nil, a, gone])
    func extendToUnlisted(anchor: FileName?) {
        let before = Selection(names: [a, b], anchor: anchor, focusRow: b)
        var selection = before
        selection.extend(to: e, in: rows)
        #expect(selection == before)
    }

    @Test("Toggle adds and removes one name, keeps the others and moves the anchor")
    func toggle() {
        var selection = Selection()
        selection.select(a)
        selection.toggle(c)
        #expect(selection == Selection(names: [a, c], anchor: c))

        selection.toggle(a)
        #expect(selection == Selection(names: [c], anchor: a))
    }

    @Test("Toggle leaves the focus row alone")
    func toggleKeepsFocusRow() {
        var selection = Selection(names: [a], anchor: a, focusRow: c)
        selection.toggle(b)
        #expect(selection == Selection(names: [a, b], anchor: b, focusRow: c))
    }

    @Test("Extend after toggle starts from the toggled row")
    func extendAfterToggle() {
        var selection = Selection()
        selection.select(a)
        selection.toggle(c)
        selection.extend(to: d, in: rows)
        #expect(selection.names == [c, d])
    }

    @Test("Extend after toggling a row off starts from that row and selects it again")
    func extendAfterToggleOff() {
        var selection = Selection(names: [a, b, d], anchor: d)
        selection.toggle(b)
        #expect(selection == Selection(names: [a, d], anchor: b))
        selection.extend(to: c, in: rows)
        #expect(selection == Selection(names: [b, c], anchor: b))
    }

    @Test("Moving the focus row changes neither names nor anchor, and stops at both ends")
    func moveFocusRow() {
        var selection = Selection()
        selection.select(b)
        for expected in [c, d, d] {
            selection.moveFocusRow(.down, in: rows)
            #expect(selection == Selection(names: [b], anchor: b, focusRow: expected))
        }
        for expected in [c, b, a, a] {
            selection.moveFocusRow(.up, in: rows)
            #expect(selection == Selection(names: [b], anchor: b, focusRow: expected))
        }
    }

    @Test(
        "An unused focus row starts beyond the edge of the selection",
        arguments: [(Selection.Direction.down, "d"), (.up, "a")])
    func focusRowStartsAtEdge(direction: Selection.Direction, expected: String) {
        var selection = Selection()
        selection.select(b)
        selection.extend(to: c, in: rows)
        selection.moveFocusRow(direction, in: rows)
        #expect(selection.focusRow == name(expected))
    }

    @Test(
        "The edge of the selection is clamped to the list",
        arguments: [(Selection.Direction.down, "d"), (.up, "a")])
    func focusRowClampedAtEdge(direction: Selection.Direction, expected: String) {
        var selection = Selection(names: Set(rows))
        selection.moveFocusRow(direction, in: rows)
        #expect(selection.focusRow == name(expected))
    }

    @Test("Toggling the focus row makes a non-contiguous selection")
    func toggleFocusRow() {
        var selection = Selection()
        selection.select(a)
        selection.moveFocusRow(.down, in: rows)
        selection.moveFocusRow(.down, in: rows)
        selection.toggleFocusRow()
        #expect(selection == Selection(names: [a, c], anchor: c, focusRow: c))

        selection.toggleFocusRow()
        #expect(selection == Selection(names: [a], anchor: c, focusRow: c))
    }

    @Test("Toggling an unused focus row does nothing")
    func toggleUnusedFocusRow() {
        var selection = Selection()
        selection.select(a)
        selection.toggleFocusRow()
        #expect(selection == Selection(names: [a], anchor: a))
    }

    @Test(
        "A focus row that is no longer listed starts again at the selection",
        arguments: [(Selection.Direction.down, "c"), (.up, "a")])
    func focusRowGone(direction: Selection.Direction, expected: String) {
        var selection = Selection(names: [b], anchor: b, focusRow: gone)
        selection.moveFocusRow(direction, in: rows)
        #expect(selection.focusRow == name(expected))
    }

    @Test(
        "With no selected row listed, down starts at the first row and up at the last",
        arguments: [(Selection.Direction.down, "a"), (.up, "d")])
    func focusRowWithoutSelection(direction: Selection.Direction, expected: String) {
        for names: Set<FileName> in [[], [gone]] {
            var selection = Selection(names: names)
            selection.moveFocusRow(direction, in: rows)
            #expect(selection.focusRow == name(expected))
            #expect(selection.names == names)
        }
    }

    @Test("An empty list changes nothing")
    func emptyList() {
        let before = Selection(names: [a], anchor: a, focusRow: b)
        var selection = before
        selection.moveFocusRow(.down, in: [])
        selection.moveFocusRow(.up, in: [])
        selection.extend(to: a, in: [])
        #expect(selection == before)
    }
}
