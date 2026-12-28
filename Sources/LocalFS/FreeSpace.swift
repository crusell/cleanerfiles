import VFS

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

extension LocalFS {
    /// The space that the volume of `path` has for this user.
    public func freeSpace(at path: VFSPath) async throws -> UInt64 {
        try await queue.run {
            #if canImport(Darwin)
                var info = statfs()
                try posixCall(path) { statfs($0, &info) }
                return availableBytes(blocks: UInt64(info.f_bavail), blockSize: UInt64(info.f_bsize))
            #else
                var info = statvfs()
                try posixCall(path) { statvfs($0, &info) }
                return availableBytes(blocks: UInt64(info.f_bavail), blockSize: UInt64(info.f_frsize))
            #endif
        }
    }
}

/// Both numbers come from the volume, so their product is capped.
func availableBytes(blocks: UInt64, blockSize: UInt64) -> UInt64 {
    let (bytes, overflows) = blocks.multipliedReportingOverflow(by: blockSize)
    return overflows ? .max : bytes
}
