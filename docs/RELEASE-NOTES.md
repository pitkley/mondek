# Mondek 0.0.17

Controller and SDK versions are both `0.0.17`, with Git tag `v0.0.17` and controller image tag `0.0.17`. Run matching controller and SDK versions. No check definition changes are required.

## Notification delivery across destination changes

Changing a destination no longer lets another receiver’s acceptance silence an alert. [Flapping notifications](RUNNERS-AND-NOTIFICATIONS.md) keep pending starts, suppression counts and new impacts separate for each destination. If a failure qualifies after a destination change, the active receiver gets the failure even when the previous receiver owns the deferred boundary.

Shared incidents can use another eligible contributor’s evidence before the first attempt. Retries keep the original message and budget. An accepted Critical batch also records the Warning it covered, preventing a duplicate alert.

## Monitoring loss

[Monitoring notices](MONITORING-LOSS.md) track each interruption through restoration. A delayed first message reflects the results still missing when delivery starts. After an acknowledgement splits the opening notice, new interruptions alert separately. Each destination receives a closing notice for the interruptions included in its attempted messages, even when the same result lost monitoring more than once.

## Controller dependencies

This release updates Phoenix LiveView to 1.2.18, Plug to 1.21.0 and Postgrex to 0.23.1 following Hex security advisories. Multipart forms still accept ordinary fields. Mondek rejects nonempty file uploads.

## Upgrading

Back up PostgreSQL and runner state. Stop older controllers and workers before starting one upgraded controller. Allow time and disk space for [notification backfill](UPGRADING.md#notification-obligations-and-message-versions) and [monitoring membership](UPGRADING.md#monitoring-interruption-membership). Keep previous destination settings available while outstanding work drains. Restore the backup to downgrade.

Export any detailed flapping history you need before upgrading. [Retention](RETENTION.md#flapping) compacts older unattempted suppression records on long-running incidents and keeps their counts.
