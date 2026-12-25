# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Overview

A Swift package (`Persistence`) wrapping Core Data + CloudKit sync for apps on Apple platforms. Swift tools 6.2 with strict concurrency; platform minimums are macOS/iOS/tvOS/watchOS 26. No external dependencies.

## Commands

```sh
swift build                                   # build
swift test                                    # run all tests
swift test --filter PersistenceTests/testLocalContainerHasNoCloudContainer   # run a single test
```

Tests are XCTest-based in `Tests/PersistenceTests/`.

## Architecture

Two largely independent subsystems live in `Sources/Persistence/`:

### 1. Core Data + persistent history tracking

- **`Persistence`** (actor) — the public entry point. Owns an `NSPersistentContainer` (or `NSPersistentCloudKitContainer` when `isCloud: true`) with persistent history tracking and remote-change notifications enabled. Exposes `save()`, `perform()`, `fetchUpdates()`, `count()`, and Spotlight-delegate creation.
- **`HistoryRequestHandler`** (actor) — fetches `NSPersistentHistoryTransaction`s since the last stored token, oldest first, and merges them into `viewContext`. A call that arrives while a fetch is running joins it and triggers one more pass if it excludes the same authors; otherwise it waits and then runs its own fetch. After the first successful fetch it purges history older than 7 days; newer history stays because CloudKit mirroring and the Spotlight delegate read it too, and so does the transaction of the stored token. An expired token is reset, and all remaining history is read again. Created by `Persistence` in its initializer.
- **`Persistence.loadError`** — set when the persistent store failed to load; consumers should check it after `init`. The `save` methods throw it while there is no store; saving a context directly raises an uncatchable exception.
- **`HistoryToken`** — persists the last-processed `NSPersistentHistoryToken` to a file under `NSPersistentContainer.defaultDirectoryURL()/<appName>/token.data` so history fetches resume across launches.

`viewContext.automaticallyMergesChangesFromParent` is `true`, so CloudKit imports and other sibling contexts reach the view context without the consumer doing anything. The package posts `.NSPersistentStoreRemoteChange` but never subscribes to it — wiring that notification to `fetchUpdates()` is still the consumer's job, and is what reports *which* objects changed (for Spotlight indexing, UI invalidation, and so on). The two paths may merge the same transaction; `mergeChanges` refreshes objects rather than accumulating, so that is idempotent. The merge policy is left at the default `NSErrorMergePolicy` — conflicting saves throw rather than silently picking a winner.

### 2. Direct CloudKit change fetching / subscriptions

- **`DatabaseOperationHelper`** — chains `CKFetchDatabaseChangesOperation` → `CKFetchRecordZoneChangesOperation`, delivering changed `CKRecord`s via a completion handler. On failure it falls back to the last in-memory token from `tokenCache`.
- **`NotificationTokenHelper`** / **`NotificationTokenType`** — archive/unarchive `CKServerChangeToken`s (`server` and `zone`) to files alongside the history token.
- **`Subscriber`** — ensures a `CKDatabaseSubscription` exists for a record type (fetch, then create if missing).

`DatabaseMigrator` (`@MainActor`) is a standalone progressive Core Data migration utility (WAL checkpoint → migrate to temp store → replace → destroy temp).

Mermaid class/sequence diagrams are in `docs/`.

## Concurrency conventions

This package is mid-migration to Swift 6 concurrency (see recent commits): async methods are the canonical API; completion-handler variants are legacy wrappers being phased out (e.g. `fetchUpdate(:completionHandler:)` was already removed).

Core Data queue confinement is enforced explicitly and matters more than the actor isolation:

- `container.viewContext` is main-queue confined — every touch (even reading `name` or `hasChanges`) goes through `context.perform { }` / `performAndWait { }`, never directly from an actor's executor.
- `HistoryRequestHandler` uses a custom serial executor (`ManagedObjectContextExecutor`, SE-392) bound to its background context's queue, so inside that actor the context is used directly — no `perform`/`performAndWait`. Merges into `viewContext` still hop queues via `context.perform`.
- `nonisolated(unsafe)` is used sparingly for non-`Sendable` values (e.g. `Notification`) that are created locally and handed into a `perform` block; keep such uses justified with a comment as in `HistoryRequestHandler.fetchUpdates()`.
