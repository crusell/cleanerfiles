import AppCore
import AppKit
import EngineProtocol
import Foundation
import Synchronization
import VFS

@testable import PaneUI

/// A pasteboard of its own, never that of the user or of a real drag. Gone when nobody holds this any more.
@MainActor final class TestPasteboard {
    let board = NSPasteboard.withUniqueName()
    private var promise: PromisedData?
    /// Whether somebody has asked for the data of `writePromise`.
    var isPromiseRead: Bool { promise?.isRead == true }

    isolated deinit { board.releaseGlobally() }

    /// What another app would write.
    func write(_ items: [[NSPasteboard.PasteboardType: Data]]) {
        board.clearContents()
        board.writeObjects(
            items.map { types in
                let item = NSPasteboardItem()
                for (type, data) in types { item.setData(data, forType: type) }
                return item
            })
    }

    /// An item of ours that makes its data only when somebody asks for it.
    func writePromise() {
        let (promise, item) = (PromisedData(), NSPasteboardItem())
        item.setDataProvider(promise, forTypes: [.cleanerLocation, .fileURL])
        board.clearContents()
        board.writeObjects([item])
        self.promise = promise
    }

    func write(files: [String]) {
        write(files.map { [.fileURL: Data("file://\($0)".utf8)] })
    }
}

/// Gives no data, and remembers that it was asked.
private final class PromisedData: NSObject, NSPasteboardItemDataProvider {
    private(set) var isRead = false

    func pasteboard(
        _ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType
    ) {
        isRead = true
    }
}

/// What AppKit tells a view of a drag. Every drag has a number of its own.
@MainActor final class FakeDraggingInfo: NSObject, NSDraggingInfo {
    private static var lastNumber = 0

    private let pasteboard: TestPasteboard
    /// How often somebody has asked for the pasteboard.
    private(set) var pasteboardReads = 0
    /// Of this process, as `NSDraggingSession` has it. nil for a drag of another app.
    var draggingSource: Any?
    var draggingSourceOperationMask: NSDragOperation
    let draggingSequenceNumber: Int
    /// In the window.
    var draggingLocation = NSPoint.zero
    weak var draggingDestinationWindow: NSWindow?

    init(
        _ pasteboard: TestPasteboard = TestPasteboard(), source: Any? = nil,
        mask: NSDragOperation = [.copy, .move, .link, .generic]
    ) {
        self.pasteboard = pasteboard
        draggingSource = source
        draggingSourceOperationMask = mask
        Self.lastNumber += 1
        draggingSequenceNumber = Self.lastNumber
    }

    var draggingPasteboard: NSPasteboard {
        pasteboardReads += 1
        return pasteboard.board
    }

    var draggedImageLocation: NSPoint { draggingLocation }
    nonisolated var draggedImage: NSImage? { nil }
    var draggingFormation = NSDraggingFormation.default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0
    let springLoadingHighlight = NSSpringLoadingHighlight.none
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(
        options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any],
        using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
}

/// An app that has promised files, which it writes when the test says so.
final class PromiseDouble: PromiseReceiving {
    private struct Call {
        let folder: URL
        let queue: OperationQueue
        let reader: @Sendable (URL, (any Error)?) -> Void
    }

    private let names: [String]
    private var call: Call?

    /// More than one name is an old kind of promise.
    init(_ names: String...) { self.names = names }

    var isAsked: Bool { call != nil }
    /// Where the files have been asked for.
    var folder: URL? { call?.folder }
    var fileTypes: [String] { names.map { _ in "public.data" } }
    var fileNames: [String] { isAsked ? names : [] }

    func receive(in folder: URL, on queue: OperationQueue, reader: @escaping @Sendable (URL, (any Error)?) -> Void) {
        call = Call(folder: folder, queue: queue, reader: reader)
    }

    /// Writes the file and reports it, or reports an error in its place.
    func write(_ name: String, error: (any Error)? = nil) throws {
        guard let call else { return }
        let url = call.folder.appending(path: name)
        if error == nil { try Data("x".utf8).write(to: url) }
        call.queue.addOperation { call.reader(url, error) }
    }
}

extension FileCommandApp {
    /// A drag of these items that a view of this window has begun.
    func beganDrag(_ items: [Location], on pasteboard: TestPasteboard = TestPasteboard()) -> FakeDraggingInfo {
        // The mask that the system makes of the keys is not to be looked at.
        let info = FakeDraggingInfo(pasteboard, source: DragSourceDouble(), mask: [])
        pane.drops.began(
            items, sequenceNumber: info.draggingSequenceNumber, changeCount: pasteboard.board.changeCount)
        return info
    }

    /// The view that AppKit would send a drag at this point of the window to.
    func dragDestination(at point: NSPoint) -> NSView? {
        var view = window.contentView.flatMap { $0.hitTest($0.superview?.convert(point, from: nil) ?? point) }
        while let candidate = view, candidate.registeredDraggedTypes.isEmpty { view = candidate.superview }
        return view
    }
}

/// The job of a drop, or of a paste with the origin `.user`.
func moveOf(_ items: [Location], to folder: Location, _ origin: JobSpec.Origin = .dragAndDrop) -> JobSpec {
    JobSpec(
        operation: .move(sources: items.map { SourceRef(location: $0) }, destinationDirectory: folder),
        conflictPolicy: .ask, origin: origin)
}

func copyOf(_ items: [Location], to folder: Location, _ origin: JobSpec.Origin = .dragAndDrop) -> JobSpec {
    JobSpec(
        operation: .copy(sources: items.map { SourceRef(location: $0) }, destinationDirectory: folder),
        conflictPolicy: .ask, origin: origin)
}

/// A drag source of this process, as a file view is one.
final class DragSourceDouble {}
