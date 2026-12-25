# 2026-12-25: Review of d10e3fc (history order, purge window, load error)

Review only; no source changed. All 10 existing tests pass. Findings were reproduced with throwaway tests outside the repo.

- **Purge can expire the token:** if all consumed history is older than 7 days and a save lands between the last history read and the purge, `deleteHistory(before: oldestToKeep)` deletes the token's own transaction. Every later fetch fails with 134301. Reproduced in 60 of 60 rounds with a shortened retention; 0 of 60 when the save came after the fetch.
- **Joined calls use the first caller's `excludedAuthors`:** the extra pass consumes the joining caller's changes under the wrong filter, so they can go unreported. Lost in 100 of 100 rounds; 1 of 100 with the extra pass disabled.
- **`loadError` doc comment is wrong:** saving without a store raises an uncaught `NSInternalInconsistencyException` and does not throw.
- **Not tested:** real CloudKit sync.

## Fixes

Each fix has regression tests that fail without it.

- **Purge:** it now stops at the token unless the token's transaction is itself recent. An expired token (134301) is reset and the remaining history is read again, which can report known objects once more.
- **Joined calls:** a call only joins a running fetch that excludes the same authors; otherwise it waits and runs its own. Each transaction is still consumed once, by whichever call reads it first.
- **Save without a store:** the `save` methods throw `loadError` instead of crashing. Saving a context directly still crashes, which the doc comment now says.
