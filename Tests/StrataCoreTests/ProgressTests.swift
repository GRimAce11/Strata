import XCTest
import SwiftData
import StrataCore
import StrataTesting
import PostsDemo

/// Collects progress events from the thread SwiftData migrates on.
private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [MigrationProgress] = []

    func record(_ event: MigrationProgress) {
        lock.lock(); defer { lock.unlock() }
        stored.append(event)
    }

    var events: [MigrationProgress] {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    func rows(in phase: MigrationProgress.Phase, operation: String) -> [Int] {
        events
            .filter { $0.kind == .rowsProcessed && $0.phase == phase && $0.operation == operation }
            .map(\.rowsProcessed)
    }
}

final class ProgressTests: XCTestCase, MigrationTestCase {

    private func migrateReporting<S: VersionedSchema>(
        store: URL,
        to schema: S.Type,
        plan: MigrationPlan,
        into log: EventLog
    ) async throws {
        _ = try await SafeModelContainer.make(
            for: Schema(versionedSchema: schema),
            plan: plan,
            storeURL: store,
            safety: .none,
            progress: { log.record($0) }
        )
    }

    // MARK: - Rename across several batches

    func test_Rename_reports_every_batch_in_both_phases() async throws {
        let store = try fixture(schema: PostsSchemaV2.self) { ctx in
            for i in 0..<10 {
                ctx.insert(PostsSchemaV2.Post(id: "p\(i)", title: "t", body: "b\(i)", createdAt: .now))
            }
        }
        var rename = Rename(
            \PostsSchemaV2.Post.body, to: \PostsSchemaV3.Post.content,
            sourceKey: \PostsSchemaV2.Post.id, destinationKey: \PostsSchemaV3.Post.id
        )
        rename.batchSize = 3
        let plan = MigrationPlan(schemas: [PostsSchemaV2.self, PostsSchemaV3.self]) {
            Stage(from: PostsSchemaV2.self, to: PostsSchemaV3.self) { rename }
        }

        let log = EventLog()
        try await migrateReporting(store: store, to: PostsSchemaV3.self, plan: plan, into: log)

        let events = log.events
        let name = rename.description
        XCTAssertEqual(events.first?.kind, .stageStarted)
        XCTAssertEqual(events.last?.kind, .stageFinished)
        XCTAssertTrue(events.allSatisfy { $0.stageIndex == 0 && $0.stageCount == 1 })

        XCTAssertEqual(log.rows(in: .willMigrate, operation: name), [3, 6, 9, 10])
        XCTAssertEqual(log.rows(in: .didMigrate, operation: name), [3, 6, 9, 10])

        let batches = events.filter { $0.kind == .rowsProcessed }
        XCTAssertTrue(batches.allSatisfy { $0.rowsTotal == 10 }, "\(batches)")
        XCTAssertEqual(batches.last?.fractionCompleted, 1)

        // Started before its rows, finished after them, once per phase.
        let started = events.filter { $0.kind == .operationStarted && $0.operation == name }
        let finished = events.filter { $0.kind == .operationFinished && $0.operation == name }
        XCTAssertEqual(started.map(\.phase), [.willMigrate, .didMigrate])
        XCTAssertEqual(finished.map(\.phase), [.willMigrate, .didMigrate])
        XCTAssertEqual(finished.map(\.rowsProcessed), [10, 10])
        let firstRows = try XCTUnwrap(events.firstIndex { $0.kind == .rowsProcessed })
        let firstStart = try XCTUnwrap(events.firstIndex { $0.kind == .operationStarted })
        XCTAssertLessThan(firstStart, firstRows)
    }

    // MARK: - DeleteAll

    func test_DeleteAll_reports_rows_removed_against_the_total() async throws {
        let store = try fixture(schema: PostsSchemaV1.self) { ctx in
            for i in 0..<5 {
                ctx.insert(PostsSchemaV1.Post(id: "p\(i)", title: "t", body: "", createdAt: .now))
            }
        }
        let delete = DeleteAll(PostsSchemaV2.Post.self, batchSize: 2)
        let plan = MigrationPlan(schemas: [PostsSchemaV1.self, PostsSchemaV2.self]) {
            Stage(from: PostsSchemaV1.self, to: PostsSchemaV2.self) { delete }
        }

        let log = EventLog()
        try await migrateReporting(store: store, to: PostsSchemaV2.self, plan: plan, into: log)

        XCTAssertEqual(log.rows(in: .didMigrate, operation: delete.description), [2, 4, 5])
        XCTAssertEqual(
            log.events.filter { $0.kind == .rowsProcessed }.map(\.rowsTotal),
            [5, 5, 5]
        )
    }

    // MARK: - Custom operations

    func test_a_custom_operation_can_report_its_own_progress() async throws {
        let store = try fixture(schema: PostsSchemaV1.self) { _ in }
        let plan = MigrationPlan(schemas: [PostsSchemaV1.self, PostsSchemaV2.self]) {
            Stage(from: PostsSchemaV1.self, to: PostsSchemaV2.self) {
                CustomOperation("Reindex", didMigrate: { _, stash in
                    stash.reportProgress(rowsProcessed: 1, rowsTotal: 2)
                    stash.reportProgress(rowsProcessed: 2, rowsTotal: 2)
                })
            }
        }

        let log = EventLog()
        try await migrateReporting(store: store, to: PostsSchemaV2.self, plan: plan, into: log)

        XCTAssertEqual(log.rows(in: .didMigrate, operation: "Reindex"), [1, 2])
    }

    // MARK: - Nothing to report

    func test_lightweight_stages_report_nothing() async throws {
        let store = try fixture(schema: PostsSchemaV1.self) { ctx in
            ctx.insert(PostsSchemaV1.Post(id: "p1", title: "t", body: "", createdAt: .now))
        }
        let plan = MigrationPlan(schemas: [PostsSchemaV1.self, PostsSchemaV2.self]) {
            Stage(from: PostsSchemaV1.self, to: PostsSchemaV2.self)
        }

        let log = EventLog()
        try await migrateReporting(store: store, to: PostsSchemaV2.self, plan: plan, into: log)

        XCTAssertTrue(log.events.isEmpty, "\(log.events)")
    }

    func test_reporting_progress_without_a_handler_is_harmless() {
        let stash = MigrationStash()
        stash.reportProgress(rowsProcessed: 5, rowsTotal: 10)   // no sink: no-op
    }

    func test_fractionCompleted_needs_a_positive_total() {
        func event(_ processed: Int, _ total: Int?) -> MigrationProgress {
            MigrationProgress(
                kind: .rowsProcessed, stageIndex: 0, stageCount: 1, stage: "s",
                operation: "op", phase: .didMigrate, rowsProcessed: processed, rowsTotal: total
            )
        }
        XCTAssertEqual(event(5, 10).fractionCompleted, 0.5)
        XCTAssertEqual(event(12, 10).fractionCompleted, 1, "clamped")
        XCTAssertNil(event(5, nil).fractionCompleted)
        XCTAssertNil(event(0, 0).fractionCompleted)
    }
}
