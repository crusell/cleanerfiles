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

    /// To be called when the pasteboard can have changed: the system tells nobody.
    public func refresh() {
        guard let pasteboard else { return }
        let hasFiles = pasteboard.hasFiles
        if canPaste != hasFiles { canPaste = hasFiles }
        if let held, held.changeCount != pasteboard.changeCount { clearCut() }
    }

    package func clearCut() {
        if held != nil { held = nil }
    }

    func write(_ items: [DraggedLocation], isCut: Bool) {
        guard let pasteboard else { return }
        let changeCount = pasteboard.write(items)
        held = isCut ? CutItems(changeCount: changeCount, locations: Set(items.map(\.location))) : nil
        refresh()
    }

    func write(text: String) {
        pasteboard?.write(text: text)
        refresh()
    }

    /// The items on the pasteboard, and the cut if they are its items. That is over then, so that nobody moves them
    /// twice.
    func take() -> (sources: [DropSource], cut: CutItems?) {
        // Read first: if the pasteboard has not changed after that, these are the items that were cut.
        let sources = pasteboard?.sources() ?? []
        refresh()
        defer { clearCut() }
        return (sources, held)
    }

    /// Nothing was moved after all.
    func giveBack(_ cut: CutItems) {
        if held == nil, pasteboard?.changeCount == cut.changeCount { held = cut }
    }
}
