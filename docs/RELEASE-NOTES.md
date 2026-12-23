# Mondek 0.0.19

Controller and SDK versions are both `0.0.19`, with Git tag `v0.0.19` and controller image tag `0.0.19`. Run matching controller and SDK versions. Upgrading preserves your current notification selection.

## Route notifications by recipient and urgency

Use a [notification project](NOTIFICATION-PROJECT.md) to grant recipients access to specific outputs and choose destinations by urgency. A CRIT can go to a Routine inbox while another CRIT calls an Immediate receiver. Preview against current inventory and review missing destinations, exclusions and pending work. [Applying the reviewed project](NOTIFICATION-CUTOVER.md) through the operator API activates routing without an additional deployment setting.

Immediate notifications have reserved delivery capacity. A large monitoring outage can send an initial page followed by a summary. Routine monitoring interruptions are grouped per authorized recipient and destination. The controller now checks monitoring loss one runner at a time to reduce delays for other runners. See the [capacity measurements and limits](NOTIFICATION-CAPACITY.md#outages-with-the-periodic-loss-sweep).

## Upgrading from 0.0.18

Back up PostgreSQL, runner state and the matching destination configuration. Stop older controllers and workers before starting one upgraded controller. Allow time for the [schema and index changes](UPGRADING.md#notification-comparison-after-0018). Verify health and outstanding deliveries before changing routing. Keep prior receivers available for recoveries. To return to installation-wide delivery, review and remove the project. Downgrading the controller requires the matching backup.
