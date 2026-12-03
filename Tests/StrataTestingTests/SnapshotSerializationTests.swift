import XCTest
import SwiftData
import StrataCore
@testable import StrataTesting
import PostsDemo

/// `assertMigrationSnapshot` must record each model's attribute values.
/// Reading @Model objects with Mirror gave rows with no fields at all,
/// so snapshots could not catch a migration that changed data.
final class SnapshotSerializationTests: XCTestCase, MigrationTestCase {

    private struct Row: Decodable {
        let id: String
        let fields: [String: String]
    }

    func test_snapshot_records_attribute_values() throws {
        let createdAt = Date(timeIntervalSince1970: 0)
        let store = try fixture(schema: PostsSchemaV1.self) { ctx in
            ctx.insert(PostsSchemaV1.Post(id: "p1", title: "Hello", body: "World", createdAt: createdAt))
        }
        let schema = Schema(versionedSchema: PostsSchemaV1.self)
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, url: store)
        )

        let data = try snapshotJSON(from: ModelContext(container), schema: PostsSchemaV1.self)
        let document = try JSONDecoder().decode([String: [Row]].self, from: data)
        let text = String(decoding: data, as: UTF8.self)

        let fields = try XCTUnwrap(document["Post"]?.first?.fields, "No Post row in:\n\(text)")
        XCTAssertEqual(fields["id"], "p1", text)
        XCTAssertEqual(fields["title"], "Hello", text)
        XCTAssertEqual(fields["body"], "World", text)
        XCTAssertEqual(fields["createdAt"], "1970-01-01T00:00:00Z", text)
    }
}
