import Foundation
import VFS

#if canImport(Darwin)
    import CryptoKit
#endif

extension LocalFS {
    /// Reads the whole file, one chunk at a time. Linux has no hashes yet, as `capabilities(at:)` says.
    public func checksum(_ path: VFSPath, algorithm: ChecksumAlgorithm) async throws -> Data {
        #if canImport(Darwin)
            switch algorithm {
            case .sha256: try await digest(of: path, with: SHA256())
            case .sha1: try await digest(of: path, with: Insecure.SHA1())
            case .md5: try await digest(of: path, with: Insecure.MD5())
            case .crc32: try await digest(of: path, with: CRC.crc32)
            case .crc32c: try await digest(of: path, with: CRC.crc32c)
            }
        #else
            throw VFSError.unsupported(operation: "checksum")
        #endif
    }
}

#if canImport(Darwin)
    extension LocalFS {
        private func digest(of path: VFSPath, with hash: some HashFunction) async throws -> Data {
            var hash = hash
            try await forEachChunk(of: path) { hash.update(data: $0) }
            return Data(hash.finalize())
        }

        private func digest(of path: VFSPath, with crc: CRC) async throws -> Data {
            var crc = crc
            try await forEachChunk(of: path) { crc.update($0) }
            return crc.digest
        }

        private func forEachChunk(of path: VFSPath, _ body: (Data) -> Void) async throws {
            let source = try await openRead(path, offset: 0)
            defer { await source.close() }
            repeat {
                if Task.isCancelled { throw VFSError.cancelled }
                guard let chunk = try await source.read(upTo: 1 << 20) else { return }
                body(chunk)
            } while true
        }
    }

    /// CRC-32 with a reflected polynomial, one table lookup per byte.
    private struct CRC {
        static let crc32 = CRC(polynomial: 0xEDB8_8320)
        static let crc32c = CRC(polynomial: 0x82F6_3B78)

        private let table: [UInt32]
        private var value = UInt32.max

        private init(polynomial: UInt32) {
            table = (0..<256).map { byte in
                (0..<8).reduce(UInt32(byte)) { crc, _ in crc & 1 == 1 ? polynomial ^ (crc >> 1) : crc >> 1 }
            }
        }

        mutating func update(_ data: Data) {
            data.withUnsafeBytes { bytes in
                for byte in bytes {
                    value = table[Int((value ^ UInt32(byte)) & 0xFF)] ^ (value >> 8)
                }
            }
        }

        /// Big-endian.
        var digest: Data { withUnsafeBytes(of: (~value).bigEndian) { Data($0) } }
    }
#endif
