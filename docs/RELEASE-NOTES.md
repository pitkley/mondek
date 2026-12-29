# Mondek 0.0.20

Controller and SDK versions are both `0.0.20`, with Git tag `v0.0.20` and controller image tag `0.0.20`. Run matching controller and SDK versions. Upgrading alone leaves timed batching off.

## Batch Routine notifications by host

A server restart can now produce one summary for several failing services. [Map targets to a host and choose a collection window](NOTIFICATION-PROJECT.md#routine-batching) on a Routine health route. Preview and apply the project through the operator API. Each recipient and destination receives only the messages it is authorized to see. Immediate alerts bypass the window. Failures and recoveries are collected separately.

Check receiver compatibility before enabling summaries. Custom webhook templates continue to receive individual messages. Notification history shows collection delays and individual fallbacks. After a crash or sustained contention, messages can go out individually within existing delivery limits.

[Removing batching](NOTIFICATION-CUTOVER.md#turn-routine-batching-on-or-off) lets waiting windows drain. Avoid unrelated routing edits during a widespread outage because recoveries for incidents opened under an earlier revision can arrive individually.

## Upgrading from 0.0.19

Back up PostgreSQL, runner state and the matching destination configuration. Stop old controllers and workers and [check pending receipts](UPGRADING.md#check-a-stopped-0019-database) before starting the new controller. Resolve any findings before migrating. Allow time for [delivery history scans and schema changes](UPGRADING.md#routine-collection-after-0019). Verify health and outstanding deliveries before changing routing. A binary rollback requires the matching backup. Reconcile deliveries since the backup before resuming notifications.
