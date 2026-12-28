import Foundation
import VFS

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// Writes real files by their raw path bytes, so that tests can prepare what a backend under test reads.
/// It has only what `TreeBuilder`, `ScratchDirectoryTrait` and the conformance checks need.
public struct DiskFileSystem: FileSystem {
    public init() {}

    /// Throws `VFSError.nameInvalid` for a path that is not absolute or has `.` or `..` in it.
    public static func path(_ filePath: String) throws -> VFSPath {
        guard filePath.hasPrefix("/") else { throw VFSError.nameInvalid(filePath) }
        return try VFSPath(components: filePath.utf8.split(separator: 0x2F).map { FileName(raw: Data($0)) })
    }

    /// For UTF-8 paths, to give to `Process` and `FileManager`.
    public static func filePath(_ path: VFSPath) -> String {
        "/" + path.components.map { String(decoding: $0.raw, as: UTF8.self) }.joined(separator: "/")
    }

    public var id: FileSystemID { .local }

    public func capabilities(at path: VFSPath) async throws -> Capabilities {
        throw VFSError.unsupported(operation: "capabilities")
    }

    public func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
        AsyncThrowingStream { continuation in
            do {
                continuation.yield(try read(directory))
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    private func read(_ directory: VFSPath) throws -> [Entry] {
        let descriptor = try call(directory) { open($0, O_RDONLY | O_DIRECTORY) }
        guard let stream = fdopendir(descriptor) else {
            let code = errno
            close(descriptor)
            throw failure(code, directory)
        }
        defer { closedir(stream) }
        var entries: [Entry] = []
        while true {
            errno = 0
            guard let next = readdir(stream) else {
                let code = errno
                if code != 0 { throw failure(code, directory) }
                return entries
            }
            // The record can be shorter than `dirent`, so the name is read where it is.
            let start = UnsafeRawPointer(next) + MemoryLayout<dirent>.offset(of: \.d_name)!
            let raw = Data(bytes: start, count: strlen(start.assumingMemoryBound(to: CChar.self)))
            if raw == Data(".".utf8) || raw == Data("..".utf8) { continue }
            entries.append(try entry(directory.appending(FileName(raw: raw))))
        }
    }

    public func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        if followSymlinks { throw VFSError.unsupported(operation: "stat that follows symlinks") }
        return try entry(path)
    }

    private func entry(_ path: VFSPath) throws -> Entry {
        let info = try status(path)
        let name = path.components.last ?? FileName(raw: Data("/".utf8))
        let kind: Entry.Kind =
            switch info.st_mode & S_IFMT {
            case S_IFREG: .file
            case S_IFDIR: .directory
            case S_IFLNK: .symlink
            default: .other
            }
        return Entry(
            name: name, kind: kind, size: kind == .directory ? nil : UInt64(info.st_size),
            isHidden: name.raw.first == UInt8(ascii: "."), backendSpecific: [:])
    }

    public func makeName(_ display: String) async throws -> FileName {
        FileName(raw: Data(display.utf8))
    }

    public func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        throw VFSError.unsupported(operation: "openRead")
    }

    public func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        let exclusivity: Int32 =
            switch options.mode {
            case .create: O_EXCL
            case .truncate: O_TRUNC
            case .resume: throw VFSError.unsupported(operation: "resume")
            }
        let descriptor = try call(path) { open($0, O_WRONLY | O_CREAT | exclusivity, 0o644) }
        return DiskSink(descriptor: descriptor, path: path, modified: options.modified)
    }

    public func createDirectory(_ path: VFSPath) async throws {
        try call(path) { mkdir($0, 0o755) }
    }

    public func remove(_ path: VFSPath) async throws {
        let isDirectory = try status(path).st_mode & S_IFMT == S_IFDIR
        try call(path) { isDirectory ? rmdir($0) : unlink($0) }
    }

    public func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        throw VFSError.unsupported(operation: "rename")
    }

    public func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        throw VFSError.unsupported(operation: "setAttributes")
    }

    public func createSymlink(at path: VFSPath, target: String) async throws {
        try call(path) { symlink(target, $0) }
    }
}

private actor DiskSink: ByteSink {
    private var descriptor: Int32  // -1 once closed
    private var isFinished = false
    private let path: VFSPath
    private let modified: Timestamp?

    init(descriptor: Int32, path: VFSPath, modified: Timestamp?) {
        self.descriptor = descriptor
        self.path = path
        self.modified = modified
    }

    func write(_ data: Data) throws {
        try data.withUnsafeBytes { buffer in
            var rest = buffer
            while !rest.isEmpty {
                let count = Foundation.write(descriptor, rest.baseAddress, rest.count)
                guard count >= 0 else { throw failure(errno, path) }
                rest = UnsafeRawBufferPointer(rebasing: rest.dropFirst(count))
            }
        }
    }

    func finish() throws {
        defer {
            if descriptor >= 0 { _ = close(descriptor) }
            descriptor = -1
        }
        if let modified {
            let time = timespec(tv_sec: time_t(modified.seconds), tv_nsec: Int(modified.nanoseconds))
            // The access time too: there is no portable name for "leave it".
            guard futimens(descriptor, [time, time]) == 0 else { throw failure(errno, path) }
        }
        let result = close(descriptor)
        descriptor = -1
        guard result == 0 else { throw failure(errno, path) }
        isFinished = true
    }

    func abort() {
        if isFinished { return }
        if descriptor >= 0 { _ = close(descriptor) }
        descriptor = -1
        _ = try? call(path) { unlink($0) }
    }
}

/// Makes a call that returns -1 and sets `errno` when it fails.
@discardableResult
private func call(_ path: VFSPath, _ body: (UnsafePointer<CChar>) -> Int32) throws -> Int32 {
    let (result, code) = cPath(path).withUnsafeBufferPointer { buffer in
        let result = body(buffer.baseAddress!)
        return (result, errno)
    }
    guard result != -1 else { throw failure(code, path) }
    return result
}

private func cPath(_ path: VFSPath) -> [CChar] {
    var bytes: [UInt8] = []
    for name in path.components {
        bytes.append(0x2F)
        bytes += name.raw
    }
    if bytes.isEmpty { bytes = [0x2F] }
    bytes.append(0)
    return bytes.map { CChar(bitPattern: $0) }
}

/// At file scope, because inside the type `stat` is the method.
private func status(_ path: VFSPath) throws -> stat {
    var info = stat()
    try call(path) { lstat($0, &info) }
    return info
}

private func failure(_ code: Int32, _ path: VFSPath) -> VFSError {
    switch code {
    case EEXIST: .alreadyExists(path)
    case ENOENT: .notFound(path)
    case EACCES, EPERM: .permissionDenied(path)
    case EILSEQ, ENAMETOOLONG: .nameInvalid(path.components.last?.display ?? "")
    case ENOTDIR: .notADirectory(path)
    case ENOTEMPTY: .directoryNotEmpty(path)
    default: .other(domain: "POSIX", code: Int(code), message: String(cString: strerror(code)))
    }
}
