# Review notification routing against inventory

**Preview only.** The controller evaluates an operator proposal against published outputs, monitoring-loss scopes and configured receivers. It never saves the proposal, changes delivery, tests receivers or releases held work. The existing [destination file](NOTIFICATION-DESTINATIONS.md) still determines who gets every live notification. Keep all active receivers suitable for the existing shared audience.

## Try a review

Use the [example request](../examples/notification-urgency/review.json) from a trusted operator environment. Set `MONDEK_URL` to the controller origin and use your usual [gateway authentication](CONTROLLER-AUTH.md). Keep private URLs, headers and credentials out of the manifest. The response is for operators and can contain inventory and incident identifiers.

```sh
curl --fail-with-body --json @examples/notification-urgency/review.json \
  "$MONDEK_URL/api/v1/notification-project/preview"
```

The example grants operations access to one installation's database outputs. The backup team can see only the restore output of one expanded check. A backup CRIT can wait for email. On the age output, the `no-restore-point` impact raises CRIT to Immediate. The ordinary urgent route then selects the operations pager. Runner and coverage loss have separate grants. Expect missing destinations and unmapped rows until you substitute your destination IDs and the exact selectors from your own inventory.

## Define the project

Put the complete version 1 proposal under `manifest`. Start with [urgency defaults and overrides](NOTIFICATION-URGENCY.md). The controller uses published identities and controller preferences here. Hypothetical source urgency declarations remain available in the offline simulator. Use distinct IDs across overrides, mappings and routes.

- Each `recipients` entry owns its `destinations`, names one owned `fallback` and may declare owned `interrupting` paths. Confirm that these paths can actually page a person. The recipient ID `default` is reserved for installation delivery. The controller checks identities privately using the destination file's alias rules. A destination can belong to only one recipient.
- Set `operator` to a recipient and one owned destination for installation issues. The preview reports local availability and an issue count. It sends no notice.
- Each `mappings` entry grants one recipient access. A health match requires `kind: health`, the runner installation UUID in `runner_id` and `source_id`. Narrow by `check_key` and then `output_key`. Grant each contributor independently, including each new installation publishing the same source. These identifiers are reported by trusted clients. A malicious trusted client could impersonate both identifiers.
- For loss, use `kind: runner` with `runner_id` or `kind: coverage` with `coverage_source_id`. Health mappings grant neither.
- Each route selects owned destinations within one recipient's grants. Match the kind and optionally its identifiers and `urgency` (`routine` or `immediate`). Health routes may also match `environment`, `target_kind`, `target_key`, `condition_namespace`, `condition_key` with its namespace, `severity` (WARN or CRIT), and `impact_key` qualified by source, check and output. Use an impact override to change urgency for all authorized recipients. An impact selector on a route only chooses a different destination within that urgency, for example a specialist mailbox. All comparisons are exact. A shared label, target or condition grants no access.
- Highest integer priority wins. A winning tie blocks, even when the overlap could first occur in future inventory. Unspecified urgency always takes the recipient fallback. Routine uses it when no route matches. Immediate requires a winning route with at least one interrupting destination. Set `protected` for direct delivery even on a Routine route.
- Review every unmapped scope. To deliberately exclude an entire scope, copy its `block_selector` into `intentional_blocks`. Output selectors require all four keys (`runner_id`, `source_id`, `check_key`, `output_key`) and survive a stream replacement or target change. Loss selectors use `runner:<installation UUID>` or `coverage:<source ID>`. This excludes every recipient for that scope. Stale exclusions appear in `unknown_blocks` and invalidate review.

## Read the result

Check `valid` even on HTTP 200. Compare `file_active` with `proposed_selection` (routes, fallbacks and operator destination). Actions use the running file. Compare `mounted_active`, `mounted_status` and `changed_destinations` before restarting. A changed URL or missing selected ID invalidates review. A label change preserves identity. File mode is required for a valid proposal. Delivery pause is reported independently.

Each row covers one output or loss scope. Compare WARN and CRIT, the scenario without impact evidence and any observed or hypothetical impact keys separately. These are alternatives. `missed_immediate` counts blocked Immediate scenarios outside hypothetical impacts and intentional exclusions. It is not a historical page count. A warning highlights escalations that would drop Immediate urgency.

Only a direct action has an allowed `evidence_scope`. Keep the surrounding operator diagnostics, other contributors, shared counts and case labels out of recipient content. `open` identifies current incidents and case membership for operator comparison. `exact_case_eligible` describes whether the policy permits later grouping. Unspecified health actions keep exact case eligibility at the recipient fallback and cannot join timed bursts. Immediate, protected, blocked and loss actions bypass exact cases. No grouping or rendering runs here. Held actions send nothing. Recovery destinations assume the corresponding action was attempted and disclosure remains allowed. `existing_work` lists current outstanding attempts, controls and retry times independently of these scenarios.

| Rule status | Meaning |
| --- | --- |
| `no_inventory` | Check the selectors for typos or a removed publisher. A future rule can stay. |
| `no_authorized_match` | Inventory matches but this recipient has no matching grant. |
| `pending_impact` | No matching impact is currently observed. Inspect the hypothetical action. |
| `inactive` | No evaluated scenario used this route as a candidate. |
| `lower_priority` | A stronger rule won. |
| `matched` / `tie` | The mapping matched, the rule won, or winners tied. |

Use top-level `page` and `work_page` starting at 1 for ten items each. Totals and rule diagnostics cover the whole inventory. Repeat the same manifest with the returned `review_token` to check consistency across pages. HTTP 409 means the proposal, inventory or configuration changed, or the 15-minute token expired. Start again without the token. Open incidents, acknowledgements, observed impacts, rule status and work pages update live. They can change between requests without invalidating the token. Adding a published scope or changing a routing selector requires a fresh review. The revision identifies the internal comparison policy, initially zero. The token grants no delivery or replay authority. See [comparison qualification](NOTIFICATION-COMPARISON.md) for the developer workflow.

Malformed proposals and excessive evaluations return HTTP 422. Review supports up to 16 owned destinations, 256 entries per rule category, 32 impact routes and overrides combined, 5,000 scopes and 100,000 action scenarios. `conflict_count` includes all potential winning pairs. The report lists the first 100 pairs.

## Read the proposed capacity change

Check the running and mounted selections, operator availability and the proposed capacity changes. A mixed edit can require a separate denial before granting an interrupting route. Preview never commits those changes. The [guarded cutover rehearsal](NOTIFICATION-CUTOVER.md) covers the write protocol and its review boundary.
