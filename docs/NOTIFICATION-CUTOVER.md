# Notification routing cutover

**Applying a reviewed project turns on routing.** No deployment flag is required. Upgrading or previewing a proposal leaves the current delivery policy in place. Start with a [private destination file](NOTIFICATION-DESTINATIONS.md). A live revision persists across controller restarts. To return to installation-wide delivery use reviewed removal. Never edit the policy pointer directly.

Before restoring, isolate provider and notification traffic and compare the backup time with the last withdrawal, recipient denials, accepted calls and manual sends. Follow [coordinated recovery](UPGRADING.md#output-context-after-0021) even if the private files still match. A restored ledger can repeat a call or reopen an earlier permission. Check current work and actual receipts before using send-now. Withhold the provider file when starting a restored database. Reapply later withdrawals and reconcile outstanding work before restarting with matching credentials. A running controller can retain loaded credentials. Use explicit withdrawal to revoke authority.

## Review and apply

1. Back up PostgreSQL and matching configuration and follow the [upgrade procedure](UPGRADING.md#guarded-routing-rehearsal). Stop older controllers before migration. Keep historical receivers available until their obligations settle.
2. Run [preview](NOTIFICATION-PROJECT.md) and check the operator path, missing and changed endpoint identities, uncovered outputs, intentional exclusions, Immediate misses, pending work and proposed queue changes. Validate file checks the mounted file against persisted endpoint identities, including the operator. File activation and project activation have separate revisions.
3. For a mixed change, commit the required recipient denials first. Review again against the resulting state. Adding Immediate eligibility requires spare transaction capacity and a verified producer drain. A timeout leaves new grants inactive and committed restrictions intact. Refresh the preview before retrying.
4. Apply the reviewed revision. Observe recipient totals, separate recovery receipts, routing issues and degraded capacity on Notifications. Check delivery at the intended receivers. A successful admission precedes transport and a failed or ambiguous call can be repeated.
5. Before removal, review the file selection that would resume. Resolve open coverage and settle outstanding routed obligations. Re-review on drift. Removal retains historical evidence and previous endpoint ownership. A binary rollback requires the matching backup.

## Inspect routing decisions

Use **Notifications → Routing decisions and reminders** to inspect delegated work, including omissions with no delivery. The list separates the original health and requested urgency from the choice and the latest delivery for each obligation. Follow the incident to check current health and acknowledge it. Filter skipped reminders separately from blocked or exhausted attempts. The counters above the list are local to the controller.

Project and removal previews include `delegated_work`. Its `provider` field reports `unconfigured`, `paused`, `loaded` or `unavailable`. An unavailable publication falls back to ordinary routing. Check the mounted file against the approved configuration before republishing. Inspect pending and started decisions, reminders with a due time, omissions without an automatic reminder and undelivered replacements. A policy revision change can block a replacement that relies on a selectable grant. Its original page can remain omitted. Review the affected destinations and use send-now separately for eligible actions. Withdrawing the provider alone preserves the current delivery policy.

Choose **Review send-now** on a skipped action and confirm the incident, recipient and destination. **Send now** requests up to the displayed number of deliveries through the original route. Shared conditions can have several eligible facts. Confirmation reports the number reserved. Stale or held work requires a fresh review. A reservation is not receiver acceptance. Use ordinary retry for an attempted delivery.

## Apply a preview

Save the exact preview request as `proposal.json` and the response as `review.json` in a private directory. Use the same [operator authentication](CONTROLLER-AUTH.md) as for preview. Confirm that the proposal is valid and inspect the recipient grants, exclusions, capacity and outstanding work before running this command. **It changes live delivery.**

```sh
jq -e --slurpfile review review.json '
  $review[0] as $r |
  select($r.valid == true) |
  {manifest, revision: $r.revision, review_token: $r.review_token}
' proposal.json > apply.json &&
curl --fail-with-body --json @apply.json "$MONDEK_URL/api/v1/notification-project/apply"
```

Check for `live: true` and the installed revision in the response. A stale token or revision requires a new preview and review. Before the first successful apply, commands such as denial and removal return HTTP 409 with `inactive_route`. A routing denial cannot prevent delivery through the original installation selection.

## Operator API

Use authenticated POSTs under `/api/v1/notification-project`. All operators retain shared visibility. Keep [request bodies](../contracts/http/v1/openapi.json) and review responses private.

| Operation | Inputs and effect |
| --- | --- |
| `preview` → `apply` | Submit the same manifest, revision and review token. Apply activates the selection for new events. |
| `deny` | Supply a stable request UUID, recipient and scope. Denial takes effect independently of a later grant. |
| `review-restore` → `restore` | Review a denial by ID, then supply that ID and token to cancel it. |
| `review-replacement` → `replace` | Review the occurrence ID and warning before confirming with a token. Both versions may arrive. |
| `review-release` → `release` | Select a missed event ID, fact, recipient and destination. Submit those fields again with the returned token within five minutes. Check the outcome. A reservation still requires admission. |
| `review-exhausted` → `resolve-exhausted` | Select an exhausted routed occurrence by ID and choose `retry` or `abandon`. Confirm with that ID, action and token. Review the old and new budgets and the warning first. |
| `list-exhausted` | Send a named `destination`. Use `next_cursor` as `cursor` to fetch another page of up to 50. The count includes all remaining rows after the cursor. |
| `review-exhausted-destination` → `resolve-exhausted-destination` | Review all exhausted messages for one named `destination` with `action` set to `retry` or `abandon`. Confirm with that destination, action and `review_token`. |
| `review-removal` → `remove` | Review with an empty object, then confirm the revision and token. |

An unqueued miss survives a new grant or restored destination. Review each desired endpoint separately from the preview's missed list. A changed acknowledgement can invalidate confirmation. Held work with an existing obligation follows its own eligibility checks. A delivery pause preserves the obligation.

The routing health scan coalesces inventory issues for 30 seconds. Changed sets normally wait at least an hour between accepted summaries. A previously unseen Immediate issue can shorten the wait. Fifteen clear minutes reset the episode. The summary contains a count and the fixed operator path `/notifications`. Check the controller directly if the operator path is unavailable. An inventory over the 5,000-scope review limit produces a capacity issue. This scan does not diagnose every individual transport or rendering failure.

When routing is active, Notifications and the project preview field `routing_health.admission_timeouts` report repeated Routine batch admission timeouts. Three recorded acquisition deadline failures or PostgreSQL query cancellations across any windows in the preceding five minutes trigger a warning. The warning contributes one non-Immediate issue to the operator notice only if a window with a recent timeout has released at least one member after contention. A timeout alone does not schedule a notice. A fresh episode after 15 clear minutes can notify again within the hour. A single window can account for all three. Check controller load and database latency. Affected messages may arrive separately. The warning alone does not establish that any delivery failed.

The result reflects the last successful scan. It clears when a scan finds fewer than three recent events. Scans can lag while a controller is unavailable. The durable signal includes only committed contention updates and excludes busy owners and ordinary lock timeouts. PostgreSQL cancellation may include manual cancellation. See [admission diagnostics](NOTIFICATION-CAPACITY.md#diagnosing-admission-retries) for the separate process counters.

## Work already open at activation

Inspect `legacy_work.by_destination` in the preview. It counts distinct open owners and unsettled messages per original destination. Use `work_page` to page through `legacy_work.items` in groups of 50. Delivered failures on an open owner can still require a recovery. Legacy disclosure also appears in routing health and the first page of qualification issues while a policy is live. Recheck this live inventory after application because work can change during review.

For an unsent individual firing or update, use `review-release` with the legacy occurrence ID, `fact` set to `legacy`, and the intended current recipient and destination. Confirm through `release`. Review reserves nothing. Sibling releases share a single decision per incident attention revision. The controller checks current authorization and controls and renders fresh content. Only a matching unsent legacy endpoint is superseded. There is no automatic broadcast.

Before activation, check `legacy_work.blocks_activation`. The preview puts blocking items first. Resolve outstanding shared-condition and monitoring openings through installation delivery before trying again. Acknowledgement or maintenance can hold delivery and block activation until the hold ends or the incident closes. An in-flight attempt can change the inventory between preview and application. The controller checks again under the activation lock.

An accepted or ambiguous legacy opening can still owe a recovery. While routing is live, use `review-legacy-recovery` with the recovery occurrence `id` and `action` of `recover` or `abandon`. Confirm with `resolve-legacy-recovery` and the returned `review_token`. Recovery retains the original endpoint, job and credits. Only an unattempted recovery with verifiable scope and current permission can receive a new projection. The worker rechecks authorization before sending. If the recovery has already been attempted or permission has been revoked, audited abandonment can clear the debt but may leave a receiver showing an open alert. Settle approved recoveries before removal.

For automatic webhook matching, join on `incident.id`. A reviewed recovery repeats this UUID only if the first delivered legacy webhook for the same incident and endpoint carried that exact field. The recovery uses the routed format and keeps its own `fact_id`. Custom templates must retain `incident.id` on both messages. When delivery was uncertain or the field was absent, the recovery omits this reference. Check those alerts manually at the receiver. A temporary `flapping_recovery` does not mean the incident closed.

## Exhausted routed messages

A reviewed retry keeps message identity and starts a fresh bounded credit epoch. An earlier attempt may have arrived. Abandonment ends that version and records the operator, action, policy revision, spent credits and budget. Abandoning an opening preserves any owed recovery. Abandoning a closure can leave the receiver showing an open alert. Settle each endpoint separately before reviewing removal. An executing job or pending receipt can require waiting and reviewing again.

Routing health includes each exhausted routed message in its issue count. The project preview also exposes the subtotal in `routing_health.exhausted`. To handle an outage, check the destination list and review the total, closure count, proposed budget per message and warning. The destination token binds the operator, action, budget, policy revision, exact messages and credit epochs. New exhaustion or settlement before confirmation invalidates the review.

Confirmation processes up to 50 messages per call. While `next_token` is present, repeat the same confirmation with that value as `review_token`. Each token lasts five minutes. Earlier pages remain committed. A changed remaining set, interruption or expired token may require a fresh review of outstanding messages. Each successful change commits with its own audit entry. Check every page for `skipped` results and their reasons. These messages can require individual review, for example when a receiver has lost access. Monitoring retries can share a scheduled delivery.

## Verification boundary

The automatic worker can combine 2–32 eligible Routine messages from one enabled exact case. Routine monitoring interruptions wait for a complete staging pass. Each compatible recipient and destination gets one summary per event with the authorized count, up to 20 examples and a controller path. Recoveries use the attempted memberships and group separately by outcome. A later loss, an explicitly released message or a hold that ends later can produce a separate call.

A multi-page Immediate loss can send up to two opening messages per unchanged audience and destination. The first eligible page carries `initial: true`. The follow-up includes `active_count` for the whole event under current permissions and eligibility. Its `count` and excerpt cover only the newly included members. A single-page event needs only one message. The two groups never charge the same member for both openings. A single recovery can cover both sets of attempted members.

A failed group stays together through backoff, including a receiver’s Retry-After delay. Each attempt charges one credit per included member. Admission rechecks current controls and authorization. Ended members drop out and newly held or blocked members can wait separately. The remaining set can shrink to one. An unrecorded receiver response can still cause duplicate delivery after the in-flight timeout.

## Turn Routine batching on or off

Start with a [Routine rule and host mappings](NOTIFICATION-PROJECT.md#routine-batching) for one receiver. Check that the receiver understands [summary messages](WEBHOOK-NOTIFICATIONS.md#routine-burst-qualification), then preview and apply the revised manifest. Check [notification history](RUNNERS-AND-NOTIFICATIONS.md#routine-summary-delivery) for collection delays and individual fallbacks. Immediate messages bypass timed collection.

Before changing a webhook template at the same URL, preview the project with the proposed file mounted. Preview checks the renderer against the running configuration. Restarting with a different renderer does not require a new apply. Switching from a custom template to raw JSON can therefore start sending `routine_burst` messages immediately after restart. Confirm receiver support first and preview again after restart.

To stop collecting, remove `batch` from the affected routes, remove unused `batch_hosts` entries and preview and apply the revised project. Keep the routes, grants and original destinations available for outstanding deliveries. Removing the entire project has separate checks for open coverage and outstanding work.

Already staged members keep their original grouping rules and deadlines. Current denials, holds and endpoint checks still apply before dispatch. A policy revision change, even an unrelated edit, makes previously captured work that is first staged afterward bypass timed collection. Recoveries for older openings also bypass timed collection and keep the original destination and ordering checks. Avoid unrelated policy edits while many batched incidents are open. If they recover together after an edit, each recovery can generate its own message. New failures use the new policy. Use a denial to stop disclosure to a recipient.

Review [capacity measurements](NOTIFICATION-CAPACITY.md#routed-delivery-rehearsal), disclosure and credit ownership, contention, populated upgrades and receiver evidence before cutover. The [manual admission path](NOTIFICATION-COMPARISON.md#isolated-receiver-qualification) remains available for isolated qualification.
