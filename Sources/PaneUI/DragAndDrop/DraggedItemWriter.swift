import AppCore
import AppKit

/// One dragged or copied entry (ui.md sections 4.1 and 4.6), but not a dragged one of a server. Makes its data only when somebody asks for it, because there can be
/// 100,000 of them.
final class DraggedItemWriter: NSObject, NSPasteboardWriting {
    private let item: DraggedLocation

    init(_ item: DraggedLocation) {
        self.item = item
    }

    func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        [.cleanerLocation, item.location.fileSystem == .local ? .fileURL : .string]
    }

    func writingOptions(
        forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard
    ) -> NSPasteboard.WritingOptions {
        .promised
    }

    func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        switch type {
        case .cleanerLocation: item.pasteboardData
        // Without a slash at the end for a folder: to know whether it is one would take a look at the disk.
        case .fileURL: item.location.path.fileURL(isDirectory: false)?.absoluteString
        case .string: item.location.path.components.last?.display
        default: nil
        }
    }
}
