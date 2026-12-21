import Foundation

/// A thread-safe key-value store for passing data between a migration
/// stage's `willMigrate` (operating on the source schema) and `didMigrate`
/// (operating on the destination schema).
///
/// Operations such as ``Rename`` capture values keyed by
/// `PersistentIdentifier` in `willMigrate`, then read them back in
/// `didMigrate` to restore them onto the renamed property.
///
/// Strata owns the stash for the duration of a single stage; it is not
/// persisted across stages or across runs.
public final class MigrationStash: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: any Sendable] = [:]
    private let progress: MigrationProgressSink?

    public init() { progress = nil }

    package init(progress: MigrationProgressSink?) { self.progress = progress }

    // MARK: - Progress

    /// Whether the app asked for progress. Operations use this to skip work
    /// that only serves reporting, such as counting rows up front.
    package var isReportingProgress: Bool { progress != nil }

    /// Report that the running operation has processed `rowsProcessed` rows,
    /// out of `rowsTotal` when that is known. Does nothing unless the app
    /// passed a progress handler.
    ///
    /// Built-in operations call this once per batch. Call it from a
    /// ``CustomOperation`` to make its work visible too.
    public func reportProgress(rowsProcessed: Int, rowsTotal: Int? = nil) {
        progress?.rows(processed: rowsProcessed, total: rowsTotal)
    }

    package func stageStarted() { progress?.stageStarted() }
    package func stageFinished() { progress?.stageFinished() }

    package func reporting(
        operation: String,
        phase: MigrationProgress.Phase,
        _ body: () throws -> Void
    ) rethrows {
        guard let progress else { return try body() }
        try progress.reporting(operation: operation, phase: phase, body)
    }

    /// Store a value under `key`. Overwrites any existing value.
    public func set<Value: Sendable>(_ key: String, _ value: Value) {
        lock.lock(); defer { lock.unlock() }
        storage[key] = value
    }

    /// Retrieve a previously-stored value, asserting it is of type `Value`.
    /// Returns nil if the key is unset or the stored value is a different type.
    public func get<Value: Sendable>(_ key: String, as: Value.Type = Value.self) -> Value? {
        lock.lock(); defer { lock.unlock() }
        return storage[key] as? Value
    }

    /// Remove all stored values. Used to free memory between stages.
    public func reset() {
        lock.lock(); defer { lock.unlock() }
        storage.removeAll()
    }
}
