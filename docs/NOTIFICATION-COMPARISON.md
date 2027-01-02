# Comparing proposed notification decisions

This guide covers isolated comparison and manual qualification. For live operation use the [operator preview](NOTIFICATION-PROJECT.md) and [reviewed routing cutover](NOTIFICATION-CUTOVER.md).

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
3. With manual Oban, call `NotificationComparison.tick/0` and execute the resulting comparison jobs. Read `NotificationComparison.report(event_id)` in a trusted operator context. Join `policy_choices.actions` to `comparison` by fact ID and recipient. Compare the intended destinations with `legacy`, which shows actual message IDs, original outcomes and current status. An intended action grants no delivery credit.
4. Repeat the input or job to verify idempotence. Change an acknowledgement or maintenance window and compare again. After a later policy edit, older events keep the original policy's urgency and paths. Newer grants cannot add recipients. Recheck ownership, current permission, pending or effective restrictions and the private endpoint identity before including an action.

## Reading a finished trace

The first evaluation stores the original policy choice from frozen evidence, including urgency, origin, routing rule and intended destinations. An Immediate CRIT still shows its original pager even if acknowledgement or recovery happened before that evaluation. The latest generation shows what the controls and permissions allowed at evaluation time. Look for `direct`, `held`, `blocked` or `ended` and inspect the reason and gates. A hold on one contributor can lower a shared fact's live urgency while leaving the original choice intact.

Only trusted operators may read the report. The `blocked` list names original fact and recipient pairs missing from the current grants, even when another recipient retains access. A nil recipient contains operator diagnostics only. Never forward the original choice or diagnostics to recipients. Current recipient projections use only authorized supporters.

Recoveries, mixed outcomes and flap boundaries carry `not_compared` with a reason. A deferred flap boundary keeps that classification even when native delivery later attaches a message to the event.

## Evidence and controls

For individual events, the recorded observation supplies severity and material impacts. For a shared fact, filter frozen contributors by both policies and current controls before choosing the highest remaining urgency. Select a route using a complete contributor's selectors at that urgency. Keep WARN, CRIT and separate impact lifetimes distinct. A contributor visible only to another team cannot change the recipient's action or disclose its hold. Each monitoring interruption has an independent comparison even if native delivery coalesces several interruptions into one notice.

The comparison records native suppression, deferred sustain, ended support and closure without authorizing new sends. Mixed legacy flap outcomes remain with their native owners. Per-recipient continuity, actual terminal debt, rendered messages, batching, replay of blocked actions and dispatch cutover remain separate qualification steps. This tool cannot stop native sends or prove what recipients would see in a rendered message.

## Scheduling and repair

A transaction records frozen evidence and due work alongside the event. PostgreSQL notifies the existing scheduler after commit. Its periodic scan also finds overdue work without a wake signal. The scheduler processes one invalidation page of up to 128 events and leases up to 64 due jobs per tick. The two-worker `notification_comparisons` queue is separate from delivery. Existing active Oban jobs retain their leases even after two minutes. If a job disappears, its expired lease can be replaced. A stale job cannot commit with a previous lease.

The worker locks the native owner, checks current restrictions under recipient guards and samples database time. It records one active generation per event and recipient with links to native facts. Unchanged evaluations advance the work deadline without appending history. A control deadline can advance the next check ahead of the five-minute repair interval. Ended work leaves the due index. Event retention removes the projection with its parent after live work and linked messages are gone.

## Restrictions and ownership

The internal `NotificationRestrictions.deny/4` request takes a stable request UUID, recipient, exact scope or `*`, and actor. The first commit blocks comparison immediately. Resolve output scopes to the exact publisher and output keys so stream replacement preserves a restriction. If the referenced stream has disappeared, fail closed for the whole recipient. Conversion to effective state retries independently of the original request. A fresh `review_restore/1` token is necessary for `cancel/3`. Never treat the comparison status as evidence that live receiver access has changed.

Endpoint ownership uses private identities across labels and aliases. Outstanding coverage, holds, reservations or terminal work prevent a named endpoint moving to another recipient. Removal requires review of all installation destinations and scopes and retains the ownership fence. See [locking](TRANSACTIONS-AND-LOCKS.md) and [upgrading](UPGRADING.md).

## Isolated receiver qualification

Use a disposable controller database with manual Oban and loopback receivers. Never perform manual qualification on a live installation. The controller stores real occurrences, obligations, credits and attempts. Legacy jobs cannot send these messages or claim their receipts. The exercise deliberately leaves live transport, automatic retry scheduling and public policy administration disabled for named messages.

From `controller/` in devenv with isolated test PostgreSQL, run the focused qualification tests.

```sh
PGPORT=55433 mix test test/mondek/notification_{qualification,native_qualification,envelope,projection}_test.exs
PGPORT=55433 mix test test/mondek/{condition_delivery,output_sustain,notification_policy}_test.exs
```

1. Install a comparison policy as above and ingest a new event. Call `Mondek.NotificationQualification.stage(event_id)` to qualify current actions. Earlier events lacking native boundary metadata fail closed. Restaging under the same evidence key recovers the existing message version and remaining credit. Each monitoring interruption keeps its own identity. Each shared condition fact retains its requested urgency across changes in contributors.
2. Call `admit(occurrence_id)` immediately before transport. Only the successful tuple containing a version, attempt and JSON bytes permits a call. Use those exact bytes at the pinned receiver. A started attempt is already durable when the receiver runs. Record the outcome with `finish(attempt_id, :accepted)` or `finish(attempt_id, :failed)`. After the native worker timeout, another manual admission can retry an ambiguous attempt. A late acceptance still settles the obligation.
3. For an exact case or interruptions on one monitoring incident use `admit_group(ids)` with 2–100 pending versions. Each member must have the same recipient and endpoint, a matching live owner and at least one remaining fallback attempt after the debit. The whole admission rolls back if any member is ineligible. Immediate, protected and flap messages stay direct. Use `finish_group(envelope_id, result)` for the whole receipt. A failed envelope leaves only individual retries. The body contains authorized members and their count, with no case title or unrelated facts.
4. Restage after a control, support or terminal change. An attempted failure owns a private closure even after an ambiguous result. The terminal message uses the union of still-authorized attempted contributors on that endpoint. A temporary flap recovery cannot discharge this debt. Individual interruption withdrawals and restorations remain distinct. An overlapping legacy attempt keeps its own retry and closure path.
5. Check `issues/0` for blocked and expired versions. Before any attempt a narrowed projection can replace an older version automatically. If access narrows after an attempt, obtain `review(id)`, show the duplicate-delivery warning and submit `replace(id, token, actor)` only after review. The five-minute token binds current receipts and controls through admission checks, revisions, projected content, credit spent and deadline. The successor inherits the old credit and deadline. A changed URL cannot take over an existing message.

The [operator API](HTTP-API.md) and shared detail surfaces show the comparison separately from legacy receiver totals. Opening a named version links back to the original event. Its private manifest is excluded from public occurrence fields. The [large outage profile](#large-outage-profile) measures comparison and manual staging separately. Neither qualifies production latency.

A shared condition has one continuous period of failing support per recipient. Capture records membership even during a delivery pause. Maintenance and acknowledgement hold delivery. Revocation prevents disclosure immediately. A hidden failure cannot cover a new visible failure. Revocation on its own produces no recovery. When visible support reaches zero, each attempted endpoint receives a private recovery only for contributions that actually ended and remain authorized. The controller checks the original incident identities even when staging runs after another failure. Restoring access before admission cannot add still-failing outputs to the recovery. A later failure starts fresh even if another recipient's outputs kept the condition open. Replaying a skipped recovery cannot close the new period.

When individual maintenance or acknowledgement changes eligibility within the same event, retry the attempted bytes if every contributor remains authorized and unheld support still selects the same urgency and endpoint. This also applies when a hold ends. If all support is held, wait. Revocation still requires the disclosure checks above.

Within that period, a change in supporting outputs can automatically create a new version on admission, including after a failed attempt. The latest event must support the same fact, urgency and receiver, and every contributor to the attempted message must still be authorized. Preserve the remaining budget and any existing deadline. In-flight attempts retain their lease. An acceptance of any version settles the obligation.

Each document lists up to 20 authorized contributors and counts the full authorized set. The private manifest covers up to 5,000 contributors and 4 MiB. The outbound document remains capped at 256 KiB. Admission checks every contributor, including those omitted from the excerpt. A rendering failure appears in `issues/0` by event, fact, recipient and destination. Other recipients can proceed independently.

## Large outage profile

From `controller` in devenv with isolated test PostgreSQL, run `MIX_ENV=test mix run --no-start profiles/notification_comparison.exs --outage`. Append `16` to exercise sixteen legacy destinations for one recipient. The profile seeds 5,000 pending gaps using a small inventory and synthetic additional gaps. It runs the native loss reducer, races ingestion, denial and policy installation against the worker, and checks every interruption and the total legacy witness count. The reported writer times include their own processing. They measure elapsed time from each writer's start.

All interruptions on one monitoring event share a scope. A decision covers the event as a whole even when individual interruptions have different holds. The `notification_decision_facts` view resolves these links from the immutable event facts. Other decisions keep explicit links. Identical actions share a list of fact IDs in storage and expand on report reads.

Use `--acknowledged` in place of `--outage` for sixteen recipients sharing one acknowledged outage across sixteen destinations. The profile checks each recipient's 5,000 actions and acknowledgement reasons, then reports aggregate action and hold sizes as JSON text bytes. These sizes exclude database compression and indexing.

Each recipient's monitoring holds are grouped by supporter, reason and deadline after permission filtering. Partial holds retain the affected fact IDs. Episode-wide holds covering every fact reuse the IDs in that same decision. The operator report expands both forms and continues to read older per-fact holds.

Use `--stage` for the separate 5,000-stream staging exercise. It races a denial on the same recipient guard against staging and revokes that recipient during replay. It checks unique obligations, reuse on replay and refusal of admission after revocation. Each page targets 32 messages adjusted for endpoint fanout. Call staging outside a transaction. If a later page fails, replay the event from the beginning. Earlier committed pages keep their obligations and credits.

## Offline choice partitions

The version 2 [choice example](NOTIFICATION-PROJECT.md#delegate-choices-with-version-2) can be compared against simultaneous failures in controller tests. This is a pure internal API. The installed policy, persisted comparison report, delivery queues and receivers are unaffected.

Call `Mondek.NotificationPartitions.plan/5` with a pinned policy generation, its compiled project, the current compiled project, native event sets and the set of destinations with unchanged identities. Each set carries `kind` (`:condition` or `:individual`), `episode_id`, `event_ids` and qualified health `facts`. Supply the frozen supporters with eligibility and effective denials already applied for this comparison. Use separate calls for different pinned generations. Repeating an identical snapshot is harmless. Conflicting snapshots for a fact in the same event set are rejected.

A group can replace its baseline only when every participating team is authorized for the contributing evidence. A team with a disjoint scope gets its own comparison. A supporter outside every baseline owner's access cannot influence the group's choice. Holds retain their ordinary meaning. Each decision records its own visible support privately. The comparison and its internal keys contain sensitive identifiers and must stay inside the controller.

Pass the plan and a map of decision keys to reviewed alternative IDs to `resolve/2`. One choice applies to every competing team in that partition. Missing or unknown selections use the complete fallback. Only `sends` is the proposed delivery list. `selections` records the outcome and omitted obligations. A direct obligation survives a silent choice in another scope. Identical sends are listed once with all contributing fact IDs, even if needed through several paths.

For a shared incident, `covered_warning_ids` identifies warnings that the same proposed critical action could cover. It grants no receipt or delivery credit. A held critical cannot cover a warning, and a Routine critical email cannot delay an independently Immediate warning page. Separate impacts keep their own fact links.

Within one event set, recipient, destination and selected urgency identify a send. Keep Immediate and Routine separate. The source list preserves each original request, decision or direct origin and its fact links. A protected or direct-only path prevents waiting. Different collection hosts or windows also force a single direct send. Compute prospective warning coverage after combining the selected paths. Shared menus with identical grants and effects use one choice even when their option labels differ. An omitted action earns no delivery credit.

The caller supplies disjoint event sets for an episode. Event ownership across overlapping submissions must be enforced before live staging. This offline comparison performs no durable claims.

## Offline provider contract

The controller can encode one decision for offline testing. This code has no network client and grants no delivery authority. Only the JSON bytes returned by `NotificationProvider.prepare/6` are suitable for disclosure. Keep the profile, evidence, approval tokens, review, reply binding and vote local.

Start with a jointly authorized partition. A trusted reviewer assigns distinct coarse roles to the actions and chooses a subset of the built-in reason codes. Review the entire menu, including the fallback, omitted actions and durations. For example, even without an urgency field, a page in the fallback reveals an interrupting action. `NotificationProvider.review/2` computes a permission tied to the provider, generation, groups, roles, projected outcomes, reasons and context mappings. Computing it grants nothing. The caller must supply independent grants from the provider policy and every candidate recipient, including anyone silent by default. A missing menu grant prevents encoding.

Health, requested urgency and each context code need separate unanimous permission. Map each admitted schema and local value explicitly. The local `NotificationProviderFacts.preview/4` shows consecutive transitions alongside their mapped values. If an output declares only `ok → late` and `late → gone`, a direct `ok → gone` does not match either pair. An unmapped endpoint remains visible locally as a missing mapping. Neither the transition list nor the local names enter the request. Every remaining pinned supporter must agree after mapping and its evidence must remain valid throughout the reply window. If an eligible contributor changes health, discard the stale menu even when health disclosure is disabled. Check each shared severity or impact separately. A withdrawn contribution makes context unknown and cannot establish health. Remove only measured recoveries from the reduction. Skip the request if no eligible supporter remains. Omit unavailable optional facts. Missing required facts force deterministic fallback.

Version 1 uses purpose `notification`, a random request ID, an exclusive expiry, facts, a fallback handle, complete outcomes and reason codes. Each outcome has a fresh random handle, roles to send and omitted roles with an absolute end, `material_change` for silence or `replaced` for a final substitution. The request limit is 16 KiB. Allow at most two seconds, ending earlier if a deferral would expire. A reply of at most 1 KiB must contain exactly `version` (integer 1), `request_id`, `choice` (one offered handle or `abstain`) and `reason` (one offered code). Reject duplicates, extra fields and replies at or after expiry. Abstention and rejection both leave the fallback in place. The accepted vote includes the exact projected omission ends. Never restart a duration when processing the reply. The caller owns the binding lifetime and must use the vote only with the original plan.

## Replay synthetic choices

From `controller/` in the project shell, compile first so build messages stay out of the JSON stream.

```sh
MIX_ENV=test mix compile
MIX_ENV=test mix run --no-start --no-compile profiles/replay_notifications.exs > /tmp/notification-replay.json
```

The [examples](../controller/profiles/notification_replay_examples.exs) compile the version 2 preview manifest with an Immediate WARN default. Each snapshot supplies the clock, qualified facts, current contributions, reviewed disclosure ceiling and required pages. The [replay](../controller/profiles/notification_replay.exs) resolves the ordinary route and the chosen route through the same partition planner. Before the local fake sees anything, the replay checks the complete request against the expected public fields, roles, deadlines and effects after removing random identifiers. Unexpected disclosure stops the run. There is no remote mode, database access, controller startup or delivery.

Review the human summary on stderr and the per-snapshot JSON on stdout. An avoided interruption counts a declared interrupting destination absent from the chosen actions, excluding missed required pages. Each required page names a recipient, destination and fact. Only a simulated successful page carrying that fact satisfies it. Read added interruptions alongside avoided ones to distinguish redirection from a net saving. A failed replacement email remains a separate failure even if its page was avoided. These are counts per snapshot. A deferred page can still become due later. The independent examples give two teams distinct projections of one shared fact. Withdrawing one menu grant restores only that team’s fallback. The reboot has twelve contributing facts and one ordinary page. In the mixed case the restricted fact keeps its own page even when the visible fact switches to email.

The flap snapshots supply a qualified start, temporary OK, an already suppressed return and a fresh evaluation at evidence expiry. They exercise selection at those times. They do not simulate the suppression engine, persist the earlier omission or schedule a wake. The expired snapshot and denied audience both prevent disclosure. The evidence expiry flag distinguishes these inputs. The simulated email failure models one failed attempt without inferring retry, receipt or escalation. Use the [labelled assertions](../controller/test/mondek/notification_replay_test.exs) to check the exact actions, omissions and misses. The operator accepted these labels for offline replay on 2027-01-01. This agreement grants no permission for live disclosure or delivery.

## Choice reservations

A reservation links each eligible event action to an episode scope before creating a selectable occurrence. Direct work proceeds independently. The scope freezes the original eligibility time, severity and impact coverage, options, fallback, fact pins and deadline. Equivalent wakes reuse the same decision. A stale reply leaves ordinary fallback in effect.

A committed selection records each send and omission and wakes staging for the claimed events in the same transaction. The selection, its policy revision and the per-fact claims authorize delivery. The occurrence references the selection. Staging checks each baseline destination’s eligibility independently. A replacement needs the covered actions to qualify together. Several obligations can link to one choice, so losing one fact cannot discard delivery for another. A finite deferral starts at first eligibility.

Staging, direct admission, grouped admission and retries check current evidence, restrictions and endpoint identity. A selectable grant applies only within the original owners’ scope. Version 1 installed manifests cannot prove that a private grant survived a policy change. A new revision therefore blocks that grant, including recovery, even when the change appears unrelated. It does not restore an omitted page. Ordinary recipients still require current mapping permission. A deferred flap boundary keeps its original policy when a newer failure qualifies under another revision.

An outstanding selected action follows a narrower observation on the same obligation. Previously attempted bytes stay immutable. A qualified successor takes over the remaining credit and transport deadline. Wider evidence needs its own decision. A pending transfer prevents the older selection from sending. If an escalated shared impact keeps the same fact, urgency and recipient cycle, ordinary staging may find the original obligation. After staging completes, an unclaimed ordinary route under the new event’s policy can continue that obligation only for the same recipient and endpoint. The version 4 manifest records both requested and selected urgency. Immediate bypasses collection. Eligible Routine work keeps its original window and goes direct if it has already elapsed. A changed projection leaves the batch for individual qualification.

Only attempted deliveries establish recovery obligations. Each origin must still authorize its own contributors before they can appear in a combined recovery. The [delivery tests](../controller/test/mondek/notification_choice_delivery_test.exs) use a loopback provider and SMTP receiver to exercise replacement of an Immediate CRIT page with Routine email, refusal, retry and recovery. No provider or replacement delivery is enabled by installing a project.

## Omission timers

A deferred action keeps its original fallback and absolute end in PostgreSQL. Silence until material change has no timer. Each row names one recipient and destination in a native failure scope. Only a reviewed local release, expiry or manual rescue can make an outstanding omission due. A permanent replacement never starts a timer.

The supervised dispatcher uses two separate timer slots and an indexed scan. Restart picks up overdue rows. Under the native owner and selection scope locks, expiry promotes the frozen fallback once and wakes staging. An expired action skips collection. Staging and admission recheck current evidence, controls, disclosure and destination identity. Holds leave the action due until release. An expired timer confers no permission to redirect delivery or repeat the provider call.

Equivalent observations, a severity decrease and edits to group names, options or grants preserve a covered omission. Changing a grant does not authorize disclosure to a new audience. If an edited menu only partly overlaps an outstanding omission, keep the covered actions and use ordinary routing for independent actions without a complete choice. Escalation or a new impact can obtain its own decision.

Temporary OK during an individual flap leaves the timer intact. Expiry during temporary OK waits for a qualifying failure. A stable failing end uses the newest event of the current attention revision. Later revisions still follow native repeat rules. Stable recovery cancels unused work. For a shared condition, capture observes the end of the covered facts or recipient cycle even when staging lags behind a subsequent failure. A smaller set of surviving impacts keeps the existing decision. An impact returning after a gap has a new fact ID and can obtain a separate decision without reopening its siblings.

## Omission controls

Mondek permits 64 waiting omissions and 16 new omissions in a rolling minute per recipient and destination. Groups sharing a pager share capacity across edits and policy revisions. A replaced page takes a slot until closure. Expiry frees the active slot. Settlement and cancellation still count toward the minute limit.

A vote acquires nonblocking PostgreSQL transaction locks for all newly omitted actions in sorted order. A separate count observes previously committed reservations. Contention or exhaustion rejects the entire vote before the deadline check. Independent actions use the frozen authorized fallback. Existing omissions keep their terms. Explicit provider withdrawal marks pending decisions due and preserves existing omissions even if the deadline worker wins. A network failure with the provider still configured uses normal fallback.

Send-now takes a reviewed event, omission and current selection ID. Under the native locks it checks the current claim and eligibility and reserves only the requested action with its original destination and urgency. Already due work follows ordinary expiry. A stale review, hold, recovery, changed endpoint or prior attempt cannot create a new send. Transport admission checks controls again. A successful reservation records the override time and grants no receipt. Intentional silence never creates a missing-route release.

Local diagnostics count waiting and overdue omissions and report quota fallback, dispatcher saturation, provider failure and rescue totals for the last hour. They contain no reply bodies. The history sweep removes whole closed scopes in bounded batches after the history and diagnostic windows and delivery cleanup. It protects pending decisions, selection events and anchors. Old individual attention events with no outstanding staging or delivery work can age out during a long flap.

Operators can [inspect choices and review send-now](NOTIFICATION-CUTOVER.md). Withdrawal resolves pending decisions and preserves committed omissions. Release needs no provider file.

## Installed dispatch

The [installation tests](../controller/test/mondek/notification_publication_test.exs) exercise public review, apply, restart and delivery to a local provider. Only test builds permit plain HTTP on 127.0.0.1. The controller starts dispatch after activation when a private file is configured or unresolved work survives a restart. Ordinary installations avoid polling.

Each publication creates an immutable policy revision. The operator’s approval binds the exact provider menu, output, authorized generation, schema and input ceiling across pages, up to 100,000 approvals per review. Unapproved merged menus and new outputs keep the ordinary route. Later changes cannot expand the original audience.

PostgreSQL stores publication identities, keyed file fingerprints and approval hashes. The dispatcher reads credentials outside transactions. Restart with the same file resumes the stored identity. A missing or mismatched file on restart prevents calls. Withdraw explicitly to revoke a loaded provider and invalidate late replies. Evidence changes are recorded with the measurement. Staging checks the original contributors and [reviewed release rules](NOTIFICATION-PROJECT.md#delegate-choices-with-version-2) under the owner lock.

The dispatcher examines the indexed pending queue every 20 ms. One controller can start up to eight calls and keep up to 32 waiting in the reference configuration. Overflow releases the frozen fallback. A second worker pool scans expired decisions independently, starting immediately on supervisor startup. A deadline includes queue time. The ordinary window is two seconds. A reviewed [OpenAI Decisions timeout](NOTIFICATION-PROJECT.md#use-openai-decisions) can extend it to five seconds. A shorter finite omission also bounds the reply. Database time at the outcome update decides the race, with fallback winning at equality.

Preparation uses a snapshot of qualified evidence. Under the native locks the dispatcher checks the reviewed menu, contribution identity, current claims, evidence and configuration again before recording a unique request ID. It commits before connecting. The HTTP client checks authority again after connecting and before writing the request. Only the bounded projection goes over the wire. The dispatcher repeats the checks before accepting a reply. Staging wakes in the same transaction as the outcome and still applies ordinary delivery controls. A process that disappears after the start commit leaves the decision for fallback. No worker retries the request.
