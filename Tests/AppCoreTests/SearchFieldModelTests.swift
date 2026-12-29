import TestSupport
import Testing
import VFS

@testable import AppCore

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_SearchFieldModel {
    private let pane: SearchPane
    private let clock = ManualClock()
    private let field: SearchFieldModel
    private let focused = Recorder<Void>()

    init() async throws {
        pane = try await SearchPane()
        field = SearchFieldModel(window: pane.window, clock: clock)
        pane.window.onFocusFileView = { [focused] in focused.append(()) }
    }

    /// Lets everything run that waits for the main actor now.
    private func mainActorTurns() async {
        for _ in 0..<20 { await Task {}.value }
    }

    /// Types `text` and lets the pause pass.
    private func searches(_ text: String) async throws {
        field.type(text)
        await clock.waitForSleeper()
        clock.advance(by: .milliseconds(200))
        try await observed({ [tab = pane.tab] in tab.search?.text }, where: { $0 == text })
    }

    /// Whether nothing is searched for once a waiting text would have been due.
    private func staysQuiet() async {
        clock.advance(by: .seconds(1))
        await mainActorTurns()
        #expect(pane.window.panes.first.tabs.allSatisfy { $0.search == nil })
        #expect(pane.window.panes.second.currentTab.search == nil)
    }

    @Test("Several keystrokes make one search, 200 ms after the last")
    func pause() async throws {
        field.type("r")
        await clock.waitForSleeper()
        clock.advance(by: .milliseconds(150))
        field.type("re")
        await clock.waitForSleeper()
        clock.advance(by: .milliseconds(199))
        await mainActorTurns()
        #expect(field.text == "re")
        #expect(pane.tab.search == nil)
        clock.advance(by: .milliseconds(1))
        #expect(try await pane.search.run(1).request.subject == .name("re", below: try path("a")))
        await mainActorTurns()
        #expect(field.text == "re", "The visit of its own search resets nothing")
        #expect(pane.search.runs.values.count == 1)
    }

    @Test("Return searches at once, and an empty text ends the search at once")
    func submitAndEmpty() async throws {
        field.type("e")
        field.submit()
        #expect(pane.tab.search?.text == "e")
        // The next keystroke, before anybody has seen that the search raised the visit.
        field.type("ex")
        await mainActorTurns()
        #expect(field.text == "ex")
        field.type("")
        #expect(pane.tab.search == nil)
        await mainActorTurns()
        #expect(field.text == "")
        await staysQuiet()
    }

    @Test("A text that is typed and deleted again leaves the items of a tag")
    func deletedOverTag() async throws {
        pane.tab.showItems(taggedWith: "Red")
        field.type("e")
        field.type("")
        clock.advance(by: .seconds(1))
        await mainActorTurns()
        #expect(field.text == "")
        #expect(pane.tab.search?.subject == .tag("Red"))
    }

    @Test("Esc ends the search and moves the focus to the file view")
    func cancel() async throws {
        try await searches("e")
        field.type("ex")
        field.cancel()
        #expect(field.text == "")
        #expect(focused.values.count == 1)
        await staysQuiet()
    }

    @Test("Arrow down searches a waiting text at once and moves the focus to the file view")
    func moveDown() async throws {
        field.moveDown()
        #expect(focused.values.count == 1)
        #expect(pane.tab.search == nil)
        field.type("e")
        field.moveDown()
        #expect(pane.tab.search?.text == "e")
        #expect(focused.values.count == 2)
    }

    @Test("A waiting text is dropped on another tab and on another pane", arguments: [true, false])
    func droppedOnAnotherTab(isNewTab: Bool) async throws {
        field.type("abc")
        await clock.waitForSleeper()
        if isNewTab { pane.window.perform(.newTab) } else { pane.window.perform(.switchPane) }
        await mainActorTurns()
        await staysQuiet()
        #expect(field.text == "")
    }

    @Test("A waiting text is dropped when the tab goes elsewhere")
    func droppedOnNavigation() async throws {
        field.type("abc")
        await clock.waitForSleeper()
        pane.tab.navigate(to: try location("c"))
        await mainActorTurns()
        await staysQuiet()
        #expect(field.text == "")
    }

    @Test("The field shows the search of the active tab, and what ends it elsewhere")
    func textOfTheTab() async throws {
        try await searches("one")
        pane.window.perform(.newTab)
        try await observed({ [field] in field.text }, where: { $0 == "" })
        field.type("two")
        pane.window.pane(.first).selectTab(at: 0)
        try await observed({ [field] in field.text }, where: { $0 == "one" })

        // In This Folder the search ends without another visit.
        pane.tab.setSearchScope(.thisFolder)
        await mainActorTurns()
        #expect(field.text == "one")
        pane.window.perform(.filterInPane)
        try await observed({ [field] in field.text }, where: { $0 == "" })
    }

    @Test("The field takes text for a local folder and none for a server")
    func state() async throws {
        #expect(field.state == .enabled)
        pane.tab.navigate(to: Location(fileSystem: .connection(.init()), path: .root))
        #expect(field.state == .disabled(.searchIsLocalOnly))
        field.type("abc")
        field.submit()
        #expect(field.text == "")
        await staysQuiet()
    }
}
