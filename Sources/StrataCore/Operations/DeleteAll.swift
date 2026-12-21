import Foundation
import SwiftData

/// Delete every entity of a given model.
///
/// Useful when a schema version retires an entire entity, or when a
/// transform replaces a source set wholesale. Runs in `didMigrate`
/// against the destination schema (where the model is still being
/// dropped or has just been replaced).
///
/// ```swift
/// DeleteAll(LegacyCacheEntryV2.self)
/// ```
public struct DeleteAll<Model: PersistentModel>: MigrationOperation {
    public let description: String

    /// Rows deleted per batch. Default 500.
    public let batchSize: Int

    public init(_ model: Model.Type, batchSize: Int = 500) {
        self.description = "DeleteAll \(Model.self)"
        self.batchSize = batchSize
    }

    public func didMigrate(_ context: ModelContext, stash: MigrationStash) throws {
        // Fetch without offset: after each save the deleted rows are gone,
        // so the next fetch at offset 0 returns the next page of survivors.
        var removed = 0
        let total = stash.isReportingProgress ? try? context.fetchCount(FetchDescriptor<Model>()) : nil
        while true {
            var descriptor = FetchDescriptor<Model>()
            descriptor.fetchLimit = batchSize
            let batch = try context.fetch(descriptor)
            guard !batch.isEmpty else { break }
            for object in batch { context.delete(object) }
            try context.save()
            removed += batch.count
            stash.reportProgress(rowsProcessed: removed, rowsTotal: total)
        }
        StrataLog.operation.debug(
            "DeleteAll removed \(removed, privacy: .public) row(s) of \(String(describing: Model.self), privacy: .public)"
        )
    }
}

/// Delete entities matching a condition.
///
/// There are two forms. Use the `#Predicate` form when the condition can be
/// written as a predicate; SQLite does the filtering and only one batch of
/// rows is in memory at a time:
///
/// ```swift
/// DeleteWhere(PostV2.self, predicate: #Predicate { $0.isLegacy })
/// ```
///
/// Use the closure form for conditions a predicate can't express:
///
/// ```swift
/// DeleteWhere(PostV2.self) { $0.title.hasPrefix("tmp-") }
/// ```
///
/// > Note: The closure form is evaluated in Swift, not by SQLite, so it is
/// > `O(n)` in the number of entities. Matching rows are collected during the
/// > scan and deleted after it, and the orchestrator saves the deletions, so
/// > peak memory is proportional to the number of matching rows. For very
/// > large stores prefer the `#Predicate` form.
public struct DeleteWhere<Model: PersistentModel>: MigrationOperation {
    public let description: String

    /// The condition, as a closure. For the `#Predicate` form this evaluates
    /// the predicate in Swift; the operation itself filters in SQLite.
    public let predicate: @Sendable (Model) -> Bool

    /// Rows scanned per fetch (closure form) or deleted per batch
    /// (`#Predicate` form). Default 500.
    public let batchSize: Int

    /// Set by the `#Predicate` form; `nil` for the closure form.
    private let storePredicate: Predicate<Model>?

    public init(
        _ model: Model.Type,
        batchSize: Int = 500,
        where predicate: @escaping @Sendable (Model) -> Bool
    ) {
        self.description = "DeleteWhere \(Model.self)"
        self.batchSize = batchSize
        self.predicate = predicate
        self.storePredicate = nil
    }

    /// Delete the rows matching `predicate`, filtering in SQLite.
    ///
    /// Rows are deleted and saved in batches of `batchSize`, so memory stays
    /// bounded however many rows match.
    public init(
        _ model: Model.Type,
        batchSize: Int = 500,
        predicate: Predicate<Model>
    ) {
        self.description = "DeleteWhere \(Model.self) (predicate)"
        self.batchSize = batchSize
        self.predicate = { row in (try? predicate.evaluate(row)) ?? false }
        self.storePredicate = predicate
    }

    public func didMigrate(_ context: ModelContext, stash: MigrationStash) throws {
        if let storePredicate {
            try deleteMatching(storePredicate, in: context, stash: stash)
        } else {
            try deleteByScanning(in: context, stash: stash)
        }
    }

    private func deleteMatching(
        _ predicate: Predicate<Model>,
        in context: ModelContext,
        stash: MigrationStash
    ) throws {
        // After each save the deleted rows no longer match, so every fetch
        // starts again at offset 0 and returns the next batch of matches.
        var removed = 0
        let total = stash.isReportingProgress
            ? try? context.fetchCount(FetchDescriptor<Model>(predicate: predicate))
            : nil
        while true {
            var descriptor = FetchDescriptor<Model>(predicate: predicate)
            descriptor.fetchLimit = batchSize
            let batch = try context.fetch(descriptor)
            guard !batch.isEmpty else { break }
            for object in batch { context.delete(object) }
            try context.save()
            removed += batch.count
            stash.reportProgress(rowsProcessed: removed, rowsTotal: total)
        }
        StrataLog.operation.debug(
            "DeleteWhere (predicate) removed \(removed, privacy: .public) row(s) of \(String(describing: Model.self), privacy: .public)"
        )
    }

    private func deleteByScanning(in context: ModelContext, stash: MigrationStash) throws {
        // Scan everything first, then delete. Deleting during the scan would
        // shift the offset pages: fetches include unsaved changes by default,
        // so deleted rows drop out of later pages and the rows that move up
        // into their place would never be checked.
        // Peak memory is O(matching rows) — documented above.
        var matches: [Model] = []
        var total = 0
        let expected = stash.isReportingProgress ? try? context.fetchCount(FetchDescriptor<Model>()) : nil
        var offset = 0
        while true {
            var descriptor = FetchDescriptor<Model>()
            descriptor.fetchLimit = batchSize
            descriptor.fetchOffset = offset
            let batch = try context.fetch(descriptor)
            guard !batch.isEmpty else { break }
            total += batch.count
            matches.append(contentsOf: batch.lazy.filter(predicate))
            offset += batch.count
            // Rows scanned, not rows deleted: deletion happens after the scan.
            stash.reportProgress(rowsProcessed: offset, rowsTotal: expected)
            if batch.count < batchSize { break }
        }
        for object in matches { context.delete(object) }
        let removed = matches.count
        StrataLog.operation.debug(
            "DeleteWhere removed \(removed, privacy: .public)/\(total, privacy: .public) row(s) of \(String(describing: Model.self), privacy: .public)"
        )
    }
}
