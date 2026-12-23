import XCTest
import Darwin
// `Schema.Version` is not Sendable; PostsDemo imports SwiftData the same way.
@preconcurrency import SwiftData
import StrataCore
import StrataTesting
import PostsDemo

/// `PostsSchemaV2` with one more attribute but the same `versionIdentifier`:
/// a model change made without a version bump.
enum PostsSchemaV2Altered: VersionedSchema {
    static let versionIdentifier = Schema.Version(2, 0, 0)
    static let models: [any PersistentModel.Type] = [Post.self]

    @Model final class Post {
        @Attribute(.unique) var id: String
        var title: String
        var body: String
        var createdAt: Date
        var authorName: String?
        var extra: String = ""

        init(id: String, title: String, body: String, createdAt: Date) {
            self.id = id
            self.title = title
            self.body = body
            self.createdAt = createdAt
        }
    }
}

/// End-to-end safety behaviour of `SafeModelContainer.make` against real
/// SwiftData stores: rollback after a failed migration, recovery after an
/// interrupted one, and the no-backup fast path for a store that is
/// already current.
final class SafetyIntegrationTests: XCTestCase, MigrationTestCase {

    // MARK: - Helpers

    private let v1ToV2 = MigrationPlan(schemas: [PostsSchemaV1.self, PostsSchemaV2.self]) {
        Stage(from: PostsSchemaV1.self, to: PostsSchemaV2.self)
    }

    private func makeV1Store(titles: [String]) throws -> URL {
        try fixture(schema: PostsSchemaV1.self) { ctx in
            for (i, title) in titles.enumerated() {
                ctx.insert(PostsSchemaV1.Post(id: "p\(i)", title: title, body: "", createdAt: .now))
            }
        }
    }

    private func v1Titles(at store: URL) throws -> [String] {
        let schema = Schema(versionedSchema: PostsSchemaV1.self)
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, url: store)
        )
        return try ModelContext(container).fetch(FetchDescriptor<PostsSchemaV1.Post>()).map(\.title).sorted()
    }

    private func companions(of store: URL) -> [URL] {
        [store, URL(fileURLWithPath: store.path + "-wal"), URL(fileURLWithPath: store.path + "-shm")]
    }

    /// Replace `target` (and its -wal/-shm) with a copy of `source`.
    private func replaceStore(_ target: URL, with source: URL) throws {
        let fm = FileManager.default
        for url in companions(of: target) where fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
        for (from, to) in zip(companions(of: source), companions(of: target))
        where fm.fileExists(atPath: from.path) {
            try fm.copyItem(at: from, to: to)
        }
    }

    private func backupRoot(of store: URL) -> URL {
        store.deletingLastPathComponent().appending(path: ".strata-backups", directoryHint: .isDirectory)
    }

    private func journalURL(of store: URL) -> URL {
        store.appendingPathExtension("strata-journal")
    }

    // MARK: - Rollback

    func test_failed_migration_restores_the_original_store() async throws {
        let store = try makeV1Store(titles: ["Hello", "World"])
        let failing = MigrationPlan(schemas: [PostsSchemaV1.self, PostsSchemaV2.self]) {
            Stage(from: PostsSchemaV1.self, to: PostsSchemaV2.self) {
                Assert.custom("always fails") { _ in false }
            }
        }

        do {
            _ = try await SafeModelContainer.make(
                for: Schema(versionedSchema: PostsSchemaV2.self),
                plan: failing,
                storeURL: store,
                safety: .backupAndRollback
            )
            XCTFail("Expected the migration to fail")
        } catch MigrationError.migrationFailed(_, let backup) {
            XCTAssertNotNil(backup, "A backup should have been taken before migrating")
        }

        // The restore is deferred: the plan stays open and the backup is kept
        // until the next launch, when no container can hold the store.
        XCTAssertNotNil(MigrationJournal(storeURL: store).findIncompletePlanID())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: backupRoot(of: store).path).count, 1)

        let result = try MigrationRecoveryCoordinator(storeURL: store).checkAndRecover()
        guard case .recoveredFromBackup = result else { return XCTFail("Expected a restore, got \(result)") }

        // The store is back at V1 with its data, and the journal is closed.
        XCTAssertEqual(try v1Titles(at: store), ["Hello", "World"])
        XCTAssertFalse(SafeModelContainer.storeIsCurrent(at: store, destination: PostsSchemaV2.self))
        XCTAssertNil(MigrationJournal(storeURL: store).findIncompletePlanID())
    }

    /// After a failure in the same launch no file descriptor may still point
    /// at the store, so the deferred restore never races a live connection.
    func test_failed_migration_leaves_no_open_descriptor_on_the_store() async throws {
        let store = try makeV1Store(titles: ["Hello"])
        let failing = MigrationPlan(schemas: [PostsSchemaV1.self, PostsSchemaV2.self]) {
            Stage(from: PostsSchemaV1.self, to: PostsSchemaV2.self) {
                Assert.custom("always fails") { _ in false }
            }
        }
        func identity(_ url: URL) -> [UInt64] {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return [] }
            return [UInt64(UInt32(bitPattern: info.st_dev)), UInt64(info.st_ino)]
        }
        let watched = companions(of: store).map(identity).filter { !$0.isEmpty }

        _ = try? await SafeModelContainer.make(
            for: Schema(versionedSchema: PostsSchemaV2.self),
            plan: failing,
            storeURL: store,
            safety: .backupAndRollback
        )

        for descriptor in 0..<getdtablesize() {
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { continue }
            XCTAssertFalse(
                watched.contains([UInt64(UInt32(bitPattern: info.st_dev)), UInt64(info.st_ino)]),
                "File descriptor \(descriptor) still refers to the store or its -wal/-shm"
            )
        }
    }

    /// Restore replaces the store with a new file rather than writing into
    /// the old one, so a connection that outlived it can't touch the result.
    func test_restore_replaces_the_store_file() throws {
        let store = try makeV1Store(titles: ["Hello"])
        let backup = try XCTUnwrap(BackupManager(storeURL: store).makeBackup())
        var before = stat()
        XCTAssertEqual(stat(store.path, &before), 0)

        try BackupManager(storeURL: store).restore(from: backup)

        var after = stat()
        XCTAssertEqual(stat(store.path, &after), 0)
        XCTAssertNotEqual(before.st_ino, after.st_ino)
        XCTAssertEqual(try v1Titles(at: store), ["Hello"])
    }

    // MARK: - Crash recovery

    func test_interrupted_migration_is_recovered_on_next_launch() async throws {
        let store = try makeV1Store(titles: ["Keep me"])

        // Simulate a launch that took its backup, started migrating, then
        // died: the journal has no completion record and the store on disk
        // no longer matches the backup.
        let backup = try XCTUnwrap(BackupManager(storeURL: store).makeBackup())
        let journal = MigrationJournal(storeURL: store)
        journal.append(.migrationStarted(planID: "crashed", fromVersion: "1.0.0", toVersion: "2.0.0", storeFile: store.lastPathComponent))
        journal.append(.backupCreated(planID: "crashed", backupPath: backup.path))
        try replaceStore(store, with: try makeV1Store(titles: []))
        XCTAssertEqual(try v1Titles(at: store), [], "Precondition: the store lost its data")

        // Next launch: recovery restores the backup, then the migration runs.
        let container = try await SafeModelContainer.make(
            for: Schema(versionedSchema: PostsSchemaV2.self),
            plan: v1ToV2,
            storeURL: store,
            safety: .backupAndRollback
        )
        let titles = try ModelContext(container).fetch(FetchDescriptor<PostsSchemaV2.Post>()).map(\.title)
        XCTAssertEqual(titles, ["Keep me"])
        XCTAssertNil(journal.findIncompletePlanID())
    }

    // MARK: - Repeated interruptions

    /// Seeds the journal as if earlier launches were killed mid-migration:
    /// one attempt already recovered, one still open with a backup.
    private func seedInterruptedAttempts(store: URL, appVersion: String) throws {
        let journal = MigrationJournal(storeURL: store)
        journal.append(.migrationStarted(planID: "first", fromVersion: "PostsSchemaV1", toVersion: "PostsSchemaV2", storeFile: store.lastPathComponent, appVersion: appVersion))
        journal.append(.crashRecoveryApplied(priorPlanID: "first", restoredFrom: "gone"))
        let backup = try XCTUnwrap(BackupManager(storeURL: store).makeBackup())
        journal.append(.migrationStarted(planID: "second", fromVersion: "PostsSchemaV1", toVersion: "PostsSchemaV2", storeFile: store.lastPathComponent, appVersion: appVersion))
        journal.append(.backupCreated(planID: "second", backupPath: backup.path))
    }

    func test_migration_killed_twice_is_not_retried() async throws {
        let store = try makeV1Store(titles: ["Keep me"])
        try seedInterruptedAttempts(store: store, appVersion: MigrationJournal.currentAppVersion)

        for _ in 0..<2 {   // blocked on every launch, not just the first
            do {
                _ = try await SafeModelContainer.make(
                    for: Schema(versionedSchema: PostsSchemaV2.self),
                    plan: v1ToV2,
                    storeURL: store,
                    safety: .backupAndRollback
                )
                XCTFail("Expected migrationRepeatedlyInterrupted")
            } catch MigrationError.migrationRepeatedlyInterrupted(let attempts) {
                XCTAssertEqual(attempts, 2)
            }
        }

        XCTAssertEqual(try v1Titles(at: store), ["Keep me"])
        XCTAssertNil(MigrationJournal(storeURL: store).findIncompletePlanID())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: backupRoot(of: store).path).count, 0,
                       "Blocked launches must not pile up backups")
    }

    func test_interrupted_attempts_from_an_older_app_version_do_not_block() async throws {
        let store = try makeV1Store(titles: ["Keep me"])
        try seedInterruptedAttempts(store: store, appVersion: "0.0.0 (older build)")

        let container = try await SafeModelContainer.make(
            for: Schema(versionedSchema: PostsSchemaV2.self),
            plan: v1ToV2,
            storeURL: store,
            safety: .backupAndRollback
        )
        let titles = try ModelContext(container).fetch(FetchDescriptor<PostsSchemaV2.Post>()).map(\.title)
        XCTAssertEqual(titles, ["Keep me"])
    }

    func test_failed_attempts_are_not_counted_as_interruptions() throws {
        let store = try makeV1Store(titles: ["x"])
        let journal = MigrationJournal(storeURL: store)
        let app = MigrationJournal.currentAppVersion
        for id in ["a", "b"] {
            journal.append(.migrationStarted(planID: id, fromVersion: "1", toVersion: "2", storeFile: "s", appVersion: app))
            journal.append(.rollbackStarted(planID: id, reason: "migration failed"))
            journal.append(.crashRecoveryApplied(priorPlanID: id, restoredFrom: "gone"))
        }
        XCTAssertEqual(journal.interruptedAttempts(toVersion: "2", appVersion: app), 0)
    }

    func test_failure_without_a_restore_is_journaled_as_failed_not_rolled_back() async throws {
        let store = try makeV1Store(titles: ["Hello"])
        let failing = MigrationPlan(schemas: [PostsSchemaV1.self, PostsSchemaV2.self]) {
            Stage(from: PostsSchemaV1.self, to: PostsSchemaV2.self) {
                Assert.custom("always fails") { _ in false }
            }
        }

        _ = try? await SafeModelContainer.make(
            for: Schema(versionedSchema: PostsSchemaV2.self),
            plan: failing,
            storeURL: store,
            safety: .backupOnly
        )

        let journal = MigrationJournal(storeURL: store)
        let events = journal.load().map(\.event)
        XCTAssertTrue(events.contains("migrationFailed"))
        XCTAssertFalse(events.contains("rollbackStarted"))
        XCTAssertFalse(events.contains("rollbackCompleted"))
        XCTAssertNil(journal.findIncompletePlanID())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: backupRoot(of: store).path).count, 1,
                       ".backupOnly keeps its backup for manual recovery")
        // A thrown failure is not a kill, even once recovery-style entries exist.
        XCTAssertEqual(journal.interruptedAttempts(toVersion: "PostsSchemaV2", appVersion: MigrationJournal.currentAppVersion), 0)
    }

    func test_migrationFailed_is_not_counted_as_an_interruption() throws {
        let store = try makeV1Store(titles: ["x"])
        let journal = MigrationJournal(storeURL: store)
        let app = MigrationJournal.currentAppVersion
        for id in ["a", "b"] {
            journal.append(.migrationStarted(planID: id, fromVersion: "1", toVersion: "2", storeFile: "s", appVersion: app))
            journal.append(.migrationFailed(planID: id, reason: "boom"))
        }
        XCTAssertNil(journal.findIncompletePlanID())
        XCTAssertEqual(journal.interruptedAttempts(toVersion: "2", appVersion: app), 0)
    }

    // MARK: - Backup policy

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "strata-policy-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Takes `ages.count` backups and sets each one's creation date to that
    /// many days ago. Returns them in the same order as `ages`.
    private func makeBackups(of store: URL, policy: BackupPolicy, agesInDays ages: [Double]) throws -> [URL] {
        try ages.map { age in
            let backup = try XCTUnwrap(BackupManager(storeURL: store, policy: policy).makeBackup())
            try FileManager.default.setAttributes(
                [.creationDate: Date().addingTimeInterval(-age * 86_400)],
                ofItemAtPath: backup.path
            )
            return backup
        }
    }

    func test_default_policy_keeps_todays_behaviour() throws {
        let store = try makeV1Store(titles: ["x"])
        XCTAssertEqual(BackupPolicy.default, BackupPolicy(retentionDays: 7, maxBackups: nil, directory: nil))
        XCTAssertEqual(BackupManager(storeURL: store).backupRoot.path, backupRoot(of: store).path)
    }

    func test_prune_removes_backups_older_than_the_retention() throws {
        let store = try makeV1Store(titles: ["x"])
        let policy = BackupPolicy(retentionDays: 7)
        let backups = try makeBackups(of: store, policy: policy, agesInDays: [10, 1])

        BackupManager(storeURL: store, policy: policy).prune()

        XCTAssertFalse(FileManager.default.fileExists(atPath: backups[0].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backups[1].path))
    }

    func test_longer_retention_keeps_older_backups() throws {
        let store = try makeV1Store(titles: ["x"])
        let policy = BackupPolicy(retentionDays: 30)
        let backups = try makeBackups(of: store, policy: policy, agesInDays: [10, 1])

        BackupManager(storeURL: store, policy: policy).prune()

        XCTAssertTrue(backups.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    func test_prune_keeps_only_the_newest_maxBackups() throws {
        let store = try makeV1Store(titles: ["x"])
        let policy = BackupPolicy(retentionDays: 30, maxBackups: 2)
        let backups = try makeBackups(of: store, policy: policy, agesInDays: [4, 1, 3, 2])

        BackupManager(storeURL: store, policy: policy).prune()

        let survivors = backups.filter { FileManager.default.fileExists(atPath: $0.path) }
        XCTAssertEqual(Set(survivors), [backups[1], backups[3]], "The 1-day and 2-day backups are the newest")
    }

    func test_maxBackups_below_one_still_keeps_the_newest() throws {
        let store = try makeV1Store(titles: ["x"])
        let policy = BackupPolicy(retentionDays: 30, maxBackups: 0)
        let backups = try makeBackups(of: store, policy: policy, agesInDays: [3, 1])

        BackupManager(storeURL: store, policy: policy).prune()

        XCTAssertEqual(backups.filter { FileManager.default.fileExists(atPath: $0.path) }, [backups[1]])
    }

    func test_prune_leaves_folders_that_are_not_backups() throws {
        let store = try makeV1Store(titles: ["x"])
        let policy = BackupPolicy(retentionDays: 0)
        let manager = BackupManager(storeURL: store, policy: policy)
        _ = try makeBackups(of: store, policy: policy, agesInDays: [2])
        let stranger = manager.backupRoot.appending(path: "keep-me", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: stranger, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.creationDate: Date().addingTimeInterval(-90 * 86_400)], ofItemAtPath: stranger.path
        )

        manager.prune()

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: manager.backupRoot.path), ["keep-me"])
    }

    func test_prune_leaves_another_stores_backups_in_a_shared_folder() throws {
        for policy in [BackupPolicy.default, BackupPolicy(retentionDays: 0), BackupPolicy(retentionDays: 30, maxBackups: 1)] {
            let store = try makeV1Store(titles: ["x"])
            let neighbour = store.deletingLastPathComponent().appending(path: "Neighbour.store")
            try SQLiteStoreBackup.copy(from: store, to: neighbour)
            let mine = try makeBackups(of: store, policy: policy, agesInDays: [9, 1])
            let theirs = try makeBackups(of: neighbour, policy: policy, agesInDays: [8])
            XCTAssertEqual(BackupManager(storeURL: store).backupRoot, BackupManager(storeURL: neighbour).backupRoot)

            BackupManager(storeURL: store, policy: policy).prune()

            XCTAssertFalse(FileManager.default.fileExists(atPath: mine[0].path), "\(policy)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: theirs[0].path),
                          "The neighbour's backup is not this store's to prune (\(policy))")
        }
    }

    func test_backups_go_to_the_custom_directory() async throws {
        let store = try makeV1Store(titles: ["Old"])
        let custom = try makeTempDirectory()
        let policy = BackupPolicy(retentionDays: 30, directory: custom)

        _ = try await SafeModelContainer.make(
            for: Schema(versionedSchema: PostsSchemaV2.self),
            plan: v1ToV2,
            storeURL: store,
            safety: .backupAndRollback,
            backupPolicy: policy
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: backupRoot(of: store).path),
                       "Nothing should be written next to the store")
        let perStore = custom.appending(path: store.lastPathComponent, directoryHint: .isDirectory)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: perStore.path).count, 1)
    }

    func test_zero_retention_deletes_the_backup_after_a_successful_migration() async throws {
        let store = try makeV1Store(titles: ["Old"])

        _ = try await SafeModelContainer.make(
            for: Schema(versionedSchema: PostsSchemaV2.self),
            plan: v1ToV2,
            storeURL: store,
            safety: .backupAndRollback,
            backupPolicy: BackupPolicy(retentionDays: 0)
        )

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: backupRoot(of: store).path).count, 0)
    }

    /// Recovery restores the path recorded in the journal, so it still
    /// finds a backup after the policy's directory changed.
    func test_recovery_finds_a_backup_in_a_directory_the_policy_no_longer_names() async throws {
        let store = try makeV1Store(titles: ["Keep me"])
        let custom = try makeTempDirectory()
        let backup = try XCTUnwrap(
            BackupManager(storeURL: store, policy: BackupPolicy(directory: custom)).makeBackup()
        )
        let journal = MigrationJournal(storeURL: store)
        journal.append(.migrationStarted(planID: "crashed", fromVersion: "1.0.0", toVersion: "2.0.0", storeFile: store.lastPathComponent))
        journal.append(.backupCreated(planID: "crashed", backupPath: backup.path))
        try replaceStore(store, with: try makeV1Store(titles: []))

        let container = try await SafeModelContainer.make(
            for: Schema(versionedSchema: PostsSchemaV2.self),
            plan: v1ToV2,
            storeURL: store,
            safety: .backupAndRollback   // default policy: a different directory
        )

        let titles = try ModelContext(container).fetch(FetchDescriptor<PostsSchemaV2.Post>()).map(\.title)
        XCTAssertEqual(titles, ["Keep me"])
    }

    // MARK: - Fast path

    /// The fast path depends on SwiftData recording the schema's version
    /// identifier in the store. If this fails, `storeIsCurrent` never
    /// matches and every launch takes the full (backed-up) path.
    func test_store_records_its_schema_version() throws {
        let store = try makeV1Store(titles: ["x"])
        let stored = SQLiteStoreBackup.readModelVersionIdentifiers(at: store)
        XCTAssertTrue(
            SafeModelContainer.storeIsCurrent(at: store, destination: PostsSchemaV1.self),
            "Stored identifiers: \(String(describing: stored))"
        )
        XCTAssertFalse(SafeModelContainer.storeIsCurrent(at: store, destination: PostsSchemaV2.self))
    }

    func test_model_change_without_a_version_bump_is_not_current() throws {
        let store = try fixture(schema: PostsSchemaV2Altered.self) { ctx in
            ctx.insert(PostsSchemaV2Altered.Post(id: "p1", title: "x", body: "", createdAt: .now))
        }

        XCTAssertTrue(SafeModelContainer.storeIsCurrent(at: store, destination: PostsSchemaV2Altered.self))
        XCTAssertTrue(
            SafeModelContainer.storeIsCurrent(at: store, destination: PostsSchemaV2.self, verifyModelHashes: false),
            "Precondition: the version identifier alone matches"
        )
        XCTAssertFalse(
            SafeModelContainer.storeIsCurrent(at: store, destination: PostsSchemaV2.self),
            "The entity hashes differ, so the store must not take the fast path"
        )
    }

    func test_model_change_without_a_version_bump_takes_the_backed_up_path() async throws {
        let store = try fixture(schema: PostsSchemaV2Altered.self) { ctx in
            ctx.insert(PostsSchemaV2Altered.Post(id: "p1", title: "x", body: "", createdAt: .now))
        }

        // Whether SwiftData accepts the change or not, a backup must exist.
        _ = try? await SafeModelContainer.make(
            for: Schema(versionedSchema: PostsSchemaV2.self),
            plan: v1ToV2,
            storeURL: store,
            safety: .backupAndRollback
        )

        let backups = try FileManager.default.contentsOfDirectory(atPath: backupRoot(of: store).path)
        XCTAssertEqual(backups.count, 1)
    }

    func test_current_store_opens_without_backup_or_journal() async throws {
        let store = try fixture(schema: PostsSchemaV2.self) { ctx in
            ctx.insert(PostsSchemaV2.Post(id: "p1", title: "Current", body: "", createdAt: .now))
        }

        let container = try await SafeModelContainer.make(
            for: Schema(versionedSchema: PostsSchemaV2.self),
            plan: v1ToV2,
            storeURL: store,
            safety: .backupAndRollback
        )

        let titles = try ModelContext(container).fetch(FetchDescriptor<PostsSchemaV2.Post>()).map(\.title)
        XCTAssertEqual(titles, ["Current"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupRoot(of: store).path),
                       "No backup should be taken for a store that is already current")
        XCTAssertFalse(FileManager.default.fileExists(atPath: journalURL(of: store).path),
                       "No journal entries should be written for a store that is already current")
    }

    func test_outdated_store_takes_the_full_path_and_keeps_its_backup() async throws {
        let store = try makeV1Store(titles: ["Old"])

        let container = try await SafeModelContainer.make(
            for: Schema(versionedSchema: PostsSchemaV2.self),
            plan: v1ToV2,
            storeURL: store,
            safety: .backupAndRollback
        )

        let titles = try ModelContext(container).fetch(FetchDescriptor<PostsSchemaV2.Post>()).map(\.title)
        XCTAssertEqual(titles, ["Old"])
        let backups = try FileManager.default.contentsOfDirectory(atPath: backupRoot(of: store).path)
        XCTAssertEqual(backups.count, 1, "The pre-migration backup is kept after a real migration")
        XCTAssertNil(MigrationJournal(storeURL: store).findIncompletePlanID())
        XCTAssertTrue(SafeModelContainer.storeIsCurrent(at: store, destination: PostsSchemaV2.self))
    }

    // MARK: - Staged restore

    func test_restore_interrupted_after_staging_is_redone_on_next_launch() throws {
        let store = try makeV1Store(titles: ["Keep me"])
        let manager = BackupManager(storeURL: store)
        let backup = try XCTUnwrap(manager.makeBackup())
        let journal = MigrationJournal(storeURL: store)
        journal.append(.migrationStarted(planID: "died", fromVersion: "1.0.0", toVersion: "2.0.0", storeFile: store.lastPathComponent))
        journal.append(.backupCreated(planID: "died", backupPath: backup.path))
        journal.append(.rollbackStarted(planID: "died", reason: "test"))
        // The app died with a half-made copy beside a damaged store.
        try replaceStore(store, with: try makeV1Store(titles: []))
        try Data("partial".utf8).write(to: manager.stagedStoreURL)

        try MigrationRecoveryCoordinator(storeURL: store).checkAndRecover()

        // Checked before anything opens the store: no stale -wal or -shm.
        for sidecar in companions(of: store).dropFirst() {
            XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path), "Stale \(sidecar.lastPathComponent)")
        }
        XCTAssertEqual(try v1Titles(at: store), ["Keep me"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: manager.stagedStoreURL.path))
        XCTAssertNil(journal.findIncompletePlanID())
    }

    func test_restore_from_an_unreadable_backup_leaves_the_live_store_alone() throws {
        let store = try makeV1Store(titles: ["Live"])
        let manager = BackupManager(storeURL: store)
        let copy = try XCTUnwrap(manager.makeBackup()).appending(path: store.lastPathComponent)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: copy.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: copy.path) }

        XCTAssertThrowsError(try manager.restore(from: copy.deletingLastPathComponent()))

        XCTAssertEqual(try v1Titles(at: store), ["Live"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: manager.stagedStoreURL.path))
    }

    func test_restore_from_a_backup_folder_without_the_store_leaves_the_live_store_alone() throws {
        let store = try makeV1Store(titles: ["Live"])
        let manager = BackupManager(storeURL: store)
        let backup = try XCTUnwrap(manager.makeBackup())
        try FileManager.default.removeItem(at: backup.appending(path: store.lastPathComponent))

        XCTAssertThrowsError(try manager.restore(from: backup))

        XCTAssertEqual(try v1Titles(at: store), ["Live"])
    }
}
