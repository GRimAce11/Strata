# Getting Started

Declare your schema versions, describe how to get from one to the next, and open the store through Strata.

## Overview

Strata sits on top of SwiftData's `VersionedSchema`. You keep one `VersionedSchema` per released shape of your models, write a ``MigrationPlan`` that lists the steps between them, and replace your `ModelContainer` initializer with ``SafeModelContainer``.

### Add the package

```swift
dependencies: [
    .package(url: "https://github.com/GRimAce11/Strata", from: "0.13.0"),
],
targets: [
    .target(name: "MyApp", dependencies: ["StrataCore"]),
]
```

Add `StrataTesting` to your test target only.

### Declare your schema versions

Every version needs its own `versionIdentifier`. Strata, like SwiftData, uses it to tell which version a store is at, so change it whenever the models change.

```swift
enum SchemaV1: VersionedSchema {
    static let versionIdentifier = Schema.Version(1, 0, 0)
    static let models: [any PersistentModel.Type] = [Post.self]

    @Model final class Post {
        @Attribute(.unique) var id: String
        var title: String
        var body: String
        var createdAt: Date
    }
}
// SchemaV2 adds `var authorName: String?`, and so on.
```

### Write the plan

A plan lists the schemas in order, then one ``Stage`` per step. A stage with no body is a lightweight migration that SwiftData does by itself. A stage with operations runs them for you.

```swift
import StrataCore

enum PostsMigrationPlan {
    static let plan = MigrationPlan(schemas: [SchemaV1.self, SchemaV2.self, SchemaV3.self]) {
        // Lightweight: SwiftData adds the optional column.
        Stage(from: SchemaV1.self, to: SchemaV2.self)

        // Custom: keep the values of `body` under its new name `content`.
        Stage(from: SchemaV2.self, to: SchemaV3.self) {
            Rename(\PostV2.body, to: \PostV3.content,
                   sourceKey: \PostV2.id, destinationKey: \PostV3.id)
        }
    }
}
```

Other operations include `Backfill`, `Transform`, `DeleteAll`, `DeleteWhere`, `CustomOperation` and the post-condition checks in `Assert`. Non-optional new columns need a default value on the property itself, because SwiftData validates the destination schema before `didMigrate` runs.

### Open the store with Strata

```swift
let container = try await SafeModelContainer.make(
    for: Schema(versionedSchema: SchemaV3.self),
    plan: PostsMigrationPlan.plan,
    storeURL: URL.applicationSupportDirectory.appending(path: "posts.store")
)
```

On almost every launch the store is already at the newest version, and `make` just opens it: no backup, no journal, no hooks. When a migration is needed, it first recovers from any interrupted earlier run, takes a backup, then migrates.

`make` is `async` and a migration can take a while, so call it after your first frame. Blocking `App.init` risks the launch watchdog killing the app mid-migration:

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

In real code, handle the error instead of discarding it with `try?`. <doc:RecoveringFromAFailedMigration> lists what `make` can throw.

### Test your plan

In a test target, use `StrataTesting`'s `MigrationTestCase` to build a store at the old version, run your plan, and assert on the result, so a migration is verified before it reaches a user's data.
