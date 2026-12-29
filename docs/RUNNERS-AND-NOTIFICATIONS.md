# Inspect runners and notification delivery

Runners collect measurements. The controller delivers incident notifications. Use **Runners** to investigate collection and controller contact, and **Notifications** to investigate receiver acceptance, holds and retries.

## Find a runner

The fleet inventory starts with runners that have measurement gaps or overdue contact. Search by name, installation ID, source project or reported execution context. Filter contact and collection independently, or sort by name or latest contact. Filtering and sorting cover the complete fleet before pagination; overall counts and matching counts name their different scopes. Duplicate names include the stable installation identity.

Recent contact means the runner contacted the controller within `MONDEK_MONITORING_CONTACT_SECONDS` (60 seconds by default). It does not prove that checks executed or produced usable evidence. A runner can have recent contact and unavailable measurements, or overdue contact with measurements that remain fresh under the check's declared interval. Fresh Warning or Critical results still represent working collection. An empty runner has no active published results; that is distinct from healthy collection.

Open a runner to inspect its fresh/expected results and links to unavailable, overdue or awaiting measurements. The detail also links to configuration, intended coverage and monitoring-loss incidents. Following a result list or investigation preserves a route back to the runner. Source publication and execution context remain distinct from monitored targets and environments.

Execution and upload information is the last reported snapshot. It can predate the latest controller contact; it does not advance between reports. A buffered queue can be transient. Cumulative dropped reports and recorded diagnostics can survive recovery, so they are not used to declare a current outage. Identity, session and raw bounded status remain available in secondary disclosures. Copyable agent prompts include bounded context for investigation and deployment planning.

## Inspect a notification

The dedicated notification inventory defaults to outstanding delivery. Exhausted automatic retries appear first, followed by retrying, queued and in-progress work, with oldest first within each state. The status filter includes receiver acceptance, policy suppression and superseded history. Installation-wide counters remain complete across pages. A held failure notification states whether acknowledgement or maintenance applies; holding delivery does not resolve an incident.

Open a notification to inspect its original receiver, incident or result, controls, latest response and bounded attempt history. The exact detail remains available when the notification changes status and no longer matches the originating list filter. Returning to the list restores that filter and page, clamped if its last page disappeared. Reconnecting preserves the selected list page and unsent retry reason without submitting it.

Manual retry requires a reason and reuses the original immutable notification and destination through the existing delivery policy. Failure delivery still respects acknowledgement and maintenance. Receiver acceptance is transport evidence: SMTP acceptance does not prove inbox delivery or that a person read the message; webhook HTTP acceptance does not establish that a downstream workflow posted a card. Configure [email](EMAIL-NOTIFICATIONS.md) or [webhooks and Teams](WEBHOOK-NOTIFICATIONS.md) on the controller. Lost replies can cause duplicate delivery. These views change inspection, not notification ownership, retry budgets or execution semantics.

### Routine summary delivery

For [opt-in Routine batching](NOTIFICATION-PROJECT.md#routine-batching), open the notification panel or full page to inspect each attempt. **Routine summary** means the attempt was included in a shared call. Event history identifies these attempts with `via: "burst"`. A later individual retry has its own result. A webhook acceptance without a recorded HTTP status is shown as **Accepted**. Email attempts identify the SMTP relay.

**Routine batching history** appears on the notification panel and full page for retained collection members. Compare first eligibility and the planned collection deadline with the actual join and seal. A window can fill early or split to fit a destination. A message that leaves before sealing does not inherit its peers’ later delivery results. The attempt list shows which calls actually started.

Job pickup shows elapsed time from the scheduled time of the execution that admitted the summary. Rescheduling can change that starting point. This interval includes scheduling delays and is not a measurement of worker execution or total time spent in the queue. Missing historical timestamps are omitted.

After a controller crash, messages can arrive individually if Mondek cannot safely finish grouping them in time. Existing delivery limits still apply. After a failed or unconfirmed summary, check the collection outcome and individual attempts separately. A remaining backoff sets a lower bound on retry timing. Delivery controls can delay it further. Late acceptance can arrive after fallback started. A duplicate warning applies to the summary as a whole and does not prove that this message was delivered twice. Incident closure describes the monitored condition and does not confirm delivery of a recovery.

A **Batching warning** means that even a summary containing only this message exceeded a size limit. Mondek selected individual delivery using the original job. Check the delivery status for the outcome. Ordinary single messages and successful splits do not trigger this warning. The warning stays on the message and sends no separate operator alert.

## Flapping settings

Open **Notifications → Flapping settings** to choose one policy for individual results across the installation. Changes apply to subsequent notification decisions. Existing jobs retain their immutable message and destination. The controller tracks stability for every result, including contributors to shared conditions. A single contributor cannot silence a shared condition or a monitoring-loss notification. Those retain their independent delivery rules.

| Policy | Delivery behavior |
| --- | --- |
| **Suppress repeats** (default) | Announce the start and end. Suppress repeated failures covered by accepted severity and subsequent recoveries. Send escalations and new material impacts. |
| **Notify** | Announce the start and end and continue ordinary notifications. |
| **Observe** | Show stability in Checks and keep ordinary delivery. If an already suppressed incident stabilizes while still unhealthy, announce that outstanding failure. |

All three policies keep one individual incident through temporary OK readings while flapping, even with delivery disabled. [Acknowledgements](ACKNOWLEDGEMENTS.md#temporary-recovery-during-flapping) stay with that incident. Only fresh qualified evidence can establish a stable recovery. Elapsed time, stale readings and replay cannot close it. Detection alone never opens an incident or reopens closed history.

With **Notify** or **Observe**, a temporary recovery can still notify after an attempted failure. The next qualified failure is an update on the same incident. With **Suppress repeats**, a suppressed recovery leaves the earlier failure eligible for a final recovery notice. A stability announcement can carry the final outcome.

For example, after a receiver accepts **Flapping detected · Warning**, another Warning following a brief OK is suppressed. A Critical still goes through. When the result stabilizes, **Flapping ended** reports its qualified health, which can still be Critical. Receiver errors and ambiguous attempts do not count as acceptance. When flapping starts on recovery, the controller can use a failure accepted for that incident to avoid repeating the same alert. When a boundary coincides with a notification, one message carries both. Delivery still respects existing controls. Flapping messages are delivered individually so a case batch cannot lose the stability information.

Measurements and incident history continue throughout suppression. Choose **Suppressed** in the notification status filter to find deliberately withheld repeats and recoveries. Open a row for its reason and episode count. These decisions are final and consume no attempts or retry budget. **Superseded** covers obsolete work and native notifications covered by exact case batches. Temporary maintenance or acknowledgement holds remain outstanding. A result can show flapping even when [failure sustain](OUTPUT-SUSTAIN-DESIGN.md) prevents an incident. Notification boundaries wait for qualified evidence and require an incident to reference.

### Detection rules

The controller evaluates newly admitted fresh measurements with advancing original source times. It ignores replay, historical reports and retained verdicts. Either rule can start flapping. Both must clear before it ends, with at least two consecutive fresh readings agreeing on health. Collection gaps interrupt the rapid window. A gap or elapsed time alone cannot establish stability.

- **Rapid changes** start when at least 40% of adjacent readings change health across the latest 10 to 20 continuous measurements, including Warning to Critical. The rule clears below 20% with at least 10 readings.
- **Recurring failures** start at three distinct failures in the trailing source hour and clear at one or fewer. An initial unhealthy reading counts once. Further failures require an intervening OK. The latest 64 starts are retained, so high counts are lower bounds.

See [result stability](RESULT-DETAIL.md#stability) for timelines and recent events.

## Notification worker capacity

A sole active destination retains four delivery slots. With several active destinations each has two slots. Legacy mode shares two separate slots across earlier destinations, including mail queued for a previous recipient through the current relay. In [file mode](NOTIFICATION-DESTINATIONS.md), each listed inactive destination has a separate two-slot queue ready for future closures. Only explicitly listed mailboxes can receive mail. Paused or unavailable deliveries share one slot. Case reconciliation has its own slot so an expired acknowledgement can end even during a backlog of blocked deliveries. Existing holds, retry budgets and transport expiry still apply. Restored destinations return to delivery queues on restart. A busy receiver can delay its own later notifications, and legacy historical destinations share capacity with each other.

These limits apply per controller. Stop the old instance before restarting with changed settings. See [queue handover](UPGRADING.md#notification-queue-handover).

## Turn delivery off

Set `MONDEK_NOTIFICATION_ADAPTER=off` in the controller environment and recreate or restart it. For the packaged Compose recipe, set it in the environment Compose uses to interpolate `compose.yaml` (normally the installation's `.env`). The controller can start with delivery off without SMTP settings or a webhook secret. During startup it checks any supplied transport settings independently. Missing or invalid settings do not block startup while off. If a previously unavailable destination is restored and observed before its deadline, the worker clears that deadline without sending. Measurements, incident tracking and delivery history remain available.

While off, the controller suppresses new native notifications, including recovery events, and blocks manual retry. Existing eligible native work and outstanding case terminal work can resume when a delivery adapter is enabled again, subject to their original destinations, retry budgets and eligibility. A frozen case failure batch keeps its original handover deadline. If it expires, eligible native work resumes independently when delivery is enabled. An already admitted attempt can finish if its worker is still running. Pausing work does not spend a delivery attempt or extend its deadline.

A shared condition still active after re-enabling delivery can request notification when its supporting membership, severity or impacts change. The notification uses the evidence available at that reconciliation.

## URLs and verification

The inventories are `/runners` and `/notifications`. A row opens its typed investigation over the current host; direct details also have `/runners/:id` and `/notifications/:id` with `/full` for dedicated pages. Their canonical bodies and controls are shared. Browser URLs may change during this experimental phase; obsolete fragment or query redirects are not retained.

Read-only API endpoints mirror these inventories and exact details at `/api/v1/runners`, `/api/v1/runners/:id`, `/api/v1/notifications` and `/api/v1/notifications/:id`. Runner lists now return pages (25 by default, maximum 50) with complete counts, rather than an unpaged first-100 subset. Follow `page` and `page_size`; collection and contact have separate fields. Runner telemetry is an allowlisted, bounded projection. Missing details return HTTP 404.

Start the local installation with `devenv shell -- mondek start`. Run `devenv shell -- python3 tests/browser/run.py --suite fleet` for twelve live Python runners, collection and transport failure/recovery, process restart, reconnect, paginated navigation and actual local notification failure/retry. Additional runners publish and measure in bounded batches before stopping, creating fifty runners with real measurement history: twelve live observers and thirty-eight overdue observers. Every runner has an independent state journal in one supervised test container. This verifies operator flows with fifty runners and operation with twelve live runners. Recovery with fifty concurrent runners and production capacity are not established. See [the acceptance guide](../tests/e2e/README.md).

## Notification ownership

[File mode](NOTIFICATION-DESTINATIONS.md) can select multiple destinations for one audience. A notification obligation identifies one event, recipient, destination and purpose. Its first occurrence supplies the obligation ID. Each immutable message version has its own occurrence ID. Before dispatch, an unattempted shared fact may need [new evidence](GROUPED-INCIDENTS.md) and an unsent monitoring notice may need an updated list of interruptions. The existing job and remaining budget follow that version. Attempts always reference the exact message admitted. Changing the active destination does not transfer a receipt. A mailbox is identified by its address, a configured webhook by its ID and URL fingerprint, and a development callback by its local URL. Credentials stay in runtime configuration. Keep old destination settings available until outstanding deliveries finish. A missing or repointed webhook cannot receive the old message.

An individual failure belongs to its incident and attention revision. Flapping boundaries also identify the stream episode, which can span older closed incidents. Each destination tracks its own pending start, revision, accepted severity, impact keys and suppression count. A boundary waiting for health qualification keeps the destination selected when the boundary was detected. If a failure opens or changes when health qualifies, each currently active destination also receives that failure. When the destinations match, one notice covers both. Changing destinations alone does not send a boundary to the replacement. Result notification explanations follow each active destination, while the history still includes earlier destinations. An incident supplies the historical evidence for a boundary. A shared condition requests each live fact once per recipient. Each [monitoring interruption](MONITORING-LOSS.md#restoration-and-withdrawal) has its own ID. Each message records which interruptions it includes and which later joined its delivery scope at that destination. [Exact batches](EXACT-BATCH-DELIVERY.md) retain independent attempt and terminal ownership.

For example, A accepts a warning, then B attempts an update and times out. During flapping only A can suppress another equivalent warning. If the operator switches to C before recovery, A and B still own their respective outstanding recovery notices. C inherits neither receipt. A temporary OK ends a cycle. When the policy announces stability, that notice goes to the destinations that attempted delivery during the episode, including recipients of updates and temporary OKs. A stable failure also goes to the destination selected for the boundary, even when it had no prior attempt. Mondek creates one notice per destination for that boundary. Delivery retries can still occur. Observe still omits a duplicate OK when the temporary recovery already arrived. Restart preserves the decision through the stored attempts, occurrence snapshots and episode state. The installation delivery switch still controls creation of new work.
