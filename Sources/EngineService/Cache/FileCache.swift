import Darwin
import Diagnostics
import EngineProtocol
import Foundation
import LocalFS
import TransferEngine
import VFS

private let log = Log(.engineService)

/// The files of servers that the app shows, edits or opens as archives, and the members of archives that it shows
/// (transfers.md section 15). Each has a folder of its own, `Remote/<ConnectionID>/<hash of the path>`, with its record
/// beside it. A member lies with the files of the server that its archive is on, or in `Remote/Mac`, and its hash takes
/// in the path of the archive.
///
/// One actor makes all changes. What is done with one file waits for its turn; the files of others go on meanwhile.
actor FileCache {
    /// Downloads the source of the item to its destination. When it returns or throws, nothing of it can write any more.
    typealias Download = @Sendable (PlannedItem) async throws -> Void

    private static let lifetime: TimeInterval = 7 * 24 * 3_600
    /// What a file that is larger than the cap leaves free on the volume.
    private static let reserve: UInt64 = 1 << 30

    /// What the cache knows of a file, in `entry.json`.
    private struct Record: Codable {
        var location: Location
        /// Of the file on the server, from before the download.
        var snapshot: Snapshot
        /// Who uses it. A fetch adds its own, a removal takes one away.
        var purposes: Set<CachePurpose>
        var lastUsed: Date
        /// Of the file here, after the download.
        var copy: Copy
        /// What is about to take the place of the file here. After a crash the file itself tells whether it has.
        var next: Replacement?
    }

    private struct Replacement: Codable {
        var snapshot: Snapshot
        var copy: Copy
    }

    private struct Copy: Codable, Equatable {
        var size: UInt64
        var modified: Date

        /// Nil without a size or a date.
        init?(_ snapshot: Snapshot) {
            guard let size = snapshot.size, let modified = snapshot.modified else { return nil }
            self.size = size
            self.modified = Self.date(Int(modified.seconds), Int(modified.nanoseconds))
        }

        /// Nil if no regular file is there.
        init?(_ file: URL) {
            var status = stat()
            guard lstat(file.path(percentEncoded: false), &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
                return nil
            }
            size = UInt64(clamping: status.st_size)
            modified = Self.date(status.st_mtimespec.tv_sec, status.st_mtimespec.tv_nsec)
        }

        private static func date(_ seconds: Int, _ nanoseconds: Int) -> Date {
            Date(timeIntervalSince1970: Double(seconds) + Double(nanoseconds) / 1_000_000_000)
        }
    }

    private struct Entry {
        let folder: URL
        let file: URL
        var record: Record
        /// What is there now.
        let copy: Copy?

        /// An edit copy that is not as it was downloaded. Nothing but its upload, or the user, may end it.
        var hasUnsentChanges: Bool { isEdited && copy != record.copy }
        var isEdited: Bool { record.purposes.contains(.edit) && copy != nil }

        /// Whether it is given as it is, whatever the server has: an editor has it open, and another file in its place
        /// would look like a save.
        func stays(for purpose: CachePurpose, discardingChanges: Bool) -> Bool {
            hasUnsentChanges && !discardingChanges || isEdited && purpose != .edit
        }
    }

    nonisolated let directory: String
    private let root: URL
    private let clock: EngineClock
    private let freeSpace: @Sendable (URL) throws -> UInt64
    /// The last one in line for each folder.
    private var turns: [URL: Task<Void, Never>] = [:]
    /// What the downloads that run now will need.
    private var expected: [URL: UInt64] = [:]

    /// `directory` is the one of `Hello`. Reads and creates nothing.
    init(
        directory: String, clock: EngineClock,
        freeSpace: @escaping @Sendable (URL) throws -> UInt64 = FileCache.freeSpace
    ) {
        self.directory = directory
        root = URL(filePath: directory, directoryHint: .isDirectory).appending(
            path: "Remote", directoryHint: .isDirectory)
        self.clock = clock
        self.freeSpace = freeSpace
    }

    // MARK: Requests

    /// The file, from the cache if the server still has the same one. `source` looks at it there and follows links.
    ///
    /// An edit copy with changes that have not been sent is returned as it is, with the snapshot of its download: nothing
    /// may replace it, and its upload compares that snapshot with the server. Any edit copy is, unless it is fetched for
    /// editing again.
    ///
    /// With `discardingChanges` the file of the server takes its place, in one step at the end: until then, and if that
    /// does not come, the edit copy and its changes stay.
    func fetch(
        _ location: Location, for purpose: CachePurpose, discardingChanges: Bool = false, cap: UInt64,
        source: @Sendable () async throws -> VFS.Entry, download: Download
    ) async throws -> CachedFile {
        let (folder, file) = try place(of: location)
        return try await inTurn(folder) {
            if let entry = entry(in: folder), entry.stays(for: purpose, discardingChanges: discardingChanges) {
                return try use(entry, for: purpose)
            }
            let original = try await source()
            guard original.kind != .directory else { throw VFSError.isADirectory(location.path) }
            guard original.kind == .file else { throw VFSError.unsupported(operation: "fetchToCache") }
            let snapshot = Snapshot(size: original.size, modified: original.modified, etag: nil)
            var purposes: Set = [purpose]
            // Read again: an editor can have saved meanwhile.
            let old = entry(in: folder)
            if let entry = old {
                // A size alone proves nothing.
                let isCurrent =
                    entry.copy == entry.record.copy && entry.record.snapshot == snapshot && snapshot.modified != nil
                if isCurrent || entry.stays(for: purpose, discardingChanges: discardingChanges) {
                    return try use(entry, for: purpose)
                }
                purposes.formUnion(entry.record.purposes)
            }

            let edited = old.flatMap { $0.isEdited ? $0 : nil }
            if edited == nil { remove(folder) }
            let target = edited == nil ? file : Self.replacement(of: file)
            let size = original.size ?? 0
            try makeRoom(for: size, cap: cap)
            let copy: Copy
            do {
                expected[folder] = size
                defer { expected[folder] = nil }
                try makeFolder(folder)
                try await download(
                    PlannedItem(
                        kind: .file, action: .copy, source: location,
                        destination: Location(
                            fileSystem: .local, path: try vfsPath(Array(target.path(percentEncoded: false).utf8))),
                        size: size))
                guard let downloaded = Copy(target) else { throw VFSError.notFound(location.path) }
                copy = downloaded
                if var record = edited?.record {
                    record.next = Replacement(snapshot: snapshot, copy: copy)
                    try write(record, in: folder)
                    guard rename(target.path(percentEncoded: false), file.path(percentEncoded: false)) == 0 else {
                        throw CacheUnavailable(code: errno)
                    }
                }
                let record = Record(
                    location: location, snapshot: snapshot, purposes: purposes, lastUsed: clock.date(), copy: copy)
                try write(record, in: folder)
            } catch {
                if edited == nil { remove(folder) } else { try? FileManager.default.removeItem(at: target) }
                throw error
            }
            // The size was unknown, or the file has grown meanwhile.
            if copy.size != size { _ = evict(for: 0, cap: cap) }
            return CachedFile(path: file.path(percentEncoded: false), snapshot: snapshot)
        }
    }

    /// Notes that the edit copy of `location` has been uploaded. `sent` is the copy from before it was read, so that a later
    /// save stays unsent, and `snapshot` what the server has now.
    ///
    /// Does not wait for its turn: a fetch that has it can wait for the slot of the upload.
    func noteUpload(of location: Location, sent: Snapshot, snapshot: Snapshot) throws {
        guard let sent = Copy(sent), var entry = entry(in: try place(of: location).folder), entry.isEdited else {
            return
        }
        (entry.record.snapshot, entry.record.copy, entry.record.lastUsed) = (snapshot, sent, clock.date())
        try write(entry.record, in: entry.folder)
    }

    /// Takes the purpose away, and the file when none is left. Nothing is an error: what is not there is what was wanted.
    /// An edit copy with changes that have not been sent stays one, unless they are to be discarded.
    func remove(_ location: Location, for purpose: CachePurpose, discardingChanges: Bool = false) async throws {
        let (folder, _) = try place(of: location)
        try await inTurn(folder) {
            guard let entry = entry(in: folder) else { return remove(folder) }
            if purpose == .edit, entry.hasUnsentChanges, !discardingChanges { return }
            var record = entry.record
            record.purposes.remove(purpose)
            if record.purposes.isEmpty { remove(folder) } else { try write(record, in: folder) }
        }
    }

    /// For the start of the engine: what an earlier process has left half done, and what nobody has used for 7 days.
    func cleanUp() {
        let limit = clock.date().addingTimeInterval(-Self.lifetime)
        for folder in folders() where turns[folder] == nil {
            let entry = entry(in: folder)
            if let entry, entry.record.lastUsed < limit, !entry.hasUnsentChanges {
                remove(folder)
                continue
            }
            let replacement = entry.map { Self.replacement(of: $0.file).lastPathComponent }
            for file in contents(of: folder) where file.lastPathComponent != entry?.file.lastPathComponent {
                let name = file.lastPathComponent
                if name.hasSuffix(FileName.partSuffix) || name == replacement {
                    try? FileManager.default.removeItem(at: file)
                }
            }
            if entry != nil { continue }
            // Without a record nobody can tell what it is. Only what is certain goes at once.
            let changed = try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if contents(of: folder).isEmpty || changed.map({ $0 < limit }) == true { remove(folder) }
        }
    }

    // MARK: Room

    private func makeRoom(for size: UInt64, cap: UInt64) throws {
        if evict(for: size, cap: cap) { return }
        // Larger than the cap, or there is too much that must stay.
        let (needed, overflows) = size.addingReportingOverflow(Self.reserve)
        guard !overflows, try freeSpace(root) >= needed else { throw VFSError.insufficientSpace }
    }

    /// Removes the previews that were not used for the longest time until the cache keeps the cap with `size` more.
    /// False if it does not. The other copies stay until the app removes them: it alone knows whether somebody works with
    /// them.
    private func evict(for size: UInt64, cap: UInt64) -> Bool {
        let entries = folders().compactMap(entry)
        // The sizes of servers can be anything.
        let sizes: [UInt64] = entries.map { $0.copy?.size ?? 0 } + expected.values + [size]
        var total = sizes.reduce(UInt64(0)) { total, size in
            let (sum, overflows) = total.addingReportingOverflow(size)
            return overflows ? .max : sum
        }
        for entry in entries.sorted(by: { $0.record.lastUsed < $1.record.lastUsed }) where total > cap {
            guard entry.record.purposes == [.preview], turns[entry.folder] == nil else { continue }
            remove(entry.folder)
            total -= min(total, entry.copy?.size ?? 0)
        }
        return total <= cap
    }

    private static func freeSpace(at root: URL) throws -> UInt64 {
        // The folder itself may not be there yet.
        var folder = root
        var info = statfs()
        while statfs(folder.path(percentEncoded: false), &info) != 0 {
            guard errno == ENOENT, folder.pathComponents.count > 1 else { throw VFSError.insufficientSpace }
            folder.deleteLastPathComponent()
        }
        return UInt64(info.f_bavail) * UInt64(info.f_bsize)
    }

    // MARK: The disk

    private func place(of location: Location) throws -> (folder: URL, file: URL) {
        let paths: [VFSPath]
        switch location.fileSystem {
        case .connection: paths = [location.path]
        case .archive(let container):
            // An archive in an archive is not opened.
            if case .archive = container.fileSystem { throw VFSError.unsupported(operation: "fetchToCache") }
            paths = [container.path, location.path]
        case .local: throw VFSError.unsupported(operation: "fetchToCache")
        }
        guard let name = location.path.components.last else { throw VFSError.isADirectory(location.path) }
        // Only an archive on this Mac has no connection.
        let owner = location.fileSystem.connectionID?.uuidString ?? "Mac"
        let folder = root.appending(path: owner, directoryHint: .isDirectory)
            .appending(path: Self.hash(of: paths), directoryHint: .isDirectory)
        // The Mac stores no name that is not UTF-8.
        let text = String(decoding: name.raw, as: UTF8.self)
        return (folder, folder.appending(component: text, directoryHint: .notDirectory))
    }

    /// A name holds no NUL, so one between the paths keeps a member apart from every file and every other member.
    private static func hash(of paths: [VFSPath]) -> String {
        var digest = Digest(.sha256)
        for (index, path) in paths.enumerated() {
            if index > 0 { digest.update(Data([0])) }
            for name in path.components { digest.update(Data("/".utf8) + name.raw) }
        }
        return digest.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private static func recordName(beside name: FileName) -> String {
        // The volume may not tell case.
        name.display.lowercased() == "entry.json" ? "entry-record.json" : "entry.json"
    }

    /// Where the file that takes its place is downloaded to.
    private static func replacement(of file: URL) -> URL {
        // The volume may not tell case.
        let isTaken = file.lastPathComponent.lowercased() == "replacement"
        return file.deletingLastPathComponent().appending(
            path: isTaken ? "replacement-file" : "replacement", directoryHint: .notDirectory)
    }

    /// Nil without a record that can be read. The file in the folder can have the name of a record, and a server can have
    /// written anything into it: so the record has to name the path that belongs to the folder.
    private func entry(in folder: URL) -> Entry? {
        for name in ["entry.json", "entry-record.json"] {
            guard let data = try? Data(contentsOf: folder.appending(path: name)),
                var record = try? JSONDecoder().decode(Record.self, from: data),
                let place = try? place(of: record.location), place.folder == folder,
                record.location.path.components.last.map(Self.recordName) == name
            else { continue }
            let copy = Copy(place.file)
            if let next = record.next, next.copy == copy { (record.snapshot, record.copy) = (next.snapshot, next.copy) }
            record.next = nil
            return Entry(folder: folder, file: place.file, record: record, copy: copy)
        }
        return nil
    }

    private func write(_ record: Record, in folder: URL) throws {
        guard let name = record.location.path.components.last else { return }
        let file = folder.appending(path: Self.recordName(beside: name))
        let data = try JSONEncoder().encode(record)
        do {
            try data.write(to: file, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: file.path(percentEncoded: false))
        } catch { throw CacheUnavailable(error) }
    }

    private func use(_ entry: Entry, for purpose: CachePurpose) throws -> CachedFile {
        var record = entry.record
        record.lastUsed = clock.date()
        record.purposes.insert(purpose)
        try write(record, in: entry.folder)
        return CachedFile(
            path: entry.file.path(percentEncoded: false), snapshot: record.snapshot,
            hasUnsentChanges: entry.hasUnsentChanges)
    }

    private func makeFolder(_ folder: URL) throws {
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch { throw CacheUnavailable(error) }
        for folder in [root, folder.deletingLastPathComponent(), folder] {
            let path = folder.path(percentEncoded: false)
            if mkdir(path, 0o700) != 0 {
                let code = errno
                guard code == EEXIST else { throw CacheUnavailable(code: code) }
                // `Remote` can be from somebody else.
                guard chmod(path, 0o700) == 0 else { throw CacheUnavailable(code: errno) }
            }
        }
    }

    /// With the folder above it, if nothing else is in that.
    private func remove(_ folder: URL) {
        do {
            try FileManager.default.removeItem(at: folder)
        } catch CocoaError.fileNoSuchFile {
        } catch {
            log.warning("A file could not be removed from the cache: \(.public(String(reflecting: type(of: error))))")
        }
        rmdir(folder.deletingLastPathComponent().path(percentEncoded: false))
    }

    /// Of all connections and of the archives on this Mac.
    private func folders() -> [URL] {
        contents(of: root).flatMap { connection in
            contents(of: connection).map {
                // As `place` makes them.
                root.appending(path: connection.lastPathComponent, directoryHint: .isDirectory)
                    .appending(path: $0.lastPathComponent, directoryHint: .isDirectory)
            }
        }
    }

    private func contents(of folder: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    }

    // MARK: Turns

    /// One after the other for each folder. A task that is cancelled leaves the line only when its turn comes, so the next
    /// one never overtakes the one before it.
    private func inTurn<Result: Sendable>(_ folder: URL, _ body: () async throws -> Result) async throws -> Result {
        let previous = turns[folder]
        let (wait, end) = AsyncStream.makeStream(of: Never.self)
        let turn = Task { for await _ in wait {} }
        turns[folder] = turn
        defer {
            end.finish()
            if turns[folder] == turn { turns[folder] = nil }
        }
        await previous?.value
        try Task.checkCancellation()
        return try await body()
    }
}

/// A folder or a record of the cache could not be written.
struct CacheUnavailable: Error {
    private let code: Int32

    init(code: Int32) { self.code = code }

    /// Of Foundation, which has the reason inside.
    init(_ error: any Error) {
        let reasons = (error as NSError).underlyingErrors.map { $0 as NSError }
        code = reasons.first { $0.domain == NSPOSIXErrorDomain }.map { Int32($0.code) } ?? EIO
    }

    var error: VFSError {
        switch code {
        case ENOSPC: .insufficientSpace
        case EDQUOT: .quotaExceeded
        case EROFS: .readOnly
        default: .other(domain: "POSIX", code: Int(code), message: "The cache folder cannot be written.")
        }
    }
}
