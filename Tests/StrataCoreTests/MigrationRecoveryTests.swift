import XCTest
import StrataCore

/// Crash-recovery behaviour of ``MigrationRecoveryCoordinator`` and
/// ``MigrationJournal``. These use plain files instead of real SwiftData
/// stores: recovery only copies files, so the file contents show which
/// backup was restored.
final class MigrationRecoveryTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appending(path: "strata-recovery-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - Helpers

    private func write(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url)
    }

    private func read(_ url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }

    /// Make a backup directory holding a copy of the store with `contents`.
    private func makeBackupDir(named name: String, storeURL: URL, contents: String) throws -> URL {
        let backupDir = dir
            .appending(path: ".strata-backups", directoryHint: .isDirectory)
            .appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)
        try write(contents, to: backupDir.appending(path: storeURL.lastPathComponent))
        return backupDir
    }

    private func startPlan(_ id: String, journal: MigrationJournal) {
        journal.append(.migrationStarted(planID: id, fromVersion: "1", toVersion: "2", storeFile: "app.store"))
    }

    // MARK: - Tests

    func test_recovery_restores_the_interrupted_plans_own_backup() throws {
        let storeURL = dir.appending(path: "app.store")
        try write("half-migrated", to: storeURL)
        let journal = MigrationJournal(storeURL: storeURL)

        let planBackup = try makeBackupDir(named: "backup-plan", storeURL: storeURL, contents: "pre-migration")
        // A newer, unrelated backup must not be chosen.
        _ = try makeBackupDir(named: "backup-newer", storeURL: storeURL, contents: "unrelated")

        startPlan("p1", journal: journal)
        journal.append(.backupCreated(planID: "p1", backupPath: planBackup.path))

        let coordinator = MigrationRecoveryCoordinator(storeURL: storeURL)
        guard case .recoveredFromBackup(let restored) = try coordinator.checkAndRecover() else {
            return XCTFail("Expected recovery from backup")
        }
        XCTAssertEqual(restored.standardizedFileURL.path, planBackup.standardizedFileURL.path)
        XCTAssertEqual(try read(storeURL), "pre-migration")
    }

    func test_recovery_runs_only_once_per_interruption() throws {
        let storeURL = dir.appending(path: "app.store")
        try write("half-migrated", to: storeURL)
        let journal = MigrationJournal(storeURL: storeURL)
        let planBackup = try makeBackupDir(named: "backup-plan", storeURL: storeURL, contents: "pre-migration")
        startPlan("p1", journal: journal)
        journal.append(.backupCreated(planID: "p1", backupPath: planBackup.path))

        let coordinator = MigrationRecoveryCoordinator(storeURL: storeURL)
        try coordinator.checkAndRecover()

        // The app writes new data after recovery; the next launch must keep it.
        try write("new data", to: storeURL)
        guard case .noRecoveryNeeded = try coordinator.checkAndRecover() else {
            return XCTFail("Recovery ran again for an already-recovered plan")
        }
        XCTAssertEqual(try read(storeURL), "new data")
        XCTAssertNil(journal.findIncompletePlanID())
    }

    func test_no_backup_for_plan_leaves_store_alone_and_closes_plan() throws {
        let storeURL = dir.appending(path: "app.store")
        try write("current", to: storeURL)
        let journal = MigrationJournal(storeURL: storeURL)
        // A backup from an earlier migration exists, but not for this plan.
        _ = try makeBackupDir(named: "backup-old", storeURL: storeURL, contents: "old")
        startPlan("p1", journal: journal)

        let coordinator = MigrationRecoveryCoordinator(storeURL: storeURL)
        guard case .noBackupAvailable(let id) = try coordinator.checkAndRecover() else {
            return XCTFail("Expected noBackupAvailable")
        }
        XCTAssertEqual(id, "p1")
        XCTAssertEqual(try read(storeURL), "current")

        guard case .noRecoveryNeeded = try coordinator.checkAndRecover() else {
            return XCTFail("Plan without a backup should be closed after one report")
        }
    }

    func test_emptied_backup_folder_leaves_store_alone_and_closes_plan() throws {
        let storeURL = dir.appending(path: "app.store")
        try write("current", to: storeURL)
        let journal = MigrationJournal(storeURL: storeURL)
        // An earlier recovery restored this backup and was killed while
        // deleting it, after the file went but before the folder did.
        let planBackup = try makeBackupDir(named: "backup-plan", storeURL: storeURL, contents: "pre-migration")
        try FileManager.default.removeItem(at: planBackup.appending(path: storeURL.lastPathComponent))
        startPlan("p1", journal: journal)
        journal.append(.backupCreated(planID: "p1", backupPath: planBackup.path))

        let coordinator = MigrationRecoveryCoordinator(storeURL: storeURL)
        guard case .noBackupAvailable(let id) = try coordinator.checkAndRecover() else {
            return XCTFail("Expected noBackupAvailable")
        }
        XCTAssertEqual(id, "p1")
        XCTAssertEqual(try read(storeURL), "current")
        XCTAssertNil(journal.findIncompletePlanID())
    }

    func test_older_open_plans_are_closed_without_restoring_their_backups() throws {
        let storeURL = dir.appending(path: "app.store")
        try write("half-migrated", to: storeURL)
        let journal = MigrationJournal(storeURL: storeURL)
        let oldBackup = try makeBackupDir(named: "backup-old", storeURL: storeURL, contents: "old")
        let newBackup = try makeBackupDir(named: "backup-new", storeURL: storeURL, contents: "new")

        startPlan("old", journal: journal)
        journal.append(.backupCreated(planID: "old", backupPath: oldBackup.path))
        startPlan("new", journal: journal)
        journal.append(.backupCreated(planID: "new", backupPath: newBackup.path))

        XCTAssertEqual(journal.findIncompletePlanIDs(), ["old", "new"])

        let coordinator = MigrationRecoveryCoordinator(storeURL: storeURL)
        try coordinator.checkAndRecover()
        XCTAssertEqual(try read(storeURL), "new")
        XCTAssertTrue(journal.findIncompletePlanIDs().isEmpty)

        guard case .noRecoveryNeeded = try coordinator.checkAndRecover() else {
            return XCTFail("Older plan triggered a second recovery")
        }
        XCTAssertEqual(try read(storeURL), "new")
    }

    func test_restore_replaces_store_without_extension_and_its_companions() throws {
        let storeURL = dir.appending(path: "appdata")
        try write("broken", to: storeURL)
        try write("wal", to: URL(fileURLWithPath: storeURL.path + "-wal"))
        try write("shm", to: URL(fileURLWithPath: storeURL.path + "-shm"))
        let backupDir = try makeBackupDir(named: "backup-x", storeURL: storeURL, contents: "good")

        try BackupManager(storeURL: storeURL).restore(from: backupDir)

        XCTAssertEqual(try read(storeURL), "good")
        XCTAssertFalse(FileManager.default.fileExists(atPath: storeURL.path + "-wal"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: storeURL.path + "-shm"))
    }
}
