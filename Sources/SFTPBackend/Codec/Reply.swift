import Foundation
import VFS

/// The code of a `STATUS` reply. Unknown codes are kept.
struct SFTPStatusCode: RawRepresentable, Equatable, Sendable {
    let rawValue: UInt32

    static let ok = SFTPStatusCode(rawValue: 0)
    static let endOfFile = SFTPStatusCode(rawValue: 1)
    static let noSuchFile = SFTPStatusCode(rawValue: 2)
    static let permissionDenied = SFTPStatusCode(rawValue: 3)
    static let failure = SFTPStatusCode(rawValue: 4)
    static let badMessage = SFTPStatusCode(rawValue: 5)
    static let noConnection = SFTPStatusCode(rawValue: 6)
    static let connectionLost = SFTPStatusCode(rawValue: 7)
    static let unsupported = SFTPStatusCode(rawValue: 8)
}

/// What the server says about a status. The language comes after the message, so there is none without a message.
struct SFTPStatusText: Equatable, Sendable {
    var message: [UInt8]
    var language: [UInt8]?
}

/// An entry of a `NAME` reply.
struct SFTPName: Equatable, Sendable {
    var filename: [UInt8]
    /// The line `ls -l` would show. Its format is up to the server.
    var longname: [UInt8]
    var attributes: SFTPAttributes
}

/// What the server sends.
enum SFTPReply: SFTPPacket {
    case version(version: UInt32, extensions: [SFTPExtensionPair])
    /// The text is nil if the packet ends after the code, and its language if the packet ends after the message.
    case status(id: UInt32, code: SFTPStatusCode, text: SFTPStatusText?)
    case handle(id: UInt32, handle: [UInt8])
    case data(id: UInt32, data: Data)
    case name(id: UInt32, names: [SFTPName])
    case attributes(id: UInt32, attributes: SFTPAttributes)
    /// The body is whatever the extension defines.
    case extendedReply(id: UInt32, body: [UInt8])

    var typeByte: UInt8 {
        switch self {
        case .version: 2
        case .status: 101
        case .handle: 102
        case .data: 103
        case .name: 104
        case .attributes: 105
        case .extendedReply: 201
        }
    }

    init(from reader: inout SFTPPacketReader) throws {
        // The arguments are read in the order in which they are written here, which is the order on the wire.
        switch try reader.uint8() {
        case 2: self = .version(version: try reader.uint32(), extensions: try reader.extensions())
        case 101:
            self = .status(
                id: try reader.uint32(), code: SFTPStatusCode(rawValue: try reader.uint32()),
                text: try reader.statusText())
        case 102: self = .handle(id: try reader.uint32(), handle: try reader.string())
        case 103: self = .data(id: try reader.uint32(), data: try reader.payload())
        case 104: self = .name(id: try reader.uint32(), names: try reader.names())
        case 105: self = .attributes(id: try reader.uint32(), attributes: try reader.attributes())
        case 201: self = .extendedReply(id: try reader.uint32(), body: try reader.rest())
        default: throw VFSError.unknownSFTPPacketType
        }
    }

    func encoded() -> Data {
        var writer: SFTPPacketWriter
        if case .data(_, let data) = self {
            writer = SFTPPacketWriter(type: typeByte, payload: data.count)
        } else {
            writer = SFTPPacketWriter(type: typeByte)
        }
        switch self {
        case .version(let version, let extensions):
            writer.uint32(version)
            writer.extensions(extensions)
        case .status(let id, let code, let text):
            writer.uint32(id)
            writer.uint32(code.rawValue)
            if let text {
                writer.string(text.message)
                if let language = text.language { writer.string(language) }
            }
        case .handle(let id, let handle):
            writer.uint32(id)
            writer.string(handle)
        case .data(let id, let data):
            writer.uint32(id)
            writer.payload(data)
        case .name(let id, let names):
            writer.uint32(id)
            writer.uint32(UInt32(names.count))
            for name in names {
                writer.string(name.filename)
                writer.string(name.longname)
                writer.attributes(name.attributes)
            }
        case .attributes(let id, let attributes):
            writer.uint32(id)
            writer.attributes(attributes)
        case .extendedReply(let id, let body):
            writer.uint32(id)
            writer.rest(body)
        }
        return writer.finish()
    }
}

extension SFTPPacketReader {
    fileprivate mutating func statusText() throws -> SFTPStatusText? {
        guard remaining > 0 else { return nil }
        let message = try string()
        return SFTPStatusText(message: message, language: remaining > 0 ? try string() : nil)
    }

    fileprivate mutating func names() throws -> [SFTPName] {
        // The smallest entry is two empty strings and no attribute flags.
        let count = try count(ofEntriesOfAtLeast: 12)
        var names: [SFTPName] = []
        for _ in 0..<count {
            names.append(
                SFTPName(filename: try string(), longname: try string(), attributes: try attributes()))
        }
        return names
    }
}
