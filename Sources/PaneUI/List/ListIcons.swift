import AppKit
import QuickLookThumbnailing
import UniformTypeIdentifiers
import VFS

/// The system's icon of a content type, for entries that are not local files.
@MainActor
package final class TypeIcons {
    private var icons: [UTType: NSImage] = [:]

    package init() {}

    package func icon(for type: UTType) -> NSImage {
        // A type that the system does not know looks like plain data, and the first draw of each icon takes
        // milliseconds. A package that it does not know looks like a folder, so those keep their own type.
        let type = type.isDynamic && !type.conforms(to: .directory) ? .data : type
        if let icon = icons[type] {
            return icon
        }
        let icon = NSWorkspace.shared.icon(for: type)
        icons[type] = icon
        return icon
    }
}

/// The icons, or the thumbnails, of the local files of one folder, made off the main actor for the rows that ask for
/// them.
@MainActor
package final class LocalIcons {
    package typealias Load = @Sendable (URL) async -> NSImage?
    package typealias Draw = @Sendable (URL, Drawing) async -> NSImage?

    /// How the view draws an icon.
    package struct Drawing: Sendable {
        let size: CGFloat
        let scale: CGFloat
        let appearance: NSAppearance.Name

        package init(size: CGFloat, scale: CGFloat, appearance: NSAppearance.Name) {
            self.size = size
            self.scale = scale
            self.appearance = appearance
        }
    }

    /// An icon belongs to a name plus its modification time.
    private struct Key: Hashable {
        let name: FileName
        let modified: Timestamp?

        init(_ entry: Entry) {
            name = entry.name
            modified = entry.modified
        }
    }

    static let limit = 1_000

    /// The read can block, on a network volume for long, so it has a queue of its own and keeps the cooperative pool
    /// free.
    private nonisolated static let queue = DispatchQueue(
        label: "org.crusell.cleanerfiles.local-icons", qos: .userInitiated)

    package nonisolated static let effectiveIcon: Load = { url in
        await withCheckedContinuation { continuation in
            queue.async {
                var icon: AnyObject?
                try? (url as NSURL).getResourceValue(&icon, forKey: .effectiveIconKey)
                continuation.resume(returning: icon as? NSImage)
            }
        }
    }

    /// The system decodes an icon when it is first drawn, which took up to 110 ms for an app, and keeps the result. So
    /// the first draw is made here, off the main thread. The image stays the system's own, because icons differ between
    /// light and dark.
    private nonisolated static func decode(_ icon: NSImage, for drawing: Drawing, on queue: DispatchQueue) async {
        await withCheckedContinuation { continuation in
            queue.async {
                let pixels = Int((drawing.size * drawing.scale).rounded(.up))
                if let context = CGContext(
                    data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                {
                    context.scaleBy(x: drawing.scale, y: drawing.scale)
                    let previous = NSGraphicsContext.current
                    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                    NSAppearance(named: drawing.appearance)?.performAsCurrentDrawingAppearance {
                        icon.draw(in: NSRect(x: 0, y: 0, width: drawing.size, height: drawing.size))
                    }
                    NSGraphicsContext.current = previous
                }
                continuation.resume()
            }
        }
    }

    private let loadIcon: Draw
    /// How many are made at the same time.
    private let width: Int
    /// The images kept take at most about this many bytes. Those on the screen take less.
    private let maxBytes: Int
    private let decoding: DispatchQueue
    private var icons: [Key: NSImage] = [:]
    /// The keys of `icons`, oldest first.
    private var order: [Key] = []
    /// What has none. Forgotten with the icons.
    private var failed: Set<Key> = []
    private var requested: [Entry] = []
    private var scale: CGFloat = 0
    private var waiting: ArraySlice<Entry> = []
    private var running: [Key: Task<Void, Never>] = [:]

    package init(load: @escaping Load = LocalIcons.effectiveIcon) {
        loadIcon = { url, _ in await load(url) }
        width = 1
        maxBytes = .max
        decoding = Self.queue
    }

    /// Quick Look makes several thumbnails at once, and a slow one must not hold up the others.
    package init(thumbnail: @escaping Draw) {
        loadIcon = thumbnail
        width = 8
        maxBytes = 60_000_000
        decoding = DispatchQueue(label: "org.crusell.cleanerfiles.thumbnails", qos: .userInitiated)
    }

    isolated deinit { cancel() }

    package nonisolated static let quickLookThumbnail: Draw = { url, drawing in
        // Not changed any more, and the generator can be called from any thread.
        nonisolated(unsafe) let request = QLThumbnailGenerator.Request(
            fileAt: url, size: CGSize(width: drawing.size, height: drawing.size), scale: drawing.scale,
            representationTypes: .thumbnail)
        return await withTaskCancellationHandler {
            try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).nsImage
        } onCancel: {
            QLThumbnailGenerator.shared.cancel(request)
        }
    }

    /// Never starts work.
    package func cached(for entry: Entry) -> NSImage? {
        icons[Key(entry)]
    }

    /// Replaces the previous request, unless that was for the same entries. What is being made and is still wanted goes
    /// on. `onLoad` is called once for each icon that arrives.
    package func load(
        _ entries: [Entry], in directory: VFSPath, for drawing: Drawing, onLoad: @escaping @MainActor (FileName) -> Void
    ) {
        if drawing.scale != scale {
            removeAll()
            scale = drawing.scale
        }
        guard entries != requested else { return }
        requested = entries
        let keys = Set(entries.map(Key.init))
        for (key, task) in running where !keys.contains(key) {
            task.cancel()
            running[key] = nil
        }
        waiting =
            entries.filter {
                let key = Key($0)
                return icons[key] == nil && running[key] == nil && !failed.contains(key)
            }[...]
        start(in: directory, for: drawing, onLoad: onLoad)
    }

    private func start(
        in directory: VFSPath, for drawing: Drawing, onLoad: @escaping @MainActor (FileName) -> Void
    ) {
        while running.count < width, let entry = waiting.popFirst() {
            guard let url = Self.fileURL(entry, in: directory) else { continue }
            let key = Key(entry)
            running[key] = Task { [weak self, loadIcon, decoding] in
                let icon = await loadIcon(url, drawing)
                if let icon { await Self.decode(icon, for: drawing, on: decoding) }
                // A task that has been cancelled is no longer in `running`.
                guard !Task.isCancelled, let self else { return }
                running[key] = nil
                if let icon {
                    store(icon, for: key, drawing)
                    onLoad(key.name)
                } else {
                    failed.insert(key)
                }
                start(in: directory, for: drawing, onLoad: onLoad)
            }
        }
    }

    private func cancel() {
        for task in running.values { task.cancel() }
        running = [:]
        waiting = []
    }

    /// For another folder, or another size.
    package func removeAll() {
        cancel()
        requested = []
        icons = [:]
        order = []
        failed = []
    }

    private func store(_ icon: NSImage, for key: Key, _ drawing: Drawing) {
        if icons.updateValue(icon, forKey: key) == nil {
            order.append(key)
        }
        let pixels = Int(drawing.size * drawing.scale)
        if order.count > min(Self.limit, maxBytes / (4 * pixels * pixels)) {
            icons[order.removeFirst()] = nil
        }
    }

    private static func fileURL(_ entry: Entry, in directory: VFSPath) -> URL? {
        // The name of a result of a search is its path.
        PaneUI.fileURL(
            entry.name.resultPath?.components ?? directory.components + [entry.name],
            isDirectory: entry.kind == .directory)
    }
}

extension VFSPath {
    /// Of the item with this path on this Mac.
    package func fileURL(isDirectory: Bool) -> URL? { PaneUI.fileURL(components, isDirectory: isDirectory) }
}

/// Made by Core Foundation from the bytes, because a name need not be valid UTF-8 and `URL` would replace such bytes, and
/// so name another item.
private func fileURL(_ components: [FileName], isDirectory: Bool) -> URL? {
    var path = Data()
    for component in components {
        path.append(UInt8(ascii: "/"))
        path.append(component.raw)
    }
    return path.withUnsafeBytes { bytes in
        CFURLCreateFromFileSystemRepresentation(
            nil, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, isDirectory) as URL?
    }
}
