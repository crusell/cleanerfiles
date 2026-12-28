import Foundation
import VFS

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// `local-files.md` section 5.1. A link loop is `notFound`, because nothing can be reached through it. exFAT refuses a
/// name that is not valid UTF-8 with EINVAL, where APFS gives EILSEQ.
func posixError(_ code: Int32, _ path: VFSPath) -> VFSError {
    switch code {
    case ENOENT, ELOOP: .notFound(path)
    case EEXIST: .alreadyExists(path)
    case EACCES, EPERM: .permissionDenied(path)
    case ENOSPC: .insufficientSpace
    case EDQUOT: .quotaExceeded
    case EROFS: .readOnly
    case ENAMETOOLONG, EILSEQ: .nameInvalid(path.components.last?.display ?? "")
    case EINVAL where path.components.last.map({ String(validating: $0.raw, as: UTF8.self) == nil }) ?? false:
        .nameInvalid(path.components.last?.display ?? "")
    case ENOTEMPTY: .directoryNotEmpty(path)
    case ENOTDIR: .notADirectory(path)
    case EISDIR: .isADirectory(path)
    default: .other(domain: "POSIX", code: Int(code), message: message(code))
    }
}

private func message(_ code: Int32) -> String {
    withUnsafeTemporaryAllocation(of: CChar.self, capacity: 256) { buffer in
        #if canImport(Glibc)
            // glibc returns the text, which need not be in the buffer.
            return String(cString: strerror_r(code, buffer.baseAddress!, buffer.count))
        #else
            strerror_r(code, buffer.baseAddress!, buffer.count)
            return String(cString: buffer.baseAddress!)
        #endif
    }
}

/// The only way from a path to the kernel: the raw bytes, never a `String`.
func withFilePath<T>(_ path: VFSPath, _ body: (UnsafePointer<CChar>) throws -> T) rethrows -> T {
    var bytes: [UInt8] = []
    for name in path.components {
        bytes.append(UInt8(ascii: "/"))
        bytes += name.raw
    }
    if bytes.isEmpty { bytes = [UInt8(ascii: "/")] }
    bytes.append(0)
    return try bytes.withUnsafeBufferPointer { buffer in
        try buffer.withMemoryRebound(to: CChar.self) { try body($0.baseAddress!) }
    }
}

/// The way back: a path whose names are the raw bytes between the slashes.
func vfsPath(_ filePath: some Collection<UInt8>) throws -> VFSPath {
    try VFSPath(components: filePath.split(separator: UInt8(ascii: "/")).map { FileName(raw: Data($0)) })
}

/// Makes a call that returns -1 and sets `errno` when it fails.
@discardableResult
func posixCall<Result: FixedWidthInteger>(
    _ path: VFSPath, _ call: (UnsafePointer<CChar>) -> Result
) throws -> Result {
    let (result, code) = withFilePath(path) { path in
        let result = call(path)
        return (result, errno)
    }
    guard result != -1 else { throw posixError(code, path) }
    return result
}

/// For the result of a call that returns -1 and sets `errno` when it fails.
func check(_ result: Int32, _ path: VFSPath) throws {
    if result == -1 { throw posixError(errno, path) }
}
