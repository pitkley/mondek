# Mondek 0.0.18

Controller and SDK versions are both `0.0.18`, with Git tag `v0.0.18` and controller image tag `0.0.18`. Run matching controller and SDK versions. Existing checks and single-receiver settings need no changes.

## Send notifications to multiple destinations

A [private configuration file](NOTIFICATION-DESTINATIONS.md) can select up to sixteen SMTP and webhook destinations for one audience. Each destination has independent delivery capacity, retries and recovery history. Adding a receiver does not replay earlier alerts. A single acknowledgement still covers the incident.

Open **Notifications → Destination tests** to validate the mounted file without applying it or sending anything. You can also confirm a synthetic test to one running destination before making it active. Test sends are rate limited, audited and unavailable while delivery is paused.

## Inspect partial delivery

Notification, incident and result views show how many intended receivers accepted each event. Expand a notification to inspect individual attempts, remaining budget and the next action. Prior coverage and skipped receivers appear separately. Older notifications with unknown intent have no delivery ratio.

## Scheduling and recovery

Held work is rechecked independently of monitoring ticks. If a destination disappears, Mondek preserves its original address and retry budget while waiting for restoration. **Blocked messages expire after seven days by default.** Set `MONDEK_TRANSPORT_HOLD_SECONDS` before upgrading to choose another timeout. Expired failures stay visible while the incident remains open.

New interruptions can trigger a fresh notice after an earlier monitoring alert exhausts its retries. When a scoped acknowledgement ends, repeated losses are grouped again.

## Upgrading from 0.0.17

Back up PostgreSQL, runner state and destination settings. Stop older controllers and workers before starting one upgraded controller. Allow time and disk space for the [notification history index rebuild and queue handover](UPGRADING.md#notification-queue-handover). Check `/health` and outstanding deliveries after startup. Keep earlier receivers configured while work drains. Restore the matching backup to downgrade.

The Python source distribution now uses POSIX pax archive headers for PyPI.
