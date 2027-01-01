import AppCore
import AppKit
import Observation
import PaneUI
import VFS

/// The drags over the favourites of one sidebar, and the folders that are dropped between them (ui.md sections 4.3 to
/// 4.5 and 5). It decides, and `FileCommandsModel` submits the job. No promised files.
@MainActor @Observable final class SidebarDrops {
    /// The favourite that would take the drop, for its highlight.
    private(set) var target: SidebarItem.ID?

    /// One drag, kept after its end: SwiftUI can hand over the drop later.
    private struct Drag {
        let session: AnyHashable
        let sources: [DropSource]
        /// Ours, and then the operation mask of the system is of no interest.
        let isOwn: Bool
        /// Of the last hover: the keys may be up by the time the drop is handed over.
        var choice: OperationChoice?
        var isOver = false
    }

    @ObservationIgnored private var drag: Drag?
    /// The favourite that waits to spring open.
    @ObservationIgnored private var hovered: SidebarItem.ID?
    @ObservationIgnored private var eventMonitor: Any?
    @ObservationIgnored private let dragPasteboard: () -> any FilePasteboard
    /// Replaced by tests, which must not depend on the keys and buttons that somebody holds down.
    @ObservationIgnored var modifierFlags: () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags }
    @ObservationIgnored var pressedMouseButtons: () -> Int = { NSEvent.pressedMouseButtons }

    init(_ dragPasteboard: @escaping () -> any FilePasteboard = { SystemPasteboard(NSPasteboard(name: .drag)) }) {
        self.dragPasteboard = dragPasteboard
    }

    isolated deinit { stopWatching() }

    /// For every movement over a favourite. Returns what the drop would do, and nil when it is refused. `mask` is what the
    /// source of another app allows.
    func update(
        session: AnyHashable, over item: SidebarItem, mask: Set<FileOperation>, in window: MainWindow
    ) -> FileOperation? {
        if drag?.session == session, drag?.isOver == true { return nil }
        guard !item.isMissing, let folder = item.location else {
            hover(nil, session: session, in: window)
            return nil
        }
        var drag = drag(of: session, in: window)
        drag.choice = choice
        self.drag = drag
        window.model.fileCommands.prepareDrop(in: folder)
        let answer = answer(for: drag, mask: mask, in: folder, window)
        switch answer {
        case .failure(.intoItself), .failure(.notAvailable): hover(nil, session: session, in: window)
        default: hover(item.id, session: session, in: window)
        }
        let operation = try? answer.get()
        let new = operation == nil ? nil : item.id
        if target != new { target = new }
        return operation
    }

    /// The drag has left this favourite, and may come back.
    func leave(_ id: SidebarItem.ID, in window: MainWindow) {
        if target == id { target = nil }
        guard hovered == id else { return }
        hovered = nil
        window.model.springLoading.hover(nil) {}
    }

    /// The drop. The task ends when the job has been submitted or the user has been told why not; nil when the drop is
    /// refused.
    @discardableResult func perform(
        session: AnyHashable, on item: SidebarItem, mask: Set<FileOperation>, in window: MainWindow
    ) -> Task<Void, Never>? {
        defer { ended(in: window) }
        guard !item.isMissing, let stored = item.location else { return nil }
        let drag = drag(of: session, in: window)
        guard case .success = answer(for: drag, mask: mask, in: stored, window) else { return nil }
        let (sources, allowed, choice) = (drag.sources, allowed(for: drag, mask), drag.choice ?? self.choice)
        return Task {
            // A folder that has gone since is still asked for, and the drop says what is the matter.
            let folder = await window.favouriteFolder(item.id) ?? stored
            await window.model.fileCommands.drop(sources, allowed: allowed, choice: choice, in: folder).value
        }
    }

    /// The drag is over, by drop or cancel. Can be called more than once.
    func ended(in window: MainWindow) {
        drag?.isOver = true
        hovered = nil
        if target != nil { target = nil }
        stopWatching()
        window.model.fileCommands.forgetHover()
        window.model.springLoading.end()
    }

    /// Folders dropped between the favourites. `addFavourite` leaves out what is no folder, or a favourite already.
    @discardableResult func add(_ urls: [URL], to sidebar: SidebarModel) -> Task<Void, Never> {
        Task {
            for url in urls {
                if let location = await Self.location(of: url) { await sidebar.addFavourite(location) }
            }
        }
    }

    /// Off the main actor, because the path of a file reference is looked up on the disk.
    @concurrent private static func location(of url: URL) async -> Location? {
        guard url.isFileURL, let path = (url as NSURL).filePathURL,
            case .location(let location) = DropSource(fileURL: path.absoluteString)
        else { return nil }
        return location
    }

    // MARK: - The drag

    /// Reads the pasteboard once for each drag, and not for our own.
    private func drag(of session: AnyHashable, in window: MainWindow) -> Drag {
        if let drag, drag.session == session { return drag }
        window.model.fileCommands.forgetHover()
        let pasteboard = dragPasteboard()
        let new: Drag
        // An own drag of an earlier change of the pasteboard would move the wrong files.
        if let own = window.model.pasteboard.ownDrag, own.changeCount == pasteboard.changeCount {
            new = Drag(session: session, sources: own.sources, isOwn: true)
        } else {
            new = Drag(session: session, sources: pasteboard.sources(), isOwn: false)
        }
        drag = new
        return new
    }

    private var choice: OperationChoice {
        let flags = modifierFlags()
        return OperationChoice(
            option: flags.contains(.option), command: flags.contains(.command), control: flags.contains(.control))
    }

    private func allowed(for drag: Drag, _ mask: Set<FileOperation>) -> Set<FileOperation> {
        drag.isOwn ? [.move, .copy, .link] : mask
    }

    private func answer(
        for drag: Drag, mask: Set<FileOperation>, in folder: Location, _ window: MainWindow
    ) -> Result<FileOperation, DropRefusal> {
        window.model.fileCommands.operation(
            for: drag.sources, allowed: allowed(for: drag, mask), choice: drag.choice ?? choice, in: folder)
    }

    // MARK: - Spring-loading

    private func hover(_ id: SidebarItem.ID?, session: AnyHashable, in window: MainWindow) {
        hovered = id
        window.model.springLoading.hover(id.map { AnyHashable($0) }) { [weak self, weak window] in
            guard let id, let window else { return }
            self?.open(id, session: session, in: window)
        }
    }

    private func open(_ id: SidebarItem.ID, session: AnyHashable, in window: MainWindow) {
        Task {
            // The drag can have ended or moved on meanwhile, and then the tab would stay away.
            guard let location = await window.favouriteFolder(id), drag?.session == session, drag?.isOver == false,
                hovered == id
            else { return }
            window.model.springLoading.navigate(
                window.model.pane(window.model.activePane).currentTab, to: location)
            watchForEnd(window)
        }
    }

    /// Nobody tells a row of the end of a drag that has left it. Events come again then.
    private func watchForEnd(_ window: MainWindow) {
        guard eventMonitor == nil, window.model.springLoading.isAway else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .any) { [weak self, weak window] event in
            if let self, let window, pressedMouseButtons() == 0 { ended(in: window) }
            return event
        }
    }

    private func stopWatching() {
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        eventMonitor = nil
    }
}
