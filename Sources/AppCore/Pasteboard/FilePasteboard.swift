/// The pasteboard as the file commands need it. AppCore does not import AppKit, and tests bring their own.
@MainActor public protocol FilePasteboard: AnyObject {
    var changeCount: Int { get }
    /// From the types alone. Reading the contents can make the system ask the user.
    var hasFiles: Bool { get }
    /// What does not parse is left out.
    func sources() -> [DropSource]
    /// Returns the new `changeCount`.
    func write(_ items: [DraggedLocation]) -> Int
    func write(text: String)
}

/// A drag of our own, handed over in the process so that nobody decodes 100,000 pasteboard items.
package struct OwnDrag {
    /// For its end.
    package let sequenceNumber: Int
    /// Of the drag pasteboard, by which it is recognised.
    package let changeCount: Int
    package let sources: [DropSource]

    package init(sequenceNumber: Int, changeCount: Int, sources: [DropSource]) {
        self.sequenceNumber = sequenceNumber
        self.changeCount = changeCount
        self.sources = sources
    }
}
