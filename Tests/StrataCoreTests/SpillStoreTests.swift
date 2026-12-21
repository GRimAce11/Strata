import XCTest
import SwiftData
import StrataCore
import StrataTesting
import PostsDemo

/// A `Codable` stand-in for what `Transform` carries from `willMigrate` to
/// `didMigrate`.
private struct SpillSnapshot: Codable, Sendable {
    let id: String
    let title: String
    let createdAt: Date
}

final class SpillStoreTests: XCTestCase, MigrationTestCase {

    // MARK: - SpillStore

    func test_stays_in_memory_up_to_the_threshold() throws {
        let store = SpillStore(threshold: 3)
        for i in 0..<3 { try store.set("k\(i)", Data("v\(i)".utf8)) }

        XCTAssertFalse(store.isSpilled)
        XCTAssertNil(store.spillFileURL)
        XCTAssertEqual(store.count, 3)
        XCTAssertEqual(try store.get("k1"), Data("v1".utf8))
        XCTAssertNil(try store.get("missing"))
    }

    func test_spills_past_the_threshold_and_keeps_every_value() throws {
        let store = SpillStore(threshold: 3)
        for i in 0..<10 { try store.set("k\(i)", Data("v\(i)".utf8)) }

        XCTAssertTrue(store.isSpilled)
        let url = try XCTUnwrap(store.spillFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(store.count, 10)
        for i in 0..<10 {
            XCTAssertEqual(try store.get("k\(i)"), Data("v\(i)".utf8), "k\(i)")
        }
        XCTAssertNil(try store.get("missing"))
    }

    func test_a_later_value_replaces_an_earlier_one_in_both_phases() throws {
        let store = SpillStore(threshold: 2)
        try store.set("a", Data("old".utf8))
        try store.set("a", Data("new".utf8))
        XCTAssertEqual(store.count, 1)
        XCTAssertEqual(try store.get("a"), Data("new".utf8))

        try store.set("b", Data("1".utf8))
        try store.set("c", Data("2".utf8))                  // spills here
        XCTAssertTrue(store.isSpilled)
        try store.set("a", Data("newest".utf8))
        XCTAssertEqual(store.count, 3)
        XCTAssertEqual(try store.get("a"), Data("newest".utf8))
    }

    func test_empty_values_round_trip() throws {
        let store = SpillStore(threshold: 1)
        try store.set("a", Data())
        try store.set("b", Data())
        XCTAssertTrue(store.isSpilled)
        XCTAssertEqual(try store.get("a"), Data())
    }

    func test_appended_values_come_back_in_order() throws {
        let store = SpillStore(threshold: 4)
        for i in 0..<12 { try store.append(Data("v\(i)".utf8)) }

        XCTAssertTrue(store.isSpilled)
        XCTAssertEqual(store.appendedCount, 12)
        for i in 0..<12 {
            XCTAssertEqual(try store.element(at: i), Data("v\(i)".utf8), "element \(i)")
        }
        XCTAssertNil(try store.element(at: 12))
    }

    func test_releasing_the_store_deletes_the_spill_file() throws {
        var url: URL?
        do {
            let store = SpillStore(threshold: 1)
            try store.set("a", Data("1".utf8))
            try store.set("b", Data("2".utf8))
            url = store.spillFileURL
            XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(url).path))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(url).path))
    }

    // MARK: - Rename

    func test_Rename_spilling_to_disk_restores_every_value() async throws {
        let rows = 25
        let store = try fixture(schema: PostsSchemaV2.self) { ctx in
            for i in 0..<rows {
                ctx.insert(PostsSchemaV2.Post(id: "p\(i)", title: "t\(i)", body: "body \(i)", createdAt: .now))
            }
        }
        // A threshold far below the row count forces the on-disk path.
        var rename = Rename(
            \PostsSchemaV2.Post.body, to: \PostsSchemaV3.Post.content,
            sourceKey: \PostsSchemaV2.Post.id, destinationKey: \PostsSchemaV3.Post.id,
            spillingAfter: 3
        )
        rename.batchSize = 4
        let plan = MigrationPlan(schemas: [PostsSchemaV2.self, PostsSchemaV3.self]) {
            Stage(from: PostsSchemaV2.self, to: PostsSchemaV3.self) {
                rename
            }
        }

        let container = try await migrate(store: store, to: PostsSchemaV3.self, plan: plan)
        let posts = try ModelContext(container)
            .fetch(FetchDescriptor<PostsSchemaV3.Post>())
            .sorted { $0.id < $1.id }

        XCTAssertEqual(posts.count, rows)
        for post in posts {
            XCTAssertEqual(post.content, "body \(post.id.dropFirst())", post.id)
        }
    }

    // MARK: - Transform

    func test_Transform_spilling_to_disk_rebuilds_every_row_once() async throws {
        let rows = 25
        let store = try fixture(schema: PostsSchemaV1.self) { ctx in
            for i in 0..<rows {
                ctx.insert(PostsSchemaV1.Post(id: "p\(i)", title: "title\(i)", body: "old", createdAt: .now))
            }
        }
        var transform = Transform(
            from: PostsSchemaV1.Post.self,
            to: PostsSchemaV2.Post.self,
            spillingAfter: 3,
            capture: { old in SpillSnapshot(id: old.id, title: old.title, createdAt: old.createdAt) },
            build: { context, snapshot in
                context.insert(PostsSchemaV2.Post(
                    id: snapshot.id,
                    title: snapshot.title.uppercased(),
                    body: "rebuilt",
                    createdAt: snapshot.createdAt,
                    authorName: "migrated"
                ))
            }
        )
        transform.batchSize = 4
        let plan = MigrationPlan(schemas: [PostsSchemaV1.self, PostsSchemaV2.self]) {
            Stage(from: PostsSchemaV1.self, to: PostsSchemaV2.self) {
                transform
            }
        }

        let container = try await migrate(store: store, to: PostsSchemaV2.self, plan: plan)
        let posts = try ModelContext(container)
            .fetch(FetchDescriptor<PostsSchemaV2.Post>())
            .sorted { $0.id < $1.id }

        XCTAssertEqual(posts.count, rows)
        XCTAssertEqual(Set(posts.map(\.id)), Set((0..<rows).map { "p\($0)" }))
        XCTAssertTrue(posts.allSatisfy { $0.body == "rebuilt" && $0.title.hasPrefix("TITLE") },
                      "Rows must be the rebuilt ones, not the carried-over originals")
    }
}
