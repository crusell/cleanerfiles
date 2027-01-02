import EngineProtocol
import VFS

/// The unfinished data that an item has at its destination, and whether it may go on from it (transfers.md section 7).
struct Resume: Sendable {
    let publication: Publication
    /// Of the destination directory.
    let capabilities: Capabilities

    /// The parts of an interrupted upload are kept for the final name, and take the place of a temporary file.
    var keepsUpload: Bool { capabilities.sinkPublishesAtomically && capabilities.resumeWrite }

    /// The data at whose end the item goes on. Nil if it has to start over. `details` are those of its earlier run, and `current` is
    /// its source as it is now.
    func continuable(
        _ details: ItemDetails, _ current: Snapshot, of source: any FileSystem, at from: VFSPath
    ) async throws -> Entry? {
        // First what needs no call. A length that a server states for an upload is what it has acknowledged.
        guard !details.distrustsPartialData || capabilities.sinkPublishesAtomically else { return nil }
        guard capabilities.resumeWrite, details.sourceSnapshot?.isSameVersion(as: current) == true,
            let partial = try await ownPartial(details), let length = partial.size,
            Self.offset(length: length, earlier: details.sourceSnapshot, current: current) != nil,
            try await source.capabilities(at: from.parent ?? from).resumeRead
        else { return nil }
        return partial
    }

    /// The length is not compared with the bytes that were counted: a chunk can be written in part, a server can hold
    /// less than it was sent, and after a crash the journal knows less than there is.
    static func offset(length: UInt64, earlier: Snapshot?, current: Snapshot) -> UInt64? {
        guard let earlier, earlier.isSameVersion(as: current), let size = current.size, length > 0, length <= size
        else { return nil }
        return length
    }

    /// What makes the item start over although it could go on: its source is not known to be what it was. Nil if that is
    /// not so, or if there is no data.
    func outdated(_ details: ItemDetails, _ current: Snapshot) async throws -> Entry? {
        guard capabilities.resumeWrite, details.sourceSnapshot?.isSameVersion(as: current) == false,
            let partial = try await ownPartial(details), partial.size != 0
        else { return nil }
        return partial
    }

    /// What there is of what the item itself has written. Without the id of an upload nothing says which one that is.
    func ownPartial(_ details: ItemDetails) async throws -> Entry? {
        if capabilities.sinkPublishesAtomically {
            guard keepsUpload, details.isDirectPartial, let id = details.uploadID,
                let name = publication.final.components.last
            else { return nil }
            return try await publication.fileSystem.resumableWriteOffset(publication.final, uploadID: id)
                .map { .unfinishedUpload(name, $0) }
        }
        guard details.tempName == publication.tempName,
            let partial = try await publication.fileSystem.entryIfPresent(at: publication.temporary),
            partial.kind == .file
        else { return nil }
        return partial
    }

    /// Drops the parts of the upload `id`, which the item has started. Without an id, and where no parts are kept, it
    /// calls nothing: opening the final name there would empty the file that has it.
    func dropUpload(_ id: String?) async throws {
        guard keepsUpload, let id else { return }
        // Starting over drops the parts, and without `finish` the published object stays (protocols.md section 7.4).
        do {
            let sink = try await publication.fileSystem.openWrite(
                publication.final, options: WriteOptions(mode: .truncate, uploadID: id))
            await sink.abort()
        } catch VFSError.isADirectory {
            // A folder has taken the name meanwhile. The upload is given up before that is found out.
        }
    }
}

extension Snapshot {
    /// In the details of an item with a temporary name: nobody knows whether the file was made, because the answer is
    /// missing, and nothing was written to it. Replaced when the item starts over. It is no version of any source.
    static let unwritten = Snapshot(size: nil, modified: nil, etag: "unwritten")

    /// Exact, because both describe one file at one source: any tolerance could mix two versions. What is not known
    /// may have changed.
    func isSameVersion(as other: Snapshot) -> Bool {
        guard let size, size == other.size, let modified, modified == other.modified else { return false }
        guard let etag, let otherTag = other.etag else { return true }
        return etag == otherTag
    }

    /// Whether a file on a server that looked like this is the same when it looks like `now`. In doubt it is not. One server
    /// can tell the date less exactly when the file is older.
    func isStill(_ now: Snapshot) -> Bool {
        guard size == now.size else { return false }
        if let etag, let newTag = now.etag, etag != newTag { return false }
        guard let modified, let newDate = now.modified else { return etag != nil && now.etag != nil }
        if modified.precision == newDate.precision { return modified == newDate }
        let step = Int128(max(modified.precision.seconds, newDate.precision.seconds)) * Timestamp.second
        return abs(modified.nanoseconds(since: newDate)) < step
    }

    /// Nothing but the size and the date, also if both lack one of them. `unwritten` has neither, and is no file.
    func hasSizeAndDate(of entry: Entry) -> Bool {
        self != .unwritten && size == entry.size && modified == entry.modified
    }
}
