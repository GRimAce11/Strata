#if canImport(Testing)
import Testing
import Foundation
import SwiftData
import StrataCore
@testable import StrataTesting
import PostsDemo

/// The Swift Testing counterparts of the XCTest assertions: one test that
/// passes and one that records an expected issue (`withKnownIssue`) for each.
///
/// The suite is serialized: Swift Testing runs tests in parallel by default,
/// and two containers migrating V1 and V2 of the same `Post` entity at once
/// crash SwiftData ("Cannot find authorName because it is not known to this
/// model type"). XCTest runs these cases one at a time.
@Suite(.serialized) final class SwiftTestingAssertionTests: MigrationTestCase {

    private final class ViewModel {
        var postCount = 3
        var isLoading = false
    }

    private let plan = MigrationPlan(schemas: [
        PostsSchemaV1.self, PostsSchemaV2.self,
    ]) {
        Stage(from: PostsSchemaV1.self, to: PostsSchemaV2.self)
    }

    private func makeFixture() throws -> URL {
        try fixture(schema: PostsSchemaV1.self) { ctx in
            ctx.insert(PostsSchemaV1.Post(id: "p1", title: "Hello", body: "World", createdAt: Date(timeIntervalSince1970: 0)))
        }
    }

    private func makeSnapshotDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "strata-snapshots-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    // MARK: expectObservableState

    @Test func observableState_matches() {
        expectObservableState(of: ViewModel(), matches: ["postCount": "3", "isLoading": "false"])
    }

    @Test func observableState_mismatch_and_missing_property_are_recorded() {
        withKnownIssue(isIntermittent: false) {
            expectObservableState(of: ViewModel(), matches: ["postCount": "4", "nope": "1"])
        } matching: { issue in
            issue.comments.contains { $0.rawValue.contains("expected \"4\"") || $0.rawValue.contains("'nope' not found") }
        }
    }

    // MARK: expectMigrationSnapshot

    @Test func migrationSnapshot_records_then_matches() async throws {
        let directory = try makeSnapshotDirectory()

        // First run: no snapshot yet, so it records one and reports an issue.
        try await withKnownIssue {
            try await expectMigrationSnapshot(
                fixture: makeFixture(), through: PostsSchemaV2.self, plan: plan,
                matches: "v1_to_v2.json", directory: directory
            )
        } matching: { issue in
            issue.comments.contains { $0.rawValue.contains("Recorded new snapshot") }
        }
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: "v1_to_v2.json").path))

        // Second run: compares against the recorded bytes and records nothing.
        try await expectMigrationSnapshot(
            fixture: makeFixture(), through: PostsSchemaV2.self, plan: plan,
            matches: "v1_to_v2.json", directory: directory
        )
    }

    @Test func migrationSnapshot_mismatch_is_recorded() async throws {
        let directory = try makeSnapshotDirectory()
        try Data("{}".utf8).write(to: directory.appending(path: "wrong.json"))

        try await withKnownIssue {
            try await expectMigrationSnapshot(
                fixture: makeFixture(), through: PostsSchemaV2.self, plan: plan,
                matches: "wrong.json", directory: directory
            )
        } matching: { issue in
            issue.comments.contains { $0.rawValue.contains("Migration snapshot mismatch") }
        }
    }
}
#endif
