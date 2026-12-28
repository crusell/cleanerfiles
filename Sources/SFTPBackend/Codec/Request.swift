import Foundation
import VFS

/// The flags of `OPEN`. Unknown bits are kept.
struct SFTPOpenFlags: OptionSet, Sendable {
    let rawValue: UInt32

    static let read = SFTPOpenFlags(rawValue: 1)
    static let write = SFTPOpenFlags(rawValue: 2)
    static let append = SFTPOpenFlags(rawValue: 4)
    static let create = SFTPOpenFlags(rawValue: 8)
    static let truncate = SFTPOpenFlags(rawValue: 0x10)
    static let exclusive = SFTPOpenFlags(rawValue: 0x20)
}

/// What the client sends. Paths and handles are bytes: version 3 names no encoding.
enum SFTPRequest: SFTPPacket {
    case initialize(version: UInt32, extensions: [SFTPExtensionPair])
    case open(id: UInt32, path: [UInt8], flags: SFTPOpenFlags, attributes: SFTPAttributes)
    case close(id: UInt32, handle: [UInt8])
    case read(id: UInt32, handle: [UInt8], offset: UInt64, length: UInt32)
    case write(id: UInt32, handle: [UInt8], offset: UInt64, data: Data)
    case lstat(id: UInt32, path: [UInt8])
    case fstat(id: UInt32, handle: [UInt8])
    case setstat(id: UInt32, path: [UInt8], attributes: SFTPAttributes)
    case fsetstat(id: UInt32, handle: [UInt8], attributes: SFTPAttributes)
    case opendir(id: UInt32, path: [UInt8])
    case readdir(id: UInt32, handle: [UInt8])
    case remove(id: UInt32, path: [UInt8])
    case mkdir(id: UInt32, path: [UInt8], attributes: SFTPAttributes)
    case rmdir(id: UInt32, path: [UInt8])
    case realpath(id: UInt32, path: [UInt8])
    case stat(id: UInt32, path: [UInt8])
    case rename(id: UInt32, from: [UInt8], to: [UInt8])
    case readlink(id: UInt32, path: [UInt8])
    /// In the order on the wire. Servers differ in which of the two is the target.
    case symlink(id: UInt32, first: [UInt8], second: [UInt8])
    /// The body is whatever the extension defines.
    case extended(id: UInt32, name: [UInt8], body: [UInt8])

    var typeByte: UInt8 {
        switch self {
        case .initialize: 1
        case .open: 3
        case .close: 4
        case .read: 5
        case .write: 6
        case .lstat: 7
        case .fstat: 8
        case .setstat: 9
        case .fsetstat: 10
        case .opendir: 11
        case .readdir: 12
        case .remove: 13
        case .mkdir: 14
        case .rmdir: 15
        case .realpath: 16
        case .stat: 17
        case .rename: 18
        case .readlink: 19
        case .symlink: 20
        case .extended: 200
        }
    }

    init(from reader: inout SFTPPacketReader) throws {
        // The arguments are read in the order in which they are written here, which is the order on the wire.
        switch try reader.uint8() {
        case 1: self = .initialize(version: try reader.uint32(), extensions: try reader.extensions())
        case 3:
            self = .open(
                id: try reader.uint32(), path: try reader.string(),
                flags: SFTPOpenFlags(rawValue: try reader.uint32()), attributes: try reader.attributes())
        case 4: self = .close(id: try reader.uint32(), handle: try reader.string())
        case 5:
            self = .read(
                id: try reader.uint32(), handle: try reader.string(), offset: try reader.uint64(),
                length: try reader.uint32())
        case 6:
            self = .write(
                id: try reader.uint32(), handle: try reader.string(), offset: try reader.uint64(),
                data: try reader.payload())
        case 7: self = .lstat(id: try reader.uint32(), path: try reader.string())
        case 8: self = .fstat(id: try reader.uint32(), handle: try reader.string())
        case 9:
            self = .setstat(
                id: try reader.uint32(), path: try reader.string(), attributes: try reader.attributes())
        case 10:
            self = .fsetstat(
                id: try reader.uint32(), handle: try reader.string(), attributes: try reader.attributes())
        case 11: self = .opendir(id: try reader.uint32(), path: try reader.string())
        case 12: self = .readdir(id: try reader.uint32(), handle: try reader.string())
        case 13: self = .remove(id: try reader.uint32(), path: try reader.string())
        case 14:
            self = .mkdir(id: try reader.uint32(), path: try reader.string(), attributes: try reader.attributes())
        case 15: self = .rmdir(id: try reader.uint32(), path: try reader.string())
        case 16: self = .realpath(id: try reader.uint32(), path: try reader.string())
        case 17: self = .stat(id: try reader.uint32(), path: try reader.string())
        case 18: self = .rename(id: try reader.uint32(), from: try reader.string(), to: try reader.string())
        case 19: self = .readlink(id: try reader.uint32(), path: try reader.string())
        case 20: self = .symlink(id: try reader.uint32(), first: try reader.string(), second: try reader.string())
        case 200: self = .extended(id: try reader.uint32(), name: try reader.string(), body: try reader.rest())
        default: throw VFSError.unknownSFTPPacketType
        }
    }

    func encoded() -> Data {
        var writer: SFTPPacketWriter
        if case .write(_, _, _, let data) = self {
            writer = SFTPPacketWriter(type: typeByte, payload: data.count)
        } else {
            writer = SFTPPacketWriter(type: typeByte)
        }
        switch self {
        case .initialize(let version, let extensions):
            writer.uint32(version)
            writer.extensions(extensions)
        case .open(let id, let path, let flags, let attributes):
            writer.uint32(id)
            writer.string(path)
            writer.uint32(flags.rawValue)
            writer.attributes(attributes)
        case .read(let id, let handle, let offset, let length):
            writer.uint32(id)
            writer.string(handle)
            writer.uint64(offset)
            writer.uint32(length)
        case .write(let id, let handle, let offset, let data):
            writer.uint32(id)
            writer.string(handle)
            writer.uint64(offset)
            writer.payload(data)
        case .close(let id, let string), .lstat(let id, let string), .fstat(let id, let string),
            .opendir(let id, let string), .readdir(let id, let string), .remove(let id, let string),
            .rmdir(let id, let string), .realpath(let id, let string), .stat(let id, let string),
            .readlink(let id, let string):
            writer.uint32(id)
            writer.string(string)
        case .setstat(let id, let string, let attributes), .fsetstat(let id, let string, let attributes),
            .mkdir(let id, let string, let attributes):
            writer.uint32(id)
            writer.string(string)
            writer.attributes(attributes)
        case .rename(let id, let first, let second), .symlink(let id, let first, let second):
            writer.uint32(id)
            writer.string(first)
            writer.string(second)
        case .extended(let id, let name, let body):
            writer.uint32(id)
            writer.string(name)
            writer.rest(body)
        }
        return writer.finish()
    }
}
