# Review notification routing against inventory

Preview an operator proposal against published outputs, monitoring-loss scopes and configured receivers. Preview sends nothing and leaves delivery unchanged. To activate a reviewed version 1 proposal, [apply the same manifest with its revision and review token](NOTIFICATION-CUTOVER.md#apply-a-preview). Until then the [destination file](NOTIFICATION-DESTINATIONS.md) or legacy settings determine delivery.

## Try a review

Use the [example request](../examples/notification-urgency/review.json) from a trusted operator environment. Set `MONDEK_URL` to the controller origin and use your usual [gateway authentication](CONTROLLER-AUTH.md). Keep private URLs, headers and credentials out of the manifest. The response is for operators and can contain inventory and incident identifiers.

```sh
curl --fail-with-body --json @examples/notification-urgency/review.json \
  "$MONDEK_URL/api/v1/notification-project/preview"
```

The example grants operations access to one installation's database outputs. The backup team can see only the restore output of one expanded check. A backup CRIT can wait for email. On the age output, the `no-restore-point` impact raises CRIT to Immediate. The ordinary urgent route then selects the operations pager. Runner and coverage loss have separate grants. Expect missing destinations and unmapped rows until you substitute your destination IDs and the exact selectors from your own inventory.

## Define the project

Put the complete version 1 proposal under `manifest`. Start with [urgency defaults and overrides](NOTIFICATION-URGENCY.md). The controller combines admitted source declarations with the proposed controller preferences. Use the offline simulator for hypothetical source declarations. Use distinct IDs across overrides, mappings and routes.

- Each `recipients` entry owns its `destinations`, names one owned `fallback` and may declare owned `interrupting` paths. Confirm that these paths can actually page a person. The recipient ID `default` is reserved for installation delivery. The controller checks identities privately using the destination file's alias rules. A destination can belong to only one recipient.
- Set `operator` to a recipient and one owned destination for installation issues. The preview reports local availability and an issue count. It sends no notice.
- Each `mappings` entry grants one recipient access. A health match requires `kind: health`, the runner installation UUID in `runner_id` and `source_id`. Narrow by `check_key` and then `output_key`. Grant each contributor independently, including each new installation publishing the same source. These identifiers are reported by trusted clients. A malicious trusted client could impersonate both identifiers.
- For loss, use `kind: runner` with `runner_id` or `kind: coverage` with `coverage_source_id`. Health mappings grant neither.
- Each route selects owned destinations within one recipient's grants. Match the kind and optionally its identifiers and `urgency` (`routine` or `immediate`). Health routes may also match `environment`, `target_kind`, `target_key`, `condition_namespace`, `condition_key` with its namespace, `severity` (WARN or CRIT), and `impact_key` qualified by source, check and output. Use an impact override to change urgency for all authorized recipients. An impact selector on a route only chooses a different destination within that urgency, for example a specialist mailbox. All comparisons are exact. A shared label, target or condition grants no access.
- Highest integer priority wins. A winning tie blocks, even when the overlap could first occur in future inventory. Unspecified urgency always takes the recipient fallback. Routine uses it when no route matches. Immediate requires a winning route with at least one interrupting destination. Set `protected` for direct delivery even on a Routine route.
- Review every unmapped scope. To deliberately exclude an entire scope, copy its `block_selector` into `intentional_blocks`. Output selectors require all four keys (`runner_id`, `source_id`, `check_key`, `output_key`) and survive a stream replacement or target change. Loss selectors use `runner:<installation UUID>` or `coverage:<source ID>`. This excludes every recipient for that scope. Stale exclusions appear in `unknown_blocks` and invalidate review.

## Read the result

Check `valid` even on HTTP 200. Compare `file_active` with `proposed_selection` (routes, fallbacks and operator destination). Actions use the running file. Compare `mounted_active`, `mounted_status` and `changed_destinations` before restarting. A changed URL or missing selected ID invalidates review. For a destination on a batch route, a change between raw JSON, Teams and custom rendering also invalidates review, even at the same URL. Align the running and mounted files before re-reviewing. A label change preserves identity. File mode is required for a valid proposal. Delivery pause is reported independently.

Each row covers one output or loss scope. Compare WARN and CRIT, the scenario without impact evidence and any observed or hypothetical impact keys separately. These are alternatives. `missed_immediate` counts blocked Immediate scenarios outside hypothetical impacts and intentional exclusions. It is not a historical page count. A warning highlights escalations that would drop Immediate urgency.

For an output, compare the action’s `preference.urgency` and `preference.origin` with `source_urgency.current`. It shows the admitted `check` and `output` declarations even when a controller override wins. An empty object means no admitted declarations. Preview and routing health use the authorized generation. Before the first authorization of an output, including a replacement target, they use the desired generation and show a null `authorized_generation` for that output. If `pending` is true, compare `authorized_generation` and `desired_generation` and check `source_urgency.desired` for changes. A failed preparation leaves the change pending. After authorization, check again for newly blocked Immediate routes.

Only a direct action has an allowed `evidence_scope`. Keep the surrounding operator diagnostics, other contributors, shared counts and case labels out of recipient content. `open` identifies current incidents and case membership for operator comparison. `exact_case_eligible` describes whether the policy permits later grouping. Unspecified health actions keep exact case eligibility at the recipient fallback and cannot join timed bursts. Immediate, protected, blocked and loss actions bypass exact cases. No grouping or rendering runs here. Held actions send nothing. Recovery destinations assume the corresponding action was attempted and disclosure remains allowed. `existing_work` lists current outstanding attempts, controls and retry times independently of these scenarios.

| Rule status | Meaning |
| --- | --- |
| `no_inventory` | Check the selectors for typos or a removed publisher. A future rule can stay. |
| `no_authorized_match` | Inventory matches but this recipient has no matching grant. |
| `pending_impact` | No matching impact is currently observed. Inspect the hypothetical action. |
| `inactive` | No evaluated scenario used this route as a candidate. |
| `lower_priority` | A stronger rule won. |
| `matched` / `tie` | The mapping matched, the rule won, or winners tied. |

Use top-level `page` and `work_page` starting at 1 for ten items each. Totals and rule diagnostics cover the whole inventory. Repeat the same manifest with the returned `review_token` to check consistency across pages. HTTP 409 means the proposal, inventory or configuration changed, or the 15-minute token expired. Start again without the token. Open incidents, acknowledgements, observed impacts, rule status and work pages update live. They can change between requests without invalidating the token. Adding a published scope or changing a routing selector requires a fresh review. The token also binds both generation numbers and the admission state and declarations for each. Even a parameter edit that advances the desired generation requires another preview. The revision identifies the current project policy, initially zero. The token grants no delivery or replay authority. See [comparison qualification](NOTIFICATION-COMPARISON.md) for the developer workflow.

Malformed proposals and excessive evaluations return HTTP 422. Review supports up to 16 owned destinations, 256 entries per rule category, 32 impact routes and overrides combined, 5,000 scopes and 100,000 action scenarios. `conflict_count` includes all potential winning pairs. The report lists the first 100 pairs.

## Read the proposed capacity change

Check the running and mounted selections, operator availability and the proposed capacity changes. A mixed edit can require a separate denial before granting an interrupting route. Preview never commits those changes. The [routing cutover](NOTIFICATION-CUTOVER.md) covers the write protocol and its review boundary.

## Routine batching

**Routine batching is opt-in.** Preview and comparison send nothing. A review containing batch rules or host mappings reports `batching.live_apply: true` to indicate support. Check `valid`, review the actions and follow [reviewed apply](NOTIFICATION-CUTOVER.md#apply-a-preview) to activate the project. Upgrading alone leaves the current policy in place. Exact case delivery is independent.

To preview a change, add a route like this to a project where `ops` owns `ops-mail` and has a grant for the target. Include the host mapping at the top level of the manifest. Retain the other required project fields.

```json
{
  "routes": [
    {
      "id": "services",
      "recipient": "ops",
      "priority": 20,
      "match": {"kind": "health", "urgency": "routine", "environment": "prod"},
      "destinations": ["ops-mail"],
      "batch": {"window_seconds": 30}
    }
  ],
  "batch_hosts": [
    {"environment": "prod", "target_kind": "service", "target_key": "web-1/nginx", "host": "web-1"},
    {"environment": "prod", "target_kind": "service", "target_key": "web-1/ssh", "host": "web-1"}
  ]
}
```

Omit `batch` to skip timed grouping. An empty object selects 30 seconds. Set an integer from 1 to 300 for an explicit duration. Only unprotected health rules matching Routine urgency can opt in. Each of up to 5,000 host entries maps an exact environment, target kind and target key to a host alias. Duplicate triples are invalid. The same triple across different installations or sources shares the alias, including future publishers. Leave ambiguous targets unmapped. Host mappings grant no visibility and never enter receiver content.

Read each inventory page for matching runner and source IDs, shared targets, intervals, host, per-destination bypass reasons and timeout warnings. Missing host mappings, shared conditions, custom webhook templates and a configured attempt limit below two bypass collection. Compare each interval with the proposed window. Staggered observations, sustain and receiver capacity can produce multiple summaries even when all checks share a host. Changes to the proposal invalidate the review token. Batched reviews also bind the published intervals and receiver renderer types, timeouts and whether the attempt budget allows batching. Preview again after upgrading. Tokens issued for comparison-only batching cannot authorize live apply.

## Output context in preview

The project preview API adds `context_validity` to output rows with recorded evidence from the authorized generation. Each entry gives the declared key, status (`current` or `unknown`) and effective UTC expiry (`expires_at`, null when unknown). An absent entry supplies no evidence. The preview omits values. A fresh measurement or expiry can change this annotation while the same review token remains valid.

Local evaluation uses only supporters and recipient grants captured with the event. Current restrictions can narrow that set. Shared evidence requires matching codes from every remaining pinned contribution on its original generation and uses the earliest deadline. A measured recovery removes that contribution. A new contribution cannot replace it. Missing required evidence, disagreement or an unexplained withdrawal selects fallback. Acknowledgement and maintenance remain delivery controls. No provider receives context and these evaluations do not change dispatch.

## Delegate choices with version 2

Preview [the backup example](../examples/notification-urgency/choices.json) with your own installation, source, check and receiver IDs. Preview never contacts a provider. Leave providers unnamed for an offline comparison. To install, name the same private provider on every group and review the authorized choices. [Applying the review](NOTIFICATION-CUTOVER.md) authorizes real requests and delivery. A version 1 project continues to route directly.

In the example, an Immediate restore failure normally pages operations. The backup team has access only through this choice group for the restore check. It receives no default message. Preview compares four complete outcomes.

| Outcome | Delivery | What happens to the operations page |
| --- | --- | --- |
| Fallback | Page operations | Send immediately |
| Email | Email the backup team at Routine urgency | Replaced for the covered failure, with no automatic page if email fails |
| Wait | None now | Page operations once after 1,800 seconds if still failing, eligible and authorized, without another decision |
| Silent | None | No reminder unless a reviewed release condition occurs |

Each group names ordinary health route IDs in `routes`. Those routes must win together for the same scenario, with an explicit Routine or Immediate urgency and one route per recipient. An Immediate route must include an interrupting destination. A route belongs to at most one group. Outside direct actions remain independent. Unspecified urgency uses ordinary deterministic routing.

Add other participants through `selectable`, using the same scoped health mapping format as ordinary grants. Each grant belongs to one group and must be used. A recipient's selectable and ordinary grants must be disjoint. Two groups can offer the same team on the same check when each route pair has different explicit urgencies or has the same baseline recipient and different explicit severities. Different recipients can match different severities on one shared impact. A denied recipient, unavailable endpoint or incompatible disclosure scope can prevent a choice. The ordinary authorized actions remain visible independently. If restrictions remove every baseline recipient, the row is blocked with reason `restricted` and any uncovered Immediate scenario counts as missed. Inspect `choice_groups` on each output row for the fallback, alternatives, reason and `decision_required`. A single outcome needs no decision. Capacity planning includes every endpoint that could receive Immediate delivery across groups.

Declare up to 16 groups and up to 15 alternatives per group. Include both `sends` and `omissions` on every alternative, even when empty. List the complete set of sends with recipient, owned destination and urgency. Across all alternatives, the group can omit at most one distinct fallback destination. For example, a fixed inbox must appear in every alternative if the pager can be omitted. Other teams can receive replacement sends. Each omission needs exactly one disposition. Use `replaced` with a substitute send, `until_change` for silence, or `defer` with a whole number of seconds from 1 to 86,400. To lower urgency, choose a different destination and account for the original page. An unchanged Routine send keeps its ordinary grouping eligibility. New sends bypass collection. The preview's receiver text distinguishes requested from selected urgency.

Mondek asks once per qualifying scope. Equivalent reports and additional supporters keep the decision and original deadline. A new escalation, impact or episode can qualify separately. A failed replacement never reinstates the original page. A late or invalid answer, abstention, unavailable provider or exhausted capacity leaves the authorized fallback in effect.

A deferred or silent page becomes due locally when required evidence is lost, a reviewed transition occurs or only later joiners still fail. Recovery of one original supporter while another still qualifies, improving evidence, narrowing and configuration edits alone do not release it. Current restrictions, holds and destination identity still govern delivery. Stable recovery cancels unnecessary work.

### Review a named provider

Add `"provider": "advisor"` to the example’s `restore` group to see what the provider could learn. All named groups in one proposal must use the same provider. Unnamed groups still support menu comparison. Set `MONDEK_NOTIFICATION_DECISIONS_CONFIG` to an owner-only JSON file (mode `0600`) outside the repository. Use separate credentials. This example uses a placeholder.

```json
{
  "id": "advisor",
  "url": "https://advisor.example.invalid/choose",
  "bearer_token": "replace-me",
  "timeout_ms": 1500,
  "reasons": ["urgent", "uncertain"],
  "roles": [
    {"recipient": "ops", "destination": "pager", "urgency": "immediate", "role": "page_owner"},
    {"recipient": "backup", "destination": "mail", "urgency": "routine", "role": "email_backup"}
  ],
  "inputs": ["menu", "health", "requested_urgency"],
  "audiences": {"ops": ["menu", "health"], "backup": ["menu", "health"]},
  "context": {}
}
```

Check each decision’s `provider` summary. Both audiences allow the menu and health here, so requested urgency stays private. Compare the role-based outcomes with the local fallback and alternatives. A numeric omission end is seconds from first eligibility. `material_change` means silence until a qualifying release. `replaced` permanently substitutes another send for this page. The Mondek v1 transport timeout fits within a two-second decision window including queueing. Neither time bounds delivery to a receiver. Review is hypothetical and grants no permission to transmit a menu.

For optional coarse evidence, add the coarse code to the relevant input lists and define it in `context`. Each field has a boolean `required` and a `mappings` object keyed by admitted schema fingerprint. A mapping specifies a source `key` and a `values` object translating local codes to allowed coarse values. Review shows whether the mapping covers all values without revealing source labels. A required field without approval or a matching mapping forces fallback. Conditional decisions still require current, unambiguous evidence at execution. Unknown optional fields are omitted.

For a context field, optional `release_on` lists directed pairs of mapped codes such as `[["verified", "unavailable"]]`. Review the pairs in preview. The default is empty. Required fields need complete mappings. Losing a required value releases even if it is refreshed before staging. Expiry of an optional value alone preserves silence. A subsequent change from its last known code can still match a reviewed pair. After a configuration change Mondek resumes this comparison only for the identical reviewed schema. It ignores optional values from an unreviewed schema.

The top-level `delegation` section shows reference dispatcher limits, transaction capacity, omission quotas, current diagnostics and removal behavior. The preview token binds the private file contents, admitted and desired schemas, restrictions, capacity and inventory across pages. Changing the file requires a fresh preview, even for credential rotation. No file is read for an unnamed proposal.

Inventory preview shows hypothetical scenarios separately. The [offline comparison](NOTIFICATION-COMPARISON.md#offline-choice-partitions) also handles simultaneous facts from one failure episode. Neither path contacts a provider or executes a timed replay.

### Use OpenAI Decisions

For the [OpenAI Decisions API](https://developers.openai.com/api/docs/guides/decisions), keep the private provider file above and set these fields in it. Use a project key restricted to Decisions and `gpt-6-luna` where available. Never put the key in the manifest or instructions.

```json
{
  "url": "https://api.openai.com/v1/decisions",
  "bearer_token": "replace-me",
  "timeout_ms": 5000,
  "openai_requirements": {"restore": {"email": {"health": "CRIT"}}},
  "openai_instructions": "For CRIT send email_backup instead of page_owner. Otherwise use the ordinary fallback."
}
```

The URL must match exactly. Only that URL accepts and requires `openai_instructions` (nonblank, up to 4096 UTF-8 bytes). Review the requirements and verify the instructions privately before applying. Preview shows `protocol: openai_decisions` and the time limits. Changing any private file bytes requires a new review. Withdrawing the provider stops new calls. Reverting to an older controller without this adapter requires withdrawing first and reviewing a compatible configuration.

The private file must include a nonempty `openai_requirements` map. Its keys are choice group IDs, then alternative IDs, then approved input names. All listed facts for an alternative must be present and equal to the configured values. Mondek evaluates each alternative independently. For example, a backup policy with explicit maintenance and stability evidence can use the following requirements in place of the smaller example above.

```json
{
  "openai_requirements": {
    "restore": {
      "email": {"health": "CRIT", "restore_point": "verified", "maintenance": "none", "stability": "stable"},
      "wait": {"health": "CRIT", "maintenance": "none", "stability": "flapping"},
      "silent": {"health": "CRIT", "maintenance": "expected_reboot"}
    }
  }
}
```

Add each input to the provider and audience grants. Every context input used in a requirement needs a complete source mapping with `required: true`. Include a `release_on` pair from each permitted value to every different mapped value, with matching declared source transitions. For example, map `restore_point` with `[["verified", "unavailable"]]`. When both maintenance states are used, declare both directions. Required context applies across the provider, so a group missing even one required field falls back. A permanent replacement remains final after selection.

Preview shows the full project menu under `outcomes` and the local conditions under `requirements`. Unlisted alternatives are never offered. The ordinary fallback remains available. When no alternative qualifies Mondek keeps the fallback without a request. Ambiguous merged groups and mixed eligible WARN and CRIT health with approved health input also fall back. These checks govern new decisions. Existing omissions retain their reviewed lifetime and release rules. Keep mandatory pages on independent direct routes. In particular, the example protects new WARN decisions by requiring CRIT for every alternative. An instruction alone cannot guarantee that behavior.

Every authorized call sends those instructions to OpenAI, including for restricted audiences. Keep all secrets, identifying details and audience-specific information out of them. The adapter sends the approved facts as `facts` and fallback role codes as `default_send`, describes the permitted actions using roles and omission ends, and offers abstention. When several reasons are allowed it asks a second choice question in the same request. With one reason Mondek assigns that code locally. These codes are labels, not proof of the model's reasoning. Request IDs and handles stay local. Mondek maps the response on that connection back to the original menu and rechecks authorization and time. A refusal, invalid selection, oversized response (over 16 KiB), HTTP error including 429 or expired deadline releases the ordinary fallback without retry.

An OpenAI timeout above 2000 ms also extends the total window from first eligibility up to 5000 ms, including queueing. Earlier omission ends still win. A longer wait can delay a fallback page and occupy one of eight provider slots longer, raising the chance of saturation fallback. Direct routes do not wait for this call.

Only request distinctions the evidence can support. For example, an expected reboot and an unstable result can have identical health and backup evidence. To distinguish them, map fresh source context to `maintenance` (`expected_reboot` or `none`) and `stability` (`flapping` or `stable`). These are explicit source observations. The adapter never infers them from controller maintenance schedules or incident history. Grant each field for the provider and all relevant audiences. Require the fields when missing evidence would make suppression unsafe. Review transitions that should release a held page.
