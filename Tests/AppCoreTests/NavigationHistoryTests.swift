import AppCore
import Foundation
import Observation
import Synchronization
import TestSupport
import Testing
import VFS

/// An entry with all three fields set, different for every `index`.
private func entry(_ index: Int) throws -> HistoryEntry {
    let row = name("row\(index)")
    return HistoryEntry(
        location: try location("folder\(index)"),
        scrollAnchor: row,
        selection: Selection(names: [row], anchor: row, focusRow: row)
    )
}

/// Gives the tab a scroll anchor and a selection that name `text`.
@MainActor private func mark(_ tab: TabModel, _ text: String) {
    tab.scrollAnchor = name("top of \(text)")
    tab.selection = Selection(names: [name(text), name("other")], anchor: name(text), focusRow: name("other"))
}

@MainActor private func state(of tab: TabModel) -> HistoryEntry {
    HistoryEntry(location: tab.location, scrollAnchor: tab.scrollAnchor, selection: tab.selection)
}

@Suite(.tags(.unit, .app))
struct Unit_App_NavigationHistory {
    @Test("Push clears the forward stack")
    func pushClearsForward() throws {
        var history = NavigationHistory()
        history.push(try entry(0))
        _ = history.goBack(from: try entry(1))
        #expect(history.forward.count == 1)

        history.push(try entry(2))
        #expect(history.forward.isEmpty)
        #expect(history.back == [try entry(2)])
    }

    @Test("Back and Forward return the exact entry")
    func backAndForward() throws {
        var history = NavigationHistory()
        history.push(try entry(0))

        #expect(history.goBack(from: try entry(1)) == (try entry(0)))
        #expect(history.back.isEmpty)
        #expect(history.forward == [try entry(1)])

        #expect(history.goForward(from: try entry(0)) == (try entry(1)))
        #expect(history.back == [try entry(0)])
        #expect(history.forward.isEmpty)
    }

    @Test("An empty stack gives nil and changes nothing")
    func emptyStacks() throws {
        var history = NavigationHistory()
        #expect(history.goBack(from: try entry(0)) == nil)
        #expect(history.goForward(from: try entry(0)) == nil)
        #expect(history == NavigationHistory())

        history.push(try entry(0))
        let before = history
        #expect(history.goForward(from: try entry(1)) == nil)
        #expect(history == before)
    }

    @Test("Each stack holds at most 100 entries")
    func cap() throws {
        #expect(NavigationHistory.limit == 100)
        var history = NavigationHistory()
        for index in 0...100 {
            history.push(try entry(index))
        }
        #expect(history.back.count == 100)
        #expect(history.back.first == (try entry(1)))

        var current = try entry(101)
        for _ in 0..<100 {
            let previous = history.goBack(from: current)
            current = try #require(previous)
        }
        #expect(current == (try entry(1)))
        #expect(history.back.isEmpty)
        #expect(history.forward.count == 100)

        for index in 2...101 {
            let next = history.goForward(from: current)
            current = try #require(next)
            #expect(current == (try entry(index)))
        }
        #expect(history.forward.isEmpty)
        #expect(history.back.count == 100)
    }

    @MainActor @Test("A tab keeps 100 entries each way and visits them in order")
    func tabCap() throws {
        let visited = try (0...101).map { try location("folder\($0)") }
        let tab = TabModel(location: visited[0])
        for next in visited.dropFirst() {
            tab.navigate(to: next)
        }
        #expect(tab.history.back.count == 100)
        #expect(tab.history.back.first?.location == visited[1])

        for expected in visited[1...100].reversed() {
            tab.goBack()
            #expect(tab.location == expected)
        }
        #expect(tab.history.back.isEmpty)
        #expect(tab.history.forward.count == 100)

        for expected in visited[2...101] {
            tab.goForward()
            #expect(tab.location == expected)
        }
        #expect(tab.history.forward.isEmpty)
    }

    @MainActor @Test("Back and Forward with nowhere to go do not tell observers of the history")
    func tabNowhereToGo() throws {
        let tab = TabModel(location: try location("only"))
        let isTold = Mutex(false)
        withObservationTracking {
            _ = tab.history
        } onChange: {
            isTold.withLock { $0 = true }
        }
        tab.goBack()
        tab.goForward()
        #expect(!isTold.withLock { $0 })
        tab.navigate(to: try location("next"))
        #expect(isTold.withLock { $0 })
    }

    @MainActor @Test("Navigation clears the scroll anchor and selection; Back and Forward restore all three")
    func tabRestores() throws {
        let tab = TabModel(location: try location("first"))
        mark(tab, "a")
        let first = state(of: tab)

        tab.navigate(to: try location("second"))
        #expect(state(of: tab) == HistoryEntry(location: try location("second")))
        mark(tab, "b")
        let second = state(of: tab)

        tab.goBack()
        #expect(state(of: tab) == first)
        tab.goForward()
        #expect(state(of: tab) == second)
    }

    @MainActor @Test("Navigating after Back clears the forward stack")
    func tabNavigationClearsForward() throws {
        let tab = TabModel(location: try location("first"))
        tab.navigate(to: try location("second"))
        tab.goBack()
        #expect(tab.history.forward.count == 1)

        tab.navigate(to: try location("third"))
        #expect(tab.history.forward.isEmpty)
        #expect(tab.history.back.map(\.location) == [try location("first")])
    }

    @MainActor @Test("Back and Forward change nothing when there is nowhere to go")
    func tabEmptyStacks() throws {
        let tab = TabModel(location: try location("only"))
        mark(tab, "a")
        let before = state(of: tab)

        tab.goBack()
        tab.goForward()
        #expect(state(of: tab) == before)
        #expect(tab.history == NavigationHistory())
    }

    @MainActor @Test("Navigating to the current location adds an entry")
    func tabSameLocation() throws {
        let tab = TabModel(location: try location("here"))
        tab.navigate(to: tab.location)
        #expect(tab.history.back.map(\.location) == [try location("here")])
    }

    @MainActor @Test("The enclosing folder selects the folder just left")
    func enclosingFolder() throws {
        let server = FileSystemID.connection(UUID())
        let tab = TabModel(location: try location("home", "docs", in: server))
        mark(tab, "a")
        let before = state(of: tab)

        tab.goToEnclosingFolder()
        #expect(tab.location == (try location("home", in: server)))
        #expect(tab.selection == Selection(names: [name("docs")], anchor: name("docs")))
        #expect(tab.scrollAnchor == nil)
        #expect(tab.history.back == [before])
    }

    @MainActor @Test("The root of a file system has no enclosing folder")
    func enclosingFolderAtRoot() throws {
        let archive = FileSystemID.archive(container: try location("files.zip"))
        for root in [try location(), try location(in: archive)] {
            let tab = TabModel(location: root)
            mark(tab, "a")
            let before = state(of: tab)

            tab.goToEnclosingFolder()
            #expect(state(of: tab) == before)
            #expect(tab.history == NavigationHistory())
        }
    }
}
