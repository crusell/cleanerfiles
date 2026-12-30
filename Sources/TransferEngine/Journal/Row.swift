import Foundation
import VFS

extension Database.Value {
    init(_ value: Int) { self = .integer(Int64(value)) }
    init(_ value: Bool) { self = .integer(value ? 1 : 0) }
    /// SQLite has no unsigned integers; the bits are kept.
    init(_ value: UInt64) { self = .integer(Int64(bitPattern: value)) }
    init(_ value: Date) { self = .real(value.timeIntervalSinceReferenceDate) }
    init(_ value: UUID) { self = withUnsafeBytes(of: value.uuid) { .blob(Data($0)) } }
}

/// One row as the types of the model.
struct Row {
    /// The position of each column, shared by all rows of a query.
    let columns: [String: Int]
    let values: [Database.Value]
    let decoder: RowDecoder

    private func value(_ column: String) -> Database.Value? { columns[column].map { values[$0] } }

    func integer(_ column: String) throws -> Int64 {
        guard case .integer(let value)? = value(column) else { throw JournalError.unreadable(column: column) }
        return value
    }

    func int(_ column: String) throws -> Int { Int(try integer(column)) }
    func bool(_ column: String) throws -> Bool { try integer(column) != 0 }
    func unsigned(_ column: String) throws -> UInt64 { UInt64(bitPattern: try integer(column)) }

    func date(_ column: String) throws -> Date {
        guard case .real(let value)? = value(column) else { throw JournalError.unreadable(column: column) }
        return Date(timeIntervalSinceReferenceDate: value)
    }

    func uuid(_ column: String) throws -> UUID {
        guard case .blob(let data)? = value(column), data.count == 16 else {
            throw JournalError.unreadable(column: column)
        }
        return data.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    func text(_ column: String) throws -> String {
        guard case .text(let text)? = value(column) else { throw JournalError.unreadable(column: column) }
        return text
    }

    func named<Name: RawRepresentable<String>>(_ column: String) throws -> Name {
        guard let name = Name(rawValue: try text(column)) else {
            throw JournalError.unreadable(column: column)
        }
        return name
    }

    func decoded<Decoded: Decodable>(_ column: String) throws -> Decoded {
        guard case .blob(let data)? = value(column),
            let value = try? decoder.decode(Decoded.self, from: data, of: column)
        else { throw JournalError.unreadable(column: column) }
        return value
    }

    func location(_ column: String) throws -> Location {
        guard case .blob(let data)? = value(column), let value = try? decoder.location(from: data, of: column) else {
            throw JournalError.unreadable(column: column)
        }
        return value
    }

    /// `nil` where the column is NULL.
    func optional<Read>(_ column: String, _ read: (String) throws -> Read) throws -> Read? {
        value(column) == .null ? nil : try read(column)
    }
}

/// Decodes the JSON values of one query. That takes most of the time in which a large journal opens, and rows that follow
/// each other have much in common, so it keeps the last value of each column. Not for several threads.
final class RowDecoder {
    /// What the locations of the entries of one folder have in common.
    private struct Siblings {
        var folder: VFSPath
        var fileSystem: FileSystemID
        /// The JSON before and after the last component.
        var head: Data
        var tail: Data
    }

    private let decoder = JSONDecoder()
    private var last: [String: (data: Data, value: Any)] = [:]
    private var siblings: [String: Siblings] = [:]

    func decode<Decoded: Decodable>(_ type: Decoded.Type, from data: Data, of column: String) throws -> Decoded {
        if let last = last[column], last.data == data, let value = last.value as? Decoded { return value }
        let value = try decoder.decode(type, from: data)
        last[column] = (data, value)
        return value
    }

    /// Decodes only the name of an entry that is in the folder of the one before it.
    func location(from data: Data, of column: String) throws -> Location {
        if let known = siblings[column], let location = sibling(of: known, from: data) { return location }
        let location = try decoder.decode(Location.self, from: data)
        siblings[column] = commonPart(of: location, from: data)
        return location
    }

    /// Nil if the JSON differs in more than the last component.
    private func sibling(of known: Siblings, from data: Data) -> Location? {
        guard data.count > known.head.count + known.tail.count, data.starts(with: known.head),
            data.suffix(known.tail.count) == known.tail,
            // Fails for anything but one component, such as two of them.
            let name = try? decoder.decode(
                FileName.self, from: data.dropFirst(known.head.count).dropLast(known.tail.count)),
            let path = try? known.folder.appending(name)
        else { return nil }
        return Location(fileSystem: known.fileSystem, path: path)
    }

    /// Nil if it cannot be told where the last component is.
    private func commonPart(of location: Location, from data: Data) -> Siblings? {
        // The JSON of an archive has the path of its file too.
        if case .archive = location.fileSystem { return nil }
        // No string of JSON has a quotation mark in it that is not escaped, so these are the beginning of an object.
        let starts = ["{\"raw\":", "{\"display\":"].compactMap { data.range(of: Data($0.utf8), options: .backwards) }
        guard let folder = location.path.parent, let start = starts.map(\.lowerBound).max(),
            let end = data.range(of: Data("}]".utf8), in: start..<data.endIndex)?.lowerBound,
            // Not if the name has the characters of `end` in it.
            (try? decoder.decode(FileName.self, from: data[start...end])) == location.path.components.last
        else { return nil }
        return Siblings(
            folder: folder, fileSystem: location.fileSystem, head: data[..<start], tail: data[data.index(after: end)...]
        )
    }
}
