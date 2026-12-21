import XCTest
import SwiftData
import StrataCore
import StrataInspect
import StrataTesting
import PostsDemo

final class SchemaSnapshotTests: XCTestCase, MigrationTestCase {

    private func temporaryFile(_ name: String = "schema.json") throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "strata-snapshot-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appending(path: name)
    }

    // MARK: - The snapshot itself

    func test_snapshot_describes_entities_attributes_and_relationships() {
        let snapshot = SchemaSnapshot(PostsSchemaV3.self)

        XCTAssertEqual(snapshot.formatVersion, SchemaSnapshot.currentFormatVersion)
        XCTAssertEqual(snapshot.name, "PostsSchemaV3")
        XCTAssertEqual(snapshot.versionIdentifier, "3.0.0")
        XCTAssertEqual(snapshot.entities.map(\.name), ["Author", "Post"], "sorted by name")

        let post = snapshot.entities.first { $0.name == "Post" }
        XCTAssertEqual(
            post?.attributes.map(\.name),
            ["content", "createdAt", "id", "title"],
            "sorted by name, relationships excluded"
        )
        XCTAssertEqual(post?.attributes.first { $0.name == "id" }?.isUnique, true)
        XCTAssertEqual(post?.relationships.map(\.name), ["author"])
        XCTAssertEqual(post?.relationships.first?.destination, "Author")
    }

    func test_snapshot_round_trips_through_a_file() throws {
        let url = try temporaryFile()
        let original = SchemaSnapshot(PostsSchemaV3.self)

        try original.write(to: url)
        let loaded = try SchemaSnapshot(contentsOf: url)

        XCTAssertEqual(loaded, original)
    }

    func test_json_is_stable_and_sorted() throws {
        let first = try SchemaSnapshot(PostsSchemaV3.self).jsonData()
        let second = try SchemaSnapshot(PostsSchemaV3.self).jsonData()
        XCTAssertEqual(first, second, "Same schema, same bytes")

        let text = String(decoding: first, as: UTF8.self)
        XCTAssertTrue(text.contains("\"formatVersion\" : 1"), text)
        XCTAssertTrue(text.contains("\"PostsSchemaV3\""), text)
    }

    // MARK: - Loading errors

    func test_loading_a_missing_file_says_it_is_unreadable() throws {
        let url = try temporaryFile("missing.json")
        XCTAssertThrowsError(try SchemaSnapshot(contentsOf: url)) { error in
            guard case SchemaSnapshot.LoadError.unreadable = error else {
                return XCTFail("Expected unreadable, got \(error)")
            }
        }
    }

    func test_loading_something_that_is_not_a_snapshot_says_it_is_invalid() throws {
        let url = try temporaryFile()
        try Data("{\"hello\": 1}".utf8).write(to: url)
        XCTAssertThrowsError(try SchemaSnapshot(contentsOf: url)) { error in
            guard case SchemaSnapshot.LoadError.invalid = error else {
                return XCTFail("Expected invalid, got \(error)")
            }
        }
    }

    func test_a_file_from_a_newer_format_is_refused() throws {
        let url = try temporaryFile()
        try Data("{\"formatVersion\": 99}".utf8).write(to: url)
        XCTAssertThrowsError(try SchemaSnapshot(contentsOf: url)) { error in
            guard case SchemaSnapshot.LoadError.unsupportedFormat(_, let found, _) = error else {
                return XCTFail("Expected unsupportedFormat, got \(error)")
            }
            XCTAssertEqual(found, 99)
        }
    }

    // MARK: - Drift from a file

    /// What the CLI does: export V3, then compare a V2 store with the file.
    func test_a_V2_store_drifts_from_an_exported_V3_schema() throws {
        let schemaFile = try temporaryFile()
        try SchemaSnapshot(PostsSchemaV3.self).write(to: schemaFile)
        let v2Store = try fixture(schema: PostsSchemaV2.self) { ctx in
            ctx.insert(PostsSchemaV2.Post(id: "p1", title: "T", body: "B", createdAt: .now))
        }

        let snapshot = try SchemaSnapshot(contentsOf: schemaFile)
        let report = try StoreIntrospector.driftReport(snapshot: snapshot, at: v2Store)

        XCTAssertFalse(report.isClean)
        XCTAssertEqual(report.exitCode, 1)
        XCTAssertTrue(report.reasons.contains { $0.contains("Missing table 'ZAUTHOR'") }, "\(report.reasons)")
        XCTAssertTrue(
            report.reasons.contains { $0.contains("ZCONTENT") && $0.contains("'content'") },
            "\(report.reasons)"
        )
    }

    func test_a_matching_store_is_clean() throws {
        let schemaFile = try temporaryFile()
        try SchemaSnapshot(PostsSchemaV1.self).write(to: schemaFile)
        let store = try fixture(schema: PostsSchemaV1.self) { ctx in
            ctx.insert(PostsSchemaV1.Post(id: "p1", title: "T", body: "B", createdAt: .now))
        }

        let report = try StoreIntrospector.driftReport(
            snapshot: SchemaSnapshot(contentsOf: schemaFile), at: store
        )

        XCTAssertTrue(report.isClean, "\(report.reasons)")
        XCTAssertEqual(report.exitCode, 0)
    }

    func test_a_snapshot_finds_the_same_drift_as_the_declared_schema() throws {
        let v2Store = try fixture(schema: PostsSchemaV2.self) { _ in }

        let fromSnapshot = try StoreIntrospector.detectDrift(
            snapshot: SchemaSnapshot(PostsSchemaV3.self), at: v2Store
        )
        let fromDeclared = try StoreIntrospector.detectDrift(declared: PostsSchemaV3.self, at: v2Store)

        XCTAssertEqual(fromSnapshot, fromDeclared)
        XCTAssertFalse(fromSnapshot.isEmpty)
    }

    func test_a_missing_store_throws() throws {
        let missing = URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString)/store.sqlite")
        XCTAssertThrowsError(try StoreIntrospector.driftReport(
            snapshot: SchemaSnapshot(PostsSchemaV1.self), at: missing
        ))
    }

    // MARK: - Report output

    func test_report_text_lists_every_reason() {
        let report = DriftReport(store: "App.store", schema: "S (1.0.0)", reasons: ["a", "b"])
        let text = report.text()
        XCTAssertTrue(text.contains("Drift (2):"), text)
        XCTAssertTrue(text.contains("  - a"), text)
        XCTAssertTrue(text.contains("  - b"), text)
    }

    func test_clean_report_text_says_what_was_checked() {
        let text = DriftReport(store: "App.store", schema: "S (1.0.0)", reasons: []).text()
        XCTAssertTrue(text.contains("No drift"), text)
        XCTAssertTrue(text.contains("names only"), text)
    }

    func test_report_json_has_the_four_keys() throws {
        let json = try DriftReport(store: "App.store", schema: "S (1.0.0)", reasons: ["x"]).json()
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        )
        XCTAssertEqual(object["store"] as? String, "App.store")
        XCTAssertEqual(object["schema"] as? String, "S (1.0.0)")
        XCTAssertEqual(object["clean"] as? Bool, false)
        XCTAssertEqual(object["drift"] as? [String], ["x"])
    }
}
