import Foundation
import VFS

/// Collects one part at a time, because the signature needs the hash of all of it. The object appears when `finish`
/// returns: by one PutObject if all of it is in one part, else by a multipart upload.
actor S3ObjectSink: ByteSink {
    private let uploads: ObjectUploads
    private let path: VFSPath
    private let partSize: Int
    /// Whether all of the content is expected in one PutObject.
    private let isOnePart: Bool
    private let isContinuing: Bool
    private let checkPath: @Sendable () async throws -> Void
    private var buffer: Data
    private(set) var uploadID: String?
    private var etags: [String]

    /// `partSize` is that of a new upload, and `created` its id if it has been made already. `checkPath` throws if the
    /// object may not be made: an upload in parts can take hours, so it looks again at the end.
    init(
        _ uploads: ObjectUploads, _ path: VFSPath, partSize: Int, expectedSize: UInt64?,
        created: String?, continuing stored: StoredParts?, checkPath: @escaping @Sendable () async throws -> Void
    ) {
        let partSize = stored?.partSize ?? partSize
        self.uploads = uploads
        self.path = path
        self.partSize = partSize
        self.checkPath = checkPath
        isOnePart = stored == nil && expectedSize.map { $0 <= partSize } == true
        isContinuing = stored != nil
        uploadID = stored?.uploadID ?? created
        etags = stored?.etags ?? []
        buffer = Data(capacity: isOnePart ? Int(expectedSize ?? 0) : partSize)
    }

    func write(_ data: Data) async throws {
        try await reporting {
            var rest = data[...]
            while !rest.isEmpty {
                if buffer.count == partSize { try await sendPart() }
                let next = rest.prefix(partSize - buffer.count)
                buffer += next
                rest = rest.dropFirst(next.count)
            }
            // What is whole can be continued from. One PutObject is enough for an object that is expected to end here.
            if buffer.count == partSize, !isOnePart { try await sendPart() }
        }
    }

    func finish() async throws {
        try await reporting {
            // Nothing for any part: an upload that was made for a larger content cannot be completed without one.
            guard let uploadID, !etags.isEmpty || !buffer.isEmpty else {
                try await uploads.put(buffer)
                if let uploadID { uploads.abortInBackground(uploadID) }
                return
            }
            if !buffer.isEmpty { try await sendPart() }
            try await checkPath()
            try await uploads.complete(uploadID, etags)
        }
    }

    /// The parts stay on the server for `.resume(at:)`. Without one there is nothing to continue.
    func abort() {
        buffer = Data()
        if let uploadID, etags.isEmpty {
            uploads.abortInBackground(uploadID)
            self.uploadID = nil
        }
    }

    private func sendPart() async throws {
        guard etags.count < PartSizes.mostParts else { throw PartSizes.tooManyParts }
        let id: String
        if let uploadID {
            id = uploadID
        } else {
            id = try await uploads.create()
            uploadID = id
        }
        etags.append(try await uploads.upload(buffer, part: etags.count + 1, of: id))
        // Not `removeAll(keepingCapacity:)`: the session can still hold the part, and then the next one would grow from
        // nothing, which leaves freed blocks of every size in memory.
        buffer = Data(capacity: partSize)
    }

    private func reporting(_ body: () async throws -> Void) async throws {
        do { try await body() } catch let refusal as S3Refusal where refusal.code == "NoSuchUpload" {
            // Somebody has aborted it, or Garage when another upload completed. A new one can be tried again.
            throw isContinuing ? VFSError.unsupported(operation: "resume") : .serverBusy()
        } catch {
            throw vfsError(error, at: path, "write")
        }
    }
}
