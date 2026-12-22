# Comparing proposed notification decisions

This is an internal controller qualification tool. Production continues to use the installation's existing recipient, delivery controls and destination selection. The [operator preview](NOTIFICATION-PROJECT.md) remains read-only. No HTTP endpoint installs a policy or accepts a restriction. Comparison grants and denials affect only the recorded proposal. Keep every live receiver appropriate for the full installation audience.

## Reproduce the comparison

Use an isolated test PostgreSQL service, the project development environment and the following commands from `controller/`. The profiles create and remove disposable databases. They exclude real receiver I/O.

```sh
MIX_ENV=test PGPORT=55433 mix run --no-start profiles/notification_comparison.exs
MIX_ENV=test PGPORT=55433 mix run --no-start profiles/notification_activation.exs
MIX_ENV=test PGPORT=55433 mix run --no-start profiles/notification_upgrade.exs
```

The [comparison profile](../controller/profiles/notification_comparison.exs) exercises real check ingestion with manual Oban execution. It records query counts, time from durable work creation to job entry, original receiver matches and replay checks. The [activation profile](../controller/profiles/notification_activation.exs) measures contention and the [upgrade profile](../controller/profiles/notification_upgrade.exs) verifies interrupted migration and restart. For held work, shared conditions and loss scenarios, see [worker tests](../controller/test/mondek/notification_comparison_test.exs) and [shared delivery tests](../controller/test/mondek/condition_delivery_test.exs).

The internal flow in an isolated test is as follows.

1. Load a private test destination file. Use `NotificationProjectPreview.review/1` for a complete proposed manifest against that inventory. Pass the manifest, returned token, expected revision and actor to `NotificationPolicy.install/4`. Revalidation prevents applying a stale proposal. Revision zero represents the initial installation. The name `default` belongs to historical delivery.
2. Submit observations through normal ingestion. Each qualifying event pins the comparison policy under the same activation lock as the native event. If there is no comparison manifest, no comparison work starts. A reviewed removal creates a new revision with no manifest. Existing receipts and immutable obligations retain their original recipient through installation, removal and reinstallation.
3. With manual Oban, call `NotificationComparison.tick/0` and execute the resulting comparison jobs. Read `NotificationComparison.report(event_id)` in a trusted operator context. Compare `legacy` with `comparison` by native fact ID and destination. The legacy side shows actual message IDs, original outcomes and current status. The comparison side shows the selected and checked revisions, urgency and origin, proposed destinations, holds and next evaluation. A nil recipient is an operator diagnostic and cannot create an intended delivery. An intended action grants no delivery credit.
4. Repeat the input or job to verify idempotence. Change an acknowledgement or maintenance window and compare again. After a later policy edit, older events keep the original policy's urgency and paths. Newer grants cannot add recipients. Recheck ownership, current permission, pending or effective restrictions and the private endpoint identity before including an action.

## Evidence and controls

For individual events, the recorded observation supplies severity and material impacts. For a shared fact, filter frozen contributors by both policies and current controls before choosing the highest remaining urgency. Select a route using a complete contributor's selectors at that urgency. Keep WARN, CRIT and separate impact lifetimes distinct. A contributor visible only to another team cannot change the recipient's action or disclose its hold. Each monitoring interruption has an independent comparison even if native delivery coalesces several interruptions into one notice.

The comparison records native suppression, deferred sustain, ended support and closure without authorizing new sends. Mixed legacy flap outcomes remain with their native owners. Per-recipient continuity, actual terminal debt, rendered messages, batching, replay of blocked actions and dispatch cutover remain separate qualification steps. This tool cannot stop native sends or prove what recipients would see in a rendered message.

## Scheduling and repair

A transaction records frozen evidence and due work alongside the event. PostgreSQL notifies the existing scheduler after commit. Its periodic scan also finds overdue work without a wake signal. The scheduler processes one invalidation page of up to 128 events and leases up to 64 due jobs per tick. The two-worker `notification_comparisons` queue is separate from delivery. Existing active Oban jobs retain their leases even after two minutes. If a job disappears, its expired lease can be replaced. A stale job cannot commit with a previous lease.

The worker locks the native owner, checks current restrictions under recipient guards and samples database time. It records one active generation per event and recipient with links to native facts. Unchanged evaluations advance the work deadline without appending history. A control deadline can advance the next check ahead of the five-minute repair interval. Ended work leaves the due index. Event retention removes the projection with its parent after live work and linked messages are gone.

## Restrictions and ownership

The internal `NotificationRestrictions.deny/4` request takes a stable request UUID, recipient, exact scope or `*`, and actor. The first commit blocks comparison immediately. Resolve output scopes to the exact publisher and output keys so stream replacement preserves a restriction. If the referenced stream has disappeared, fail closed for the whole recipient. Conversion to effective state retries independently of the original request. A fresh `review_restore/1` token is necessary for `cancel/3`. Never treat the comparison status as evidence that live receiver access has changed.

Endpoint ownership uses private identities across labels and aliases. Outstanding coverage, holds, reservations or terminal work prevent a named endpoint moving to another recipient. Removal requires review of all installation destinations and scopes and retains the ownership fence. See [locking](TRANSACTIONS-AND-LOCKS.md) and [upgrading](UPGRADING.md).
