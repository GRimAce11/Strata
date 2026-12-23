<h1 align="center">Strata</h1>

<p align="center">
  <strong>Safe, testable, introspectable SwiftData migrations.</strong><br/>
  Declarative DSL, automatic backup &amp; rollback, fixture-based migration tests,<br/>
  and schema diffing — everything SwiftData's <code>SchemaMigrationPlan</code> doesn't give you.
</p>

<p align="center">
  <a href="https://github.com/GRimAce11/Strata/actions/workflows/ci.yml"><img src="https://github.com/GRimAce11/Strata/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <img src="https://img.shields.io/badge/Swift-6.0%2B-orange?logo=swift&logoColor=white" alt="Swift 6.0+">
  <img src="https://img.shields.io/badge/Platforms-iOS%2017%20%7C%20macOS%2014%20%7C%20watchOS%2010%20%7C%20tvOS%2017%20%7C%20visionOS%201-blue" alt="Platforms">
  <img src="https://img.shields.io/badge/License-MIT-green" alt="License: MIT">
  <a href="https://swiftpackageindex.com/GRimAce11/Strata"><img src="https://img.shields.io/badge/Swift%20Package%20Index-Strata-informational" alt="Swift Package Index"></a>
</p>

---

## What is Strata?

Strata is an open-source, MIT-licensed migration toolkit for SwiftData. It replaces the ceremony of hand-writing `willMigrate`/`didMigrate` closures with a declarative DSL, adds automatic store backup and rollback so a failing migration never corrupts user data, and ships a test harness that lets you fixture a v1 store, migrate it, and assert v2 invariants — all in a regular `XCTestCase`.

```swift
let plan = MigrationPlan(schemas: [SchemaV1.self, SchemaV2.self, SchemaV3.self]) {
    Stage(from: SchemaV1.self, to: SchemaV2.self)   // lightweight — SwiftData handles it

    Stage(from: SchemaV2.self, to: SchemaV3.self) {
        Rename(\PostV2.body, to: \PostV3.content,
               sourceKey: \PostV2.id, destinationKey: \PostV3.id)
        Backfill(\PostV3.slug) { post in slugify(post.title) + "-" + post.id.prefix(6) }
        Assert.unique(\PostV3.slug)
    }
}

let container = try await SafeModelContainer.make(
    for: Schema(versionedSchema: SchemaV3.self),
    plan: plan,
    storeURL: .applicationSupportDirectory.appending(path: "app.store"),
    safety: .backupAndRollback
)
```

## Why Strata?

| | Strata | Raw `SchemaMigrationPlan` |
|---|:-:|:-:|
| Declarative DSL | ✅ | ❌ |
| Rename without data loss | ✅ | ❌ (silent drop) |
| Automatic store backup | ✅ | ❌ |
| Rollback on failure | ✅ | ❌ |
| Recovery after a crash mid-migration | ✅ | ❌ |
| CloudKit-aware safety (no rollback after sync) | ✅ | ❌ |
| Post-condition assertions | ✅ | ❌ |
| Fixture-based migration tests | ✅ | ❌ |
| Snapshot diff assertions | ✅ | ❌ |
| Declared-schema diff | ✅ | ❌ |
| Structured error reporting | ✅ | ❌ |
| Swift 6 strict concurrency | ✅ | ✅ |
| Zero third-party dependencies (core) | ✅ | ✅ |

## Requirements

| Swift | iOS | macOS | Mac Catalyst | tvOS | watchOS | visionOS |
|:-:|:-:|:-:|:-:|:-:|:-:|:-:|
| 6.0+ | 17+ | 14+ | 17+ | 17+ | 10+ | 1.0+ |

## Installation

### Swift Package Manager

Add Strata to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/GRimAce11/Strata", from: "0.13.0"),
],
targets: [
    .target(name: "MyApp",      dependencies: ["StrataCore"]),
    .testTarget(name: "MyTests", dependencies: ["StrataCore", "StrataTesting"]),
]
```

Or in Xcode: **File → Add Package Dependencies…** and paste
`https://github.com/GRimAce11/Strata`.

**Products**

| Product | Link against | Use for |
|---|---|---|
| `StrataCore` | App target | Migration plans, `SafeModelContainer`, operations |
| `StrataTesting` | Test target only | `MigrationTestCase`, fixture helpers, snapshot assertions |
| `StrataInspect` | App / tool target | `SchemaDiff`, `MigrationReport`, CLI integration |

## Quick start — Posts app, v1 → v4

The package ships a complete reference migration (`Examples/PostsDemo`) that
covers every primitive. Here is the abbreviated walkthrough.

### 1. Declare your schema versions

```swift
// v1 — initial release
enum SchemaV1: VersionedSchema {
    static let versionIdentifier = Schema.Version(1, 0, 0)
    static let models: [any PersistentModel.Type] = [Post.self]

    @Model final class Post {
        @Attribute(.unique) var id: String
        var title: String
        var body: String          // will be renamed to `content` in v3
        var createdAt: Date
    }
}

// v2 — add optional authorName (lightweight, no custom code needed)
// v3 — rename body → content, introduce Author relationship
// v4 — add non-optional publishedAt: Date and slug: String
```

### 2. Write the migration plan

```swift
import StrataCore

enum PostsMigrationPlan {
    static let plan = MigrationPlan(schemas: [
        SchemaV1.self, SchemaV2.self, SchemaV3.self, SchemaV4.self,
    ]) {
        // Lightweight — SwiftData adds the optional column, nothing else needed.
        Stage(from: SchemaV1.self, to: SchemaV2.self)

        // Custom — preserve body value across the rename, attach authors.
        Stage(from: SchemaV2.self, to: SchemaV3.self) {
            Rename(\PostV2.body, to: \PostV3.content,
                   sourceKey: \PostV2.id, destinationKey: \PostV3.id)

            CustomOperation("Attach default Author to every post") { context in
                for post in try context.fetch(FetchDescriptor<PostV3>()) where post.author == nil {
                    let author = Author(id: UUID().uuidString, name: "Unknown")
                    context.insert(author)
                    post.author = author
                }
            }
        }

        // Custom — backfill new non-optional fields, assert uniqueness.
        Stage(from: SchemaV3.self, to: SchemaV4.self) {
            Backfill(\PostV4.publishedAt) { $0.createdAt }
            Backfill(\PostV4.slug)        { slugify($0.title) + "-" + $0.id.prefix(6) }
            Assert.unique(\PostV4.slug)
        }
    }
}
```

### 3. Replace your `ModelContainer` initialiser

```swift
// Before
let container = try ModelContainer(for: ..., migrationPlan: ...)

// After — automatic backup, rollback on failure, pre/post hooks
let container = try await SafeModelContainer.make(
    for: Schema(versionedSchema: SchemaV4.self),
    plan: PostsMigrationPlan.plan,
    storeURL: URL.applicationSupportDirectory.appending(path: "posts.store"),
    safety: .backupAndRollback   // .none / .backupOnly also available
)
```

On failure Strata throws
`MigrationError.migrationFailed(underlying:backupAvailableAt:)` and restores
the backup at the start of the next `make`, so the app starts again from a
known-good state. If the app is killed mid-migration, the next launch restores
the backup automatically (see [Crash recovery](#crash-recovery)).

## Operations

| Operation | Phase | Purpose |
|---|---|---|
| `Stage(from:to:)` | — | Lightweight migration; no body |
| `Rename(\From.x, to: \To.y, sourceKey:, destinationKey:)` | Capture + Body | Preserve a value across a property-name change |
| `Backfill(\.x) { ... }` | Body | Populate a new property from existing data |
| `Transform(from:to:capture:build:)` | Capture + Body | Rebuild entities of one type into another |
| `DeleteAll(M.self)` | Body | Remove every row of a model |
| `DeleteWhere(M.self, predicate: #Predicate { ... })` | Body | Remove rows matching a predicate, filtered in SQLite and deleted in batches |
| `DeleteWhere(M.self) { ... }` | Body | Remove rows matching a closure (evaluated in Swift; for conditions a predicate can't express) |
| `CustomOperation("...") { ... }` | Body | Escape hatch for arbitrary `ModelContext` work |
| `Assert.noNulls(\.x)` | Assertion | Post-condition: no nil values |
| `Assert.unique(\.x)` | Assertion | Post-condition: all values distinct |
| `Assert.count(of:satisfies:)` | Assertion | Post-condition: row count matches predicate |
| `Assert.custom("...") { ... }` | Assertion | Free-form boolean post-condition |

Operations execute in phase order — captures first, then body, then assertions —
regardless of the order you list them in the stage body. This means `Rename`
always captures before any `Backfill` runs, and assertions always see the fully
written state.

### `Rename` — safe renames without `originalName:`

SwiftData's default behavior for renamed properties is to silently drop the
source column and add a new empty one. `Rename` works around this:

1. **willMigrate** — fetches all source entities and stashes each value, keyed
   by a stable id you choose (`sourceKey`).
2. **didMigrate** — fetches all destination entities, looks each up by
   `destinationKey`, and writes the preserved value onto the new property.

```swift
Rename(\PostV2.body, to: \PostV3.content,
       sourceKey: \PostV2.id, destinationKey: \PostV3.id)
// "Renamed payload" in PostV2.body is now in PostV3.content — not lost.
```

The older `Rename(_:to:)` form, which matches rows by SwiftData's internal
identifiers, is deprecated: it loses data when the `@Model` class name changes
between versions.

### `Backfill` — fill new properties

```swift
// Non-optional Date — requires a default at the property level in the schema
// (see "Known limitations"), then Backfill overwrites it.
Backfill(\PostV4.publishedAt) { post in post.createdAt }

// Computed slug
Backfill(\PostV4.slug) { post in slugify(post.title) + "-" + post.id.prefix(6) }

// Only fill rows that don't already have a value
Backfill(\PostV4.tagline, overwrite: false) { _ in "Draft" }
```

### `Transform` — rebuild across types

Use when neither `Rename` nor `Backfill` is enough, e.g. denormalising one
entity into two, or inverting a relationship. Provide an explicit `Snapshot`
type to bridge the two migration phases:

```swift
struct PostSnapshot: Sendable {
    let title: String
    let authorName: String?
    let createdAt: Date
}

Transform(
    from: PostV2.self,
    to: PostV3.self,
    capture: { old in PostSnapshot(title: old.title, authorName: old.authorName, createdAt: old.date) },
    build: { context, snap in
        let author = Author(id: UUID().uuidString, name: snap.authorName ?? "Unknown")
        context.insert(author)
        let post = PostV3(title: snap.title, content: "", createdAt: snap.createdAt, author: author)
        context.insert(post)
    }
)
```

### `Assert` — post-condition checks

Assertions run after all body operations. If one throws, the migration fails and
(with `safety: .backupAndRollback`) the store is restored.

```swift
Assert.noNulls(\PostV4.slug)               // zero nil slugs
Assert.unique(\PostV4.slug)                // no duplicate slugs
Assert.count(of: PostV4.self) { $0 > 0 }  // at least one post survived
Assert.custom("authors linked") { ctx in
    try ctx.fetch(FetchDescriptor<PostV4>()).allSatisfy { $0.author != nil }
}
```

### Pre / post hooks

Run arbitrary code before migration begins or after it succeeds:

```swift
MigrationPlan(
    schemas: [...],
    preMigration:  { ctx in analytics.track("migration_started", version: ctx.sourceVersion) },
    postMigration: { ctx in analytics.track("migration_done",    version: ctx.destinationVersion) }
) { ... }
```

## Safety layer

![Flow chart of SafeModelContainer.make. Step 1 recovers an interrupted earlier migration; step 2 validates the plan. If the store is already at the destination version, make opens it directly with no backup. Otherwise it takes a backup, runs the preMigration hook and migrates. On success it keeps the backup, runs the postMigration hook and returns the container; on failure it throws migrationFailed and the next launch restores the backup. A migration killed twice in a row throws migrationRepeatedlyInterrupted.](docs/safety-lifecycle.svg)

What `SafeModelContainer.make` does, with the default
`safety: .backupAndRollback`:

1. **Recover** from an interrupted migration, if the previous launch left one
   (see below).
2. **Validate** the plan: every schema is listed, stages are adjacent, and no
   declared version is skipped.
   - **Fast path:** if the store already records the destination schema's
     `versionIdentifier` and its entity hashes match the schema's, there is
     nothing to migrate. Strata opens the
     container directly and stops here: no backup, no journal writes, no
     hooks. This is what happens on almost every launch.
3. **Back up** the store to `.strata-backups/backup-<timestamp>-<id>/` next to
   it (or to your `BackupPolicy.directory`), using SQLite's online backup API, along with any `.externalStorage` files. The store copy is a single consistent file,
   even if the store has an un-checkpointed `-wal`.
4. Run the `preMigration` hook. If it throws, the store is restored (on the
   next launch; see below).
5. **Migrate** through SwiftData. Operations run inside `willMigrate` /
   `didMigrate`, assertions last.
6. If SwiftData turned out to have nothing to do, **discard** the backup.
   Otherwise **prune** backups older than 7 days and compact the journal.
7. Run the `postMigration` hook. A failure here throws
   `MigrationError.postMigrationHookFailed` but does not roll back, because the
   migration itself succeeded.

If step 4 or 5 throws, Strata throws
`MigrationError.migrationFailed(underlying:backupAvailableAt:)` and **restores**
the backup at the start of the next `make`, so that launch starts from the
pre-migration store. The restore is deferred on purpose: replacing the store
files while SwiftData (or a hook) may still hold a connection to them is
unsafe, and at the start of the next launch no container exists. Until then,
open the store only through `SafeModelContainer.make`, and don't keep a
container alive from a `preMigration` hook.

| `safety:` | Backup | Rollback on error |
|---|:-:|:-:|
| `.backupAndRollback` (default) | ✅ | ✅ |
| `.backupOnly` | ✅ | ❌ (backup kept for manual recovery) |
| `.none` | ❌ | ❌ |

### Backup policy

By default backups live in `.strata-backups/` next to the store and are deleted
7 days after a successful migration. Pass a `BackupPolicy` to change that:

```swift
let container = try await SafeModelContainer.make(
    for: Schema(versionedSchema: SchemaV4.self),
    plan: MyMigrationPlan.plan,
    storeURL: storeURL,
    backupPolicy: BackupPolicy(
        retentionDays: 14,                 // default 7
        maxBackups: 2,                     // default: no limit
        directory: applicationSupportURL   // default: next to the store
    )
)
```

| Setting | Default | Meaning |
|---|---|---|
| `retentionDays` | `7` | After a successful migration, backups older than this are deleted. `0` deletes every backup, including the one just taken. |
| `maxBackups` | `nil` | After a successful migration, only this many of the newest backups are kept (at least 1). |
| `directory` | `nil` | Where backups go. Strata adds a subfolder named after the store file, so stores can share one folder. |

Retention runs only after a successful migration, so the backup of a failed
one is never pruned by that launch. Only folders named `backup-*` that hold
the store's own file are touched, so stores in one folder never prune each
other's backups. Crash recovery restores the backup path recorded in the journal, so
changing `directory` between launches never strands a backup. Make sure a
custom directory is somewhere your app can write to and that you want included
in (or excluded from) device backups.

### Crash recovery

A `catch` block can't help if the app is killed mid-migration by a crash,
jetsam or a dead battery. So Strata writes a small journal next to the store
(`<store>.strata-journal`, one JSON line per event): migration started,
backup created, migration completed or rolled back.

At the start of every `SafeModelContainer.make`, Strata reads the journal. If
a migration started and never finished, it restores **the backup taken for
that migration** (never an older or newer one), records the recovery, and
continues. Each interruption is recovered once. If there is no backup for it
(for example with `safety: .none`), Strata logs a fault and lets SwiftData open
the store as it is. After a restore, that backup is deleted (the store matches
it, and the next attempt takes its own), so retries don't pile up backups.

**A migration that is killed every time.** If the system kills the app during
the same migration twice in a row (the launch watchdog, jetsam, a force quit
during a long loading screen), Strata restores the store and then throws
`MigrationError.migrationRepeatedlyInterrupted` instead of trying a third
time. Your app keeps its old data and can show a message; Strata tries again
after an app update (a new version or build). Failures that throw an error are
not counted, only kills.

To keep the watchdog from killing a long migration, call `make` after the
first frame, for example from `.task` over a loading view, and never by
blocking `App.init`:

```swift
struct RootView: View {
    @State private var container: ModelContainer?

    var body: some View {
        if let container {
            ContentView().modelContainer(container)
        } else {
            ProgressView("Updating your data…")
                .task { container = try? await SafeModelContainer.make(/* … */) }
        }
    }
}
```

### Progress reporting

Pass a `progress:` handler to `make` to show a progress view while a long
migration runs. It receives a `MigrationProgress` event when each custom stage
and operation starts and finishes, and one per batch of rows from `Rename`,
`Transform`, `Backfill`, `DeleteAll` and `DeleteWhere` (custom operations call
`stash.reportProgress(rowsProcessed:rowsTotal:)`):

```swift
// MigrationProgress: kind, stageIndex/stageCount, stage, operation, phase,
// rowsProcessed, rowsTotal, fractionCompleted
let container = try await SafeModelContainer.make(
    for: schema, plan: plan, storeURL: storeURL,
    progress: { event in print(event.operation ?? event.stage, event.rowsProcessed) }
)
```

The handler runs synchronously on the thread SwiftData migrates on, **not the
main actor**, and the migration waits for it, so keep it quick. To drive SwiftUI
and keep events in order, forward them into an `AsyncStream` and read it on the
main actor:

```swift
@MainActor @Observable
final class MigrationModel {
    var fraction: Double?
    var message = "Updating your data…"
}

// In your App or root view:
func openStore(model: MigrationModel) async throws -> ModelContainer {
    let (events, continuation) = AsyncStream.makeStream(of: MigrationProgress.self)
    let reader = Task { @MainActor in
        for await event in events {
            model.fraction = event.fractionCompleted
            if let operation = event.operation { model.message = operation }
        }
    }
    defer { continuation.finish() }

    let container = try await SafeModelContainer.make(
        for: schema, plan: plan, storeURL: storeURL,
        progress: { continuation.yield($0) }
    )
    continuation.finish()
    await reader.value
    return container
}

// A view: ProgressView(model.message, value: model.fraction)
```

Only custom stages report: lightweight stages have no hooks, so a plan made
only of lightweight stages, or a store that is already current, produces no
events. Backup, validation and rollback have no row counts either. With no
`progress:` handler, nothing is counted or reported.

### Dry run

Test whether a migration will succeed against the current user's real store
without touching it:

```swift
let result = await SafeModelContainer.dryRun(
    for: Schema(versionedSchema: SchemaV4.self),
    plan: MyMigrationPlan.plan,
    storeURL: liveStoreURL
)
switch result {
case .success:         print("safe to migrate")
case .failure(let e): print("would fail: \(e)")
}
```

## Testing migrations

`StrataTesting` plugs into `XCTestCase` via a mix-in protocol — no subclass required:

```swift
import XCTest
import StrataCore
import StrataTesting

final class PostsMigrationTests: XCTestCase, MigrationTestCase {

    func test_rename_preserves_body_as_content() async throws {
        // 1. Build an isolated source store with real data
        let store = try fixture(schema: SchemaV2.self) { ctx in
            ctx.insert(PostV2(id: "p1", title: "Hello", body: "Rename me", createdAt: .now))
        }

        // 2. Run the migration
        let container = try await migrate(store: store, to: SchemaV3.self, plan: MyPlan.plan)

        // 3. Assert
        let posts = try ModelContext(container).fetch(FetchDescriptor<PostV3>())
        XCTAssertEqual(posts.first?.content, "Rename me")
    }

    func test_backfill_sets_publishedAt_from_createdAt() async throws {
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        let store = try fixture(schema: SchemaV3.self) { ctx in
            ctx.insert(PostV3(id: "p1", title: "T", content: "C", createdAt: created))
        }

        let container = try await migrate(store: store, to: SchemaV4.self, plan: MyPlan.plan)
        let post = try ModelContext(container).fetch(FetchDescriptor<PostV4>()).first!
        XCTAssertEqual(post.publishedAt, created)
    }

    func test_full_chain_V1_to_V4() async throws {
        let store = try fixture(schema: SchemaV1.self) { ctx in
            ctx.insert(PostV1(id: "p1", title: "Sample", body: "Body", createdAt: .now))
        }
        let container = try await migrate(store: store, through: SchemaV4.self, plan: MyPlan.plan)
        let posts = try ModelContext(container).fetch(FetchDescriptor<PostV4>())
        XCTAssertEqual(posts.count, 1)
        XCTAssertEqual(posts.first?.content, "Body")
        XCTAssertFalse(posts.first?.slug.isEmpty ?? true)
    }
}
```

### Snapshot assertions

On the first run the current store state is recorded to a JSON file; subsequent
runs compare against the recorded bytes:

```swift
try await assertMigrationSnapshot(
    fixture: v1Store,
    through: SchemaV4.self,
    plan: MyPlan.plan,
    matches: "v1_to_v4.json"      // written to __Snapshots__/ next to this file
)
```

The JSON is sorted and pretty-printed so diffs are reviewable in code review.

In a Swift Testing suite use `expectMigrationSnapshot`, which takes the same
arguments and reports through `Issue.record` instead of `XCTFail`:

```swift
@Test func v1ToV4KeepsPosts() async throws {
    try await expectMigrationSnapshot(
        fixture: v1Store,
        through: SchemaV4.self,
        plan: MyPlan.plan,
        matches: "v1_to_v4.json"
    )
}
```

### Frozen schema check

Editing a schema you have already released, often by changing a `@Model` class
that an old version still points at, leaves your users' stores matching no
version in the plan. `assertSchemaFrozen` catches that in a test:

```swift
func test_shippedSchemasAreFrozen() {
    assertSchemaFrozen(SchemaV1.self)
    assertSchemaFrozen(SchemaV2.self)
}
```

The first run writes `__Snapshots__/SchemaV1.schema.json` and fails; commit the
file. After that the test fails if the schema's version identifier, entity
hashes, attributes or relationships change, and says what changed. In Swift
Testing use `expectSchemaFrozen`.

### Observable view model assertions

`CapturableObservable` lets you snapshot an `@Observable` view model before and after a migration and assert on its state.

```swift
@Observable
final class PostListViewModel: CapturableObservable {
    struct Snapshot: Sendable {
        var postCount: Int
        var titles: [String]
    }

    var posts: [Post] = []

    func capture() -> Snapshot {
        Snapshot(postCount: posts.count, titles: posts.map(\.title))
    }
}

// In a migration test:
let before = viewModel.capture()
let migratedContainer = try await migrate(store: store, to: SchemaV4.self, plan: plan)
viewModel.reload(context: ModelContext(migratedContainer))
let after = viewModel.capture()
XCTAssertEqual(after.postCount, before.postCount)
```

For quick one-off checks without a `Snapshot` type, use the Mirror-based helper:

```swift
// Captures stored, non-relationship properties (including @Observable ones) as [String: String]
assertObservableState(of: viewModel, matches: [
    "postCount": "3",
    "isLoading": "false",
])
```

In Swift Testing, call `expectObservableState(of:matches:)` the same way; it
records an issue for each mismatch instead of calling `XCTFail`.

### Performance

```swift
func test_migrate_10k_posts_in_under_two_seconds() async throws {
    let store = try seed(schema: SchemaV3.self, count: 10_000) { i, ctx in
        PostV3(id: "p\(i)", title: "Post \(i)", content: "Body", createdAt: .now)
    }
    let (duration, _) = try await benchmarkMigration(store: store, to: SchemaV4.self, plan: MyPlan.plan)
    XCTAssertLessThan(duration, .seconds(2))
}
```

## Schema diffing

`StrataInspect` compares two `VersionedSchema` types structurally:

```swift
import StrataInspect

let diff = SchemaDiff.diff(from: SchemaV2.self, to: SchemaV3.self)
print(MigrationReport.render(diff))
```

```
Schema diff: SchemaV2 → SchemaV3
──────────────────────────────────────────────────
  + model Author
  + Post.content: String
  - Post.body
  + Post.author (relationship)
  - Post.authorName
```

Strata **never infers renames** — a property going from `body` to `content`
always shows as a removal plus an addition. Heuristic rename inference produces
destructive false positives; in Strata renames are always user-declared with
`Rename(_:to:sourceKey:destinationKey:)`.

### `strata` CLI

```bash
# Report tables and columns in an on-disk store
strata inspect MyApp.store

# Raw tables and columns of a store
strata drift MyApp.store

# Schema drift between a declared schema (exported to JSON) and a store
strata drift --schema schema-v4.json MyApp.store
strata drift --schema schema-v4.json --format json MyApp.store

# Structural diff between two store files
strata store-diff OldApp.store NewApp.store
```

#### `strata drift --schema`

The CLI can't load your `@Model` types, so describe the schema in a file. Export
it from Swift, for example in a test or a build step:

```swift
import StrataInspect

try SchemaSnapshot(SchemaV4.self).write(to: URL(filePath: "schema-v4.json"))
```

The file is sorted, pretty-printed JSON (entities, attributes, relationships), so
changes show up in a diff, and it carries a `formatVersion`; a file from a newer
Strata is refused. Then:

```bash
strata drift --schema schema-v4.json MyApp.store
```

| Exit status | Meaning |
|---|---|
| `0` | The store matches the schema. |
| `1` | Drift: a declared table or attribute column is missing, or the store has a table the schema doesn't declare. |
| `2` | The schema file or the store couldn't be read. |

`--format json` prints `store`, `schema`, `clean` and `drift` for scripts. The
check compares table names and attribute column names only: a column whose type
changed, or a relationship, is not reported. From Swift, use
`StoreIntrospector.detectDrift(snapshot:at:)` or `detectDrift(declared:at:)`.

## Architecture

```
StrataCore        — DSL types, operations, SafeModelContainer, backup/rollback, crash recovery
StrataTesting     — MigrationTestCase, fixture/migrate helpers, snapshot assertions
StrataInspect     — SchemaDiff, MigrationReport, StoreIntrospector (full SQLite backend)
StrataCLI         — strata binary; inspect / diff / drift / store-diff subcommands
```

Module boundaries are strict: `StrataCore` has no dependency on `StrataTesting`
or `StrataInspect` — they can be vended separately and you can use `StrataCore`
alone if you don't need test helpers or inspection tooling.

```
MigrationPlan
    └── Stage[]
          └── MigrationOperation[] (phase-ordered: captures → body → assertions)
                 ├── Rename     — stash in willMigrate, restore in didMigrate
                 ├── Backfill   — write in didMigrate
                 ├── Transform  — capture snapshot in willMigrate, build in didMigrate
                 ├── Delete*    — remove in didMigrate
                 ├── Custom     — user closure in willMigrate and/or didMigrate
                 └── Assert.*   — check in didMigrate after all body ops
```

The bridge to SwiftData's static `SchemaMigrationPlan` protocol lives in
`_StrataAppleBridge` — a global slot that holds the runtime stages for the
duration of a single `ModelContainer` initialisation. Concurrent migrations
queue through an actor (`MigrationRuntime`), so only one of them uses the slot
at a time.

## Known limitations

**Non-optional new columns need a default value at the property level.**
SwiftData validates the destination schema before `didMigrate` runs, so
`Backfill` has not yet had a chance to execute. Add a property-level default
(`var publishedAt: Date = .distantPast`) and let `Backfill` overwrite it with
the real per-row value. This is a SwiftData constraint — Strata cannot work
around it from outside the `@Model` declaration.

**`Transform` requires an explicit `Snapshot` type.** Source and destination
model types cannot coexist in a single `ModelContext`; a Sendable intermediate
value bridges the two phases.

**Rename inference is not provided.** Strata never guesses that `body →
content` is a rename. Declare it with `Rename(\PostV2.body, to: \PostV3.content,
sourceKey: \PostV2.id, destinationKey: \PostV3.id)`. The models need a stable
id that has the same value in both versions.

**CloudKit-synced stores** are supported with one constraint: Strata
automatically downgrades `safety: .backupAndRollback` to `safety: .backupOnly`
when `cloudKitDatabase` is non-nil. Rolling back a CloudKit store risks iCloud
sync conflicts because schema changes may already have been propagated to the
cloud before the local rollback runs. The local backup is still retained for
manual recovery if migration fails.

```swift
let container = try await SafeModelContainer.make(
    for: Schema(versionedSchema: SchemaV3.self),
    plan: MyPlan.plan,
    storeURL: storeURL,
    cloudKitDatabase: .private("iCloud.com.example.MyApp")
    // safety automatically capped at .backupOnly for CloudKit stores
)
```

**The fast-path check builds a small throwaway store each launch.** To compare
entity hashes, Strata creates an empty store from the destination schema in a
temporary folder and reads its hashes (a few milliseconds). If the hashes can't
be read on either side, the `versionIdentifier` alone decides. CloudKit stores
use the identifier only.

**`Rename` and `Transform` hold captured values in memory by default.**
Source values must survive from `willMigrate` to `didMigrate`, so both keep
everything they capture in memory until the stage ends: memory grows with the
number of rows. Fetching is batched, but the captured values are not. For large
stores, use the `Codable` overloads with `spillingAfter:`: past that many
entries the rest go to a temporary SQLite file (JSON-encoded) that is deleted
when the stage ends.

```swift
Rename(\PostV2.body, to: \PostV3.content,
       sourceKey: \PostV2.id, destinationKey: \PostV3.id,
       spillingAfter: 50_000)

Transform(from: PostV1.self, to: PostV2.self, spillingAfter: 50_000,
          capture: { /* a Codable snapshot */ },
          build: { context, snapshot in /* ... */ })
```

**Pruning runs only after a migration.** Backups are kept for 7 days by
default (see [Backup policy](#backup-policy) to change that), and the last
pre-migration backup stays until the next successful migration prunes it.

**`assertMigrationSnapshot` reads model metadata by reflection.**
`Schema.PropertyMetadata` has no public fields, so the property names and key
paths are read with `Mirror`. If a future SDK changes that, the helper reads
the values from the store's SQLite tables instead, and records the same
snapshot. The fallback supports `String`, integers, `Bool`, `Double`, `Float`,
`Date`, `UUID`, `URL` and `Data` attributes; for a model with any other
attribute type it throws a clear error instead of recording a guess.

**Two flavours of assertion.** `assertMigrationSnapshot` and
`assertObservableState` report through `XCTFail`; in Swift Testing use
`expectMigrationSnapshot` and `expectObservableState`, which report through
`Issue.record`. `fixture`, `migrate` and the other helpers work in both.

**`strata drift` needs an exported schema file.** The CLI can't load your
`@Model` types, so to compare a store with a declared schema, export it first
with `SchemaSnapshot(MySchema.self).write(to:)` and pass it with `--schema`. The
comparison covers table and attribute column names only, not column types or
relationships.

## Roadmap

### Open — PRs welcome

These are the next things Strata needs. Each has a GitHub issue with the
files involved and what "done" means. Comment on the issue before starting
so we can agree on the approach (see [CONTRIBUTING.md](CONTRIBUTING.md)).
Items marked **good first issue** are self-contained; see
[all good first issues](https://github.com/GRimAce11/Strata/issues?q=is%3Aissue+is%3Aopen+label%3A%22good+first+issue%22).

**Testing**
- [x] [#9](https://github.com/GRimAce11/Strata/issues/9) **More operation tests** — `Transform` and `DeleteAll` have no dedicated
      tests yet. *(good first issue)*

**Tooling and docs**
- [x] [#11](https://github.com/GRimAce11/Strata/issues/11) **CI on current GitHub Actions** — `actions/checkout` and
      `actions/cache` still run on the deprecated Node.js 20. *(good first issue)*
- [x] [#12](https://github.com/GRimAce11/Strata/issues/12) **A visual for the README** — a GIF of `strata inspect`, or a diagram of
      backup → migrate → rollback. *(good first issue)*
- [x] [#13](https://github.com/GRimAce11/Strata/issues/13) **DocC articles** — a getting-started guide and a "recovering from a
      failed migration" article in the documentation catalogs.

### Shipped

- [x] Declarative `MigrationPlan` / `Stage` DSL with result builders
- [x] `Rename` (explicit identity keys), `Backfill`, `Transform`,
      `DeleteAll` / `DeleteWhere`, `CustomOperation`
- [x] `Assert.{noNulls, unique, count, custom}` — post-condition checks
- [x] `SafeModelContainer.make` — backup, rollback, pre/post hooks
- [x] Crash recovery via a migration journal; actor-serialized migrations (0.4.0)
- [x] CloudKit-synced stores with automatic rollback disabled (0.4.0)
- [x] No backup on launches with nothing to migrate; bounded journal (0.5.0)
- [x] Deferred rollback; stop retrying a migration killed twice (0.6.0)
- [x] Journal records `migrationFailed` when nothing was restored (#2)
- [x] Model changes without a version bump take the backed-up path (#1)
- [x] Configurable backup retention and location via `BackupPolicy` (#3)
- [x] `DeleteWhere` with `#Predicate`, filtered in SQLite (#4)
- [x] `strata drift --schema` against an exported `SchemaSnapshot` JSON file (#10)
- [x] Progress reporting: `progress:` handler on `SafeModelContainer.make` (#6)
- [x] Bounded-memory `Rename` and `Transform` via `spillingAfter:` (#5)
- [x] Swift Testing variants `expectMigrationSnapshot` and `expectObservableState` (#7)
- [x] Snapshot assertions fall back to the store's SQLite tables if SwiftData's metadata can't be read (#8)
- [x] `assertSchemaFrozen` fails a test when a shipped schema is edited
- [x] `SafeModelContainer.dryRun` — simulate without touching the real store
- [x] `MigrationTestCase` — fixture, migrate, seed and benchmark helpers
- [x] `assertMigrationSnapshot` — recorded, byte-stable JSON snapshots
- [x] `CapturableObservable`, `captureProperties(of:)`, `assertObservableState`
- [x] `SchemaDiff`, `MigrationReport`, `StoreIntrospector` drift detection
- [x] `strata` CLI: `inspect`, `drift`, `store-diff`

## Examples

The `Examples/PostsDemo` target exercises every primitive across a four-version
chain. Run the tests to see it migrate a real store end-to-end:

```bash
swift test --filter MigrationChainTests
```

## Contributing

Issues, PRs, and discussions are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md).

## Support

If this project saves you time, you can support its upkeep.

[![Buy Me a Coffee](https://img.shields.io/badge/Buy%20Me%20a%20Coffee-support-FFDD00?style=flat-square&logo=buymeacoffee&logoColor=black)](https://buymeacoffee.com/chethannayak)

## License

[MIT](LICENSE) © Chethan Nayak
