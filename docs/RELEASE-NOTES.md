# Unreleased

Individual incidents now keep their ID and [acknowledgement](ACKNOWLEDGEMENTS.md#temporary-recovery-during-flapping) across temporary recoveries during flapping. Overview and Incidents distinguish a healthy reading from the last failure. Existing closed incidents stay closed. API clients should handle the new [temporary recovery event](HTTP-API.md) and renewed failures on the same ID. Flapping continuity requires no schema or SDK changes.

New [monitoring-loss acknowledgements](MONITORING-LOSS.md#acknowledgement-and-maintenance) cover all current interruptions by default. **Change scope** offers individual selection or whole-incident coverage. Existing acknowledgements retain their previous scope through the [startup migration](UPGRADING.md).

# Mondek 0.0.15

Controller and SDK versions are both `0.0.15`, with Git tag `v0.0.15` and controller image tag `0.0.15`. Mondek remains experimental. Run matching controller and SDK versions.

## Flapping and notification delivery

Mondek detects rapid health changes and recurring failures. Checks and Overview highlight flapping even during healthy intervals. **Suppress repeats** is enabled by default for individual results, including upgraded installations. A new Critical can still alert after an accepted Warning. Choose **Observe** in [Flapping settings](RUNNERS-AND-NOTIFICATIONS.md#flapping-settings) to keep ordinary delivery.

## Investigating a result

[Result detail](RESULT-DETAIL.md#notification-behavior) explains active holds, suppression and retries alongside recorded delivery decisions. The filterable timeline connects measurements, incidents, flapping boundaries, controls and delivery attempts across incidents.

## Controller dependencies

The controller updates Phoenix to 1.8.18, Mint to 1.12.0 and HPAX to 1.1.1 to address Hex security advisories.

## Upgrading

Back up PostgreSQL and complete runner state directories before updating both components. Allow time for startup migrations to rebuild notification indexes. **Suppressed** is now a separate terminal status in the UI and API. Update clients that enumerate statuses or calculate outstanding work. Only explicitly recorded, unattempted flapping suppressions qualify for reclassification. [Upgrade guidance](UPGRADING.md#0015-flapping-detection-and-delivery)
