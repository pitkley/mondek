# Notification routing cutover rehearsal

**Independent review is still required.** There is no deployment switch for first activation. Use an isolated test controller, disposable PostgreSQL and loopback receivers. The test harness opens the internal gate. Ordinary deployments keep the existing file or legacy selection and require no project. A persisted live revision continues to protect its recipients on restart. Never edit the policy pointer directly.

## Review and apply

1. Back up PostgreSQL and matching configuration and follow the [upgrade procedure](UPGRADING.md#guarded-routing-rehearsal). Stop older controllers before migration. Keep historical receivers available until their obligations settle.
2. Run [preview](NOTIFICATION-PROJECT.md) and check the operator path, missing and changed endpoint identities, uncovered outputs, intentional exclusions, Immediate misses, pending work and proposed queue changes. Validate file checks the mounted file against persisted endpoint identities, including the operator. File activation and project activation have separate revisions.
3. For a mixed change, commit the required recipient denials first. Review again against the resulting state. Adding Immediate eligibility requires spare transaction capacity and a verified producer drain. A timeout leaves new grants inactive and committed restrictions intact. Refresh the preview before retrying.
4. Apply the reviewed revision. Observe recipient totals, separate recovery receipts, routing issues and degraded capacity on Notifications. Check the actual loopback receivers. A successful admission precedes transport and a failed or ambiguous call can be repeated.
5. Before removal, review the file selection that would resume. Resolve open coverage and settle outstanding routed obligations. Re-review on drift. Removal retains historical evidence and previous endpoint ownership. A binary rollback requires the matching backup.

## Operator API

Use authenticated POSTs under `/api/v1/notification-project`. All operators retain shared visibility. Keep [request bodies](../contracts/http/v1/openapi.json) and review responses private.

| Operation | Inputs and effect |
| --- | --- |
| `preview` → `apply` | Submit the same manifest, revision and review token. Apply activates the selection for new events. |
| `deny` | Supply a stable request UUID, recipient and scope. Denial takes effect independently of a later grant. |
| `review-restore` → `restore` | Review a denial by ID, then supply that ID and token to cancel it. |
| `review-replacement` → `replace` | Review the occurrence ID and warning before confirming with a token. Both versions may arrive. |
| `review-release` → `release` | Select a missed event ID, fact, recipient and destination. Submit those fields again with the returned token within five minutes. Check the outcome. A reservation still requires admission. |
| `review-removal` → `remove` | Review with an empty object, then confirm the revision and token. |

An unqueued miss survives a new grant or restored destination. Review each desired endpoint separately from the preview's missed list. A changed acknowledgement can invalidate confirmation. Held work with an existing obligation follows its own eligibility checks. A delivery pause preserves the obligation.

The routing health scan coalesces inventory issues for 30 seconds. Changed sets normally wait at least an hour between accepted summaries. A previously unseen Immediate issue can shorten the wait. Fifteen clear minutes reset the episode. The summary contains a count and the fixed operator path `/notifications`. Check the controller directly if the operator path is unavailable. An inventory over the 5,000-scope review limit produces a capacity issue. This scan does not diagnose every individual transport or rendering failure.

## Verification boundary

The automatic worker sends individual authorized projections. The [exact group admission path](NOTIFICATION-COMPARISON.md#isolated-receiver-qualification) is still exercised separately. Verify automatic exact-case and monitoring grouping before exposing a production switch. Routine time-window batching is later work. Review [capacity measurements](NOTIFICATION-CAPACITY.md#routed-delivery-rehearsal), disclosure and credit ownership, contention, populated upgrades and receiver evidence before cutover.
