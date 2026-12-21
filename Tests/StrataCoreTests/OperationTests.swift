import XCTest
import SwiftData
import StrataCore
import StrataTesting
import PostsDemo

/// What `Transform` carries from the source phase to the destination phase.
private struct PostSnapshot: Sendable {
    let id: String
    let title: String
    let createdAt: Date
}

/// Behaviour of individual operations and helpers that the end-to-end
/// chain tests don't reach.
final class OperationTests: XCTestCase, MigrationTestCase {

    /// With a batch size of 1, deleting during an offset scan skipped every
    /// other matching row. Every match must go, whatever the batch size.
    func test_DeleteWhere_removes_every_match_across_batches() async throws {
        let store = try fixture(schema: PostsSchemaV1.self) { ctx in
            for i in 0..<5 {
                ctx.insert(PostsSchemaV1.Post(id: "x\(i)", title: "x\(i)", body: "", createdAt: .now))
            }
            ctx.insert(PostsSchemaV1.Post(id: "keep", title: "keep", body: "", createdAt: .now))
        }

        let plan = MigrationPlan(schemas: [PostsSchemaV1.self, PostsSchemaV2.self]) {
            Stage(from: PostsSchemaV1.self, to: PostsSchemaV2.self) {
                DeleteWhere(PostsSchemaV2.Post.self, batchSize: 1) { $0.title.hasPrefix("x") }
            }
        }

        let container = try await migrate(store: store, to: PostsSchemaV2.self, plan: plan)
        let titles = try ModelContext(container)
            .fetch(FetchDescriptor<PostsSchemaV2.Post>())
            .map(\.title)
        XCTAssertEqual(titles, ["keep"])
    }

    /// The `#Predicate` form filters in SQLite and deletes in batches; every
    /// match must go and every other row must stay, whatever the batch size.
    func test_DeleteWhere_with_a_predicate_removes_matches_and_keeps_the_rest() async throws {
        let store = try fixture(schema: PostsSchemaV1.self) { ctx in
            for i in 0..<5 {
                ctx.insert(PostsSchemaV1.Post(id: "x\(i)", title: "x\(i)", body: "", createdAt: .now))
            }
            for i in 0..<3 {
                ctx.insert(PostsSchemaV1.Post(id: "k\(i)", title: "keep\(i)", body: "", createdAt: .now))
            }
        }

        let plan = MigrationPlan(schemas: [PostsSchemaV1.self, PostsSchemaV2.self]) {
            Stage(from: PostsSchemaV1.self, to: PostsSchemaV2.self) {
                DeleteWhere(
                    PostsSchemaV2.Post.self,
                    batchSize: 2,
                    predicate: #Predicate<PostsSchemaV2.Post> { $0.title.contains("x") }
                )
            }
        }

        let container = try await migrate(store: store, to: PostsSchemaV2.self, plan: plan)
        let titles = try ModelContext(container)
            .fetch(FetchDescriptor<PostsSchemaV2.Post>())
            .map(\.title)
            .sorted()
        XCTAssertEqual(titles, ["keep0", "keep1", "keep2"])
    }

    func test_DeleteWhere_with_a_predicate_that_matches_nothing_deletes_nothing() async throws {
        let store = try fixture(schema: PostsSchemaV1.self) { ctx in
            ctx.insert(PostsSchemaV1.Post(id: "a", title: "keep", body: "", createdAt: .now))
        }

        let plan = MigrationPlan(schemas: [PostsSchemaV1.self, PostsSchemaV2.self]) {
            Stage(from: PostsSchemaV1.self, to: PostsSchemaV2.self) {
                DeleteWhere(
                    PostsSchemaV2.Post.self,
                    predicate: #Predicate<PostsSchemaV2.Post> { $0.title == "nothing" }
                )
            }
        }

        let container = try await migrate(store: store, to: PostsSchemaV2.self, plan: plan)
        let titles = try ModelContext(container).fetch(FetchDescriptor<PostsSchemaV2.Post>()).map(\.title)
        XCTAssertEqual(titles, ["keep"])
    }

    /// `@Model` properties are not `@objc`, so the name must come from the
    /// key path's description rather than `_kvcKeyPathString`.
    func test_property_name_resolves_for_model_key_paths() {
        XCTAssertEqual(_strataPropertyName(\PostsSchemaV2.Post.body), "body")
        XCTAssertEqual(_strataPropertyName(\PostsSchemaV2.Post.authorName), "authorName")
    }

    // MARK: - DeleteAll

    /// Every row must go, including when it takes several batches.
    func test_DeleteAll_removes_every_row_across_batches() async throws {
        let store = try fixture(schema: PostsSchemaV1.self) { ctx in
            for i in 0..<5 {
                ctx.insert(PostsSchemaV1.Post(id: "p\(i)", title: "t\(i)", body: "", createdAt: .now))
            }
        }

        let plan = MigrationPlan(schemas: [PostsSchemaV1.self, PostsSchemaV2.self]) {
            Stage(from: PostsSchemaV1.self, to: PostsSchemaV2.self) {
                DeleteAll(PostsSchemaV2.Post.self, batchSize: 2)
            }
        }

        let container = try await migrate(store: store, to: PostsSchemaV2.self, plan: plan)
        let remaining = try ModelContext(container).fetch(FetchDescriptor<PostsSchemaV2.Post>())
        XCTAssertTrue(remaining.isEmpty)
    }

    func test_DeleteAll_on_an_empty_store_is_a_no_op() async throws {
        let store = try fixture(schema: PostsSchemaV1.self) { _ in }

        let plan = MigrationPlan(schemas: [PostsSchemaV1.self, PostsSchemaV2.self]) {
            Stage(from: PostsSchemaV1.self, to: PostsSchemaV2.self) {
                DeleteAll(PostsSchemaV2.Post.self)
            }
        }

        let container = try await migrate(store: store, to: PostsSchemaV2.self, plan: plan)
        XCTAssertTrue(try ModelContext(container).fetch(FetchDescriptor<PostsSchemaV2.Post>()).isEmpty)
    }

    // MARK: - Transform

    private func makeTransform(batchSize: Int) -> Transform<PostsSchemaV1.Post, PostsSchemaV2.Post, PostSnapshot> {
        var transform = Transform(
            from: PostsSchemaV1.Post.self,
            to: PostsSchemaV2.Post.self,
            capture: { old in PostSnapshot(id: old.id, title: old.title, createdAt: old.createdAt) },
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
        transform.batchSize = batchSize
        return transform
    }

    /// Every captured row is rebuilt exactly once (no duplicates from the
    /// carried rows, none lost), whatever the batch size.
    private func assertTransformRebuildsEveryRow(batchSize: Int) async throws {
        let store = try fixture(schema: PostsSchemaV1.self) { ctx in
            for i in 0..<5 {
                ctx.insert(PostsSchemaV1.Post(id: "p\(i)", title: "title\(i)", body: "old", createdAt: .now))
            }
        }
        let transform = makeTransform(batchSize: batchSize)

        let plan = MigrationPlan(schemas: [PostsSchemaV1.self, PostsSchemaV2.self]) {
            Stage(from: PostsSchemaV1.self, to: PostsSchemaV2.self) {
                transform
            }
        }

        let container = try await migrate(store: store, to: PostsSchemaV2.self, plan: plan)
        let posts = try ModelContext(container)
            .fetch(FetchDescriptor<PostsSchemaV2.Post>())
            .sorted { $0.id < $1.id }

        XCTAssertEqual(posts.map(\.id), (0..<5).map { "p\($0)" })
        XCTAssertEqual(posts.map(\.title), (0..<5).map { "TITLE\($0)" })
        XCTAssertTrue(posts.allSatisfy { $0.body == "rebuilt" && $0.authorName == "migrated" },
                      "Rows must be the rebuilt ones, not the carried-over originals")
    }

    func test_Transform_rebuilds_every_row() async throws {
        try await assertTransformRebuildsEveryRow(batchSize: 500)
    }

    func test_Transform_rebuilds_every_row_with_batchSize_1() async throws {
        try await assertTransformRebuildsEveryRow(batchSize: 1)
    }
}
