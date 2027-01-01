import AppCore
import AppKit

extension NSPasteboard.PasteboardType {
    /// An item of our own (ui.md section 4.1).
    static let cleanerLocation = Self(DraggedLocation.pasteboardType)
}

/// A pasteboard of the system, for the file commands and for drops (ui.md sections 4.3 and 4.6).
public final class SystemPasteboard: FilePasteboard {
    private let pasteboard: NSPasteboard

    public init(_ pasteboard: NSPasteboard) {
        self.pasteboard = pasteboard
    }

    public var changeCount: Int { pasteboard.changeCount }

    public var hasFiles: Bool { pasteboard.availableType(from: [.cleanerLocation, .fileURL]) != nil }

    /// Takes the text of a file URL as it is: a `URL` or `NSURL` made of it can look for the item on the disk.
    public func sources() -> [DropSource] {
        (pasteboard.pasteboardItems ?? []).compactMap { item in
            item.data(forType: .cleanerLocation).flatMap { DropSource(privateData: $0) }
                ?? item.string(forType: .fileURL).flatMap { DropSource(fileURL: $0) }
        }
    }

    public func write(_ items: [DraggedLocation]) -> Int {
        pasteboard.clearContents()
        pasteboard.writeObjects(items.map(DraggedItemWriter.init))
        return pasteboard.changeCount
    }

    public func write(text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}
