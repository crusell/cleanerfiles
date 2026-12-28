import AppCore
import Foundation
import Observation
import TestSupport
import Testing
import VFS

/// The four ways a tab changes its folder.
enum TabMove: CaseIterable, Sendable {
    case navigate, back, forward, enclosingFolder
}

extension TabModel {
    fileprivate func make(_ move: TabMove) throws {
        switch move {
        case .navigate: navigate(to: try AppCoreTests.location("c", "d"))
        case .back: goBack()
        case .forward: goForward()
        case .enclosingFolder: goToEnclosingFolder()
        }
    }
}

/// Reads the tab at every property change, as a view does that is called in the middle of a navigation.
@MainActor private final class TabObserver {
    private(set) var seen: [(location: Location, entryCount: Int)] = []
    private let tab: TabModel

    init(_ tab: TabModel) {
        self.tab = tab
        observe()
    }

    private func observe() {
        withObservationTracking {
            _ = (tab.location, tab.history, tab.selection, tab.scrollAnchor, tab.filter)
        } onChange: { [weak self] in
            // Called before the property gets its new value, with everything that was set earlier already in place.
            MainActor.assumeIsolated {
                guard let self else { return }
                self.seen.append((self.tab.location, self.tab.listing.entries.count))
                self.observe()
            }
        }
    }
}

/// The first update that matches, with the names that it shows.
@MainActor private func shownNames(
    _ changes: AsyncStream<ListingUpdate>, where isMet: (ListingUpdate) -> Bool
) async throws -> [String] {
    var match: ListingUpdate?
    for await update in changes where isMet(update) {
        match = update
        break
    }
    let rows = try #require(match, "The stream has ended").rows
    return rows.order.map { rows.entries[Int($0)].name.display }
}

/// A tab in /a/b with /a behind it and /c ahead of it, in the middle of listing its folder: one of two files is shown and
/// the reader waits for the other.
@MainActor private func tabWithListingInFlight() async throws -> (tab: TabModel, files: ListingFileSystem) {
    let base = InMemoryFileSystem(listBatchSize: 1)
    try await base.createDirectory(location("a").path)
    try await base.createDirectory(location("a", "b").path)
    try await base.writeFile(location("a", "b", "x").path, Data())
    try await base.writeFile(location("a", "b", "y").path, Data())
    let files = ListingFileSystem(base)

    let tab = TabModel(location: try location("a"), listing: ListingModel(clock: ManualClock()))
    tab.navigate(to: try location("a", "b"))
    tab.navigate(to: try location("c"))
    tab.goBack()

    let changes = tab.listing.changes
    tab.listing.list(tab.location.path, on: files)
    files.release()
    _ = try await shownNames(changes) { $0.state == .partial(count: 1) }
    await files.waitUntilAsked(forBatch: 2)
    return (tab, files)
}

extension Unit_App_ListingModel {
    // MARK: - The listing of a tab

    @Test("Navigation cancels the stream in flight and leaves the listing idle", arguments: TabMove.allCases)
    func navigationCancels(_ move: TabMove) async throws {
        let (tab, files) = try await tabWithListingInFlight()
        let left = tab.location

        try tab.make(move)
        await files.waitUntilCancelled()
        #expect(tab.location != left)
        #expect(tab.listing.state == .idle)
        #expect(tab.listing.entries.isEmpty && tab.listing.order.isEmpty)
        #expect(files.listCount == 1, "Whoever shows the tab lists the new folder")
    }

    @Test("An observer never sees the new location with the rows of the old folder", arguments: TabMove.allCases)
    func observedNavigation(_ move: TabMove) async throws {
        let (tab, _) = try await tabWithListingInFlight()
        let left = tab.location
        // These change after the location does, so the observer is called when the new location is in place.
        tab.selection = Selection(names: [name("x")], anchor: name("x"))
        tab.scrollAnchor = name("x")
        tab.filter = "x"
        let observer = TabObserver(tab)

        try tab.make(move)
        let arrived = observer.seen.filter { $0.location != left }
        #expect(!arrived.isEmpty)
        #expect(arrived.allSatisfy { $0.entryCount == 0 })
    }

    @Test("Navigation clears the filter and keeps the sort", arguments: TabMove.allCases)
    func navigationClearsFilter(_ move: TabMove) async throws {
        let (tab, _) = try await tabWithListingInFlight()
        tab.sort = AppCore.SortDescriptor(key: .size, ascending: false)
        tab.foldersFirst = false
        tab.filter = "x"

        try tab.make(move)
        #expect(tab.filter == nil)
        #expect(
            tab.listing.arrangement
                == ListingArrangement(
                    sort: AppCore.SortDescriptor(key: .size, ascending: false), foldersFirst: false))
    }

    @Test("Sort, folders first and filter on the tab change the rows without another listing")
    func tabArrangement() async throws {
        let base = InMemoryFileSystem()
        try await base.writeFile(location("a").path, Data())
        try await base.writeFile(location("bbb").path, Data())
        try await base.createDirectory(location("cc").path)
        let files = ListingFileSystem(base)
        files.release(2)
        let tab = TabModel(location: try location(), listing: ListingModel(clock: ManualClock()))
        var changes = tab.listing.changes
        tab.listing.list(tab.location.path, on: files)
        #expect(try await shownNames(changes) { $0.state == .loaded } == ["cc", "a", "bbb"])

        changes = tab.listing.changes
        tab.sort = AppCore.SortDescriptor(key: .name, ascending: false)
        #expect(try await shownNames(changes) { $0.change == .reset } == ["cc", "bbb", "a"])

        changes = tab.listing.changes
        tab.foldersFirst = false
        tab.sort = AppCore.SortDescriptor()
        #expect(try await shownNames(changes) { $0.change == .reset } == ["a", "bbb", "cc"])

        changes = tab.listing.changes
        tab.filter = "b"
        #expect(try await shownNames(changes) { $0.change == .reset } == ["bbb"])

        changes = tab.listing.changes
        tab.filter = nil
        #expect(try await shownNames(changes) { $0.change == .reset } == ["a", "bbb", "cc"])
        #expect(files.listCount == 1)
    }
}
