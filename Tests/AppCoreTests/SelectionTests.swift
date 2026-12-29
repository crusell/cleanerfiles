import AppCore
import TestSupport
import Testing
import VFS

private let a = name("a")
private let b = name("b")
private let c = name("c")
private let d = name("d")
private let e = name("e")
private let gone = name("gone")

private let rows = [a, b, c, d]
private let fiveRows = [a, b, c, d, e]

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

    @Test(
        "Extend keeps the other runs and replaces the one that holds the anchor",
        arguments: [(e, [a, c, d, e]), (b, [a, b, c]), (a, [a, b, c])])
    func extendKeepsOtherRuns(target: FileName, expected: [FileName]) {
        var selection = Selection()
        selection.select(a)
        selection.toggle(c, in: fiveRows)
        selection.extend(to: target, in: fiveRows)
        #expect(selection == Selection(names: Set(expected), anchor: c))
    }

    @Test("A run that has joined the anchor's run goes with it")
    func extendReplacesTheJoinedRun() {
        var selection = Selection(names: [a, b, c], anchor: c)
        selection.extend(to: e, in: fiveRows)
        #expect(selection == Selection(names: [c, d, e], anchor: c))
    }

    @Test(
        "Without a selected anchor, extend starts at the last selected row", arguments: [nil, gone, d] as [FileName?])
    func extendWithoutAnchor(anchor: FileName?) {
        var selection = Selection(names: [a, b], anchor: anchor, focusRow: e)
        selection.extend(to: c, in: fiveRows)
        #expect(selection == Selection(names: [b, c], anchor: b))
    }

    @Test("With no listed row selected, extend starts at the first row", arguments: [[], [gone]] as [Set<FileName>])
    func extendWithoutSelection(names: Set<FileName>) {
        var selection = Selection(names: names, anchor: gone)
        selection.extend(to: c, in: rows)
        #expect(selection == Selection(names: [a, b, c], anchor: a))
    }

    @Test("Extend drops the names that are not listed")
    func extendDropsUnlisted() {
        var selection = Selection(names: [a, gone], anchor: a)
        selection.extend(to: c, in: rows)
        #expect(selection.names == [a, b, c])
    }

    @Test("Extend to a name that is not listed does nothing", arguments: [nil, a, gone])
    func extendToUnlisted(anchor: FileName?) {
        let before = Selection(names: [a, b], anchor: anchor, focusRow: b)
        var selection = before
        selection.extend(to: e, in: rows)
        #expect(selection == before)
    }

    @Test("⇧-arrows move the end of the run that is not the anchor, and stop at both ends of the list")
    func extendByOne() {
        var selection = Selection()
        selection.select(b)
        func step(_ direction: Selection.Direction, _ names: Set<FileName>, _ end: FileName) {
            #expect(selection.extend(direction, in: rows) == end)
            #expect(selection == Selection(names: names, anchor: b))
        }
        step(.down, [b, c], c)
        step(.down, [b, c, d], d)
        step(.down, [b, c, d], d)
        step(.up, [b, c], c)
        step(.up, [b], b)
        step(.up, [a, b], a)
        step(.up, [a, b], a)
        step(.down, [b], b)
    }

    @Test("⇧-arrow with no row selected selects the first or the last row", arguments: [[], [gone]] as [Set<FileName>])
    func extendByOneFromNothing(names: Set<FileName>) {
        var selection = Selection(names: names)
        #expect(selection.extend(.down, in: rows) == a)
        #expect(selection == Selection(names: [a], anchor: a))
        selection = Selection(names: names)
        #expect(selection.extend(.up, in: rows) == d)
        #expect(selection == Selection(names: [d], anchor: d))
        #expect(selection.extend(.up, in: [FileName]()) == nil)
        #expect(selection == Selection(names: [d], anchor: d))
    }

    @Test("⇧-arrow without an anchor starts at the last selected row, and keeps the rows selected elsewhere")
    func extendByOneWithoutAnchor() {
        var selection = Selection(names: [a, d])
        #expect(selection.extend(.down, in: fiveRows) == e)
        #expect(selection == Selection(names: [a, d, e], anchor: d))
    }

    @Test(
        "An arrow goes on from the end of the run that is not the anchor, and stops at both ends of the list",
        arguments: [
            ([], nil, a, e), ([gone], gone, a, e),
            ([c], c, d, b), ([a], a, b, a), ([e], e, e, d),
            ([b, c, d], b, e, c),  // extended down
            ([b, c, d], d, c, a),  // extended up
            ([b, c, d], c, e, a),  // joined on both sides
            ([a, d], d, e, c), ([a, d], a, b, a), ([a, d], nil, e, c),
        ] as [([FileName], FileName?, FileName, FileName)])
    func move(names: [FileName], anchor: FileName?, down: FileName, up: FileName) {
        for (direction, target) in [(Selection.Direction.down, down), (.up, up)] {
            var selection = Selection(names: Set(names), anchor: anchor, focusRow: b)
            #expect(selection.move(direction, in: fiveRows) == target)
            #expect(selection == Selection(names: [target], anchor: target))
        }
        var selection = Selection(names: Set(names), anchor: anchor)
        #expect(selection.move(.down, in: [FileName]()) == nil)
        #expect(selection == Selection(names: Set(names), anchor: anchor))
    }

    @Test("Select All makes the first row the anchor and clears the focus row")
    func selectAll() {
        var selection = Selection(names: [gone], anchor: c, focusRow: b)
        selection.selectAll(in: rows)
        #expect(selection == Selection(names: Set(rows), anchor: a))

        // The folder just left is selected before its row has arrived.
        selection = Selection(names: [gone], anchor: gone)
        selection.selectAll(in: [FileName]())
        #expect(selection == Selection(names: [gone], anchor: gone))
    }

    @Test("Toggling a focus row that is no longer listed does nothing")
    func toggleUnlistedFocusRow() {
        var selection = Selection(names: [a], anchor: a, focusRow: gone)
        selection.toggleFocusRow(in: rows)
        #expect(selection == Selection(names: [a], anchor: a, focusRow: gone))
    }

    @Test("Toggle adds and removes one name and keeps the others; adding moves the anchor to it")
    func toggle() {
        var selection = Selection()
        selection.select(a)
        selection.toggle(c, in: rows)
        #expect(selection == Selection(names: [a, c], anchor: c))

        selection.toggle(a, in: rows)
        #expect(selection == Selection(names: [c], anchor: c))
    }

    @Test(
        "Switching a row off moves the anchor to the next selected row, else to the one before",
        arguments: [(a, [c, e], c), (c, [a, e], e), (e, [a, c], c)])
    func toggleOff(name: FileName, left: [FileName], anchor: FileName) {
        var selection = Selection(names: [a, c, e], anchor: a)
        selection.toggle(name, in: fiveRows)
        #expect(selection == Selection(names: Set(left), anchor: anchor))
    }

    @Test("Switching the only selected row off leaves no anchor")
    func toggleOffTheOnlyRow() {
        var selection = Selection()
        selection.select(b)
        selection.toggle(b, in: rows)
        #expect(selection == Selection())
    }

    @Test("Toggle leaves the focus row alone")
    func toggleKeepsFocusRow() {
        var selection = Selection(names: [a], anchor: a, focusRow: c)
        selection.toggle(b, in: rows)
        #expect(selection == Selection(names: [a, b], anchor: b, focusRow: c))
    }

    @Test("Extend after toggle starts from the toggled row")
    func extendAfterToggle() {
        var selection = Selection()
        selection.select(a)
        selection.toggle(c, in: rows)
        selection.extend(to: d, in: rows)
        #expect(selection.names == [a, c, d])
    }

    @Test("Extend after toggling a row off starts from the next selected row")
    func extendAfterToggleOff() {
        var selection = Selection(names: [a, b, d], anchor: d)
        selection.toggle(b, in: rows)
        #expect(selection == Selection(names: [a, d], anchor: d))
        selection.extend(to: c, in: rows)
        #expect(selection == Selection(names: [a, c, d], anchor: d))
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
        selection.toggleFocusRow(in: rows)
        #expect(selection == Selection(names: [a, c], anchor: c, focusRow: c))

        selection.toggleFocusRow(in: rows)
        #expect(selection == Selection(names: [a], anchor: a, focusRow: c))
    }

    @Test("Toggling an unused focus row does nothing")
    func toggleUnusedFocusRow() {
        var selection = Selection()
        selection.select(a)
        selection.toggleFocusRow(in: rows)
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
