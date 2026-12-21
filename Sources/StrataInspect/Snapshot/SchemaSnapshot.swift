import StrataCore
public import SwiftData
public import Foundation

/// A JSON description of a declared schema: its entities, attributes and
/// relationships, by name.
///
/// The `strata` command line tool can't load your `@Model` types, so it can't
/// know what your schema should look like. Export a snapshot from Swift (a
/// test, a build step, a debug menu), commit or ship the file, and let
/// `strata drift --schema <file.json> <store>` compare it with a store:
///
/// ```swift
/// try SchemaSnapshot(PostsSchemaV4.self).write(to: URL(filePath: "schema-v4.json"))
/// ```
///
/// The file is plain, sorted, pretty-printed JSON, so changes to it are
/// reviewable in a diff. It has a `formatVersion`; a file written by a newer
/// Strata is refused rather than guessed at.
public struct SchemaSnapshot: Codable, Sendable, Equatable {

    /// The version of the file format this build of Strata writes and reads.
    public static let currentFormatVersion = 1

    public let formatVersion: Int

    /// The schema type's name, such as `PostsSchemaV4`.
    public let name: String

    /// The schema's `versionIdentifier`, such as `4.0.0`.
    public let versionIdentifier: String

    /// Sorted by name.
    public let entities: [Entity]

    public struct Entity: Codable, Sendable, Equatable {
        public let name: String
        /// Sorted by name.
        public let attributes: [Attribute]
        /// Sorted by name.
        public let relationships: [Relationship]
    }

    public struct Attribute: Codable, Sendable, Equatable {
        public let name: String
        /// The Swift type, for example `String` or `Optional<Date>`.
        public let type: String
        public let isOptional: Bool
        public let isUnique: Bool
    }

    public struct Relationship: Codable, Sendable, Equatable {
        public let name: String
        /// The name of the entity on the other side.
        public let destination: String
    }

    /// Describe `schema`.
    public init(_ schema: any VersionedSchema.Type) {
        let built = Schema(versionedSchema: schema)
        self.formatVersion = Self.currentFormatVersion
        self.name = String(describing: schema)
        self.versionIdentifier = "\(schema.versionIdentifier)"
        self.entities = built.entities
            .map { entity in
                Entity(
                    name: entity.name,
                    attributes: entity.attributesByName.values
                        .map {
                            Attribute(
                                name: $0.name,
                                type: String(describing: $0.valueType),
                                isOptional: $0.isOptional,
                                isUnique: $0.isUnique
                            )
                        }
                        .sorted { $0.name < $1.name },
                    relationships: entity.relationshipsByName.values
                        .map { Relationship(name: $0.name, destination: $0.destination) }
                        .sorted { $0.name < $1.name }
                )
            }
            .sorted { $0.name < $1.name }
    }

    // MARK: - Reading and writing

    /// Why a snapshot file couldn't be loaded.
    public enum LoadError: Error, CustomStringConvertible {
        case unreadable(path: String, reason: String)
        case invalid(path: String, reason: String)
        case unsupportedFormat(path: String, found: Int, supported: Int)

        public var description: String {
            switch self {
            case .unreadable(let path, let reason):
                return "Cannot read schema file \(path): \(reason)"
            case .invalid(let path, let reason):
                return "\(path) is not a valid Strata schema file: \(reason)"
            case .unsupportedFormat(let path, let found, let supported):
                return "\(path) uses schema file format \(found), but this version of Strata " +
                    "reads format \(supported). Update Strata, or export the file again."
            }
        }
    }

    /// Load a snapshot written by ``write(to:)``.
    public init(contentsOf url: URL) throws {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw LoadError.unreadable(path: url.path, reason: error.localizedDescription)
        }

        struct Header: Decodable { let formatVersion: Int }
        let decoder = JSONDecoder()
        do {
            let header = try decoder.decode(Header.self, from: data)
            guard header.formatVersion <= Self.currentFormatVersion else {
                throw LoadError.unsupportedFormat(
                    path: url.path, found: header.formatVersion, supported: Self.currentFormatVersion
                )
            }
            self = try decoder.decode(SchemaSnapshot.self, from: data)
        } catch let error as LoadError {
            throw error
        } catch {
            throw LoadError.invalid(path: url.path, reason: "\(error)")
        }
    }

    /// The snapshot as sorted, pretty-printed JSON.
    public func jsonData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    /// Write the snapshot as JSON, replacing any file at `url`.
    public func write(to url: URL) throws {
        try jsonData().write(to: url, options: .atomic)
    }
}
