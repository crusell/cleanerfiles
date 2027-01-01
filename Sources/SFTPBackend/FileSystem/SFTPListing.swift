import Diagnostics
import Foundation
import VFS

/// One listing of a folder. Two READDIRs are outstanding, and each batch is one reply, in the order of the requests. It
/// reads on only when it is asked for a batch, so a slow reader holds at most two replies. CLOSE is sent once, also when
/// nobody reads to the end.
actor SFTPListing {
    /// security.md section 4.2.
    static let maximumEntries = 1_000_000

    private enum Stage {
        case new
        case open(handle: [UInt8])
        case ended
    }

    private let pipeline: SFTPPipeline
    private let directory: VFSPath
    private let limit: Int
    private let log: Log

    private var stage = Stage.new
    /// To the READDIRs without a reply that was read, oldest first.
    private var replies: [SFTPPendingReply] = []
    /// What counts for the limit: every name, and a reply without one counts too, so that they cannot go on for ever.
    private var count = 0
    /// Names that no path can hold, without `.` and `..`, which every server sends.
    private(set) var unsafeNames = 0

    init(_ pipeline: SFTPPipeline, _ directory: VFSPath, limit: Int = maximumEntries, log: Log) {
        self.pipeline = pipeline
        self.directory = directory
        self.limit = limit
        self.log = log
    }

    deinit {
        guard case .open(let handle) = stage else { return }
        pipeline.closeFile(handle, withdrawing: replies)
        Self.warn(of: unsafeNames, log)
    }

    /// To be read by one task. Nothing is sent before the first batch is asked for.
    nonisolated var entries: AsyncThrowingStream<[Entry], any Error> {
        AsyncThrowingStream(unfolding: { try await self.next() })
    }

    /// Never an empty batch. nil at the end, and after an error.
    private func next() async throws -> [Entry]? {
        if case .ended = stage { return nil }
        do {
            if case .new = stage {
                let handle = try await pipeline.openFolder(directory)
                stage = .open(handle: handle)
                for _ in 0..<2 { await readOn(handle) }
            }
            while case .open(let handle) = stage {
                let reply = try await replies[0].value()
                replies.removeFirst()
                guard let names = try await names(in: reply) else { break }
                let batch = try entries(names)
                // Now, so that the server works while the reader does.
                await readOn(handle)
                if !batch.isEmpty { return batch }
            }
        } catch {
            end()
            throw error
        }
        end()
        return nil
    }

    private func readOn(_ handle: [UInt8]) async {
        let reply = SFTPPendingReply()
        replies.append(reply)
        await pipeline.start(reply) { .readdir(id: $0, handle: handle) }
    }

    private func end() {
        if case .open(let handle) = stage {
            pipeline.closeFile(handle, withdrawing: replies)
            Self.warn(of: unsafeNames, log)
        }
        stage = .ended
        replies = []
    }

    private static func warn(of unsafeNames: Int, _ log: Log) {
        guard unsafeNames > 0 else { return }
        log.warning("Left \(.public(String(unsafeNames))) names out of a listing that no path can hold")
    }

    /// nil at the end of the folder.
    private func names(in reply: SFTPReply) async throws -> [SFTPName]? {
        switch reply {
        case .name(_, let names): return names
        case .status(_, .endOfFile, _): return nil
        case .status(_, let code, let text) where code != .ok:
            // SFTPGo opens a file too, and says only now that it is no folder.
            throw try await pipeline.explainedFolderError(
                VFSError(code, text, path: directory, operation: "READDIR"), directory)
        default: throw await pipeline.violation("SFTP reply of the wrong type to READDIR")
        }
    }

    private func entries(_ names: [SFTPName]) throws -> [Entry] {
        count += max(names.count, 1)
        guard count <= limit else {
            throw VFSError.protocolViolation(detail: "SFTP listing with too many entries")
        }
        return names.compactMap { item in
            let name = FileName(raw: Data(item.filename))
            guard name.isPathComponent else {
                if !name.raw.elementsEqual(".".utf8), !name.raw.elementsEqual("..".utf8) { unsafeNames += 1 }
                return nil
            }
            return Entry(name: name, item.attributes)
        }
    }
}

extension SFTPAttributes {
    /// By S_IFMT; `other` if the server does not state it.
    var kind: Entry.Kind {
        switch (permissions ?? 0) & 0o170000 {
        case 0o100000: .file
        case 0o040000: .directory
        case 0o120000: .symlink
        default: .other
        }
    }
}

extension Entry {
    init(name: FileName, _ attributes: SFTPAttributes, symlinkTarget: String? = nil) {
        let kind = attributes.kind
        self.init(
            name: name, kind: kind, size: kind == .file ? attributes.size : nil,
            modified: attributes.times.map {
                Timestamp(seconds: Int64($0.modified), nanoseconds: 0, precision: .second, zoneKnown: true)
            },
            permissions: attributes.permissions.map {
                POSIXPermissions(
                    mode: UInt16($0 & 0o7777), owner: attributes.owner.map { String($0.uid) },
                    group: attributes.owner.map { String($0.gid) })
            },
            symlinkTarget: symlinkTarget, isHidden: name.raw.first == UInt8(ascii: "."), backendSpecific: [:])
    }
}
