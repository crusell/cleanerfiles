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

    /// What there is of what the item itself has written.
    private func ownPartial(_ details: ItemDetails) async throws -> Entry? {
        if capabilities.sinkPublishesAtomically {
            guard details.isDirectPartial, let name = publication.final.components.last else { return nil }
            return try await publication.fileSystem.resumableWriteOffset(publication.final)
                .map { .unfinishedUpload(name, $0) }
        }
        guard details.tempName == publication.tempName,
            let partial = try await publication.fileSystem.entryIfPresent(at: publication.temporary),
            partial.kind == .file
        else { return nil }
        return partial
    }

    /// How much an unfinished upload to the final name has. Nil if there is none.
    func uploadLength() async throws -> UInt64? {
        guard keepsUpload, let length = try await publication.fileSystem.resumableWriteOffset(publication.final),
            length > 0
        else { return nil }
        return length
    }

    /// Drops the parts of an upload that the item has started. Where no parts are kept it calls nothing: opening the
    /// final name there would empty the file that has it.
    func dropUpload() async throws {
        guard keepsUpload, try await publication.fileSystem.resumableWriteOffset(publication.final) != nil else {
            return
        }
        // Starting over drops the parts, and without `finish` the published object stays (protocols.md section 7.4).
        let sink = try await publication.fileSystem.openWrite(publication.final, options: WriteOptions(mode: .truncate))
        await sink.abort()
    }
}

extension Snapshot {
    /// Exact, because both describe one file at one source: any tolerance could mix two versions. What is not known
    /// may have changed.
    func isSameVersion(as other: Snapshot) -> Bool {
        guard let size, size == other.size, let modified, modified == other.modified else { return false }
        guard let etag, let otherTag = other.etag else { return true }
        return etag == otherTag
    }
}
