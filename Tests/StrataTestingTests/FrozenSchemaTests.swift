import XCTest
@preconcurrency import SwiftData
@testable import StrataTesting
import PostsDemo

/// One schema as released, then the same entity after someone edited it.
enum FrozenReleased: VersionedSchema {
    static let versionIdentifier = Schema.Version(1, 0, 0)
    static let models: [any PersistentModel.Type] = [Note.self]

    @Model final class Note {
        var title: String
        init(title: String) { self.title = title }
    }
}

enum FrozenEdited: VersionedSchema {
    static let versionIdentifier = Schema.Version(1, 0, 0)
    static let models: [any PersistentModel.Type] = [Note.self]

    @Model final class Note {
        var title: String
        var pinned: Bool = false
        init(title: String) { self.title = title }
    }
}

final class FrozenSchemaTests: XCTestCase {

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "strata-frozen-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func failures(_ schema: any VersionedSchema.Type, in directory: URL) -> [String] {
        var messages: [String] = []
        checkSchemaFrozen(
            schema, matches: "note.json", directory: directory,
            sourceFilePath: #filePath, report: { messages.append($0) }
        )
        return messages
    }

    func test_first_run_records_and_fails_then_passes() throws {
        let directory = try makeDirectory()

        XCTAssertEqual(failures(FrozenReleased.self, in: directory).count, 1)
        XCTAssertEqual(failures(FrozenReleased.self, in: directory), [])
    }

    func test_an_edited_schema_fails_and_names_the_change() throws {
        let directory = try makeDirectory()
        _ = failures(FrozenReleased.self, in: directory)

        let messages = failures(FrozenEdited.self, in: directory)

        XCTAssertEqual(messages.count, 1)
        XCTAssertTrue(messages[0].contains("Note: attribute pinned was added"), messages[0])
    }

    func test_the_lock_file_is_not_overwritten_by_a_failing_run() throws {
        let directory = try makeDirectory()
        _ = failures(FrozenReleased.self, in: directory)
        let url = directory.appending(path: "note.json")
        let recorded = try Data(contentsOf: url)

        _ = failures(FrozenEdited.self, in: directory)

        XCTAssertEqual(try Data(contentsOf: url), recorded)
    }

    func test_an_unreadable_lock_file_fails() throws {
        let directory = try makeDirectory()
        try Data("not json".utf8).write(to: directory.appending(path: "note.json"))

        XCTAssertEqual(failures(FrozenReleased.self, in: directory).count, 1)
    }

    /// The lock file is committed, recorded on macOS. CI also runs this on the
    /// iOS Simulator, so it shows whether the hashes match across platforms.
    func test_committed_lock_file_matches_the_demo_schema() {
        assertSchemaFrozen(PostsSchemaV1.self)
    }
}
