# Reading a result

Result detail starts with the monitored target, its environment and the runner that observes it. The main panel presents the last confirmed measurement: its verdict, the check author's summary, the original measurement age and any diagnostic details. Details are expanded by default. Check details support Markdown formatting. Links and images appear as text, and raw HTML stays inert. The fly-over initially shows four previous measurements and can expand older measurements in place. The full result page shows the recent history together.

When a Condition changes for the same monitored output, **Measurement history** includes available measurements from previous result streams, newest receipt first. Use **View preceding result stream** to inspect the earlier stream and its incident history.

For a sustaining output, **Qualified health** identifies the severity and observation used for incident handling. **Pending sustain** shows each threshold that is still accumulating fresh evidence. **Latest measurement** shows the reported result, including a failure that is still pending.

## Notification behavior

Open **Notification behavior** to see which controls apply now and what could change delivery. Acknowledgement and maintenance can overlap. Ending one hold leaves the others in effect. A measurement can also be awaiting failure qualification, in which case there may be no incident to notify about yet.

For a flapping result, check the current [flapping policy](RUNNERS-AND-NOTIFICATIONS.md#flapping-settings), the start of the episode, the number of suppressed repeats and what a Critical would do. Follow **View latest suppression** for the recorded decision. **Last accepted failure** links to receiver acceptance, which can predate the current policy or a recovery. **Latest notification** shows the newest recorded decision for comparison.

## Stability

**Stability** shows rapid changes and recurring failures in measured health, independently of qualified incident severity. A flapping result can have a healthy latest measurement. The counts reflect the latest accepted evidence. Overdue or missing evidence cannot establish recovery. Retired results show historical stability only.

The timeline shows up to 64 recent intervals in proportion to elapsed time. It covers up to one hour and zooms in for shorter histories. Each interval ends at the next change, a collection gap or the measurement’s freshness limit. Gray indicates no evidence in this bounded view. Expand **Health intervals** for exact times and **Recent flapping events** for up to 20 starts and ends, including the health observed at each boundary.

## Health and collection are separate

| Situation | What result detail shows |
| --- | --- |
| A fresh complete result | Its confirmed health, explanation and source age. |
| A later execution fails or omits this result | A separate collection notice and diagnostic above the retained measurement. The failed attempt does not refresh the earlier evidence. |
| The first execution fails | Not measured, with the collection failure explained separately. A fallback Unknown state is not presented as a confirmed measurement. |
| Evidence becomes overdue | A freshness notice; any confirmed health remains historical evidence about the target. |
| A new runner session or configuration is awaiting evidence | Pending coverage, with any earlier confirmed measurement retained under its own version and age. |
| Monitoring is intentionally retired | Retired membership and historical evidence. Retirement does not imply recovery. |

A check can produce independent results. One valid output can remain fresh while a sibling output is missing; each result's main panel follows its own accepted state. Shared execution diagnostics remain available in execution evidence.

The inventory and overview use the same confirmed-measurement distinction. **Not measured** in the health filter finds results with no confirmed observation, including both first-run pending results and unsuccessful collection. A later failed attempt does not move an already confirmed Critical result into this filter. Individual execution evidence still shows the consumer's reported Unknown outcome when applicable.

## Investigation timeline

Filter **Investigation timeline** by measurements, incidents and qualification, flapping, controls or notifications. Events for this result stream appear newest first by controller time. Measurements also show their original source time. An upload with several reports preserves their sequence. Expand **View measurement** to read the observation ID, generation and up to 500 characters of the reported summary without leaving the investigation. Notification attempts link to the same frozen notification across retries. Shared-condition events and case-batch attempts are labeled separately.

The timeline starts with the oldest available baseline in a window of 100 recent current reports and shows changes in reported health, including collection failures. An evidence gap indicates a break between retained measurement intervals. A reported failure can precede qualification. The timeline shows qualified health where a frozen individual notification or the retained sustain record establishes it. An incident’s latest severity cannot establish its past severity.

Each source contributes up to 100 recent records, with up to 20 flapping boundaries. Older records, pruned evidence and events that produced no durable record can be absent. The first page updates on a 15-second interval while the result is open. Later pages keep their snapshot until you select **Refresh** to return to the newest events.

## Inspecting further

Expand **Measurement timing & configuration** for the result's confirmed version, observation/session identity and original source/evaluation/receipt times. Historical parameter values and units come from that version's frozen definition. After partial collection, this result can confirm a newer version than the last fully measured shared execution; each surface names that distinction.

Related incidents and the observing runner open in the same investigation stack. **Shared execution and history** shows sibling results, collection diagnostics, saved settings versus the last fully measured execution, source provenance, incident history and scoped operator controls. Original reports remain secondary evidence with their ingestion disposition and individual source timestamps. Opening related evidence from a full page uses the same stack behavior as a list panel.

Maintenance links preserve single-result scope. A selected scheduled check instead covers all its produced results; review states the precise scope before saving. Current/upcoming windows and their series remain inspectable, and history remains reachable after they end. Acknowledgement and maintenance change notifications while checks continue.

Incident details lead with recorded failure evidence and shared-incident contributors where relevant. Measurement history preserves opening and closing evidence without presenting it as a new current result. Operator controls, maintenance and notification delivery remain distinct sections; webhook destinations are represented by configured receiver identifiers rather than secret URLs. Safe, manually copied investigation prompts include identities and status, excluding raw result details and parameters.

Schedules use ordinary durations such as “6 hours” or “1 minute 1.25 seconds.” Stored precision remains intact. See [UI architecture](UI-ARCHITECTURE.md) for canonical body ownership and [missing measurements](MEASUREMENT-INVESTIGATION.md) for collection diagnosis.
