import XCTest
import SwiftData
import StrataCore
import StrataTesting
import PostsDemo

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

        // The store is back at V1 with its data, and the journal is closed.
        XCTAssertEqual(try v1Titles(at: store), ["Hello", "World"])
        XCTAssertFalse(SafeModelContainer.storeIsCurrent(at: store, destination: PostsSchemaV2.self))
        XCTAssertNil(MigrationJournal(storeURL: store).findIncompletePlanID())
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
}
