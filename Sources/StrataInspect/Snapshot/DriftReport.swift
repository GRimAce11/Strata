public import Foundation

/// The result of comparing a ``SchemaSnapshot`` with a store on disk, ready to
/// print and to turn into an exit status. This is what `strata drift --schema`
/// shows.
///
/// The check sees table names and attribute column names only. A column whose
/// type changed, or a relationship that moved, is not drift as far as it can
/// tell.
public struct DriftReport: Sendable, Equatable {
    /// The store file's name.
    public let store: String
    /// The schema's name and version, such as `PostsSchemaV3 (3.0.0)`.
    public let schema: String
    /// One line per difference; empty when the store matches.
    public let reasons: [String]

    public var isClean: Bool { reasons.isEmpty }

    /// `0` when the store matches the schema, `1` when it has drifted.
    public var exitCode: Int32 { isClean ? 0 : 1 }

    public init(store: String, schema: String, reasons: [String]) {
        self.store = store
        self.schema = schema
        self.reasons = reasons
    }

    /// Human-readable output.
    public func text() -> String {
        var lines = ["Store:  \(store)", "Schema: \(schema)", ""]
        if isClean {
            lines.append("No drift: every declared table and attribute column is present.")
            lines.append("(Checks table and attribute column names only, not column types or relationships.)")
        } else {
            lines.append("Drift (\(reasons.count)):")
            lines.append(contentsOf: reasons.map { "  - \($0)" })
        }
        return lines.joined(separator: "\n")
    }

    /// Machine-readable output: `store`, `schema`, `clean` and `drift`.
    public func json() throws -> String {
        struct Output: Encodable {
            let store: String
            let schema: String
            let clean: Bool
            let drift: [String]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        let data = try encoder.encode(Output(store: store, schema: schema, clean: isClean, drift: reasons))
        return String(decoding: data, as: UTF8.self)
    }
}
