import Foundation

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
    let decoder: JSONDecoder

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

    func named<Name: RawRepresentable<String>>(_ column: String) throws -> Name {
        guard case .text(let text)? = value(column), let name = Name(rawValue: text) else {
            throw JournalError.unreadable(column: column)
        }
        return name
    }

    func decoded<Decoded: Decodable>(_ column: String) throws -> Decoded {
        guard case .blob(let data)? = value(column), let value = try? decoder.decode(Decoded.self, from: data) else {
            throw JournalError.unreadable(column: column)
        }
        return value
    }

    /// `nil` where the column is NULL.
    func optional<Read>(_ column: String, _ read: (String) throws -> Read) throws -> Read? {
        value(column) == .null ? nil : try read(column)
    }
}
