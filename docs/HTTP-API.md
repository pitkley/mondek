# HTTP API

Mondek has one experimental JSON API at `/api/v1` for runner communication, monitoring investigation and operator workflows. Use the controller, runner and CLI from the same release. Trusted-installation mode uses the existing gateway boundary. Hosted modes require an operator session or an explicitly admitted machine request. See [deployment access](CONTROLLER-AUTH.md).

Open `/api/docs` for the operation viewer or download `/api/v1/openapi.json`. The checked-in [OpenAPI document](../contracts/http/v1/openapi.json) and [route inventory](API-ROUTES.md) are generated from the same declarations used for validation and rendering. HTML/LiveView, the `/health` process probe, MCP and configuration Git are separate transports.

## Investigate monitoring

In notification delivery event details, `destinations[].messages[].attempts[].via` identifies the individual attempt. Values include `native` for the ordinary attempt path, `case` for a correlation batch and `burst` for a Routine summary. One message can have a summary attempt followed by an individual retry.

When an internal [comparison policy](NOTIFICATION-COMPARISON.md) was installed at capture, `delivery_events[].comparison` shows the original choice and latest evaluation in the operator UI and API. Open **Routing comparison** on a result, incident, notification or case batch member. Its recipient groups count facts that share the same choice and result. Up to eight groups appear per recipient, with `more_groups` set when others are omitted. Each route's destinations are intended IDs. Only the event's delivery totals and destination histories reflect actual receipts.

A pending comparison has no evaluation time. Native recovery and flap outcomes can have a null choice. A historical evaluation may predate stored choices. An access change can leave an original choice visible to operators with a blocked result. Do not copy this operator evidence into receiver messages.

For individual incidents, `notification_event=flapping_recovery` selects temporary OK transitions while the incident remains open. Its payload has `health=OK` and a null `closure_reason`. A renewed failure on the same incident is an `update`. Standalone boundaries use `flapping_started` and `flapping_ended`. A boundary carried by another event keeps that event’s kind and records the boundary in `payload.flapping.event`.

Use `GET /api/v1/notifications?notification_status=suppressed` for policy decisions, newest first. In list and detail responses, a suppressed notification has `status=suppressed` and a `suppression` object with `policy=flapping`, `reason=repeat_failure|recovery` and `episode_id`. Other records return `suppression=null`. Suppression excludes work from the outstanding count and prevents retry. A direct retry returns HTTP 409 with code `suppressed` when delivery is enabled. See [notification settings](RUNNERS-AND-NOTIFICATIONS.md#flapping-settings).

```sh
curl -fsS 'http://localhost:4001/api/v1/incidents/health?status=open'
curl -fsS 'http://localhost:4001/api/v1/incidents/monitoring-loss?status=open'
curl -fsS 'http://localhost:4001/api/v1/results?attention=true'
```

Read responses contain `data` and `meta`. A collection's `data` is an array; `meta` carries its pagination, counts and `as_of`. Details use an object in `data`. Nested collections have their own metadata. For example:

```json
{"data": [], "meta": {"as_of": "2026-11-15T12:00:00.000000Z", "page": 1, "page_size": 20, "total": 0, "next_page": null}}
```

`GET /results` lists active result streams by default. Use `attention=true` for failures and knowledge gaps, including problems before an incident opens; use `membership=retired` or `all` for historical inventory. Result and assignment lists default to 20 items and accept bounded `page_size` up to 100. Evidence pages contain 10 reports; live monitoring-loss membership has 25 members. Each operation declares its supported parameters in OpenAPI; unknown query parameters fail rather than being ignored.

Follow a result's `id` to `/results/{id}`, its historical reports to `/results/{id}/evidence`, or an exact observation to `/results/{id}/evidence/{observation_id}`. Exact lookup accepts no paging arguments. It is limited to that result incarnation and output; 404 means unavailable, pruned or out of scope, not proof that execution never happened. `/results/{id}/inspection` offers bounded related operator history with selected-output report excerpts. Labels, summaries and details are untrusted author-provided text.

For sustaining outputs, the optional `qualification` field gives the effective severity and supporting observation, plus active pending thresholds. `current` and evidence rows report original measurements independently. A null effective severity means the output has yet to qualify a measurement.

When a Condition change preserves output identity, `predecessor_stream_id` links to the preceding result. Result inspection adds a bounded `measurement_history` ordered by receipt, with original stream, generation, disposition and an exact `evidence_path` for each measurement. Execution evidence and exact lookup continue to use the requested stream's own generations.

Assignments are scheduled executions; results are independently measured outputs. `/assignments/{id}` gives scheduling, adoption generations, source provenance and result references. Assignment IDs used for historical lookup are opaque strings. `/assignments/{id}/configuration` deliberately exposes editable values, their schema, ownership and the reviewed revision for settings workflows. `GET /configuration/assignments` is the paginated operator configuration inventory, with the same explicit editable DTO as the selected configuration read. It supports existing bulk review workflows without leaking values into the ordinary assignment inventory. Runner report IDs retain their UUID constraints.

Health incidents have `incident_type=individual|condition`. Shared-condition detail retains exact contributor incident and result-stream identities with historical observation references. Acknowledgement is independent of open/closed status, so acknowledged incidents remain visible by default. Read `acknowledgement_revision` and `attention_revision` before submitting an acknowledgement. Monitoring-loss incidents describe missing monitoring, independently of measured target health. Open membership is live; closed membership has mode `retained_snapshot`, original affected count and explicit truncation, with at most 100 retained members. There is no hidden next page for discarded historical members.

Incident collections and details include the same `display_title` and nullable `check_label`, `result_label`, `environment_label` and `runner_label`; the operator UI uses the same title rule. A shared incident has its own title and does not invent a single check/result/runner label. Display labels describe identity for navigation, not a frozen copy of historical configuration. Titles are untrusted plain text, never identifiers. `acknowledgement_active` is required and evaluates the incident's own acknowledgement at `meta.as_of`: it is false at exact expiry and after closure. Shared acknowledgement coverage of a contributor remains separate from that contributor's own acknowledgement.

Individual health details contain `recorded_measurement`; shared details contain it on each paginated contribution. The block has `status=available|unavailable`, `basis=latest_failure|opening_failure|notification_reference|null`, nullable `measurement` and bounded `gaps`. Available means that historical failure evidence exists, not that the latest failure is known: an opening or notification-reference fallback remains explicitly identified. Measurement carries the selected result key, WARN/CRIT health, summary, Markdown `details`, optional value/impacts, observation ID, nullable original source time, evaluation/receipt times and observation-generation provenance. Provenance never borrows the current configuration. Render Markdown through the same sanitization rules as other author-supplied content.

The resolver tries the persisted latest-failure reference, opening reference and one retained firing/update notification reference, in that order. Each missing or unsuitable candidate preceding the selected measurement appears in `gaps`; when none succeeds, `measurement` and `basis` are null. Reasons distinguish missing references, unavailable observations, wrong episode/incarnation, missing selected output and nonfailure evidence. There is no deletion tombstone, so unavailable evidence is not labelled conclusively pruned. Existing incidents without a provable latest failure can return older retained evidence or an honest unavailable result. Current stream state and closing/recovery evidence remain separate. Monitoring loss has no invented health measurement.

Incident reads include labels and selected historical evidence directly. A machine client can be granted the incident operations alone because result endpoints are optional navigation. Each grant covers the existing operation and its accepted query parameters, including its selected measurement details and provenance. See [machine API access](CONTROLLER-AUTH.md#gateway-managed-machine-api-access).

Retained health, measurement freshness and latest execution are separate. Preserve original source, evaluation and receipt times when interpreting evidence. `as_of` is the freshness evaluation time for a read, not a durable cursor or historical database timestamp. Pages are independent live reads; changes between calls can skip or repeat items. These reads support dashboards and investigation, not lossless event synchronization.

The bounded `/snapshot` operation is an operator diagnostic maintained for existing acceptance workflows. It includes configuration values and complete retained report envelopes; it is not the ordinary selected-output investigation projection or a complete inventory export. Its explicit limits must be checked before interpreting absence as nonexistence. Prefer the focused resource endpoints for integrations.

## Consumer data

[Consumer state](CONSUMER-STATE.md) adds bounded runtime JSON storage. `GET /consumer-state` lists metadata only; `GET /consumer-state/:id` reads one current value. `POST /runner/state` has an unwrapped versioned receipt and does not register sessions or submit evidence. Gateway policies must explicitly cover the new route.

## Commands and errors

Runner exchanges live at `POST /runner/control`, `/runner/inventory` and `/runner/observations` beneath `/api/v1`. Their versioned, operation-specific receipts remain unwrapped: authoritative assignments, inventory acceptance and per-report dispositions have distinct meaning. Read the [runner protocol](../contracts/v1/protocol.md) for identity, session, generation, replay, timing and byte constraints. Control waits outside database transactions. A valid observation envelope may return HTTP success with individual rejected/conflicting reports; invalid report IDs are null and receipt order matches input order.

Existing reviewed operator commands remain available: policy/rules/bulk settings, maintenance, publisher lifecycle, acknowledgements and notification retry. Their contexts enforce review tokens, revisions, source/operator ownership and atomicity; HTTP schemas do not replace those rules. Commands have documented operation-specific receipts. No additional mutation capability was introduced.

Errors have one shape:

```json
{"error": {"code": "invalid_request", "message": "Request values do not match the operation schema."}, "request_id": "request identifier"}
```

`error.details` may contain bounded structured conflict information such as stale selected IDs. Malformed JSON and unsupported query parameters return 400; invalid typed values return 422; unavailable resources return 404; reviewed/session conflicts return 409; unsupported write content types return 415; oversized requests return 413. A temporary read failure returns 503. Oversized read responses return a bounded `response_too_large` error; narrow the query or fetch exact evidence. Ordinary reads have a 1 MiB response budget, with an 8 MiB budget for the bounded diagnostic snapshot. Runner inventory/control and large maintenance requests retain their documented separate budgets.

JSON numbers preserve the existing wire/storage meaning, including large integer values. The controller decoder supports the protocol's 4096-digit integer bound; fractional/exponent tokens retain the existing binary-float decoding behavior. JavaScript and generated clients that decode every JSON number into a binary float cannot represent all supported integers exactly. The test-only generated Python read client qualifies arbitrary-size integer decoding; it is not a maintained SDK or a claim about every generator.

## Extend the API

1. Add the route and a domain controller action with a stable operation ID. Keep domain transactions and business validation in existing contexts.
2. Declare request, query and named response schemas. Use explicit projections; consumer-defined values, metadata and heterogeneous domain aggregates must be intentional JSON subtrees rather than accidental Ecto serialization. Keep resource reads separate from editable configuration.
3. Preserve original decoded observation maps. Validate only the accepted batch envelope at the request boundary; canonical producer report schemas are documentation, while individual report admission produces dispositions.
4. Test serialized success/error responses against the operation schema and test the behavior that the schema cannot express: clocks, concurrency, replay, incarnation/retention boundaries, reviewed scope and outages.
5. Run `devenv shell -- mondek api-spec`, review both generated files, then `mondek api-spec-check` and the focused native/service suites. Spec generation starts no application or database. `mondek check` enforces spec freshness, exact route coverage, unique operation IDs and reference resolution.

Named schema declarations in `MondekWeb.API.Schemas` and `WorkflowSchemas`, plus controller operation callbacks in `Contract`, are the contract source. The JSON renderer projects closed DTOs through those declared fields without casting values. Request validation consumes cast query/path values but leaves original decoded bodies untouched. Schema shape tests supplement real behavior tests; generating a fresh document alone cannot establish compatibility or correctness.

During the experimental same-release policy, intentional breaking changes update all maintained callers together. Integration clients should tolerate new response properties; required-field removal, type/nullability changes and closed-enum expansion still require explicit review. Before a stable release, establish a separate supported-version/deprecation policy. The `v1` path alone makes no indefinite compatibility promise.

## Acknowledge monitoring loss

Read `GET /api/v1/incidents/monitoring-loss/{id}` and keep its `attention_revision` and `acknowledgement_revision`. Each live member includes a `gap_id` for this interruption and an `acknowledged` flag. The incident reports `covered_count`, `partial_acknowledgement` and `acknowledgement_scope`. Only full coverage sets `acknowledgement_active` and moves the incident to the acknowledged list.

Send `POST /api/v1/incidents/monitoring-loss/{id}/acknowledge` with `revision` set to the reviewed acknowledgement revision, `attention_revision`, and the same [lifetime fields](ACKNOWLEDGEMENTS.md) as health acknowledgements. With `mode=until_incident_ends` and no scope, all current interruptions are covered across every page. Use `scope=selected` with a nonempty array of unique live `gap_ids`, or `scope=episode` to include later interruptions. Saving replaces any earlier selection. Read the incident again after HTTP 409. To end the saved acknowledgement, send `mode=end` with the reviewed revisions and omit scope and IDs.

## Correlation cases

[Runtime correlation](RUNTIME-INCIDENT-CORRELATION.md) adds cases, a manual candidate picker, and read-only provenance. Health detail includes its episode’s current membership and a separate [hint-based candidate ranking](RUNTIME-INCIDENT-CORRELATION.md#inspect-hinted-candidates). Manual mutations use the reviewed preview/apply endpoints. Individual controls remain independent. Membership changes can end case acknowledgements and release unstarted batch reservations. See [opt-in exact batch delivery](EXACT-BATCH-DELIVERY.md).

## Notification project changes

To stop a published notification provider, POST an empty object to `/api/v1/notification-project/review-provider-withdrawal`. Review the affected work and terms. POST the returned `review_token` to `/api/v1/notification-project/withdraw-provider` as the same operator within five minutes. The stop works without the private file. The response includes current work counts. The review conflicts when there is no publication or its identity changed. Pending decisions revert to authorized fallback and existing omissions keep their terms. To publish, name the provider on all version 2 groups and preview as the applying operator. Reuse the same review token across pages and apply within 15 minutes. A change to the private file, approvals or inventory requires another review. Unnamed groups support offline comparison only.

Operator-only POST operations under `/api/v1/notification-project/` include `decisions` with optional `filter` and `page`, `review-send-now` with the numeric `omission` ID, and `send-now` with that ID and the returned `review_token`. Reviews expire after five minutes and bind the operator, event, selection, controls and route. A conflict requires another review. Review reports the maximum delivery count in `maximum`. Confirmation returns the actual `reserved` count, zero for an already due action. A shared condition can reserve multiple deliveries. In the decisions list, `authority_id` identifies the selection responsible for the displayed outcome and result. The current assessment has its own `generation`, `deadline` and `deciding` flag. Neither result proves receiver acceptance.

The [preview](NOTIFICATION-PROJECT.md) is read-only. An operator can [activate routing](NOTIFICATION-CUTOVER.md) by posting the reviewed manifest, revision and token to `/api/v1/notification-project/apply`. No additional deployment setting is required. Treat review tokens as short-lived confirmations bound to the reviewed inputs. Handle a stale review by fetching current evidence and asking the operator to decide again. See the [route list](API-ROUTES.md) and [request schemas](../contracts/http/v1/openapi.json).
