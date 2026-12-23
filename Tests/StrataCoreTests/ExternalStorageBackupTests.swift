import XCTest
@preconcurrency import SwiftData
import StrataCore

/// One model whose blob SwiftData keeps in a file beside the store.
enum ExternalBlobSchema: VersionedSchema {
    static let versionIdentifier = Schema.Version(1, 0, 0)
    static let models: [any PersistentModel.Type] = [Attachment.self]

    @Model final class Attachment {
        var name: String
        @Attribute(.externalStorage) var data: Data
        init(name: String, data: Data) {
            self.name = name
            self.data = data
        }
    }
}

/// The backup copies the `.store` file. Does restoring it bring back data
/// that lives outside that file?
final class ExternalStorageBackupTests: XCTestCase {

    /// Large enough that SwiftData stores it externally.
    private let blob = Data(repeating: 0xAB, count: 2_000_000)

    func test_restore_brings_back_externally_stored_data() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "strata-external-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = directory.appending(path: "app.store")

        try withContext(at: store) { context in
            context.insert(ExternalBlobSchema.Attachment(name: "photo", data: blob))
        }
        let original = externalFiles(under: directory)
        XCTAssertFalse(original.isEmpty, "The blob was not stored externally, so this test proves nothing")

        let manager = BackupManager(storeURL: store)
        let backup = try XCTUnwrap(manager.makeBackup())

        // What a migration that deletes rows does before it fails.
        try withContext(at: store) { context in
            for item in try context.fetch(FetchDescriptor<ExternalBlobSchema.Attachment>()) {
                context.delete(item)
            }
        }

        try manager.restore(from: backup)

        // Checked on disk first: reading a row whose file is gone can crash.
        let missing = original.subtracting(externalFiles(under: directory))
        guard missing.isEmpty else {
            return XCTFail("Restore did not bring back \(missing.sorted())")
        }
        try withContext(at: store) { context in
            let items = try context.fetch(FetchDescriptor<ExternalBlobSchema.Attachment>())
            XCTAssertEqual(items.map(\.name), ["photo"])
            XCTAssertEqual(items.first?.data, blob)
        }
    }

    /// Opens the store, runs `body`, saves and lets the container go.
    private func withContext(at store: URL, _ body: (ModelContext) throws -> Void) throws {
        try autoreleasepool {
            let schema = Schema(versionedSchema: ExternalBlobSchema.self)
            let container = try ModelContainer(
                for: schema,
                configurations: ModelConfiguration(schema: schema, url: store, cloudKitDatabase: .none)
            )
            let context = ModelContext(container)
            try body(context)
            try context.save()
        }
    }

    /// Names of the files SwiftData keeps outside the store, in any backup
    /// folder excluded.
    private func externalFiles(under directory: URL) -> Set<String> {
        let paths = FileManager.default.enumerator(atPath: directory.path)?.compactMap { $0 as? String } ?? []
        return Set(paths.filter { $0.contains("_EXTERNAL_DATA/") && !$0.hasPrefix(".strata-backups") })
    }
}
