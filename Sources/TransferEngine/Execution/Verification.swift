import EngineProtocol
import Foundation
import VFS

/// Compares a written file with its source (transfers.md section 10).
struct Verification: Sendable {
    /// Why less was checked than was asked for: the reasons in `JobItem.Verification.downgraded`.
    enum Downgrade: String {
        /// The destination does not say how long the file is.
        case sizeUnknown
        /// The two sides have no checksum in common, or one cannot give it for this file.
        case noCommonChecksum
        /// The destination has made the copy itself, and only its size was compared.
        case serverSideCopy
        /// The same, and the source is not what it was before the copy.
        case sourceChanged
    }

    let source: any FileSystem
    let from: VFSPath
    let destination: any FileSystem
    let target: VFSPath
    /// What the folder of `target` offers.
    let targetChecksums: Set<ChecksumAlgorithm>
    let chunkSize: Int
    let control: RunControl

    /// Throws an error that `isMismatch` if the file is not the one that was read. `copied` is the number of bytes read,
    /// nil if it is not known. With `needsSize`, a size that cannot be compared is an error too.
    func check(
        _ level: VerificationLevel, copied: UInt64?, isServerSide: Bool, needsSize: Bool
    ) async throws -> JobItem.Verification {
        if level == .none { return .notRun }
        let size = try await destination.stat(target, followSymlinks: false).size
        if let size, let copied, size != copied { throw VFSError.copyHasWrongSize }
        let isSizeKnown = size != nil && copied != nil
        if !isSizeKnown, needsSize { throw VFSError.copySizeUnknown }

        let bySize: JobItem.Verification = isSizeKnown ? .passed : .downgraded(.sizeUnknown)
        if level == .size { return bySize }
        if isServerSide { return isSizeKnown ? .downgraded(.serverSideCopy) : bySize }
        let isSame = level == .checksum ? try await haveSameChecksum() : try await haveSameContent()
        guard let isSame else { return .downgraded(isSizeKnown ? .noCommonChecksum : .sizeUnknown) }
        if !isSame { throw VFSError.copyDiffers }
        return .passed
    }

    /// Whatever the job asks for: for a file whose size and date prove nothing.
    func isSameContent() async throws -> Bool {
        if let isSame = try await haveSameChecksum() { return isSame }
        return try await haveSameContent()
    }

    /// Nil if the two sides have no algorithm in common.
    private func haveSameChecksum() async throws -> Bool? {
        let offered = try await source.capabilities(at: from.parent ?? from).checksums
        guard let algorithm = ChecksumAlgorithm.strongest(of: offered.intersection(targetChecksums)) else { return nil }
        do {
            async let original = source.checksum(from, algorithm: algorithm)
            async let copy = destination.checksum(target, algorithm: algorithm)
            let sums = (try await original, try await copy)
            return sums.0 == sums.1
        } catch VFSError.unsupported {
            return nil
        }
    }

    private func haveSameContent() async throws -> Bool {
        try await reading(source, from) { original in
            try await reading(destination, target) { copy in try await areSame(original, copy) }
        }
    }

    private func reading(
        _ fileSystem: any FileSystem, _ path: VFSPath, _ body: (any ByteSource) async throws -> Bool
    ) async throws -> Bool {
        let stream = try await fileSystem.openRead(path, offset: 0)
        do {
            let result = try await body(stream)
            await stream.close()
            return result
        } catch {
            await stream.close()
            throw error
        }
    }

    /// Chunk by chunk, although the two sides can return chunks of different lengths.
    private func areSame(_ original: any ByteSource, _ copy: any ByteSource) async throws -> Bool {
        var (first, second) = (Data(), Data())
        // A side that stops answering is a stall. Each `willWrite` is the sign of life; nothing is moved.
        control.isStreaming = true
        defer { control.isStreaming = false }
        while true {
            if first.isEmpty { first = try await original.read(upTo: chunkSize) ?? Data() }
            if second.isEmpty { second = try await copy.read(upTo: chunkSize) ?? Data() }
            let count = min(first.count, second.count)
            if count == 0 { return first.isEmpty && second.isEmpty }
            guard first.prefix(count) == second.prefix(count) else { return false }
            // It is no write, but it takes from the speed limit, and it is where a stop is noticed.
            try await control.willWrite(count)
            first = first.dropFirst(count)
            second = second.dropFirst(count)
        }
    }
}

extension JobItem.Verification {
    fileprivate static func downgraded(_ reason: Verification.Downgrade) -> Self {
        .downgraded(reason: reason.rawValue)
    }
}

extension ChecksumAlgorithm {
    package static func strongest(of algorithms: Set<ChecksumAlgorithm>) -> ChecksumAlgorithm? {
        [.sha256, .sha1, .md5, .crc32c, .crc32].first(where: algorithms.contains)
    }
}
