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

    // MARK: - SQLite fallback

    /// Opens `store` and serializes it both ways. The fallback exists for
    /// SDKs where reflection on `Schema.PropertyMetadata` stops working, so
    /// it must record exactly what the reflection path records.
    private func assertFallbackMatchesReflection<S: VersionedSchema>(
        store: URL,
        schema: S.Type,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> String {
        let built = Schema(versionedSchema: schema)
        let container = try ModelContainer(
            for: built,
            configurations: ModelConfiguration(schema: built, url: store)
        )
        let context = ModelContext(container)

        let reflected = try snapshotJSON(from: context, schema: schema)
        let fromStore = try snapshotJSON(from: context, schema: schema, forceStoreFallback: true)

        let reflectedText = String(decoding: reflected, as: UTF8.self)
        let storeText = String(decoding: fromStore, as: UTF8.self)
        XCTAssertEqual(storeText, reflectedText, file: file, line: line)
        return storeText
    }

    func test_store_fallback_matches_reflection_for_strings_and_dates() throws {
        let store = try fixture(schema: PostsSchemaV1.self) { ctx in
            ctx.insert(PostsSchemaV1.Post(id: "p1", title: "Hello", body: "World", createdAt: Date(timeIntervalSince1970: 0)))
            ctx.insert(PostsSchemaV1.Post(id: "p2", title: "Second", body: "", createdAt: Date(timeIntervalSince1970: 1_700_000_000)))
        }

        let text = try assertFallbackMatchesReflection(store: store, schema: PostsSchemaV1.self)

        XCTAssertTrue(text.contains("1970-01-01T00:00:00Z"), text)
        XCTAssertTrue(text.contains("2023-11-14T22:13:20Z"), text)
    }

    func test_store_fallback_matches_reflection_for_optionals() throws {
        let store = try fixture(schema: PostsSchemaV2.self) { ctx in
            ctx.insert(PostsSchemaV2.Post(id: "p1", title: "No author", body: "", createdAt: .distantPast))
            ctx.insert(PostsSchemaV2.Post(id: "p2", title: "With author", body: "", createdAt: .distantPast, authorName: "Ann"))
        }

        let text = try assertFallbackMatchesReflection(store: store, schema: PostsSchemaV2.self)

        XCTAssertTrue(text.contains("\"authorName\" : \"Ann\""), text)
        XCTAssertTrue(text.contains("\"authorName\" : \"nil\""), text)
    }

    func test_store_fallback_matches_reflection_with_relationships() throws {
        let store = try fixture(schema: PostsSchemaV4.self) { ctx in
            let author = PostsSchemaV4.Author(id: "a1", name: "Ann")
            ctx.insert(author)
            ctx.insert(PostsSchemaV4.Post(
                id: "p1", title: "Hello", content: "Body",
                createdAt: Date(timeIntervalSince1970: 10), publishedAt: Date(timeIntervalSince1970: 20),
                slug: "hello-p1", author: author
            ))
        }

        let text = try assertFallbackMatchesReflection(store: store, schema: PostsSchemaV4.self)

        XCTAssertTrue(text.contains("hello-p1"), text)
    }
}
