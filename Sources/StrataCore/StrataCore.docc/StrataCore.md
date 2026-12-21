# ``StrataCore``

Declarative, safe migrations for SwiftData: a plan DSL, automatic backup and rollback, and recovery from a migration that was killed mid-way.

## Overview

SwiftData's staged migrations make you write `willMigrate` and `didMigrate` closures by hand, and give you no safety net if one of them fails or the app is killed. Strata replaces the closures with a declarative ``MigrationPlan``, and opens your store through ``SafeModelContainer`` so that every real migration is backed up first.

Start with <doc:GettingStarted>. If a migration fails in the field, read <doc:RecoveringFromAFailedMigration>.

## Topics

### Essentials

- <doc:GettingStarted>
- ``SafeModelContainer``
- ``MigrationPlan``

### Backups and recovery

- <doc:RecoveringFromAFailedMigration>
- ``BackupPolicy``
- ``MigrationError``
