import Foundation
import VFS

/// An extension that the codec supports. The raw value is its name on the wire.
enum SFTPExtension: String, CaseIterable, Sendable {
    case posixRename = "posix-rename@openssh.com"
    case statvfs = "statvfs@openssh.com"
    case fsync = "fsync@openssh.com"
    case hardlink = "hardlink@openssh.com"
    case limits = "limits@openssh.com"
    case copyData = "copy-data"

    /// The version that we implement: "2" for statvfs, "1" for the others.
    var version: String { self == .statvfs ? "2" : "1" }
}

/// What the VERSION packet of a server says about its extensions.
struct SFTPServerExtensions: Equatable, Sendable {
    let supported: Set<SFTPExtension>
    /// Any name that ends in @openssh.com, also one that we do not support.
    let offersOpenSSHExtension: Bool

    /// Throws protocolViolation for a version other than 3.
    init(version: UInt32, extensions: [SFTPExtensionPair]) throws {
        guard version == 3 else {
            throw VFSError.protocolViolation(detail: "SFTP server with a protocol version other than 3")
        }
        // An offer counts only with our name and our version; anything else is ignored.
        supported = Set(
            SFTPExtension.allCases.filter {
                extensions.contains(
                    SFTPExtensionPair(name: Array($0.rawValue.utf8), value: Array($0.version.utf8)))
            })
        offersOpenSSHExtension = extensions.contains {
            $0.name.reversed().starts(with: "@openssh.com".utf8.reversed())
        }
    }

    /// serverVersion is the SSH version string of the server, nil if it is not known.
    /// OpenSSH takes the target first and the protocol draft the link first (protocols.md section 4.3). Which order
    /// other servers take is unverified until conformance check C42 (M3-T17).
    func symlinkRequest(id: UInt32, target: [UInt8], link: [UInt8], serverVersion: String?) -> SFTPRequest {
        let isOpenSSH = offersOpenSSHExtension || serverVersion?.hasPrefix("SSH-2.0-OpenSSH") == true
        return isOpenSSH
            ? .symlink(id: id, first: target, second: link)
            : .symlink(id: id, first: link, second: target)
    }
}

/// The body of an `EXTENDED` request.
enum SFTPExtendedRequest: Equatable, Sendable {
    case posixRename(from: [UInt8], to: [UInt8])
    case statvfs(path: [UInt8])
    case fsync(handle: [UInt8])
    case hardlink(existing: [UInt8], link: [UInt8])
    case limits
    /// A length of 0 means to the end of the file.
    case copyData(from: [UInt8], offset: UInt64, length: UInt64, to: [UInt8], targetOffset: UInt64)

    /// nil if the name is not one of SFTPExtension; throws protocolViolation if the body is malformed.
    init?(name: [UInt8], body: [UInt8]) throws {
        guard let known = SFTPExtension.allCases.first(where: { $0.rawValue.utf8.elementsEqual(name) }) else {
            return nil
        }
        // The arguments are read in the order in which they are written here, which is the order on the wire.
        self = try decode(body) { reader in
            switch known {
            case .posixRename: .posixRename(from: try reader.string(), to: try reader.string())
            case .statvfs: .statvfs(path: try reader.string())
            case .fsync: .fsync(handle: try reader.string())
            case .hardlink: .hardlink(existing: try reader.string(), link: try reader.string())
            case .limits: .limits
            case .copyData:
                .copyData(
                    from: try reader.string(), offset: try reader.uint64(), length: try reader.uint64(),
                    to: try reader.string(), targetOffset: try reader.uint64())
            }
        }
    }

    func request(id: UInt32) -> SFTPRequest {
        var writer = SFTPPacketWriter(type: 0)
        let name: SFTPExtension
        switch self {
        case .posixRename(let from, let to):
            name = .posixRename
            writer.string(from)
            writer.string(to)
        case .statvfs(let path):
            name = .statvfs
            writer.string(path)
        case .fsync(let handle):
            name = .fsync
            writer.string(handle)
        case .hardlink(let existing, let link):
            name = .hardlink
            writer.string(existing)
            writer.string(link)
        case .limits:
            name = .limits
        case .copyData(let from, let offset, let length, let to, let targetOffset):
            name = .copyData
            writer.string(from)
            writer.uint64(offset)
            writer.uint64(length)
            writer.string(to)
            writer.uint64(targetOffset)
        }
        return .extended(id: id, name: Array(name.rawValue.utf8), body: writer.body())
    }
}

/// The reply to limits. What the server does not state is 0.
struct SFTPLimits: Equatable, Sendable {
    var packetLength: UInt64
    var readLength: UInt64
    var writeLength: UInt64
    var openHandles: UInt64
}

extension SFTPLimits {
    init(body: [UInt8]) throws {
        self = try decode(body) { reader in
            SFTPLimits(
                packetLength: try reader.uint64(), readLength: try reader.uint64(),
                writeLength: try reader.uint64(), openHandles: try reader.uint64())
        }
    }

    var body: [UInt8] {
        var writer = SFTPPacketWriter(type: 0)
        for value in [packetLength, readLength, writeLength, openHandles] { writer.uint64(value) }
        return writer.body()
    }
}

/// The reply to statvfs.
struct SFTPFileSystemStatistics: Equatable, Sendable {
    var blockSize: UInt64
    var fragmentSize: UInt64
    var blocks: UInt64
    var freeBlocks: UInt64
    var availableBlocks: UInt64
    var files: UInt64
    var freeFiles: UInt64
    var availableFiles: UInt64
    var fileSystemID: UInt64
    var flags: UInt64
    var maximumNameLength: UInt64
}

extension SFTPFileSystemStatistics {
    init(body: [UInt8]) throws {
        self = try decode(body) { reader in
            SFTPFileSystemStatistics(
                blockSize: try reader.uint64(), fragmentSize: try reader.uint64(), blocks: try reader.uint64(),
                freeBlocks: try reader.uint64(), availableBlocks: try reader.uint64(), files: try reader.uint64(),
                freeFiles: try reader.uint64(), availableFiles: try reader.uint64(),
                fileSystemID: try reader.uint64(), flags: try reader.uint64(),
                maximumNameLength: try reader.uint64())
        }
    }

    var body: [UInt8] {
        var writer = SFTPPacketWriter(type: 0)
        for value in [
            blockSize, fragmentSize, blocks, freeBlocks, availableBlocks, files, freeFiles, availableFiles,
            fileSystemID, flags, maximumNameLength,
        ] {
            writer.uint64(value)
        }
        return writer.body()
    }
}

/// Reads the body of an extension, which ends with its last field, as a packet does.
private func decode<Value>(_ body: [UInt8], _ fields: (inout SFTPPacketReader) throws -> Value) throws -> Value {
    var reader = SFTPPacketReader(body, 0..<body.count)
    let value = try fields(&reader)
    guard reader.remaining == 0 else {
        throw VFSError.protocolViolation(detail: "SFTP packet with bytes after its last field")
    }
    return value
}

extension SFTPPacketWriter {
    /// What follows the length and the type: the form in which a request or a reply carries the body of an extension.
    fileprivate consuming func body() -> [UInt8] {
        Array(finish().dropFirst(5))
    }
}
