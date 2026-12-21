import Foundation

/// How long ``SafeModelContainer/make(for:plan:storeURL:safety:backupPolicy:cloudKitDatabase:configurations:)``
/// keeps pre-migration backups, and where it puts them.
///
/// The default reproduces Strata's original behaviour: backups live in a
/// `.strata-backups/` folder next to the store and are deleted 7 days after a
/// successful migration.
///
/// ```swift
/// // Keep only the 2 newest backups, in Application Support.
/// let policy = BackupPolicy(maxBackups: 2, directory: backupsFolder)
/// ```
public struct BackupPolicy: Sendable, Equatable {

    /// Backups older than this many days are deleted after a successful
    /// migration. Default 7. Values below 0 are treated as 0, which deletes
    /// every backup, including the one just taken, once the migration
    /// succeeds.
    public var retentionDays: Int

    /// The most backups to keep after a successful migration; the oldest are
    /// deleted first. `nil` (the default) means no limit. Values below 1 are
    /// treated as 1.
    public var maxBackups: Int?

    /// Where backups are written. `nil` (the default) uses a
    /// `.strata-backups/` folder next to the store.
    ///
    /// With a custom folder, Strata creates a subfolder named after the store
    /// file inside it, so several stores can share one folder without their
    /// backups counting against each other's `maxBackups`. Crash recovery
    /// restores the backup path recorded in the journal, so changing this
    /// between launches never strands a backup that recovery needs.
    public var directory: URL?

    public init(retentionDays: Int = 7, maxBackups: Int? = nil, directory: URL? = nil) {
        self.retentionDays = retentionDays
        self.maxBackups = maxBackups
        self.directory = directory
    }

    /// 7 days, no count limit, next to the store.
    public static let `default` = BackupPolicy()
}
