# SyncKit

Sync for my apps with no server: files in the person's Google Drive, a bucket or a folder, merged field by field. It came
from Slipway's sync. Collecium uses it first. AndroidLib's `:sync` is the same in Kotlin.

Shared rules for how every project is laid out and named:
@~/.claude/project-layout.md

## Layout

- `Sources/SyncKit/`, macOS and iOS, no SwiftUI:
  - `Format.swift`: values, clocks, changes, the vault, sealing. `Engine.swift`: merging and files. `Run.swift`: `SyncStore`, one whole sync.
  - `FileFolder.swift`, `Bucket.swift`, `Drive.swift`: where the files are, each a `SyncFolder`. `GoogleAccount.swift`: signing in.
  - `Keeper.swift`: turning it on, and when it runs.
- `docs/FORMAT.md` the format. `docs/vectors/` the same sync written by Swift and by Kotlin, read by both. `docs/sigv4-cases.json` Amazon's own examples.

## Rules

- The format and the rules change here and in AndroidLib together, with `docs/vectors/` written again on both sides
  (`SYNC_VECTORS=<repo>/docs/vectors swift test --filter writes`, then AndroidLib's `:sync:testDebugUnitTest` with the same
  variable) and copied to AndroidLib's `sync/src/test/resources/`. A change old apps can't read moves `format` up.
- The app saves first, then the state is saved. Never the other way around: a state ahead of the store takes what didn't
  arrive for an edit made here.
- A file that can't be read stops that device's changes and says so. It never counts as empty.
- Never put a real passphrase, key or account in a test. Tests use folders in memory, and never go online.
- No strings shown to people: a problem is a case of `SyncProblem`.
- Add a test for every change. `swift test` passes, and the iOS build, then CI on macOS.
- Release: tag `x.y.z` and push the tag; apps use `from:`.

## Git

Commit after each working change, with a message that says what an app can now do.
