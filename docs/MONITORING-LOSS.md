# Notifications when monitoring breaks

Mondek distinguishes target health from the ability to measure it. Fresh Critical evidence is working monitoring of a failing target. Unknown, failed collection, missing output, overdue evidence and a runner that has not established measurements represent missing monitoring. The last confirmed target health remains visible and its incident stays independent.

## What opens an incident

- **Monitoring on a runner.**

  Sustained unavailable, stale or awaiting results produce one monitoring-loss incident for that runner, with a paged list of affected results and links to their measurement investigations. Missing control contact also contributes the runner's active results; this includes the case where uploads work but configuration/control contact does not. The group collects operator work and does not assert that all results have the same underlying cause. Empty or completely retired runners do not alert.

- **Declared results with no selected runner.**

  Concrete missing coverage produces one incident per source project. Stable source/check/output/environment/target identities survive inventory republishing. Unresolved templates, undeclared targets and unsupported catalogues do not invent expectations. Installing a runner does not resolve this incident until fresh measurements establish the declared coverage. The original coverage episode owns those gaps during adoption, avoiding a duplicate runner alert.

The controller persists each gap's start and grace deadline. Repeated failures, reason changes, configuration edits, replay and controller restart do not restart the timer. Every accepted observation is reduced in order, so a measured restoration followed by another collection failure in one upload starts a new grace period. Only admitted current evidence affects the lifecycle.

## Delays as configuration

Set these ordinary controller environment variables in `controller.env`, or declare them in Compose. They are not secrets. Restart the controller after changing them.

| Setting | Default | Meaning |
| --- | --- | --- |
| `MONDEK_MONITORING_LOSS_GRACE_SECONDS` | `120` | Continuous measurement/coverage gap before an incident opens. |
| `MONDEK_MONITORING_CONTACT_SECONDS` | `60` | Time without control/inventory contact before active results become contact gaps; the normal grace follows. |

Both accept whole seconds from 1 through 604800. Startup and configuration-adoption gaps get at least two check intervals plus the execution timeout, or the configured grace, whichever is longer. Freshness comes from each check's existing declared freshness interval; grace follows the detected freshness gap. Existing persisted deadlines retain the policy under which they began. The sweeper detects transitions once per second; it does not make domain checks run more often.

On upgrade, previously visible gaps become eligible to notify. For example, declaring home-network checks before installing their home runner produces one source coverage incident. Acknowledge that monitoring episode while arranging the runner, or withdraw the expectation in source when it is no longer intended.

## Acknowledgement and maintenance

Open the incident and click **Save acknowledgement**. The default covers every current interruption across all pages, with no scheduled expiry. Each interruption leaves the acknowledgement when monitoring returns or its expectation ends. New losses can alert, including another interruption of the same result after restoration. Health acknowledgements remain independent.

Open **Change scope** only if you want to choose individual results or cover the entire incident. **Selected results only** keeps your selection as you page through affected results. **Entire incident** also covers future interruptions on that runner or source while this incident remains open. Use this for a known outage affecting the whole scope. You can set an expiry for any option.

An incident with some uncovered results stays in **Unacknowledged**. The detail shows how many interruptions are covered and marks each acknowledged result. A replacement applies a single new selection, lifetime and note to this incident. To cover the remaining results, save the default replacement. If membership changed while you were editing, review the new membership before saving.

Each incident starts with one problem notification. After a current or selected acknowledgement, new interruptions detected together get a separate notification on the same incident. They cannot release the original held message. If a selection divides a queued notification before its first attempt, Mondek supersedes it and queues separate messages for the held and uncovered results. Once attempted, a notification keeps its original snapshot, destination and retry budget. A retry can still include previously reported members if any member of that notification remains eligible. Ending or expiring an acknowledgement resumes eligible work. Restoration produces at most one terminal notification per destination that had a problem delivery attempt. With one unchanged destination it includes the incident’s final membership. After a destination change each recipient gets its own last attempted batch and only matching closing evidence. The incident page retains the overall history.

Maintenance and valid deferrals continue to hold the results they cover. A notification remains held when every live member of that notification is covered by acknowledgement, maintenance or deferral. Collection continues throughout. The incident and the affected result’s notification explanation show acknowledgement coverage.

## Restoration and withdrawal

An established gap requires fresh evidence from the currently authorized generation and runner session, with source time newer than the gap. A heartbeat, replay, retained OK, old buffered sample or merely selecting a runner cannot establish restoration. Valid cached data can establish initial monitoring within the provisional startup grace, subject to the check's freshness contract. Restored monitoring may report WARN or CRIT; it makes no claim that the target is healthy.

Removing an affected check, target or publisher ends its expectation administratively. If withdrawal contributed to ending an episode, its terminal notification says Closed, not Monitoring restored. A terminal notification is created only if the problem notification had a delivery attempt; a completely unattempted transient remains historical without an unsolicited restoration message.

The existing durable notification queue provides local webhook or SMTP delivery, frozen payloads/destinations, attempts, bounded automatic retries and reasoned manual retry. Monitoring incidents and measured-health incidents share delivery inspection but keep separate ownership. Current membership is paged; notifications retain their initial snapshot and ended episodes retain their last affected membership, each bounded to 100 identities rather than a lifetime membership log. Email displays the first 20 with the full affected count. Retained referenced observations and maintenance history remain protected; completed history follows the existing 30-day cleanup once delivery is terminal.

## Independent controller detection

This controller cannot notify while it or its database is completely unavailable. An external observer must detect that case and deliver through an independent path. `/health` establishes HTTP availability only; it is not proof that observations, freshness sweeps or notifications are advancing. The operator has explicitly deferred this external observer; it is outside the active work queue. Do not interpret the new in-controller alerts as coverage of controller failure.

## Deferred output evaluation

An SDK check can use `defer("result-key", "Migration in progress", owner_check="migration", owner_output="progress")` from `mondek_runner`. The owner must be another check in the same source, runner and monitored environment. Its exact result needs a fresh admitted measurement for the current authorized generation and session. The result detail shows the requested owner and reason.

The deferred result retains its last confirmed measurement and qualified health. Deferral breaks a pending sustain interval and leaves the original collection-loss deadline in place. Pending loss notifications wait while each due member is covered by a valid deferral or maintenance. The hold ends after at most five minutes from the original gap, or earlier when the owner loses freshness, changes generation, is withdrawn, or loses runner contact. Replays and repeated deferral do not restart the deadline. Declared coverage that was already missing still requires a real measurement to establish restoration.

## Verification

Run `devenv shell -- python3 tests/browser/run.py --suite monitoring-loss` for real runner collection failures, grouped outages, local delivery failure/retry, acknowledgement, maintenance and measured restoration. Native PostgreSQL regressions cover grace boundaries, report ordering/replay, concurrency, source coverage adoption, retirement, bounded pagination and retention. See [the acceptance guide](../tests/e2e/README.md).
