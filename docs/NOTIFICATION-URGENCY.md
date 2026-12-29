# Preview notification urgency

**Preview only · not active.** Try a proposed policy against sample observations without starting the controller, reading its database or loading private destinations. The preview sends nothing. It cannot change a check, acknowledgement, queue, delivery obligation or existing [destination selection](NOTIFICATION-DESTINATIONS.md).

For a review using actual publishers and named receivers, see the [notification project preview](NOTIFICATION-PROJECT.md).

## Run the examples

From the repository root in the [development environment](../DEVELOPMENT.md), run the following commands. Compile first if redirecting the JSON report to a file so that build messages stay out of the report.

```sh
cd controller
mix compile
examples=../examples/notification-urgency
mix mondek.urgency.preview "$examples/project.json" "$examples/scenario.json"
```

The [project](../examples/notification-urgency/project.json) contains proposed controller preferences. The [scenario](../examples/notification-urgency/scenario.json) supplies hypothetical eligible facts, recipients and paths for this simulation. Use invented identifiers. Keep credentials, private URLs and incident text out of both files. The command accepts two JSON objects of up to 256 KiB each and rejects duplicate keys, unknown fields and ambiguous winners.

## Read the report

Look up each fact by `id`. Health facts show both resolved `fields`, the winning origin for each and the rule ID and priority when an override wins. `routes` shows what each example recipient would get for the given severity. Loss facts show the winning `loss` choice per recipient. For example, the following rows explain the different actions in the sample.

| Fact | What to look for |
| --- | --- |
| `backup-overdue` | CRIT inherits Routine from `daily-backups`. Both teams receive mail in the simulation. |
| `restore-warning` | The same shared condition also has a WARN. The output override chooses Immediate. Database and On-call have separate paging paths. |
| `restore-critical` | CRIT still uses the broader check override. The preview warns whenever WARN is Immediate and CRIT is Routine or unspecified. A failed WARN page may stop retrying on escalation. |
| `lost-last-backup` | The overdue CRIT gains a qualified impact. The `last-backup` override raises CRIT to Immediate for both teams. Each requires an interrupting path. |
| `east-missing` | The runner loss override selects an Immediate page without a health verdict. |
| `audit` | Explicit unspecified selects only On-call’s own direct fallback. |

Each row stands alone. The shared condition label lets you compare contributors side by side. The preview does not replay an incident timeline or merge actions. A blocked path is a finding in a valid report. A malformed policy or scenario fails the command.

## Write a project

Use integer `version` 1. The optional `defaults` object accepts `warn`, `crit` and `loss`. Each field accepts `routine`, `immediate` or `unspecified`. An omitted field inherits. Explicit unspecified clears a preference, even if the installation default is Immediate.

- In `overrides`, give each rule an `id`, a signed 32-bit integer `priority`, an exact `source_id`, an expanded `check_key` and at least one of `warn` or `crit`. Add `output_key` to narrow the match. With an output selected, an optional `impact_key` further narrows the override to that material impact. The same key matches across runners. A base name never matches a derived environment by prefix.
- Resolve WARN and CRIT separately. For each field start with unspecified, then apply the installation default, simulated source check, simulated source output and finally the highest numeric priority matching override that specifies that field. A broad controller override can win over an output. Specificity and rule order never break ties. Overlapping top priorities fail even for outputs absent from the sample.
- In `loss_overrides`, give each rule an `id`, `priority`, `loss` and exactly one of `runner_id` or `coverage_source_id`. In both files, `runner_id` must be the runner installation UUID. A display label such as `east` is invalid. The example uses an invented UUID. An optional `recipient` narrows the match. The same priority rules apply. Loss inherits only from `defaults.loss`.
- Use stable rule IDs unique across both arrays. Rule, example fact, condition, recipient and destination IDs accept 1–64 ASCII letters, digits, underscores or hyphens.

## Write a scenario

Supply nonempty `recipients` and `facts` arrays. Each recipient has an `id`, a required `fallback` and optional `routine` and `immediate` paths. A path has a `destination` ID and optional boolean `interrupting` and `protected` flags, both false by default. A missing selected path blocks the example. An Immediate path must be interrupting. All paths are direct in this preview. Protection alone does not raise urgency.

Both previews resolve a qualified impact before choosing paths. Missing impact evidence never matches. Unspecified always takes the recipient fallback. The installation-wide active list is used only by existing delivery outside the preview.

Each fact needs a unique `id` and 1–16 distinct recipient IDs in `recipients`. Use one of the following forms.

- A health fact supplies `source_id`, `check_key`, `output_key` and `severity` (WARN, CRIT, UNKNOWN or OK). Optional `condition` and `impact_key` identify shared and material facts. UNKNOWN and OK do not request a health page. Optional `check_urgency` and `output_urgency` objects simulate [SDK declarations](SDK.md#a-first-check) before publication with `warn` or `crit` set to `routine` or `immediate`. Use the [notification project preview](NOTIFICATION-PROJECT.md) to inspect admitted values.
- A loss fact supplies either `runner_id` or `coverage_source_id`. It has no severity.

Example recipients and interrupting flags are assumptions. The preview cannot verify publisher identity, permissions, endpoint ownership or availability. It has no apply operation. The scenario format is separate from the proposed project so examples cannot grant access.
