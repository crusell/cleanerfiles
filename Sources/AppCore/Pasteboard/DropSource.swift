import Dispatch
import Foundation
import LocalFS
import VFS

/// An item of our own on a pasteboard (ui.md section 4.1).
public struct DraggedLocation: Codable, Sendable {
    package static let pasteboardType = "org.crusell.cleanerfiles.location"

    package let location: Location
    package let window: WindowID

    package init(location: Location, window: WindowID) {
        self.location = location
        self.window = window
    }

    /// What `DropSource.init(privateData:)` reads.
    package var pasteboardData: Data? { try? JSONEncoder().encode(self) }
}

/// An item that another app or one of our windows has put on a pasteboard. Any app can write both forms, so what does
/// not parse is nil.
public enum DropSource: Hashable, Sendable {
    case location(Location)
    /// An item named by its numbers, as Finder writes it. The equals sign is escaped: `URL` looks for the item, on the
    /// disk, as soon as it is given the plain form.
    case fileReference(URL)

    /// Far more than the longest path needs.
    private static let privateDataLimit = 64 * 1024

    package init?(fileURL text: String) {
        // Escaped, a slash or NUL would be part of a name, and no name has one.
        let lowercased = text.lowercased()
        guard !lowercased.contains("%2f"), !lowercased.contains("%00"),
            let url = URL(string: text.replacing("=", with: "%3D"), encodingInvalidCharacters: false), url.isFileURL,
            ["", "localhost"].contains(url.host()?.lowercased() ?? ""), url.query() == nil, url.fragment() == nil
        else { return nil }
        let path = url.withUnsafeFileSystemRepresentation { bytes -> VFSPath? in
            guard let bytes, bytes[0] == CChar(UInt8(ascii: "/")) else { return nil }
            return try? vfsPath(Data(bytes: bytes, count: strlen(bytes)))
        }
        guard let path else { return nil }
        self.init(localPath: path)
    }

    /// Whether a location on a server is one that this app knows is for the caller to check.
    package init?(privateData: Data) {
        guard privateData.count <= Self.privateDataLimit,
            let location = try? JSONDecoder().decode(DraggedLocation.self, from: privateData).location
        else { return nil }
        guard location.fileSystem == .local else {
            self = .location(location)
            return
        }
        // The text for the user comes from the bytes, and not from whoever wrote the data.
        let names = location.path.components.map { FileName(raw: $0.raw) }
        guard let path = try? VFSPath(components: names) else { return nil }
        self.init(localPath: path)
    }

    private init?(localPath path: VFSPath) {
        let names = path.components
        guard names.first?.raw.elementsEqual(".file".utf8) == true else {
            self = .location(Location(fileSystem: .local, path: path))
            return
        }
        let numbers = names.last!.display.dropFirst("id=".count)
        guard names.count == 2, names[1].display.hasPrefix("id="), !numbers.isEmpty,
            numbers.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) || $0 == UInt8(ascii: ".") }
            ),
            let url = URL(string: "file:///.file/id%3D\(numbers)")
        else { return nil }
        self = .fileReference(url)
    }

    package var location: Location? {
        if case .location(let location) = self { location } else { nil }
    }

    /// Looks for the item on the disk.
    private static func resolve(_ reference: URL) -> Location? {
        guard let url = URL(string: reference.absoluteString.replacing("%3D", with: "=")), url.isFileURL else {
            return nil
        }
        return DropSource(fileURL: url.absoluteString)?.location
    }

    /// In the same order, without the references that lead nowhere.
    static func locations(of sources: [DropSource]) async -> [Location] {
        let references = sources.compactMap { if case .fileReference(let url) = $0 { url } else { nil } }
        var found: [URL: Location] = [:]
        if !references.isEmpty {
            found = await withCheckedContinuation { continuation in
                // A volume that does not answer must not block a thread of the concurrency pool.
                DispatchQueue.global(qos: .userInitiated).async {
                    let pairs = references.compactMap { url in resolve(url).map { (url, $0) } }
                    continuation.resume(returning: Dictionary(pairs) { first, _ in first })
                }
            }
        }
        return sources.compactMap { source in
            switch source {
            case .location(let location): location
            case .fileReference(let url): found[url]
            }
        }
    }
}
