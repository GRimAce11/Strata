import Foundation

/// An append-only, crash-safe record of migration lifecycle events for a
/// single store.
///
/// ## Format
///
/// JSON Lines (`.jsonl`): one JSON object per line, separated by `\n`.
/// Each line is a self-contained ``JournalEntry`` so partial writes (from a
/// crash) leave all previous entries intact and readable.
///
/// ```
/// {"ts":"2026-05-19T09:00:00Z","planID":"abc","event":"migrationStarted",...}
/// {"ts":"2026-05-19T09:00:01Z","planID":"abc","event":"backupCreated",...}
/// {"ts":"2026-05-19T09:00:05Z","planID":"abc","event":"migrationCompleted",...}
/// ```
///
/// ## File location
///
/// `<storeURL>.strata-journal` — a sibling file to the store. For a store at
/// `/AppSupport/app.store`, the journal is `/AppSupport/app.store.strata-journal`.
///
/// ## Recovery detection
///
/// On every launch ``MigrationRecoveryCoordinator`` calls ``findIncompletePlanID()``.
/// If a `migrationStarted` entry exists with no subsequent `migrationCompleted`,
/// `rollbackCompleted` or `migrationFailed` for the same `planID`, the previous
/// migration was interrupted (crash, jetsam, etc.) and recovery should run.
package struct MigrationJournal: Sendable {

    // MARK: - Entry types

    package struct Entry: Codable, Sendable {
        package let timestamp: String   // ISO 8601 UTC
        package let planID: String
        package let event: String       // discriminator
        package let detail: [String: String]  // event-specific key-value pairs
    }

    package enum Event: Sendable {
        case migrationStarted(planID: String, fromVersion: String, toVersion: String, storeFile: String, appVersion: String? = nil)
        case backupCreated(planID: String, backupPath: String)
        case migrationCompleted(planID: String, durationMs: Int64, migrationRan: Bool)
        case rollbackStarted(planID: String, reason: String)
        case rollbackCompleted(planID: String)
        /// The migration failed and nothing was restored (`.backupOnly`,
        /// `.none`, or no backup to restore). Closes the plan so the next
        /// launch does not treat the failure as a crash.
        case migrationFailed(planID: String, reason: String)
        case crashRecoveryApplied(priorPlanID: String, restoredFrom: String)
        /// An interrupted migration was found but its own backup was missing,
        /// so nothing was restored. Closes the plan so the next launch does
        /// not report it again.
        case crashRecoverySkipped(priorPlanID: String, reason: String)

        var planID: String {
            switch self {
            case .migrationStarted(let id, _, _, _, _),
                 .backupCreated(let id, _),
                 .migrationCompleted(let id, _, _),
                 .rollbackStarted(let id, _),
                 .rollbackCompleted(let id),
                 .migrationFailed(let id, _):
                return id
            case .crashRecoveryApplied(let id, _),
                 .crashRecoverySkipped(let id, _):
                return id
            }
        }

        var name: String {
            switch self {
            case .migrationStarted:       return "migrationStarted"
            case .backupCreated:          return "backupCreated"
            case .migrationCompleted:     return "migrationCompleted"
            case .rollbackStarted:        return "rollbackStarted"
            case .rollbackCompleted:      return "rollbackCompleted"
            case .migrationFailed:        return "migrationFailed"
            case .crashRecoveryApplied:   return "crashRecoveryApplied"
            case .crashRecoverySkipped:   return "crashRecoverySkipped"
            }
        }

        var detail: [String: String] {
            switch self {
            case .migrationStarted(_, let from, let to, let file, let appVersion):
                var detail = ["from": from, "to": to, "storeFile": file]
                if let appVersion { detail["appVersion"] = appVersion }
                return detail
            case .backupCreated(_, let path):
                return ["backupPath": path]
            case .migrationCompleted(_, let ms, let ran):
                return ["durationMs": "\(ms)", "migrationRan": ran ? "true" : "false"]
            case .rollbackStarted(_, let reason):
                return ["reason": reason]
            case .rollbackCompleted:
                return [:]
            case .migrationFailed(_, let reason):
                return ["reason": reason]
            case .crashRecoveryApplied(_, let path):
                return ["restoredFrom": path]
            case .crashRecoverySkipped(_, let reason):
                return ["reason": reason]
            }
        }
    }

    // MARK: - State

    package let url: URL

    // ISO8601DateFormatter is not Sendable — create a fresh instance per call.
    // The formatter is lightweight and format options never change.
    private static func makeISO8601() -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }

    // MARK: - Init

    package init(storeURL: URL) {
        self.url = storeURL.appendingPathExtension("strata-journal")
    }

    // MARK: - Write

    /// Append a single event as a JSON line.
    ///
    /// Uses `FileHandle` in append mode — O(1) regardless of journal size,
    /// and POSIX-safe for concurrent process access. Calls `synchronizeFile()`
    /// to flush the OS buffer so the entry survives an immediate crash.
    package func append(_ event: Event) {
        let entry = Entry(
            timestamp: Self.makeISO8601().string(from: Date()),
            planID: event.planID,
            event: event.name,
            detail: event.detail
        )
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(entry),
              let line = String(data: data, encoding: .utf8) else { return }
        let bytes = Data((line + "\n").utf8)

        if FileManager.default.fileExists(atPath: url.path) {
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            handle.write(bytes)
            handle.synchronizeFile()
        } else {
            // First write — create the file (not .atomic to avoid replacing a
            // partially written file from a concurrent write on another process)
            try? bytes.write(to: url)
        }
    }

    // MARK: - Read

    /// Load all journal entries in chronological order.
    /// Returns an empty array if the journal file does not exist.
    package func load() -> [Entry] {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        return content
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { try? decoder.decode(Entry.self, from: Data($0.utf8)) }
    }

    /// Find the `planID` of any migration that started but never completed.
    ///
    /// Returns `nil` if the journal is empty or every migration has a
    /// completion, rollback or crash-recovery record. A non-nil result means
    /// the prior launch crashed or was killed mid-migration. When several
    /// plans are open, the most recently started one is returned.
    package func findIncompletePlanID() -> String? {
        findIncompletePlanIDs().last
    }

    /// Every `planID` that started but never finished, oldest first.
    package func findIncompletePlanIDs() -> [String] {
        var startedOrder: [String] = []   // planIDs in start order
        var finished: Set<String> = []    // planIDs with a terminal record

        for entry in load() {
            switch entry.event {
            case "migrationStarted":
                startedOrder.append(entry.planID)
            case "migrationCompleted", "rollbackCompleted", "migrationFailed",
                 "crashRecoveryApplied", "crashRecoverySkipped":
                finished.insert(entry.planID)
            default:
                break
            }
        }

        return startedOrder.filter { !finished.contains($0) }
    }

    /// The running app's version and build, recorded with each migration so
    /// interrupted attempts can be counted per app build.
    package static var currentAppVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    /// How many attempts to migrate to `toVersion` were interrupted (the
    /// process died before they finished) while running `appVersion`.
    ///
    /// An attempt counts once recovery has closed it
    /// (`crashRecoveryApplied` / `crashRecoverySkipped`) and it never recorded
    /// a `rollbackStarted` or `migrationFailed`, which marks a migration that failed with an error
    /// rather than being killed. Attempts made by another app version are
    /// ignored, so shipping an update allows a fresh try. Entries written
    /// before the app version was recorded never count.
    ///
    /// ``compact(keepingDays:)`` runs only after a completed migration and
    /// drops only entries older than its threshold, so it cannot erase a
    /// recent attempt.
    package func interruptedAttempts(toVersion: String, appVersion: String) -> Int {
        struct Attempt {
            var toVersion: String?
            var appVersion: String?
            var failed = false
            var recovered = false
        }
        var attempts: [String: Attempt] = [:]
        for entry in load() {
            var attempt = attempts[entry.planID] ?? Attempt()
            switch entry.event {
            case "migrationStarted":
                attempt.toVersion = entry.detail["to"]
                attempt.appVersion = entry.detail["appVersion"]
            case "rollbackStarted", "migrationFailed":
                attempt.failed = true
            case "crashRecoveryApplied", "crashRecoverySkipped":
                attempt.recovered = true
            default:
                break
            }
            attempts[entry.planID] = attempt
        }
        return attempts.values.filter {
            $0.recovered && !$0.failed && $0.toVersion == toVersion && $0.appVersion == appVersion
        }.count
    }

    /// The backup directory recorded for `planID`, if any.
    ///
    /// Recovery must restore this backup and no other: an older backup
    /// belongs to an earlier migration and would discard everything written
    /// since then.
    package func backupPath(forPlanID planID: String) -> String? {
        load().last(where: { $0.planID == planID && $0.event == "backupCreated" })?
            .detail["backupPath"]
    }

    // MARK: - Maintenance

    /// Remove the journal file entirely — call after successful migration
    /// pruning once the audit window has passed.
    package func deleteIfExists() {
        try? FileManager.default.removeItem(at: url)
    }

    /// Compact the journal by discarding entries older than `days` days.
    /// Keeps at least the most recent complete migration record.
    package func compact(keepingDays days: Int = 90) {
        let entries = load()
        guard !entries.isEmpty else { return }

        let thresholdDate = Date().addingTimeInterval(-Double(days) * 86_400)
        let threshold = Self.makeISO8601().string(from: thresholdDate)

        let recent = entries.filter { $0.timestamp >= threshold }
        guard recent.count < entries.count else { return }  // nothing to trim

        let encoder = JSONEncoder()
        let lines = recent.compactMap { entry -> String? in
            guard let data = try? encoder.encode(entry),
                  let line = String(data: data, encoding: .utf8) else { return nil }
            return line
        }.joined(separator: "\n")

        try? (lines + "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}
