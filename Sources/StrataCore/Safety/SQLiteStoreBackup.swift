import SQLite3
import Foundation

/// Copies a SQLite database using the official online backup API.
///
/// Unlike a raw filesystem copy, `sqlite3_backup_*` reads the committed
/// state of the source database — including any outstanding Write-Ahead Log
/// (WAL) frames — into a clean, WAL-free destination file. The source can
/// be an open live store; the backup sees only fully committed transactions.
package enum SQLiteStoreBackup {

    /// How long a connection waits for a lock held by another connection
    /// (for example SwiftData still closing or checkpointing the store)
    /// before failing with `SQLITE_BUSY`.
    package static let busyTimeoutMilliseconds: Int32 = 2_000

    package enum BackupError: Error, CustomStringConvertible {
        case cannotOpenSource(URL, Int32)
        case cannotOpenDestination(URL, Int32)
        case initFailed(String)
        case stepFailed(Int32, String)

        package var description: String {
            switch self {
            case .cannotOpenSource(let url, let code):
                return "Cannot open source store at \(url.path) (sqlite error \(code))"
            case .cannotOpenDestination(let url, let code):
                return "Cannot open destination at \(url.path) (sqlite error \(code))"
            case .initFailed(let msg):
                return "sqlite3_backup_init failed: \(msg)"
            case .stepFailed(let code, let msg):
                return "sqlite3_backup_step failed with code \(code): \(msg)"
            }
        }
    }

    /// Read the `NSStoreModelVersionIdentifiers` array from the binary plist
    /// stored in `Z_METADATA.Z_PLIST`.
    ///
    /// SwiftData writes the current schema's `VersionedSchema.versionIdentifier`
    /// string(s) here. This gives us the store's actual "current schema version"
    /// for the `HookContext.sourceVersion` field — far more meaningful than
    /// the plan's first-stage schema name, which is often many versions behind
    /// the store's real state.
    ///
    /// Returns `nil` if the store can't be opened, has no `Z_METADATA`, or the
    /// plist is missing or malformed.
    package static func readModelVersionIdentifiers(at url: URL) -> [String]? {
        guard let dict = readStoreMetadata(at: url),
              let identifiers = dict["NSStoreModelVersionIdentifiers"] as? [String] else { return nil }
        return identifiers.filter { !$0.isEmpty }
    }

    /// Read the `NSStoreModelVersionHashes` dictionary (entity name to
    /// version hash) from the same plist.
    ///
    /// Core Data records a hash of each entity's definition here, so it
    /// changes whenever a model changes, even when the `versionIdentifier`
    /// does not. Returns `nil` if it can't be read.
    package static func readModelVersionHashes(at url: URL) -> [String: Data]? {
        guard let dict = readStoreMetadata(at: url),
              let hashes = dict["NSStoreModelVersionHashes"] as? [String: Data],
              !hashes.isEmpty else { return nil }
        return hashes
    }

    /// The decoded `Z_METADATA.Z_PLIST` of a store, or `nil` if the store
    /// can't be opened or has no readable metadata.
    private static func readStoreMetadata(at url: URL) -> [String: Any]? {
        guard let db = try? openExisting(url) else { return nil }
        defer { sqlite3_close(db) }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT Z_PLIST FROM Z_METADATA LIMIT 1", -1, &stmt, nil) == SQLITE_OK,
              let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }

        let byteCount = sqlite3_column_bytes(stmt, 0)
        guard byteCount > 0, let rawPtr = sqlite3_column_blob(stmt, 0) else { return nil }
        let data = Data(bytes: rawPtr, count: Int(byteCount))

        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) else { return nil }
        return plist as? [String: Any]
    }

    /// Copy the committed state of `source` into `destination` atomically.
    ///
    /// - Parameters:
    ///   - source: Path to the primary `.store` file. The `-wal` and `-shm`
    ///     companions are read implicitly by SQLite if present.
    ///   - destination: Output path. Created if it does not exist; overwritten
    ///     if it does.
    package static func copy(from source: URL, to destination: URL) throws {
        let srcDB = try openExisting(source)
        defer { sqlite3_close(srcDB) }

        var dstDB: OpaquePointer?
        let createRC = sqlite3_open(destination.path, &dstDB)
        guard createRC == SQLITE_OK, let dstDB else {
            sqlite3_close(dstDB)
            throw BackupError.cannotOpenDestination(destination, createRC)
        }
        defer { sqlite3_close(dstDB) }
        sqlite3_busy_timeout(dstDB, busyTimeoutMilliseconds)

        guard let backup = sqlite3_backup_init(dstDB, "main", srcDB, "main") else {
            let msg = String(cString: sqlite3_errmsg(dstDB))
            throw BackupError.initFailed(msg)
        }
        defer { sqlite3_backup_finish(backup) }

        // -1 copies all pages in a single step; fine for migration-time use.
        let stepRC = sqlite3_backup_step(backup, -1)
        guard stepRC == SQLITE_DONE else {
            // The failure can come from either side; report both.
            let src = String(cString: sqlite3_errmsg(srcDB))
            let dst = String(cString: sqlite3_errmsg(dstDB))
            throw BackupError.stepFailed(stepRC, "source: \(src); destination: \(dst)")
        }
    }

    /// Open an existing store for reading, with the busy timeout set.
    ///
    /// Tries read-write first (without `SQLITE_OPEN_CREATE`, so a missing
    /// file is still an error). A read-only connection cannot create the
    /// WAL index (`-shm`), so on a WAL store whose `-shm` is missing every
    /// read fails with `SQLITE_CANTOPEN`. Strata never writes through this
    /// connection. Falls back to read-only for stores that aren't writable.
    package static func openExisting(_ url: URL) throws -> OpaquePointer {
        var lastRC: Int32 = SQLITE_CANTOPEN
        for flags in [SQLITE_OPEN_READWRITE, SQLITE_OPEN_READONLY] {
            var db: OpaquePointer?
            let rc = sqlite3_open_v2(url.path, &db, flags | SQLITE_OPEN_NOMUTEX, nil)
            if rc == SQLITE_OK, let db {
                sqlite3_busy_timeout(db, busyTimeoutMilliseconds)
                return db
            }
            sqlite3_close(db)
            lastRC = rc
        }
        throw BackupError.cannotOpenSource(url, lastRC)
    }
}
