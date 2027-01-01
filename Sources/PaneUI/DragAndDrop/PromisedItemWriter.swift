import AppCore
import AppKit
import EngineProtocol
import UniformTypeIdentifiers
import VFS

/// A dragged entry that is not on the Mac (ui.md sections 4.1 and 4.2). Our own panes take its private type, and another
/// app the file that it promises.
final class PromisedItemWriter: NSFilePromiseProvider, NSFilePromiseProviderDelegate {
    private static let queue = {
        let queue = OperationQueue()
        queue.name = "org.crusell.cleanerfiles.promises"
        return queue
    }()

    private let item: DraggedLocation
    /// Kept, because the other app can ask when the window has been closed.
    private let commands: FileCommandsModel

    init(_ item: DraggedLocation, isFolder: Bool, commands: FileCommandsModel) {
        self.item = item
        self.commands = commands
        super.init()
        fileType = Self.fileType(of: item.location, isFolder: isFolder).identifier
        delegate = self
    }

    /// A file has the type of its extension, which is always one of data here. The system ends the app for a type that is
    /// neither data nor a folder.
    private static func fileType(of item: Location, isFolder: Bool) -> UTType {
        if isFolder { return .folder }
        let name = item.path.components.last?.display ?? ""
        return UTType(filenameExtension: (name as NSString).pathExtension, conformingTo: .data) ?? .data
    }

    // MARK: - On the pasteboard

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        [.cleanerLocation] + super.writableTypes(for: pasteboard)
    }

    /// Our own type at once: a promise provider is never asked for one that it writes later.
    override func writingOptions(
        forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard
    ) -> NSPasteboard.WritingOptions {
        type == .cleanerLocation ? [] : super.writingOptions(forType: type, pasteboard: pasteboard)
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        type == .cleanerLocation ? item.pasteboardData : super.pasteboardPropertyList(forType: type)
    }

    // MARK: - What the other app asks for

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        item.location.path.components.last?.display ?? ""
    }

    func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { Self.queue }

    /// The other app is told when the job has ended. Nothing waits on the queue until then.
    nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL) async throws {
        try await commands.fulfilPromise(of: item.location, at: url)
    }
}
