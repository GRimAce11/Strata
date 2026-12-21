public import StrataCore
public import SwiftData
public import Foundation
internal import XCTest

/// Asserts that, after running a migration from a fixture, the
/// destination store's contents match a recorded JSON snapshot.
///
/// On first run (or when the snapshot file is missing), the helper
/// writes the current contents to disk and fails the test with a
/// "recorded" message so the developer must explicitly approve the
/// new snapshot by re-running.
///
/// Snapshot files live under a `__Snapshots__` directory next to the
/// test source file. The on-disk format is a stable, sorted JSON
/// document so diffs are reviewable in code review.
///
/// ## Stability guarantees
///
/// - `Date` values are serialized as ISO 8601 UTC strings.
/// - `UUID` values are serialized as uppercase hyphenated strings.
/// - `URL` values are serialized as absolute strings.
/// - Relationship properties (other `PersistentModel` instances) are
///   omitted — their persistent IDs change between test runs.
/// - All other scalar values use `String(describing:)`.
/// - Values are read through each model's `schemaMetadata` key paths, so
///   every persisted attribute appears under its property name.
///
/// This reports through `XCTFail`. In a Swift Testing suite use
/// `expectMigrationSnapshot(fixture:through:plan:matches:directory:filePath:sourceLocation:)`.
public func assertMigrationSnapshot<S: VersionedSchema>(
    fixture fixtureURL: URL,
    through finalSchema: S.Type,
    plan: MigrationPlan,
    matches snapshot: String,
    directory: URL? = nil,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws {
    try await checkMigrationSnapshot(
        fixture: fixtureURL,
        through: finalSchema,
        plan: plan,
        matches: snapshot,
        directory: directory,
        sourceFilePath: String(describing: file),
        report: { XCTFail($0, file: file, line: line) }
    )
}

/// The comparison behind both ``assertMigrationSnapshot(fixture:through:plan:matches:directory:file:line:)``
/// (XCTest) and its Swift Testing counterpart: runs the migration, serializes
/// the result, and hands every failure message to `report`.
func checkMigrationSnapshot<S: VersionedSchema>(
    fixture fixtureURL: URL,
    through finalSchema: S.Type,
    plan: MigrationPlan,
    matches snapshot: String,
    directory: URL?,
    sourceFilePath: String,
    report: (String) -> Void
) async throws {
    let container = try await SafeModelContainer.make(
        for: Schema(versionedSchema: finalSchema),
        plan: plan,
        storeURL: fixtureURL,
        safety: .none
    )

    let actual = try snapshotJSON(from: ModelContext(container), schema: finalSchema)

    let snapshotDir = directory ?? URL(fileURLWithPath: sourceFilePath)
        .deletingLastPathComponent()
        .appending(path: "__Snapshots__", directoryHint: .isDirectory)
    let snapshotURL = snapshotDir.appending(path: snapshot)

    if !FileManager.default.fileExists(atPath: snapshotURL.path) {
        try FileManager.default.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
        try actual.write(to: snapshotURL)
        report("Recorded new snapshot at \(snapshotURL.path). Re-run the test to verify.")
        return
    }

    let expected = try Data(contentsOf: snapshotURL)
    if actual != expected {
        let actualText = String(data: actual, encoding: .utf8) ?? "<binary>"
        let expectedText = String(data: expected, encoding: .utf8) ?? "<binary>"
        report(
            """
            Migration snapshot mismatch (\(snapshot)).
            --- expected
            \(expectedText.prefix(2000))
            +++ actual
            \(actualText.prefix(2000))
            """
        )
    }
}

// MARK: - Snapshot serialization

/// Walk every model in the schema, fetch all entities, and emit a
/// deterministic JSON document.
///
/// Determinism guarantees:
/// - Models are sorted by name.
/// - Entities are sorted by their stable persistent key (entity name + Z_PK).
/// - Date, UUID, and URL values use stable formatters.
/// - Relationship properties are omitted.
/// Internal (not private) so tests can check the serialized output.
///
/// `forceStoreFallback` skips the reflection path and reads the values from
/// the store's SQLite tables, so tests can check that both agree.
func snapshotJSON<S: VersionedSchema>(
    from context: ModelContext,
    schema: S.Type,
    forceStoreFallback: Bool = false
) throws -> Data {
    let modelTypes = S.models.sorted { String(describing: $0) < String(describing: $1) }
    let builtSchema = Schema(versionedSchema: schema)

    var document: [String: [SnapshotRow]] = [:]
    for type in modelTypes {
        let name = String(describing: type)
        document[name] = try fetchAndSerialize(
            type: type, in: context, schema: builtSchema, forceStoreFallback: forceStoreFallback
        ).sorted()
    }

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
    return try encoder.encode(document)
}

/// Relies on Swift's implicit existential opening: callers pass a
/// `any PersistentModel.Type`, the compiler opens it to the concrete
/// type for this function's body, and `FetchDescriptor<T>` is built
/// against that concrete type.
private func fetchAndSerialize<T: PersistentModel>(
    type: T.Type,
    in context: ModelContext,
    schema: Schema,
    forceStoreFallback: Bool
) throws -> [SnapshotRow] {
    if forceStoreFallback {
        return try storeSnapshotRows(of: type, in: context, schema: schema)
    }
    let properties: [SnapshotProperty]
    do {
        properties = try snapshotProperties(of: type)
    } catch let unreadable as SnapshotUnreadableModel {
        // A future SDK may change SwiftData's private metadata. Read the
        // values from the store's tables instead; if that fails too, report
        // the original problem.
        do {
            return try storeSnapshotRows(of: type, in: context, schema: schema)
        } catch {
            throw SnapshotUnreadableModel(model: unreadable.model, fallbackFailure: "\(error)")
        }
    }
    let objects = try context.fetch(FetchDescriptor<T>())
    let dateFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()
    return objects.map { obj in
        var fields: [String: String] = [:]
        for property in properties {
            // Read through the model's own getter. Mirror can't be used on
            // the model itself: the @Model macro keeps values in its backing
            // data, and the stored `_name` peers are empty placeholders.
            // stableValue returns nil for relationship values (class
            // instances), which are omitted — their identifiers change
            // between test runs.
            let value = obj[keyPath: property.keyPath] as Any
            if let text = stableValue(value, dateFormatter: dateFormatter) {
                fields[property.name] = text
            }
        }
        return SnapshotRow(
            id: stablePersistentKey(obj.persistentModelID),
            fields: fields
        )
    }
}

private struct SnapshotProperty {
    let name: String
    let keyPath: AnyKeyPath
}

private struct SnapshotUnreadableModel: Error, CustomStringConvertible {
    let model: String
    var fallbackFailure: String?

    var description: String {
        var text = "assertMigrationSnapshot could not read the properties of \(model) from its " +
            "schemaMetadata"
        if let fallbackFailure {
            text += ", and reading the store's SQLite tables instead failed too: \(fallbackFailure)"
        }
        return text + ". Please report this with your Xcode version."
    }
}

/// A persisted attribute the store fallback can't turn into text.
private struct SnapshotUnsupportedAttribute: Error, CustomStringConvertible {
    let model: String
    let property: String
    let type: Any.Type
    var description: String {
        "attribute \(model).\(property) has type \(type), which the SQLite fallback can't read"
    }
}

// MARK: - SQLite fallback

/// Values read from the store's tables rather than through key paths.
///
/// Produces the same rows as the reflection path: ids are
/// `<Entity>/<Z_PK>`, relationships are omitted, and every value is
/// formatted the same way. Supports `String`, the integer types, `Bool`,
/// `Double`, `Float`, `Date`, `UUID`, `URL` and `Data` (each optionally).
/// Models with an attribute of another type throw, rather than record a
/// guess.
private func storeSnapshotRows<T: PersistentModel>(
    of type: T.Type,
    in context: ModelContext,
    schema: Schema
) throws -> [SnapshotRow] {
    let modelName = String(describing: type)
    guard let url = context.container.configurations.first?.url,
          FileManager.default.fileExists(atPath: url.path) else {
        throw SnapshotUnreadableModel(model: modelName, fallbackFailure: "the store has no file on disk")
    }
    guard let entity = schema.entities.first(where: { $0.name == modelName }) else {
        throw SnapshotUnreadableModel(model: modelName, fallbackFailure: "the schema has no entity with that name")
    }

    let attributes = entity.attributes.sorted { $0.name < $1.name }
    for attribute in attributes where !isSupportedAttributeType(unwrappingOptionals(attribute.valueType)) {
        throw SnapshotUnsupportedAttribute(model: modelName, property: attribute.name, type: attribute.valueType)
    }

    let rows = try SQLiteStoreReader.rows(
        at: url,
        table: SQLiteStoreReader.tableName(forEntity: entity.name),
        columns: attributes.map { SQLiteStoreReader.columnName(forProperty: $0.name) }
    )

    let dateFormatter = ISO8601DateFormatter()
    dateFormatter.timeZone = TimeZone(identifier: "UTC")
    return try rows.map { row in
        var fields: [String: String] = [:]
        for (attribute, value) in zip(attributes, row.values) {
            fields[attribute.name] = try storeText(
                for: value,
                as: unwrappingOptionals(attribute.valueType),
                model: modelName,
                property: attribute.name,
                dateFormatter: dateFormatter
            )
        }
        return SnapshotRow(id: "\(entity.name)/\(row.primaryKey)", fields: fields)
    }
}

private protocol OptionalAttributeType {
    static var wrappedType: Any.Type { get }
}
extension Optional: OptionalAttributeType {
    fileprivate static var wrappedType: Any.Type { Wrapped.self }
}

private func unwrappingOptionals(_ type: Any.Type) -> Any.Type {
    var current = type
    while let optional = current as? any OptionalAttributeType.Type { current = optional.wrappedType }
    return current
}

private let integerTypes: [Any.Type] = [
    Int.self, Int8.self, Int16.self, Int32.self, Int64.self,
    UInt.self, UInt8.self, UInt16.self, UInt32.self, UInt64.self,
]

private func isSupportedAttributeType(_ type: Any.Type) -> Bool {
    type == String.self || type == Bool.self || type == Double.self || type == Float.self
        || type == Date.self || type == UUID.self || type == URL.self || type == Data.self
        || integerTypes.contains { $0 == type }
}

/// The text the reflection path would record for the same value.
private func storeText(
    for value: SQLiteStoreReader.Value,
    as type: Any.Type,
    model: String,
    property: String,
    dateFormatter: ISO8601DateFormatter
) throws -> String {
    func mismatch() -> SnapshotUnsupportedAttribute {
        SnapshotUnsupportedAttribute(model: model, property: property, type: type)
    }

    if case .null = value { return "nil" }

    if type == String.self {
        guard case .text(let text) = value else { throw mismatch() }
        return text
    }
    if type == Bool.self {
        guard case .integer(let number) = value else { throw mismatch() }
        return number != 0 ? "true" : "false"
    }
    if integerTypes.contains(where: { $0 == type }) {
        guard case .integer(let number) = value else { throw mismatch() }
        return type == UInt64.self ? String(UInt64(bitPattern: number)) : String(number)
    }
    if type == Double.self || type == Float.self {
        let number: Double
        switch value {
        case .real(let real):       number = real
        case .integer(let integer): number = Double(integer)
        default:                    throw mismatch()
        }
        return type == Float.self ? String(describing: Float(number)) : String(describing: number)
    }
    if type == Date.self {
        let seconds: Double
        switch value {
        case .real(let real):       seconds = real
        case .integer(let integer): seconds = Double(integer)
        default:                    throw mismatch()
        }
        // Core Data stores dates as seconds since 2001-01-01.
        return dateFormatter.string(from: Date(timeIntervalSinceReferenceDate: seconds))
    }
    if type == UUID.self {
        switch value {
        case .blob(let data) where data.count == 16:
            return data.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }.uuidString
        case .text(let text):
            guard let uuid = UUID(uuidString: text) else { throw mismatch() }
            return uuid.uuidString
        default:
            throw mismatch()
        }
    }
    if type == URL.self {
        switch value {
        case .text(let text):
            return URL(string: text)?.absoluteString ?? text
        case .blob(let data):
            guard let text = String(data: data, encoding: .utf8) else { throw mismatch() }
            return URL(string: text)?.absoluteString ?? text
        default:
            throw mismatch()
        }
    }
    if type == Data.self {
        guard case .blob(let data) = value else { throw mismatch() }
        return String(describing: data)
    }
    throw mismatch()
}

/// The persisted properties of `T`, from the `schemaMetadata` the @Model
/// macro generates. `Schema.PropertyMetadata` exposes only an initializer
/// (`init(name:keypath:defaultValue:metadata:)`), so its stored `name` and
/// `keypath` are read by reflection.
private func snapshotProperties<T: PersistentModel>(of type: T.Type) throws -> [SnapshotProperty] {
    let properties: [SnapshotProperty] = T.schemaMetadata.compactMap { metadata in
        var name: String?
        var keyPath: AnyKeyPath?
        for child in Mirror(reflecting: metadata).children {
            switch child.label {
            case "name":    name = child.value as? String
            case "keypath": keyPath = child.value as? AnyKeyPath
            default:        break
            }
        }
        guard let name, let keyPath else { return nil }
        return SnapshotProperty(name: name, keyPath: keyPath)
    }
    // A model with metadata but no readable properties means the reflection
    // above no longer matches SwiftData; fail instead of recording empty rows.
    if properties.isEmpty && !T.schemaMetadata.isEmpty {
        throw SnapshotUnreadableModel(model: String(describing: type))
    }
    return properties
}

private func stableValue(_ value: Any, dateFormatter: ISO8601DateFormatter) -> String? {
    // Stable formatters for types whose String(describing:) varies by OS/locale.
    if let date = value as? Date { return dateFormatter.string(from: date) }
    if let uuid = value as? UUID { return uuid.uuidString }
    if let url  = value as? URL  { return url.absoluteString }

    // Unwrap Optional recursively.
    let mirror = Mirror(reflecting: value)
    if mirror.displayStyle == .optional {
        guard let child = mirror.children.first else { return "nil" }
        return stableValue(child.value, dateFormatter: dateFormatter)
    }

    // Class-type values are PersistentModel relationships — skip them,
    // and to-many relationships (collections of model objects) likewise.
    if mirror.displayStyle == .class { return nil }
    if mirror.displayStyle == .collection || mirror.displayStyle == .set,
       mirror.children.contains(where: { Mirror(reflecting: $0.value).displayStyle == .class }) {
        return nil
    }

    return String(describing: value)
}

/// Derive a stable sort key from a `PersistentIdentifier`.
/// Uses entity name + SQLite Z_PK extracted from the identifier description,
/// giving a consistent ordering across OS versions.
private func stablePersistentKey(_ id: PersistentIdentifier) -> String {
    let desc = String(describing: id.id)
    if let slashP = desc.range(of: "/p") {
        let digits = desc[slashP.upperBound...].prefix(while: \.isNumber)
        if !digits.isEmpty { return "\(id.entityName)/\(digits)" }
    }
    return String(describing: id)
}

private struct SnapshotRow: Codable, Comparable {
    let id: String
    let fields: [String: String]

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.id < rhs.id }
}
