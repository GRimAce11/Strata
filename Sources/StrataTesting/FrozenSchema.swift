public import SwiftData
public import Foundation
internal import StrataCore
internal import StrataInspect
internal import XCTest

/// Asserts that a schema you have already shipped has not been edited.
///
/// Stores on your users' devices were written by the schema as it was when
/// you released it. If a `@Model` behind a shipped `VersionedSchema` changes
/// (often because old versions point at the live model classes), those stores
/// match no version in your plan and the app fails to open them.
///
/// The first run writes `__Snapshots__/<SchemaName>.schema.json` next to the
/// test file and fails; commit that file. Later runs compare the schema with
/// it: the version identifier, each entity's Core Data version hash, and the
/// names and types of its attributes and relationships.
///
/// ```swift
/// func test_shippedSchemasAreFrozen() {
///     assertSchemaFrozen(SchemaV1.self)
///     assertSchemaFrozen(SchemaV2.self)
/// }
/// ```
///
/// Add a schema when you release it. Delete its file to record it again, only
/// if no released build ever used the old one.
///
/// This reports through `XCTFail`. In a Swift Testing suite use
/// `expectSchemaFrozen(_:matches:directory:filePath:sourceLocation:)`.
public func assertSchemaFrozen(
    _ schema: any VersionedSchema.Type,
    matches lockFile: String? = nil,
    directory: URL? = nil,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    checkSchemaFrozen(
        schema,
        matches: lockFile,
        directory: directory,
        sourceFilePath: String(describing: file),
        report: { XCTFail($0, file: file, line: line) }
    )
}

/// The committed file.
private struct SchemaLock: Codable {
    let schema: SchemaSnapshot
    /// Entity name to hex-encoded version hash.
    let entityHashes: [String: String]
}

/// The comparison behind both the XCTest and Swift Testing assertions.
func checkSchemaFrozen(
    _ schema: any VersionedSchema.Type,
    matches lockFile: String?,
    directory: URL?,
    sourceFilePath: String,
    report: (String) -> Void
) {
    let name = String(describing: schema)
    let url = (directory ?? URL(fileURLWithPath: sourceFilePath)
        .deletingLastPathComponent()
        .appending(path: "__Snapshots__", directoryHint: .isDirectory))
        .appending(path: lockFile ?? "\(name).schema.json")

    guard let hashes = SafeModelContainer.modelVersionHashes(of: schema) else {
        report("Could not build a store for \(name), so it can't be checked.")
        return
    }
    let current = SchemaLock(
        schema: SchemaSnapshot(schema),
        entityHashes: hashes.mapValues { $0.map { String(format: "%02x", $0) }.joined() }
    )

    do {
        guard FileManager.default.fileExists(atPath: url.path) else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try encoder.encode(current).write(to: url, options: .atomic)
            report("Recorded \(name) at \(url.path). Commit the file and re-run the test.")
            return
        }

        let locked = try JSONDecoder().decode(SchemaLock.self, from: Data(contentsOf: url))
        let changes = schemaChanges(from: locked, to: current)
        guard !changes.isEmpty else { return }
        report(
            """
            \(name) no longer matches \(url.lastPathComponent):
            \(changes.map { "- \($0)" }.joined(separator: "\n"))
            If this schema has shipped, undo the edit and make the change in a new \
            VersionedSchema with its own copy of the models.
            """
        )
    } catch {
        report("Could not read or write \(url.path): \(error)")
    }
}

/// What differs, in words. Empty when the schema is unchanged.
private func schemaChanges(from locked: SchemaLock, to current: SchemaLock) -> [String] {
    var changes: [String] = []
    let old = locked.schema, new = current.schema
    if old.versionIdentifier != new.versionIdentifier {
        changes.append("version identifier \(old.versionIdentifier) is now \(new.versionIdentifier)")
    }

    let oldEntities = Dictionary(uniqueKeysWithValues: old.entities.map { ($0.name, $0) })
    let newEntities = Dictionary(uniqueKeysWithValues: new.entities.map { ($0.name, $0) })
    for name in Set(oldEntities.keys).union(newEntities.keys).sorted() {
        guard let before = oldEntities[name] else {
            changes.append("entity \(name) was added")
            continue
        }
        guard let after = newEntities[name] else {
            changes.append("entity \(name) was removed")
            continue
        }
        var details = memberChanges(
            "attribute",
            Dictionary(uniqueKeysWithValues: before.attributes.map { ($0.name, $0) }),
            Dictionary(uniqueKeysWithValues: after.attributes.map { ($0.name, $0) })
        )
        details += memberChanges(
            "relationship",
            Dictionary(uniqueKeysWithValues: before.relationships.map { ($0.name, $0) }),
            Dictionary(uniqueKeysWithValues: after.relationships.map { ($0.name, $0) })
        )
        if details.isEmpty, locked.entityHashes[name] != current.entityHashes[name] {
            // Cardinality, inverses and the like aren't in the description.
            details = ["version hash differs"]
        }
        changes += details.map { "\(name): \($0)" }
    }
    return changes
}

private func memberChanges<Member: Equatable>(
    _ kind: String, _ old: [String: Member], _ new: [String: Member]
) -> [String] {
    Set(old.keys).union(new.keys).sorted().compactMap { name -> String? in
        switch (old[name], new[name]) {
        case (nil, _): "\(kind) \(name) was added"
        case (_, nil): "\(kind) \(name) was removed"
        case let (before, after) where before != after: "\(kind) \(name) changed"
        default: nil
        }
    }
}
