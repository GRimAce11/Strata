import Foundation

/// A progress event from a running migration.
///
/// Pass a ``MigrationProgressHandler`` as `progress:` to
/// ``SafeModelContainer/make(for:plan:storeURL:safety:backupPolicy:cloudKitDatabase:configurations:progress:)``
/// to receive these.
///
/// ## What is reported
///
/// Events come only from *custom* stages, because lightweight stages have no
/// hooks. For each custom stage you get ``Kind/stageStarted``, then for every
/// operation an ``Kind/operationStarted``, any number of
/// ``Kind/rowsProcessed`` (one per batch, from operations that process rows:
/// ``Rename``, ``Transform``, ``Backfill``, ``DeleteAll``, ``DeleteWhere`` and
/// custom operations that call ``MigrationStash/reportProgress(rowsProcessed:rowsTotal:)``)
/// and an ``Kind/operationFinished``, and finally ``Kind/stageFinished``.
/// Every operation gets started/finished events in both phases, even when it
/// does nothing in one of them.
///
/// Nothing is reported when the store is already current, and the work before
/// and after the migration itself (backup, validation, rollback) has no row
/// counts.
///
/// ## Threads
///
/// The handler runs synchronously on the thread SwiftData migrates on, which
/// is not the main actor, and the migration waits for it to return. Keep it
/// quick, and hop to the main actor yourself to update UI.
public struct MigrationProgress: Sendable, Equatable {

    public enum Kind: Sendable, Equatable {
        case stageStarted
        case operationStarted
        /// A batch of rows has been processed.
        case rowsProcessed
        case operationFinished
        case stageFinished
    }

    /// Which half of a stage an operation is running in.
    public enum Phase: Sendable, Equatable {
        /// Before SwiftData transforms the store (source schema).
        case willMigrate
        /// After SwiftData transforms the store (destination schema).
        case didMigrate
    }

    public let kind: Kind

    /// Position of the stage in the plan's `stages`, starting at 0.
    public let stageIndex: Int

    /// Number of stages in the plan, including lightweight ones that report
    /// nothing.
    public let stageCount: Int

    /// The stage's label, such as `"V2 → V3"`.
    public let stage: String

    /// The operation's description. `nil` for stage events.
    public let operation: String?

    /// `nil` for stage events.
    public let phase: Phase?

    /// Rows the current operation has processed so far in this phase.
    /// `0` for started events.
    public let rowsProcessed: Int

    /// Rows the operation expects to process in this phase, when known.
    public let rowsTotal: Int?

    package init(
        kind: Kind,
        stageIndex: Int,
        stageCount: Int,
        stage: String,
        operation: String?,
        phase: Phase?,
        rowsProcessed: Int,
        rowsTotal: Int?
    ) {
        self.kind = kind
        self.stageIndex = stageIndex
        self.stageCount = stageCount
        self.stage = stage
        self.operation = operation
        self.phase = phase
        self.rowsProcessed = rowsProcessed
        self.rowsTotal = rowsTotal
    }

    /// `rowsProcessed / rowsTotal`, from 0 to 1, or `nil` when the total is
    /// unknown or zero.
    public var fractionCompleted: Double? {
        guard let rowsTotal, rowsTotal > 0 else { return nil }
        return min(Double(rowsProcessed) / Double(rowsTotal), 1)
    }
}

/// Receives ``MigrationProgress`` events. Called synchronously, off the main
/// actor; see ``MigrationProgress``.
public typealias MigrationProgressHandler = @Sendable (MigrationProgress) -> Void

/// Builds events for one stage and hands them to the app's handler. Lives on
/// the stage's ``MigrationStash`` so operations can report without any change
/// to the ``MigrationOperation`` protocol.
package final class MigrationProgressSink: @unchecked Sendable {
    private let lock = NSLock()
    private let handler: MigrationProgressHandler
    private let stageIndex: Int
    private let stageCount: Int
    private let stage: String
    private var operation: String?
    private var phase: MigrationProgress.Phase?
    private var processed = 0
    private var total: Int?

    package init(
        stageIndex: Int,
        stageCount: Int,
        stage: String,
        handler: @escaping MigrationProgressHandler
    ) {
        self.stageIndex = stageIndex
        self.stageCount = stageCount
        self.stage = stage
        self.handler = handler
    }

    package func stageStarted() { send(.stageStarted, operation: nil, phase: nil, processed: 0, total: nil) }
    package func stageFinished() { send(.stageFinished, operation: nil, phase: nil, processed: 0, total: nil) }

    /// Run `body` between an operation's started and finished events.
    package func reporting(
        operation: String,
        phase: MigrationProgress.Phase,
        _ body: () throws -> Void
    ) rethrows {
        lock.lock()
        self.operation = operation
        self.phase = phase
        processed = 0
        total = nil
        lock.unlock()

        send(.operationStarted, operation: operation, phase: phase, processed: 0, total: nil)
        try body()

        lock.lock()
        let (finishedProcessed, finishedTotal) = (processed, total)
        self.operation = nil
        self.phase = nil
        lock.unlock()
        send(.operationFinished, operation: operation, phase: phase, processed: finishedProcessed, total: finishedTotal)
    }

    package func rows(processed: Int, total: Int?) {
        lock.lock()
        guard let operation, let phase else { lock.unlock(); return }
        self.processed = processed
        self.total = total
        lock.unlock()
        send(.rowsProcessed, operation: operation, phase: phase, processed: processed, total: total)
    }

    private func send(
        _ kind: MigrationProgress.Kind,
        operation: String?,
        phase: MigrationProgress.Phase?,
        processed: Int,
        total: Int?
    ) {
        // Called outside the lock so a handler can't deadlock the sink.
        handler(MigrationProgress(
            kind: kind,
            stageIndex: stageIndex,
            stageCount: stageCount,
            stage: stage,
            operation: operation,
            phase: phase,
            rowsProcessed: processed,
            rowsTotal: total
        ))
    }
}
