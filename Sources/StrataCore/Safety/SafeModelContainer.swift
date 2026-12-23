import Foundation
import SwiftData

/// The primary entry point for running a Strata-managed migration.
///
/// `SafeModelContainer.make(...)` is a drop-in replacement for
/// `ModelContainer(for:migrationPlan:configurations:)` that adds:
///
/// - Automatic backup of the store before migration.
/// - Optional automatic rollback if migration throws.
/// - Plan validation before migration begins.
/// - Pre/post hooks defined on the plan.
/// - Structured ``MigrationError`` reporting.
///
/// The returned `ModelContainer` is identical to what SwiftData would have
/// produced on its own — Strata's machinery is invisible at the app's
/// data-access layer.
public enum SafeModelContainer {

    /// Determines what Strata does when migration fails.
    public enum Safety: Sendable, Equatable {
        /// Run the migration with no Strata-side safety net. Failures
        /// throw, the store is left in whatever state SwiftData wrote.
        /// Use this only in tests that explicitly want to observe
        /// partial state.
        case none

        /// Take a backup before migration, keep it on success, and do not
        /// roll back on failure. Useful when you would rather surface the
        /// failure to the user and let them choose what to do.
        case backupOnly

        /// Take a backup before migration. If migration throws, the store is
        /// restored from the backup by the next `make` (before any container
        /// opens), so the next launch starts from a known-good state. The
        /// default.
        case backupAndRollback
    }

    /// Interrupted attempts at one migration (per app version) after which
    /// Strata stops retrying it.
    private static let maxInterruptedAttempts = 2

    /// Run the migration described by `plan` and return a container open
    /// at the destination schema.
    ///
    /// - Parameters:
    ///   - schema: The current (destination) `Schema`, typically built
    ///     from the latest `VersionedSchema`.
    ///   - plan: A Strata ``MigrationPlan``.
    ///   - storeURL: Filesystem URL of the SwiftData store.
    ///   - safety: Backup/rollback behavior. Defaults to
    ///     ``Safety/backupAndRollback``.
    ///   - backupPolicy: How long backups are kept and where they are
    ///     written. Defaults to ``BackupPolicy/default`` (7 days, next to the
    ///     store).
    ///   - cloudKitDatabase: CloudKit database for the primary store. Pass
    ///     `.private("iCloud.com.example.MyApp")` or `.automatic` if the
    ///     store is iCloud-synced; omit (`nil`, the default) for a
    ///     local-only store.
    ///
    ///     When non-nil, safety is automatically capped at
    ///     ``Safety/backupOnly`` — rolling back a CloudKit store risks iCloud
    ///     sync conflicts because schema changes may already have been
    ///     propagated to the cloud before rollback runs. The local backup is
    ///     still retained for manual recovery.
    ///   - configurations: Additional `ModelConfiguration` values passed
    ///     straight through to SwiftData (e.g. for sharing). The primary
    ///     configuration is built from `schema`, `storeURL`, and
    ///     `cloudKitDatabase`.
    ///   - progress: Called with ``MigrationProgress`` events while custom
    ///     stages run. It runs on the thread SwiftData migrates on, not the
    ///     main actor, and the migration waits for it, so keep it quick and
    ///     hop to the main actor to update UI. `nil` (the default) reports
    ///     nothing and costs nothing.
    @discardableResult
    public static func make(
        for schema: Schema,
        plan: MigrationPlan,
        storeURL: URL,
        safety: Safety = .backupAndRollback,
        backupPolicy: BackupPolicy = .default,
        cloudKitDatabase: ModelConfiguration.CloudKitDatabase? = nil,
        configurations: [ModelConfiguration] = [],
        progress: MigrationProgressHandler? = nil
    ) async throws -> ModelContainer {

        let startedAt = Date()

        // 0. Crash recovery — check for an incomplete migration from a prior
        //    launch (crash, jetsam, power loss) and restore from backup if found.
        //    Must run before any new migration state is written.
        try MigrationRecoveryCoordinator(storeURL: storeURL).checkAndRecover()

        // 1. Static validation — cheap, runs before touching the store.
        let validationErrors = plan.validate()
        if !validationErrors.isEmpty {
            throw MigrationError.validationFailed(reasons: validationErrors)
        }

        // 2. CloudKit safety cap: rolling back a CloudKit-synced store risks
        //    sync conflicts because SwiftData may have already propagated the
        //    schema change to iCloud before the local rollback runs. Cap at
        //    .backupOnly so the backup is retained for manual recovery, but
        //    automatic store replacement is skipped.
        //    Note: Optional<CloudKitDatabase> != nil does not require Equatable.
        let isCloudKit = cloudKitDatabase != nil
        let effectiveSafety: Safety
        if isCloudKit && safety == .backupAndRollback {
            StrataLog.safety.warning(
                "[Strata] CloudKit store detected — downgrading safety from .backupAndRollback to .backupOnly. Rolling back a CloudKit-synced store risks iCloud sync conflicts; the backup is kept if migration fails."
            )
            effectiveSafety = .backupOnly
        } else {
            effectiveSafety = safety
        }

        // Container setup, shared by the fast path and the migration path.
        // SwiftData requires a SchemaMigrationPlan-conforming TYPE (not a
        // value), so the plan's stages are installed into the static bridge for
        // the duration of ModelContainer.init. MigrationRuntime serializes
        // this via actor isolation — only one migration holds the bridge slot
        // at a time; others wait in the actor queue.
        let primary = ModelConfiguration(schema: schema, url: storeURL, cloudKitDatabase: cloudKitDatabase ?? .none)

        // Strip any caller-supplied configuration whose URL matches storeURL.
        // Passing two configurations for the same store causes undefined
        // behaviour in SwiftData. Log a warning so the caller knows.
        let extraConfigurations = configurations.filter { $0.url != storeURL }
        if extraConfigurations.count != configurations.count {
            let dropped = configurations.count - extraConfigurations.count
            StrataLog.safety.warning(
                "[Strata] Dropped \(dropped, privacy: .public) configuration(s) whose URL matched storeURL — the primary store configuration is added automatically."
            )
        }

        func openContainer() async throws -> ModelContainer {
            // Build the stages here, not once outside: `MigrationStage` isn't
            // Sendable, so each call must send its own, freshly made value to
            // the actor (Swift 6.0/6.1 reject sending a captured one).
            try await MigrationRuntime.shared.perform(
                schemas: plan.schemas,
                stages: SchemaMigrationPlanFactory.stages(for: plan, progress: progress),
                _MigrationWorkBox {
                    try ModelContainer(
                        for: schema,
                        migrationPlan: _StrataAppleBridgePlan.self,
                        configurations: [primary] + extraConfigurations
                    )
                }
            )
        }

        // Fast path: the store already records the destination version, so
        // there is nothing to migrate. Skip the backup (a full copy of the
        // store), the journal writes and the hooks, which would otherwise
        // run on every launch. Any doubt (no identifier, a different one, no
        // store yet) takes the full path below.
        if let destination = plan.stages.last?.toSchema,
           storeIsCurrent(at: storeURL, destination: destination, verifyModelHashes: !isCloudKit) {
            StrataLog.safety.debug(
                "[Strata] \(storeURL.lastPathComponent, privacy: .public) is already at the destination version; opening without backup"
            )
            do {
                return try await openContainer()
            } catch {
                throw MigrationError.migrationFailed(underlying: error, backupAvailableAt: nil)
            }
        }

        // 3. Read the store's model version identifiers: they tell us later
        //    whether a migration ran, and give HookContext.sourceVersion the
        //    store's actual schema rather than the plan's first stage.
        let identifiersBefore = SQLiteStoreBackup.readModelVersionIdentifiers(at: storeURL)
        let hashesBefore = SQLiteStoreBackup.readModelVersionHashes(at: storeURL)
        let sourceVersion = identifiersBefore?.first
            ?? plan.stages.first.map { String(describing: $0.fromSchema) } ?? "?"
        let destinationVersion = plan.stages.last.map { String(describing: $0.toSchema) } ?? "?"

        // Stop retrying a migration the system keeps killing. Recovery above
        // has already restored the store, so this only refuses to start
        // another attempt (and take another backup).
        let appVersion = MigrationJournal.currentAppVersion
        let interrupted = MigrationJournal(storeURL: storeURL)
            .interruptedAttempts(toVersion: destinationVersion, appVersion: appVersion)
        if interrupted >= maxInterruptedAttempts {
            StrataLog.safety.fault(
                "[Strata] Migration to \(destinationVersion, privacy: .public) was interrupted \(interrupted, privacy: .public) times; not retrying until the app is updated."
            )
            throw MigrationError.migrationRepeatedlyInterrupted(attempts: interrupted)
        }

        // 4. Optional backup. makeBackup() returns nil on first launch
        //    (store doesn't exist yet) — nothing to back up.
        let backup: URL?
        if effectiveSafety != .none {
            backup = try BackupManager(storeURL: storeURL, policy: backupPolicy).makeBackup()
        } else {
            backup = nil
        }

        // 5. Journal — record migration start. This entry is the crash-detection
        //    anchor: if the process dies before migrationCompleted is written,
        //    the next launch's MigrationRecoveryCoordinator will find an
        //    incomplete planID and auto-restore.
        let planID = UUID().uuidString
        let journal = MigrationJournal(storeURL: storeURL)
        journal.append(.migrationStarted(
            planID: planID,
            fromVersion: sourceVersion,
            toVersion: destinationVersion,
            storeFile: storeURL.lastPathComponent,
            appVersion: appVersion
        ))
        if let backup {
            journal.append(.backupCreated(planID: planID, backupPath: backup.path))
        }

        // Handles a failure in this launch. With `.backupAndRollback` and a
        // backup, the restore is deferred: the plan stays open in the journal
        // and the next `make` restores it before any container exists.
        // Restoring here would delete and replace the store files while
        // SwiftData, or a hook, may still hold a connection to them. Otherwise
        // there is nothing to restore, so the plan is closed right away;
        // without the closing entry the next launch would treat the failure
        // as a crash.
        func recordFailure(reason: String) {
            if effectiveSafety == .backupAndRollback, let backup {
                journal.append(.rollbackStarted(planID: planID, reason: reason))
                StrataLog.safety.error(
                    "[Strata] Migration failed; the store will be restored from \(backup.path, privacy: .public) on the next launch"
                )
            } else {
                journal.append(.migrationFailed(planID: planID, reason: reason))
            }
        }

        // 6. Pre-migration hook. It receives the store URL and may have
        //    written to the store, so a failure rolls back like a failed
        //    migration. The hook's own error is rethrown unchanged.
        if let pre = plan.preMigration {
            let ctx = MigrationPlan.HookContext(
                storeURL: storeURL,
                sourceVersion: sourceVersion,
                destinationVersion: destinationVersion
            )
            do {
                try pre(ctx)
            } catch {
                recordFailure(reason: "preMigration hook failed: \(error)")
                throw error
            }
        }

        // 7. Open the container; SwiftData runs the migration stages here.
        let container: ModelContainer
        do {
            container = try await openContainer()
        } catch {
            // Migration itself failed — restore from backup if the safety
            // level allows, and close the plan in the journal.
            recordFailure(reason: "migration failed: \(error)")
            throw MigrationError.migrationFailed(underlying: error, backupAvailableAt: backup)
        }

        // 8. Determine whether migration actually ran by comparing the model
        //    version identifiers SwiftData records in the store. (Z_VERSION
        //    is Core Data's store-format version and does not change on a
        //    migration, so it can't be used here.) If we can't tell, assume
        //    it ran and keep the backup.
        //    A changed entity hash also counts: SwiftData can change the
        //    store on open when a model changed without a new identifier.
        let identifiersAfter = SQLiteStoreBackup.readModelVersionIdentifiers(at: storeURL)
        let hashesAfter = SQLiteStoreBackup.readModelVersionHashes(at: storeURL)
        let hashesChanged = hashesBefore != nil && hashesAfter != nil && hashesBefore != hashesAfter
        let migrationRan = identifiersBefore == nil
            || identifiersAfter == nil
            || identifiersBefore != identifiersAfter
            || hashesChanged

        if let backup {
            if migrationRan {
                StrataLog.safety.notice(
                    "[Strata] Migration succeeded for \(storeURL.lastPathComponent, privacy: .public)"
                )
                BackupManager(storeURL: storeURL, policy: backupPolicy).prune()
            } else {
                // No migration ran — the store was already current. Discard the
                // tentative backup so we don't accumulate one per launch.
                try? FileManager.default.removeItem(at: backup)
                StrataLog.safety.notice(
                    "[Strata] No migration needed for \(storeURL.lastPathComponent, privacy: .public); tentative backup discarded"
                )
            }
        }

        // 9. Journal — record completion. This is what MigrationRecoveryCoordinator
        //    looks for on the next launch to confirm the migration finished cleanly.
        let durationMs = Int64(Date().timeIntervalSince(startedAt) * 1000)
        journal.append(.migrationCompleted(
            planID: planID,
            durationMs: durationMs,
            migrationRan: migrationRan
        ))
        // Keep the journal bounded. Every plan in it is closed at this point
        // (recovery ran at the start), so dropping old entries loses nothing
        // that recovery needs.
        journal.compact(keepingDays: 90)

        // 10. Post-migration hook. Runs AFTER the rollback window has closed.
        //     A failure here does NOT trigger store rollback — the migration
        //     already succeeded and the store is consistent. Throw a distinct
        //     error so callers can handle hook failures separately.
        if let post = plan.postMigration {
            let ctx = MigrationPlan.HookContext(
                storeURL: storeURL,
                sourceVersion: sourceVersion,
                destinationVersion: destinationVersion
            )
            do {
                try post(ctx)
            } catch {
                StrataLog.safety.error(
                    "[Strata] postMigration hook failed (migration succeeded): \(error, privacy: .public)"
                )
                throw MigrationError.postMigrationHookFailed(
                    underlying: error,
                    backupAvailableAt: migrationRan ? backup : nil
                )
            }
        }

        return container
    }

    /// Whether the store at `url` is already at the destination schema:
    /// it records `destination`'s version identifier, and (when
    /// `verifyModelHashes` is set) its entity hashes match the schema's.
    ///
    /// The hash check catches `@Model` changes made without a new
    /// `VersionedSchema` version, which SwiftData may apply on open. The
    /// schema's hashes come from a throwaway empty store built from it, so
    /// this costs one small container creation per launch. If either side's
    /// hashes can't be read, the identifier alone decides.
    ///
    /// Returns `false` whenever it cannot tell (no store, no metadata, no
    /// identifier), so the caller falls back to the full, backed-up path.
    package static func storeIsCurrent(
        at url: URL,
        destination: any VersionedSchema.Type,
        verifyModelHashes: Bool = true
    ) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path),
              let stored = SQLiteStoreBackup.readModelVersionIdentifiers(at: url),
              !stored.isEmpty else { return false }
        let version = destination.versionIdentifier
        let expected: Set<String> = [
            "\(version.major).\(version.minor).\(version.patch)",
            version.description,
        ]
        guard stored.contains(where: expected.contains) else { return false }

        guard verifyModelHashes,
              let storedHashes = SQLiteStoreBackup.readModelVersionHashes(at: url),
              let schemaHashes = modelVersionHashes(of: destination),
              storedHashes != schemaHashes else { return true }

        StrataLog.safety.notice(
            "[Strata] \(url.lastPathComponent, privacy: .public) records the destination version identifier but its entity hashes differ; the model changed without a new version. Taking the backed-up path."
        )
        return false
    }

    /// The entity hashes SwiftData records for `schema`, read from an empty
    /// throwaway store. `nil` if it can't be built or read.
    package static func modelVersionHashes(of schema: any VersionedSchema.Type) -> [String: Data]? {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "strata-hashes-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil
        else { return nil }
        let url = directory.appending(path: "hashes.store")
        let built = Schema(versionedSchema: schema)
        guard let container = try? ModelContainer(
            for: built,
            configurations: ModelConfiguration(schema: built, url: url, cloudKitDatabase: .none)
        ) else { return nil }
        let hashes = SQLiteStoreBackup.readModelVersionHashes(at: url)
        withExtendedLifetime(container) {}
        return hashes
    }

    /// Run a plan in "dry-run" mode: take a backup, copy the store into a
    /// throwaway location, run the migration against the copy, and
    /// report the outcome — leaving the original store untouched.
    ///
    /// Intended for ad-hoc safety checks ("will this migration succeed
    /// on the current user's store?"), not for automated testing — use
    /// ``StrataTesting`` for that.
    public static func dryRun(
        for schema: Schema,
        plan: MigrationPlan,
        storeURL: URL
    ) async -> DryRunResult {
        do {
            let tmpDir = FileManager.default.temporaryDirectory
                .appending(path: "strata-dryrun-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            // Always clean up the temp directory — success or failure.
            defer { try? FileManager.default.removeItem(at: tmpDir) }

            let copyURL = tmpDir.appending(path: storeURL.lastPathComponent)

            // Use the SQLite online backup API for a WAL-consistent copy.
            // Unlike a raw file copy, this reads the committed state of the
            // live store correctly even when a -wal file is present.
            try SQLiteStoreBackup.copy(from: storeURL, to: copyURL)
            try ExternalStorage.copy(from: storeURL, to: copyURL)

            _ = try await make(
                for: schema,
                plan: plan,
                storeURL: copyURL,
                safety: .none
            )
            return .success
        } catch let error as MigrationError {
            return .failure(error)
        } catch {
            return .failure(.migrationFailed(underlying: error, backupAvailableAt: nil))
        }
    }
}

public enum DryRunResult: Sendable {
    case success
    case failure(MigrationError)

    public var isSuccess: Bool {
        if case .success = self { return true } else { return false }
    }
}
