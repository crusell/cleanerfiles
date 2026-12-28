import Foundation
import VFS

/// The entries of an archive as a tree, in little memory: one fixed record each, and all text in one array.
struct IndexTable: Sendable {
    /// Where a text is in `text`. Empty for none.
    struct Text: Equatable {
        var start: UInt32 = 0
        var count: UInt32 = 0
    }

    /// What is known of an entry besides its text. The order keeps a node small.
    struct Facts {
        var size: UInt64?
        var modified: Int64?
        /// Which header of the archive, counted from 0. nil for a folder that no entry names.
        var ordinal: UInt32?
        var mode: UInt16?
        var kind: Entry.Kind
        var isZoneKnown = true
        var isReadable = true
    }

    struct Attributes {
        var facts: Facts
        var owner: [UInt8] = []
        var group: [UInt8] = []
        var symlink: [UInt8] = []
        /// The path of the entry whose content this one shares.
        var hardLink: [UInt8] = []
    }

    struct Node {
        var facts: Facts
        var name = Text()
        /// 0 is the root, which has itself as the parent. A parent always comes before its children.
        var parent: UInt32 = 0
        var owner = Text()
        var group = Text()
        var symlink = Text()
        /// A later entry took its place. It stays in the list of its folder, which nobody shows it from.
        var isReplaced = false
        // The list of the children; 0 ends it.
        var nextSibling: UInt32 = 0
        var firstChild: UInt32 = 0
        var lastChild: UInt32 = 0
    }

    /// For one archive. Folders that no entry names count too.
    static let maximumEntries = 1_000_000

    private(set) var nodes: [Node]
    private(set) var text: [UInt8] = []
    /// Zip names that are no UTF-8 are CP437, other names ISO 8859-1.
    var isZip = false
    var skippedEntries = 0
    /// Also those that were skipped or replaced, so that no archive is read without end.
    private var insertedEntries = 0

    /// Open addressing by parent and name: the index of a node, or 0 for a free place.
    private var places = [UInt32](repeating: 0, count: 1024)
    private let maximumEntries: Int
    private let maximumText: Int

    init(maximumEntries: Int = Self.maximumEntries, maximumText: Int = 256 << 20) {
        self.maximumEntries = maximumEntries
        self.maximumText = maximumText
        nodes = [Node(facts: Facts(kind: .directory))]
    }

    /// Makes room in an empty table.
    mutating func reserve(_ count: Int) {
        let count = min(count, maximumEntries)
        nodes.reserveCapacity(count + 1)
        var size = places.count
        while size < (count + 1) * 2 { size *= 2 }
        places = [UInt32](repeating: 0, count: size)
    }

    func bytes(_ part: Text) -> ArraySlice<UInt8> {
        text[Int(part.start)..<Int(part.start + part.count)]
    }

    // MARK: - Adding

    /// Adds the entry with a path as the archive has it. An unsafe or empty path is counted instead.
    mutating func insert(path: [UInt8], _ attributes: Attributes) throws {
        insertedEntries += 1
        guard insertedEntries <= maximumEntries else { throw Self.tooManyEntries }
        guard !path.isEmpty, let names = Self.components(path) else {
            skippedEntries += 1
            return
        }
        guard let last = names.last else { return }  // The root itself.
        var attributes = attributes
        if !attributes.hardLink.isEmpty, let target = Self.components(attributes.hardLink).flatMap(node),
            nodes[target].facts.kind != .directory
        {
            let content = nodes[target].facts
            attributes.facts.kind = content.kind
            attributes.facts.size = content.size
            attributes.facts.ordinal = content.ordinal
            attributes.facts.isReadable = content.isReadable
            attributes.symlink = Array(bytes(nodes[target].symlink))
        }
        var folder: UInt32 = 0
        for name in names.dropLast() {
            folder =
                try subfolder(name, of: folder)
                ?? add(name, to: folder, Attributes(facts: Facts(kind: .directory)))
        }
        if attributes.facts.kind == .directory, let found = subfolder(last, of: folder) {
            try set(attributes, on: Int(found))
        } else {
            try add(last, to: folder, attributes)
        }
    }

    /// Adds a node, in the place of one with the same name. The name has been checked.
    @discardableResult
    mutating func add(_ name: ArraySlice<UInt8>, to folder: UInt32, _ attributes: Attributes) throws -> UInt32 {
        guard nodes.count <= maximumEntries else { throw Self.tooManyEntries }
        if nodes.count * 2 > places.count { grow() }
        let index = UInt32(nodes.count)
        nodes.append(Node(facts: attributes.facts, name: try store(name), parent: folder))
        try set(attributes, on: Int(index))

        let place = place(of: name, in: folder)
        if places[place] != 0 { nodes[Int(places[place])].isReplaced = true }
        places[place] = index
        let last = nodes[Int(folder)].lastChild
        if last == 0 {
            nodes[Int(folder)].firstChild = index
        } else {
            nodes[Int(last)].nextSibling = index
        }
        nodes[Int(folder)].lastChild = index
        return index
    }

    private mutating func set(_ attributes: Attributes, on index: Int) throws {
        // Neighbours mostly have the same owner.
        let neighbour = nodes[index - 1]
        nodes[index].facts = attributes.facts
        nodes[index].owner = try store(attributes.owner[...], or: neighbour.owner)
        nodes[index].group = try store(attributes.group[...], or: neighbour.group)
        nodes[index].symlink = try store(attributes.symlink[...])
    }

    private mutating func store(_ new: ArraySlice<UInt8>, or known: Text = Text()) throws -> Text {
        if new.isEmpty { return Text() }
        if new.count == known.count, new == bytes(known) { return known }
        guard text.count + new.count <= maximumText else {
            throw VFSError.protocolViolation(detail: "Too much text in the names")
        }
        let start = text.count
        text.append(contentsOf: new)
        return Text(start: UInt32(start), count: UInt32(new.count))
    }

    private static let tooManyEntries = VFSError.protocolViolation(detail: "Too many entries")

    // MARK: - Finding

    /// The parts of a path without empty ones and `.`, or nil when it has a `..`.
    private static func components(_ path: [UInt8]) -> [ArraySlice<UInt8>]? {
        let dot = UInt8(ascii: ".")
        let names = path.split(separator: UInt8(ascii: "/")).filter { $0 != [dot] }
        return names.contains([dot, dot]) ? nil : names
    }

    /// Whether `insert` can have made a node with this name.
    static func isName(_ name: ArraySlice<UInt8>) -> Bool {
        !name.isEmpty && !name.contains { $0 == 0 || $0 == UInt8(ascii: "/") }
            && !(name.count <= 2 && name.allSatisfy { $0 == UInt8(ascii: ".") })
    }

    /// Follows links on the way, and the last one too if wanted. nil also when a link leads out of the archive or
    /// is too long, or when there are too many.
    func node(at path: VFSPath, followingLast: Bool) -> Int? {
        let slash = UInt8(ascii: "/")
        let dot = UInt8(ascii: ".")
        var names = Array(path.components.reversed().map { ArraySlice($0.raw) })
        var index: UInt32 = 0
        var links = 0
        while let name = names.popLast() {
            guard nodes[Int(index)].facts.kind == .directory else { return nil }
            if name == [dot, dot] {
                guard index != 0 else { return nil }
                index = nodes[Int(index)].parent
                continue
            }
            guard let next = child(name, of: index) else { return nil }
            guard nodes[Int(next)].facts.kind == .symlink, followingLast || !names.isEmpty else {
                index = next
                continue
            }
            links += 1
            let target = bytes(nodes[Int(next)].symlink)
            guard links <= 32, target.count <= 4096, let first = target.first, first != slash else { return nil }
            names += target.split(separator: slash).filter { $0 != [dot] }.reversed()
        }
        return Int(index)
    }

    private func node(at names: [ArraySlice<UInt8>]) -> Int? {
        var index: UInt32 = 0
        for name in names {
            guard nodes[Int(index)].facts.kind == .directory, let next = child(name, of: index) else { return nil }
            index = next
        }
        return Int(index)
    }

    private func child(_ name: ArraySlice<UInt8>, of folder: UInt32) -> UInt32? {
        let index = places[place(of: name, in: folder)]
        return index == 0 ? nil : index
    }

    private func subfolder(_ name: ArraySlice<UInt8>, of folder: UInt32) -> UInt32? {
        child(name, of: folder).flatMap { nodes[Int($0)].facts.kind == .directory ? $0 : nil }
    }

    /// The place that holds the child, or the free one where it belongs.
    private func place(of name: ArraySlice<UInt8>, in folder: UInt32) -> Int {
        var hasher = Hasher()
        hasher.combine(folder)
        name.withUnsafeBytes { hasher.combine(bytes: $0) }
        var place = hasher.finalize() & (places.count - 1)
        while places[place] != 0 {
            let node = nodes[Int(places[place])]
            if node.parent == folder, Int(node.name.count) == name.count, bytes(node.name) == name { break }
            place = (place + 1) & (places.count - 1)
        }
        return place
    }

    private mutating func grow() {
        places = [UInt32](repeating: 0, count: places.count * 2)
        for index in nodes.indices.dropFirst() where !nodes[index].isReplaced {
            places[place(of: bytes(nodes[index].name), in: nodes[index].parent)] = UInt32(index)
        }
    }

    // MARK: - Showing

    /// `name` is for a link that was followed and for the root. The node's own name is decoded better.
    func entry(_ index: Int, name: FileName? = nil) -> Entry {
        let node = nodes[index]
        var shown = FileName(raw: Data(bytes(node.name)), display: decoded(bytes(node.name)))
        if let name, name.raw != shown.raw { shown = name }
        return Entry(
            name: shown, kind: node.facts.kind, size: node.facts.size,
            modified: node.facts.modified.map {
                Timestamp(seconds: $0, nanoseconds: 0, precision: .second, zoneKnown: node.facts.isZoneKnown)
            },
            permissions: node.facts.mode.map {
                POSIXPermissions(mode: $0, owner: optional(node.owner), group: optional(node.group))
            },
            symlinkTarget: optional(node.symlink), isHidden: shown.raw.first == UInt8(ascii: "."), backendSpecific: [:])
    }

    private func optional(_ part: Text) -> String? {
        part.count == 0 ? nil : decoded(bytes(part))
    }

    private func decoded(_ bytes: ArraySlice<UInt8>) -> String {
        if let text = String(validating: bytes, as: UTF8.self) { return text }
        let cp437 = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosLatinUS.rawValue))
        return String(data: Data(bytes), encoding: isZip ? String.Encoding(rawValue: cp437) : .isoLatin1)
            ?? String(decoding: bytes, as: UTF8.self)
    }
}
