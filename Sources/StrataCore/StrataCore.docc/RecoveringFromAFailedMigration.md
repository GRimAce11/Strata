# Recovering from a Failed Migration

What ``SafeModelContainer`` throws, where the backups are, and how Strata gets a store back to a known-good state.

## Overview

When a migration is needed, ``SafeModelContainer/make(for:plan:storeURL:safety:backupPolicy:cloudKitDatabase:configurations:)`` copies the store to a backup first. With the default `safety: .backupAndRollback`, a failure leaves the store restorable and the app able to start again from the version it had before.

### What `make` throws

All errors are ``MigrationError`` values.

| Error | Meaning | Store state |
|---|---|---|
| `migrationFailed(underlying:backupAvailableAt:)` | SwiftData or one of your operations failed. | Restored from the backup by the **next** `make` call (see below). |
| Your own error | Your `preMigration` hook threw; Strata rethrows its error unchanged. | Restored by the next `make`, like a failed migration. |
| `migrationRepeatedlyInterrupted(attempts:)` | The app was killed during the same migration twice in a row on this app version. | Restored and left at the old version. No third attempt until you ship an update. |
| `validationFailed(reasons:)` | The plan is inconsistent (a schema is missing, stages are not adjacent). | Untouched. |
| `backupFailed(underlying:path:)` | The backup could not be taken, so nothing was migrated. | Untouched. |
| `rollbackFailed(underlying:attemptedRestoreFrom:)` | A restore failed. | As it was, if the backup couldn't be read. Otherwise unknown. Use the backup path in the error. |
| `postMigrationHookFailed(underlying:backupAvailableAt:)` | The migration succeeded; only your `postMigration` hook threw. | Migrated and consistent. |

### Where the backups are

By default a backup is a folder named `backup-<timestamp>-<id>` inside `.strata-backups/` next to the store. It holds a single, consistent copy of the store, made with SQLite's online backup API. A ``BackupPolicy`` changes the location and how long backups are kept (7 days by default, pruned after a successful migration).

### Why the restore waits for the next launch

When a migration fails, SwiftData, or a hook of yours, may still hold a connection to the store files. Replacing them underneath it is unsafe. So Strata leaves a record of the failure in its journal and restores at the start of the next `make`, before any container exists. Until then, open the store only through `make`, and don't keep a container alive from a `preMigration` hook.

If you pass `safety: .backupOnly`, or there was no backup to take, nothing is restored; the backup, if any, is kept for you to use.

### If the app is killed mid-migration

A `catch` block can't help when the system kills the app. Strata writes a small journal next to the store (`<store>.strata-journal`). If a migration started and never finished, the next `make` restores the backup taken for exactly that migration, records it, and carries on.

If the same migration is killed twice in a row on the same app version, `make` restores the store and throws `migrationRepeatedlyInterrupted` instead of trying a third time. Show the user a message and keep the old data usable; Strata tries again once your app version or build changes.

### CloudKit stores

A store synced with CloudKit may already have pushed the new schema to iCloud before a failure, so rolling it back could cause sync conflicts. When you pass `cloudKitDatabase:`, Strata lowers `.backupAndRollback` to `.backupOnly`: the backup is taken and kept, and nothing is restored automatically. Decide in your app whether to restore it.

### Restoring a backup by hand

Quit the app, delete the store file and its `-wal` and `-shm` companions, then copy the file out of the backup folder to the store's original path. The backup has no `-wal` or `-shm`, because it is already a clean copy.
