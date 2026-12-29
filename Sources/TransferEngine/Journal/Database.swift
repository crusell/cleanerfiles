import Foundation

#if canImport(SQLite3)
    import SQLite3
#else
    import CSQLite
#endif

/// The result code only: SQLite's message can quote what was stored.
package struct DatabaseError: Error, Equatable {
    package var code: Int32

    /// What went wrong, without the detail of an extended code.
    private var primaryCode: Int32 { code & 0xFF }

    /// What the file holds is no database, or not a whole one. Any other error can leave a good file.
    var meansDamage: Bool { primaryCode == SQLITE_CORRUPT || primaryCode == SQLITE_NOTADB }
    var meansDiskFull: Bool { primaryCode == SQLITE_FULL }
    var meansReadOnly: Bool { primaryCode == SQLITE_READONLY }

    static let corrupt = DatabaseError(code: SQLITE_CORRUPT)
}

/// One connection to an SQLite file, with the few calls that the journal needs. Not for use by several tasks at once.
package final class Database {
    package enum Value: Equatable {
        case null
        case integer(Int64)
        case real(Double)
        case text(String)
        case blob(Data)
    }

    private let path: String
    /// Nil once it is closed.
    private var handle: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]

    /// Creates the file if it does not exist.
    package init(path: String) throws {
        var handle: OpaquePointer?
        let code = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard code == SQLITE_OK, let handle else {
            sqlite3_close_v2(handle)
            throw DatabaseError(code: code)
        }
        sqlite3_extended_result_codes(handle, 1)
        // The engine of an app that was just quit can still have the file open for a moment (ADR 0001).
        sqlite3_busy_timeout(handle, 5000)
        self.path = path
        self.handle = handle
    }

    deinit { close() }

    /// Every later call throws and touches no file. Does nothing the second time.
    package func close() { close(keepsLog: false) }

    /// The last connection that closes writes the log into the file and empties or deletes it. With `keepsLog` both stay
    /// as they are, for a file that is damaged or that a newer engine has written.
    func close(keepsLog: Bool) {
        guard let handle else { return }
        // While the reader holds the file, this is not the last connection; and the reader cannot write.
        var reader: OpaquePointer?
        if keepsLog {
            sqlite3_open_v2(path, &reader, SQLITE_OPEN_READONLY, nil)
            sqlite3_exec(reader, "SELECT 1 FROM sqlite_schema LIMIT 1", nil, nil, nil)
        }
        for statement in statements.values { sqlite3_finalize(statement) }
        statements = [:]
        sqlite3_close_v2(handle)
        sqlite3_close_v2(reader)
        self.handle = nil
    }

    /// Throws `corrupt` if the file is damaged. Writes nothing.
    func checkIntegrity() throws {
        guard try run("PRAGMA quick_check(1)") == [[.text("ok")]] else { throw DatabaseError.corrupt }
    }

    /// Runs statements that take no values and whose rows are not wanted.
    package func execute(_ sql: String) throws {
        try check(sqlite3_exec(try connection(), sql, nil, nil, nil))
    }

    /// Runs one statement, which is kept prepared, and returns its rows.
    @discardableResult
    package func run(_ sql: String, _ values: [Value] = []) throws -> [[Value]] {
        try run(sql, values) { $0 }
    }

    /// Makes something of each row as it is read, so that the rows are not all held as well.
    package func run<Element>(
        _ sql: String, _ values: [Value], _ read: ([Value]) throws -> Element
    ) throws -> [Element] {
        let statement = try prepared(sql)
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        for (index, value) in values.enumerated() {
            try check(bind(value, to: statement, at: Int32(index + 1)))
        }
        var rows: [Element] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: try rows.append(read((0..<sqlite3_column_count(statement)).map { column(statement, $0) }))
            case SQLITE_DONE: return rows
            case let code: throw DatabaseError(code: code)
            }
        }
    }

    /// All of `body` or, if it throws, nothing.
    package func transaction<Result>(_ body: () throws -> Result) throws -> Result {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            // Some errors have rolled back already; then this fails and there is nothing left to undo.
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// The rows that the last statement inserted, updated or deleted.
    package var changes: Int { handle.map { Int(sqlite3_changes64($0)) } ?? 0 }

    private func connection() throws -> OpaquePointer {
        guard let handle else { throw DatabaseError(code: SQLITE_MISUSE) }
        return handle
    }

    private func prepared(_ sql: String) throws -> OpaquePointer {
        let handle = try connection()
        if let statement = statements[sql] { return statement }
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(handle, sql, -1, &statement, nil))
        guard let statement else { throw DatabaseError(code: SQLITE_MISUSE) }
        statements[sql] = statement
        return statement
    }

    private func bind(_ value: Value, to statement: OpaquePointer, at index: Int32) -> Int32 {
        // SQLITE_TRANSIENT, a macro that Swift does not import: SQLite makes its own copy.
        let copied = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        switch value {
        case .null: return sqlite3_bind_null(statement, index)
        case .integer(let integer): return sqlite3_bind_int64(statement, index, integer)
        case .real(let real): return sqlite3_bind_double(statement, index, real)
        case .text(let text): return sqlite3_bind_text(statement, index, text, -1, copied)
        case .blob(let data):
            // A null pointer would bind NULL instead of an empty blob.
            guard !data.isEmpty else { return sqlite3_bind_zeroblob(statement, index, 0) }
            return data.withUnsafeBytes {
                sqlite3_bind_blob64(statement, index, $0.baseAddress, sqlite3_uint64($0.count), copied)
            }
        }
    }

    private func column(_ statement: OpaquePointer, _ index: Int32) -> Value {
        switch sqlite3_column_type(statement, index) {
        case SQLITE_INTEGER: .integer(sqlite3_column_int64(statement, index))
        case SQLITE_FLOAT: .real(sqlite3_column_double(statement, index))
        case SQLITE_TEXT: .text(sqlite3_column_text(statement, index).map { String(cString: $0) } ?? "")
        case SQLITE_BLOB:
            .blob(
                sqlite3_column_blob(statement, index).map {
                    Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, index)))
                } ?? Data())
        default: .null
        }
    }

    private func check(_ code: Int32) throws {
        guard code == SQLITE_OK else { throw DatabaseError(code: code) }
    }
}
