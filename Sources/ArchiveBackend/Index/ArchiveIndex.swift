import CArchive
import Diagnostics
import Foundation
import Synchronization
import VFS

/// The entries of one archive. It can be asked while it is being built, and then knows the entries found so far.
final class ArchiveIndex: Sendable {
    struct Item: Sendable {
        /// The place in the index, to continue after.
        let id: UInt32
        let entry: Entry
        /// Which header of the archive holds the content. nil for a folder that no entry names.
        let ordinal: UInt32?
        /// False when libarchive failed for this entry.
        let isReadable: Bool
    }

    private let table = Mutex(IndexTable())

    /// Entries with an unsafe or unreadable name.
    var skippedEntries: Int { table.withLock { $0.skippedEntries } }

    /// A copy, for the cache.
    var snapshot: IndexTable { table.withLock { $0 } }

    /// Links on the way are followed, and the last one too if wanted. The entry has the name in the path.
    func item(at path: VFSPath, followingLast: Bool = false) -> Item? {
        table.withLock { table in
            table.node(at: path, followingLast: followingLast).map {
                Self.item($0, in: table, name: path.components.last ?? FileName(raw: Data("/".utf8)))
            }
        }
    }

    /// Up to `limit` children in the order of the archive, after one that an earlier call returned. nil when there is
    /// no such folder. While the index is being built, a later child can have the name of an earlier one and then
    /// takes its place.
    func children(of folder: VFSPath, after previous: UInt32?, limit: Int) -> [Item]? {
        table.withLock { table in
            guard let index = table.node(at: folder, followingLast: true),
                table.nodes[index].facts.kind == .directory
            else { return nil }
            var items: [Item] = []
            var next = table.nodes[index].firstChild
            // Not when another folder took the place of the one that was listed.
            if let previous, table.nodes[Int(previous)].parent == index {
                next = table.nodes[Int(previous)].nextSibling
            }
            while next != 0, items.count < limit {
                let node = table.nodes[Int(next)]
                if !node.isReplaced { items.append(Self.item(Int(next), in: table)) }
                next = node.nextSibling
            }
            return items
        }
    }

    private static func item(_ index: Int, in table: IndexTable, name: FileName? = nil) -> Item {
        let node = table.nodes[index]
        return Item(
            id: UInt32(index), entry: table.entry(index, name: name), ordinal: node.facts.ordinal,
            isReadable: node.facts.isReadable
        )
    }

    func replace(with new: IndexTable) {
        table.withLock { $0 = new }
    }

    // MARK: - Building

    /// Reads every header, on the calling thread. `onBatch` is called after 1,000 new entries, or after 100 ms when
    /// they come slowly.
    func build(
        from input: ArchiveInput, onBatch: @escaping () -> Void = {}, isCancelled: @escaping () -> Bool = { false }
    ) throws {
        var waiting = 0
        var lastBatch = ContinuousClock.now
        func announce() {
            guard waiting > 0 else { return }
            waiting = 0
            onBatch()
            lastBatch = .now
        }
        func announceWhenSlow() {
            if ContinuousClock.now - lastBatch > .milliseconds(100) { announce() }
        }
        // A large entry is skipped inside libarchive, which only reads meanwhile.
        func check() throws {
            if isCancelled() { throw VFSError.cancelled }
            announceWhenSlow()
        }
        let input = ArchiveInput(size: input.size, checkCancellation: check, read: input.read)
        try LibArchive.withUTF8Locale {
            let reader = try ArchiveReader(input)
            var times: ZipTimes?
            while let header = try reader.next() {
                if isCancelled() { throw VFSError.cancelled }
                if header.ordinal == 0, reader.isZip {
                    times = try ZipTimes(input)
                    table.withLock { $0.isZip = true }
                }
                let attributes = Self.attributes(of: header, times: times)
                let path = Self.bytes(archive_entry_pathname(header.entry))
                try table.withLock { try $0.insert(path: path, attributes) }
                waiting += 1
                if waiting == 1000 { announce() } else { announceWhenSlow() }
            }
            announce()
        }
        let skipped = skippedEntries
        if skipped > 0 {
            Log(.archiveBackend).warning("Archive entries with an unsafe name skipped: \(.public("\(skipped)"))")
        }
    }

    /// `times` is nil for anything but a zip.
    private static func attributes(of header: ArchiveReader.Header, times: ZipTimes?) -> IndexTable.Attributes {
        let entry = header.entry
        let hardLink = bytes(archive_entry_hardlink(entry))
        let kind: Entry.Kind =
            switch archive_entry_filetype(entry) {
            case S_IFREG: .file
            case S_IFDIR: .directory
            case S_IFLNK: .symlink
            default: hardLink.isEmpty ? .other : .file
            }
        var result = IndexTable.Attributes(
            facts: IndexTable.Facts(ordinal: header.ordinal, kind: kind, isReadable: header.isReadable))
        if kind == .file, archive_entry_size_is_set(entry) != 0 {
            result.facts.size = UInt64(exactly: archive_entry_size(entry))
            // Some tar formats store the content with each link.
            if result.facts.size == 0 { result.hardLink = hardLink }
        }
        if archive_entry_mtime_is_set(entry) != 0 {
            let seconds = Int64(archive_entry_mtime(entry))
            result.facts.modified = seconds
            result.facts.isZoneKnown = times?.isExtended(seconds, at: Int(header.ordinal)) ?? true
        }
        if archive_entry_perm_is_set(entry) != 0 {
            result.facts.mode = UInt16(archive_entry_perm(entry) & 0o7777)
        }
        let user = archive_entry_uid_is_set(entry) != 0 ? archive_entry_uid(entry) : nil
        let group = archive_entry_gid_is_set(entry) != 0 ? archive_entry_gid(entry) : nil
        // For a zip without owners libarchive gives 0 and 0.
        let hasOwner = times == nil || user != 0 || group != 0
        result.owner = owner(archive_entry_uname(entry), hasOwner ? user : nil)
        result.group = owner(archive_entry_gname(entry), hasOwner ? group : nil)
        // The target of an encrypted link comes as ciphertext.
        if kind == .symlink, archive_entry_is_encrypted(entry) == 0 {
            result.symlink = bytes(archive_entry_symlink(entry))
        }
        return result
    }

    private static func owner(_ name: UnsafePointer<CChar>?, _ number: Int64?) -> [UInt8] {
        let name = bytes(name)
        return name.isEmpty ? number.map { Array(String($0).utf8) } ?? [] : name
    }

    private static func bytes(_ text: UnsafePointer<CChar>?) -> [UInt8] {
        text.map { [UInt8](UnsafeRawBufferPointer(start: $0, count: strlen($0))) } ?? []
    }
}
