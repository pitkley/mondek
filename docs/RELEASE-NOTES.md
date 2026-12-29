# Mondek 0.0.21

Controller and SDK versions are both `0.0.21`, with Git tag `v0.0.21` and controller image tag `0.0.21`.

## Upcoming upgrade after 0.0.21

Back up every stopped runner journal before upgrading, including runners without output context. The new journal format prevents older runners from consuming queued reports on the wrong path. See the [rollback instructions](UPGRADING.md#output-context-after-0021).

## Choose how quickly a check needs attention

A backup failure can be Critical and still wait for email. A warning about the last available failover node can need an immediate page. [Declare urgency in Python](SDK.md#a-first-check) with `@check(..., urgency=Urgency(warn="routine", crit="immediate"))`. Individual outputs can override either level. Omitted levels inherit existing policy.

Controller overrides take precedence. [Preview the routing project](NOTIFICATION-PROJECT.md) to check which destinations will receive each alert and whether a new configuration is still awaiting authorization. Delivery details show the winning preference. Immediate alerts bypass batching. Routine alerts group only on routes configured for batching. Existing checks without declarations keep their current routing.

## Upgrading from 0.0.20

Back up the controller database, configuration and stopped runner journals together. Upgrade the controller first and allow `POST /api/v1/runner/inventory/urgency-v1` through the [gateway](CONTROLLER-AUTH.md). Upgrade runners without adding declarations and verify fresh results first. An older controller can reject the entire declared inventory, and an incompatible saved snapshot can stop collection for that source.

Prefer a controller override for timing-only changes. Editing a source can restart pending sustain timers for sibling checks and end acknowledgements on recovery. Review the [upgrade and rollback guidance](UPGRADING.md#source-urgency-after-0020) before deployment. Restoring an older database can repeat notifications accepted since the backup.
