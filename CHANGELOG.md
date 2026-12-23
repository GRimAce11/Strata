# Changelog

All notable changes to Strata are documented here.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.13.1] — 2026-12-23

### Fixed

- **A restore lost `.externalStorage` data.** Backups copied only the
  `.store` file, while SwiftData keeps large values in files beside it, so a
  rollback after a migration that deleted rows brought the rows back without
  their data. Backups now include those files, restore puts back the missing
  ones, and `dryRun` runs against a copy that has them. Backups taken by
  0.13.0 or earlier do not contain them.

## [0.13.0] — 2026-12-23

### Added

- **`assertSchemaFrozen` / `expectSchemaFrozen`** in `StrataTesting` record a
  shipped `VersionedSchema` to a JSON file and fail the test when it is later
  edited. `StrataTesting` now depends on `StrataInspect`.

### Fixed

- **Pruning could delete another store's backup.** Stores in the same folder
  share `.strata-backups/`, and `prune()` looked only at folder names and
  dates. One store's successful migration could delete the other's backup,
  even one its next launch had to restore after a failed migration: at once
  with `maxBackups: 1` or `retentionDays: 0`, and after `retentionDays` (7 by
  default) otherwise. It now prunes only folders holding its own store file.
- **A restore that failed partway could leave no store at all.** Restore
  deleted the live store before copying the backup in, so a backup that was
  missing or couldn't be read lost the live store too. It now makes a copy of
  the backup beside the store before touching any live file. A restore
  interrupted after that is redone from the same backup at the next `make`,
  through the journal as before.
- **A recovery killed while deleting its backup lost the store at the next
  launch.** The backup folder was left empty with the plan still open, and
  the next `make` deleted the live store and restored nothing. Recovery now
  looks for the backup's store file, not just its folder, and closes a plan
  whose backup is gone without touching the store.

## [0.12.0] — 2026-12-21

### Added

- **`strata drift --schema <file.json> <store>`** compares a store with a schema
  exported from Swift, so the CLI no longer needs your `@Model` types. Export
  with the new `SchemaSnapshot(MySchema.self).write(to:)`: sorted JSON of
  entities, attributes and relationships, with a `formatVersion`. Exit status is
  `0` when the store matches, `1` on drift and `2` when the file or store can't
  be read; `--format json` prints `store`, `schema`, `clean` and `drift`. New
  `StoreIntrospector.detectDrift(snapshot:at:)` and `driftReport(snapshot:at:)`.
  The check still compares table and attribute column names only.

### Changed

- `strata drift` without `--schema` is unchanged, except its closing note now
  explains the export.
- `StoreIntrospector.detectDrift(declared:at:)` now reports column drift in
  table-name order (it was unordered). The reasons themselves are the same.

## [0.11.0] — 2026-12-21

### Added

- **Progress reporting.** `SafeModelContainer.make` takes an optional
  `progress:` handler that receives `MigrationProgress` events: stage and
  operation start/finish, and one `rowsProcessed` event per batch from
  `Rename`, `Transform`, `Backfill`, `DeleteAll` and `DeleteWhere`, with the row
  total when it is known. Custom operations report with
  `MigrationStash.reportProgress(rowsProcessed:rowsTotal:)`. The handler is
  called on SwiftData's migration thread, not the main actor. Lightweight stages
  report nothing, and with no handler nothing is counted. No existing signature
  changed: `progress:` is a new trailing parameter that defaults to `nil`.

## [0.10.0] — 2026-12-21

### Added

- **Bounded-memory `Rename` and `Transform`.** New `Codable` overloads take
  `spillingAfter:`: once that many values are captured, the rest are written to a
  temporary SQLite file (JSON-encoded) and read back in `didMigrate`. The file is
  deleted when the stage ends. The existing initializers are unchanged and still
  keep everything in memory. With spilling, `Transform` also saves the context
  every `batchSize` snapshots while building.

## [0.9.0] — 2026-12-21

### Added

- **Swift Testing variants** of the assertions: `expectMigrationSnapshot(fixture:through:plan:matches:directory:filePath:sourceLocation:)`
  and `expectObservableState(of:matches:sourceLocation:)`. They report through
  `Issue.record` and share their comparison code with the XCTest versions.
- **`assertMigrationSnapshot` falls back to the store's SQLite tables** when
  SwiftData's `schemaMetadata` can't be read by reflection (for example after
  an SDK change), instead of failing. The fallback records the same JSON as the
  reflection path. It supports `String`, the integer types, `Bool`, `Double`,
  `Float`, `Date`, `UUID`, `URL` and `Data` attributes (each optionally), and
  reports any other attribute type instead of guessing.

## [0.8.0] — 2026-12-21

### Added

- **`DeleteWhere(_:predicate:)`** takes a `#Predicate`. SQLite does the
  filtering and rows are deleted and saved in batches, so memory stays bounded.
  The closure form is unchanged.
- **DocC articles** for StrataCore, "Getting Started" and "Recovering from a
  Failed Migration", shown on the Swift Package Index.
- **A flow chart of the safety lifecycle** in the README (`docs/safety-lifecycle.svg`).

### Fixed

- The README said a failed migration restores the store immediately; the
  restore happens at the start of the next `make` (changed in 0.6.0).

## [0.7.0] — 2026-12-21

### Added

- **`BackupPolicy`**: `SafeModelContainer.make(... backupPolicy:)` sets how long
  backups are kept (`retentionDays`, default 7), how many (`maxBackups`,
  default no limit) and where they go (`directory`, default `.strata-backups/`
  next to the store). Defaults match the previous behaviour. Only folders named
  `backup-*` are pruned. `BackupManager.pruneOlderThan(daysToKeep:)` is
  replaced by `prune()` (internal API).

## [0.6.1] — 2026-12-21

### Fixed

- **A model changed without a new `versionIdentifier` skipped the backup.**
  The fast path now also compares the store's `NSStoreModelVersionHashes` with
  the destination schema's (read from a throwaway empty store), and a changed
  hash keeps the backup after a successful open. If hashes can't be read, the
  identifier alone decides, as before. CloudKit stores use the identifier only.
- **The journal misreported failures that restored nothing.** With
  `.backupOnly`, `.none`, or no backup, a failed migration was recorded as
  `rollbackStarted` / `rollbackCompleted`. It is now a single `migrationFailed`
  entry, which closes the plan and is not counted as an interrupted attempt.

### Changed

- The journal has a new `migrationFailed` event. If you downgrade to 0.6.0 or
  earlier after a migration failed under 0.6.1, the older version doesn't know
  the event and treats that plan as interrupted, restoring its backup once.

## [0.6.0] — 2026-12-21

### Added

- `MigrationError.migrationRepeatedlyInterrupted(attempts:)`, thrown when a
  migration was killed twice in a row on the same app version. Add a case for
  it wherever you switch over `MigrationError`.

### Fixed

- **A migration killed on every launch was retried forever.** After two
  interrupted attempts at the same migration on the same app version, `make`
  now restores the store and throws
  `MigrationError.migrationRepeatedlyInterrupted` without migrating. A new app
  version or build allows another try. The journal records the app version
  with each migration start.
- **Recovery no longer leaves a backup per interrupted attempt.** The backup
  that was just restored is deleted.
- **A failed migration no longer restores the store in the same launch**,
  where SwiftData (or a hook) may still hold a connection to the files. The
  restore now happens at the start of the next `make`, before any container
  exists. `migrationFailed` still reports the backup location.

### Changed

- CI uses `actions/checkout@v7` and `actions/cache@v6` (Node 24), thanks to
  @NginxL (#16).

## [0.5.0] — 2026-12-03

### Fixed

- **The pre-migration backup was deleted after a successful migration.**
  Strata compared `Z_METADATA.Z_VERSION` before and after to decide whether
  a migration ran, but that is Core Data's store-format version and does not
  change on a migration, so the backup was treated as unneeded and removed.
  It now compares the model version identifiers SwiftData records in the
  store, and keeps the backup when it can't tell.
- **Backups could fail with `SQLITE_CANTOPEN`** on a WAL store whose `-shm`
  file was missing: the store was opened read-only, which cannot create it.
  Strata now opens it read-write (it still only reads), falling back to
  read-only, and backup errors report both connections' messages.

### Changed

- **No backup on launches with nothing to migrate.** `SafeModelContainer.make`
  used to copy the whole store, write two journal entries (each forced to
  disk) and run the hooks on every launch, then delete the copy when no
  migration was needed. When the store already records the destination
  schema's `versionIdentifier`, it now opens the container directly: no
  backup, no journal writes, no `preMigration`/`postMigration` hooks. Any
  doubt takes the full, backed-up path as before.
- **The migration journal is compacted** after each completed migration
  (entries older than 90 days are dropped), so it no longer grows forever.

### Added

- `SafetyIntegrationTests`: rollback after a failed migration, recovery after
  an interrupted one, and the fast path, all against real SwiftData stores.

## [0.4.1] — 2026-12-03

### Fixed

- **`assertMigrationSnapshot` recorded rows without field values.** It read
  `@Model` objects with `Mirror`, but the macro keeps values in the model's
  backing data, so every row's `fields` was empty and snapshots could not
  catch a migration that changed data. Values are now read through each
  model's `schemaMetadata` key paths. **Existing snapshot files must be
  re-recorded**: delete them and run the tests twice.

## [0.4.0] — 2026-12-03

### Fixed

- **Crash recovery restored the backup again on every launch.** A
  `crashRecoveryApplied` entry did not close the interrupted plan, so each
  later launch rolled the store back and discarded newer data. Recovery now
  runs once per interruption.
- **Crash recovery could restore an unrelated backup.** It used the newest
  backup on disk; it now restores only the backup the journal recorded for
  the interrupted plan, and closes the plan (`crashRecoverySkipped`) when
  there is none.
- **A throwing `preMigration` hook looked like a crash** on the next launch.
  It now rolls back (when the safety level allows) and closes the plan; the
  hook's error is still rethrown unchanged.
- **Rollback failed for store URLs without an extension**: the `-wal`/`-shm`
  paths and the store file itself were computed with an added `.store`.
- **Two backups in the same second collided**; backup directory names now
  carry a short unique suffix.
- **Intermittent `SQLITE_BUSY` ("database is locked")** when reading,
  backing up or inspecting a store that SwiftData was still closing. All
  Strata SQLite connections now wait up to 2 seconds for the lock.
- **`DeleteWhere` skipped matching rows** when matches spanned more than
  one batch: deleting during an offset scan moved later rows into pages that
  had already been read. Matches are now collected first, then deleted.
- **`captureProperties(of:)` / `assertObservableState` captured nothing for
  `@Observable` objects**, because the macro stores each property as
  `_name`. Backing storage is now reported under the property's own name;
  `_$`-prefixed macro bookkeeping is still excluded.
- **Error messages and operation descriptions showed `<unknown>`** instead of
  the property name (for example `Assert.unique failed … for Post.<unknown>`).
  Names now come from the key path's description on Swift 6 runtimes.
- **`strata --version` reported 0.1.0**; it now reports the release version.

### Deprecated

- `Rename(_:to:)` without `sourceKey:destinationKey:`. It matches rows by
  SwiftData's internal identifiers and loses data when the `@Model` class
  name changes between versions. Use
  `Rename(_:to:sourceKey:destinationKey:)` with a stable id.

### Added

- **Crash recovery** — `SafeModelContainer.make` writes a migration journal
  (`<store>.strata-journal`, JSON Lines) next to the store. If a migration is
  cut short by a crash, jetsam or power loss, the next launch detects the
  unfinished migration and restores the backup taken for it before doing
  anything else.
- **Actor-serialized migrations** — concurrent `SafeModelContainer.make` calls
  for different stores now queue through an actor instead of racing on the
  shared SwiftData bridge.
- **CloudKit-synced store support** — `SafeModelContainer.make` now accepts a
  `cloudKitDatabase: ModelConfiguration.CloudKitDatabase?` parameter. Pass
  `.private("iCloud.com.example.MyApp")` or `.automatic` for CloudKit stores.
  Safety is automatically capped at `.backupOnly` when CloudKit is enabled;
  rolling back a CloudKit store risks iCloud sync conflicts because schema
  changes may already have been propagated before rollback runs. The local
  backup is still retained for manual recovery.
- **`CapturableObservable` protocol** in `StrataTesting` — adopt this on any
  `@Observable` view model to produce a `Sendable` snapshot of its current
  state, enabling before/after assertions across migration boundaries.
- **`captureProperties(of:)`** — Mirror-based helper in `StrataTesting` that
  captures all non-underscore, non-relationship properties of any object as
  `[String: String]`. Useful for quick one-off checks without declaring a
  full `Snapshot` type.
- **`assertObservableState(of:matches:)`** — XCTest assertion that compares
  selected properties of an observable object against an expected dictionary,
  built on `captureProperties(of:)`.

## [0.3.0] — 2026-05-19

### Added

- **`CustomOperation` phase control** — both `init` overloads now accept
  `phase: MigrationPhase = .body`. Pass `.captures` to run before `Rename`
  stashes values, or `.assertions` to run as a post-condition check.
- **`HookContext.sourceVersion` from real store metadata** — reads
  `NSStoreModelVersionIdentifiers` from `Z_METADATA.Z_PLIST` so hook
  callbacks receive the store's actual current schema version (e.g.
  `"1.0.0"`) instead of always showing the plan's first-stage type name.
- **`SQLiteStoreBackup.readModelVersionIdentifiers(at:)`** — package-internal
  helper that parses the binary plist in `Z_METADATA.Z_PLIST` via
  `PropertyListSerialization` to extract the stored schema version identifiers.

### Fixed

- **`_StrataAppleBridge` data race** — `currentSchemas()` and
  `currentStages()` previously read `slot` without holding the lock.
  Switched from `NSLock` to `NSRecursiveLock` (required because SwiftData
  calls these properties synchronously from within the `ModelContainer` init
  that runs while the lock is already held on the same thread — a plain
  `NSLock` would deadlock).
- **Schema chain gap detection** — `MigrationPlan.validate()` now rejects
  plans where the stage chain skips a declared schema (e.g.
  `Stage(from: V1, to: V3)` when `schemas` declares `[V1, V2, V3]`).
  Previously this passed validation and V2 was silently never migrated.
- **Duplicate `ModelConfiguration` footgun** — `SafeModelContainer.make`
  now filters out any caller-supplied configuration whose URL matches
  `storeURL` before passing the list to `ModelContainer`. Passing two
  configurations for the same store caused undefined SwiftData behaviour;
  the duplicate is now discarded with a `.warning` log.
- **`SnapshotAssertion` OS-stability** — snapshot serialization now uses
  `ISO8601DateFormatter` (UTC) for `Date`, `.uuidString` for `UUID`, and
  `.absoluteString` for `URL`. Relationship properties (class-type Mirror
  children) are omitted rather than serialized as unstable object
  descriptions containing memory addresses. Row sort keys use the stable
  `entityName/Z_PK` extraction rather than `PersistentIdentifier`'s
  OS-version-dependent description.
- **Backup pruning now logged** — `BackupManager.pruneOlderThan` emits a
  `.notice` log entry (name + age in days) for each backup directory
  removed. Previously silent.
- **Orphaned `.strata-backups` parent cleaned up** — when a backup fails
  and the timestamped subdirectory is removed, `makeBackup` now also removes
  the `.strata-backups` parent if it is left empty. Prevents a stray
  directory being left after a first-launch backup failure.
- **`Rename.persistentKey` comment corrected** — the comment incorrectly
  stated that `id.id` accesses an "inner NSManagedObjectID wrapper".
  `PersistentIdentifier` conforms to `Identifiable` with `ID = Self`, so
  `id.id == id`. The comment now accurately documents why
  `String(describing: id)` is stable across migrations (it contains the Core
  Data URI with the unqualified class name and Z_PK), and why
  `JSONEncoder().encode(id)` is not (confirmed to embed schema-version
  metadata that changes across the boundary).

### Changed

- `MigrationPlan.validate()` is stricter: a stage chain that skips a
  declared intermediate schema now returns a validation error.
- `SafeModelContainer.make` silently removes duplicate configurations rather
  than forwarding them to SwiftData. A `.warning` log is emitted when a
  duplicate is detected.

## [0.2.0] — 2026-05-19

### Added

- **`StoreIntrospector` SQLite backend** — `actualSchema(at:)` now reads
  tables, columns, and indexes directly from the SQLite file using
  `sqlite3_backup_*`. `detectDrift(declared:at:)` compares the on-disk
  schema against a declared `VersionedSchema` and returns drift reasons.
  Both `strata inspect` and `strata drift` CLI commands are now fully
  functional.
- **`strata store-diff <storeA> <storeB>`** — new CLI subcommand that
  shows structural differences (added/removed/changed tables and columns)
  between two on-disk store files.
- **`Rename(_:to:sourceKey:destinationKey:)`** — explicit row-identity
  overload. Supply a user-defined keypath (e.g. `id: String` or
  `id: UUID`) for deterministic cross-migration row matching that does not
  depend on any internal `PersistentIdentifier` representation.
- **`MigrationError.renameDataLoss`** — thrown when a `Rename` captures
  values in `willMigrate` but restores zero of them in `didMigrate`.
  Previously this silently dropped data.
- **`MigrationError.postMigrationHookFailed`** — distinct error case for
  when the `postMigration` hook throws after a successful migration.
  Callers can now distinguish hook failures from migration failures.
- **`batchSize` parameter** on `Rename`, `Transform`, `Backfill`,
  `DeleteAll`, `DeleteWhere`, `Assert.noNulls`, and `Assert.unique`
  (default: 500). All operations now paginate large entity sets rather
  than loading them in one shot.
- **`sortBy` parameter on `Backfill`** — optional `[SortDescriptor<Model>]`
  for deterministic batch-pagination order on stores with non-trivial
  insert patterns.

### Fixed

- **First-launch crash** — `SafeModelContainer.make` with
  `safety: .backupAndRollback` previously called `sqlite3_open_v2` on a
  non-existent file and threw `MigrationError.backupFailed` on every new
  app install. The backup is now skipped when the store doesn't exist yet.
- **Backup on every launch** — a backup was made on every cold launch even
  when no migration was needed. Strata now reads `Z_METADATA.Z_VERSION`
  before and after `ModelContainer` init; if the version is unchanged the
  tentative backup is discarded.
- **`postMigration` hook rolling back successful migration** — if the hook
  threw (e.g. an analytics call), `catch` restored the pre-migration backup
  over an already-migrated store. The hook is now invoked outside the
  rollback-guarded scope.
- **`dryRun` temp-directory leak** — the copied store was never cleaned up
  when the dry run failed. Fixed with `defer { removeItem(tmpDir) }`.
- **Backup WAL inconsistency** — `BackupManager` and `dryRun` previously
  used `FileManager.copyItem` which could copy an inconsistent WAL state.
  Both now use `sqlite3_backup_*` (via `SQLiteStoreBackup`) which reads
  only committed transactions.
- **Backup pruning used modification date** — APFS can update the
  modification date of backup directories when any file inside changes.
  Pruning now uses `creationDateKey` which is set once and never changes.
- **`Rename.didMigrate` unbatched** — destination entities were fetched
  in one call regardless of store size. Now uses the same
  `fetchLimit`/`fetchOffset` loop as `willMigrate`.
- **`Assert.noNulls` / `Assert.unique` unbatched** — both assertions now
  paginate the entity scan. `noNulls` counts nil values incrementally;
  `unique` builds the seen-Set across batches.
- **`DeleteAll` unbatched** — now uses a no-offset batch loop: fetch →
  delete → save → repeat until empty.
- **Partial `Rename` restoration silent** — when some rows matched the
  identity key and others didn't, the unmatched values were silently
  dropped. A `.warning`-level OSLog message is now emitted for
  `restored < captured.count`.
- **`_StrataAppleBridge` stash key collision** — stash keys were derived
  via `_kvcKeyPathString` (Swift SPI) and could produce `"<unknown>"` for
  properties whose KeyPath has no ObjC representation, causing multiple
  operations to collide in the stash. Keys are now UUID-based.
- **`PostsDemo` incorrectly exposed as a public SPM product** — external
  consumers could accidentally depend on the internal example module. It
  is now a target-only dependency used exclusively by the test suite.

### Changed

- `BackupManager.makeBackup()` returns `URL?` instead of `URL`; returns
  `nil` (no backup) when the store file doesn't exist yet.
- `Rename` stash key changed from a `_kvcKeyPathString`-derived string to
  a per-instance UUID. This is an internal implementation detail with no
  API impact.
- `StoreIntrospector.Unimplemented` is preserved for source compatibility
  but is no longer thrown by any implemented method.

## [0.1.0] — 2026-05-18

Initial release. v0.1 ships Milestones 1 and 2 in full and a scaffolded
Milestone 3 (declared-schema diff is functional; on-disk SQLite
introspection has a stable protocol seam but is not yet implemented).

### Added

#### `StrataCore` — declarative migration DSL and safety layer

- `MigrationPlan` and `Stage` result-builder DSL for composing migrations.
- Operations:
  - `Rename` — preserves a property's value across a name change, using a
    PersistentIdentifier-derived stable stash key that survives the
    migration boundary.
  - `Backfill` — populates a destination property from existing data.
    Overwrites by default; opt out with `overwrite: false`.
  - `Transform` — rebuilds entities of one type into another via an
    explicit `Snapshot` bridge.
  - `DeleteAll` / `DeleteWhere` — removes rows.
  - `CustomOperation` — escape hatch for arbitrary logic.
  - `Assert.{noNulls, unique, count, custom}` — post-condition checks.
- `SafeModelContainer.make` — drop-in wrapper for `ModelContainer` that:
  - Validates the plan structurally before touching the store.
  - Copies the store and its `-wal` / `-shm` companions to a sibling
    `.strata-backups/` directory.
  - Runs configurable pre-migration and post-migration hooks.
  - Rolls back to the backup on failure with
    `safety: .backupAndRollback` (the default).
  - Prunes backups older than seven days on success.
- `SafeModelContainer.dryRun` — runs a migration against a throwaway
  copy of the store and reports the outcome without touching the
  original.
- Structured `MigrationError` with rendered descriptions for each
  failure mode.

#### `StrataTesting` — migration testing infrastructure

- `MigrationTestCase` mix-in protocol providing:
  - `fixture(schema:populate:)` — creates an isolated, populated store.
  - `migrate(store:to:plan:)` and `migrate(store:through:plan:)` —
    run migrations against fixtures.
  - `benchmarkMigration` and `seed` for performance suites.
- `assertMigrationSnapshot(fixture:through:plan:matches:)` — auto-records
  on first run, then compares deterministic JSON output on subsequent
  runs.

#### `StrataInspect` — schema diffing and on-disk introspection

- `SchemaDiff.diff(from:to:)` — structural diff between two
  `VersionedSchema` types covering models, attributes (type, nullability,
  uniqueness), and relationships. Strata never infers renames.
- `MigrationReport.render(_:)` — human-readable text rendering for diffs
  and plans.
- `StoreIntrospector` — protocol seam for on-disk SQLite introspection.
  Throws `Unimplemented` today; full backend deferred to Milestone 3.

#### `strata` CLI

- Subcommands: `inspect`, `diff`, `drift`.
- `inspect` and `drift` surface clear "scaffolded for M3" messages
  until `StoreIntrospector` lands its SQLite backend.

#### Demo & Tests

- `PostsDemo` — four schema versions and a migration plan covering
  every primitive, used as the reference for the test suite.
- Thirteen integration tests across `StrataCore`, `StrataTesting`,
  and `StrataInspect`, all hitting real SwiftData stores on disk.

#### CI

- GitHub Actions workflow with build-and-test, CLI smoke, and lint
  jobs on `macos-15`.

### Known limitations

- Non-optional new columns require a default at the property level
  because SwiftData's lightweight migration validates the destination
  schema before `didMigrate` runs.
- `Transform` requires an explicit `Snapshot` type — source and
  destination model types cannot coexist in a single `ModelContext`.
- Rename inference is intentionally not provided.
- CloudKit-synced stores are not yet supported.
- `StoreIntrospector`'s SQLite backend is not yet implemented.

[Unreleased]: https://github.com/GRimAce11/Strata/compare/0.13.1...HEAD
[0.13.1]: https://github.com/GRimAce11/Strata/compare/0.13.0...0.13.1
[0.13.0]: https://github.com/GRimAce11/Strata/compare/0.12.0...0.13.0
[0.12.0]: https://github.com/GRimAce11/Strata/compare/0.11.0...0.12.0
[0.11.0]: https://github.com/GRimAce11/Strata/compare/0.10.0...0.11.0
[0.10.0]: https://github.com/GRimAce11/Strata/compare/0.9.0...0.10.0
[0.9.0]: https://github.com/GRimAce11/Strata/compare/0.8.0...0.9.0
[0.8.0]: https://github.com/GRimAce11/Strata/compare/0.7.0...0.8.0
[0.7.0]: https://github.com/GRimAce11/Strata/compare/0.6.1...0.7.0
[0.6.1]: https://github.com/GRimAce11/Strata/compare/0.6.0...0.6.1
[0.6.0]: https://github.com/GRimAce11/Strata/compare/0.5.0...0.6.0
[0.5.0]: https://github.com/GRimAce11/Strata/compare/0.4.1...0.5.0
[0.4.1]: https://github.com/GRimAce11/Strata/compare/0.4.0...0.4.1
[0.4.0]: https://github.com/GRimAce11/Strata/compare/0.3.0...0.4.0
[0.3.0]: https://github.com/GRimAce11/Strata/compare/0.2.0...0.3.0
[0.2.0]: https://github.com/GRimAce11/Strata/compare/0.1.0...0.2.0
[0.1.0]: https://github.com/GRimAce11/Strata/releases/tag/0.1.0
