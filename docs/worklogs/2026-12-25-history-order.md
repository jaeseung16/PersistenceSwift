# 2026-12-25: History order, purge window, load error

Branch `history-order`, from 0.2.21. Found while planning ToBeCited's relationship work.

- **Order:** transactions were processed newest first, so the token ended on the oldest and later calls reported the same objects again. They are now processed oldest first.
- **Purge:** history before the token was deleted at launch, although CloudKit mirroring and the Spotlight delegate read it too. Now only history older than 7 days is deleted, after the first successful fetch. The token's own transaction is always kept.
- **Joined calls:** a `fetchUpdates()` call arriving during a fetch could miss a change saved just before it. It now triggers another pass.
- **Load failure:** added `Persistence.loadError`. No existing public API changed.
- **Tests:** six added. The order, purge and joined-call tests fail on 0.2.21 and pass now.
- **Not tested:** real CloudKit sync.
