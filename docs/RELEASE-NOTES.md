# Unreleased

Mondek detects rapid health changes and recurring failures. **Suppress repeats** is enabled by default for individual results, including upgraded installations. Review [notification behavior](RUNNERS-AND-NOTIFICATIONS.md#flapping-settings) and [startup migrations](UPGRADING.md#flapping-detection-and-delivery). Checks and Overview now highlight flapping even during healthy intervals.

**Suppressed** is now a separate terminal notification status in the UI and API. Update clients that enumerate statuses or calculate outstanding work. The startup migration reclassifies only explicitly recorded, unattempted flapping suppressions. [Result detail](RESULT-DETAIL.md#notification-behavior) explains current controls, links to recorded decisions and brings measurements, incidents and delivery attempts together in a filterable investigation timeline.

# Mondek 0.0.14

Controller and SDK versions are both `0.0.14`, with Git tag `v0.0.14` and controller image tag `0.0.14`. Mondek remains experimental. Run matching controller and SDK versions.

## Retention reliability

- Retention runs independently of the monitoring and notification tick. A timed-out cleanup step rolls back and retries with backoff. Committed steps stay durable, and terminal parents and their dependent history still expire together.
- Observation cleanup uses the receipt-time and ID index and checks protected evidence again before each delete. Smaller write transactions reduce contention with runner control, consumer state and observation requests during catch-up. [Retention policy and measurements](RETENTION.md)

## Gateway documentation

- A disposable Envoy Gateway example exercises browser SSO and delegated OAuth for read-only MCP. [Envoy Gateway setup](ENVOY-OPERATOR-MCP.md)

## Dependency security

- The controller updates Phoenix LiveView to 1.2.16. [CVE-2026-144442](https://osv.dev/vulnerability/EEF-CVE-2026-144442)

## Upgrading

Back up PostgreSQL and the complete runner state directories before updating both components. Existing retention settings still apply. The schema and configuration requirements are unchanged from 0.0.13. [Upgrade guidance](UPGRADING.md#0014-retention-reliability)
