#if canImport(Testing)
public import StrataCore
public import SwiftData
public import Foundation
public import Testing

// Swift Testing counterparts of the XCTest assertions. They share their
// comparison logic with the XCTest versions and report through
// `Issue.record`, so a failure shows up on the calling `@Test`.

/// Swift Testing version of ``assertMigrationSnapshot(fixture:through:plan:matches:directory:file:line:)``.
///
/// Runs the migration on `fixtureURL` and compares the resulting store with
/// the recorded JSON snapshot. On the first run (no snapshot file yet) it
/// records the snapshot and records an issue, so a new snapshot is always
/// approved by a second run. Snapshots live in a `__Snapshots__` folder next
/// to the test source file (`filePath`, which you normally leave at its
/// default) unless `directory` says otherwise.
///
/// ```swift
/// @Test func v1ToV2KeepsPosts() async throws {
///     let store = try fixture(schema: SchemaV1.self) { ctx in /* ... */ }
///     try await expectMigrationSnapshot(
///         fixture: store, through: SchemaV2.self, plan: plan, matches: "v1-to-v2.json"
///     )
/// }
/// ```
public func expectMigrationSnapshot<S: VersionedSchema>(
    fixture fixtureURL: URL,
    through finalSchema: S.Type,
    plan: MigrationPlan,
    matches snapshot: String,
    directory: URL? = nil,
    filePath: StaticString = #filePath,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    try await checkMigrationSnapshot(
        fixture: fixtureURL,
        through: finalSchema,
        plan: plan,
        matches: snapshot,
        directory: directory,
        sourceFilePath: String(describing: filePath),
        report: { Issue.record(Comment(rawValue: $0), sourceLocation: sourceLocation) }
    )
}

/// Swift Testing version of ``assertSchemaFrozen(_:matches:directory:file:line:)``.
///
/// ```swift
/// @Test func shippedSchemasAreFrozen() {
///     expectSchemaFrozen(SchemaV1.self)
/// }
/// ```
public func expectSchemaFrozen(
    _ schema: any VersionedSchema.Type,
    matches lockFile: String? = nil,
    directory: URL? = nil,
    filePath: StaticString = #filePath,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    checkSchemaFrozen(
        schema,
        matches: lockFile,
        directory: directory,
        sourceFilePath: String(describing: filePath),
        report: { Issue.record(Comment(rawValue: $0), sourceLocation: sourceLocation) }
    )
}

/// Swift Testing version of ``assertObservableState(of:matches:file:line:)``.
///
/// Captures the object's stored properties with ``captureProperties(of:)``
/// and records an issue for every key in `expected` that is missing or has a
/// different value. Extra properties are ignored.
///
/// ```swift
/// @Test func viewModelSurvivesMigration() {
///     expectObservableState(of: viewModel, matches: ["postCount": "3"])
/// }
/// ```
public func expectObservableState(
    of object: some AnyObject,
    matches expected: [String: String],
    sourceLocation: SourceLocation = #_sourceLocation
) {
    for failure in observableStateFailures(of: object, matches: expected) {
        Issue.record(Comment(rawValue: failure), sourceLocation: sourceLocation)
    }
}
#endif
