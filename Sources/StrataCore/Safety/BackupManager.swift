import Foundation

/// Copies a SwiftData store to a sibling backup directory and restores
/// from one on rollback.
///
/// Backup uses ``SQLiteStoreBackup`` (the sqlite3 online backup API) rather
/// than a raw filesystem copy. This guarantees a WAL-consistent snapshot:
/// the destination is a clean, WAL-free `.store` file that contains all
/// committed transactions from the source, regardless of whether a `-wal`
/// file was present at copy time.
package struct BackupManager {

    /// Where backups are placed: by default a sibling directory of the store
    /// named `.strata-backups/`, or a folder named after the store inside
    /// ``BackupPolicy/directory``. Each backup is a timestamped subdirectory.
    package let backupRoot: URL
    package let storeURL: URL
    package let policy: BackupPolicy

    package init(storeURL: URL, policy: BackupPolicy = .default) {
        self.storeURL = storeURL
        self.policy = policy
        if let directory = policy.directory {
            self.backupRoot = directory
                .appending(path: storeURL.lastPathComponent, directoryHint: .isDirectory)
        } else {
            self.backupRoot = storeURL
                .deletingLastPathComponent()
                .appending(path: ".strata-backups", directoryHint: .isDirectory)
        }
    }

    /// Create a backup and return its directory URL, or `nil` if the store
    /// does not yet exist (first launch — nothing to back up).
    package func makeBackup() throws -> URL? {
        // On first install the store file hasn't been created yet. There is
        // nothing to back up, and trying would throw SQLITE_CANTOPEN.
        guard FileManager.default.fileExists(atPath: storeURL.path) else {
            StrataLog.safety.notice("Skipping backup — no store at \(storeURL.lastPathComponent, privacy: .public) (first launch)")
            return nil
        }

        try FileManager.default.createDirectory(
            at: backupRoot, withIntermediateDirectories: true
        )
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        // The timestamp has one-second resolution; the suffix keeps two
        // backups taken in the same second from colliding.
        let suffix = UUID().uuidString.prefix(8)
        let dir = backupRoot.appending(path: "backup-\(stamp)-\(suffix)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)

        do {
            // Use the SQLite online backup API for a WAL-consistent snapshot.
            // Produces a single, clean .store file — no WAL/SHM companion needed.
            // `.externalStorage` values live outside it and are copied too.
            let dest = dir.appending(path: storeURL.lastPathComponent)
            try SQLiteStoreBackup.copy(from: storeURL, to: dest)
            // After the store: every file it references exists by now.
            try ExternalStorage.copy(from: storeURL, to: dest)
            StrataLog.safety.notice("Backup created at \(dir.path, privacy: .public)")
            return dir
        } catch {
            // Clean up the failed backup subdirectory.
            try? FileManager.default.removeItem(at: dir)
            // If backupRoot is now empty (only entry was this failed backup),
            // remove it too so we don't leave a stray .strata-backups/ directory.
            if let remaining = try? FileManager.default.contentsOfDirectory(atPath: backupRoot.path),
               remaining.isEmpty {
                try? FileManager.default.removeItem(at: backupRoot)
            }
            throw MigrationError.backupFailed(underlying: error, path: storeURL)
        }
    }

    /// Restore the store from a previously-created backup directory.
    ///
    /// The backup is copied beside the store before any live file is touched,
    /// so a backup that is missing or can't be read leaves the store as it
    /// was. Then the current `.store` / `-wal` / `-shm` are deleted and the
    /// copy is renamed into place, so the restored state starts clean.
    ///
    /// If the process dies partway, the plan is still open in the journal and
    /// the next `make` restores the same backup again.
    package func restore(from backupDir: URL) throws {
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: stagedStoreURL.path) {
                try fm.removeItem(at: stagedStoreURL)   // left by an interrupted restore
            }
            try fm.copyItem(at: backupDir.appending(path: storeURL.lastPathComponent), to: stagedStoreURL)
            // Only adds files, so a failure here leaves the live store as it was.
            try ExternalStorage.restoreMissing(
                from: backupDir.appending(path: storeURL.lastPathComponent), to: storeURL
            )
            for url in storeAndCompanions() where fm.fileExists(atPath: url.path) {
                try fm.removeItem(at: url)
            }
            try fm.moveItem(at: stagedStoreURL, to: storeURL)
            StrataLog.safety.notice("Restored store from \(backupDir.path, privacy: .public)")
        } catch {
            try? fm.removeItem(at: stagedStoreURL)
            throw MigrationError.rollbackFailed(underlying: error, attemptedRestoreFrom: backupDir)
        }
    }

    /// Where a restore puts its copy of the backup before swapping it in:
    /// beside the store, so the swap is a rename on the same volume.
    package var stagedStoreURL: URL {
        storeURL.deletingLastPathComponent()
            .appending(path: ".strata-restore-\(storeURL.lastPathComponent)", directoryHint: .notDirectory)
    }

    /// Best-effort: apply the policy's retention to the backups in
    /// ``backupRoot``. Called after a successful migration to bound disk
    /// usage. Only folders named `backup-*` that hold this store's file are
    /// touched.
    package func prune() {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: backupRoot, includingPropertiesForKeys: [.creationDateKey]
        ) else { return }

        // Creation date is stable — backup dirs are written once and never
        // modified in place, so modification date can drift on APFS.
        var backups: [(url: URL, created: Date)] = entries.compactMap { entry in
            // Stores in one folder share `.strata-backups/`, so only folders
            // holding this store's file are this store's backups.
            guard entry.lastPathComponent.hasPrefix("backup-"),
                  FileManager.default.fileExists(atPath: entry.appending(path: storeURL.lastPathComponent).path),
                  let created = (try? entry.resourceValues(forKeys: [.creationDateKey]))?.creationDate
            else { return nil }
            return (entry, created)
        }
        backups.sort { $0.created > $1.created }   // newest first

        let cutoff = Date().addingTimeInterval(-Double(max(0, policy.retentionDays)) * 86_400)
        var doomed = backups.filter { $0.created < cutoff }
        var kept = backups.filter { $0.created >= cutoff }
        if let limit = policy.maxBackups, kept.count > max(1, limit) {
            doomed.append(contentsOf: kept[max(1, limit)...])
            kept = Array(kept[..<max(1, limit)])
        }

        for backup in doomed {
            StrataLog.safety.notice("Pruning backup: \(backup.url.lastPathComponent, privacy: .public) (age: \(Int(-backup.created.timeIntervalSinceNow / 86_400), privacy: .public) days)")
            try? FileManager.default.removeItem(at: backup.url)
        }
    }

    /// The store file and SQLite's `-wal` / `-shm` companions, which are
    /// named by appending to the full store path (with or without extension).
    private func storeAndCompanions() -> [URL] {
        [
            storeURL,
            URL(fileURLWithPath: storeURL.path + "-wal"),
            URL(fileURLWithPath: storeURL.path + "-shm"),
        ]
    }
}
