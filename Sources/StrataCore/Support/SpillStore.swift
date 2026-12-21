import SQLite3
import Foundation

/// How a value is turned into bytes so a ``SpillStore`` can write it to disk.
package struct SpillCoding<Element: Sendable>: Sendable {
    /// Entries kept in memory before the rest go to the temporary file.
    package let threshold: Int
    package let encode: @Sendable (Element) throws -> Data
    package let decode: @Sendable (Data) throws -> Element

    package init(
        threshold: Int,
        encode: @escaping @Sendable (Element) throws -> Data,
        decode: @escaping @Sendable (Data) throws -> Element
    ) {
        self.threshold = max(threshold, 1)
        self.encode = encode
        self.decode = decode
    }
}

extension SpillCoding where Element: Codable {
    /// JSON coding, for the `Codable` overloads of `Rename` and `Transform`.
    package init(threshold: Int) {
        self.init(
            threshold: threshold,
            encode: { try JSONEncoder().encode($0) },
            decode: { try JSONDecoder().decode(Element.self, from: $0) }
        )
    }
}

/// Key-value storage for values captured in `willMigrate` and read back in
/// `didMigrate`, whose memory stays bounded.
///
/// Up to `threshold` entries live in memory. When one more arrives, everything
/// moves to a temporary SQLite file and later entries go straight to it. The
/// file lives in the system temporary directory and is deleted when the store
/// is released.
package final class SpillStore: @unchecked Sendable {

    package struct SpillError: Error, CustomStringConvertible {
        package let message: String
        package var description: String { "SpillStore: \(message)" }
    }

    private let lock = NSLock()
    private let threshold: Int
    private var memory: [String: Data] = [:]
    private var database: OpaquePointer?
    private var insertStatement: OpaquePointer?
    private var selectStatement: OpaquePointer?
    private var fileURL: URL?
    private var appended = 0

    package init(threshold: Int) {
        self.threshold = max(threshold, 1)
    }

    deinit {
        sqlite3_finalize(insertStatement)
        sqlite3_finalize(selectStatement)
        sqlite3_close(database)
        if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
    }

    /// Whether the entries have moved to the temporary file.
    package var isSpilled: Bool {
        lock.lock(); defer { lock.unlock() }
        return database != nil
    }

    /// The temporary file, once the store has spilled.
    package var spillFileURL: URL? {
        lock.lock(); defer { lock.unlock() }
        return fileURL
    }

    /// The number of distinct keys stored.
    package var count: Int {
        lock.lock(); defer { lock.unlock() }
        guard let database else { return memory.count }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT COUNT(*) FROM kv", -1, &statement, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(statement) }
        return sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int64(statement, 0)) : 0
    }

    /// The number of values added with ``append(_:)``.
    package var appendedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return appended
    }

    /// Store `value` under `key`, replacing any earlier value for it.
    package func set(_ key: String, _ value: Data) throws {
        lock.lock(); defer { lock.unlock() }
        try store(key, value)
    }

    /// The value stored under `key`, if any.
    package func get(_ key: String) throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard database != nil, let selectStatement else { return memory[key] }
        defer { sqlite3_reset(selectStatement) }
        sqlite3_bind_text(selectStatement, 1, key, -1, Self.transient)
        switch sqlite3_step(selectStatement) {
        case SQLITE_ROW:
            let count = Int(sqlite3_column_bytes(selectStatement, 0))
            guard count > 0, let bytes = sqlite3_column_blob(selectStatement, 0) else { return Data() }
            return Data(bytes: bytes, count: count)
        case SQLITE_DONE:
            return nil
        default:
            throw SpillError(message: "read failed: \(message())")
        }
    }

    /// Add a value after all earlier ones; read it back with ``element(at:)``.
    package func append(_ value: Data) throws {
        lock.lock(); defer { lock.unlock() }
        try store(Self.key(forIndex: appended), value)
        appended += 1
    }

    /// The value added with ``append(_:)`` at `index`.
    package func element(at index: Int) throws -> Data? {
        try get(Self.key(forIndex: index))
    }

    // MARK: - Private

    private static func key(forIndex index: Int) -> String { "#\(index)" }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func store(_ key: String, _ value: Data) throws {
        guard database != nil, let insertStatement else {
            memory[key] = value
            if memory.count > threshold { try spill() }
            return
        }
        try write(key, value, with: insertStatement)
    }

    private func write(_ key: String, _ value: Data, with statement: OpaquePointer) throws {
        defer { sqlite3_reset(statement) }
        sqlite3_bind_text(statement, 1, key, -1, Self.transient)
        _ = value.withUnsafeBytes { buffer in
            sqlite3_bind_blob(statement, 2, buffer.baseAddress ?? UnsafeRawPointer(bitPattern: 1), Int32(buffer.count), Self.transient)
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw SpillError(message: "write failed: \(message())")
        }
    }

    private func spill() throws {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "strata-spill-\(UUID().uuidString).sqlite")
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let handle else {
            let reason = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            sqlite3_close(handle)
            throw SpillError(message: "cannot create \(url.path): \(reason)")
        }
        database = handle
        fileURL = url

        // The file is scratch space: no journal, no syncing, one transaction
        // that is never committed (it disappears with the file).
        for sql in [
            "PRAGMA journal_mode = OFF",
            "PRAGMA synchronous = OFF",
            "CREATE TABLE kv(k TEXT PRIMARY KEY, v BLOB NOT NULL) WITHOUT ROWID",
            "BEGIN",
        ] {
            guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
                throw SpillError(message: "\(sql) failed: \(message())")
            }
        }
        guard sqlite3_prepare_v2(handle, "INSERT OR REPLACE INTO kv(k, v) VALUES(?1, ?2)", -1, &insertStatement, nil) == SQLITE_OK,
              sqlite3_prepare_v2(handle, "SELECT v FROM kv WHERE k = ?1", -1, &selectStatement, nil) == SQLITE_OK,
              let insertStatement else {
            throw SpillError(message: "prepare failed: \(message())")
        }

        for (key, value) in memory { try write(key, value, with: insertStatement) }
        memory.removeAll()
    }

    private func message() -> String {
        database.map { String(cString: sqlite3_errmsg($0)) } ?? "no database"
    }
}
