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
    }

    let source: any FileSystem
    let from: VFSPath
    let destination: any FileSystem
    let target: VFSPath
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

        if level == .size || !isSizeKnown && isServerSide { return isSizeKnown ? .passed : .downgraded(.sizeUnknown) }
        if isServerSide { return .downgraded(.serverSideCopy) }
        let isSame = level == .checksum ? try await haveSameChecksum() : try await haveSameContent()
        guard let isSame else { return .downgraded(isSizeKnown ? .noCommonChecksum : .sizeUnknown) }
        if !isSame { throw VFSError.copyDiffers }
        return .passed
    }

    /// Nil if the two sides have no algorithm in common.
    private func haveSameChecksum() async throws -> Bool? {
        let offered = try await source.capabilities(at: from.parent ?? from).checksums
        let common = offered.intersection(try await destination.capabilities(at: target.parent ?? target).checksums)
        guard let algorithm = ChecksumAlgorithm.strongestFirst.first(where: common.contains) else { return nil }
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
        let original = try await source.openRead(from, offset: 0)
        do {
            let copy = try await destination.openRead(target, offset: 0)
            do {
                let isSame = try await haveSameContent(original, copy)
                await copy.close()
                await original.close()
                return isSame
            } catch {
                await copy.close()
                throw error
            }
        } catch {
            await original.close()
            throw error
        }
    }

    /// Chunk by chunk, although the two sides can return chunks of different lengths.
    private func haveSameContent(_ original: any ByteSource, _ copy: any ByteSource) async throws -> Bool {
        var (first, second) = (Data(), Data())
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
    package static let strongestFirst: [ChecksumAlgorithm] = [.sha256, .sha1, .md5, .crc32c, .crc32]
}
