import XCTest
import SwiftData
import StrataCore
import StrataTesting
import PostsDemo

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

    /// `@Model` properties are not `@objc`, so the name must come from the
    /// key path's description rather than `_kvcKeyPathString`.
    func test_property_name_resolves_for_model_key_paths() {
        XCTAssertEqual(_strataPropertyName(\PostsSchemaV2.Post.body), "body")
        XCTAssertEqual(_strataPropertyName(\PostsSchemaV2.Post.authorName), "authorName")
    }
}
