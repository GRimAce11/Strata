import Foundation
import SwiftData

/// Fundamentally rebuild entities of one type into entities of another.
///
/// Use ``Transform`` when neither ``Rename`` nor ``Backfill`` is enough —
/// for example, when denormalizing a single entity into multiple rows in
/// another table, or when the source data needs computation more involved
/// than a backfill closure can express.
///
/// ## Design
///
/// SwiftData does not allow source-version and destination-version model
/// types to coexist within a single `ModelContext`: once SwiftData has
/// transformed the schema, the source types are no longer present in the
/// store. To stay honest with this constraint, ``Transform`` is two phases
/// joined by a user-defined `Snapshot` type that bridges them.
///
/// 1. `capture` runs in `willMigrate` against the source schema.
///    Produce a `Snapshot` (a `Sendable` value type) for each source
///    entity. Snapshots are accumulated in batches and stashed.
/// 2. `build` runs in `didMigrate` against the destination schema. For
///    each captured snapshot, produce one or more destination entities
///    and insert them into the supplied context.
///
/// The two-closure form is verbose by design — Transform should be rare,
/// and being explicit about which phase produces which value keeps
/// behavior easy to reason about.
///
/// ```swift
/// struct PostSnapshot: Sendable {
///     let title: String
///     let createdAt: Date
/// }
///
/// Transform(
///     from: PostV1.self,
///     to: PostV2.self,
///     capture: { old in PostSnapshot(title: old.title, createdAt: old.date) },
///     build: { context, snap in
///         let post = PostV2(name: snap.title, createdAt: snap.createdAt)
///         context.insert(post)
///     }
/// )
/// ```
public struct Transform<
    From: PersistentModel,
    To: PersistentModel,
    Snapshot: Sendable
>: MigrationOperation {

    public let capture: @Sendable (From) throws -> Snapshot
    public let build: @Sendable (ModelContext, Snapshot) throws -> Void
    public let description: String

    /// If `true`, source entities that SwiftData carried into the new
    /// schema by default are deleted before `build` runs, so the
    /// transform produces a fresh set of destination entities rather
    /// than duplicating them.
    public let replaceCarried: Bool

    /// Rows fetched per batch during `willMigrate` and during the
    /// `replaceCarried` deletion pass in `didMigrate`.
    public var batchSize: Int = 500

    // UUID-based stash key: collision-free, no _kvcKeyPathString dependency.
    private let stashKey = UUID().uuidString

    // Set only by the Codable initializer: spill snapshots to a temporary
    // file past a threshold instead of holding them all in memory.
    private var spill: SpillCoding<Snapshot>?

    public init(
        from: From.Type,
        to: To.Type,
        replaceCarried: Bool = true,
        capture: @escaping @Sendable (From) throws -> Snapshot,
        build: @escaping @Sendable (ModelContext, Snapshot) throws -> Void
    ) {
        self.capture = capture
        self.build = build
        self.replaceCarried = replaceCarried
        self.description = "Transform \(From.self) → \(To.self)" +
            (replaceCarried ? " (replace carried)" : "")
    }

    public func willMigrate(_ context: ModelContext, stash: MigrationStash) throws {
        var snapshots: [Snapshot] = []
        let spillStore = spill.map { SpillStore(threshold: $0.threshold) }
        let total = stash.isReportingProgress ? try? context.fetchCount(FetchDescriptor<From>()) : nil
        var offset = 0
        while true {
            var descriptor = FetchDescriptor<From>()
            descriptor.fetchLimit = batchSize
            descriptor.fetchOffset = offset
            let batch = try context.fetch(descriptor)
            guard !batch.isEmpty else { break }
            for source in batch {
                let snapshot = try capture(source)
                if let spill, let spillStore {
                    try spillStore.append(try spill.encode(snapshot))
                } else {
                    snapshots.append(snapshot)
                }
            }
            offset += batch.count
            stash.reportProgress(rowsProcessed: offset, rowsTotal: total)
            if batch.count < batchSize { break }
        }
        let capturedCount: Int
        if let spillStore {
            capturedCount = spillStore.appendedCount
            stash.set(stashKey, spillStore)
        } else {
            capturedCount = snapshots.count
            stash.set(stashKey, snapshots)
        }
        StrataLog.operation.debug(
            "Transform captured \(capturedCount, privacy: .public) snapshot(s) for \(self.description, privacy: .public)"
        )
    }

    /// One progress report per `batchSize` snapshots built, and one at the end.
    private func reportBuilt(_ built: Int, of total: Int, to stash: MigrationStash) {
        if built % batchSize == 0 || built == total {
            stash.reportProgress(rowsProcessed: built, rowsTotal: total)
        }
    }

    public func didMigrate(_ context: ModelContext, stash: MigrationStash) throws {
        // Nothing captured for this operation: leave the carried rows alone.
        let spilled: SpillStore? = spill == nil ? nil : stash.get(stashKey)
        let inMemory: [Snapshot]? = spill == nil ? stash.get(stashKey) : nil
        guard spilled != nil || inMemory != nil else { return }

        if replaceCarried {
            // Batch the deletion to avoid loading the full entity graph at once.
            // After each save the deleted rows are gone, so offset stays at 0.
            while true {
                var descriptor = FetchDescriptor<To>()
                descriptor.fetchLimit = batchSize
                let batch = try context.fetch(descriptor)
                guard !batch.isEmpty else { break }
                for entity in batch { context.delete(entity) }
                try context.save()
            }
        }

        let builtFrom: Int
        if let spill, let store = spilled {
            builtFrom = store.appendedCount
            for index in 0..<builtFrom {
                guard let data = try store.element(at: index) else { continue }
                try build(context, try spill.decode(data))
                // Keep the pool of unsaved destination objects bounded too.
                if (index + 1) % batchSize == 0, context.hasChanges { try context.save() }
                reportBuilt(index + 1, of: builtFrom, to: stash)
            }
        } else if let snapshots = inMemory {
            builtFrom = snapshots.count
            for (index, snapshot) in snapshots.enumerated() {
                try build(context, snapshot)
                reportBuilt(index + 1, of: builtFrom, to: stash)
            }
        } else {
            builtFrom = 0
        }
        StrataLog.operation.debug(
            "Transform built from \(builtFrom, privacy: .public) snapshot(s) for \(self.description, privacy: .public)"
        )
    }
}

// MARK: - Bounded-memory capture

extension Transform where Snapshot: Codable {

    /// Like ``init(from:to:replaceCarried:capture:build:)``, but keeps memory
    /// bounded on large stores.
    ///
    /// Captured snapshots stay in memory until there are `spillingAfter` of
    /// them; past that they are written to a temporary SQLite file
    /// (JSON-encoded) and read back, in order, in `didMigrate`. The file is
    /// deleted when the stage ends. `build` runs the same way in both cases,
    /// but with spilling the context is also saved every `batchSize` snapshots
    /// so unsaved destination objects stay bounded.
    ///
    /// - Parameter spillingAfter: Snapshots held in memory before spilling to
    ///   disk. 50,000 is a reasonable starting point; use a small number in
    ///   tests to exercise the on-disk path.
    public init(
        from: From.Type,
        to: To.Type,
        replaceCarried: Bool = true,
        spillingAfter threshold: Int,
        capture: @escaping @Sendable (From) throws -> Snapshot,
        build: @escaping @Sendable (ModelContext, Snapshot) throws -> Void
    ) {
        self.init(from: from, to: to, replaceCarried: replaceCarried, capture: capture, build: build)
        self.spill = SpillCoding<Snapshot>(threshold: threshold)
    }
}
