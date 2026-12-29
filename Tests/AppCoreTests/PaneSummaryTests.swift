import AppCore
import TestSupport
import Testing
import VFS

private func entry(_ text: String, _ kind: Entry.Kind = .file, size: UInt64? = nil) -> Entry {
    Entry(name: name(text), kind: kind, size: size, isHidden: text.hasPrefix("."), backendSpecific: [:])
}

@Suite(.tags(.unit, .app))
struct Unit_App_PaneSummary {
    private func measure(_ entries: [Entry], selected: [String]) async -> (count: Int, size: UInt64?) {
        await ListingContents().appending(entries).contents.rows.measure(Set(selected.map(name)))
    }

    @Test("Only selected items that are shown are counted and summed: no hidden ones and none that are gone")
    func shownNames() async {
        let entries = [entry("a", size: 1), entry("b", size: 2), entry("c", size: 4), entry(".hidden", size: 8)]
        let (count, size) = await measure(entries, selected: ["a", "c", ".hidden", "gone"])
        #expect(count == 2)
        #expect(size == 5)
    }

    @Test("A folder without a size is counted and adds nothing")
    func folders() async {
        let entries = [entry("folder", .directory), entry("a", size: 5), entry("empty", size: 0)]
        let (count, size) = await measure(entries, selected: ["folder", "a", "empty"])
        #expect(count == 3)
        #expect(size == 5)
    }

    @Test("The size is unknown when no selected item has one")
    func unknownSizes() async {
        let entries = [entry("folder", .directory), entry("other", .directory), entry("a", size: 5)]
        let (count, size) = await measure(entries, selected: ["folder", "other"])
        #expect(count == 2)
        #expect(size == nil)

        let none = await measure(entries, selected: [])
        #expect(none.count == 0)
        #expect(none.size == nil)
    }

    @Test("A sum above UInt64.max stays at UInt64.max")
    func overflow() async {
        let entries = [entry("a", size: .max), entry("b", size: .max), entry("c", size: 1)]
        let (count, size) = await measure(entries, selected: ["a", "b", "c"])
        #expect(count == 3)
        #expect(size == .max)
    }

    @Test("A summary starts as a pane that is loading")
    func defaults() {
        let summary = PaneSummary()
        #expect(summary.state == .loading)
        #expect(summary.itemCount == 0)
        #expect(summary.selectedCount == 0)
        #expect(summary.selectedSize == nil)
        #expect(summary.freeSpace == nil)
        #expect(summary.note == nil)
    }
}
