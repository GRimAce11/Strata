import Foundation

/// Detects and recovers from migrations that were interrupted by a crash,
/// jetsam kill, or power loss.
///
/// Call ``checkAndRecover()`` at the very start of ``SafeModelContainer/make``
/// — before any new migration state is written — so that a corrupt store from
/// a prior launch is always repaired before a new migration attempt begins.
///
/// ## Detection mechanism
///
/// The coordinator reads the ``MigrationJournal`` for the store and looks for
/// a `migrationStarted` entry with no subsequent `migrationCompleted` or
/// `rollbackCompleted` or `migrationFailed`. If found, the previous migration session did not finish
/// cleanly.
///
/// ## Recovery strategy
///
/// If the journal recorded a backup for the interrupted plan and it still
/// exists, the coordinator restores it and writes a `crashRecoveryApplied`
/// entry. If not (e.g. the migration was running with `.safety = .none`), it
/// writes `crashRecoverySkipped`, logs a fault and allows
/// SwiftData to open the potentially-inconsistent store — the store may be
/// unreadable, in which case SwiftData will surface its own error.
package struct MigrationRecoveryCoordinator: Sendable {

    package enum RecoveryResult: Sendable {
        /// Journal is clean — no interrupted migration detected.
        case noRecoveryNeeded
        /// An interrupted migration was detected and the store was restored
        /// from the most recent backup.
        case recoveredFromBackup(backupURL: URL)
        /// An interrupted migration was detected but no backup was available.
        /// The store may be in an inconsistent state.
        case noBackupAvailable(priorPlanID: String)
    }

    private let journal: MigrationJournal
    private let backupManager: BackupManager

    package init(storeURL: URL) {
        self.journal = MigrationJournal(storeURL: storeURL)
        self.backupManager = BackupManager(storeURL: storeURL)
    }

    /// Check for an incomplete prior migration and restore from backup if one
    /// is found. Safe to call on every launch — returns immediately when no
    /// recovery is needed.
    ///
    /// Only the backup recorded for the interrupted plan is restored. Every
    /// open plan is closed in the journal, so recovery runs at most once per
    /// interruption.
    ///
    /// - Throws: ``MigrationError/rollbackFailed`` if a backup exists but the
    ///   restore operation itself fails. The plan stays open, so the next
    ///   launch tries again.
    @discardableResult
    package func checkAndRecover() throws -> RecoveryResult {
        let openPlanIDs = journal.findIncompletePlanIDs()
        guard let incompletePlanID = openPlanIDs.last else {
            return .noRecoveryNeeded
        }

        StrataLog.safety.error(
            "[Strata] Incomplete migration detected (planID: \(incompletePlanID, privacy: .public)) — prior launch likely crashed mid-migration. Attempting recovery."
        )

        // Older open plans (left by earlier versions of this journal logic)
        // are superseded by the most recent one; close them without restoring.
        for olderID in openPlanIDs.dropLast() {
            journal.append(.crashRecoverySkipped(
                priorPlanID: olderID,
                reason: "superseded by later plan \(incompletePlanID)"
            ))
        }

        // Restore the backup taken for this plan, never a newer or older one.
        if let path = journal.backupPath(forPlanID: incompletePlanID) {
            let backupURL = URL(fileURLWithPath: path, isDirectory: true)
            // Check for the store file, not the folder: a kill while the
            // backup was being deleted after an earlier restore can leave the
            // folder empty, and that is no backup.
            let backupStore = backupURL.appending(path: backupManager.storeURL.lastPathComponent)
            if FileManager.default.fileExists(atPath: backupStore.path) {
                StrataLog.safety.notice(
                    "[Strata] Restoring from backup: \(backupURL.path, privacy: .public)"
                )
                try backupManager.restore(from: backupURL)
                // The store now matches this backup, and the next attempt
                // takes its own. Keeping it would add one full copy per
                // interrupted launch.
                try? FileManager.default.removeItem(at: backupURL)

                journal.append(.crashRecoveryApplied(
                    priorPlanID: incompletePlanID,
                    restoredFrom: backupURL.path
                ))

                StrataLog.safety.notice(
                    "[Strata] Crash recovery complete — store restored to pre-migration state."
                )
                return .recoveredFromBackup(backupURL: backupURL)
            }
        }

        // No backup for this plan — log a fault, close the plan so it is not
        // reported on every launch, and let SwiftData try to open the store.
        StrataLog.safety.fault(
            "[Strata] Crash recovery failed — no backup found for incomplete migration (planID: \(incompletePlanID, privacy: .public)). Store may be inconsistent. Use safety: .backupAndRollback to enable automatic recovery."
        )
        journal.append(.crashRecoverySkipped(
            priorPlanID: incompletePlanID,
            reason: "no backup recorded for this plan"
        ))
        return .noBackupAvailable(priorPlanID: incompletePlanID)
    }
}
