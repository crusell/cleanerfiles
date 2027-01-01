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

    /// One drag, from when it first comes over the pane until it ends.
    private final class Drag {
        /// The folder for promised files.
        enum Staging {
            case notAsked, asked
            case ready(DropStaging.Folder)
            /// It could not be made, or the files have been asked for.
            case gone
        }

        let sequenceNumber: Int
        /// Ours, and then the operation mask of the system is of no interest.
        let isOwn: Bool
        let sources: [DropSource]
        /// Of promised files, and only when there are no sources.
        let receivers: [any PromiseReceiving]
        let count: Int
        var staging = Staging.notAsked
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

    /// Replaced by tests, which must not depend on the keys that somebody holds down.
    var modifierFlags: () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags }
    var promiseReceivers: (NSPasteboard) -> [any PromiseReceiving] = {
        $0.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] ?? []
    }

    private var drag: Drag?
    /// For tests: the folder that is ready for promised files.
    var stagedFolder: DropStaging.Folder? {
        if case .ready(let folder) = drag?.staging { folder } else { nil }
    }
    private var feedback: DropFeedback?
    /// While a tab is away.
    let endWatch = DragEndWatch()

    init(window: WindowModel, side: PaneSide) {
        self.window = window
        self.side = side
    }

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
        let opens = target.open != nil && answer.allowsSpringLoading
        window.springLoading.hover(opens ? target.id : nil) { [weak self] in
            target.open?()
            self?.watchForEnd()
        }
        switch answer {
        case .success(let offer):
            show(
                offer.isRefusedAtDrop
                    ? .moveNeedsOneVolume
                    : .accepted(offer.operation, count: drag.count, folder: target.folder.path.name))
            return offer.operation.dragOperation(allowedBy: drag.isOwn ? nil : info.draggingSourceOperationMask)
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
        endWatch.stop()
        window.springLoading.end()
    }

    // MARK: - For the views that a drag starts in

    func writer(for location: Location, isFolder: Bool) -> any NSPasteboardWriting {
        let item = DraggedLocation(location: location, window: window.id)
        return location.fileSystem == .local
            ? DraggedItemWriter(item)
            : PromisedItemWriter(item, isFolder: isFolder, commands: window.fileCommands)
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
        let pasteboard = info.draggingPasteboard
        if info.draggingSource != nil, let own = window.pasteboard.ownSources(changeCount: pasteboard.changeCount) {
            new = Drag(number, isOwn: true, sources: own)
        } else {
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
        if case .ready(let folder) = drag.staging, let staging = window.staging {
            Task { await staging.discard(folder) }
        }
    }

    private var choice: OperationChoice { OperationChoice(modifierFlags()) }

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
    ) -> Result<DropOffer, DropRefusal> {
        let allowed = allowed(for: drag, info)
        guard !drag.receivers.isEmpty else {
            return window.fileCommands.operation(for: drag.sources, allowed: allowed, choice: choice, in: folder)
        }
        if case .gone = drag.staging { return .failure(.notAvailable) }
        return window.fileCommands.operationForPromised(allowed: allowed, in: folder)
    }

    private func show(_ new: DropFeedback?) {
        guard new != feedback else { return }
        feedback = new
        onFeedback?(new)
    }

    // MARK: - Promised files

    /// While the drag hovers, because the files have to be asked for in the very call that performs the drop.
    private func makeStagingFolder(for drag: Drag) {
        guard case .notAsked = drag.staging, let staging = window.staging else { return }
        drag.staging = .asked
        Task {
            guard let folder = try? await staging.makeFolder() else {
                drag.staging = .gone
                return
            }
            if drag.isOver { await staging.discard(folder) } else { drag.staging = .ready(folder) }
        }
    }

    /// Asks for the files before it returns, with no step in between: see `PromiseReceiving`.
    private func receive(_ drag: Drag, in folder: Location) -> Bool {
        guard case .ready(let staged) = drag.staging else { return false }
        drag.staging = .gone
        // Keeps the window until all have reported.
        PromiseReception(drag.receivers) { [window] in
            window.fileCommands.dropPromised($0, failed: $1, in: staged, to: folder)
        }.start(in: staged.url)
        return true
    }

    /// Nobody tells every view that a drag has ended.
    private func watchForEnd() {
        if window.springLoading.isAway { endWatch.start { [weak self] in self?.ended() } }
    }
}

extension OperationChoice {
    package init(_ flags: NSEvent.ModifierFlags) {
        self.init(
            option: flags.contains(.option), command: flags.contains(.command), control: flags.contains(.control))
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
