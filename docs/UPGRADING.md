# Installation state and upgrades

Mondek is experimental. Run the controller and runner SDK from the same reviewed revision and back up PostgreSQL and each runner's complete state directory before changing versions. Keep the previous application artifacts and locked consumer environment available for recovery. Back up a running SQLite journal consistently rather than copying its database file alone.

**Stop every controller and worker before restoring PostgreSQL or switching to a replica that may have lost committed transactions.** Restart them against the recovered database with its matching private routing file. A running controller can retain a cached notification policy whose revision number now refers to different routes. If failover already occurred, stop delivery and reconcile any ambiguous receiver calls before resuming.

Startup adds nullable coverage fields to correlation rules and memberships. Existing rules retain their grouping behavior and existing memberships receive no retroactive holds. Upgrade all workers before enabling [later-child coverage](RUNTIME-INCIDENT-CORRELATION.md#cover-later-children). Older workers ignore the hold and may send a redundant page.

Health notification staging now runs two Routine workers and one dedicated Immediate worker per controller. Existing jobs keep their original queue, including pages waiting in the Routine queue. No backfill or schema migration is required. Before downgrading, stop new ingestion and let the upgraded workers drain `notification_staging_immediate`, including retries. Older workers do not consume that queue.

Consumer state adds an additive startup migration for bounded runtime entries, source accounting and runner admission counters. Back up the database before upgrading. No existing observations, configuration generations, runner journals or source snapshot identities are rewritten. Use matching controller/SDK revisions when adopting the new state API; existing checks remain unchanged. See [consumer state](CONSUMER-STATE.md).

The [packaged consumer-state qualification](CONSUMER-STATE-PACKAGED-QUALIFICATION.md) verifies upgrade from published 0.0.3 without resetting the database, exact retained evidence/configuration, restart persistence and authenticated state traffic through an owned HTTPS gateway.

## Output context after 0.0.21

Stop writers and take a coordinated PostgreSQL backup and stopped journal copies. Record the controller image, installed wheels, signing secret reference, private configuration revisions and last accepted receiver identities. Preserve the matching files securely. Rehearse restore into a fresh database and separate journal directories with delivery and provider egress blocked. Reconcile calls since the backup against the receiver logs before allowing traffic. An older snapshot can lose the record of an accepted request, a manual rescue, a denial or a provider withdrawal. An old matching file could then authorize a withdrawn provider again. Keep provider credentials unavailable, reapply restrictions and review withdrawal before reconnecting. Never run old binaries over the migrated database.

Check the same occurrence IDs, versions, obligations and destination identities across startup. Inspect the failed attempts and open Routine members before cutover, then reconcile retries and grouped members at the receivers. A healthy restart alone cannot prove that the correct endpoints received each message. See the [packaged rehearsals](../tests/e2e/README.md#output-context-upgrade).

Startup migration `20270107010000` adds empty choice scopes, selections, event claims and send records. It leaves existing notification work unchanged.

Startup migration `20270107020000` adds nullable request identity, provider revision, timing and outcome metadata with indexes for choice dispatch. There is no backfill.

Startup migration `20270107030000` records eligibility on internal action claims, indexes individual attention revisions and extends the immutable message guard to allow a selected retry to follow newer evidence on the same open incident. Existing fixture claims have no recorded eligibility. They cannot stage new sends until requalified. Existing ordinary messages keep their delivery rules.

Startup migration `20270107040000` adds per-action omission timers and limits selection scope uniqueness to active lifetimes. Existing shared scopes inherit impact IDs from their claims. No historical fixture decisions are replayed. Rolling back removes the timers and isolates retired and impact-specific partitions from future lookups while retaining their historical links.

Startup migration `20270107050000` records omission creation and manual rescue times and indexes quota, diagnostic and retention queries. Existing fixture omissions use the recorded selection time. Rollback removes these timestamps and indexes. The original delivery ledger remains intact.

Migration `20270108010000` records operator send-now reservations separately from delivery receipts. Attribution remains while the omission is retained and at least through the history window. Rolling this migration back deletes that audit. Back it up first. No provider is activated on upgrade.

Migration `20270108020000` creates the notification provider publication history and per-output menu approvals. It adds nullable evidence cursors and control stamps to the existing decision ledger. No historical event gains a grant. Ordinary upgrades require no private provider file. A [reviewed version 2 project](NOTIFICATION-PROJECT.md#delegate-choices-with-version-2) authorizes provider calls. Restart with the private file withheld when restoring an older backup. Reconcile receipts, denials, withdrawals and skipped actions before restoring access. Unresolved timers and fallback still run without credentials. Rolling back drops the publication history, approvals and cursors. Restore the matching database backup, private configuration and controller signing secret together. Changing the signing secret invalidates the private file identity and requires a fresh review.

Early development builds with OpenAI Decisions need [per-alternative requirements](NOTIFICATION-PROJECT.md#use-openai-decisions). An older OpenAI file leaves the provider unavailable. Update the private file and review and apply the project again. The Mondek v1 provider format is unchanged.

Back up PostgreSQL and each stopped runner state directory together before upgrading. Controller startup migration `20270105010000` adds an assignment admission marker, initially false. Existing raw fields do not authorize context. Upgrade controllers and [gateway routes](CONTROLLER-AUTH.md) first, then runners, then enable [output declarations](../runner/README.md#optional-output-context). No provider calls or notification changes are enabled.

Controller startup migrations `20270106010000` and `20270106020000` add empty current evidence, transition history and reassessment tables. No historical observations are replayed. Only new current measurements establish evidence. Stop older writers before enabling context so every measurement follows the same expiry rules.

Opening a runner journal upgrades its SQLite schema even for ordinary checks. **A 0.0.21 runner cannot reopen the upgraded journal.** The error `cannot modify inflight because it is a view` protects queued reports. Do not remove the view or clear the spool. Resume with the newer runner or restore compatible stopped state and matching database from backup. Preserve newer evidence and reconcile the gap before resuming. Refused context uploads retain their original identity until accepted or evicted. Check held counts, age and dropped reports before and after cutover.

## Source urgency after 0.0.20

Migration `20270104010000` adds check preferences and an admission marker to assignments. Existing assignments start unmarked. Upgrade controllers first and allow the [new runner endpoint](CONTROLLER-AUTH.md) at the gateway. Rename custom check or output metadata using the reserved `urgency` key. Upgrade runners without declarations, then verify inventory acceptance and fresh observations. Introduce declarations on one source and confirm the new generation is authorized in the [routing preview](NOTIFICATION-PROJECT.md) before expanding rollout. Check routes for newly Immediate outputs.

Changing SDK versions can invalidate saved executable snapshots. If the controller refuses a replacement inventory, all checks for that source can stop and trigger monitoring loss. Preserve the runner journal and restore a compatible environment. Publishing inventory before control can reconcile a restored controller one generation behind. Larger gaps can still produce `invalid_generation` and require recovery of matching state.

Before upgrading, stop writers and runners and back up the controller database, configuration, runner journals and saved bundles together. Remove declarations and confirm ordinary publication and fresh results before reverting either component. Preserve a separate copy of the newer runner state and reconcile observations, queued reports and receiver calls since the backup before resuming delivery.

A separate rollback trial reproduced HTTP 409 on control when a runner at generation 3 reconnected to a restored generation 1 controller. Removing the declaration alone did not repair the mismatch. Restore a matching controller and runner checkpoint with compatible executable sources as in the [packaged rehearsal](../tests/e2e/README.md#source-urgency-rehearsals). Keep only one running copy of each installation. A restored pending notification can repeat a call already accepted after the backup. Compare occurrence IDs and receiver records before allowing retries.

### Choose where to change urgency

Prefer a [controller override](NOTIFICATION-PROJECT.md) for a timing-only operational change. Applying an override leaves measurement generations and pending sustain timers intact.

Editing even one SDK declaration changes the executable source revision. In the [two-check bundle test](../runner/tests/test_urgency.py) both checks received new definition revisions, including the unchanged sibling. Review all checks from that source before publishing.

The [controller rollout tests](../controller/test/mondek/urgency_rollout_test.exs) exercise the effects of moving both checks from generation 1 to 2.

- The first fresh sample starts a new rapid-flap sample window. The output can still be marked flapping. Pending sustain must qualify again under the new generation.
- Publication alone leaves the incident and acknowledgement open. The next fresh OK from the changed configuration closes the old incident as `configuration_changed` and ends its acknowledgement, even during flapping.
- A shared acknowledgement can remain active while another member is still failing. When both members recover under the changed configuration, the last closure ends the shared acknowledgement. While a new CRIT is still qualifying, the retained WARN keeps the urgency of the observation that qualified it.

## Routine notification work after 0.0.19

Back up PostgreSQL and the corresponding destination configuration and stop all old controllers and workers first. Packaged startup runs migrations `20261228010000` and `20261229010000` before workers start. They add the collection tables, indexes and exclusive claims for existing reservations, current started attempts and pending individual or group receipts. Allow for scans of delivery history and active jobs. Monitoring loss keeps its own admission mechanism. Existing messages keep their job and delivery history and do not enter new collection windows.

Startup stops on a conflicting claim, an invalid reservation budget, a missing nonlegacy credit or a pending receipt with no corresponding attempt or group. A replacement can hold the credit while the original message still owns the receipt. Preserve the data and inspect the reservation epoch, credit, attempts and pending receipt before retrying. Do not clear jobs, receipts or claims to bypass the check. The failed migration rolls back, while earlier migrations can remain applied. Restore the matching backup for a binary rollback. See the [populated upgrade rehearsal](ACCEPTANCE-COVERAGE.md#populated-notification-upgrades).

### Check a stopped 0.0.19 database

Pause ingestion and operator changes, stop the 0.0.19 controllers and workers cleanly, and use an account with read access to the controller database. From the new source checkout, run the [read-only preflight](../scripts/notification_upgrade_check.sql) against that database with your normal PostgreSQL connection settings.

```sh
psql -X -v ON_ERROR_STOP=1 -f scripts/notification_upgrade_check.sql
```

Zero rows means no known conflict. A pending receipt alone is supported. The SQL check lists one row per direct attempt or group member and detects incomplete groups such as a singleton, a position gap or inconsistent leader jobs. It cannot detect every missing suffix. If any grouped receipts are pending or you are unsure, run the new controller’s read-only check against the same stopped database. For the packaged image, override the normal entrypoint so it cannot start migrations or workers.

```sh
docker compose run --rm --no-deps --entrypoint /app/bin/mondek controller eval 'Mondek.Release.check_group_receipts()'
```

This command exits successfully for complete groups. It rebuilds the ordered group document from the immutable member projections and compares it with the original digest. It does not send notifications. Startup repeats this check in the same transaction that records ownership. A failure identifies the job and rolls back that transaction. Other earlier migrations can remain applied.

Postpone the upgrade on any query error, invalid credit, missing or inconsistent evidence, or conflicting claim. Preserve a backup and compare the affected job with the database and receiver history. Do not delete jobs, invent members or resend a group by hand. If migration has already started, restore the matching pre-upgrade backup and configuration before starting 0.0.19.

In 0.0.19, retention can remove a closed peer while the leader still has a pending group receipt. If you have confirmed this happened and at least one member remains, the original 0.0.19 worker can finish recording the stored receipt for those remaining members, even without a backup containing the removed peer. This also lets you resolve conflicting claims with complete evidence. Start 0.0.19 with its original configuration and let the workers finish the pending receipts. Recording a receipt sends nothing. A failed receipt can lead to normal retries with the usual duplicate risk. Other delivery work can also resume while the workers run.

Stop the old controllers and workers again, repeat both checks and take a new backup before upgrading. If all members are missing, the evidence is inconsistent for another reason or the checks still fail, keep the upgrade paused and investigate with the job, attempt and obligation IDs. A group with no remaining members cannot settle this way.

## Routine summary size warnings

Startup migration `20270101010000` adds a boolean `oversized` to notification window members. Existing rows default to false. Historical deliveries do not gain retroactive size warnings. The flag is recorded when the closer returns a message to its individual job because its one-member summary exceeds a limit. The migration does not enable batching or requeue work.

## Routine admission health

Back up PostgreSQL and stop older controllers and workers before upgrading. Packaged startup runs migration `20261231010000` automatically. It adds a nullable array of up to three admission timeout timestamps per notification window and a partial index on the newest timestamp. Allow time for the index build on existing window history. No backfill is required. The [routing health warning](NOTIFICATION-CUTOVER.md) only covers events recorded after upgrade. This migration leaves delivery permissions, job identity and existing receipts unchanged.

## Routine notification receipts

Migration `20261230010000` extends the Routine batching tables with a second call identity, receiver delay, duplicate indicator and bounded cleanup index. Existing links remain call one. Stop old workers before applying migrations. Restore a matching database backup for binary rollback once a second call has been recorded. The migration does not enable live batching or send notifications.

## Controller readiness

After 0.0.17, `/health` checks database access and the controller’s active notification generation. It can wait briefly for a pool connection. The generation query has a one-second timeout with no checkout retries, and the entire database probe has a 1.5-second limit. It returns HTTP 503 during database outages and after a handover. Use it as a readiness probe. Remove any automatic restart policy tied to this endpoint before upgrading. For process liveness, use the process supervisor or a TCP check on the HTTP listener.

## Notification comparison after 0.0.18

Back up PostgreSQL and the matching destination file, then stop previous controllers and workers before upgrading. Packaged startup runs migrations `20261223010000` through `20261223080000`. Allow time and space for an additional unique index on notification obligations. It checks owner, evidence, frozen endpoint and purpose independently of recipient. An unexpected collision stops migration. Preserve the affected data for investigation. Never delete or relabel historical obligations to force migration through.

Migrations `20261223030000` and `20261223040000` retain frozen choices and expose decision fact links through a view. Existing explicit links remain intact. For installations testing earlier comparison builds, work without a stored choice reports a null choice until evaluated again. Completed history is left untouched.

Migrations `20261223050000` through `20261223070000` add a nullable private recipient projection, separate named registration and immutable version checks, a partial event-reference index and exact envelope membership for qualification. Allow for the occurrence index scan. Existing rows keep a null projection. The interrupted upgrade profile verifies this explicitly. A downgrade across named history requires restoring the matching backup.

Migration `20261223080000` adds current condition membership per recipient and rendering issues. It allows a successor tied to the latest shared evidence under the same obligation. It creates no synthetic history. Use fresh events on a disposable database for recipient qualification because older comparison builds did not capture recipient continuity.

The initial revision has no comparison policy. Existing delivery stays on the installation selection. No historical events, proposed decisions, attempts or credits are synthesized. Startup adds the comparison queue and control invalidations. Keep the matching database backup for binary rollback after new writes. Removing an internal [comparison policy](NOTIFICATION-COMPARISON.md) leaves the database schema and historical decisions in place.

### Guarded routing rehearsal

Stop older controllers and back up PostgreSQL and the matching destination and application configuration together. Migration `20261223090000` checks both directions of endpoint ownership, the unique index and historical messages in 500-row pages. Allow time for the scan. After interruption restart with the same files and database to resume from the last committed page. Investigate validation failures before starting delivery. Never clear the cursor to skip a failure.

Migrations `20261224010000` through `20261224040000` add the live policy marker, routing health, removal fence and missed notification and release records. Upgrading alone leaves installation delivery selected. A [reviewed policy removal](NOTIFICATION-CUTOVER.md) preserves the new history. Returning to an older binary after new writes requires restoring the matching backup. The disposable upgrade profile exercises policy rollback and two application restarts with loopback transport, without testing a packaged binary downgrade.

Migration `20261227010000` indexes previously assigned monitoring openings by event and endpoint to identify an existing Immediate page during staging. It leaves delivery history unchanged.

Migration `20261227020000` adds a partial index over coverage gaps and runner gaps with suppression references. Startup indexes the existing monitoring gaps without changing their contents. Allow time for the index build on large installations.

Migrations `20261226020000` through `20261226050000` add monitoring job membership and retry indexes, resumable staging cursors, reviewed legacy recovery records and a partial index for exhausted destinations. Wait until the upgrade is verified before applying a routing project. Let the new controller own migrations and queue startup before testing the [reviewed recovery and exhaustion procedures](NOTIFICATION-CUTOVER.md).

Migrations `20261225020000`, `20261225040000` and `20261225060000` track a single staging job and change counter per decision, audited operator actions on exhausted routed messages and group receipt ownership and retry deadlines. These are additive. Keep earlier controllers stopped throughout migration. For existing open messages, review [work already open at activation](NOTIFICATION-CUTOVER.md#work-already-open-at-activation) before attempting a live policy in a disposable environment.

## Notification destination activation

Migration `20261222170000` creates one activation record. Existing installations keep their settings and activate automatically on startup. Stop pre-upgrade controllers before migration because they do not check the generation. To adopt a [private destination file](NOTIFICATION-DESTINATIONS.md), include prior receivers whose work must drain. After first activation an enabled controller requires a valid file. Roll back configuration with a higher file revision. Never clear the activation record to bypass a mismatch.

## Notification event history

Migration `20261222190000` adds delivery events, their destination and fact outcomes, and links to occurrence versions. It creates empty tables. Earlier notifications retain their IDs, message content, retries, case reservations and recovery obligations. Historical recipient intent is unknown. Listing another endpoint never creates a historical alert or transfers an old recovery. Legacy settings and files selecting one receiver continue to work.

Migration `20261222210000` creates the bounded operator test audit table. It sends nothing. To enable multiple active destinations, follow the [validation and test procedure](NOTIFICATION-DESTINATIONS.md#test-and-enable-a-second-receiver). Before reverting to a single-destination build, account for outstanding work on all receivers and restore a compatible file and database together.

Before upgrading, back up PostgreSQL and the private routing file together. Restore both when reverting to a build that cannot maintain event links. Restoring a database cannot undo receiver calls. Reconcile any ambiguous sends before resuming workers.

## Notification queue handover

Stop the previous controller and its workers before starting the new build. Run one active controller. After migrations and before admitting delivery, the controller reassigns waiting notification jobs in pages of 100. This can add startup time for a large backlog. It preserves job IDs, states, schedules, attempt counts and frozen delivery addresses. Restarting repeats the assignment safely. Startup also moves interrupted case reconciliation jobs to the dedicated case queue without releasing them early. Oban still rescues interrupted executions. Workers recheck queue ownership before delivery.

A rollback to a build without the new queues requires restoring the corresponding database backup. That build only consumes the original notification queue.

## Notification scheduling

After 0.0.17, stop old workers before applying `20261215140000_schedule_notification_decisions`. Packaged startup adds an index and scheduling fields to occurrences. Allow time for the migration to read retained attempts and active jobs and update affected occurrences. The earliest recorded native attempt supplies historical eligibility where known. Existing held jobs retain their deadlines unless their gate revision changed, in which case they are due immediately. Check pending deliveries after startup. No jobs, credits or attempts are recreated.

A missing SMTP configuration or a missing or repointed webhook now holds queued delivery and retries the configuration check every 30 seconds without spending delivery credit. Migration `20261215160000_expire_unavailable_transports` adds nullable deadlines to native notifications and case batches. Restore the original configuration before expiry to resume. Set `MONDEK_TRANSPORT_HOLD_SECONDS` before upgrading if you need a different timeout from the seven-day default. Existing unavailable work gets its deadline at the first blocked admission after upgrade. A fresh monitoring interruption after an exhausted opening can create a separate notification. The exhausted message keeps its original budget. Migration `20261215150000_track_monitoring_openings` preserves the first known opening per destination on open monitoring incidents. New openings replace that reference once, keeping later losses out of split notices.

Packaged startup rebuilds `occurrences_terminal_order` in migration `20261215170000` so history can include expired notifications. Allow time and disk space for an index rebuild on the full notification history. Writes to `occurrences` wait during the rebuild. Expired failures remain in Outstanding while their incident is open.

## Notification obligations and message versions

Back up PostgreSQL and stop all old controllers and workers before starting one upgraded controller. Allow disk space and startup time for one obligation per retained occurrence, updates to the occurrence table and index creation. The packaged migrator holds the migration lock and installs the schema, backfills up to 500 records per transaction, then validates the one-to-one mapping, destination fingerprints and active reservation budgets before switching indexes. Web and worker processes start only after successful migration.

If the process stops, restart the same upgraded build. Rows still lacking an obligation are the remaining work list. A validation error requires investigation before serving traffic. Keep older builds stopped. These migrations are forward-only. Restore the backup to downgrade.

Existing occurrences become version one under the default recipient with their frozen endpoint identities. The migration sends nothing and preserves jobs, credits, attempts, batch membership and message IDs. Uncredited legacy notices stay native-only. A monitoring notice retains its existing revision and snapshot, including any truncation. No new gap identities are inferred. A temporary flapping recovery remains distinct from closure.

The controller reads older flapping state on demand. A pending start and suppression count carry over only when the incident and episode identify a single recorded destination. Ambiguous counts may restart at zero. Existing per-destination receipts and attempts remain authoritative. A deferred start with no recorded destination is discarded. A deferred end can still settle recorded attempts, and a newly qualified failure can still trigger delivery.

## Monitoring interruption membership

Back up PostgreSQL and stop older controllers and workers before upgrading. Startup migration `20261215120000` adds interruption records and per-message membership links. Allow storage for each admitted interruption, its recovery evidence and message links through the normal history period. Restore the backup to downgrade.

The migration links an open incident’s existing firing only when its entire snapshot agrees with the live revision, including keys, start times and count. A notice without links remains legacy. Truncated or incomplete snapshots keep their frozen contents and revision-based retry gates. They cannot be split from guessed membership. New losses can create separate work. The last attempted legacy snapshot for each destination remains part of its terminal notice alongside any newer exact batches, subject to the 100-member display limit. The migration does not send notifications or replace existing jobs. Migration `20261215130000` permits a new version of an unattempted monitoring message when the verified membership changes. Attempted and unlinked messages retain their original contents.

## Shared Critical batch receipts

Stop older controller instances and workers before upgrading. The packaged controller automatically installs a forward-only migration that validates [exact batch receipts](EXACT-BATCH-DELIVERY.md) when a shared Critical covers a Warning. Older workers record batch acceptance too late for that validation. To roll back, restore the pre-upgrade backup with the previous controller.

The migration preserves existing jobs, attempts, credits and occurrence IDs. It cannot reconstruct an acceptance that rolled back after the receiver saw a message. Previously ambiguous deliveries can still fall back to individual notifications.

## Fresh database baseline

The initial database migration creates the current application schema and the pinned Oban schema. It requires a fresh database and refuses a database containing other migration versions. Historical pre-publication installations require a separately reviewed private transition; replacing migration records or pointing a fresh Compose project at an old volume is not an upgrade procedure. The baseline cannot be rolled back destructively through `ecto.rollback`.

The packaged controller automatically applies pending Ecto migrations before starting the web application. Already applied migrations are skipped. Startup logs a concise count of applied migrations; detailed migration instructions are logged at DEBUG rather than INFO. A migration failure stops startup instead of serving against a partially upgraded schema. Ordinary Compose rebuild/restart updates therefore do not require a separate migration command.

Subsequent schema changes use normal Ecto migrations. Inspect the release's migrations and version notes before upgrading. Stop conflicting controller versions before changing database contracts. Do not delete volumes or runner state to force a migration or snapshot to succeed.

## Preserve identity and evidence

Keep the same PostgreSQL database, Compose volume bindings and complete runner state directories. Retain installation, source, check, environment, target and output identities. Buffered reports preserve their original IDs, payloads and execution times. Existing configuration Git objects are immutable history; do not rewrite their contents or commit IDs during an update.

Prepared execution requires the current authenticated snapshot format and complete signed registration list. SDK and consumer updates change frozen runtime identity; normal discovery/preparation creates a matching snapshot. On restart, the runner verifies saved snapshots before scheduling them. Compatible snapshots can collect while the controller is unavailable. If the installed dependencies differ, the runner reports the blocked checks in its status and resumes collection after it prepares and adopts the replacement authorized by the controller. A prolonged gap can still trigger monitoring-loss notifications. Do not edit manifests, recompute signatures or clear journals to bypass the runtime fence.

## Verification and recovery

After a coordinated update, verify stable runner installation IDs, higher boot/session counters, unchanged scheduled-check identities and fresh measurements at the adopted revision. Verify retained incidents, rules/exceptions, configuration history and held/retrying notifications. A healthy controller or recent runner contact alone does not prove fresh monitoring. The [installed dependency rollout acceptance](../tests/e2e/README.md#installed-dependency-rollout) verifies that an established gap keeps its deadline through adoption and clears after fresh authorized evidence.

Restore a coordinated backup with its matching controller, consumer and locked Python environment if recovery is required. Restoring controller and runner state independently can change evidence or notification behavior; review those consequences before restarting.

Webhook-enabled builds require no new database migration. Existing SMTP and local recording-webhook occurrences retain their formats and destinations. New production webhooks freeze a separate delivery envelope and bind a runtime destination ID to its URL fingerprint; retain old destination definitions and transport credentials until their queued work drains. See [webhook configuration and retry compatibility](WEBHOOK-NOTIFICATIONS.md).

Production database configuration no longer falls back to the development port/database: the default port is now 5432, and `PGDATABASE` must be explicitly set (or supplied through `DATABASE_URL` outside deployment mode). Before upgrading a directly launched production controller that previously relied on implicit values, set `PGPORT=55432` and `PGDATABASE=mondek_dev` explicitly if those are its intended existing database settings. The maintained Compose recipes already supply both values and need no change. Development and test defaults remain unchanged.

## 0.0.2: unified HTTP API cutover

Upgrade the controller and runners/CLI together from 0.0.1 to 0.0.2; mixed versions are incompatible and old HTTP paths have no aliases. Stop the old runner before replacing its binary, retain its state directory and installation/journal, upgrade the controller against the existing database, then start the matching runner. The controller initializes configuration repository identity before accepting HTTP; reading its revision no longer bootstraps durable state. No schema reset, journal deletion or observation rewrite is required. Existing migration startup remains authoritative.

Runner exchanges now use `/api/v1/runner/{control,inventory,observations}`. Update any operator-managed gateway path policies together with the deployment. Resource reads use `{data,meta}`, errors use `{error:{code,message,details?},request_id}`, and scheduled assignment settings are read/written through `/api/v1/assignments/:id/configuration`. See the complete [route disposition table](API-ROUTES.md). Buffered reports keep their original identity, age, session and generation; replays must continue to produce their original receipt or historical disposition.

## 0.0.3: historical incident findings

Upgrade the matching controller and SDK after backing up PostgreSQL and runner state. Packaged startup automatically applies a new additive migration adding the nullable `incidents.latest_failure_observation_id` column. Published baseline migration history is unchanged. Retained incident/report identities and runner transport formats are preserved; do not reset the database or journals.

New failure measurements advance the reference transactionally, including failures with unchanged severity. Recovery preserves it; retention protects opening, latest-failure and closing evidence while their incident is retained. Older `latest_observation_id` values are not reinterpreted: closed grouped contributions can legitimately point at recovery there. The migration does not invent or reconstruct historical latest failures. Existing incidents show verified opening/notification evidence as explicit fallback, or unavailable evidence; the next admitted failure establishes the new latest-failure reference for an open incident.

Health API details add a resolved `recorded_measurement` block; shared contributions replace the ambiguous `measured_result` field with the same block. This intentionally changes the experimental response contract. Update clients using the generated OpenAPI and the [incident evidence guide](HTTP-API.md#investigate-monitoring). Keep current results separate from historical findings and check fallback basis/gaps before describing evidence as latest.

## 0.0.4: Plug multipart security fix

Version 0.0.4 updates Plug from 1.20.3 to 1.20.4 for [CVE-2026-120287](https://github.com/elixir-plug/plug/security/advisories/GHSA-qj4r-jh2r-rw3f). The multipart parser previously failed to count all framing/header bytes against the request length budget, allowing memory exhaustion. Mondek enables this parser. Published 0.0.3 and earlier controller images retain the affected dependency; a source lock update does not change those immutable images.

Replace the controller with the published 0.0.4 artifact and use the matching SDK. Until upgraded, enforce an aggregate request-body size limit at the external gateway as described by the upstream advisory. Do not rebuild or overwrite the published 0.0.3 tag/image under its existing version.

This patch adds no database migration, API or runner transport format change. Preserve PostgreSQL, runner state, buffered reports and configuration history through the normal upgrade procedure. Multipart requests exceeding their budget return an error while ordinary forms and JSON APIs retain their existing behavior.

## 0.0.5: consumer state and correlation delivery

Upgrade controller and SDK together after backing up PostgreSQL and each runner's complete state directory. From 0.0.4, packaged startup applies three additive migrations: `20261116120000_add_consumer_state`, `20261116120100_add_correlations` and `20261116160000_add_case_delivery`. Preserve the existing database, configuration history, installation identities, journals and buffered observations. Do not reset migration records or delete state to force startup.

Before adopting consumer state, allow `POST /api/v1/runner/state` through the runner gateway policy and review the separate operator-read policy for `/api/v1/consumer-state`. State values are operator-visible persisted data, not secrets. Existing source/session admission does not isolate mutually untrusted runners. See [consumer state](CONSUMER-STATE.md).

The updated runner checks saved snapshots against installed dependencies before scheduling. Compatible saved work may run during a controller outage; incompatible revisions wait for preparation and controller-authorized adoption, and prolonged gaps can cause monitoring-loss notifications. Keep the previous locked consumer environment available for recovery.

Correlation batching defaults off and case acknowledgements require explicit reviewed actions. Existing queued work remains native-only with its original budget. Preserve new state, case history and pending exact-batch terminal obligations when planning recovery; older code is not an automatic database rollback. The packaged consumer-state qualification's historical one-migration result predates the full 0.0.5 migration set.

## 0.0.6: delivery, Configuration Git and measurement freshness

Back up PostgreSQL and complete runner state directories and upgrade the controller and SDK together. Upgrading from 0.0.5 adds no database migration. Preserve configuration Git history, runner installation identities, journals and buffered observations. Upgrade both components before publishing checks whose source measurement freshness exceeds the former two-day limit.

Notification delivery still defaults to SMTP in deployment mode. If you opt into delivery off, review how pending retries are recorded and how to resume delivery before switching. For a group-readable Kubernetes webhook configuration file, match the configured GID to the Pod's dedicated file group. See [notification delivery](RUNNERS-AND-NOTIFICATIONS.md#turn-delivery-off) and [webhook settings](WEBHOOK-NOTIFICATIONS.md).

Existing Configuration Git token settings continue to work. When adopting file-based rotation, mount the containing directory and preserve access from the controller UID. If enabling the separate Git token header behind a gateway, update gateway rules and client credentials together. See [Configuration Git](CONFIGURATION-GIT.md).

## 0.0.8: output sustain and measurement lineage

After backing up PostgreSQL and complete runner state directories, upgrade the controller and SDK together. Packaged startup applies `20261121110000_add_output_sustain` and `20261121120000_link_condition_measurement_history`. The first adds the per-stream sustain projection. The second backfills unambiguous predecessor links with a retained Condition-change audit record. Existing measurements, stream identities and open incidents keep their original data.

Existing output declarations use immediate incident handling. Upgrade both components before publishing positive `sustain_seconds` values. For rollback, use matching consumer declarations and artifacts together. The warm-worker prototype requires an explicit consumer declaration and a runner setting. See [per-output sustain](OUTPUT-SUSTAIN-DESIGN.md), [measurement lineage](RESULT-MEASUREMENT-LINEAGE.md) and [warm workers](WARM-WORKER-PROTOTYPE.md).

## 0.0.9: stable maintenance and temporary evaluation handoffs

Back up PostgreSQL and each runner's complete state directory, then upgrade the controller and SDK together. Packaged startup applies `20261121130000_add_stable_maintenance_selectors` and `20261121140000_add_open_maintenance_generation`. The first extends selector validation and records source check keys on existing monitoring gaps where their assignment or coverage declaration identifies them. The second adds generation state for open-ended schedules. Existing assignment and target selections and finite schedules keep their saved meaning. The controller catches up due schedules before starting notification workers.

Validate an existing schedule and retained monitoring-loss history after upgrading. Enable the optional runner cache with `MONDEK_CONSUMER_STATE_CACHE=true` when adopting stale reads. Use matching controller and SDK versions before relying on deferred evaluation to hold notifications. To roll back the schema, restore a pre-upgrade backup with its matching controller. See [repeating maintenance](RECURRING-MAINTENANCE.md), [consumer state](CONSUMER-STATE.md#opt-in-to-a-stale-read) and [deferred evaluation](MONITORING-LOSS.md#deferred-output-evaluation).

## 0.0.10: maintenance projects and schema migration previews

Back up PostgreSQL and each runner’s complete state directory, then upgrade the controller and SDK together. Packaged startup applies `20261121150000_add_maintenance_projects`, which adds project ownership and reviewed-apply receipts for recurring schedules. Existing schedules remain operator-owned. Export any newly managed schedules before reverting the migration, since rollback discards project keys and receipts while leaving the materialized series and their history. See [maintenance as code](MAINTENANCE-AS-CODE.md).

## 0.0.11: incident correlation hints, relationships and decisions

Back up PostgreSQL and each runner's complete state directory, then upgrade the controller and SDK together. Packaged startup applies four migrations for reviewed secondary relationships, rule approvals and episode overrides, retained deterministic evaluations, and external decision requests. Existing cases retain operator provenance. Existing case membership, acknowledgements, batches and delivery history retain their original scope.

Deterministic grouping requires an explicit rule. An external provider requires a private configuration file and an operator-initiated request. Verify existing cases and delivery records after upgrading. Before rolling back, stop the controller and its provider worker and preserve a database backup containing the new relationship and decision history. See [incident correlation](RUNTIME-INCIDENT-CORRELATION.md) and [external decisions](CORRELATION-DECISIONS.md).

## 0.0.12: operator SSO and gateway access

Back up PostgreSQL and the complete runner state directories before upgrading both components. Packaged startup applies `20261205130000_add_operator_sessions` for revocable browser sessions. Preserve existing database and runner state volumes. New configuration revisions made through hosted SSO can record a verified actor.

Existing installations default to `trusted_installation` unless they select a hosted mode. Before enabling hosted SSO, prepare the gateway paths for operator HTTP and LiveView, runners and any private integrations. Configure machine API grants separately. If a runner needs file-backed headers over a private HTTP link, set `MONDEK_RUNNER_ALLOW_HTTP_HEADERS=true` in its environment. [Controller and runner authentication setup](CONTROLLER-AUTH.md)

To turn off hosted SSO, first restore the restricted origin and the external gateway's original authentication rules. Then remove hosted access settings and select `trusted_installation`. Keep the database and existing state volumes.

## 0.0.13: Cloudflare Access compatibility and diagnostics

Back up PostgreSQL and complete runner state directories, then update the controller and SDK together. This update adds no database migration. Keep the existing Cloudflare issuer, audiences, service token Client IDs and operation grants. Requests with a signed scalar audience can use the same grant as requests with a one-element audience array. If an API request is denied, use the Ray ID and reason code in the controller log to correlate it with the gateway. [Cloudflare diagnostics](CONTROLLER-AUTH.md#cloudflare-service-auth-for-machine-api-reads)

## 0.0.14: retention reliability

Back up PostgreSQL and the complete runner state directories, then update the controller and SDK together. Keep the existing volumes and retention settings. Upgrading from 0.0.13 requires no database migration. After startup, verify that runners continue to report while overdue receipt cleanup catches up. The controller resumes cleanup from existing database rows. [Retention policy and retry behavior](RETENTION.md)

## Runtime cases

The additive correlation migration runs at packaged startup. Existing evidence, controls, jobs and identities remain unchanged. Back up before upgrading. Correlation batching defaults off and case acknowledgements remain explicit; rollback to older code requires a reviewed database rollback and must not discard case history silently.

## Exact case delivery

The additive case-delivery migration preserves original occurrences, attempts and jobs. Existing work has no new automatic credits and remains native-only; new work and explicit retry budgets receive credit epochs. Case batching defaults off. Back up before upgrade. Batch/acknowledgement/witness and credit history is protected by retention. Rollback needs reviewed preservation of pending terminal work rather than dropping these tables.

## 0.0.15: flapping detection and delivery

Upgrading to 0.0.15 enables **Suppress repeats** for individual results on existing and new installations. Choose **Notifications → Flapping settings → Observe** to keep ordinary delivery. Review the [policy and thresholds](RUNNERS-AND-NOTIFICATIONS.md#flapping-settings) before rollout. Detection starts with new measurements. Existing checks require no changes. The detector does not backfill history.

Packaged startup adds the result stream detector and delivery projections, creates the singleton policy table and replaces the individual occurrence uniqueness index with separate indexes for ordinary notifications and stability boundaries. Allow for the index rebuild on installations with large notification histories. Back up PostgreSQL before upgrading. Existing consumer and runner wire formats are unchanged.

A subsequent startup migration adds the `suppression` decision to notification history and rebuilds the terminal and outstanding notification indexes. It reclassifies a previously superseded individual notification only when the original payload explicitly records active flapping suppression with an episode ID and no attempt, delivery credit or acceptance exists. Ambiguous history stays superseded. Payloads, identities and destinations remain unchanged. Clients that previously searched for suppressed repeats under `superseded` should query `notification_status=suppressed`.

## 0.0.16 incident acknowledgements

The scoped [monitoring-loss acknowledgement](MONITORING-LOSS.md#acknowledgement-and-maintenance) migration runs at controller startup. Existing acknowledgements keep their original whole-incident scope. New acknowledgements default to current interruptions. Existing notifications retain their payloads and retry budgets. Before rolling back to a controller that assumes whole-incident coverage, restore a matching backup so partial acknowledgements cannot silently expand.

An individual incident can now span several temporary recoveries while flapping. Clients should handle `flapping_recovery` on an open incident and subsequent failure updates with the same incident ID. [Webhook event semantics](WEBHOOK-NOTIFICATIONS.md) explain how to distinguish a temporary OK from a final recovery.

## Notification ownership after 0.0.16

Stop older controllers and back up PostgreSQL before upgrading. Startup rebuilds the occurrence uniqueness indexes using each frozen destination. Allow time and disk space for index creation. Existing IDs, jobs, budgets, attempts, batch reservations and payloads stay in place. The migration carries forward flapping coverage when accepted evidence identifies one recipient. Ambiguous history can produce a fresh alert instead of muting the wrong destination. Keep the original webhook ID and URL or SMTP transport available for outstanding notices. Restore the backup to downgrade once multiple recipients have records for the same event.

The [flapping history migration](RETENTION.md#flapping) adds a partial index and an empty summary table. The first retention passes compact existing open incidents gradually. Older suppressed notification IDs and their details cannot be recovered from a summary. Export any required detail before upgrading.

## Routine collection after 0.0.19

Startup migration `20261228010000` adds provisional windows, members, change markers and an occurrence dirty index. Allow for an index scan on large occurrence histories. Existing occurrences have a null collection revision and no membership. No existing delivery is rescheduled. Back up PostgreSQL and the matching destination configuration before upgrading. To enable [Routine batching](NOTIFICATION-PROJECT.md#routine-batching), preview and apply an updated project after upgrading. A previous binary cannot read a manifest with these new fields. Restore the matching backup for a binary downgrade.

Migration `20261229010000` adds dispatch claims, closer bindings, immutable burst bodies and per-attempt links. It scans outstanding reservations and delivering attempts to seed existing claims. Allow time for this step before starting workers. Monitoring-loss messages remain independent. Stop all previous workers before migrating. Do not roll back a database with unsettled bursts or downgrade a controller while it owns a receipt.

Later migrations add retry and duplicate evidence, recent admission timeouts, oversized-message warnings and lifecycle timestamps through `20270103010000`. Existing rows keep unknown timestamps where the events were never recorded. No history is reconstructed from job creation times. See the [packaged upgrade and restore rehearsal](ACCEPTANCE-COVERAGE.md#populated-notification-upgrades) and [large-history migration measurements](NOTIFICATION-UPGRADE-PERFORMANCE.md) when planning downtime.

Restoring a pre-upgrade backup also restores the earlier incident state. In the packaged rehearsal the receiver had already seen the recovery, but the restored 0.0.19 controller showed the incident open again. Resuming the runner can send that recovery a second time. Reconcile deliveries made since the backup before resuming notifications.
