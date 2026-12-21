import SQLite3
import Foundation

/// Reads rows straight out of a SwiftData store's SQLite tables.
///
/// SwiftData names the table for an entity `Z<ENTITY>` and each attribute's
/// column `Z<PROPERTY>` (both upper-cased), and every row has an integer
/// primary key `Z_PK`. This reader knows nothing about types: it returns the
/// raw SQLite values and leaves interpretation to the caller.
package enum SQLiteStoreReader {

    package enum Value: Sendable, Equatable {
        case null
        case integer(Int64)
        case real(Double)
        case text(String)
        case blob(Data)
    }

    package struct Row: Sendable {
        /// The row's `Z_PK`.
        package let primaryKey: Int64
        /// The requested columns, in the order they were requested.
        package let values: [Value]
    }

    package struct ReadError: Error, CustomStringConvertible {
        package let message: String
        package var description: String { message }
    }

    /// The `Z<ENTITY>` table SwiftData uses for `entityName`.
    package static func tableName(forEntity entityName: String) -> String {
        "Z" + entityName.uppercased()
    }

    /// The `Z<PROPERTY>` column SwiftData uses for `propertyName`.
    package static func columnName(forProperty propertyName: String) -> String {
        "Z" + propertyName.uppercased()
    }

    /// Every row of `table`, ordered by `Z_PK`, with the given `columns`.
    package static func rows(at url: URL, table: String, columns: [String]) throws -> [Row] {
        let db = try SQLiteStoreBackup.openExisting(url)
        defer { sqlite3_close(db) }

        let selected = (["Z_PK"] + columns).map(quoted).joined(separator: ", ")
        let sql = "SELECT \(selected) FROM \(quoted(table)) ORDER BY Z_PK"

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw ReadError(message: "Cannot read table \(table): \(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(statement) }

        var rows: [Row] = []
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            let values = (0..<columns.count).map { value(in: statement, column: Int32($0) + 1) }
            rows.append(Row(primaryKey: sqlite3_column_int64(statement, 0), values: values))
            step = sqlite3_step(statement)
        }
        guard step == SQLITE_DONE else {
            throw ReadError(message: "Cannot read table \(table): \(String(cString: sqlite3_errmsg(db)))")
        }
        return rows
    }

    private static func value(in statement: OpaquePointer, column: Int32) -> Value {
        switch sqlite3_column_type(statement, column) {
        case SQLITE_INTEGER:
            return .integer(sqlite3_column_int64(statement, column))
        case SQLITE_FLOAT:
            return .real(sqlite3_column_double(statement, column))
        case SQLITE_TEXT:
            return .text(String(cString: sqlite3_column_text(statement, column)))
        case SQLITE_BLOB:
            let count = Int(sqlite3_column_bytes(statement, column))
            guard count > 0, let bytes = sqlite3_column_blob(statement, column) else { return .blob(Data()) }
            return .blob(Data(bytes: bytes, count: count))
        default:
            return .null
        }
    }

    private static func quoted(_ identifier: String) -> String {
        "\"" + identifier.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
