# Mondek 0.0.22

Controller and SDK versions are both `0.0.22`, with Git tag `v0.0.22` and controller image tag `0.0.22`.

## Upgrading from 0.0.21

**Back up PostgreSQL, configuration and every stopped runner journal together before upgrading.** Opening a journal upgrades it even for checks without output context. A 0.0.21 runner cannot reopen it. Upgrade the controller and [gateway routes](CONTROLLER-AUTH.md) first, then the runners. See the [upgrade and rollback instructions](UPGRADING.md#output-context-after-0021) before deployment.

## Give notification decisions more context

Checks can now [declare typed context per output](../runner/README.md#optional-output-context). For example, a backup check can report whether a verified restore point is available. The controller tracks freshness and changes separately from measured health.

Operators can [delegate a limited set of notification choices](NOTIFICATION-PROJECT.md#delegate-choices-with-version-2) to a reviewed provider, including OpenAI Decisions. Review which facts may leave the controller and which alternatives the provider may choose. Missing required evidence, an invalid reply or a timeout keeps the ordinary fallback. Existing projects continue to route directly unless configured for delegation.

## Avoid redundant pages for related incidents

An [approved dependency rule](RUNTIME-INCIDENT-CORRELATION.md#cover-later-children) can let a later child join a case after the parent has notified. Set `coverage_seconds` to zero for grouping alone or specify a positive window to hold a matching page temporarily. Each recipient needs a confirmed parent receipt covering the destination, severity and impacts. Notification detail shows the covering message and expiry. Existing rules keep their behavior.
