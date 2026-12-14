# Mondek 0.0.16

Controller and SDK versions are both `0.0.16`, with Git tag `v0.0.16` and controller image tag `0.0.16`. Run matching controller and SDK versions.

## Flapping incident continuity

Individual incidents now keep their ID and [acknowledgement](ACKNOWLEDGEMENTS.md#temporary-recovery-during-flapping) across temporary recoveries during flapping. Overview and Incidents distinguish a healthy reading from the last failure. Existing closed incidents stay closed. API clients should handle the new [temporary recovery event](HTTP-API.md) and renewed failures on the same ID. Flapping continuity requires no schema or SDK changes.

## Monitoring-loss acknowledgements

New [monitoring-loss acknowledgements](MONITORING-LOSS.md#acknowledgement-and-maintenance) cover all current interruptions by default. **Change scope** offers individual selection or whole-incident coverage. Existing acknowledgements retain their previous scope through the [startup migration](UPGRADING.md#0016-incident-acknowledgements).

New interruptions can alert independently. If you acknowledge only some affected results, the incident remains in **Unacknowledged**. The [HTTP API](HTTP-API.md#acknowledge-monitoring-loss) exposes the reviewed scope and each interruption’s coverage.

## Upgrading

Back up PostgreSQL and each runner’s state before upgrading. No changes to check definitions are required.
