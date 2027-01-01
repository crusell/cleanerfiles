import AppCore
import AppKit
import VFS

/// A place that a drag is over.
@MainActor struct DropTarget {
    /// Where the items would go.
    let folder: Location
    /// For spring-loading: another id is another place.
    let id: AnyHashable
    /// nil for a place that does not spring open.
    let open: (@MainActor () -> Void)?
}

/// The drags over one pane, whichever of its views they are over (ui.md sections 4.3 to 4.5). The views find the target,
/// this decides, and `FileCommandsModel` submits the job.
@MainActor package final class DropController {
    static let types: [NSPasteboard.PasteboardType] =
        [.cleanerLocation, .fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map { .init($0) }

    /// What is promised is nowhere yet. For the badge an item of which nothing is known stands for it.
    private static let promised = [DropSource.fileReference(URL(string: "file:///.file/id%3D0.0")!)]

    /// One drag, from when it first comes over the pane until it ends.
    private final class Drag {
        let sequenceNumber: Int
        /// Ours, and then the operation mask of the system is of no interest.
        let isOwn: Bool
        let sources: [DropSource]
        /// Of promised files, and only when there are no sources.
        let receivers: [any PromiseReceiving]
        let count: Int
        /// For the promised files, once it is ready.
        var staged: DropStaging.Folder?
        var isStagingAsked = false
        var canStage = true
        var isOver = false

        init(_ sequenceNumber: Int, isOwn: Bool, sources: [DropSource], receivers: [any PromiseReceiving] = []) {
            self.sequenceNumber = sequenceNumber
            self.isOwn = isOwn
            self.sources = sources
            self.receivers = receivers
            // How many files there will be is known only when they are asked for.
            count = receivers.isEmpty ? sources.count : receivers.reduce(0) { $0 + max(1, $1.fileTypes.count) }
        }
    }

    private let window: WindowModel
    let side: PaneSide
    /// Called with every change. nil when no drag is over a target.
    var onFeedback: ((DropFeedback?) -> Void)?

    /// Replaced by tests, which must not depend on the keys and buttons that somebody holds down.
    var modifierFlags: () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags }
    var pressedMouseButtons: () -> Int = { NSEvent.pressedMouseButtons }
    var promiseReceivers: (NSPasteboard) -> [any PromiseReceiving] = {
        $0.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] ?? []
    }

    private var drag: Drag?
    /// For tests: the folder that is ready for promised files.
    var stagedFolder: DropStaging.Folder? { drag?.staged }
    private var feedback: DropFeedback?
    /// While a tab is away: nobody tells every view that a drag has ended.
    private var eventMonitor: Any?

    init(window: WindowModel, side: PaneSide) {
        self.window = window
        self.side = side
    }

    isolated deinit { stopWatching() }

    // MARK: - For the views that a drag is over

    /// For every movement. Returns what the drop would do, and nothing when it is not allowed.
    func update(_ info: any NSDraggingInfo, over target: DropTarget?) -> NSDragOperation {
        guard let target else {
            exited()
            return []
        }
        let drag = drag(of: info)
        window.fileCommands.prepareDrop(in: target.folder)
        if !drag.receivers.isEmpty { makeStagingFolder(for: drag) }
        let answer = answer(for: drag, info, in: target.folder)
        let opens = target.open != nil && canOpen(target.folder, for: drag, answer)
        window.springLoading.hover(opens ? target.id : nil) { [weak self] in
            target.open?()
            self?.watchForEnd()
        }
        switch answer {
        case .success(let operation):
            // Only a forced move is one between two volumes.
            let isRefusedLater = operation == .move && window.fileCommands.hoverIsBetweenVolumes
            show(
                isRefusedLater
                    ? .moveNeedsOneVolume
                    : .accepted(operation, count: drag.count, folder: target.folder.path.name))
            return operation.dragOperation(allowedBy: drag.isOwn ? nil : info.draggingSourceOperationMask)
        case .failure(let refusal):
            show(.refused(refusal))
            return []
        }
    }

    /// Returns whether the drop was accepted. The items go to the folder of this target, also when spring-loading now takes
    /// the pane back.
    func perform(_ info: any NSDraggingInfo, on target: DropTarget?) -> Bool {
        defer { ended() }
        guard let folder = target?.folder else { return false }
        let drag = drag(of: info)
        guard case .success = answer(for: drag, info, in: folder) else { return false }
        guard drag.receivers.isEmpty else { return receive(drag, in: folder) }
        window.fileCommands.drop(drag.sources, allowed: allowed(for: drag, info), choice: choice, in: folder)
        return true
    }

    /// The drag is over no target now, and may come back.
    func exited() {
        window.springLoading.hover(nil) {}
        show(nil)
    }

    /// The drag is over, by drop or cancel. Can be called more than once.
    func ended() {
        forgetDrag()
        show(nil)
        stopWatching()
        window.springLoading.end()
    }

    // MARK: - For the views that a drag starts in

    func writer(for location: Location) -> DraggedItemWriter {
        DraggedItemWriter(DraggedLocation(location: location, window: window.id))
    }

    /// Hands the items over in the process, so that no pane of any window has to read them from the pasteboard.
    func began(_ locations: [Location], sequenceNumber: Int, changeCount: Int) {
        window.pasteboard.ownDrag = OwnDrag(
            sequenceNumber: sequenceNumber, changeCount: changeCount, sources: locations.map(DropSource.location))
    }

    func sourceEnded(sequenceNumber: Int) {
        if window.pasteboard.ownDrag?.sequenceNumber == sequenceNumber { window.pasteboard.ownDrag = nil }
        ended()
    }

    // MARK: - The drag

    /// Reads the pasteboard once for each drag, and never for our own.
    private func drag(of info: any NSDraggingInfo) -> Drag {
        let number = info.draggingSequenceNumber
        if let drag, drag.sequenceNumber == number { return drag }
        forgetDrag()
        let new: Drag
        if info.draggingSource != nil, let own = window.pasteboard.ownDrag, own.sequenceNumber == number {
            new = Drag(number, isOwn: true, sources: own.sources)
        } else {
            let pasteboard = info.draggingPasteboard
            let sources = SystemPasteboard(pasteboard).sources()
            new = Drag(
                number, isOwn: false, sources: sources, receivers: sources.isEmpty ? promiseReceivers(pasteboard) : [])
        }
        drag = new
        return new
    }

    private func forgetDrag() {
        window.fileCommands.forgetHover()
        guard let drag else { return }
        self.drag = nil
        drag.isOver = true
        if let folder = drag.staged, let staging = window.staging { Task { await staging.discard(folder) } }
    }

    private var choice: OperationChoice {
        let flags = modifierFlags()
        return OperationChoice(
            option: flags.contains(.option), command: flags.contains(.command), control: flags.contains(.control))
    }

    private func allowed(for drag: Drag, _ info: any NSDraggingInfo) -> Set<FileOperation> {
        if drag.isOwn { return [.move, .copy, .link] }
        let mask = info.draggingSourceOperationMask
        var allowed: Set<FileOperation> = []
        if mask.contains(.copy) { allowed.insert(.copy) }
        // With ⌘ the system leaves only this.
        if !mask.isDisjoint(with: [.move, .generic]) { allowed.insert(.move) }
        if mask.contains(.link) { allowed.insert(.link) }
        return allowed
    }

    private func answer(
        for drag: Drag, _ info: any NSDraggingInfo, in folder: Location
    ) -> Result<FileOperation, DropRefusal> {
        let allowed = allowed(for: drag, info)
        guard !drag.receivers.isEmpty else {
            return window.fileCommands.operation(for: drag.sources, allowed: allowed, choice: choice, in: folder)
        }
        guard window.staging != nil, drag.canStage else { return .failure(.notAvailable) }
        return window.fileCommands.operation(
            for: Self.promised, allowed: allowed.intersection([.copy]), choice: .copy, in: folder)
    }

    /// A folder that refuses the items can lead to one that takes them, but a drag begins over its own item, which must
    /// not open.
    private func canOpen(
        _ folder: Location, for drag: Drag, _ answer: Result<FileOperation, DropRefusal>
    ) -> Bool {
        switch answer {
        case .failure(.intoItself), .failure(.notAvailable): false
        // These come first, whatever else is the matter.
        case .failure(.readOnly), .failure(.notConnected): !drag.sources.contains { $0.location == folder }
        default: true
        }
    }

    private func show(_ new: DropFeedback?) {
        guard new != feedback else { return }
        feedback = new
        onFeedback?(new)
    }

    // MARK: - Promised files

    /// While the drag hovers, because the files have to be asked for in the very call that performs the drop.
    private func makeStagingFolder(for drag: Drag) {
        guard !drag.isStagingAsked, let staging = window.staging else { return }
        drag.isStagingAsked = true
        Task {
            guard let folder = try? await staging.makeFolder() else {
                drag.canStage = false
                return
            }
            if drag.isOver { await staging.discard(folder) } else { drag.staged = folder }
        }
    }

    /// Asks for the files before it returns, with no step in between: see `PromiseReceiving`.
    private func receive(_ drag: Drag, in folder: Location) -> Bool {
        guard let staged = drag.staged else { return false }
        drag.staged = nil
        // Keeps the window until all have reported.
        PromiseReception(drag.receivers) { [window] in
            window.fileCommands.dropPromised($0, failed: $1, in: staged, to: folder)
        }.start(in: staged.url)
        return true
    }

    // MARK: - The end of a drag that nobody tells of

    /// Events come again when the drag is over. No timer, which would poll.
    private func watchForEnd() {
        guard eventMonitor == nil, window.springLoading.isAway else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .any) { [weak self] event in
            if let self, pressedMouseButtons() == 0 { ended() }
            return event
        }
    }

    private func stopWatching() {
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        eventMonitor = nil
    }
}

extension FileOperation {
    /// An answer that is not in the mask of the source refuses the drop.
    fileprivate func dragOperation(allowedBy mask: NSDragOperation?) -> NSDragOperation {
        switch self {
        case .copy: .copy
        case .link: .link
        case .move: mask?.contains(.move) == false ? .generic : .move
        }
    }
}
