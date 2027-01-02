import Observation
import VFS

/// What Paste would do, and which items are cut (ui.md section 4.6). One for the app.
@MainActor @Observable public final class PasteboardModel {
    /// Items that Cut has put on the pasteboard, for as long as nothing else is there.
    struct CutItems {
        let changeCount: Int
        let locations: Set<Location>
    }

    public private(set) var canPaste = false
    private var held: CutItems?
    /// At the last look.
    @ObservationIgnored private var changeCount: Int?
    /// What this app has put there, for as long as nothing else is: Paste then need not decode every item.
    @ObservationIgnored private var written: [DropSource]?
    /// The items whose rows are dimmed.
    package var cut: Set<Location> { held?.locations ?? [] }
    /// Set when our session begins, nil when it ends.
    @ObservationIgnored package var ownDrag: OwnDrag?
    /// nil where there is none, and then no command uses it.
    @ObservationIgnored let pasteboard: (any FilePasteboard)?

    public init(_ pasteboard: (any FilePasteboard)? = nil) {
        self.pasteboard = pasteboard
        refresh()
    }

    /// The items of a drag whose pasteboard has this change count, if it is our own. One of an earlier change would move the
    /// wrong files.
    package func ownSources(changeCount: Int) -> [DropSource]? {
        ownDrag.flatMap { $0.changeCount == changeCount ? $0.sources : nil }
    }

    /// To be called when the pasteboard can have changed: the system tells nobody.
    public func refresh() {
        guard let pasteboard else { return }
        let now = pasteboard.changeCount
        if now != changeCount {
            changeCount = now
            written = nil
            clearCut()
        } else if canPaste {
            return
        }
        // Without files it is asked again: another app changes the count first and then puts them there.
        let hasFiles = pasteboard.hasFiles
        if canPaste != hasFiles { canPaste = hasFiles }
    }

    package func clearCut() {
        if held != nil { held = nil }
    }

    func write(_ items: [DraggedLocation], isCut: Bool) {
        guard let pasteboard else { return }
        let count = pasteboard.write(items)
        refresh()
        // Another app can have been quicker.
        guard changeCount == count else { return }
        written = items.map { .location($0.location) }
        if isCut { held = CutItems(changeCount: count, locations: Set(items.map(\.location))) }
    }

    func write(text: String) {
        pasteboard?.write(text: text)
        refresh()
    }

    /// The items on the pasteboard, and the cut if they are its items. That is over then, so that nobody moves them
    /// twice.
    func take() -> (sources: [DropSource], cut: CutItems?) {
        refresh()
        let sources = written ?? pasteboard?.sources() ?? []
        // If the pasteboard has not changed while it was read, these are the items that were cut.
        refresh()
        defer { clearCut() }
        return (sources, held)
    }

    /// Nothing was moved after all.
    func giveBack(_ cut: CutItems) {
        if held == nil, pasteboard?.changeCount == cut.changeCount { held = cut }
    }
}
