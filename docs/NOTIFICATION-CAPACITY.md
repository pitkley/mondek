# Notification delivery capacity

## Decision

**Keep delegated delivery off main pending qualification.** The [single-decision trials](#single-decision-qualification) passed dispatcher and recovery checks. Two companion workloads still exceeded latency limits on the agents host.

Use independent Oban queues. Keep four slots for a sole active destination or two each for multiple active destinations, two per inactive file destination or two shared for legacy historical work, one for paused or unavailable deliveries and one dedicated to case reconciliation. The last two queues perform no receiver I/O. Separating them lets expired case acknowledgements end while blocked deliveries wait for rechecks. Both native and case batch sends use the receiver's capacity. Oban owns execution, retry and rescue. The scheduler signals the queues of the actual jobs it releases.

File mode starts a bounded producer for each listed inactive entry, even with no waiting jobs, because a later closure may be owed. Slots are assigned by sorted inactive IDs at each startup. Handover reassigns jobs by frozen identity before the new controller admits delivery. The controller uses two slots per active destination when several are active. Retain four for a sole active destination and allow two per draining endpoint with outstanding work. In file mode, at most four delivery transactions can check out connections at once. The limit is smaller for pools below eight connections. This leaves room for ingestion while workers serialize on a case lock. A saturated destination can still delay itself. Limits apply per controller.

## Local measurements

The [profiles](ACCEPTANCE-COVERAGE.md) ran on Apple silicon with Elixir 1.20.3, Oban 2.24.1, PostgreSQL 18 and loopback receivers. Some runs overlapped other local test processes. These are engineering comparisons for this workload. Receiver acceptance, human response and production latency vary independently.

### Cold backlog

Forty ten-second jobs preceded a healthy probe and an abandoned job eligible for rescue. Values in seconds are enqueue to selection, including cold startup. The slow column estimates elapsed time through the last slow response using each job's enqueue time. Each configuration ran once except shared, which ran twice. The original shared baseline was 101.265 seconds.

| Layout | Healthy | Rescued on attempt 2 | Slow backlog |
| --- | ---: | ---: | ---: |
| Shared 4 | 101.271–101.399 | 101.270–101.399 | 101.26–101.39 |
| Dedicated 2+2 | 1.054 | 60.602 | 201.53 |
| Dedicated 3+1 | 1.059 | 60.537 | 141.38 |
| Shared, cap 2 | 1.052 | 60.511 | 201.51 |
| Shared, cap 3 | 1.045 | 60.349 | 141.32 |

Idle queue waits were 5–13 ms. Rescue includes the wait for Lifeline's periodic sweep and excludes time before the simulated crash. The capped prototype achieved similar timings for one overloaded receiver, but two receivers at cap two can still occupy all four slots. Dedicated queues avoid custom cross-worker reservation and recovery. The cost is reduced throughput for each busy destination when splitting a fixed budget.

### Timed native work

Three samples per layout used a real acknowledged incident and native worker. Synthetic siblings stalled for one second. The acknowledgement expired about 300 ms into the stall. The first call is measured at HTTP client entry after committed admission. Times in milliseconds are medians, with worst first call shown separately.

| Layout | Due to available | Available to selection | Selection to admission | Due to first call | Worst first call |
| --- | ---: | ---: | ---: | ---: | ---: |
| Idle | 10.5 | 9.9 | 31.1 | 49.6 | 65.3 |
| Shared 4 | 11.5 | 703.2 | 39.8 | 754.9 | 756.3 |
| Dedicated 2+2 | 8.5 | 14.4 | 27.1 | 50.1 | 54.6 |
| Historical webhook with active queue saturated | 10.0 | 12.8 | 28.3 | 49.7 | 53.4 |

### Contention and limits

Three runs per layout used one 12-connection pool and a real runner ingestion path submitting an OK report roughly every 100 ms. All 1,055 reports were current. Each non-idle run added 64 synthetic case polls that snoozed once for two seconds. Two stalled receivers delayed a third probe by 1,363–1,387 ms with shared capacity and 7–13 ms with separate queues. During continued arrivals all twelve healthy probes started within 40 ms. A failed job and a killed worker each completed on their second attempt in every run.

| Layout | Peak simultaneous stalled calls | Worst run p95 ingestion (ms) | Worst run p95 summed checkout wait per report (ms) |
| --- | ---: | ---: | ---: |
| Idle | 0 | 31.27 | 0.102 |
| Shared | 4 | 24.04 | 0.090 |
| Separate third receiver | 4 | 27.22 | 0.137 |
| 16 active | 32 | 26.48 | 0.136 |
| One active, 15 draining | 34 | 24.70 | 0.106 |
| Two overlapping queue supervisors | 68 | 28.15 | 0.609 |

The barrier releases all stalled calls together. At 32 or more calls every receiver is occupied, so even the probe waits for its own queue. This profile uses synthetic delivery jobs with a database round trip after I/O. It models polling cadence without case owner locks. Overlap doubles producers sharing one pool. It exercises capacity pressure only. Running multiple active controllers remains unsupported.

### Case reconciliation behind blocked work

The admission profile queues 2,000 native jobs, waits for a verified hold, then enqueues reconciliation of an expired case acknowledgement. With a removed webhook the case job reached selection in 12.3 ms. With delivery off it took 7.5 ms. In both local runs the acknowledgement ended with 1,997 deliveries still queued. These are individual samples. A dedicated queue removes competition for slots, while database locks and other case jobs can still delay reconciliation.

## Qualification targets

With a running scheduler and free capacity at the healthy destination, aim for a first call within 250 ms of eligibility under the timed workload and within two seconds of enqueue for the cold backlog. Exclude held, retry-delayed and abandoned jobs from these targets. For the synchronized release workload require zero ingestion errors, per-run p95 ingestion below 50 ms and p95 checkout wait below 5 ms. Accept up to twice the four-slot drain time for a slow endpoint allocated two slots. The earlier synthetic comparison did not saturate the pool. Keep the four-slot single-destination behavior.

## Fan-out with real case locks

The [fan-out profile](../controller/profiles/notification_fanout.exs) uses a temporary PostgreSQL database with 12 connections, independent runner assignments, real ingestion, Oban workers and a loopback webhook. Two incidents in one case generate 32 jobs for 16 endpoints. The draining workload switches to one active endpoint before adding two more incidents, filling four active slots and two each for 15 retired destinations. All receiver calls wait at a barrier and resume together. The separate control and case queues each have one slot. The idle baseline runs the same reporters and producers without receiver work. The shared baseline puts five calls through a single four-slot receiver.

An initial run allowed every delivery transaction to check out a connection before waiting for its case lock. With one reporter and 32 receiver calls in flight, p95 ingestion reached 84.4 ms and checkout 39.0 ms. With four reporters and 34 calls they reached 62.4 and 52.3 ms. Bounding admission and receipt transactions independently of HTTP concurrency removed that pool bottleneck at the target workload.

Each reporter attempts one upload every 100 ms and waits for completion. Achieved rates count starts over the common observation interval. Short sample windows can produce rates slightly above nominal. Latencies below are whole-run p95 in milliseconds. Activation measures total query time for shared generation checks within an upload, including database round trips. It is not a measurement of lock wait alone. The JSON output includes individual timings and separate summaries before eligibility, while requests start and stall, and after simultaneous release.

| Workload | Offered/s | Achieved/s | Ingestion | Checkout | Activation |
|---|---:|---:|---:|---:|---:|
| Idle | 10 | 9.9 | 36.31 | 0.11 | 1.52 |
| Shared | 10 | 10.0 | 34.06 | 0.12 | 1.45 |
| Isolated | 10 | 10.1 | 29.67 | 0.13 | 1.43 |
| Active | 10 | 9.9 | 34.07 | 0.09 | 1.37 |
| Draining | 10 | 10.0 | 30.26 | 0.13 | 1.31 |
| Idle | 40 | 39.5 | 14.60 | 0.08 | 0.63 |
| Shared | 40 | 39.1 | 17.56 | 0.07 | 0.70 |
| Active | 40 | 39.4 | 23.32 | 0.09 | 0.84 |
| Draining | 40 | 39.2 | 18.38 | 0.05 | 0.78 |
| Idle | 120 | 118.6 | 12.49 | 0.03 | 0.59 |
| Active | 120 | 118.8 | 10.78 | 0.04 | 0.46 |
| Idle | 240 | 237.6 | 16.35 | 0.04 | 0.56 |
| Draining | 240 | 237.0 | 56.00 | 15.05 | 0.75 |

All 3,599 uploads in this run succeeded. At the original 10 uploads/s and the four-reporter 40 uploads/s comparison, both synchronized workloads met the whole-run ingestion and checkout targets. Short windows varied. At 10 uploads/s with 32 slots, ingestion p95 reached 68.1 ms during the barrier even though the full run measured 34.1 ms. The longest wait from making cold work runnable to reaching the receiver was 1.25 seconds on the shared queue and 329 ms across the synchronized workloads at these rates.

The isolated test stalled both slots on one endpoint, verified both HTTP 503 responses on another remained retryable and then released a second job on a healthy endpoint. It reached the loopback server in 25.7 ms while the first endpoint was still stalled. This measures a warm job from eligibility through HTTP arrival. The separate admission profile exercises scheduler deadlines.

At 24 reporters the 34-slot run exceeded both targets. Checkout p95 before, during and after release was 39.27, 4.83 and 5.64 ms respectively. Contention already existed before release and varies across runs, so these numbers do not establish a general saturation threshold. Keep the 34 network slots with bounded database transactions for the measured normal workload. Recheck under representative sustained traffic before relying on higher rates. This profile covers local native webhook delivery with case ownership, not production network latency or maximum throughput.

## Routed delivery rehearsal

From `controller/` in devenv with isolated test PostgreSQL, run `MIX_ENV=test PGPORT=55433 mix run --no-start profiles/notification_routed.exs 2 10`. Substitute 2 or 3 slots and 10 or 40 reports/s. The profile uses a 12-connection pool, four transaction permits, real Oban and loopback HTTP. Forty Routine messages wait at one receiver. The first wave holds for ten seconds, then the remaining calls drain without a forced delay. Throughput below describes the first wave only. The case probe queues four Routine transactions at a separate locked case. Receipt time includes polling.

| Slots / offered per s | Actual per s | Ingest / checkout p95 ms | First call / receipt ms | Case probe call / receipt ms | Staging / dispatch lag ms | Routine per s | Oldest wait s |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 2 / 10 | 9.95 | 31.91 / 0.111 | 64 / 91 | 71 / 107 | 27.90 / 28.25 | 0.099 | 11.21 |
| 2 / 40 | 37.99 | 81.32 / 0.106 | 75 / 113 | 70 / 94 | 41.91 / 28.42 | 0.098 | 11.51 |
| 3 / 10 | 9.81 | 52.10 / 0.090 | 57 / 80 | 61 / 84 | 25.26 / 21.60 | 0.198 | 10.94 |
| 3 / 40 | 39.39 | 25.36 / 0.060 | 57 / 82 | 57 / 80 | 29.16 / 22.63 | 0.199 | 10.98 |

Targets were first call within 250 ms of committed eligibility with free healthy capacity, ingestion p95 below 50 ms and checkout p95 below 5 ms. Both ingestion misses improved on repeat runs to 14.04 ms at 39.68/s for two slots and 28.64 ms at 9.89/s for three. These local runs show variability. Keep the existing endpoint cap pending review. Three slots doubled initial Routine throughput but increased simultaneous receiver load without a consistent need for extra Immediate capacity. Reserve one slot from two for multiple selected endpoints or one from four for a sole selected endpoint. Keep one of four transaction permits for Immediate work. One permit at restart forces shared operation and a warning.

Replace the arguments with `--locks` to hold the same occurrence through admission and receipt recording. Four snoozes yielded one Oban attempt and one credit. With `--stage`, 5,000 interruptions produced 10,000 obligations. Bulk insertion reduced local elapsed time from 65.36 s to 33.13 and 34.71 s. In a further run racing denials, staging took 27.74 s, replay 21.09 s, and the two denials 73 and 49 ms. Replay reused 32 messages before revocation, with 10,000 total messages and a blocked subsequent admission. The urgent call arrived 222 ms after commit and 365 ms from ingestion start. Receipt was observed 296 ms after commit. The earlier bulk runs measured 174 and 204 ms after commit and 311 and 442 ms end to end. Ingestion during a large outage remains a concern.

For shared recovery use `profiles/notification_comparison.exs --stage-recovery`. At 500, 1,000, 2,000 and 4,000 synthetic outputs sharing an original incident, staging fell from 172/520/1,924/7,372 ms to 53/73/129/247 ms. Denials went from 167/511 ms and two timeouts to 46/67/120/243 ms. Expanding supporter IDs once per version and joining by output reduced the largest query plan's execution time from about 6,740 to 23.5 ms. Repeat with representative installation data before relying on the local timings.

### Follow-up under held alerts and concurrent outages

Run the same routed profile with the following arguments in isolated test PostgreSQL. These measurements supersede the earlier single-event staging probe for evaluating contention. The earlier probe omitted the comparison worker.

| Arguments | Local observation |
| --- | --- |
| `--held 0`, `--held 100`, `--held 400` | New Immediate calls after 128, 102 and 100 ms from commit. Receipts after 163, 137 and 125 ms. The count is acknowledged individual alerts on the same receiver. This excludes acknowledgement writes. |
| `--stage 2` | Two 5,000-interruption events on the same runner, two destinations and real comparison workers. The unrelated urgent call took 102 ms from commit, 217 ms from the start of ingestion and 127 ms from commit to receipt. Staging and dispatch lag measured 122 and 32 ms. All 20,000 obligations staged in 51.1 s. Denial during staging took 32 ms and revocation during replay took 21 ms. Replay took 11.1 s. Routine transport was disabled for this measurement. |
| `--groups` and `--groups 5000` | Two loopback receivers each got one opening and one withdrawal for 128 and 5,000 interruptions respectively. Each summary contains the authorized total, 20 examples and the controller path. The larger run checked 20,000 accepted member attempts across four calls. |
| `--groups retry` | For 128 interruptions, one receiver returned 503 and the other 429 with a 32-second Retry-After. Each got two opening calls including the failure, then one withdrawal. All 512 obligations had accepted receipts after 768 member attempts. |

Acknowledging an individual incident parks available first attempts in the acknowledgement transaction. Timed ends and control changes wake held work. Other scopes can require one admission pass before parking. Exercise a cold maintenance window and an installation with multiple runners separately before inferring a general latency bound.

### Immediate monitoring loss during a Routine outage

The current worker processes one page of up to 32 projected messages per job. It commits the cursor, obligations and tail-queued successor together. Replayed jobs must still own the cursor. A changed comparison requests another pass after dispatch. Only the transition to a closed incident can rewind an unfinished pass. A closure racing replay previously split a 5,000-member withdrawal into 4,920 and 80 per receiver. The profile now requires exactly one call for each wave and receiver. Immediate monitoring loss has a separate staging slot. A monitoring event shares one runner or coverage selector across all interruptions, so the most urgent mapped recipient determines its staging queue. Each recipient still has its own delivery class and admission checks.

Use `--urgent-loss 10` or `--urgent-loss 40` with the routed profile. A second runner loses one output after the first runner has started staging 5,000 Routine interruptions across two destinations. Both Routine workers run. Measurements start after the first comparison and include ongoing ingestion through delivery of all 10,001 obligations. First call and receipt are timed from the second loss commit, excluding loss detection. Receipt includes polling.

| Offered/s | Achieved/s | Reports | Ingest / checkout p95 ms | Routine messages staged before loss | Loss transaction ms | First call / receipt ms | Full observation s |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 10 | 8.85 | 170 | 50.75 / 0.111 | 64 | 22.85 | 119.76 / 147.39 | 19.21 |
| 40 | 35.29 | 684 | 51.54 / 0.060 | 64 | 27.87 | 150.49 / 202.95 | 19.38 |

Both Immediate calls arrived before the Routine event finished staging and within the 250 ms target. Both ingestion p95 values exceeded 50 ms, despite low checkout waits. Earlier runs during concurrent development measured 71.63 and 52.00 ms respectively. These local runs measure through final delivery. They do not measure a second loss arriving during the final large dispatch transaction, or establish a production latency guarantee.

On a freshly populated database the original qualification join across gaps, streams and assignments sometimes exceeded the 15-second database timeout. Large runner events now load eligible gaps and check their stream and assignment IDs separately under the same loss lock. The 5,000-member opening and withdrawal run completed without a timeout after that change. Keep the ingestion target open and repeat on representative hardware before cutover.

The following two sections record earlier runs **without the periodic loss sweep**. Use the [sweep measurements](#outages-with-the-periodic-loss-sweep) for the current workload. The earlier results isolate contention during dispatch.

### Changing outages and large Immediate alerts

The original `--outage immediate 10`, `--outage routine 10` and `--outage changing 10` runs each used 5,000 interruptions, two loopback destinations, real queues and a separate runner offering 10 reports/s. Time starts when the loss transaction commits. The changing run withdraws an output about every two seconds until both receivers have an opening. It reached staging version 11 with nine withdrawals. Both receivers got one opening covering 4,991 interruptions.

| Scenario | First call per receiver ms | Ingest p95 ms | Reports / achieved per s | Large admission ms | Large receipt ms |
| --- | --- | --- | --- | --- | --- |
| Immediate | 152 / 160 | 50.93 | 188 / 8.99 | 683 / 639 | 252 / 232 |
| Routine | 17,995 / 19,353 | 49.24 | 176 / 8.96 | 627 / 638 | 232 / 229 |
| Changing Routine | 20,965 / 22,201 | 224.34 | 196 / 8.35 | 649 / 581 | 211 / 223 |

The large Immediate event delivered one initial member per destination. The initial admissions took 19–20 ms each and receipts took 3 ms each. The two summaries arrived after 19.35 and 20.62 seconds with 4,999 new members and 5,000 currently authorized active interruptions. The profile checks that every attempted member appears exactly once and has an accepted receipt.

A separate `--outage immediate 40` run measured first calls at 207 and 220 ms. Ingestion p95 was 76.27 ms over 791 samples at 35.45 reports/s. Large admissions took 628 and 694 ms and receipts took 248 and 259 ms.

The transaction columns use `[:mondek, :monitoring_dispatch, :transaction]` telemetry. They approximate time under the monitoring lock, starting after acquiring it and loading the native owner for admission, or just after acquiring it for receipt, and ending before commit. They exclude queueing, database lock waits before acquisition and receiver I/O. Paired values are in phase completion order. These are individual local runs. They do not isolate the cost of the concurrent withdrawal reducer and comparison.

Three of these four runs missed the 50 ms ingestion p95 target. A repeat with the global exclusive lock measured 219.38 ms ingestion p95 and 208.85 ms p95 in monitoring lock queries during changes. The longest lock query took 591.13 ms. This implicated contention even though the pool was available.

### Runner isolation during large admissions

The [runner lock protocol](TRANSACTIONS-AND-LOCKS.md) keeps admission and receipt atomic for the entire authorized group. Unrelated runners can now submit reports during those transactions. The same runner still waits. A sweep, a coverage delivery or a queued exclusive writer can also delay reports. Keep the 50 ms ingestion, 5 ms checkout and 250 ms healthy first-call targets.

The subsequent `--outage changing 10` and `--outage changing 40` runs each submitted an independent CRIT report when the first large admission has locked its members. The profile waits for the Immediate health call and its durable receipt. Urgent timing starts just before constructing the report and includes controller ingestion through commit. Background ingestion timing excludes report construction. Neither includes HTTP ingress. At 10 and 40 offered reports/s respectively the calls took 152.68 and 125.68 ms from report start, including 39.11 and 27.50 ms for ingestion. Both runs withdrew 11 outputs. The two receivers got 4,991 and 4,990 members as the authorized set changed between admissions. The profile checks accepted membership and rejects duplicate attempts.

| Scenario | Offered / achieved per s | Reports | Ingest p95 ms | Checkout p95 ms | Loss lock SQL p95 / max ms | Large admission ms | Large receipt ms |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Routine | 10 / 9.90 | 194 | 22.51 | 0.17 | 2.44 / 15.00 | 626 / 613 | 220 / 228 |
| Immediate | 40 / 39.44 | 812 | 20.99 | 0.08 | 2.49 / 15.73 | 608 / 600 | 218 / 252 |
| Changing | 10 / 9.86 | 261 | 27.74 | 0.12 | 2.77 / 20.16 | 680 / 601 | 226 / 210 |
| Changing | 40 / 39.38 | 1,038 | 29.05 | 0.10 | 3.45 / 56.01 | 631 / 604 | 200 / 221 |
| Changing with unrelated coverage gap | 10 / 9.86 | 261 | 32.17 | 0.14 | 1.57 / 19.77 | 678 / 613 | 211 / 233 |
| Changing with unrelated coverage gap | 40 / 39.46 | 898 | 25.00 | 0.07 | 1.58 / 12.56 | 603 / 581 | 218 / 225 |

Loss lock SQL measures the sum of monitoring advisory query durations per background report, including round trips and any predicates in those statements. It excludes other reducer work. The Immediate first calls arrived in 158 and 170 ms. Large groups still occupy their own runner for hundreds of milliseconds.

The first four rows were measured before the final coverage refinement. The first version serialized all runner changes when any coverage gap existed. Adding a synthetic unrelated gap to the changing workload (`--outage coverage 10`, without the urgent report) pushed ingestion p95 to 55.87 and 105.49 ms. The revised coverage guard permits concurrent runner changes unless a runner can trigger coverage reconciliation.

A final repeat of `--outage changing 40` with that guard measured 25.56 ms ingestion p95, 1.19 ms advisory SQL p95 and 0.08 ms checkout p95 over 1,039 reports at 39.45/s. The urgent call arrived in 134.83 ms including 36.44 ms for ingestion. Large admissions took 602 and 641 ms and receipts took 213 and 203 ms. These local runs exercise unrelated runners. They do not establish latency for the outage runner, concurrent cross-source restoration or two simultaneous large outages.

### Outages with the periodic loss sweep

Independent review measured 311–347 ms ingestion p95 at 10 reports/s after adding the periodic sweep to the single-outage runs. This also affected an existing outage with no routing activity (338 ms). The sweep held one exclusive monitoring lock across every runner. It now commits each runner separately and checks for coverage work before requesting the exclusive lock. This matters because a queued exclusive request behind a large admission also blocks later shared requests. In a preliminary changing run the longest ingestion lock queries reached 394 ms even after separating the runner transactions.

Use the same routed profile with `--outage KIND RATE` where RATE is 10 or 40 and KIND is listed below. The profile runs `MonitoringLoss.reconcile/0` with the production one-second pause after each pass. It leaves other housekeeping disabled. A synthetic catalogue supplies 5,000 confirmed output declarations. In `healthy` all 5,000 outputs have fresh evidence and the profile checks that no gaps or incidents exist after 15 seconds. In `coverage` one excluded declaration adds a missing scope during withdrawals. In `double` a second runner adds another 5,000 interruptions. Each receiver must accept both complete groups. Other runs use one 5,000-output outage.

The ingestion target applies to separate reporting runners. Sweep duration includes the runner transactions. Coverage time includes the shared check, any wait for exclusive access and the reconciliation transaction when needed. The lock column measures the maximum summed advisory SQL duration for one background report. All times are milliseconds.

| Kind | Offered / achieved per s | Reports | Ingestion p95 | Checkout p95 | Lock max | Sweeps | Sweep median | Coverage median / max |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| healthy | 10 / 9.91 | 149 | 33.89 | 0.12 | 1.71 | 12 | 253.99 | 10.47 / 13.43 |
| routine | 10 / 9.86 | 255 | 29.58 | 0.15 | 3.95 | 18 | 362.74 | 10.80 / 14.78 |
| immediate | 10 / 9.89 | 264 | 29.56 | 0.14 | 5.93 | 19 | 343.39 | 11.46 / 20.12 |
| changing | 10 / 9.91 | 293 | 34.56 | 0.09 | 8.71 | 20 | 366.81 | 11.12 / 15.02 |
| changing | 40 / 39.53 | 1,191 | 33.19 | 0.09 | 15.89 | 20 | 407.18 | 10.74 / 32.32 |
| double | 10 / 9.87 | 550 | 37.41 | 0.10 | 18.84 | 33 | 628.28 | 12.08 / 17.75 |
| coverage | 10 / 9.74 | 292 | 38.29 | 0.14 | 139.52 | 20 | 384.56 | 40.75 / 186.57 |
| coverage | 40 / 39.26 | 1,177 | 41.50 | 0.10 | 165.93 | 20 | 439.19 | 34.15 / 180.09 |

The Immediate first calls arrived in 151 and 158 ms. The two Routine calls arrived in 23.3 and 24.6 seconds. During changes at 10 and 40 reports/s, the urgent health call took 128 and 133 ms from report start, including 34 and 32 ms for ingestion. With two simultaneous outages, both receivers had accepted both groups by 55.7 seconds after the initial sweep finished. That clock excludes time between the first and second runner commits.

The first active coverage run at 10 reports/s measured 84.21 ms ingestion p95. The simulated withdrawal still used the same exclusive coverage lock as a report that could restore coverage. The final coverage runs use shared ownership reads for withdrawals. Reports which can restore coverage still serialize with those reads.

### Independent sweep measurements

The independent review of `869b12b..42d23f2` repeated the sweep workload with real workers and loopback receivers. Ingestion p95 was 28–35 ms for the healthy, changing, Routine, Immediate and two-outage runs. With 300 idle runners the median sweep took 1,635 ms and ingestion p95 was 29 ms at 10 reports/s. The sweep interval is measured from completion, so longer sweeps also delay the next pass.

**Simultaneous coverage loss exceeded the ingestion target.** During a changing outage at 10 reports/s, 1,000 outputs lost coverage together. Ingestion p95 reached 56 ms against the 50 ms target. One coverage step took 1.7 seconds and one report waited 1.6 seconds. Subsequent coverage steps took about 68 ms. Recheck initial gap creation and steady-state processing separately before deployments with thousands of simultaneous exclusions.

**Same-runner contention can delay summaries.** Across five outage runs, delivery reached its 60 ms lock timeout 43 times while competing with that runner’s sweep and staging. Each timeout deferred the attempt by one second. Every message was delivered. The Immediate first calls arrived in 146 and 158 ms, and an urgent health report reached its receiver in 124 ms from report start.

These are individual local runs. Keep the 50 ms ingestion p95 target for unrelated reporting runners and the 250 ms healthy Immediate call target. Neither is a bound on individual waits.

## Routine batching prototype

The prototype selected 100 members. The [corrected admission profile](#seven-repetitions-at-100-members) qualified this cap for latency. The other cutover gates still apply. The [local profile](ACCEPTANCE-COVERAGE.md) met the pre-schema limits on Apple silicon with PostgreSQL 18 in Compose and a 12-connection pool. These are single-run engineering measurements. Recheck with the implemented eligibility, ownership, receipt, repair and queue paths before rollout.

The profile rotates 40 CRIT reports/s over the same assignments that a single worker repeatedly locks for simulated raw JSON batches. All 1,200 reports committed as current at the offered rate. Ingestion includes report construction and commit. Scheduled latency starts at the planned arrival, including generator lag. Hold time starts just before requesting owner locks and ends after commit or rollback. Times below are milliseconds.

| Scenario | Reports | Ingestion p95 | Scheduled p95 | Commits / aborts | Hold p95 committed / aborted | Transaction p95 committed | First commit |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Cold | 400 | 34.49 | 35.58 | 87 / 48 | 29.25 / 5.23 | 32.40 | 92.57 |
| Warm | 400 | 28.62 | 29.62 | 54 / 78 | 32.20 / 5.40 | 35.53 | 262.14 |
| First owner busy | 200 | 32.32 | 33.65 | 23 / 42 | 27.32 / 5.48 | 30.00 | 396.96 |
| Last owner busy | 200 | 30.96 | 32.10 | 28 / 40 | 27.74 / 5.47 | 31.02 | 321.87 |

Cold trials loaded two fixture revisions, each with 5,000 host mappings and 100 grants, before each transaction. Loading, decoding, indexing hosts and compiling the projects took 27.05 ms p95. Warm trials reused both compiled revisions. Loading asserts that the process is outside a transaction. Each successful freeze recorded 24 Repo query events. The gate requires ingestion p95 at most 50 ms, warm committed hold p95 at most 100 ms and a first 99-member commit within five seconds with one blocked owner.

The last two scenarios held an assignment lock continuously, drove reports on the other 99 owners and excluded the contended owner after three failed acquisitions. The profile checked every committed summary, attempt set and credit delta, then dropped its database. One abort hit the 50 ms acquisition budget. The others found locked owners. A separate cumulative-delay check verified rollback of a pending debit. The warm worker often collided with ingestion and retried after 50–150 ms jitter. The faster preparation did not translate into more commits. Track retry counts and oldest queued age under real workloads.

This probe uses real activation, maintenance, topology and recipient guards, ordered assignment locking, open incidents, maintenance lookup, acknowledgement controls and projected permissions. It assumes stable eligible individual failures. Host indexing, the two-revision cache, split counters and batch writes are local fixtures. It does not exercise complete direct-path eligibility parity, actual collection windows, durable fallback, case takeover, receiver calls or receipt settlement. The busy scenarios repeatedly commit the surviving set to sustain load. They measure database progress only.

## Routine dispatch qualification

Run in the controller test environment with isolated PostgreSQL and manual background queues. These tests use disposable fixtures and a loopback HTTP receiver. The queue profile starts one temporary Oban producer. Allow about two minutes for the set.

```sh
MONDEK_BURST_PROFILE=1 mix test test/mondek/notification_collection_test.exs test/mondek/monitoring_qualification_test.exs --only burst_profile --only queue_profile
```

These historical measurements used a full 100-member window with one assignment locked throughout dispatch. The test drives 99 reports on the other assignments at 40 reports/s and measures p95 from scheduled report time. It checks the count received by the loopback destination and times completion including local receipt handling. The independent installations match the prototype contention topology. These are individual local runs with one real freeze per scenario.

| Locked assignment | Scheduled ingestion p95 | 99-member dispatch |
| --- | ---: | ---: |
| First | 18 ms | 443 ms |
| Last | 35 ms | 525 ms |

The one-slot queue test puts four ten-second jobs ahead of twelve collected services and verifies exactly one raw summary with twelve accepted attempts. A separate 5,000-interruption fixture creates 10,000 routed messages, starts monitoring dispatch and verifies zero collection members and zero shared claims.

The original single-runner stress case allowed eight concurrent requests from one installation. [Review 7](#serial-uploads-and-pooled-ingestion) replaced this synthetic workload. Reports for the same installation serialize on its runner row. One paired run measured 74 and 27 ms scheduled p95 with first and last owner blocked, respectively. Both summaries arrived within one second. Earlier runs also exceeded the 50 ms ingestion target. The independent 3b.2 review repeated each topology six times. Five independent-runner runs measured 24–39 ms and one reached 75 ms. Five single-runner runs measured 25–44 ms and one reached 92 ms. Both workloads remain open against the 50 ms target until 3b.3 remeasurement. Profile baseline ingestion and transaction time separately before attributing the delay to a specific operation. Repeat on the finished retry and settlement path before rollout.

### Routine retry qualification

The one-slot queue fixture now makes the first call return a headerless 503 after the four ten-second jobs. It requires the very same ID and body on the successful retry. The queue and 5,000-interruption control both passed during 3b.3. With the first and last owner locked respectively, the independent-runner profile measured 26 and 79 ms ingestion p95 and 415 and 462 ms dispatch. The second sample exceeded the 50 ms gate. Keep live apply disabled pending further qualification.

A repeat of both independent-runner profiles and the queue scenario passed. With the first and last owner locked, scheduled ingestion p95 was 35 and 23 ms and dispatch took 448 and 591 ms respectively. The earlier threshold miss remains unresolved.

### Comparing dispatch with a baseline

For a smoke test use the same profile, seed, runner topology and locked owner for both measurements. Use the [pooled comparison](#serial-uploads-and-pooled-ingestion) for the latency gate. The baseline still stages and seals the window and drives the same 99 scheduled reports at 40/s. It omits the closer and checks that there are no attempts. Unset `MONDEK_BURST_RUNNERS` for independent installations.

```sh
export MONDEK_BURST_PROFILE=1 MONDEK_BURST_RUNNERS=single
MONDEK_BURST_BASELINE=1 mix test test/mondek/notification_collection_test.exs --only burst_profile --seed 51201
mix test test/mondek/notification_collection_test.exs --only burst_profile --seed 51201
```

The first local pair after review 5 produced the following scheduled ingestion p95 values.

| Locked owner | Baseline | With dispatch | Dispatch duration |
| --- | ---: | ---: | ---: |
| First | 39 ms | 185 ms | 657 ms |
| Last | 145 ms | 132 ms | 555 ms |

Three of four observations exceeded 50 ms. This pair includes an outlier even without dispatch. Review 5 also found a higher single-runner median with dispatch over six samples. Profile runner serialization and general scheduling variance separately before enabling batching. Keep the 50 ms threshold on both runs.

Run `MONDEK_BURST_FAULTS=1 mix test test/mondek/notification_collection_test.exs --only burst_fault` on an isolated test database for a real 30-second webhook timeout and a killed opening with a concurrent closure worker. SMTP rejection, manual retry after fallback and flap entry run in the ordinary suite.

### Admission after review 6

The paired profile measures 99 scheduled reports at 40/s with no blocked owner and with the first or last owner blocked. Smaller windows cycle the free assignments with increasing sequences. A blocked owner leaves one fewer member in the delivered message. The baseline uses the same offered load and sealed window without dispatch. Each dispatch run checks actual receiver membership by count and includes settlement in elapsed time.

Each `Burst reports` JSON record includes scheduled latency, start lag, runner and assignment locking query durations and remaining SQL time per report. The phase trace measures from immediately before requesting assignment locks through commit or rollback, including the final database round trip. It separates freeze, retry when exercised and settlement. SQL time includes Ecto queue and decode time. The residual includes scheduling and application work. Query duration alone cannot identify how long PostgreSQL waited on a lock. No payloads, query text or parameters are recorded.

The original 99-member single-runner freezes used 44 statements in 87.7 and 79.4 ms. Combining writes and reusing loaded targets reduced that to 35 statements in 63.3 and 83.9 ms. Moving tentative projection work outside the locks retained the 35 statements. The following runs include the latter change. Cold means the first scenario in a fresh test VM. Warm means subsequent scenarios, with no flush of PostgreSQL or OS caches. Projects are compiled once per distinct revision per operation. There is no cross-call authorization cache.

Each pair is baseline / dispatch in milliseconds of scheduled ingestion p95. Warm ranges summarize the individual runs, with no averaging of threshold misses. The final column is the range of successful freeze times in milliseconds across cold and warm runs.

| Cap | Layout | Cold | Warm | Freeze |
| ---: | --- | ---: | ---: | ---: |
| 100 | Single | 24 / 75 | 15–16 / 16–26 | 54.1–64.0 |
| 100 | Independent | 24 / 29 | 15–17 / 17–22 | 53.8–64.2 |
| 50 | Single | 24 / 25 | 15 / 15–20 | 43.6–59.4 |
| 50 | Independent | 24 / 60 | 15–16 / 17–18 | 43.4–45.1 |
| 25 | Single | 25 / 25 | 15–16 / 14–27 | 30.4–39.2 |
| 25 | Independent | 24 / 25 | 15–16 / 15–17 | 30.1–38.9 |

The initial comparison favored 25 members. Each size had one cold pair per layout. There were five warm pairs per layout at 100 and 25, two at 50. Across 30 dispatch runs all 30 successful freezes and 30 settlements (10.9–24.1 ms) were below 100 ms. Separately, 68 aborted freeze acquisitions took 1.5–7.9 ms and 70 aborted settlement acquisitions took 0.7–1.3 ms. These successful loopback calls did not exercise a receiver retry.

At 100 members, the single-runner cold miss included one 132 ms report with 78 ms of other SQL. Subsequent runner locking queries reached 54 ms. Later a 60 ms assignment query was followed by a 47 ms runner query. This is consistent with serialization amplifying a stall. At 50 members on independent runners, one report spent 57 ms on its assignment and 75 ms on other SQL. The next three spent 45–96 ms on other SQL with runner queries below 2 ms. The origin of those stalls remains unresolved. Smaller batches reduce exposure but cannot guarantee the absence of unrelated stalls.

A final test temporarily changed packing and first admission to 25, sealing automatically at capacity. The same six paired scenarios recorded single-runner p95 of 24 / 25 cold and 15–16 / 16–83 warm, and independent p95 of 25 / 24 cold and 15 / 15–16 warm. Successful freezes took 29.7–42.7 ms. The single-runner miss had no deliberately busy owner. Delivery including settlement finished at 78 ms. Reports 34–40, scheduled from 825 through 975 ms, took 54–136 ms. The first two spent 77–79 ms in other SQL and subsequent runner queries took up to 52 ms. This stall occurred well after the worker completed. Reverting the trial cap keeps all three candidates available for investigation.

**No tested cap cleared every run under the original rule.** Across both experiments, three of 36 dispatch runs exceeded 50 ms and none of 36 baseline runs did. This triggered the design review below. Repeat paired runs on a quiet host with a shared monotonic timeline for worker phases, report queries and pool waits. Correlate outliers with PostgreSQL wait events and host scheduling before choosing a cap or changing a gate.

To reproduce the initial size comparison use Mondek `928714f` with the paired commands above, seed 51201 and `MONDEK_BURST_SIZES=100,50,25`, then repeat with `100` and `25` individually in fresh processes. The profile seals smaller windows at their deadline. It requires ingestion p95 at most 50 ms, delivery within five seconds and each successful lock interval at most 100 ms. The 25-member automatic seal experiment additionally used 25 for packing, splitting and first admission, preserving frozen retries.

### Serial uploads and pooled ingestion

Review 7 confirmed the old runner-row queue with `pg_blocking_pids`. One request waiting for an assignment blocked subsequent requests from the same runner. The Python runner has a single upload loop, so the profile now sends ready reports in order, at most 32 per upload, then waits 100 ms after success. All fixture batches fit the 240,000-byte spool limit. The independent layout still drives separate installations with one report per request. Both use 99 reports arriving every 25 ms and call `Monitoring.ingest` directly without HTTP. The reviewer separately observed a VM pause and a WAL write stall at smaller caps. Neither establishes the cause of the earlier local misses.

Run on an idle host in the controller test environment against an isolated database. Keep the four logs together in a fresh directory. A successful ExUnit run verifies the workload. Only the comparison command evaluates the latency thresholds.

```sh
export MIX_ENV=test MONDEK_BURST_PROFILE=1 MONDEK_BURST_RUNS=7 MONDEK_BURST_SIZES=100
logs=$(mktemp -d)
for layout in single independent; do
  for baseline in 0 1; do
    MONDEK_BURST_RUNNERS=$layout MONDEK_BURST_BASELINE=$baseline \
      mix test test/mondek/notification_collection_test.exs --only burst_profile --seed 51201 \
      > "$logs/$layout-$baseline.log" 2>&1 || break 2
  done
done
mix run --no-start profiles/notification_burst_gate.exs "$logs"/*.log
```

Each repetition covers first, last and no blocked owner. The original comparison used three repetitions per layout with and without dispatch. The larger cohort uses seven. Set `MONDEK_BURST_RUNS` for both collection and comparison to check the expected repetitions. Keep every observation, including the first after startup. Compute nearest-rank p95 from the underlying observations in each cell. Do not average percentiles.

- For independent installations require scheduled report p95 at most 50 ms in both cells. Review any individual scenario above 50 ms even if the pool passes.
- For one runner compare upload transaction latency, excluding time waiting to form batches. Require dispatch p95 within 25 ms of baseline. Treat a combined runner and assignment locking query time above 100 ms in any dispatch upload as a review signal. This is a conservative upper bound on lock waits, including other database work.
- Check worker lock interval p95 against 100 ms separately per layout, phase and outcome. With nine commits, nearest-rank p95 is the maximum. Keep the five-second delivery deadline per scenario.

The observer samples PostgreSQL lock and WAL waits with backend and blocker IDs, plus a separate BEAM heartbeat, at approximately 10 ms intervals. Gaps of 30 ms or more are recorded. The report lists overlapping evidence for slow independent scenarios. A heartbeat gap alone cannot establish that the entire VM paused. Brief waits may be missed. The sampler adds load and runs in baseline and dispatch alike.

#### First corrected comparison at 100 members

All 36 scenarios completed with 99 current reports each. Units are milliseconds. Each cell contains nine scenarios. The independent p95 includes scheduling delay. The single-runner p95 measures the whole upload transaction.

| Layout | Baseline p95 | Dispatch p95 | Dispatch lock queries, maximum per request | Freeze commit p95 | Settlement commit p95 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Independent, 891 requests per cell | 15 | 20 | 69.0 | 83.5 | 29.5 |
| Serial, 163 baseline and 162 dispatch uploads | 53 | 62 | 54.9 | 127.3 | 55.7 |

Independent scenario p95 never exceeded 26 ms. Serial upload p95 rose 9 ms. Rollback p95 for freeze and settlement was 4.6 and 2.2 ms across 34 and 13 independent attempts, and 3.6 and 1.6 ms across 27 and 24 serial attempts.

**The first cohort missed the worker limit.** Serial run 2 with no deliberately blocked owner took 127.312 ms from the owner query through freeze commit. Its 35 queries accounted for 99.771 ms. The sampler saw one transaction ID wait and no WAL or heartbeat stall. This does not identify which part of the freeze was slow. The other eight serial freezes took 61.8–70.8 ms. Retain the miss. This prompted a second, predeclared cohort with per-statement timing on the wait sampler timeline. At least 21 freezes per layout (seven repetitions) let nearest-rank p95 distinguish a single outlier from repeated misses. Keep the 100-member cap and the 100 ms limit.

#### Seven repetitions at 100 members

Each group contains 21 scenarios, seven per owner position. The cohort was specified before measurement and is evaluated separately from the original nine scenarios. The second-highest of 21 successful freezes is nearest-rank p95. All thresholds are unchanged.

Each worker interval in `Burst reports` now records the PostgreSQL backend ID and the start offset in microseconds from the scenario origin. Its statements have a one-based ordinal, completion offset and Ecto total, queue and decode times in microseconds. The comparison prints the three longest statements and the largest gap before a statement for the longest successful freeze in each dispatch group and for intervals over 100 ms. Gaps include application work, scheduling and instrumentation. Wait samples use milliseconds from the same origin. Matching the backend distinguishes a worker waiting from a worker blocking another session. No statement text, parameters or results are stored.

**The corrected latency gate passed at 100 members.** All 84 scenarios completed. Each group admitted 2,079 current reports at an offered rate of 40/s. No report was dropped. All 42 dispatches delivered the expected member count within 961 ms including settlement. Times below are milliseconds.

| Layout | Baseline p95 | Dispatch p95 | Max dispatch locking queries per request | Freeze commit p95 | Max freeze | Settlement commit p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Independent, 2,079 requests per group | 15 | 20 | 63.7 | 65.0 | 70.0 | 24.5 |
| Serial, 378 uploads per group | 54 | 64 | 72.7 | 76.6 | 77.8 | 32.7 |

For independent runners, freeze and settlement rollback p95 was 5.1 and 1.6 ms over 61 and 30 rollbacks. For serial uploads it was 4.2 and 1.3 ms over 54 and 57 rollbacks. Each successful freeze used 35 statements. Statement 32, the credit debit and attempt and link inserts, had the highest median at 10.0 ms independent and 10.2 ms serial. The earlier 127.3 ms freeze did not recur. Its cause remains unknown.

One independent dispatch scenario reached 51 ms scheduled ingestion p95 (repetition 5, first owner busy). The report due at 275 ms took 51 ms, including 38.9 ms on its assignment query. PostgreSQL samples showed the freeze backend blocking other transactions between 290 and 314 ms. Dispatch finished at 361 ms. Four more reports due at 1,075–1,150 ms took 75–140 ms, overlapping a 40 ms heartbeat gap and database sampler gaps of 62 and 47 ms. This later cluster falls outside the worker interval. The evidence supports a scheduling or database stall but cannot isolate its cause. All samples remain in the pooled result.

Each of the four test processes also logged a sandbox connection disconnect for `Mondek.Supervisor` at its 120-second ownership timeout. The independent dispatch disconnect appeared in the log for repetition 5 with the last owner busy, a different scenario from the 51 ms observation. No scenario failed or required a rerun. These local measurements exclude HTTP and do not replace the live queue, capacity, UI or upgrade rehearsals. Live apply remains disabled.

### Routine window capacity rehearsal

The [routed profile commands](ACCEPTANCE-COVERAGE.md) run in a fresh test database with a 12-connection pool, a named Oban instance, the notification scheduler and loopback HTTP. Each of 100 hosts has ten Routine WARN messages at a single destination. The fixture uses 1,000 distinct target mappings on one installation. It pins a test policy directly in the disposable database. Live policy apply was disabled during this trial. The two Routine delivery slots at the destination are separate from its reserved Immediate slot and from the staging queue.

#### Already staged backlog

For `off` and `on`, the profile prepares the reports and stages the obligations before releasing delivery. In the batched case it aligns candidate eligibility and deadlines at release. The first two Routine requests occupy both slots for ten seconds. An unrelated CRIT goes to the same receiver. Another goes to a peer while three Routine transaction permits are occupied by case-lock contenders. Arrival times use the controller's monotonic clock, including ingestion for each Immediate call. These are individual runs.

| Measurement | Off | On |
| --- | ---: | ---: |
| Input preparation including staging | 33.00 s | 33.15 s |
| Routine calls | 1,000 | 100 |
| First Routine call from release | 0.20 s | 31.08 s |
| Last Routine call from release | 52.38 s | 44.68 s |
| Immediate at busy receiver | 146.5 ms | 192.0 ms |
| Immediate during case contention | 160.3 ms | 103.9 ms |
| Pool checkout p95 | 0.80 ms | 0.69 ms |
| Lock or statement timeouts | 0 | 0 |

All 1,000 staged members joined within 4.31 seconds. Each summary held ten members. Maximum close-to-admission was 14.68 seconds, including the receiver backlog. Maximum closer job selection lag was 11.09 seconds and maximum receipt-to-settlement was 26.2 ms. Both Immediate measurements stayed below the 250 ms target. The pair does not establish a bound on the latency difference. All Routine bodies matched the projections. The profile checks delivered status, accepted attempt counts, credit expenditure, claim release and parked job completion.

#### Including staging

The `live` mode ingests the reports, then aligns the captured events to one eligibility time before starting workers. It leaves the entire staging queue in the timed path and uses a healthy receiver. The 30-second budget includes queueing, staging, collection and scheduler delay. A late candidate goes direct. A timely singleton can also go direct. Job selection uses database timestamps and may reflect a later attempt when Oban retries.

| Staging workers | Input preparation | Latest staging | Latest successful join | Missed joins | Direct calls | Total calls |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 2, initial | 14.80 s | Unmeasured | 29.96 s | 9 | 10 | 109 |
| 3, trial | 14.47 s | 25.44 s | 25.51 s | 0 | 0 | 100 |
| 2, concurrent fault test | 15.90 s | 32.53 s | 29.99 s | 74 | 74 | 167 |
| 2, heavy host load | 94.68 s | 80.08 s | 17.92 s | 914 | 914 | 923 |
| 3, after load subsided | 14.70 s | 23.19 s | 23.29 s | 0 | 0 | 100 |
| 2, quiet repeat | 14.51 s | 28.03 s | 28.11 s | 0 | 0 | 100 |

**The default staging capacity did not reliably meet the deadline.** Staging time is sampled on member insertion, before the transaction commits. Of the 74 missed joins in the concurrent run, 72 had already missed the deadline by insertion. Of the 914 misses under heavy load, 865 were already late. In the latter run pool checkout p95 rose to 3.75 ms and there were 48 lock or statement timeouts. All 1,000 messages still arrived. The latest successful join excludes late candidates, so it can decrease under extreme load. The load varied substantially between runs. Three staging workers passed both trials but were not tested under equivalent heavy load. Keep the 30-second budget and production worker counts unchanged pending further review.

#### Two-slot recovery and history

With two real Routine slots and one-second windows, the profile holds a ten-member opening at the receiver, lets a second opening finish and recovers one member of the first. The spare slot has to select and defer its closure without making an attempt. The test kills the first Oban executor before it can record the response. The profile uses the real 60-second abandonment interval. In the strengthened run, repair completed at 60.341 seconds and the recovery attempt started at 60.347 seconds from admission. The receiver got the exact nine remaining opening payloads plus the closure. Each retried opening spent two credits. Each other occurrence spent one. Both windows finished repair with 30 attempts, 20 acceptances and no claims. Another collection tick and 2.5 seconds of observation found no additional calls.

The [controller restart profiles](ACCEPTANCE-COVERAGE.md) use ten assignments, two destinations and 30-second collection windows. One run kills the controller with both closers executing before admission. The other kills it with two accepted receipts, 20 started attempts and 20 claims before settlement. PostgreSQL and the receiver stay up. A fresh VM starts the production Oban queues and Lifeline plugin. On direct PostgreSQL the recovery process took 124.9 and 126.9 seconds respectively, including startup, the two-minute rescue threshold and a final 2.5-second observation period.

With delayed PostgreSQL, the initial post-acceptance run passed at 1.017 ms added median cached query time. The pre-admission run passed at 1.357 ms, outside the 0.750–1.250 ms calibration range. A separate setup attempt exhausted PostgreSQL connections while other tests ran and never reached its checkpoint. These and the direct runs preceded the final check tracking each of the 20 original occurrence and job pairs.

With that check enabled, post-acceptance recovery passed at 1.144 ms in 126.8 seconds. **One concurrent pre-admission run failed the two-burst requirement.** Both original closers completed on attempt two but both windows degraded to empty. The database showed 20 direct members, 20 delivered occurrences and 20 accepted attempts. The profile timed out waiting for two settled bursts. The failed run did not retain calibration, admission counters or a verified receiver trace. It cannot establish the exact cause or rule out additional HTTP calls. Cold statement preparation and competing locks on the same assignments are plausible contributors. Future runs print admission counters and durable state even on rescue timeout.

Three standalone pre-admission runs passed with 600 µs requested per upstream chunk. Added median latency was 0.961, 0.916 and 1.051 ms respectively. Recovery took 127.3, 125.2 and 124.8 seconds. The first run preceded admission diagnostics. The next two each recorded three owner conflicts. The second also exhausted the admission budget once. Neither condition alone proves why the concurrent run degraded. An additional trial at 0.904 ms reached two repaired windows and 20 accepted attempts but failed during harness shutdown before final receiver verification. The standalone scheduler now stops before the repository. Keep the two-burst requirement and the 50 ms budget unchanged pending a rollout decision.

During development, a concurrent run at 0.762 ms with retry coordination but without collector coordination recorded seven budget failures, one cancellation and three busy owners. One window froze and ten members went direct. All 20 attempts were accepted with no remaining claims, but the strict two-burst check failed. Collector overlap can explain owner conflicts. It does not explain the budget failures. Subsequent intermediate pre-admission runs passed at 1.004 and 0.829 ms with one and zero busy owners respectively. Post-acceptance recovery passed at 0.893 ms. A concurrent healthy two-destination backlog missed 335 of 2,000 joins and failed the page target. These overlapping runs are diagnostic only.

At `abd1b43`, the following delayed runs ran serially after the healthy backlogs, without concurrent test suites. Each run delivered 20 messages in two calls, with no claims left and no contention releases. Added latency is the difference between cached relay and direct query medians. The final row settled existing receipts without a new admission.

| Crash point | Added latency (ms) | Recovery (s) | Budget failures | Server cancellations | Busy owners |
| --- | ---: | ---: | ---: | ---: | ---: |
| Before admission | 0.918 | 126.913 | 0 | 0 | 0 |
| Before admission | 0.874 | 127.048 | 1 | 1 | 0 |
| Before admission | 1.013 | 127.090 | 1 | 0 | 0 |
| After acceptance | 1.063 | 129.005 | 0 | 0 | 0 |

All three healthy two-destination backlogs formed 200 bursts each with zero missed joins, individual calls or contention releases across 6,000 messages. The slower destination's Immediate p95 was 147.703, 167.542 and 132.031 ms respectively. Busy owner counts were 2, 3 and 4. Budget failures were 0, 0 and 3. No server cancellations occurred. The host was on battery at the first run, with a one-minute load average of 5.25. These local runs meet the standalone thresholds. They do not establish that batching survives arbitrary concurrent load.

After a crash, individual delivery is an acceptable fallback when safe collection cannot finish within the existing deadline. Preserve each message’s delivery limits, eligibility and receipt checks. The controlled restart rehearsal still tests the stronger grouping target to catch regressions. It requires both original closers to complete on their second attempt, one ten-member burst per destination across both VMs, exact payloads, one accepted attempt and credit per occurrence, completion of all original member jobs and no remaining claims. These native tests do not cover packaged upgrades.

#### Populated upgrade recovery

Both [populated upgrade rehearsals](ACCEPTANCE-COVERAGE.md#populated-notification-upgrades) at `003a045` preserved nine historical messages, their jobs and evidence, and exactly five original claims through migration, retention and recovery. Each rejected all five injected faults before workers started. The scheduled job for the reservation used the control queue for its unavailable endpoint. An earlier fixture incorrectly assigned it to a generic queue, so startup reassigned it and the exact history check failed. The corrected fixture uses the expected queue and retains the strict comparison.

The pre-admission crash recovered in 127.079 seconds with 1.115 ms added cached query latency and two admission budget failures. Both windows froze. The post-acceptance crash recovered in 127.139 seconds with 0.895 ms added latency and no new admission. Each run recorded two calls, 20 accepted attempts and no remaining new claims. The six historical started attempts include an abandoned attempt and monitoring loss. These runs cover native release migration and worker restart. They do not measure packaged deployment time or the eventual delivery of paused historical work.

The extended rehearsal at `705e36b` also settles the old receipts. An initial attempt to execute them on the superseded parent correctly snoozed. The parent now restarts normally after both child processes exit. Recovery before admission took 127.158 seconds at 0.821 ms added latency and recovery after acceptance took 129.163 seconds at 1.141 ms. Neither recorded an admission timeout. Both preserved the two calls and 20 new acceptances. After recovery the upgraded worker settled the three historical attempts without another delivery or debit, including the direct receipt for a replaced message. Releasing the reservation left exactly the original native claim. Retention then deleted the old closed peer. The recovery timings exclude these final checks. See the separate [large-history measurements](NOTIFICATION-UPGRADE-PERFORMANCE.md) and [incomplete group checks](UPGRADING.md#check-a-stopped-0019-database).

With the group evidence check at `7fbd211`, both crash rehearsals rejected six injected startup faults, including removal of the final group member. After restoring that link they kept all five original claims, delivered 20 new messages in two calls and settled all three historical attempts. The pre-admission run recovered in 127.383 seconds and the post-acceptance run in 126.711 seconds. These runs overlapped and establish correctness only. A fresh [100,000-message profile](NOTIFICATION-UPGRADE-PERFORMANCE.md) took 207 ms for the migrations with validation enabled.

#### Discovery with populated history

Three sequential [plans rehearsals](ACCEPTANCE-COVERAGE.md) at `e0d9d2c` used fresh PostgreSQL databases. Temporary copies retain migrated indexes and checks. They omit foreign keys and triggers. Synthetic history contains 100,000 settled windows, bursts, members, occurrences and attempts each, with 200,000 completed member and closer jobs. Another 1,000 waiting members drive discovery. Ten real staged occurrences supply a separate simulated accepted burst for settlement. These are local database execution times with small synthetic payloads. They do not measure end-to-end scheduler latency.

| Query | Run 1 (ms) | Run 2 (ms) | Run 3 (ms) |
| --- | ---: | ---: | ---: |
| Due discovery | 0.428 | 0.423 | 0.471 |
| Repair | 0.048 | 0.056 | 0.051 |
| Staging, attempted | 0.054 | 0.078 | 0.059 |
| Staging, reusable interval | 0.083 | 0.080 | 0.068 |
| Settlement owner lookup | 0.061 | 0.060 | 0.052 |
| Settlement job update | 0.231 | 0.192 | 0.204 |
| 100 compatible cases of ten | 10.906 | 10.622 | 11.268 |
| One compatible case of 1,000 | 25.952 | 23.503 | 26.671 |
| Ten incompatible cases of 100 | 411.244 | 410.247 | 439.529 |

The due query read 500 due members, 100 dirty occurrences joined to active members and 100 closing windows before limiting the result to 50 partitions. Repair found ten completed closers needing replacement. Both staging paths consulted the interval index. An existing attempt ruled out reuse in the first. The second returned one interval. The settlement update completed ten scheduled jobs under a savepoint.

The staging fixture has one interval per synthetic incident. It does not cover repeated intervals on a single flapping incident. The owner lookup uses the real incidents table with only ten rows. These plans use specific parameter values. Cached production statements may switch to generic plans. Planning time is excluded and added 0.94–1.43 ms per case query.

Both compatible shapes passed the 100 ms limit on every run. The 100-case result covers one page of 50 groups. The plan visited 53 cases each time. The incompatible shape found no candidates after 99,000 peer occurrence lookups in each run. At this revision, case discovery ran synchronously before due discovery.

#### Bounded case discovery

At `0b43865`, the scheduler runs at most one case discovery task per controller independently of timed releases. The first probe starts after the initial scan. Completion schedules the next probe one second later. Native wakes do not start probes. Each discovery statement has a local 100 ms timeout. A cancelled active-case lookup falls back to paging the case ID index. A cancelled group lookup halves a multi-case page at the normal cadence. Successful pages double the limit again up to 50. A singleton timeout skips that case. Singleton and fallback timeouts increase the interval up to eight seconds, including across an empty wrap. Other task failures retry the same cursor after eight seconds. Waiting members remain discoverable on subsequent passes. Restart loses the cursor and resumes from the beginning.

A page selects up to 50 active cases. The query groups eligible messages by case, recipient, endpoint, policy revision, destination and payload excluding occurrence ID. A peer can lack a collection row. A group needs two distinct case memberships and a collected leader. Each pass offers up to 50 groups and resumes inside a case if necessary. Refused offers advance the cursor. The earliest collected leader stays first within its group until eligibility or membership changes. With one group per case and no timeouts, 500 active cases take ten pages, roughly ten seconds plus processing time. With successful active-case lookup, a deterministic test puts one slow case in each of 100 positions in turn. The scheduled delays before the last healthy case is offered total at most 20 seconds, excluding processing time. This bound applies only to one slow case in that fixture. Multiple slow cases or repeated page lookup timeouts may cost more than a 30-second collection window. Ordinary window delivery remains independent. The exact case worker still checks membership, authorization and credits under lock before transport.

Three fresh [plans runs](ACCEPTANCE-COVERAGE.md) used the same populated history. Each value sums PostgreSQL execution time for case selection and grouping on the first page. The 100-case shape selects 50 cases. The other shapes fit on one page. The 100 ms combined target is a rehearsal gate. It does not bound total task time, which includes round trips, planning, queue lookup and Oban insertion.

| Shape | Run 1 (ms) | Run 2 (ms) | Run 3 (ms) |
| --- | ---: | ---: | ---: |
| 100 compatible cases of ten | 11.946 | 12.142 | 11.979 |
| One compatible case of 1,000 | 6.246 | 6.788 | 6.197 |
| Ten incompatible cases of 100 | 9.077 | 9.177 | 9.152 |
| One incompatible case of 1,000 | 8.081 | 8.126 | 7.937 |

Both incompatible shapes returned no groups. Forced generic PostgreSQL plans also passed the same row and branch checks for staging history, interval reuse, settlement owner lookup and job updates. Their maximum execution time was 0.218 ms. The scheduling tests separately block discovery with real table locks and verify independent release of due, dirty and closing work.

After review, `0b43865` added 10,000 settled cases with batching enabled and 100,000 retained memberships. All their IDs sort before active cases. Three fresh runs of this larger fixture passed the same first-page target. A separate controller suite was running on the same host with its own PostgreSQL instance.

| Shape with retained cases | Run 1 (ms) | Run 2 (ms) | Run 3 (ms) |
| --- | ---: | ---: | ---: |
| 100 compatible cases of ten | 10.358 | 12.307 | 8.922 |
| One compatible case of 1,000 | 11.549 | 11.145 | 14.695 |
| Ten incompatible cases of 100 | 15.338 | 15.302 | 12.668 |
| One incompatible case of 1,000 | 15.433 | 13.966 | 13.181 |

#### Immediate health page during staging

**The 250 ms Immediate target failed with batching both off and on.** In each run the profile counted 1,000 available Routine staging jobs, then submitted a new CRIT for a separate assignment on the same runner. The receiver responded immediately. Timing starts at committed eligibility and ends at HTTP arrival. The staging lag uses the first staging job selection for the page event. Timestamps from different clocks can differ slightly.

| Mode | First Immediate call | Staging lag | Routine calls | Pool checkout p95 |
| --- | ---: | ---: | ---: | ---: |
| `page-off` | 26.952 s | 26.888 s | 1,000 | 0.689 ms |
| `page-on` | 27.910 s | 27.826 s | 100 | 0.719 ms |

Both runs passed payload, attempt, credit and receipt checks before failing the latency assertion. The batched run joined all 1,000 members within 27.91 seconds. Neither run logged lock or statement timeouts. The difference between two individual runs cannot establish the added cost of batching.

At this baseline, health events shared a single staging queue in `NotificationStagingWorker.enqueue!/1`. A reserved Immediate delivery slot only helps after a job leaves staging. Monitoring loss already selects a separate queue for urgent staging. Review urgency-aware scheduling for health events before rollout. Include replay, changes to routing or controls, multi-recipient events, unresolved urgency and starvation of Routine work. Preserve admission checks and measure ingestion overhead before adopting any new classification on the capture path.

#### Compiled policy reuse before changing staging queues

Each controller keeps up to four immutable revisions in a supervised ETS table, evicting the oldest insertion first. The key combines the Repo process and revision. Each Repo must remain bound to one database history. Stop controllers before restoring or replacing that history. Tests that truncate policy history restart the cache owner. A restart during a fill invalidates the old table reference.

Only committed reads outside transactions populate the table. Staging warms its pinned revision before taking locks. Transactional readers can hit the table but handle misses on their own connection without publishing. On a ready controller, queue reconciliation checks the live revision about once per second and reloads it on a miss. Comparison-only policies and evicted historical revisions can still compile repeatedly when read exclusively inside transactions. Concurrent misses can duplicate compilation. Entries hold the compiled project and recorded endpoint identities, including an empty pair for a removed policy. Current revision, live flags, mounted identities, restrictions, acknowledgements and admission remain fresh. Unpublished manifests still compile independently.

Run from the controller with the same isolated PostgreSQL setup as the windows rehearsal.

```sh
MIX_ENV=test PGPORT=55433 mix run --no-start profiles/notification_routed.exs --windows cache 1000
MIX_ENV=test PGPORT=55433 mix run --no-start profiles/notification_routed.exs --windows cache 5000
```

Each probe replays one Routine health report, staging and direct admission under rollback 25 times per condition. The updated probe also measures five full uploads of 32 reports per condition. A cold transaction reuses the active project when pinned to the same revision. A warm transaction also has a populated table. The probe checks isolation by looking up revision 2 in a second disposable database where it represents removal.

| Host mappings | Capture cold / warm | Stage cold / warm | Admit cold / warm | Mean warm lookup over 200 reads | ETS bytes for one entry including table |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1,000 | 29.33 / 17.72 ms | 18.73 / 15.11 ms | 20.92 / 15.80 ms | 38 µs | 198,576 |
| 5,000 | 19.59 / 17.50 ms | 32.18 / 14.67 ms | 36.51 / 15.90 ms | 183 µs | 958,448 |

Times for each phase are medians from one isolated run before health classification was introduced. Each staging and admission series went from 25 persisted manifest reads and compilations to zero after warming. Capture made zero reads in both conditions. Its timing varies independently of caching. The lookup includes copying into the caller. ETS accounting excludes caller heaps and externally referenced binary storage.

In paired local `--windows live 100` runs with two workers, latest join fell from 28.08 s at `3ea400d` to 21.26 s. Both runs delivered 1,000 members in 100 calls with zero misses, direct sends or lock timeouts. Preparation took 14.47 and 14.81 s. Maximum close-to-admit time rose from 4.56 to 6.23 s, including closer selection of 2.09 and 3.57 s respectively. Total drain took 34.59 and 36.29 s. A faster individual admission does not establish faster backlog drain.

The increase in total drain did not recur in four independent review pairs. Cached runs drained in 33.94–34.83 s with zero misses. Baseline runs drained in 35.22–55.21 s with 8, 400, 0 and 0 misses. The instrumented pair recorded 4,106 manifest loads before caching and six afterwards. Each window waits 30 seconds from its first join, so much of total drain is fixed. Compare last staging completion and latest join for staging throughput, then closer selection and close-to-admit for delivery. These runs do not qualify live apply.

#### Dedicated Immediate health staging

One `notification_staging_immediate` worker runs alongside two `notification_staging` workers per controller. The split applies to health events under live policies. Monitoring loss retains its two separate staging queues. Receiver slots are unchanged.

Capture and comparison use the event's pinned policy and frozen evidence. A single mapped Immediate failure anywhere in the event selects the Immediate queue for the entire job. Health preferences use the same severity, impact and override resolution as routing. Supporters count for scheduling even when live controls may hold or deny them. Staging and delivery still enforce current eligibility, grants, restrictions and destination identity. Explicit recoveries, unspecified urgency and events without an Immediate failure use Routine staging. An Immediate alert's recovery may therefore wait behind Routine work. A shared condition that loses one supporter while another still has an Immediate failure remains Immediate.

A wake during an active job increments its version and preserves its queue. A version mismatch on completion sends the same job through another pass. Old jobs keep their original queue across upgrade. Replayed reports do not create new jobs. A new staging pass after completion uses the pinned policy even if a newer policy has changed the urgency.

Health capture now consults a compiled project. Under the activation lock, one upload lazily retains one revision in the ingestion process and discards it on return or rollback. This also covers condition continuity. A cold transactional miss still cannot populate the shared table.

With `--windows cache 5000`, two runs of five cold uploads each produced exactly five manifest loads per run. Each warm series produced zero. Median times for 32 reports were 571 and 506 ms cold, 579 and 486 ms warm. Individual cold captures took 60 and 47 ms versus 21 and 19 ms warm. These local runs shared the host with other verification work. Repeat with matched loads and production intervals before enabling live batching.

#### Matched health staging rehearsal

The [reproduction commands](ACCEPTANCE-COVERAGE.md) run one controller with a 12-connection pool, a 1,000 ms Oban staging interval, a running notification scheduler and loopback HTTP. Each run uses a separate database. Use the same profile files against each controller revision, with the original application modules, migrations and test fixtures. The pre-cache build can warn about unavailable helpers used only by the separate cache probe. Do not run that probe on the baseline.

The backlog starts after capture with all 1,000 Routine messages eligible together. Arrival uses serial uploads of up to 32 reports with a 100 ms pause after each Routine upload. Pages are separate uploads on the same runner. The collector groups ten checks per host across 100 hosts. The ten spaced pages per destination must each arrive within 250 ms because nearest-rank p95 of ten is the maximum. Queue wait is from job insertion to first selection and includes time before commit. Receiver time starts when ingestion returns and ends when the loopback sink reads the request. These clocks have different origins. Do not add the two measures. Attempt start and receipt duration use PostgreSQL timestamps.

The three builds were baseline `3ea400d`, cache only `39327d2` and split staging `34932e4`. Runs were serial on the same host, rotating build order across workloads. Timing samples are local observations. The first baseline and cache-only batched arrival fixtures inherited a historical clock, causing 1,000 false expirations each. Those two runs are excluded. The profile now timestamps incoming events in the scratch database and rejects staging ages longer than the run. The eligibility clock for the simultaneous backlog was already aligned.

| Workload | Batching | Baseline p95 | Cache p95 | Split p95 | Split latest join | Split Routine calls |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Backlog | Off | 26,497 ms | 18,202 ms | 96 ms | — | 1,000 |
| Backlog | On | 28,358 ms | 21,225 ms | 118 ms | 24.28 s | 100 |
| Arrival | Off | 2,095 ms | 1,151 ms | 94 ms | — | 1,000 |
| Arrival | On | 2,380 ms | 1,150 ms | 122 ms | 1.59 s | 100 |

All three batched split-queue backlog trials collected 1,000 members with zero direct calls, missed joins, staging retries or database timeouts. For arrival, each member has its own eligibility time. Its 20-second limit is stricter than the backlog's 30-second allowance.

| Split backlog | Latest join | Last Routine staging completion | Max closer selection | Max close to admission | Last receipt observed | Page p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 24.28 s | 25.16 s | 2.15 s | 4.35 s | 34.38 s | 118 ms |
| 2 | 23.58 s | 24.58 s | 2.24 s | 4.66 s | 34.69 s | 112 ms |
| 3 | 23.99 s | 24.62 s | 2.09 s | 3.87 s | 33.90 s | 136 ms |

The split backlog dispatched about 29 accepted messages per second including the fixed collection wait. Each probe saw at least 666 pending Routine staging jobs in the first run. The ten Immediate pages accounted for 20 completed staging jobs in every run. Comparison can wake an already staged event. Track that work independently from receiver calls. Removing a pass must preserve the version handoff and every control wake.

**Storm.** With 900 CRIT failures queued first and 100 Routine failures behind them, the shared queue with caching finished staging in 22.23 s. The split workers finished Immediate staging in 26.48 s and Routine staging in 14.76 s. Latest Routine join fell from 17.27 s to 3.86 s. The last of 900 pages reached the receiver at 37.38 s with caching alone and 35.75 s with split staging. This is a saturated single destination, measured from worker startup. It is separate from the spaced page target. Keep the dedicated worker count at one. Faster staging alone would not eliminate the downstream wait.

**Other single-factor trials.** A prewarmed revision gave 116 ms page p95 and 22.68 s latest join. With 5,000 host mappings the corresponding values were 119 ms and 22.86 s. Both collected all 1,000 messages. Two destinations received 1,000 Routine messages each. The first batched trial had a latest join of 29.56 s, leaving just 0.44 s of margin. Per-destination page p95 was 125 and 135 ms with collection, 118 and 133 ms without.

**Extra database latency failed both targets.** The local relay requested a 1 ms sleep on each client-to-PostgreSQL read of up to 64 KiB, leaving responses untouched. Scheduling overhead and packet boundaries can add more delay. This is a sensitivity test, not a calibrated network RTT. The lag was present during preparation, staging and delivery. Routine staging finished at 75.14 s. Of 1,000 Routine messages, 561 reached staging after deadline and another seven missed collection. The other 432 joined within 29.68 s but none reached batched admission. All 1,000 went direct. The profile verified all 1,010 accepted attempts and spent credits. Drain took 348.50 s with 431 lock or statement timeouts. Pool checkout p95 was 1.85 ms. The slowest page reached the receiver at 258.93 ms, with 104.58 ms between insertion and pickup and 110.81 ms in staging.

The staging executor trace counted 52,750 SQL events for 1,221 completed jobs, about 43 per job including transaction control. The most expensive individual query template checked a policy snapshot 3,669 times for 7.77 s of cumulative Ecto time. Other repeated reads included 3,446 result stream queries and 2,446 incident queries. Check which live flags can be fetched together under the same activation lock. Preserve the final owner and eligibility checks. Trace failed acquisitions separately from staging, since speeding up staging alone cannot explain why all joined work also went direct. Keep the 30-second allowance and worker limits unchanged while investigating.

**Slow receiver and case lock.** The separate `3 40` routed diagnostic held the two Routine receiver slots for ten seconds. The first call took 61.71 ms at that receiver and 48.70 ms during unrelated case contention. Of 439 ingestion requests, throughput was 39.73/s, p95 latency 13.63 ms and p95 checkout 0.074 ms. Oldest queued work reached 10.73 s. This diagnostic uses the accelerated scheduler and a smaller backlog.

**Paired ingestion and lock checks.** All 84 scenarios in the [seven-repetition procedure](#serial-uploads-and-pooled-ingestion) passed the workload assertions and the pooled gate. Results are milliseconds.

| 100 members | Baseline p95 | Dispatch p95 | Maximum dispatch locking queries | Freeze commit p95 | Settlement commit p95 | Slowest delivery |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Independent | 16 | 19 | 63.48 | 65.20 | 35.67 | 845 |
| Serial | 54 | 58 | 62.76 | 69.50 | 26.73 | 977 |

Independent installations submitted 2,079 requests per cell. Serial uploads numbered 379 without dispatch and 378 with dispatch. One independent baseline scenario exceeded 50 ms (run 3, owner 0, p95 123 ms). Database sampling gaps of 31–55 ms overlapped that interval. Dispatch was disabled, and these gaps alone do not identify a cause. No independent dispatch scenario exceeded 50 ms. The longest independent committed freeze overlapped transaction-ID waits. Keep the outlier alongside the pooled results.

**Additional checks.** With current timestamps on the page fixtures, the baseline and cache-only backlog repeats finished staging at 32.23 s and 24.52 s, with page p95 of 27.97 s and 21.60 s respectively. The earlier backlog page fixtures had historical event times, so their last staging ages are excluded. Monotonic receiver timings were independent of those timestamps.

Two runners each uploaded 500 failures in chunks of up to 32 with 100 ms pauses. All 1,000 joined within 9.67 s of eligibility and reached the receiver in 100 calls. The slowest page took 142 ms. During a separate backlog drain, 344 unrelated healthy uploads succeeded with ingestion p95 of 27.18 ms and checkout p95 of 0.092 ms. Latest join was 22.63 s and page p95 was 119 ms. The initial versions of both trials produced one unexpected call each. Both passed after adding the missing runner mappings for health and monitoring loss. The origin of the extra calls was not independently confirmed.

The second two-destination trial also collected every message, with latest join at 29.29 s and last Routine staging completion including repeat work at 30.53 s. Receiver p95 was 123 ms and 133 ms. Both trials left less than one second of join margin.

For a shared condition, ten uploads of ten failures grew the support set to 100 members. Median upload time was 252 ms for baseline, 247 ms for cache only and 256 ms for split staging. The largest stored evidence was 44,869 bytes in each run. These capture-only samples measure a growing payload and do not establish sustainable throughput. The corrected fixture declares the condition in inventory and checks all facts for the support set. Early trials with a stream-only declaration or a failed first-fact assertion are excluded.

**Decision at the time of this trial.** Keep live batching disabled. Get an independent review of the measurements before optimizing repeated staging reads and investigating frozen batch acquisition retries under delay. Repeat the delayed trial and the two-destination workload after any change. Keep the existing worker counts, collection allowance and live eligibility checks.

#### Diagnosing admission retries

Within one controller, a closer on its second or later Oban attempt waits before database checkout for other retried admissions and collection rechecks on overlapping assignments. Later overlapping collectors also wait behind a queued retry. An ordinary snooze does not increment the attempt. Unrelated work and Immediate pages can pass. The permit ends before transport. Assignment locks still decide admission, including after an incident reopens.

First attempts, direct Routine delivery, second calls, settlement and work on another controller can still compete for locks. Busy owners remain possible. Coordination does not extend the 50 ms admission budget.

On a running controller, inspect `Mondek.NotificationTransactions.status().admission` in the release console. The counters are local to this process lifetime. Missing keys mean zero. Track changes over an interval. Repeated `budget` (local deadline) or `server_cancel` (PostgreSQL query cancellation, including statement timeout) with few `frozen` outcomes indicates admission pressure. Check `owner_busy` and `lock_timeout` separately. A `changed` result means the candidate set changed during validation. A `contention_release` records a committed release after contention and can follow a failed attempt. It can cover a single busy member or an entire window. These counters cover initial admission only and exclude second sends and settlement. The profile also reports distinct affected windows using the `[:mondek, :burst, :admission]` telemetry event. Aggregate its count by outcome only. Never use window identifiers as metric labels.

[Routing health](NOTIFICATION-CUTOVER.md) counts the three newest committed deadline or cancellation timestamps per window across controllers. The newest three qualifying windows suffice to check the threshold of three events. The partial index lets the threshold check stop there. A separate existence check covers all windows with recent timeouts because a degraded window can be older than the newest three. Degradation records a committed release of one or more members and persists on the window. It does not prove which timeout caused a release. A stale generation or failed contention update can leave the durable count below the local counters.

In a synthetic temporary table with 112,000 timeout windows and no degraded rows, PostgreSQL scanned three index entries for the threshold and filtered 11,990 recent rows for the release check. The combined query took 0.939 ms locally. Cost depends on recent volume and row width.

#### Prepared statement comparison

The controller prepares fixed SQL literals once per connection when named statements are available. The statement name depends on the SQL text. Parameters, returned rows and authorization decisions are never cached by this change. Deployments using a connection pooler need support for named prepared statements to reproduce these results. The 50 ms budget, per-statement timeout updates, activation and owner locks, final guards, collection deadline and queue sizes are unchanged.

Before enabling caching, forced custom and generic EXPLAIN plans on a 400-message fixture both used the occurrences index and scanned the small claims table for 10 and 100 IDs. The generic credits lookup retained its index at 100 IDs where the custom plan switched to a sequential scan. These are representative lock queries on a small database. Production history and data distribution can change the plan.

Three isolated builds processed 400 Routine arrivals in groups of ten per host plus ten spaced Immediate pages. Each used a fresh database and the same loopback relay with 750 µs requested per upstream chunk. The extra delay column subtracts direct from relayed warm prepared SELECT 1 median latency (101 samples each). Raw SELECT 1 includes preparation. Each row is a single diagnostic run. Timing differences between rows include variations in relay and system load.

| Revision | Direct → relay, prepared | Extra delay | Direct → relay, raw | Latest join | Page p95 | Routine HTTP calls | Drain |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Counters only, `430c534` | 249 → 1,209 µs | 960 µs | 505 → 2,518 µs | 2.93 s | 216 ms | 400 direct | 198.57 s |
| Admission and shared guards, `994bc20` | 250 → 1,354 µs | 1,104 µs | 487 → 2,544 µs | 2.62 s | 217 ms | 40 batches | 53.53 s |
| Plus staging, `62881f8` | 251 → 1,469 µs | 1,218 µs | 476 → 2,570 µs | 2.42 s | 213 ms | 40 batches | 52.65 s |

All messages joined before deadline in all three arrival trials. The baseline recorded 1,226 local budget failures, 172 server cancellations, four owner conflicts and 40 releases after contention. Every window fell back. After admission caching all 40 froze on their first attempt. With staging caching there was one local budget retry and 40 successful freezes. The slowest initial staging time across the builds was 2.52, 2.49 and 2.19 seconds respectively. The admission change explains most of the benefit in this workload. One run per build cannot establish the size of the incremental staging improvement.

An earlier exploratory run with 731 µs added delay had 35 budget failures but still collected every window. An attempted comparison that loaded inconsistent module versions during recompilation failed and was discarded. Use independent build directories and avoid recompiling under a running profile.

**Delayed restart stress test.** Two runs with 1,000 simultaneously eligible messages and 100 members per host exercised large windows. This differs from the original ten-member backlog. Prepared SELECT 1 medians were 252 → 1,285 and 255 → 1,394 µs (raw 475 → 2,574 and 480 → 2,690 µs). Both runs froze all eight formed windows, each with one budget retry and one owner conflict across the workload. Page p95 was 197 and 200 ms. All expected payloads, attempts, credits and claim checks passed.

| Trial | Batched members | Staged late | Other misses | Individual calls | Last initial staging | Delivery elapsed |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `62881f8` | 746 | 252 | 2 | 254 | 39.83 s | 46.16 s |
| Same controller, `642aefd` profile | 769 | 228 | 3 | 231 | 38.64 s | 44.40 s |

The first run still had 25 incomplete Routine staging jobs at inspection. The repeat recorded 54 outstanding at receipt. All 1,262 Routine jobs were complete after 1.58 additional seconds, with no additional calls observed. The first run's final job state remains unknown. Preserve the separate clocks for initial eligibility, delivery and later staging work.

**Historical decision after review 11.** Admission caching restored batching during the short arrival test. The delayed backlog still exceeds the 30-second allowance and produces hundreds of individual calls. Keep live batching off. Repeat the full arrival, backlog, multiple destination and contention gates before rollout. Assess staging reads and repeat passes separately before considering a change to restart acceptance.

#### Immediate admission contention with two destinations

Direct Immediate jobs and Immediate monitoring-loss pages retry one rolled-back admission lock timeout after 3–7 ms outside the connection and transaction permit. Direct jobs select the newest obligation version again. Monitoring retries rebuild the group and recheck scoped acknowledgements, so a newly acknowledged gap can drop out before delivery. A second lock timeout takes the existing one-second snooze. Routine work, transport and receipt processing do not use this retry. A loopback test holds the loss owner across a successful HTTP response, verifies that the worker persists the receipt, then releases the lock and checks settlement without a second call.

One local healthy dual backlog per build (1,000 messages per destination, ten per host) had zero misses and zero direct calls. Latest join changed from 25.94 s on `15088a8` to 23.10 s on `16954c1`. The builds used separate directories and fresh databases. Other local verification overlapped part of the baseline. This pair does not isolate a causal speedup.

For the shorter delayed probe use the [relay procedure](ACCEPTANCE-COVERAGE.md) with `MONDEK_MESSAGES=400 MONDEK_DESTINATIONS=2 MONDEK_RELAY_US=750 MONDEK_WORKLOAD=backlog` and vary `MONDEK_BATCHING`. Timings are milliseconds from committed eligibility to receiver, listed as sink / peer. Each destination received ten probes. The first is included in the 250 ms gate.

| Batching | Prepared SELECT 1 direct → relay | Added delay | First page | Slowest later page | Immediate retries |
| --- | ---: | ---: | ---: | ---: | ---: |
| On | 0.244 → 1.368 | 1.124 | 197 / 233 | 176 / 193 | 0 |
| Off | 0.251 → 1.225 | 0.974 | 173 / 218 | 175 / 184 | 0 |

Both single trials passed. The batched trial had no missed joins. Neither reproduced the lock timeout. The controlled concurrent worker test exercises that path, including a real assignment lock wait, but does not establish a latency bound. Retain the first page in repeated qualification and capture retry counts alongside latency. A first page here is the first probe during backlog processing, not a guarantee about an idle cold start.

#### Phase 3b step 4 requalification

Controller `16954c1` ran on one local host with disposable PostgreSQL, a fresh database and loopback HTTP per run. The [matched procedure](ACCEPTANCE-COVERAGE.md) covered 16 combinations three times each. Each trial submitted 1,000 Routine messages per destination, ten per host, and ten spaced Immediate pages per destination. Page latency includes the first probe. The maximum is also nearest-rank p95 for each destination within a trial. Keep these maxima separate from a pooled p95.

The profile in `e00a4d7` added fixture-based assignment and destination coverage, credit checks, counts of distinct freezes, persisted degradation and rolling direct-call volume. It starts backlog timing before alignment. The earlier trigger measured the membership write after the locked decision. In one two-destination restart it marked two frozen members late, with the latest write at 30,001.307 ms. The precise selection times cannot be recovered from that run. It remains in the evidence and was repeated. Profile `6913723` retains both clocks by recovering the decision time from the first reconciliation wake, which collection sets in the same transaction to exactly 30 seconds after selection. Update this instrument if that scheduling rule changes. Earlier passing write-time results bound selection from above.

Three initial delayed trials measured 1.386–1.394 ms of added latency. They were retained separately and rerun after reducing requested relay delay from 750 to 600 µs per upstream chunk. No performance threshold was changed. The profiles are diagnostic for this host and database, not a network SLA.

**Healthy and arrival results.** All six healthy backlogs and all twelve batched arrival runs had zero missed joins and zero direct calls. Worst latest join times in seconds follow.

| Destinations | Local backlog | Local arrival | Delayed arrival |
| --- | ---: | ---: | ---: |
| One | 17.98 | 0.97 | 2.30 |
| Two | 22.99 | 1.59 | 3.59 |

**Other probes.** Concurrent uploads joined within 5.96 s. A separate drain had 337 healthy uploads with zero errors and p95 of 27.52 ms. The 5,000-mapping and prewarmed backlogs joined within 18.76 and 17.90 s. The shared condition reached 100 supporters and 44,869 bytes of evidence. A delayed backlog with 100 per host delivered 98 individual calls, finished in 35.33 s and had a 208 ms maximum page. The 900-page storm reached its last receiver in 30.11 s, with last Immediate and Routine staging at 21.46 and 13.13 s. This saturates a receiver and is separate from the spaced page target. The accelerated slow-receiver and case-lock diagnostics reached their first calls in 50.59 and 49.69 ms.

**Paired checks.** All 84 scenarios and pooled limits passed. Independent ingestion p95 was 14 ms without dispatch and 17 ms with dispatch. Pooled serial upload p95 was 53 and 57 ms. With dispatch enabled, run 6 with owner 0 blocked reached 101 ms upload p95 and delivered in 445 ms. The serial latency limit applies to the pooled difference, which was 4 ms. Worst dispatch locking queries were 58.12 and 51.57 ms. Committed freeze and settlement p95 were 58.06 and 52.03 ms for independent installations and 77.56 and 29.10 ms for serial uploads.

**Delayed restart results.** All 48 matrix trials passed the applicable limits with exact receiver and accounting checks. The measured relay increment ranged from 1.031 to 1.230 ms. The slowest of 720 page deliveries took 226.502 ms and was a first probe. This interval runs from the return of ingestion to the receiver reading the request. The profile does not independently timestamp the database commit. No Immediate retry was triggered, so evidence for the retry itself remains the controlled lock test. All formed restart windows froze without contention release. Individual-call peaks use a rolling one-second interval per receiver.

| Receivers | Direct calls by trial (sink / peer) | Peak per second by trial | Slowest drain | Allowed direct / drain |
| --- | --- | --- | ---: | --- |
| One | 108, 91, 90 | 19, 20, 20 | 41.92 s | 400 / 75 s |
| Two | 320 / 321, 318 / 320, 325 / 323 | 17 / 17, 17 / 18, 17 / 18 | 59.59 s | 1,100 / 105 s |

The accepted restart limits still permit substantial individual traffic. Across the delayed dual trials, the longest observed close-to-admission and receipt-to-settlement times were 20.72 and 13.65 seconds. Retain these observations for recovery and discovery testing. Passing capacity alone does not enable live batching.

## Reviewed activation spot check

At `2fed20e`, a healthy backlog of 1,000 Routine messages routed to two destinations produced 200 summaries of ten members each. There were no missed joins, individual fallbacks or contention releases. The slower destination’s Immediate p95 was 173.6 ms against a 250 ms target. The profile installs policy directly. The [cutover guide](NOTIFICATION-CUTOVER.md#turn-routine-batching-on-or-off) covers the separate review and apply steps for live opt-in.

A separate packaged rehearsal at `7bd4dc1` used the demo runner, production workers and a recording webhook through a loopback relay. HTTP preview and apply enabled a 12-second window for readiness and backlog on one host. The receiver recorded one two-member failure summary. A second preview and apply removed batching while both recoveries were waiting. They drained in one recovery summary and the next readiness failure arrived individually. All five occurrences reached delivered status. This was a one-off local rehearsal.

## Source urgency at the inventory limit

The [urgency profile](../controller/profiles/notification_urgency_test.exs) exercised 4,999 outputs and one runner scope on Apple silicon with PostgreSQL 18 in Docker, using controller code from `95f0110` (0.0.20) and `19d6191`. Two recipients mapped the same source. The 4,996 synthetic checks each had a 16-field numeric schema and one output. Plain checks omitted timing. Declared checks requested Routine WARN with an Immediate CRIT output exception. Pending checks still had Immediate WARN authorized while awaiting the Routine change.

Times in milliseconds show median wall time / median Ecto query time summed within the operation. The gate column shows median / maximum elapsed time from the exclusive advisory lock response through commit. Apply includes review-token revalidation and the live revision change. Scan runs the routing health worker. Shared capture records one shared WARN with the indicated number of sustained contributors and persists the staging job in the same transaction. Each cell covers seven warm samples after one discarded run. Manual Oban mode keeps receivers idle.

| Inventory | Scan | Apply | Gate | Shared 1 | Shared 50 | Shared 500 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 0.0.20 | 81.3 / 23.5 | 142.9 / 51.8 | 40.4 / 49.0 | 5.8 / 4.3 | 9.2 / 7.2 | 48.5 / 38.7 |
| Candidate, plain | 97.2 / 40.1 | 175.5 / 79.8 | 61.5 / 76.4 | 7.1 / 5.5 | 14.3 / 11.4 | 77.1 / 62.8 |
| Candidate, declared | 141.0 / 60.9 | 242.4 / 129.7 | 97.6 / 112.1 | 18.3 / 13.8 | 17.5 / 13.6 | 72.0 / 58.8 |
| Candidate, pending | 189.4 / 105.7 | 311.7 / 186.5 | 131.6 / 204.5 | 11.6 / 8.9 | 11.6 / 9.4 | 67.7 / 55.4 |

The generation checks added database work. The scans stayed well within the ten-second scheduling interval and the exclusive gate stayed well within the 1.9-second transaction timeout. Keep the generation joins for now. Query counts stayed at 24 for scans, 46 for applies and 16 for shared capture across all sizes. Large shared events still read and encode more evidence. Local runs overlapped other tests and did not measure production contention or sustained ingest throughput.

Run in the development shell with an isolated Compose project and an unused port. The test truncates fixture tables. Copy the profile and [its inventory fixture](../controller/profiles/notification_inventory_fixture.exs) into the profiles directory of a separate 0.0.20 source tree with dependencies installed and run only `plain` there with `MONDEK_TEST_DATABASE=mondek_urgency_baseline`. Run the following in the candidate checkout. Each `MEASURE` line carries a JSON sample.

```sh
export PGPORT=55437 MIX_ENV=test MONDEK_TEST_DATABASE=mondek_urgency_profile
docker compose -p mondek-urgency-profile up -d --wait postgres
(
  cd controller
  for mode in plain declared pending; do
    PROFILE_URGENCY=$mode mix test profiles/notification_urgency_test.exs || exit 1
  done
)
docker compose -p mondek-urgency-profile down --volumes
```

## Output evidence expiry

A local PostgreSQL rehearsal seeded 500 contributions to one shared failure and expired them together. The scan took about 157 ms and 17 repository query events, excluding seeding. The regression test requires fewer than 30 queries, a single cursor revision and no outbound occurrence. In three idle controller probes, evidence due 100 ms after the startup scan was recorded 907–933 ms after its deadline and visible after 920–950 ms with 20 ms polling. These are local samples with a one-second scan interval. Contention and backlog can delay recording. Reads still treat the evidence as unknown at equality.

One expiry transaction can hold up to 512 assignment locks and their condition stripes. The [paired measurements below](#before-live-provider-choices) quantify admission latency for a refresh targeting one of those assignments. Repeat this test with durable choices before changing the scan size.

## Before live provider choices

Baseline controller `d433eac` on an Apple M2, Docker with eight CPUs and 8 GB, isolated PostgreSQL 18.6 Alpine, test environment, one workload at a time. The measurement used a local Compose override for cached `postgres:18.6-alpine` (image ID `d198b39c31a6`, repository digest `sha256:10a5c69a83035ab5239f5620d708520e8b28f5aa1f2b20143e6024532edadfb5`). The commands below use the repository pin by default. These developer-machine measurements establish local regression tests. No decision queue, provider I/O or durable fallback exists in this revision.

### Reproduce the baseline

Use the profiles accompanying this guide with unchanged controller behavior. Use a fresh isolated Compose project. The three database test profiles **truncate tables**. Use only a free loopback port and disposable database names. Run from the repository root in devenv. Keep output outside the checkout. Run all measurements serially on the same host and retain failures. Use the same image on both sides.

```sh
export PGPORT=55438 MIX_ENV=test
docker compose -p mondek-choice-capacity up -d --wait postgres
(
  set -e
  cd controller
  MONDEK_TEST_DATABASE=mondek_urgency_profile PROFILE_URGENCY=pending mix test profiles/notification_urgency_test.exs
  MONDEK_TEST_DATABASE=mondek_expiry_profile mix test profiles/notification_expiry_test.exs --seed 0
  MONDEK_TEST_DATABASE=mondek_expiry_profile mix test profiles/notification_mass_expiry_test.exs --seed 0
  mix run --no-start profiles/notification_choice_capacity.exs
  for trial in 1 2 3; do
    mix run --no-start profiles/notification_routed.exs --windows matched continued on
  done
)
docker compose -p mondek-choice-capacity down --volumes
```

To reproduce the cached image override, replace the startup command above with the following in a fresh shell with the same exports. Use the same Compose files for cleanup.

```sh
override=$(mktemp)
printf 'services:\n  postgres:\n    image: postgres:18.6-alpine\n' > "$override"
export COMPOSE_FILE="compose.yaml:$override"
docker compose -p mondek-choice-capacity up --pull never -d --wait postgres
```

Check the local image ID first. After Compose teardown unset `COMPOSE_FILE` and remove the temporary file.

Calculate nearest-rank p50 / p95 / max separately for each row and trial. Use milliseconds unless indicated. The inventory profile prints seven measured `MEASURE` samples after warm-up. With 4,996 pending urgency changes among 5,000 scopes, live v1 apply including token revalidation but excluding initial review took 290.2 / 297.0 / 297.0, including an exclusive gate of 110.5 / 116.4 / 116.4. Routing health scan took 153.6 / 160.0 / 160.0. Shared capture for 500 contributors took 54.5 / 62.0 / 62.0. Query counts were 48 for apply, 24 for scan and 16 for capture at all three supporter counts. Seven samples make p95 the maximum.

The [expiry profile](../controller/profiles/notification_expiry_test.exs) alternates a refresh after commit with a refresh signalled by the completed condition stripe query while the scan owns all 512 assignment locks. Use seed zero and discard iteration zero in each mode. Each `EXPIRY` sample starts from a newly seeded shared incident. The report refreshes one of those assignments. Time includes admission through commit, excluding report construction. Assignment query time includes PostgreSQL execution and lock waiting. It does not isolate wait time. The controlled clock makes all evidence due simultaneously. This measures processing cost, excluding scheduler wake delay.

| 20 samples per mode | Scan | Refresh admission | Assignment locking query |
| --- | ---: | ---: | ---: |
| After scan | 124.7 / 140.7 / 141.5 | 114.4 / 132.2 / 136.8 | 0.49 / 0.77 / 0.79 |
| During scan | 123.8 / 139.9 / 141.6 | 223.5 / 256.2 / 260.4 | 108.8 / 120.9 / 127.0 |

The overlapping admissions started within 0.41 ms of the signal. Each scan used 17 queries. Each trial recorded 512 expiries, then the refresh, with two reassessment revisions and no delivery attempt. This contention is specific to the same assignment. Keep the separate unrelated-runner target.

The [mass expiry profile](../controller/profiles/notification_mass_expiry_test.exs) starts the normal scanner with 5,000 already due streams across ten shared incidents, 500 contributors each. Random stream IDs spread each incident across pages. Time from scanner startup to observing all committed transitions includes 20 ms polling and scanner shutdown. An unrelated runner submits healthy reports at a target ten per second. The three runs drained in 8.022, 7.756 and 7.621 seconds. Admission p50 / p95 / max was 11.5 / 32.2 / 114.1 ms (80 reports), 11.3 / 23.5 / 57.7 ms (77) and 11.3 / 20.9 / 47.0 ms (76), with zero errors. All ten episodes advanced and no delivery was attempted. This backlog cost is why provider fallback must not wait behind context expiry. Expired evidence remains invalid on read throughout the drain.

Three follow-up runs measured the ten scanner transactions per drain, from the Ecto begin response to commit response, excluding discovery and inter-page delay. Median / maximum page times were 740.6 / 771.2, 735.0 / 784.8 and 736.0 / 765.0 ms, with drains of 7.629, 7.618 and 7.600 seconds.

**Contention across incidents.** The `many` variant of the paired profile refreshes the lowest stream ID on the first due page of the ten-incident fixture. It verifies all ten incidents advanced, 512 expiries were recorded and the refreshed incident advanced again. The seven measured samples after warm-up had scan time 742.6 / 758.6 / 758.6 ms, assignment query 719.3 / 731.0 / 731.0 ms and admission 849.6 / 866.1 / 866.1 ms. The query count was still 17. The SQL in `ContextReassessment.record!/2` expands pinned supporters across affected incidents. Profile that query before changing the scan limit. The current multi-incident result **fails** the improvement target below. Measure both overlap and total backlog drain after any change so smaller pages cannot conceal a slower drain.

The [offline choice profile](../controller/profiles/notification_choice_capacity.exs) times a single shared CRIT with already loaded contributions and one approved context code. Each size discards one warm-up and prints 100 `CHOICE` samples. Partition planning includes comparison. Preparation includes permission checks, context reduction and encoding. Resolution includes strict validation and vote application. The local reply construction between them is excluded. No database or provider time is included. Both sizes emitted 816-byte requests. Times below are **microseconds**.

| Contributors | Plan | Prepare | Resolve |
| --- | ---: | ---: | ---: |
| 1 | 21 / 26 / 51 | 21 / 30 / 40 | 3 / 3 / 6 |
| 500 | 4,307 / 4,572 / 4,650 | 651 / 678 / 911 | 3 / 4 / 6 |

The [continued profile](../controller/profiles/notification_matched.exs) runs ten spaced Immediate probes during a 1,000-member Routine backlog with a healthy loopback receiver, a 12-connection pool and an unrelated reporting runner targeting ten uploads per second. Admission is controller ingest through commit. The Immediate staging wait and first recorded attempt both start at staging job insertion. Receiver latency starts later, at return from ingestion, and ends when the loopback receiver reads the body. These clocks cannot be added. Each Immediate cell shows median / p95, which equals maximum for ten probes.

| Trial | Reports | Report admission | Staging wait | First attempt | Receiver | Latest join / drain (s) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 340 | 15.7 / 29.3 / 100.8 | 34.8 / 55.8 | 79.2 / 110.8 | 65.9 / 106.4 | 18.15 / 34.31 |
| 2 | 334 | 15.9 / 30.2 / 101.9 | 33.9 / 58.5 | 77.5 / 113.4 | 62.9 / 108.4 | 18.77 / 33.73 |
| 3 | 341 | 16.4 / 22.4 / 98.0 | 36.6 / 44.4 | 83.5 / 102.1 | 68.3 / 115.3 | 19.39 / 34.47 |

Each trial delivered 100 summaries of ten with no missed joins, individual releases, Immediate retries or reporting errors. Database checkout p95 was 0.55 / 0.58 / 0.60 ms respectively. Trial 3 recorded one timeout (the local PostgreSQL log identified a statement timeout on `UPDATE oban_jobs … FROM notification_bursts`) and a maximum receipt-to-settlement delay of 2.65 s. Keep timeout and retry counts visible even when delivery succeeds. A preliminary run before adding ingestion median and maximum recorded 336 uploads, ingestion p95 29.6 ms and maximum receiver latency 159.8 ms.

### Acceptance limits for live choices

Keep the existing qualification and restart limits. The following are engineering gates for the matched local workloads, including the first probe. They are not production guarantees. Run the fixed baseline profiles against the candidate with delegation absent first. Repeat on the same machine and image in a quiet environment. Check each trial independently. Check the reported fields directly even when the matched profile returns an empty `issues` list. In particular evaluate `windows.max_join_ms`, `elapsed_ms`, `continued.errors`, `continued.p95_latency_ms` and `database.p95_checkout_ms`. A failed trial stays in the record. Missing telemetry, skipped probes, lost fixture coverage or an empty sample invalidates a run.

| Existing path | Gate |
| --- | --- |
| 5,000 scopes with 4,996 pending, seven measured iterations | Maximum health scan 250 ms, apply 450 ms, exclusive gate 200 ms |
| Capture 500 supporters | Maximum 100 ms and at most 20 queries, no growth with contributor count |
| Offline choices with 500 contributors | Planning p95 7 ms, preparation p95 2 ms, resolution p95 0.1 ms, identical request size to one contributor |
| Expire 512 contributions to one incident | Scan p95 200 ms, maximum 300 ms, fewer than 30 queries per scan |
| 5,000 already due streams | Per trial drain within 10 s, at least 9 unrelated reports/s on average, ingestion p95 below 50 ms, checkout p95 below 5 ms, zero errors |
| Refresh after scan | Admission p95 180 ms, maximum 250 ms |
| Refresh during single-incident scan | Admission p95 325 ms, maximum 450 ms, assignment query p95 175 ms |
| Refresh during ten-incident scan | Improvement target before rollout, maximum admission 450 ms and maximum assignment query 250 ms, retaining the 10 s drain limit |
| Unrelated background reports during Routine drain | Ingestion p95 below 50 ms, checkout p95 below 5 ms, zero errors |
| Continued trial recovery | At most one database timeout per trial and maximum receipt-to-settlement 3 s. Investigate every timeout against PostgreSQL logs and reconcile receiver identities even on a passing run. |
| Ten spaced direct Immediate probes | Per-destination maximum 250 ms to healthy loopback receiver |
| 1,000 Routine members, single healthy destination | Latest join within 25 s, drain within 45 s, 100 summaries of ten with no missed joins or direct releases |

Inventory and expiry limits allow roughly 25–75% headroom on observed tail times, with larger hard stops for outliers. The overlap limit leaves room for one scan and one admission. Do not extend it to mask another serialized pass. The join budget keeps five seconds in reserve before the 30-second collection deadline. Compare the same direct probes and Routine load with delegation enabled, stalled and saturated. Keep direct traffic outside the delegated action set. Recheck 5,000 scopes, 500 contributors and simultaneous expiry independently in each mode before rollout.

#### New deadline path

4c has no fallback commit latency to measure. Set the following budgets prospectively. The independent deadline path should normally release work within one healthy direct-page budget, with at most twice that time for a tail sample. The receiver has its own budget after release. These clocks must never extend the provider deadline.

- Start the choice clock at first eligible qualification, including queueing, preparation and provider I/O. Use the earlier of the reviewed cutoff and two seconds. At equality or later accept zero replies. Recheck database time under lock. An early answer, refusal, invalid reply or capacity refusal must wake finalization immediately.
- Use a loopback fake with a 50 ms valid reply for enabled traffic, withheld replies for stalled traffic and explicit capacity rejection for excess traffic. Fix provider concurrency C = 8 and waiting capacity Q = 32 for the reference run. Also test the actual shipping default and the largest supported configuration if different. Repeat qualification when either bound changes. These are test loads, not a selection of production defaults.
- Submit waves of C + Q independent choices sharing one deadline. Hold C started calls through expiry and keep Q queued. Confirm the pre-expiry population. Require zero provider calls for expired queued choices, including after capacity returns. For saturation add ten excess requests per wave, each refused immediately. Keep normal staging slots busy with a continuous backlog through fallback commit. Keep independent owner locks and the healthy receiver available. A barrier may align due times but must not pause elapsed time measurement.
- Run three trials per configuration and mode. Repeat waves with fresh owners until each applicable path has at least 100 observations per trial. Report p50, p95 and maximum separately for started timeouts, queued expiries, capacity refusals, invalid replies, abstentions, transport failures and valid choices. Exercise valid and early responses in waves of C. Never pool started and queued samples. If a configuration admits no queue, queued thresholds apply to the mandatory reference run.
- Measure deadline to observed committed authorized fallback with a monotonic timer anchored to the database deadline. Require p95 at most 250 ms and maximum 500 ms, including discovery, locking and commit. Measure early fallback separately from complete reply arrival, transport error, removal commit or attempted capacity reservation to fallback commit with the same limits. Include and separately report detection delay. Measure accepted choices from reply arrival to commit with the same limits. A late commit cannot make a late selection valid. Expose refusals separately so a saturated queue cannot pass by never exercising timeout recovery.
- Run three independent restart series. On each, kill the controller with C requests marked started and Q still queued. Restart with all C + Q deadlines overdue. Repeat with fresh owners until each series covers at least 100 overdue choices of each applicable kind. Require zero new provider calls for either kind. For each kind in each series measure from entry into scheduler initialization before any recovery query to committed fallback require p95 at most 500 ms and maximum 1,000 ms without awaiting an Oban lease or repeating the request. Report downtime and actual deadline lag separately. Holds, revocations and closed episodes require the correct durable disposition instead of an unauthorized send.
- Record first attempt and receiver arrival separately. For ten independent spaced Immediate choices at one per second with a healthy free receiver allow at most another 250 ms from observed release to first call. For a simultaneous backlog keep the existing cold first-call test and report drain separately. Record checkout, locking query time, queue age, scan queries and elapsed time, expiry and omission counts, misses and retries. Require indexed bounded discovery, no full-history scan and no per-contributor queries.
- Require exact reconciliation of all actions and omissions. Zero unauthorized disclosures or deliveries, lost obligations, missed required pages, renewed omission ceilings, duplicate decisions or duplicate attempts in fault-free runs. Reconcile ambiguous transport failures separately and investigate every repeat. Deadlines, capacity rejection and restart must not authorize a second provider call.

### Reducing multi-incident expiry contention

Controller `1f6d65d` materializes the grants and supporters of each matching fact before expanding its supporters. This keeps the same eligibility checks and page size. In a PostgreSQL 18.6 `EXPLAIN (ANALYZE, BUFFERS, TIMING OFF)` probe the original supporter filter accounted for 45,000 of 45,399 shared buffer hits. The new query still considered 5,000 pins and matched 512 changes, but the complete statement used 489 hits. Execution fell from 676.4 to 11.7 ms. The new intermediate result used 1,224 KiB with no spill in that plan. It can grow with the number and size of matching facts. A subsequent single change took 1.6 ms versus 67.6 ms. These are individual SQL probes, separate from the uninstrumented timing runs.

Same host, database image and expiry workloads as above. Each row gives the worst measurement in the first run, with the original warm-up exclusions. Query count remained 17. A second run reached 128.1 ms admission and 67.6 ms assignment query on the ten-incident workload. Both runs met the contention limits.

| Workload | Maximum before (ms) | Maximum after (ms) |
| --- | ---: | ---: |
| Refresh after a single-incident scan | 136.8 | 87.4 |
| Refresh during a single-incident scan | 260.4 | 120.4 |
| Refresh during a ten-incident scan | 866.1 | 134.0 |
| Assignment locking query during a ten-incident scan | 731.0 | 57.1 |
| First page scan across ten incidents | 758.6 | 85.0 |

The first three mass drains took 815, 743 and 762 ms. Each sampled eight unrelated reports. Their admission p95 values were 135.8, 27.5 and 55.1 ms. **Trials 1 and 3 exceeded 50 ms.** The next three drained in 728, 688 and 685 ms with p95 of 37.6, 24.9 and 24.3 ms. Under 20 samples nearest-rank p95 is the maximum. Keep failures visible and inspect the individual `report_ms` values before attributing an outlier to the scanner.

For additional evidence, run the mass expiry command above with `MONDEK_EXPIRY_SERIES=1` three times. Each invocation starts a fresh VM and runs ten separately seeded waves. Include first reports. Apply limits to each wave and use the distribution over all reports in a series only as a diagnostic.

| Series | Reports | Admission p50 / p95 / max (ms) | Longest drain (ms) | Waves missing admission p95 |
| --- | ---: | ---: | ---: | --- |
| 1 | 77 | 11.7 / 35.1 / 73.7 | 871 | 9 |
| 2 | 75 | 11.7 / 26.9 / 63.5 | 753 | 3 |
| 3 | 75 | 11.5 / 27.6 / 49.4 | 745 | None |

All 30 waves processed at least nine reports per second with zero errors and checkout p95 below 0.54 ms. Two waves exceeded the admission limit, on their fifth and third reports respectively. The contention fix meets both locked-refresh limits. The unrelated report gate remains open for rollout.

#### Supplemental short-drain qualification

Before gathering new samples, fix three fresh-VM series of 15 waves each (`MONDEK_EXPIRY_SERIES=qualify` with the mass expiry command above). Require at least 100 reports and nearest-rank p95 below 50 ms independently in each series, including every first report. Set a hard maximum of 250 ms per report. Retain the per-wave drain, rate, checkout and zero-error gates. Record every report at or above 50 ms and the scanner transactions overlapping it. The original per-wave results remain visible. Use `MONDEK_EXPIRY_SERIES=control` for three fresh-VM series of 15 scanner-off waves each with the same seeded database and 750 ms observation windows.

Measured with the optimized query. All series included every report. The initial scanner-off diagnostic without the committed profile had 80 reports, p95 29.9 ms and maximum 45.9 ms. The matched control series below used the committed option.

| Scanner | Reports by series | Admission p95 (ms) | Maximum (ms) | Longest observation window (s) |
| --- | --- | --- | --- | --- |
| On | 291 / 125 / 112 | 26.1 / 104.1 / 32.4 | 131.1 / 179.9 / 82.9 | 2.556 / 2.312 / 0.880 |
| Off | 120 / 120 / 120 | 27.7 / 28.9 / 32.6 | 30.7 / 68.7 / 56.6 | 0.751 / 0.752 / 0.753 |

**Series 2 failed admission p95.** Its fifteenth wave had 18 of 21 reports at or above 50 ms. All waves met the rate, checkout, drain and error limits. No report exceeded 250 ms. Slow reports occurred with the scanner off too, but the control did not reproduce the sustained stall. The runs were consecutive and cannot establish causation. The report latency gate remains open. Record database query times, lock waits and scheduling gaps together before attributing the stall to any particular operation.

Under the original per-wave admission rule, scanner series 1 missed in waves 2 and 8, series 2 in waves 9 and 15, and series 3 in wave 1. In series 1, waves 1–10 also had scanner pages around 220 ms before returning to roughly 50 ms. Series 2 wave 15 slowed both the scanner and unrelated reports. Treat these observations separately.

#### Reassessment with missing statistics

On a fresh disposable profile database, run `MONDEK_EXPIRY_PLANS=1 mix test profiles/notification_expiry_test.exs --seed 0` from the controller with the same test environment. Keep iteration zero here. The four ten-incident samples use initial statistics, then explicit ANALYZE with zero, one and ten seeded episodes. Each QUERY_US array gives scanner query durations in microseconds in execution order. Reassessment was query 16 of 17 in this measurement. For actual plans we loaded PostgreSQL auto_explain only on disposable synthetic data with a 5 ms threshold, ANALYZE and BUFFERS enabled and TIMING disabled.

We used a separate fresh database for each revision. Before the stream lookup the initial plan scanned 5,000 supporters 512 times and discarded 2,559,488 pairs. The new query looks up all transitions for each supporter by stream within its episode. The table shows single diagnostic samples in milliseconds, before and after the lookup.

| Statistics | Reassessment query | Assignment query | Refresh admission |
| --- | ---: | ---: | ---: |
| Initial | 231.4 → 17.2 | 269.3 → 53.6 | 366.1 → 148.9 |
| Empty | 16.0 → 16.8 | 55.4 → 51.2 | 115.1 → 123.0 |
| One episode | 15.1 → 16.5 | 51.1 → 51.7 | 108.7 → 110.3 |
| Ten episodes | 15.2 → 15.8 | 56.4 → 52.6 | 117.5 → 99.3 |

The reproduced plan could explain the slower scanner pages in series 1. We did not capture plans during that series. The simultaneous slowdown in series 2 remains unexplained. Collect synchronized query, lock and scheduler data before repeating the three qualification series. Rollout remains open.

In the ordinary profile after the lookup, 20 single-incident overlaps had admission p95 178.3 ms and maximum 201.4 ms with assignment query p95 48.5 ms. Seven ten-incident overlaps had maximum admission 173.1 ms and maximum assignment query 74.5 ms. Three ordinary mass waves drained in 1.653 / 1.246 / 0.836 s with 14 / 12 / 9 reports and zero errors. Their admission p95 and maxima were 282.7 / 167.2 / 41.5 ms. The first wave also exceeded the supplemental 250 ms ceiling. These are regression samples outside the earlier qualification series.

The first follow-up wave also missed the minimum of nine reports per second with 14 reports in 1.653 s (8.5/s). We started `mondek check` after the profile finished. Review and documentation work overlapped the profile on a shared machine. Use an otherwise idle host for the next diagnosis.

### Internal dispatch under staging saturation

Run the [standalone dispatch profile](../controller/profiles/notification_dispatch_test.exs) from the controller with the same isolated PostgreSQL test environment as above. Run `MONDEK_DISPATCH_WAVES=13 mix test profiles/notification_dispatch_test.exs --seed 0` in three fresh VMs. The profile uses the ordinary 12-connection pool. Initial runs with Sandbox auto-ownership stalled after five HTTP calls because long-lived workers kept their database checkouts. Those runs could not establish the required starting population.

Each wave seeds 50 independent owners and aligns eligibility immediately before supervisor startup. Three blocking Oban jobs occupy both Routine slots and the Immediate slot through fallback. Eight provider calls stall, 32 wait and ten excess choices fall back before expiry. The test checks those populations before expiry and the 50 durable sends afterwards. The clock starts just before asking PostgreSQL to align deadlines, so the estimate includes query round-trip overhead. A separate reader observes committed outcomes every two milliseconds plus query time. Each DISPATCH record separates started and queued samples. The test checks nearest-rank p95 at most 250 ms and maximum at most 500 ms per wave for each population.

The profile also runs a separate quota contention test in each VM. Eight loopback provider calls vote for silence while another connection holds the destination quota lock. Measure from releasing the replies through observing all eight committed fallbacks. Each must finish within 250 ms and leave no new omission. The QUOTA record lists those eight latencies in milliseconds.

At `789f34f` all 39 waves passed, including all 390 capacity refusals. Each series measured 104 started and 416 queued expiries. Values are nearest-rank p50 / p95 / maximum in milliseconds over each series.

| Series | Started | Queued |
| --- | --- | --- |
| 1 | 29.7 / 37.0 / 39.2 | 119.7 / 177.2 / 203.8 |
| 2 | 30.3 / 37.3 / 40.2 | 115.6 / 177.6 / 210.2 |
| 3 | 29.4 / 39.5 / 39.5 | 120.4 / 207.5 / 239.3 |

These measurements cover the internal timeout path. They do not qualify live deployment. Repeat with the shipping configuration and include early responses, process restarts, competing ingestion, delivery and receiver timing before rollout.

The repeat at `f9558de` passed 37 of 39 waves. Queued p95 reached 317.0 ms in series 1 wave 1 and 330.1 ms in series 1 wave 4. Both missed the 250 ms gate. All maxima remained under 500 ms. The series aggregates below use the same units and ranks as above.

| Series | Started | Queued |
| --- | --- | --- |
| 1 | 31.6 / 145.9 / 145.9 | 116.6 / 276.7 / 330.1 |
| 2 | 29.0 / 36.2 / 38.5 | 110.9 / 158.8 / 201.8 |
| 3 | 29.9 / 38.0 / 41.8 | 113.2 / 167.9 / 207.0 |

At `9296f0f` the deadline worker restores the frozen baseline under the native owner and selection locks. Staging and admission still check live permissions. During active expiry the worker checks for free slots every 5 ms and skips the query when full. With the same pool, populations and thresholds, all 39 waves passed. Worst single-wave p95 was 86.4 ms for started requests and 149.1 ms for queued requests. All 390 excess choices fell back before expiry.

| Series | Started | Queued |
| --- | --- | --- |
| 1 | 31.6 / 33.7 / 37.1 | 62.9 / 85.6 / 97.4 |
| 2 | 28.1 / 33.8 / 33.8 | 58.8 / 80.1 / 84.0 |
| 3 | 28.6 / 59.6 / 86.4 | 61.2 / 130.3 / 149.1 |

This closes only the internal timeout measurement. Include contended owner locks and independent due work in the live capacity tests.

### Installed dispatcher qualification

Use a fresh disposable Compose project on the free loopback port below. The profile truncates tables and kills only the controller process it starts for each crash trial. Run from the repository root in devenv with no external database or notification settings. Keep the host idle throughout. Preserve the logs outside the checkout. The baseline above must also run on this host and image.

```sh
export PGPORT=55438 MIX_ENV=test
logs=$(mktemp -d)
docker compose -p mondek-dispatch-trial up -d --wait postgres
(
  set -e
  cd controller
  export MONDEK_DISPATCH_INSTALLED=1
  for i in 1 2 3; do
    MONDEK_TEST_DATABASE=mondek_dispatch_profile$i MONDEK_DISPATCH_WAVES=13 \
      mix test profiles/notification_dispatch_test.exs --seed 0 >"$logs/wave$i" 2>&1
  done
  MONDEK_TEST_DATABASE=mondek_dispatch_profile4 MONDEK_DISPATCH_RESTORE=1 \
    mix test profiles/notification_dispatch_test.exs --only restore >"$logs/restore" 2>&1
)
python tests/performance/dispatch_summary.py "$logs/wave1" "$logs/wave2" "$logs/wave3"
docker compose -p mondek-dispatch-trial down --volumes
```

[The test build](../controller/profiles/notification_dispatch_test.exs) reviews and installs a loopback provider after admitting the synthetic inventory. A separate [controller process](../controller/profiles/notification_dispatch_child.exs) starts the scheduler, expiry worker and dispatcher for the crash series. The packaged controller still refuses live version 2. Run the [packaged upgrade tests](../tests/e2e/README.md#output-context-upgrade) separately.

Each trial uses fresh owners for 13 waves per path. Eight valid replies wait 50 ms each in parallel. One selects silence and seven explicitly choose the ordinary page. This separates reply timing from contention for a shared omission lock. The independent quota test uses the in-memory fixture and holds that lock through all eight votes. Invalid JSON, abstention and HTTP 503 each have their own eight-request waves. Reply timing starts just before the loopback handler is signalled to respond and ends when the polling connection sees a committed decision. This upper bound includes local transport and observation delay. Connection refusal starts before dispatcher startup with the loopback listener stopped. Withdrawal starts just before the operator transaction with all eight calls outstanding. These conservative intervals include detection.

Stalled waves use eight started and 32 queued decisions. Saturated waves add ten refusals. Eligibility is aligned before dispatcher startup. Refusal timing includes discovery from before alignment. The deadline estimate uses a monotonic reading before the database clock sample, so observed lag includes the round trip. Staging workers stay occupied through commit. These simultaneous trials count authorized sends and waiting omissions. Ten separate Immediate probes run one second apart, through a supervised dispatcher and a named Oban instance with actual staging and delivery workers. They measure database attempt start and loopback arrival from the selection timestamp. These probes include queue latency. For stalled and saturated waves the log also reports per-wave counts and p50 / p95 / maximum milliseconds for pool checkout, SQL containing `FOR UPDATE` and selection discovery queries. Locking query times include execution and any waits.

Kill the first controller with all 40 unresolved and restart after every deadline. Recovery timing begins before signalling the replacement process to start the scheduler. Record downtime and the amount already overdue independently. The [summary](../tests/performance/dispatch_summary.py) requires three complete logs, checks the sample populations and evaluates nearest-rank percentiles separately per trial. The summary requires clean controller sources at the same commit, hostname hash and PostgreSQL version, with three distinct databases. Verify the separate restore log independently. Separate restart cases check a hold, incident closure and withdrawal during downtime. The restore exercise copies the stopped database before withdrawal, verifies that matching credentials again resolve the old publication in the copy, and repeats withdrawal before starting dispatch. This ordering depends on the operator. With matching private credentials, a restore can revive an approval before reconciliation. No test sends to an external receiver.

For the companion load comparison, run `python tests/performance/dispatch_load.py "$logs/compare"` from the repository root in the same shell **before** removing the disposable Compose project. The [driver](../tests/performance/dispatch_load.py) waits for an installed wave before running the inventory, expiry, mass expiry and matched continued Routine profiles. It records how many waves finish while each command runs, including its setup. The companion summary includes all waves in each ten-wave batch, including those outside the direct workload clocks. For pages, silences, started timeouts, queued expiries and refusals separately, the driver checks both mode and worst batch p95 against 250 ms and maximum against 500 ms. Missing or repeated waves and incomplete samples fail the run. Inspect both sets of logs even if the driver succeeds. Each batch exercises ten waves with fresh owners. Review the gaps between batches separately. These independent controller VMs use the same PostgreSQL server and storage, with distinct databases and pools. This measures resource contention. It cannot certify competition inside one production controller's pool or queues.

### Rollout rehearsal on the agents host

**Live activation remains blocked.** These measurements use a six-CPU Linux x86-64 host with PostgreSQL 18.6 in an isolated Compose project (`postgres@sha256:d3e1620b530c944afa6e887d22eb899824da68e19c52024bf98f5220c88a65b2`). The controller runtime is unchanged from `d0419d8`. All triples below are nearest-rank p50 / p95 / maximum in milliseconds unless marked otherwise. Thresholds above are unchanged.

The packaged 0.0.21 upgrade to local image `76087aa770d0` preserved one failed Immediate attempt and two waiting members in an open window. The offline dump restored those identities. On the forward path the receiver saw the same occurrence and body on rejection and successful retry, one audit delivery and one two-member burst. Four obligations settled. After another boot there were no additional calls during the observation window. The separate journal rehearsal recovered the original duplicate receipt after migration, restart and paired restore. Preview worked and live version 2 was refused.

#### Direct workloads without a choice provider

| Sample | Time | Other measurements |
| --- | --- | --- |
| Apply, 5,000 scopes, 4,996 pending | 474.8 / 527.1 / 527.1 | Exclusive gate 192.1 / 210.6 / 210.6, 50 queries |
| Health scan | 256.7 / 276.8 / 276.8 | 24 queries |
| Capture one contributor | 10.6 / 13.4 / 13.4 | 17 queries |
| Capture 500 contributors | 84.2 / 90.0 / 90.0 | 17 queries |
| Refresh after scan | 53.9 / 67.5 / 83.7 | Scan 86.6 / 94.6 / 95.6 |
| Refresh during scan | 131.7 / 163.2 / 204.8 | Assignment query 70.1 / 83.4 / 87.9 |
| Refresh during ten-incident scan | 149.5 / 162.4 / 162.4 | Assignment query 88.8 / 96.8 / 96.8 |

Apply, exclusive time and health scan all exceeded their maxima in the seven measured iterations. The 512-contribution scan during refresh took 86.9 / 107.4 / 111.6 ms and used 17 queries. The offline 500-contributor sample had 100 plans at 5.721 / 6.683 / 8.241 ms, preparation at 1.086 / 1.184 / 1.788 ms and resolution at 0.011 / 0.018 / 0.039 ms. Both sizes sent 816 bytes.

Three ordinary 5,000-stream waves drained in 1.121 / 1.129 / 1.068 seconds respectively, with 12, 12 and 11 unrelated reports and zero errors. Their report admission triples were 12.2 / 73.1 / 73.1, 10.7 / 37.0 / 37.0 and 10.8 / 19.2 / 19.2. Checkout p95 stayed below 0.33 ms. The first wave missed the 50 ms target. Its two slow reports took 73.1 ms during page 1 and 57.5 ms during pages 9 and 10.

| Continued Routine run | Immediate queue | Staging | Attempt from job insert | Receiver from eligibility | Background ingestion |
| --- | --- | --- | --- | --- | --- |
| Pilot with competing build | 77.6 / 188.2 / 188.2 | 44.1 / 440.8 / 440.8 | 170.6 / 749.3 / 749.3 | 120.0 / 1132.7 / 1132.7 | 31.2 / 131.6 / 543.9 |
| Quiet 1 | 39.8 / 50.9 / 50.9 | 28.4 / 46.9 / 46.9 | 92.9 / 130.0 / 130.0 | 80.8 / 201.4 / 201.4 | 17.1 / 25.9 / 105.1 |
| Quiet 2 | 41.5 / 95.8 / 95.8 | 28.6 / 72.6 / 72.6 | 93.4 / 170.3 / 170.3 | 79.8 / 227.6 / 227.6 | 17.5 / 29.9 / 178.0 |
| Quiet 3 | 38.3 / 70.6 / 70.6 | 31.0 / 56.6 / 56.6 | 91.2 / 155.2 / 155.2 | 77.9 / 172.2 / 172.2 | 18.0 / 29.0 / 174.7 |

The pilot took 53.58 s and missed 410 joins. Those members went direct. PostgreSQL logged 30 lock timeouts on commit and five statement timeouts. Receipt to settlement reached 9.02 s. This overlap with image work does not establish a cause. All 1,010 messages reconciled, including credits. Each quiet run delivered ten pages and 100 summaries of ten without a timeout, missed member or unexpected duplicate. Latest joins were 21.69, 22.89 and 22.50 s and drains were 34.44, 34.66 and 35.13 s. Maximum receipt to settlement was 56 ms. Overall checkout p95 was at most 0.68 ms. No background report failed.

#### Installed test build at `4830f8f`

The initial pilot passed 92 of 93 tests. Stalled wave 5 reached 629.7 ms queued lag, exceeding both the per-wave p95 and maximum limits. Read-only review activity overlapped this pilot. The probe subsequently added reason checks, actual queued delivery for spaced pages, withdrawal, connection refusal and SQL telemetry. Each of three clean trials passed 119 tests and the numeric summary. This does not erase the pilot failure.

| Path and samples per trial | Trial 1 | Trial 2 | Trial 3 |
| --- | --- | --- | --- |
| Valid, 104 | 43.3 / 56.6 / 59.7 | 50.7 / 60.6 / 69.6 | 42.1 / 56.6 / 62.5 |
| Page subset, 91 | 43.1 / 55.3 / 57.3 | 49.7 / 58.6 / 62.8 | 40.9 / 55.7 / 57.4 |
| Silence subset, 13 | 51.5 / 59.7 / 59.7 | 59.8 / 69.6 / 69.6 | 54.0 / 62.5 / 62.5 |
| Abstain, 104 | 35.1 / 130.8 / 179.2 | 33.0 / 42.3 / 58.4 | 33.5 / 42.9 / 50.4 |
| Invalid reply, 104 | 35.7 / 47.4 / 74.6 | 32.8 / 51.9 / 58.1 | 33.6 / 41.6 / 51.3 |
| HTTP 503, 104 | 33.1 / 43.9 / 52.1 | 31.6 / 39.6 / 48.9 | 32.5 / 41.2 / 47.1 |
| Connection refused, 104 | 120.6 / 137.1 / 147.9 | 118.1 / 139.2 / 146.0 | 119.0 / 169.9 / 190.8 |
| Withdrawal, 104 | 47.3 / 58.9 / 63.9 | 40.2 / 59.9 / 63.0 | 41.7 / 54.2 / 56.9 |
| Capacity refusal, 130 | 150.1 / 166.6 / 166.6 | 146.9 / 161.0 / 161.0 | 147.6 / 177.9 / 177.9 |
| Stalled started, 104 | 47.3 / 78.2 / 92.5 | 52.6 / 79.1 / 92.8 | 51.3 / 114.9 / 114.9 |
| Stalled queued, 416 | 85.9 / 124.5 / 143.5 | 92.0 / 125.9 / 141.4 | 91.7 / 179.4 / 206.2 |
| Saturated started, 104 | 46.1 / 75.3 / 83.1 | 45.5 / 75.1 / 83.3 | 44.3 / 73.3 / 77.5 |
| Saturated queued, 416 | 86.8 / 120.6 / 134.3 | 87.9 / 120.3 / 131.8 | 83.0 / 119.5 / 127.1 |
| Recovery started, 104 | 110.0 / 143.7 / 160.6 | 114.7 / 152.9 / 204.1 | 112.8 / 123.2 / 138.7 |
| Recovery queued, 416 | 186.8 / 226.1 / 250.6 | 194.1 / 359.3 / 620.8 | 186.2 / 224.9 / 263.4 |
| Downtime, 13 | 2534.4 / 2635.2 / 2635.2 | 2519.4 / 2555.1 / 2555.1 | 2528.7 / 2564.5 / 2564.5 |
| Already overdue, 13 | 884.2 / 989.5 / 989.5 | 888.8 / 1007.5 / 1007.5 | 884.6 / 934.9 / 934.9 |
| Started from deadline including downtime, 104 | 1002.4 / 1133.2 / 1150.1 | 1006.9 / 1160.5 / 1211.6 | 999.0 / 1052.4 / 1059.2 |
| Queued from deadline including downtime, 416 | 1073.9 / 1190.7 / 1240.1 | 1078.1 / 1366.9 / 1628.3 | 1077.1 / 1148.3 / 1178.8 |
| Spaced attempt, 10 | 85.8 / 107.3 / 107.3 | 85.6 / 123.9 / 123.9 | 81.7 / 128.9 / 128.9 |
| Spaced receiver, 10 | 116.7 / 126.6 / 126.6 | 103.3 / 136.8 / 136.8 | 96.2 / 148.7 / 148.7 |

The valid series includes 39 silences and 273 explicit pages across all trials. Every quota contention wave returned eight fallbacks with zero omissions, maximum 37.8 ms. All 390 excess choices fell back before expiry. All 1,560 overdue choices across 39 process kills resolved with timeout and no new provider call. The downtime and deadline rows use elapsed time including downtime where applicable. Only recovery from scheduler startup uses the restart thresholds. All 30 spaced probes reached the approved destination and all 30 independent support deliveries arrived, with 60 distinct accepted attempts. There were no missed probes or unexpected repeats.

For the 78 stalled and saturated waves, each wave recorded 264–277 selection discovery queries, 144–181 locking queries and 663–699 checkout observations. Taking the largest observed value for each per-wave statistic gives 1.20 / 1.94 / 11.25 ms for discovery, 1.07 / 15.59 / 79.84 ms for locking SQL and 0.083 / 4.476 / 89.561 ms for checkout. These include the concurrent observation workload. Connection refusal and withdrawal timings bound detection and processing together. The test does not isolate a kernel transport timestamp.

#### Companion workloads

One comparison per mode ran on the same host and server with independent databases, no external traffic and unchanged direct fixtures. Each included seven inventory samples, 20 refreshes after scan, 20 overlapping refreshes, seven ten-incident overlaps, three mass expiries and ten direct pages during a 1,000-member Routine drain. In that order of workload groups (inventory, refreshes, mass, drain), completed choice waves numbered 9 / 34 / 8 / 26 for valid replies, 3 / 11 / 3 / 9 for stalled and 2 / 10 / 3 / 8 for saturated. These counts include setup and teardown. Pauses between waves mean they do not prove overlap for every individual request. The driver now evaluates inventory, refresh, mass expiry and continued Routine limits from the logs, including targets that the underlying profile can leave out of its issues list.

| Direct path | Valid replies | Stalled | Saturated |
| --- | --- | --- | --- |
| Apply | 541.8 / 648.4 / 648.4 | 548.5 / 643.5 / 643.5 | 523.7 / 613.3 / 613.3 |
| Exclusive | 221.0 / 246.7 / 246.7 | 211.0 / 277.7 / 277.7 | 206.9 / 240.3 / 240.3 |
| Health scan | 284.5 / 375.6 / 375.6 | 277.7 / 308.7 / 308.7 | 274.6 / 390.1 / 390.1 |
| Capture 500 | 97.3 / 121.9 / 121.9 | 98.9 / 147.6 / 147.6 | 93.7 / 112.3 / 112.3 |
| Refresh after scan | 72.2 / 96.3 / 144.0 | 57.6 / 76.9 / 154.0 | 65.0 / 83.2 / 87.3 |
| Refresh during scan | 161.3 / 218.5 / 242.1 | 142.8 / 178.7 / 206.2 | 148.7 / 165.1 / 190.7 |
| Overlapping assignment query | 84.1 / 122.1 / 186.7 | 74.6 / 97.5 / 115.7 | 82.7 / 94.4 / 94.9 |
| Overlapping scan | 103.9 / 145.0 / 201.6 | 93.9 / 114.3 / 131.0 | 100.3 / 128.4 / 128.9 |
| Refresh during ten-incident scan | 168.4 / 208.4 / 208.4 | 159.4 / 256.4 / 256.4 | 156.8 / 174.9 / 174.9 |
| Ten-incident assignment query | 97.7 / 135.8 / 135.8 | 96.4 / 132.7 / 132.7 | 91.7 / 96.5 / 96.5 |
| Mass expiry wave 1 admission | 14.3 / 90.3 / 90.3 | 11.1 / 65.1 / 65.1 | 11.1 / 66.7 / 66.7 |
| Mass expiry wave 2 admission | 11.3 / 39.7 / 39.7 | 9.9 / 32.1 / 32.1 | 13.2 / 52.6 / 52.6 |
| Mass expiry wave 3 admission | 14.8 / 47.2 / 47.2 | 12.5 / 33.4 / 33.4 | 15.4 / 49.0 / 49.0 |
| Direct Immediate queue | 50.1 / 88.1 / 88.1 | 43.8 / 59.2 / 59.2 | 46.1 / 59.3 / 59.3 |
| Staging | 37.0 / 159.1 / 159.1 | 32.9 / 78.7 / 78.7 | 36.7 / 101.7 / 101.7 |
| Attempt from staging job insert | 118.9 / 255.6 / 255.6 | 111.8 / 151.6 / 151.6 | 115.5 / 176.2 / 176.2 |
| Receiver from eligibility | 98.8 / 303.6 / 303.6 | 101.1 / 203.0 / 203.0 | 98.8 / 269.2 / 269.2 |
| Background admission during drain | 20.4 / 45.7 / 163.2 | 19.0 / 33.6 / 207.5 | 19.6 / 34.2 / 147.9 |

All three modes exceeded the apply, exclusive, scan and capture maxima. Capture remained at 17 queries. Mass expiry drained within 1.38 s with no errors and checkout p95 below 1.5 ms, but four waves missed admission p95. All 30 pages arrived. Valid and saturated traffic exceeded the receiver budget. Latest joins were 26.48, 25.24 and 24.39 s, so only saturated met the join budget. Drains took 35.71, 34.81 and 35.58 s. Each had 100 correct bursts, zero direct releases, zero database timeouts, zero unexpected repeats and no failed background reports. Overall checkout p95 stayed below 0.85 ms.

The companion dispatcher completed 80 valid waves at 43.8 / 89.8 / 159.0 ms including 80 silences. Over 30 waves each, stalled started and queued lag were 50.7 / 101.5 / 137.2 and 93.4 / 167.5 / 651.4 ms. Saturated started and queued lag were 45.7 / 76.0 / 146.4 and 86.7 / 134.8 / 426.3 ms. The 300 refusals took 170.3 / 244.9 / 323.2 ms. **Two waves failed.** Stalled batch 3 wave 7 reached 651.4 ms queued with a maximum checkout of 117.2 ms and locking SQL of 114.0 ms. Saturated batch 3 wave 1 had queued p95 421.1 ms, maximum checkout 118.1 ms and locking SQL 123.1 ms. The stalled batch included database teardown and a forced checkpoint with 7.679 seconds spent syncing. Timing alone cannot attribute the lag to storage.

The companion test does not establish same-pool behavior or deliberate contention on a specific assignment lock. The 5,000-scope synthetic review does not install a 5,000-output provider. Recheck in one controller before any live decision. Operator agreement on replay labels is still outstanding. Keep version 2 disabled.

#### Supplemental mass expiry series

With `MONDEK_EXPIRY_SERIES=qualify` or `control`, the profile records query durations and samples heavyweight lock waits across the profile database every 10 ms plus query time. It records sampler wakeup lateness during slow admissions. A zero lock sample count cannot exclude short waits, lightweight locks or I/O. Compare these instrumented runs with each other. The extra sampling changes the workload relative to the ordinary waves.

Before `444841b`, series 1 logged all 15 waves and 171 reports, p95 21.0 ms and maximum 74.9 ms. Wave 1 missed the individual admission target. Series 2 logged 14 waves and 161 reports, p95 23.3 ms and maximum 71.7 ms. Waves 1, 2 and 15 missed the target. Wave 4 had all 5,000 transitions but lacked one page timing. This invalidated the series. The observer could shut down the scanner after seeing the commit and before receiving its callback. The replacement series waits for that callback inside the elapsed interval.

Each replacement series used 15 waves in a fresh VM with the full first report included. All 90 waves completed without report errors. Three scanner-on series passed the supplemental aggregate limit. Scanner-off control 3 exceeded 50 ms at p95. This comparison does not clear the original per-wave misses or establish a cause.

| Scanner | Series | Reports | Admission p50 / p95 / max (ms) | Highest wave checkout p95 (ms) | Longest observation (s) | Lowest reports/s |
| --- | --- | --- | --- | --- | --- | --- |
| On | 1 | 176 | 11.6 / 23.7 / 64.9 | 1.24 | 1.200 | 9.99 |
| On | 2 | 171 | 11.1 / 24.2 / 74.7 | 0.59 | 1.181 | 9.95 |
| On | 3 | 171 | 11.0 / 25.6 / 69.9 | 1.19 | 1.169 | 9.97 |
| Off | 1 | 120 | 17.3 / 25.9 / 59.4 | 0.33 | 0.752 | 10.64 |
| Off | 2 | 120 | 16.9 / 25.3 / 55.7 | 0.26 | 0.752 | 10.64 |
| Off | 3 | 120 | 16.9 / 51.7 / 65.9 | 0.66 | 0.751 | 10.65 |

Each scanner-on series had one report at or above 50 ms, the first report of wave 1 during page 1. The respective times were 64.932, 74.694 and 69.907 ms, with 28.698, 30.652 and 26.457 ms in measured queries. The first control reports took 59.420, 55.650 and 54.834 ms without a scanner. Control 3 wave 9 also had slow reports at positions 1, 3, 4, 5, 6 and 7, taking 65.889, 51.716, 62.424, 52.342, 65.670 and 57.741 ms respectively. Measured queries accounted for 49.4–62.8 ms per report in that cluster, including one query per report taking 36.5–49.4 ms. Across all slow reports, four to six overlapping samples per report found no heavyweight lock waits. Maximum sampler lateness was 4.16 ms.

### Inventory and database follow-up on the agents host

A fresh disposable PostgreSQL 18.6 instance on the same host repeated the pending urgency inventory at `2757bf9`. The two inventory reads during apply still validate the complete review boundary, including the read under exclusive activation. At `5a112df` the preview and health scan evaluate consecutive equivalent health scopes together for aggregate results. They retain individual visible rows, scenario counts and issue identities. Approval, choice groups, intentional blocks and health overrides disable grouping. At `1ce4ef0` the generation query returns two small preferences as a PostgreSQL array and Elixir constructs the same declaration map. An unmarked generation still has no declarations. There is no persistent cache or schema change.

Each cell shows median / maximum milliseconds from seven samples after warm-up. Nearest-rank p95 equals maximum. Query counts remained 50 for apply, 24 for scan and 17 for capture. The first combined run used the same sources before commit.

| Pending inventory, 5,000 scopes | Apply | Exclusive | Health scan | Capture 500 |
| --- | --- | --- | --- | --- |
| Before | 467.5 / 481.5 | 185.3 / 187.8 | 255.4 / 267.8 | 95.8 / 100.6 |
| Grouping alone | 386.2 / 435.2 | 185.3 / 211.6 | 170.7 / 203.8 | 92.7 / 103.6 |
| Combined 1 | 367.6 / 376.7 | 178.8 / 180.6 | 156.4 / 173.4 | 93.5 / 95.1 |
| Combined 2 | 369.4 / 388.0 | 179.6 / 183.9 | 160.2 / 166.8 | 81.5 / 86.8 |
| Combined 3 | 354.5 / 379.5 | 170.5 / 187.6 | 156.0 / 166.3 | 84.2 / 89.9 |

All three combined quiet trials met these four gates. Most of the improvement was outside the database. Median accumulated query time during apply went from 274.9 ms to 265.2, 271.2 and 255.8 ms. An isolated PostgreSQL comparison across 9,995 definitions took 73.9 ms building the JSON object and 59.3 ms returning the pair. A separate experiment using `jsonb_to_record` took 161.2 ms and was discarded.

The reference workload has a single publisher. A separate in-memory preview check with four runners, four mappings, one page route, 5,000 health scopes and seven iterations after warm-up took a median 2.7 ms with consecutive publishers and 46.5 ms alternating runners. This measures only evaluation. Interleaving reduces the benefit because the implementation preserves traversal order, including the last urgency for a repeated issue identity.

#### PostgreSQL commit timing

On the disposable server with fsync and synchronous commit enabled, two concurrent local Unix socket clients ran 1,200 transactions each at a target 100/s per client. One repeatedly selected 1 and the other incremented a single row in an ordinary logged table. Each used `pgbench -n -t 1200 -R 100 --random-seed=42 -c 1 -l` with its own single-statement file. Repeat with a manual checkpoint three seconds into the second pair **only on the disposable server**. Use log latency minus schedule lag. All 2,400 increments persisted through the final read.

| Probe | p50 | p95 | p99 | Maximum (ms) |
| --- | --- | --- | --- | --- |
| Quiet read | 0.220 | 0.378 | 0.538 | 0.918 |
| Quiet write | 0.561 | 0.796 | 1.053 | 35.217 |
| Read with checkpoint | 0.162 | 0.294 | 0.374 | 2.155 |
| Write with checkpoint | 0.562 | 0.769 | 13.476 | 68.076 |

The forced checkpoint ran from 16:24:55.849 to 16:24:57.236 UTC on 2026-12-31. PostgreSQL reported 1.388 s total and 0.933 s sync time across 68,829 files, with the longest sync at 70 ms. All 13 writes over 5 ms in that run completed during the checkpoint. The quiet run also had one write over 5 ms. This isolates a tail latency issue on this host. It cannot attribute earlier application failures to a specific storage layer. Retain durability settings and correlate host device latency with checkpoint and WAL flush timings in the next infrastructure test.

#### Inventory with companion traffic

One follow-up per mode repeated the pending inventory against a separate database on the same server. Start the inventory after the first completed wave in a single batch of 14 valid, five stalled or five saturated waves. The valid batch began before committing the combined sources. At inventory completion the batches had finished 13, four and three waves respectively, including the first. All 24 dispatcher waves passed. The shorter batches differ from the earlier companion comparison. The table shows median / maximum milliseconds over seven measured inventory iterations.

| Traffic | Apply | Exclusive | Health scan | Capture 500 | Apply query time |
| --- | --- | --- | --- | --- | --- |
| Valid | 608.0 / 676.6 | 296.6 / 346.9 | 256.3 / 307.1 | 116.9 / 151.7 | 473.4 / 535.4 |
| Stalled | 444.4 / 538.6 | 214.6 / 271.0 | 179.3 / 255.7 | 95.4 / 119.3 | 294.3 / 381.2 |
| Saturated | 474.7 / 524.3 | 222.2 / 289.6 | 179.3 / 231.3 | 112.4 / 159.9 | 338.1 / 394.7 |

All modes missed apply, exclusive and capture budgets. Only the saturated scan met the scan budget. Query time includes database execution and communication with the client. The write probe does not explain the read workload by itself. Investigate server execution plans, buffer usage and CPU contention during concurrent inventory reads. This follow-up did not rerun the other rollout gates. Live version 2 remains disabled.

### Matched pre-Phase-4 comparison on agents

The branch point `aa96872` immediately precedes the first output-context change. Compare it with `6f20bee` using each revision's own runtime and migrations. Both revisions have identical dependency locks and the same pending urgency and matched continued Routine profiles. Copy the candidate's `notification_ingestion.exs` into the baseline snapshot for identical timing and percentile reporting. Compile each test build independently before timing. Use six Erlang schedulers, the same pinned PostgreSQL 18.6 Compose image as above, and a fresh server and volume per run. Run the pending inventory with seed 0, then `mix run --no-start profiles/notification_routed.exs --windows matched continued on`. Keep delegation absent. The order below reverses the middle pair to reduce ordering effects.

Inventory columns are maxima of seven measurements after warm-up. Page is the maximum of ten direct Immediate receiver arrivals. Ingest is background admission p95. Values are milliseconds except the last two columns, in seconds.

| Run | Revision | Apply | Exclusive | Scan | Capture 500 | Page | Ingest | Latest join | Drain |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | aa96872 | 495.2 | 194.8 | 253.1 | 91.8 | 193.8 | 26.7 | 21.59 | 34.90 |
| 2 | 6f20bee | 371.2 | 180.8 | 169.9 | 90.3 | 206.6 | 27.9 | 22.00 | 34.92 |
| 3 | 6f20bee | 370.3 | 180.7 | 172.7 | 93.2 | 177.6 | 28.6 | 22.31 | 35.46 |
| 4 | aa96872 | 500.0 | 200.135 | 268.7 | 94.3 | 165.0 | 27.6 | 21.97 | 35.16 |
| 5 | aa96872 | 463.2 | 184.5 | 252.8 | 91.0 | 188.7 | 27.1 | 22.21 | 34.14 |
| 6 | 6f20bee | 386.3 | 187.3 | 167.7 | 84.7 | 223.9 | 25.7 | 22.02 | 35.09 |

Every baseline run missed the present apply and scan limits. Run 4 also exceeded the exclusive budget. All three candidate runs met the direct limits. Taking the median of the three run medians, apply fell from 456.4 to 359.8 ms and scan from 242.3 to 153.3 ms. Accumulated apply query time fell from 273.3 to 259.0 ms. Median page times were 85.6 and 84.8 ms respectively. The candidate had a higher worst page time. Each run delivered 100 correct bursts of ten with no direct Routine releases, database timeouts or failed background reports.

#### Matched MacBook Air runs

The Apple M2 MacBook Air ran the same six trials on macOS 15.8.1 arm64, Docker 29.9.2, Compose 5.6.1 and devenv 2.4.0. The Mac used the same PostgreSQL 18.6 image index digest with pulls disabled and built offline. The transferred patch reconstructed the same sources and collector. Both hosts used six Erlang schedulers. The columns and units match the agents table.

| Run | Revision | Apply | Exclusive | Scan | Capture 500 | Page | Ingest | Latest join | Drain |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | aa96872 | 289.9 | 118.8 | 149.3 | 61.7 | 116.9 | 30.0 | 18.44 | 33.22 |
| 2 | 6f20bee | 229.0 | 112.9 | 104.7 | 69.5 | 120.5 | 31.2 | 19.00 | 33.71 |
| 3 | 6f20bee | 249.5 | 115.9 | 96.8 | 63.4 | 131.1 | 26.2 | 18.96 | 33.68 |
| 4 | aa96872 | 295.4 | 113.6 | 159.7 | 64.4 | 132.3 | 32.9 | 20.22 | 33.48 |
| 5 | aa96872 | 303.2 | 122.5 | 163.1 | 55.8 | 115.2 | 26.9 | 18.25 | 34.12 |
| 6 | 6f20bee | 271.5 | 143.5 | 108.8 | 102.3 | 118.3 | 27.9 | 20.49 | 33.04 |

Run 6 exceeded the 100 ms capture limit at 102.273 ms despite an empty Routine issues list. All six Mac runs delivered 100 correct bursts of ten each with no direct releases, database timeouts or failed background reports.

The median of the three run medians for apply fell from 280.6 to 220.1 ms on the Mac (22%) and from 456.4 to 359.8 ms on agents (21%). Scan fell from 149.4 to 93.6 ms on the Mac (37%) and from 242.3 to 153.3 ms on agents (37%). On both revisions agents took about 1.63 times as long for these operations. Median accumulated apply query time was 162.8 then 156.1 ms on the Mac versus 273.3 then 259.0 ms on agents. The candidate had a similar median page time to the baseline on each host. Median Routine drain increased by about 0.2 s on each host.

These results support a persistent host difference and a net code improvement on this inventory. The comparison cannot separate CPU, storage, virtualization and database transport costs. Three runs per revision provide limited information about rare stalls. The Mac comparison excludes concurrent choice traffic. Phase 4 dispatcher saturation, expiry and restart have no equivalent in the baseline. The rollout decision remains on hold.

### Reusing decompressed configuration definitions

The warmed pending inventory returned 4,999 streams. On agents the live prepared statement used 46,242 shared buffer hits, zero reads, zero temporary blocks and zero WAL records. One PostgreSQL core was busy. Replacing both urgency expressions with SQL NULL reduced median client time from 124.7 to 19.0 ms across 30 samples, but PostgreSQL also removed both configuration joins. That control cannot isolate JSON processing alone.

The candidate uses an empty JSON path and an OFFSET 0 subquery so PostgreSQL can reuse each decompressed definition for the admission marker, check preference and output lookup. Both generation joins remain. The controller still receives only the declaration pair. A disposable SQL comparison returned identical results for 44 combinations of definitions and keys, including SQL and JSON nulls, scalar definitions, malformed legacy outputs and a non-first match.

On the same six-CPU agents VM and pinned PostgreSQL 18.6 server, we alternated 904ceff and 371e2fe using the urgency profile above with seed 0 and six BEAM schedulers. Each cell is median / maximum milliseconds over seven measured iterations after warm-up. The plain pair ran baseline first and the declared pair ran candidate first.

| Workload | Apply | Exclusive | Health scan | Capture 500 |
| --- | ---: | ---: | ---: | ---: |
| Pending baseline 1 | 365.1 / 436.5 | 175.6 / 210.3 | 159.4 / 186.8 | 86.0 / 96.0 |
| Pending candidate 1 | 295.8 / 371.3 | 143.0 / 196.9 | 134.4 / 146.7 | 91.4 / 99.5 |
| Pending baseline 2 | 362.3 / 397.9 | 176.6 / 219.8 | 158.5 / 171.7 | 84.9 / 95.5 |
| Pending candidate 2 | 313.4 / 331.1 | 150.0 / 162.2 | 130.4 / 139.2 | 91.5 / 95.5 |
| Pending baseline 3 | 371.8 / 381.0 | 172.0 / 189.4 | 152.3 / 157.8 | 94.8 / 114.9 |
| Pending candidate 3 | 329.2 / 333.6 | 151.9 / 181.6 | 131.3 / 146.3 | 94.2 / 96.4 |
| Plain baseline | 192.1 / 224.0 | 92.4 / 96.3 | 80.2 / 102.7 | 84.0 / 108.7 |
| Plain candidate | 197.9 / 248.7 | 97.7 / 110.7 | 82.9 / 162.3 | 84.1 / 88.7 |
| Declared candidate | 247.3 / 256.3 | 121.9 / 127.1 | 100.7 / 111.1 | 89.6 / 99.5 |
| Declared baseline | 275.4 / 301.6 | 133.3 / 146.6 | 112.9 / 130.6 | 96.5 / 109.0 |
Across the three pending pairs, the median of run medians fell from 365.1 to 313.4 ms for apply (14%) and 158.5 to 131.3 ms for health scans (17%). All three candidate runs met the direct inventory limits. Capture had little margin. Its median of run medians increased from 86.0 to 91.5 ms, with a candidate maximum of 99.524 ms against 100 ms. The plain pair had slightly slower apply and scan medians and the declared pair improved. One pair per mode cannot establish a stable change for either.

The companion check repeated the pending candidate with the same separate-database setup as the earlier inventory follow-up. Start the inventory after the first completed installed dispatcher wave, with 14 accepted, five stalled or five saturated waves in the batch. The table uses the same median / maximum convention.

| Traffic | Apply | Exclusive | Health scan | Capture 500 |
| --- | ---: | ---: | ---: | ---: |
| Accepted | 369.0 / 434.4 | 166.9 / 207.0 | 146.3 / 175.2 | 109.3 / 128.2 |
| Stalled | 362.4 / 456.4 | 187.2 / 215.5 | 157.6 / 188.3 | 88.3 / 94.0 |
| Saturated | 410.3 / 490.9 | 201.8 / 287.5 | 155.8 / 180.6 | 89.9 / 133.1 |
All 24 waves passed. At inventory completion 10, three and three waves respectively had completed, including the first. All three exclusive maxima exceeded 200 ms. Stalled and saturated apply exceeded 450 ms. Accepted and saturated capture exceeded 100 ms. All scans stayed below 250 ms.

### Narrower shared evidence reads

For shared conditions, 3003020 selects the incident, stream and assignment fields used for membership and support instead of transferring full records for each contributor. The effective observation, configuration generation and context schema joins are unchanged. Individual events retain their existing query. The same pending workload ran three times without companion traffic and once per companion mode.

| Traffic | Apply | Exclusive | Health scan | Capture 500 |
| --- | ---: | ---: | ---: | ---: |
| Quiet 1 | 291.5 / 336.0 | 141.5 / 164.5 | 121.8 / 139.4 | 46.5 / 47.7 |
| Quiet 2 | 309.1 / 325.2 | 146.1 / 159.0 | 140.3 / 146.7 | 48.1 / 52.9 |
| Quiet 3 | 301.9 / 366.9 | 146.3 / 212.7 | 130.6 / 177.6 | 47.3 / 49.6 |
| Accepted | 348.3 / 414.8 | 170.9 / 209.2 | 140.8 / 177.2 | 57.6 / 100.8 |
| Stalled | 359.8 / 424.4 | 157.8 / 211.9 | 137.5 / 179.0 | 59.4 / 64.0 |
| Saturated | 391.6 / 429.0 | 184.6 / 215.6 | 163.1 / 206.6 | 47.7 / 49.5 |
Quiet 500-contributor capture fell from 91.5 to 47.3 ms by median of run medians. Capture used 17 queries at one, 50 and 500 contributors throughout. All 24 dispatcher waves passed, with 10, three and three completed by the end of each inventory. These companion runs use separate databases and pools and cannot establish behavior under contention in one controller.

**Keep version 2 disabled.** Apply and scan met their limits in all six runs. Exclusive time exceeded 200 ms in quiet run 3 and all companion modes. Accepted traffic also produced a 100.795 ms capture against the 100 ms maximum. Keep these misses in the record. The exclusive interval includes commit, so its duration alone cannot distinguish slow inventory reads from commit stalls. Measure both separately before changing the lock boundary. The other rollout gates were not rerun here.

### Exclusive activation timing

At `51179f7` the [urgency profile](../controller/profiles/notification_urgency_test.exs) adds a `gate` object to each apply sample and emits `null` for other operations. The interval still starts at the exclusive advisory lock response and ends at the commit response. Acquisition wait and the earlier review are excluded. The profile requires one lock, one inventory read and a completed commit. It classifies the captured statements after measuring the operation.

The first three fields are Ecto client query times. They include transport, scheduling and work such as Postgrex row decoding. They cannot isolate server execution or WAL flush time.

- `inventory_ms` measures the health inventory query joining result streams to correlation memberships.
- `other_queries_ms` sums all remaining non-commit queries inside the interval.
- `commit_ms` measures the commit round trip.
- `decode_ms` sums the separate result decoding times reported by Ecto.
- `remaining_ms` covers elapsed time outside those measurements, including Ecto loading, inventory processing, review digest work, scheduling and telemetry overhead.

The same six-scheduler pending workload ran three times in isolation and once per companion mode on agents. Each row gives the median and maximum exclusive interval over seven warmed applies in milliseconds. All five components come from the single slowest apply by exclusive duration in that row. Rounding can affect the sum.

| Traffic | Median | Maximum | Inventory | Other queries | Commit | Decode | Remaining |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Quiet 1 | 141.05 | 162.30 | 107.35 | 5.57 | 1.06 | 0.49 | 47.84 |
| Quiet 2 | 145.04 | 149.39 | 99.06 | 4.97 | 0.85 | 0.29 | 44.23 |
| Quiet 3 | 144.47 | 159.76 | 106.12 | 4.82 | 0.89 | 0.40 | 47.52 |
| Accepted | 183.63 | 193.78 | 116.94 | 6.73 | 0.56 | 0.48 | 69.06 |
| Stalled | 174.51 | 177.48 | 111.58 | 5.52 | 0.73 | 0.48 | 59.16 |
| Saturated | 158.16 | 241.40 | 116.50 | 12.13 | 1.00 | 0.59 | 111.17 |

All 24 installed dispatcher waves passed. At inventory completion 10 accepted, three stalled and three saturated waves had completed, including the first in each batch. Five inventory trials passed all limits. The only miss in 42 measured applies was the sixth saturated sample. Its commit took 1.004 ms. The longest commit across all six trials took 1.280 ms.

Compared with the median-duration sample from that same saturated run, the miss added 83.238 ms. The remainder increased by 53.583 ms (64% of the difference), the inventory query by 22.463 ms (27%) and commit by 0.275 ms. This identifies where time accumulated in that sample. It cannot distinguish computation, garbage collection and scheduling delays within the remainder, or explain earlier uninstrumented misses. Profile inventory assembly and review digest work alongside BEAM scheduling under load before changing transaction boundaries. The rollout hold remains in place.

### Scope assembly and review digest under load

A temporary copy of the pending urgency profile at `aa17c05` traced only the applying BEAM process on agents. The six-scheduler test used the same PostgreSQL image, fixture, seed, seven warmed samples per run and companion batches as the exclusive timing series. These are diagnostic runs. Tracing adds work and returning trace events to the measured process after each apply can change subsequent garbage collection.

For each apply, use an OTP trace session with local call tracing by arity, monotonic timestamps, running events and garbage collection events. Within the exclusive interval, take the health inventory query response from Ecto telemetry. Use the subsequent entries to `NotificationReviewInventory.losses/2`, `NotificationProjectPreview.digest/4` and `valid?/2` in order, before commit. This excludes the earlier review outside the lock.

- Assembly spans the inventory response to the start of loss processing. It includes Ecto loading and health scope construction. It excludes Postgrex query time, loss scopes and sorting.
- Digest spans digest entry to token verification entry. It includes preparing the review state, deterministic serialization and hashing.
- GC sums minor and major collection intervals within those two spans. Off-scheduler time sums paired BEAM process out/in intervals there. Both are already included in wall time and can overlap. Yields and waits count as off-scheduler time. OS preemption while the BEAM considers the process scheduled is invisible to this metric.

Each row describes one sample, the longest exclusive interval in that run, in milliseconds. Other remainder is the part of `remaining_ms` outside the two traced spans.

| Traffic | Exclusive | Inventory query | Assembly | Digest | Other remainder | GC | Off-scheduler |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Quiet 1 | 163.58 | 102.80 | 22.32 | 25.15 | 6.45 | 11.96 | 1.05 |
| Quiet 2 | 161.16 | 104.96 | 16.08 | 26.41 | 7.39 | 7.83 | 1.21 |
| Quiet 3 | 174.19 | 116.48 | 19.61 | 20.87 | 10.82 | 6.95 | 1.08 |
| Accepted | 191.45 | 121.78 | 20.15 | 29.71 | 13.63 | 7.92 | 1.35 |
| Stalled | 201.69 | 138.11 | 21.93 | 26.96 | 7.84 | 10.32 | 1.48 |
| Saturated | 201.88 | 133.25 | 27.39 | 24.72 | 8.21 | 14.69 | 0.93 |

All 24 dispatcher waves passed. At inventory completion 10 accepted, three stalled and three saturated waves had completed, including the first. The dispatcher ran in a separate BEAM instance with its own pool and database on the same host and PostgreSQL server. These results cannot establish behavior in one controller.

Across 21 quiet and 21 companion applies respectively, median assembly took 18.96 and 21.89 ms, digest took 23.36 and 25.83 ms, and the health inventory query took 96.43 and 112.08 ms. Median GC across the two spans rose from 7.92 to 10.47 ms. Median off-scheduler time was 1.39 and 1.57 ms. No individual off-scheduler gap in either span exceeded 0.68 ms.

Two stalled samples exceeded 200 ms. The second-longest (200.803 ms) had a 38.395 ms digest and a 125.718 ms inventory query. The fourth saturated sample exceeded both apply (518.496 ms against 450 ms) and exclusive (201.882 ms against 200 ms) limits. All other inventory gates passed. The previous 111.173 ms remainder did not recur. The largest here was 68.919 ms. These measurements do not identify the cause of the earlier spike.

In the slowest saturated sample the exclusive interval was 35.126 ms longer than in the median-duration sample from that run. The inventory query alone took 34.747 ms longer (133.252 versus 98.505 ms). The digest took 5.475 ms less. With inventory reads the largest component in every miss, prioritize reducing the work needed to revalidate the inventory while retaining both generation checks and the signed review boundary. Keep live version 2 disabled.

### Fixed health inventory limit

The health read now gives PostgreSQL the existing 5,001-row limit as a SQL literal derived from the 5,000-scope cap. The extra row still detects overflow. Both live flags remain parameters. The generation joins, admission rules, ordering before signing and exclusive revalidation are unchanged. After timing, the updated profile removes the runner scope, verifies acceptance of 5,000 health outputs, then checks that 5,001 trigger rejection on both review paths and overflow in routing health.

A disposable diagnostic reused the pending fixture and the captured health SELECT on PostgreSQL 18.6. In one transaction with `SET LOCAL plan_cache_mode = force_generic_plan`, prepare the three variants below and use `EXPLAIN (ANALYZE, BUFFERS, TIMING OFF, FORMAT JSON) EXECUTE` for the exclusive read with both flags false. The figures are median server execution times after one warm-up and seven measured executions per variant. The join is the immediate child of Limit.

| Variant | Join | Shared hits | Median ms |
| --- | --- | ---: | ---: |
| Bound limit and flags | Nested loop | 46,242 | 71.225 |
| Literal limit and bound flags | Hash join | 4,255 | 54.236 |
| Literal limit and false flags | Nested loop | 4,254 | 106.397 |

Only the diagnostic forced a plan. The following full workload runs used the default plan cache mode, the same six-scheduler agents environment and seed 0. Baseline `ed5cceb` and the candidate (`41058f8` runtime) alternated for three pending pairs. Each cell gives the median / maximum milliseconds for seven warmed samples. Inventory is the Ecto health query inside the exclusive interval.

| Run | Apply | Exclusive | Inventory | Scan | Capture 500 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Baseline 1 | 288.7 / 335.3 | 137.7 / 160.1 | 87.2 / 108.3 | 131.1 / 144.4 | 45.2 / 46.1 |
| Candidate 1 | 267.1 / 312.5 | 123.5 / 158.0 | 71.3 / 83.8 | 105.2 / 151.5 | 44.8 / 47.9 |
| Baseline 2 | 300.3 / 328.3 | 143.1 / 158.0 | 90.9 / 107.3 | 127.9 / 139.5 | 44.7 / 46.0 |
| Candidate 2 | 258.3 / 264.2 | 123.9 / 136.3 | 70.3 / 85.0 | 102.1 / 119.8 | 43.9 / 44.7 |
| Baseline 3 | 292.0 / 311.4 | 140.4 / 159.8 | 89.7 / 107.9 | 124.2 / 136.9 | 45.5 / 47.1 |
| Candidate 3 | 256.3 / 272.3 | 122.1 / 135.0 | 70.6 / 78.4 | 105.0 / 110.2 | 46.1 / 49.1 |
| Accepted | 341.7 / 411.3 | 163.7 / 208.5 | 107.9 / 117.7 | 142.7 / 152.1 | 48.7 / 59.5 |
| Stalled | 305.1 / 357.4 | 166.6 / 181.0 | 74.9 / 106.0 | 141.6 / 151.9 | 57.2 / 106.0 |
| Saturated | 306.2 / 376.7 | 149.8 / 215.0 | 76.6 / 147.9 | 125.6 / 149.6 | 50.3 / 58.3 |

Across the three quiet pairs, the median of run medians fell from 89.7 to 70.6 ms for the locked inventory read, 140.4 to 123.5 ms for the exclusive interval, 292.0 to 258.3 ms for apply and 127.9 to 105.0 ms for scan. All six quiet runs passed. The post-measurement overflow checks were added after these pairs and passed separately and during all three companion runs.

A separate check on a fresh fixture with automatic plan selection executed each prepared statement ten times with both flags false. PostgreSQL reported five custom and five generic plans for each. Both started with nested loops. Executions six through ten used a hash join with the literal limit (median 57.010 ms) and a nested loop with the bound limit (70.321 ms). Statistics, incident counts and connection reuse can change this result.

All 24 dispatcher waves passed at `41058f8`. The inventory completed after 10 accepted, three stalled and three saturated waves respectively, using the same separate databases and pools as before. Each companion run missed a limit. The accepted exclusive interval reached 208.471 ms with 110.089 ms in the inventory query and 89.913 ms outside Ecto query and decode timers. The saturated interval reached 215.014 ms with 147.926 ms in the inventory query and 56.319 ms outside those timers. Stalled capture reached 105.950 ms against 100 ms. Keep live version 2 disabled. These runs do not requalify the other rollout gates.

### One-controller expiry and revalidation diagnostic

The installed test build runs one BEAM with six schedulers, one 12-connection controller pool and one disposable database. A separate read-only Postgrex observer outside the pool checks PostgreSQL lock waits and committed timeouts. The intentional assignment blocker occupies one controller connection. All HTTP traffic uses loopback. Public version 2 remains disabled.

Use the isolated Compose setup from [installed dispatcher qualification](#installed-dispatcher-qualification) with a fresh project and unused port. From the controller directory in devenv with the same test and database environment, run each trial even if an earlier trial reports a timing miss. Keep logs outside the checkout.

```sh
export MONDEK_DISPATCH_INSTALLED=1 MONDEK_DISPATCH_MIXED=1
for i in 81 82 83; do
  MONDEK_TEST_DATABASE=mondek_dispatch_profile$i \
    mix test profiles/notification_dispatch_test.exs --only mixed --seed 0 \
    >"$logs/mixed-$i" 2>&1 || echo "Inspect mixed-$i"
done
```

The test fills 5,000 scopes before installing the reviewed loopback policy. Of 4,999 outputs, 4,946 have pending generations and 50 independent choice owners fire CRIT. It aligns the choice deadlines, verifies eight distinct started requests, 32 queued choices and ten capacity refusals, then runs real Oban staging and delivery workers. The profile revalidates the installed version 2 review under exclusive activation without publishing another revision. It uses the 200 ms exclusive budget as a diagnostic threshold. This differs from the seven-sample version 1 apply benchmark.

A queued assignment is locked before expiry. After the deadline the observer checks for a blocked assignment query in the same database without the shared activation lock while that selection remains unresolved. It requests release 40 ms after detecting the wait. The test requires the deadline and wait to fall inside revalidation, an independent fallback observed before verification finishes, and a routed delivery job overlapping verification. A worker can wait for activation during its job. Overlap does not imply an HTTP request arrived inside the exclusive interval.

The profile matches the receiver path and occurrence ID for both deliveries per selection against 100 distinct accepted attempts. Only the ops delivery belongs to the provider choice. It checks all jobs completed and rejects additional requests. Started and queued timeouts use the conservative deadline anchor above. Refusal time starts before the alignment request and ends when an independent PostgreSQL observer sees the committed fallback. This upper bound includes dispatcher startup and polling. The profile also reports the time to observe all eight provider requests as `providers_ready_ms`. Before `79739c8`, observation began only after those requests arrived. Earlier refusal figures therefore include a variable delay and cannot establish how long commit alone took.

Three fresh databases at `d51e265` each ran a single 50-owner wave on agents, PostgreSQL 18.6 with six BEAM schedulers. Each trial emitted its measurements and then failed the unchanged time limits. All three verified contention, independent progress and 100 accepted deliveries, including exactly one ops and one support occurrence per owner. The first table shows nearest-rank p50 / p95 / maximum in milliseconds for eight started, 32 queued and ten refused choices. Held is the one deliberately contended queued choice, also included in the queued figures.

| Trial | Started | Queued | Refused | Held | Last receiver arrival after deadline |
| --- | ---: | ---: | ---: | ---: | ---: |
| 81 | 78.7 / 110.8 / 110.8 | 252.6 / 297.2 / 297.2 | 218.8 / 218.8 / 218.8 | 180.6 | 2,735.3 |
| 82 | 47.4 / 52.9 / 52.9 | 162.7 / 234.1 / 241.4 | 209.2 / 209.2 / 209.2 | 109.8 | 3,097.3 |
| 83 | 44.9 / 60.7 / 60.7 | 217.5 / 306.1 / 306.1 | 246.8 / 246.8 / 246.8 | 120.1 | 2,759.6 |

Exclusive spans the advisory lock response through the transaction return. Verification excludes the binding check and commit. Health and schema are Ecto query times within verification. Pool checkout covers all instrumented controller queries from alignment through delivery settlement. Times are milliseconds.

| Trial | Exclusive | Verification | Health | Schemas | Checkout p95 / max | Overlapping delivery jobs | Arrivals during verification |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 81 | 221.6 | 219.8 | 81.4 | 39.2 | 1.13 / 90.9 | 2 | 1 |
| 82 | 247.4 | 245.8 | 105.7 | 53.3 | 1.87 / 55.8 | 2 | 0 |
| 83 | 251.0 | 247.1 | 102.9 | 49.4 | 1.50 / 79.1 | 2 | 1 |

All exclusive intervals exceeded 200 ms. Queued expiry exceeded the 250 ms p95 budget in trials 81 and 83. The held owner was below that limit each time. This does not isolate whether the queue tail came from database checkout, scheduling or other work. The separate schema read took 39–53 ms, making it a candidate for reducing verification time. Measure it alongside the health read before changing the generation or review rules.

Development pilots included incomplete contention checks, an empty owner lookup and missed overlap. A pilot using the separate observer measured 333.0 ms queued p95. Subsequent instrumented pilots also exceeded the exclusive budget. The tables retain all three clean-revision trials separately. This diagnostic does not cover a full policy write, sustained production traffic, Routine windows, the independent staging-backlog test or the larger qualification sample counts. Keep live version 2 disabled.

One standalone installed saturation control on a fourth database passed with started and queued p95 of 42.2 and 106.7 ms. The standalone pending inventory passed its timing and overflow checks. These controls have different workloads and do not establish which component caused the combined misses.

### Combined schema and urgency review read

At `c657226`, a choice review retrieves context schemas with the existing bounded health inventory read. Both preferences and schemas use the same decompressed configuration for each joined generation. Each declaration still needs its own admission marker. An output admitted after the assignment's last authorization has no current schema. When the authorized and desired generations agree, both schemas come from the desired row. Loss scopes retain a nil schema field. The version 1 read, individual and shared evidence paths still request urgency alone.

The mixed diagnostic now expects one inventory statement and reports `inventory_ms` in place of separate `health_ms` and `schemas_ms` fields. The fixture stresses pending configurations without declared context. It measures the cost of checking for schemas. It omits the output scan, transfer, decoding and digest cost of admitted schemas. Regression tests also exercise nonempty schemas, output key selection, independent admission, generation changes and preview versus exclusive scope equality.

Trials 91–93 repeated the preceding one-controller procedure. The table shows milliseconds for a single wave per fresh database. Started, queued and refused columns give p95 / maximum.

| Trial | Exclusive | Verification | Inventory | Started | Queued | Refused | Held owner | Checkout p95 | Drain |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 91 | 186.8 | 185.3 | 102.3 | 54.0 / 54.0 | 202.8 / 209.3 | 218.4 / 218.4 | 105.4 | 1.56 | 2,605.4 |
| 92 | 177.2 | 175.5 | 84.0 | 53.3 / 53.3 | 234.0 / 234.0 | 216.2 / 216.2 | 188.0 | 1.12 | 2,597.1 |
| 93 | 202.9 | 200.9 | 120.6 | 75.7 / 75.7 | 289.0 / 289.0 | 220.6 / 220.6 | 209.3 | 1.14 | 2,783.2 |

Each trial had two overlapping delivery jobs and zero arrivals during verification. All 300 accepted deliveries reconciled without duplicates. Trials 91 and 92 passed. Trial 93 exceeded the 200 ms exclusive and 250 ms queued p95 limits. Across the two independent sets of three trials, median exclusive time fell from 247.4 to 186.8 ms and median inventory query time fell from 152.2 ms (health plus schemas) to 102.3 ms. These small samples leave the queue tail unresolved. Live version 2 remains disabled.

Two earlier pilots also missed both limits. Returning an anonymous record took 171.6 ms for inventory, 264.1 ms exclusive and 267.6 ms queued p95. The retained JSONB array representation took 108.3, 208.1 and 263.0 ms respectively in its pilot.

### Queued expiry and admitted context

At `dcbff52`, run the same installed mixed profile on fresh databases in order 120, 121, 123, 122, 124, 125, 126, 128, 129, 131. Add `MONDEK_DISPATCH_CONTEXT=$((i % 2))` to the environment of each Mix invocation in the preceding loop. Odd trials include two fields (space and inodes) with three values and two transition pairs each. The desired generation changes the maximum age of space from 300 to 120 seconds. Both declarations pass the context inventory validator. Before timing, both arms read the compiled project's delegation boundary and verify all 4,946 pending schema pairs and the absence of other populated schemas. Earlier pilots using a boolean placeholder bypassed admission and are excluded. One early trace also required every winner to be a deadline worker, losing a control measurement.

The trace joins each queued selection to the transaction that updated it. For deadline workers, pickup runs from the conservative deadline to the scan response that returned the ID. It includes prior batches, polling, connection checkout and the scan query. Begin runs from pickup to the BEGIN response, including the worker's checkout. Transaction runs from there through the COMMIT response. Observer is the remaining time until the independent read, which can be slightly negative if visibility precedes the commit callback. Other writers contribute to overall expiry latency but have no attributed pickup. Missing or duplicate transaction records invalidate the trace.

All times are milliseconds. Query and decode are Ecto's inventory statement timings. The remainder of verification includes scope construction and digest work. The queue breakdown uses one real selection at the nearest-rank p95 per trial, with one representative in case of ties. Pool total sums checkout time once per distinct scan returning queued deadline winners across the whole wave. It overlaps pickup and can include later scans. The raw `scan_checkout_ms` distribution weights scans by their number of queued winners.

Each schema is 224 bytes in compact JSON. PostgreSQL reported 628 and 636 bytes per stored configuration definition in control 120 and 813 and 824 bytes in populated trial 121, by generation. This exercises a small declaration without sampling the full range of schema sizes.

Trials 120, 122, 125 and 129 did not establish the required overlap. In 120 the wait interval failed its timing check, 122 and 129 lacked a confirmed blocked owner, and 125 missed the deadline inside verification. Additional fresh trials used the same assertions. Only waves satisfying the overlap and reconciliation checks appear below. This selection can favor longer verifications.

| Trial | Context | Exclusive | Query | Decode | Other verification | Started p95 | Queued p95 | Refused p95 |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 121 | Yes | 349.1 | 246.2 | 0.4 | 100.2 | 56.7 | 198.8 | 223.4 |
| 123 | Yes | 342.9 | 200.8 | 0.5 | 112.8 | 110.6 | 399.5 | 224.9 |
| 124 | No | 346.8 | 268.2 | 0.4 | 76.0 | 47.8 | 236.6 | 225.1 |
| 126 | No | 175.6 | 93.3 | 0.4 | 80.3 | 94.5 | 245.2 | 305.4 |
| 128 | No | 233.1 | 136.2 | 0.4 | 94.1 | 90.3 | 302.9 | 319.3 |
| 131 | Yes | 285.9 | 184.7 | 0.5 | 98.4 | 87.0 | 333.1 | 214.6 |

| Trial | Pickup | Begin | Transaction | Observer | Scans | Pool total | Other winners |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 121 | 180.3 | 11.0 | 6.3 | 1.3 | 8 | 99.7 | 0 |
| 123 | 381.9 | 1.1 | 14.5 | 2.0 | 12 | 242.9 | 1 |
| 124 | 210.4 | 21.2 | 4.9 | 0.1 | 8 | 139.2 | 0 |
| 126 | 228.3 | 1.1 | 15.0 | 0.9 | 12 | 130.4 | 1 |
| 128 | 288.7 | 0.5 | 11.2 | 2.6 | 11 | 184.1 | 1 |
| 131 | 316.0 | 1.3 | 15.1 | 0.7 | 10 | 218.8 | 0 |

All six measured waves reconciled 100 distinct accepted deliveries each. None passed all timing limits. Exclusive time exceeded 200 ms in five trials, including all three populated trials. Median exclusive times were 233.1 ms without schemas and 342.9 ms with schemas. Inventory query medians were 136.2 and 200.8 ms respectively. The ranges overlap and the sample is small. This comparison cannot isolate the cost of the schema change. Refusals exceeded 250 ms in controls 126 and 128, before exclusive verification started.

Queued p95 exceeded 250 ms in 123, 128 and 131. For each representative selection, 95–96% of the observed delay had elapsed by pickup. The eight-slot deadline lane shares the 12-connection pool with verification, staging and delivery. The scans that returned queued winners spent a cumulative 184–243 ms waiting for checkout in those waves. A small overall checkout p95 can hide these waits. Polling, earlier transactions and slot availability also affect pickup. A controlled comparison varying pool contention while retaining the same overlap checks would help separate these costs. Keep live version 2 disabled.

### Phase 4f requalification with prepared generation checks

The candidate keeps the signed version 2 approval over the full declarations, including schemas. On internal install the controller recomputes that approval. Its fresh in-memory plan takes assignment, admission, authorized and desired generations and both joined configuration row identities from the same statement as the declarations. Under exclusive activation it rereads the same bounded selectors and generation joins, using configuration IDs and PostgreSQL tuple versions (`xmin`, `ctid`) instead of decoding definitions again. Replacement or movement can conservatively require another review. Physical versions never appear in operator approvals or durable identity. Both digests share the same delivery and batching settings at preparation. Verification samples them again and retains scope, restriction, policy, activation, provider, publication, capacity, endpoint and batching checks. Public version 2 remains disabled.

With the previous full reread, two populated 12-connection pilots had 405.4 and 485.0 ms queued p95. Deadline scans waited a cumulative 198.1 and 300.8 ms for checkout. One 24-connection pilot had 154.6 ms queued p95 and 0.84 ms cumulative scan wait, but missed refusal and exclusive budgets at 291.7 and 384.1 ms. Another missed forced overlap. This small experiment supports contention as a contributor. The following trials keep the 12-connection default.

Deadline discovery reads up to 40 already due IDs. Eight workers consume the page, checking each decision again in its own transaction. A restart discards hints and reads unresolved work from PostgreSQL. Transport failure for an expired initial request can take the same expiry path after matching the request. Early failures and reassessments retain full qualification. The profile now reports page discovery, so the interval from discovery to BEGIN includes local waiting for a worker as well as checkout. Do not compare it directly with the old pickup measurements.

All three initial compact verification pilots missed the forced wait inside verification. The diagnostic now requests exclusive verification 20 ms before expiry instead of 50 ms, keeping the deadline, lock duration, independent progress, overlap, delivery and timing assertions unchanged. Two subsequent pilots finished verification before the owner wait at 136.6 and 143.8 ms exclusive. One control passed at 144.0 ms exclusive and 163.3 ms queued p95. These runs precede the transport failure change.

The admission path loads reduction code before opening the listener. It reuses the locked runner and the first locked assignment per ID, rereading later reports for that assignment in upload order. Loss reduction skips the empty snapshot read and skips coverage restoration only when the sweep lock excludes a first coverage gap. Staging reads policy flags with the job version. Routine membership, occurrence marking and the wake notification share one statement in the existing transaction.

#### Capacity recheck at `d90c3a5`

The direct measurements used the existing workloads with PostgreSQL 18.6, six BEAM schedulers and the same isolated server. The three companion modes ran concurrent dispatcher traffic against separate databases on that server. All times are milliseconds, with triples showing nearest-rank p50 / p95 / maximum. The original thresholds apply to each trial independently.

All four inventory workloads passed. Offline planning, preparation and resolution at 500 contributors took 5.620 / 6.400 / 6.674, 1.004 / 1.135 / 1.797 and 0.011 / 0.016 / 0.033 ms, respectively. Requests remained 816 bytes.

| Provider | Apply | Exclusive | Health scan | Capture 500 |
| --- | ---: | ---: | ---: | ---: |
| Absent | 265.4 / 285.7 / 285.7 | 131.4 / 132.9 / 132.9 | 114.1 / 120.5 / 120.5 | 47.1 / 48.9 / 48.9 |
| Enabled | 320.3 / 383.8 / 383.8 | 156.4 / 165.0 / 165.0 | 129.5 / 153.4 / 153.4 | 61.1 / 94.7 / 94.7 |
| Stalled | 323.9 / 359.4 / 359.4 | 165.9 / 169.2 / 169.2 | 135.7 / 162.3 / 162.3 | 57.7 / 60.3 / 60.3 |
| Saturated | 300.5 / 346.1 / 346.1 | 148.3 / 173.7 / 173.7 | 127.5 / 172.9 / 172.9 | 58.7 / 67.0 / 67.0 |

The enabled serialized scan missed its 200 ms p95 at 202.4 ms. All refresh admission and assignment timing checks passed. The mass columns report per-wave admission including first reports. No reports failed. The first direct wave also missed the nine reports per second minimum with 15 in 2.118 seconds. Its 781.2 ms report coincided with a 915.3 ms scanner transaction. A 1.080 s checkpoint sync finished during the test process. This does not isolate a cause.

| Provider | After scan | During scan | Ten incidents | Mass 1 | Mass 2 | Mass 3 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Absent | 54.6 / 77.8 / 82.3 | 128.8 / 149.4 / 150.7 | 149.0 / 155.1 / 155.1 | 11.1 / 781.2 / 781.2 | 10.4 / 33.0 / 33.0 | 9.6 / 33.6 / 33.6 |
| Enabled | 75.4 / 96.9 / 99.3 | 175.1 / 230.9 / 238.7 | 182.1 / 208.7 / 208.7 | 12.1 / 80.3 / 80.3 | 10.3 / 40.4 / 40.4 | 10.5 / 78.6 / 78.6 |
| Stalled | 61.0 / 78.0 / 86.2 | 137.8 / 187.0 / 200.2 | 177.6 / 213.0 / 213.0 | 12.3 / 62.4 / 62.4 | 11.9 / 37.7 / 37.7 | 11.0 / 28.4 / 28.4 |
| Saturated | 60.2 / 80.8 / 97.7 | 143.2 / 185.9 / 229.8 | 186.3 / 216.9 / 216.9 | 11.4 / 52.8 / 52.8 | 10.5 / 42.6 / 42.6 | 11.3 / 26.0 / 26.0 |

All 60 direct Immediate probes arrived within 250 ms. Each Routine run formed 100 groups of ten with no missed joins, direct releases, report errors or database timeouts. The enabled and saturated companions missed the 25 s join limit. Attempt starts at the staging job insert, receiver at eligibility. Ingestion shows background p95.

| Provider | Queue | Stage | Attempt | Receiver | Last join | Drain | Ingestion |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Absent | 39.4 / 45.1 / 45.1 | 24.9 / 54.8 / 54.8 | 89.2 / 111.2 / 111.2 | 78.3 / 202.2 / 202.2 | 21691 | 34474 | 24.2 |
| Absent | 42.1 / 92.2 / 92.2 | 30.4 / 66.2 / 66.2 | 98.4 / 194.2 / 194.2 | 83.0 / 210.0 / 210.0 | 21898 | 34613 | 26.3 |
| Absent | 38.7 / 79.5 / 79.5 | 26.5 / 74.7 / 74.7 | 86.4 / 180.8 / 180.8 | 78.9 / 209.8 / 209.8 | 20918 | 34740 | 22.7 |
| Enabled | 54.6 / 156.2 / 156.2 | 39.6 / 154.7 / 154.7 | 118.6 / 345.5 / 345.5 | 97.6 / 228.1 / 228.1 | 26174 | 36279 | 35.5 |
| Stalled | 47.9 / 78.8 / 78.8 | 33.5 / 90.7 / 90.7 | 112.9 / 180.0 / 180.0 | 93.9 / 238.6 / 238.6 | 24950 | 35380 | 35.2 |
| Saturated | 46.6 / 70.3 / 70.3 | 37.8 / 80.3 / 80.3 | 119.0 / 163.6 / 163.6 | 103.6 / 242.4 / 242.4 | 25311 | 35380 | 42.8 |

Three installed runs passed 119, 119 and 118 of 119 tests respectively. The standard summary correctly rejected the third trial. The table below describes the emitted measurements, including that failure. In its third saturated wave, queued p95 reached 417.5 ms and ten refusals were observed at 685.0 ms. The latter is a conservative upper bound including provider startup. Peak checkout was 139.3 ms. PostgreSQL finished a checkpoint with 80,400 files synced in 10.745 s during the trial. A separate stalled companion wave also missed with 638.4 ms maximum. The restore suite passed all four cases.

| Path | Count per trial | Trial 1 | Trial 2 | Trial 3 |
| --- | ---: | ---: | ---: | ---: |
| Accepted | 104 | 50.3 / 66.0 / 71.5 | 42.0 / 55.7 / 64.1 | 43.1 / 57.1 / 62.6 |
| Page | 91 | 50.0 / 65.8 / 68.9 | 41.8 / 54.2 / 55.7 | 42.6 / 55.8 / 61.5 |
| Silence | 13 | 56.3 / 71.5 / 71.5 | 53.6 / 64.1 / 64.1 | 52.5 / 62.6 / 62.6 |
| Invalid | 104 | 34.4 / 44.3 / 49.1 | 33.6 / 44.3 / 46.3 | 34.2 / 47.8 / 80.6 |
| Abstain | 104 | 34.2 / 48.4 / 67.1 | 34.4 / 43.9 / 48.4 | 34.7 / 44.8 / 49.5 |
| Outage | 104 | 35.9 / 154.5 / 176.6 | 33.2 / 41.5 / 47.7 | 33.5 / 45.2 / 53.5 |
| Connection | 104 | 124.9 / 143.2 / 147.8 | 123.9 / 150.0 / 160.3 | 122.8 / 137.6 / 149.9 |
| Withdrawal | 104 | 45.3 / 59.0 / 68.5 | 49.6 / 89.4 / 100.3 | 47.5 / 85.9 / 96.1 |
| Stalled started | 104 | 28.9 / 59.5 / 65.7 | 30.7 / 76.5 / 76.5 | 30.2 / 61.4 / 71.9 |
| Stalled queued | 416 | 68.5 / 101.8 / 106.3 | 66.3 / 121.7 / 150.8 | 71.0 / 113.1 / 122.1 |
| Refusals | 130 | 146.7 / 154.4 / 154.4 | 148.7 / 170.5 / 170.5 | 149.8 / 685.0 / 685.0 |
| Saturated started | 104 | 40.0 / 62.0 / 68.9 | 34.6 / 57.3 / 62.2 | 46.4 / 60.4 / 68.1 |
| Saturated queued | 416 | 71.5 / 109.4 / 115.8 | 68.5 / 101.5 / 107.3 | 76.7 / 154.3 / 468.3 |
| Restart started | 104 | 115.7 / 177.3 / 177.3 | 118.6 / 145.7 / 145.7 | 117.1 / 332.1 / 332.1 |
| Overdue started | 104 | 1003.2 / 1093.5 / 1093.6 | 1014.9 / 1146.5 / 1146.5 | 1032.0 / 1315.8 / 1315.8 |
| Restart queued | 416 | 183.9 / 245.4 / 276.8 | 189.4 / 220.7 / 235.2 | 188.2 / 400.7 / 432.6 |
| Overdue queued | 416 | 1079.2 / 1164.6 / 1193.0 | 1085.2 / 1194.6 / 1236.0 | 1095.7 / 1384.4 / 1416.3 |
| Attempt | 10 | 72.0 / 161.7 / 161.7 | 93.9 / 130.2 / 130.2 | 101.3 / 137.9 / 137.9 |
| Receiver | 10 | 89.8 / 238.9 / 238.9 | 105.7 / 151.3 / 151.3 | 119.4 / 188.8 / 188.8 |

All 39 process restarts completed. Restart measures from scheduler initialization, overdue measures from the original deadline. Neither path repeated a provider call. The same-controller diagnostic below remains separate. It includes a held owner, concurrent delivery, 5,000 scopes, 50 choice requests and a policy verification. Odd trial numbers use populated schemas. Runs 161 and 169 lacked confirmed owner contention. Runs 162 and 165 began verification after expiry, with exclusive intervals of 204.9 and 174.1 ms. The five valid waves passed and reconciled 500 distinct accepted deliveries. None of the four invalid attempts counts toward qualification.

| Trial | Exclusive | Inventory | Started | Queued | Refused | Scan checkout total |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 160 | 165.1 | 62.6 | 45.8 / 58.6 / 58.6 | 103.7 / 124.5 / 124.5 | 218.6 / 218.6 / 218.6 | 0.07 |
| 163 | 174.0 | 73.5 | 43.0 / 58.6 / 58.6 | 92.3 / 116.5 / 116.5 | 243.5 / 243.5 / 243.5 | 19.15 |
| 164 | 169.9 | 68.9 | 29.9 / 56.2 / 56.2 | 93.2 / 115.2 / 115.2 | 247.7 / 247.7 / 247.7 | 3.09 |
| 166 | 169.5 | 60.3 | 40.9 / 56.6 / 56.6 | 102.0 / 121.5 / 124.5 | 209.8 / 209.8 / 209.8 | 3.99 |
| 167 | 158.9 | 62.4 | 33.9 / 51.8 / 51.8 | 95.4 / 120.2 / 120.2 | 217.4 / 217.4 / 217.4 | 0.07 |

#### Supplemental admission series

Each row aggregates 15 fresh waves including the first report. Slow lists wave, report position, elapsed milliseconds and overlapping page numbers. The supplemental rule keeps its separate per-wave rate, checkout, error and drain limits.

| Scanner | Series | Reports | Admission p50 / p95 / max | Worst checkout p95 | Lowest reports/s | Longest wave | Slow |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| qualify | 1 | 174 | 9.7 / 37.6 / 55.6 | 1.3 | 9.9 | 1210 | 1/1 51.5 (1), 2/9 55.6 (7) |
| qualify | 2 | 169 | 9.5 / 27.6 / 92.2 | 1.14 | 9.91 | 1260 | 2/12 50.2 (10), 2/13 92.2 (10) |
| qualify | 3 | 171 | 9.8 / 30.9 / 76.1 | 0.96 | 9.94 | 1293 | 11/10 76.1 (8,9), 11/13 69.3 (10) |
| control | 1 | 120 | 15.7 / 22.1 / 37.1 | 0.63 | 10.64 | 752 | None |
| control | 2 | 120 | 15.5 / 19.5 / 34.8 | 0.25 | 10.65 | 751 | None |
| control | 3 | 120 | 15.2 / 19.5 / 36.9 | 0.31 | 10.65 | 751 | None |

#### Fresh-server qualification at `243b5a1`

The final candidate also reuses maintenance selectors and skips loss reduction for healthy runners only under the sweep and runner locks. It requires fresh contact, fresh active streams on the assignment and no coverage, runner gap or open runner episode to reconcile. The dispatcher diagnostic records how many unavailable responses took the ordinary locked, expired or stale path. An early failure must still trigger immediate qualification. It can occupy a pool connection waiting for activation, even though it holds no owner lock during that wait.

To separate accumulated database churn from repeatable costs, the direct profiles, mixed series, each installed trial and the companion suite started on fresh disposable PostgreSQL volumes. All used the same host, six BEAM schedulers per VM, 12 controller connections and normal database durability. These are local test builds. Companion processes share the host and database server with the direct workload but use separate databases and pools. Mixed trials exercise one controller pool. Times below are milliseconds, with triples showing nearest-rank p50 / p95 / maximum.

All direct profiles passed. At 500 contributors the offline planner took 5.605 / 6.365 / 6.806 ms, preparation 1.061 / 1.154 / 1.214 ms and resolution 0.011 / 0.014 / 0.041 ms. The payload stayed at 816 bytes.

| Provider | Apply | Exclusive | Health scan | Capture 500 |
| --- | ---: | ---: | ---: | ---: |
| Absent | 268.4 / 285.9 / 285.9 | 127.9 / 140.4 / 140.4 | 111.9 / 124.0 / 124.0 | 45.7 / 53.0 / 53.0 |
| Enabled | 341.8 / 399.3 / 399.3 | 165.6 / 186.3 / 186.3 | 138.6 / 161.3 / 161.3 | 47.0 / 54.2 / 54.2 |
| Stalled | 307.1 / 363.3 / 363.3 | 141.8 / 166.7 / 166.7 | 124.7 / 145.1 / 145.1 | 50.5 / 67.8 / 67.8 |
| Saturated | 322.5 / 422.8 / 422.8 | 153.9 / 245.9 / 245.9 | 123.2 / 162.6 / 162.6 | 55.4 / 95.1 / 95.1 |

The last two saturated publications held exclusive activation for 201.5 and 245.9 ms against the 200 ms ceiling. The latter spent 106.5 ms on inventory, 12.6 ms on other queries, 1.4 ms decoding, 0.6 ms committing and 124.7 ms elsewhere inside the interval. That remainder includes application work and scheduling. A slow commit alone cannot explain this miss.

| Provider | After scan | During scan | Ten incidents | Mass 1 | Mass 2 | Mass 3 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Absent | 54.3 / 76.8 / 78.5 | 127.1 / 145.1 / 150.0 | 144.1 / 157.7 / 157.7 | 10.7 / 47.3 / 47.3 | 9.5 / 29.9 / 29.9 | 7.3 / 14.8 / 14.8 |
| Enabled | 68.9 / 125.0 / 127.1 | 160.4 / 198.7 / 241.6 | 196.1 / 274.2 / 274.2 | 7.9 / 53.2 / 53.2 | 10.4 / 30.0 / 30.0 | 11.3 / 35.8 / 35.8 |
| Stalled | 60.2 / 90.3 / 94.9 | 143.0 / 168.5 / 183.1 | 187.2 / 225.3 / 225.3 | 10.4 / 56.0 / 56.0 | 8.3 / 73.6 / 73.6 | 8.8 / 26.0 / 26.0 |
| Saturated | 62.8 / 126.1 / 179.0 | 139.5 / 170.8 / 191.0 | 169.2 / 240.9 / 240.9 | 9.9 / 56.9 / 56.9 | 10.9 / 37.4 / 37.4 | 9.7 / 31.6 / 31.6 |

All ordinary refresh workloads passed. During mass expiry four of nine companion waves exceeded 50 ms admission p95. Each miss was the first report of its wave and coincided with the first scanner page. With 11–14 reports per wave the nearest-rank p95 is the maximum. All waves met the rate, checkout, drain and error limits.

Each Routine trial delivered 100 summaries of ten with no missed joins, direct releases, database timeouts or Immediate retries. All 60 Immediate probes arrived. The first page in the enabled and saturated runs arrived after 265.196 and 278.577 ms respectively. All 54 subsequent probes reached the receiver within 129.1 ms. Attempt starts at the staging job insert, receiver at eligibility. Ingestion shows background p95.

| Provider | Queue | Stage | Attempt | Receiver | Last join | Drain | Ingestion |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Absent | 37.0 / 42.8 / 42.8 | 26.8 / 54.1 / 54.1 | 90.3 / 135.6 / 135.6 | 82.9 / 197.0 / 197.0 | 21663 | 34424 | 37.0 |
| Absent | 35.4 / 56.3 / 56.3 | 27.0 / 62.8 / 62.8 | 91.1 / 147.6 / 147.6 | 79.7 / 211.3 / 211.3 | 19976 | 35176 | 17.9 |
| Absent | 37.8 / 82.2 / 82.2 | 24.6 / 67.8 / 67.8 | 87.3 / 178.6 / 178.6 | 76.6 / 230.7 / 230.7 | 19036 | 34906 | 17.8 |
| Enabled | 46.5 / 57.2 / 57.2 | 31.4 / 81.2 / 81.2 | 110.4 / 177.0 / 177.0 | 93.4 / 265.2 / 265.2 | 23449 | 35889 | 25.3 |
| Stalled | 45.4 / 69.0 / 69.0 | 27.6 / 59.8 / 59.8 | 100.5 / 162.2 / 162.2 | 83.4 / 236.1 / 236.1 | 22467 | 34651 | 25.6 |
| Saturated | 40.5 / 70.8 / 70.8 | 32.2 / 99.1 / 99.1 | 102.8 / 184.5 / 184.5 | 90.2 / 278.6 / 278.6 | 21937 | 35047 | 22.5 |

All three installed trials passed 119 tests each and the aggregate checks. Each trial included 13 process kills, with eight started and 32 queued choices per kill. Across 1,560 overdue choices there were no repeat provider calls. Restart measures from scheduler initialization, deadline from the original deadline including downtime. The separate restore suite passed all four cases. Across the installed stalled and saturated waves the worst individual wave p95 / maximum was 4.2 / 43.9 ms for checkout, 9.7 / 44.3 ms for lock queries and 2.5 / 8.1 ms for scans.

| Path | Count per trial | Trial 1 | Trial 2 | Trial 3 |
| --- | ---: | ---: | ---: | ---: |
| Abstain | 104 | 33.3 / 42.0 / 48.7 | 32.0 / 42.6 / 52.0 | 31.9 / 39.3 / 45.3 |
| Accepted | 104 | 45.0 / 59.9 / 71.4 | 45.6 / 58.7 / 63.8 | 40.9 / 58.7 / 67.5 |
| Attempt | 10 | 75.0 / 147.4 / 147.4 | 82.8 / 142.4 / 142.4 | 81.9 / 131.4 / 131.4 |
| Connection | 104 | 112.6 / 125.7 / 137.0 | 115.5 / 137.6 / 147.3 | 114.5 / 128.6 / 144.8 |
| Deadline queued | 416 | 1082.2 / 1132.4 / 1150.5 | 1087.0 / 1159.0 / 1177.5 | 1094.3 / 1150.9 / 1177.4 |
| Deadline started | 104 | 1023.9 / 1054.9 / 1084.6 | 1022.5 / 1085.8 / 1095.9 | 1022.9 / 1075.6 / 1085.3 |
| Downtime | 13 | 2528.4 / 2588.7 / 2588.7 | 2549.5 / 2598.8 / 2598.8 | 2530.9 / 2600.9 / 2600.9 |
| Invalid | 104 | 32.4 / 43.9 / 48.7 | 32.6 / 43.3 / 48.4 | 31.7 / 41.0 / 47.7 |
| Outage | 104 | 33.0 / 43.3 / 48.1 | 31.9 / 40.2 / 44.9 | 33.5 / 45.3 / 65.3 |
| Overdue | 13 | 904.5 / 935.5 / 935.5 | 906.1 / 950.6 / 950.6 | 909.6 / 958.4 / 958.4 |
| Page | 91 | 44.9 / 59.9 / 68.4 | 44.7 / 56.6 / 58.7 | 38.8 / 56.5 / 65.8 |
| Receiver | 10 | 88.7 / 170.8 / 170.8 | 95.9 / 174.5 / 174.5 | 95.0 / 153.3 / 153.3 |
| Refused | 130 | 137.9 / 162.0 / 162.0 | 138.6 / 155.1 / 155.1 | 139.1 / 157.2 / 157.2 |
| Restart queued | 416 | 183.1 / 212.2 / 217.2 | 184.6 / 237.1 / 284.1 | 183.7 / 213.3 / 221.2 |
| Restart started | 104 | 116.9 / 136.6 / 149.1 | 115.5 / 144.2 / 159.4 | 117.2 / 134.2 / 144.5 |
| Saturated queued | 416 | 68.1 / 97.5 / 110.4 | 68.8 / 104.4 / 110.4 | 67.5 / 108.6 / 134.2 |
| Saturated started | 104 | 41.3 / 57.8 / 64.0 | 37.7 / 62.3 / 72.7 | 37.2 / 58.4 / 62.5 |
| Silence | 13 | 54.1 / 71.4 / 71.4 | 52.4 / 63.8 / 63.8 | 52.9 / 67.5 / 67.5 |
| Stalled queued | 416 | 67.3 / 112.0 / 140.1 | 64.7 / 99.5 / 111.2 | 65.4 / 105.1 / 112.1 |
| Stalled started | 104 | 32.7 / 60.2 / 77.4 | 29.2 / 60.1 / 67.1 | 29.2 / 60.3 / 63.3 |
| Withdrawal | 104 | 42.3 / 50.8 / 56.1 | 41.1 / 60.8 / 67.8 | 42.0 / 56.4 / 56.4 |

The companion table includes entire batches, including setup and shutdown waves. Enabled traffic produced 630 page decisions and 90 deliberate silences. Stalled and saturated traffic each had 240 started and 960 queued expiries. All 150 companion tests completed successfully, but the 300 capacity refusals missed the 250 ms p95 budget. Worst batch refusal p95 was 314.2 ms. The driver now checks these timings separately after each mode. Replaying the earlier `d90c3a5` logs also exposed saturated refusal p95 of 355.5 ms and maximum of 690.0 ms in addition to the stalled queue miss. Neither companion series substitutes for the three independent installed trials.

| Companion | Waves | Page or started | Silence or queued | Refusal |
| --- | ---: | ---: | ---: | ---: |
| Enabled | 90 | 39.7 / 65.7 / 106.3 | 44.8 / 77.6 / 106.3 | – |
| Stalled | 30 | 31.2 / 55.6 / 83.5 | 69.0 / 101.8 / 117.6 | – |
| Saturated | 30 | 27.6 / 57.6 / 83.8 | 64.8 / 104.6 / 129.8 | 158.8 / 265.1 / 314.2 |

Six valid same-controller waves met all limits and reconciled 600 distinct accepted deliveries. Odd numbers include populated schemas. Attempts 163, 164 and 167 began verification 2.793, 8.462 and 3.665 ms after expiry and failed the overlap assertion. Replacements 166, 167 and 169 ran after the companion suite on its server. The last column counts unavailable transport callbacks by path, including stale callbacks. It does not identify which transaction settled a choice.

| Trial | Exclusive | Inventory | Started | Queued | Refused | Scan checkout total | Early / due / stale |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 160 | 167.1 | 74.3 | 35.4 / 53.5 / 53.5 | 92.7 / 113.1 / 113.1 | 197.0 / 197.0 / 197.0 | 3.03 | 3 / 5 / 0 |
| 161 | 176.8 | 83.6 | 37.6 / 44.4 / 44.4 | 90.6 / 114.2 / 114.2 | 210.0 / 210.0 / 210.0 | 5.95 | 1 / 7 / 0 |
| 162 | 183.6 | 90.9 | 35.9 / 50.2 / 50.2 | 93.5 / 113.9 / 113.9 | 213.2 / 213.2 / 213.2 | 0.04 | 2 / 5 / 1 |
| 165 | 155.3 | 70.0 | 39.7 / 54.6 / 54.6 | 94.0 / 114.8 / 114.8 | 232.0 / 232.0 / 232.0 | 0.02 | 1 / 6 / 1 |
| 166 | 169.7 | 86.6 | 32.5 / 47.3 / 47.3 | 89.9 / 110.9 / 114.9 | 201.4 / 201.4 / 201.4 | 9.03 | 0 / 8 / 0 |
| 169 | 178.9 | 98.6 | 36.5 / 48.3 / 48.3 | 95.2 / 115.9 / 115.9 | 216.6 / 216.6 / 216.6 | 7.45 | 0 / 8 / 0 |

A separate direct diagnostic counted modules loaded during the first report of each wave and each page. Only the first of three waves loaded new modules during admission. The first page also loads the loopback receiver's HTTP stack in the same VM. These observations cannot attribute the misses to module loading alone. Keep the cold samples and avoid warming the fake receiver.

**Phase 4f decision — hold live rollout.** Upgrade, restore, replay review and dispatcher recovery have evidence. Concurrent publication, unrelated admission, first-page arrival and capacity refusal still exceed the agreed limits on this host. Keep public version 2 disabled. Before reconsidering activation, separate scheduler delay from query and application time under concurrent load, instrument reservation-to-commit independently of provider startup, and repeat the unchanged gates on the intended deployment hardware. No approval or timing result here authorizes live disclosure or delivery.

## Single-decision qualification

Controller `a5e306d`, profiles through `361b43e`, agents host, six BEAM schedulers per VM, PostgreSQL 18.6, normal durability and a 12-connection controller pool. These results qualify this host only. The controller now supports reviewed public installation. Use the [installed dispatcher](#installed-dispatcher-qualification) and [same-controller](#one-controller-expiry-and-revalidation-diagnostic) commands above. Run the direct workloads in [dispatch_load.py](../tests/performance/dispatch_load.py) separately before the three companion modes. Each standalone dispatcher trial used a fresh PostgreSQL volume. Companion controllers shared the host and server with ordinary work, with separate databases and pools. All times below are milliseconds.

### Ordinary work alongside delegation

| Companion | Slowest apply | Slowest exclusive interval | Admission p95 during mass expiry, three waves | Slowest Immediate arrival |
| --- | ---: | ---: | --- | ---: |
| None | 288.1 | 144.2 | 35.7 / 29.0 / 16.4 | 208.1 |
| Responsive | 342.8 | 174.4 | 43.5 / 37.0 / 15.6 | 247.0 |
| Stalled | 351.3 | 183.0 | **54.8** / 39.0 / 27.7 | 225.9 |
| Saturated | 329.5 | 174.6 | 38.9 / 32.3 / 18.3 | **256.6** |

All four inventory workloads and all ordinary expiry checks passed. The first stalled mass-expiry report overlapped the first scanner page. At 13 reports the nearest-rank p95 was the maximum, above the 50 ms limit. Checkout p95 was 0.74 ms and no report failed. The first saturated Immediate probe exceeded 250 ms by 6.6 ms. All 40 probes arrived. Each Routine workload delivered 100 groups of ten with no missed joins or direct releases. The companion command failed on the two highlighted limits. Neither threshold was relaxed.

The companion dispatcher itself passed all batch and aggregate limits. Responsive traffic recorded 630 page decisions and 90 deliberate silences. Stalled and saturated modes each reconciled 240 started and 960 queued expiries. For 300 excess actions under saturation, refusal p95 was 166.5, maximum 267.5 and worst batch p95 194.4. The time to observe all eight provider requests across those 30 waves was 246.7 p95 and 322.0 maximum. The observer now records committed refusals concurrently with provider startup. Do not compare older refusal timings directly with this series.

### Restart and overlap

Each of three installed trials passed 119 tests and the independent summary checks. All four separate withdrawal and restore cases passed. The table shows p95 by trial, except for the maximum receiver column.

| Trial | Refused | Restart started | Restart queued | Slowest spaced receiver |
| --- | ---: | ---: | ---: | ---: |
| 1 | 125.2 | 142.6 | 222.6 | 172.4 |
| 2 | 127.5 | 135.8 | 210.9 | 164.0 |
| 3 | 129.2 | 128.3 | 209.2 | 131.6 |

Mixed trials 82, 83, 85, 86, 87 and 88 passed and reconciled 600 distinct accepted attempts. Odd trials included context. Worst per-trial p95 was 59.3 for started timeouts, 118.1 for queued timeouts and 206.7 for refusals. The longest exclusive interval was 186.4. Observing all eight provider requests took 206.7–218.7. Trial 84 began verification 0.36 ms after expiry and failed the overlap assertion. Trial 88 repeated that scenario on a fresh server. An earlier diagnostic using the old observer during upgrade work reported a 258.6 ms refusal and is excluded from this isolated series.

### Packaged checks

The [packaged upgrade and HTTPS trials](../tests/e2e/README.md#output-context-upgrade) used controller image `5af4e9e37705` built from `a5e306d` and published 0.0.21 image `2808a5d9a511`. The pending retry and two open Routine members survived offline restore. Four firing obligations settled in three accepted requests after upgrade. The separate runner journal and database restore returned the same duplicate receipt after a simulated lost response.

The local HTTPS fixture observed one request with the approved projection. The controller suppressed the urgent page, preserved withdrawal through restart without the private file and delivered one reviewed rescue to the original receiver. It rejected a replayed rescue and produced no duplicate after another restart. The four installed restore checks also passed, including the offline rewind of a withdrawal. The HTTPS trial used a disposable trust root. No external provider or production deployment participated.

### Investigating the two companion misses

Focused diagnostics at `a7e24e5` retained the first observation and the original limits. These runs used temporary instrumented copies of the profiles. The changes to wave counts, preloading and tracing are absent from the committed commands. Each preload comparison used four fresh Mix VMs on the same host. The workload and separate dispatcher VMs shared a fresh PostgreSQL 18.6 server. The scanner control used a second fresh server. The middle two runs loaded selected Mondek modules before the workload using `Code.ensure_all_loaded!/1`. The outer runs used ordinary startup. Each page run started with a cold receiver. These instrumented runs help locate costs. They do not replace qualification.

**Admission with a stalled provider.** The mass-expiry profile ran the `qualify` sampler for three waves per VM and collected slow-report diagnostics for position one as well. The middle runs loaded Maintenance, ContextEvidence.Transition and ContextExpiry early. The first reports of wave one took 43.9, 47.8, 34.3 and 44.4 ms in run order. The first report was slowest in all 12 waves. The slowest later report took 25.015 ms.

One wave missed 50 ms. It was wave two of the first VM, with 13 reports. Of the 51.5 ms, 19 Ecto query timings accounted for 40.2 ms, the longest 6.4 ms. Checkout took 0.43 ms. The sampler observed no heavyweight lock waits during that report. Short waits can escape sampling and Ecto timings include communication with PostgreSQL. The original 54.8 ms report had no query breakdown.

A separate control alternated the scanner on and off for six waves in each of four fresh VMs under stalled load, starting on, off, off and on respectively. Each wave seeded 5,000 rows. Scanner-off waves observed 1.25 seconds without expiry. With ordinary module loading, median first-report latency was 37.3 ms across 12 scanner-on waves and 27.2 ms across 12 controls. A later report was slower than the first in three scanner-on waves and five controls. Each group had one miss, both later in the wave. Report nine took 56.1 ms during scanner page seven and report two took 50.6 ms without scanning. The final query timing accounted for 46.0 and 41.2 ms respectively, with no sampled lock waits. The last call is consistent with the commit in `Monitoring.ingest/3`, which is followed by a PubSub broadcast. The trace recorded timing and order without statement names and cannot isolate storage latency.

**Immediate pages under saturation.** The `--windows matched continued on` profile ran with 1,000 Routine messages and ten Immediate probes. The profile recorded eligibility immediately after the probe upload returned. A monotonic timestamp marked entry to `:gen_tcp.send/2` for HTTP POSTs. The occurrence ID linked each send to the receiver sample after body decoding. Both intervals below use the same VM clock. The second includes the send itself, loopback transport, scheduling and receiver work. The middle runs loaded the 16 Mondek modules observed loading during a previous first page, including staging and delivery dependencies.

| Run | Eligibility to send (ms) | Send to sample (ms) | First arrival (ms) | Slowest later arrival (ms) |
| --- | ---: | ---: | ---: | ---: |
| 1 | 184.6 | 50.5 | 235.1 | 100.7 |
| 2 | 236.5 | 65.5 | **302.0** | 159.5 |
| 3 | 135.5 | 68.4 | 203.9 | 137.7 |
| 4 | 144.5 | 49.0 | 193.5 | 104.2 |

Preloading showed no consistent benefit in either comparison. All 40 probes arrived. The 36 later send-to-sample intervals were at most 2.9 ms. Run 2 spent 101 ms more before send than run 3 despite the same preload. Its staging job took 134.7 ms versus 73.4 ms in run 3. Job timings begin on a different clock boundary and cannot be added to arrival times. The four matched workloads met their other limits.

The separate saturated dispatcher failed one of 40 waves. Batch four, wave two had a queued expiry maximum of 637.949 ms against 500 and a batch p95 of 432.7 ms against 250. Aggregate queued p95 was 125.4 ms. The observer first saw queued completions in nine groups spanning 220.8–637.9 ms after the deadline. The median gap between successive groups was 52.3 ms, compared with 3.8–4.4 ms in the other nine waves of that batch. These gaps include polling delay. Checkout and `FOR UPDATE` query times peaked at 89.0 and 87.6 ms, but their p95s were 2.0 and 3.3 ms respectively. The longest scan took 4.6 ms. The two peaks alone do not explain the repeated delays. The dispatcher profile did not time commits separately. The stalled dispatcher passed all 20 waves in the preload comparison and all 30 in the scanner control.

Keep the qualification failures open and retain the cold receiver and end-to-end limits. The first page consistently took longer from send to receiver sample. Admission tended to be slower on the first report. Neither pattern establishes a hardware cause.

The earlier [PostgreSQL commit timing](#postgresql-commit-timing) experiment found write latencies up to 35 ms under quiet conditions and 68 ms with a forced checkpoint. The admission sampler counted only lock waits, so it could not detect WAL waits. Capture commit durations separately for admission, staging and expiry alongside other query timings. Correlate them with PostgreSQL I/O and WAL waits, checkpoint timing, host device latency and scheduling delays before changing delivery or locking.

### Commit and scheduling diagnostics on the agents host

At `883a9d2` three temporary instrumented runs used a fresh disposable PostgreSQL 18.6 volume each. Each ran three fresh mass-expiry VMs with three waves each under stalled load, then two fresh matched workloads under saturation. The dispatcher ran 20 stalled and 20 saturated waves per configuration. Each VM had six schedulers. All runs kept fsync, synchronous commits, cold samples and the original limits. The second disabled scheduler busy-waiting (`+sbwt none +sbwtdcpu none +sbwtdio none`). The third kept those flags and disabled [zero-filling new WAL files](https://www.postgresql.org/docs/18/runtime-config-wal.html#GUC-WAL-INIT-ZERO) on that disposable server only.

Temporary profile copies recorded Ecto commit query times by admission process, Oban worker and dispatcher deadline interval. The page trace retained the send boundary above. PostgreSQL tracked WAL I/O and logged slow statements. We matched slow commits to sampled waits by backend PID and wall time. The sampler requested a 3 ms interval, so short waits may be absent. A separate 5 ms guest sampler recorded CPU and I/O pressure, virtual disk counters and scheduling gaps. Guest pressure covers all processes. It cannot measure a specific process's time waiting to run or distinguish hypervisor delays from physical device latency.

| Configuration | Admission waves ≥50 ms | First page arrivals (ms) | Longest Routine joins (s) | Failed dispatcher waves, stalled / saturated |
| --- | ---: | --- | --- | --- |
| Default | 3/9 | 226.8, 230.3 | 24.6, 24.3 | 0 / 0 |
| Busy-waiting disabled | 5/9 | 241.4, 240.8 | 26.0, 25.7 | 0 / 0 |
| Also skip WAL zero-fill | 1/9 | 342.2, 232.0 | 30.0, 24.8 | 1 / 6 |

Two different delays crossed the admission limit under defaults. First reports of 58.35 and 53.465 ms (ending at 12:01:45.719 and 12:02:03.016 UTC on 2027-01-02) spent only 1.18 and 1.17 ms committing. Guest CPU pressure increased by about 26 and 21 ms in the surrounding sample intervals. A later report took 60.25 ms, including 53.64 ms committing. At 12:02:26.518 UTC on 2027-01-02 PostgreSQL logged a 53.36 ms COMMIT for backend 378. Sixteen samples caught that backend in `WalInitSync` during the commit. Client timings did not include backend PIDs. The close timing match strongly links that miss to syncing a new WAL segment. It does not explain the earlier first reports.

The two default first pages reached the receiver within the limit. The largest staging commit observed from 50 ms before eligibility through each arrival took 2.4 and 4.2 ms respectively. The 342.2 ms page in the third configuration spent 299.9 ms before send and 42.3 ms from send to receiver sample. A staging commit in that window took 42.5 ms. A commit without an identified Oban job took 83.7 ms and finished near eligibility. The trace cannot establish whether the page waited for either commit. The same run recorded 602 missed joins and 35 lock or statement timeouts. Its second matched workload passed.

The dispatcher also showed repeated slow commits in that configuration. From each deadline through the last observed queued expiry, 349 of 950 commit callbacks exceeded 10 ms across 20 saturated waves, versus zero of 935 under defaults. The counts cover all dispatcher VM commits during those intervals, including competing attempts. The worst saturated queued batch p95 was 255.0 ms despite an aggregate p95 of 248.6 ms. In the slowest wave, queued expiry peaked at 279.6 ms and 44 of 48 commits exceeded 10 ms. Samples included WAL sync, WAL write lock and transaction ID waits. The longest commit in the retained default logs took 185.5 ms during Routine traffic. On backend 1143, 23 consecutive samples showed an `object` lock wait spanning about 66 ms, followed by 39 samples in `WalSync` spanning about 115 ms. These spans measure time between samples. The sampler did not identify the locked object. It ended at 12:05:11.659 UTC between recorded checkpoints, outside the two first-page windows.

Neither experiment reliably met the limits. The sequential runs encountered different guest pressure and cannot establish the effect of either setting in isolation. Keep the defaults. Capture the lock identity and blocking backend during slow commits, correlate long WAL syncs with guest and host storage activity, and separately profile first-report CPU and query work. It does not justify relaxing durability, weakening admission checks or attributing historical misses to a particular device.

**Uninstrumented confirmation.** The committed [companion command](../tests/performance/dispatch_load.py) on a fresh default Compose server at the same revision exited with three failed workloads. All inventory, ordinary expiry and dispatcher checks passed. All 30 Immediate probes arrived and 3,000 Routine messages joined with no missed joins. The first page was slowest in each mode. The other 27 arrived within 111.805 ms. The confirmation had no commit trace, so the diagnostic waits cannot be assigned to these misses.

| Companion | Mass-expiry admission p95 by wave (ms) | First Immediate arrival (ms) |
| --- | --- | ---: |
| Responsive | **67.2** / 43.9 / 35.4 | 235.3 |
| Stalled | 37.3 / 35.0 / 30.6 | **275.0** |
| Saturated | 42.1 / 39.1 / 24.7 | **290.8** |

The responsive miss was the first report of 12. The 50 ms admission and 250 ms page arrival targets remain useful for tracking regressions. The operator accepted the observed latency misses for this change after reviewing the [controller traces](#controller-path-and-practical-impact). They do not block merge. The benchmark still reports failures against the original targets. Delivery, replay and recovery requirements remain unchanged.

### Controller path and practical impact

Temporary traces at `defd2ef` on the agents host used disposable PostgreSQL 18.6 servers and six schedulers per VM. These diagnostics compare two small synthetic runs without a companion with two saturated runs. Each used a fresh workload VM, ten Immediate probes one second apart and continued healthy ingestion. The small runs seeded ten Routine messages. One allowed four extra seconds for staging to drain before the first probe. Both correctly flagged the stress profile's `pending` requirement because later probes had no staging backlog. They are controls only.

| Routine jobs pending at first probe | Staging worker query time (ms) | Delivery worker query time before receiver sample (ms) | Send to receiver sample (ms) | First arrival (ms) | Later median / maximum (ms) |
| --- | ---: | ---: | ---: | ---: | ---: |
| 0 | 22.8 | 19.5 | 26.1 | 111.7 | 59.6 / 69.3 |
| 10 | 55.1 | 41.6 | 53.6 | 232.9 | 65.9 / 69.8 |
| 1,000 | 67.3 | 70.3 | 53.0 | 299.7 | 102.5 / 157.6 |
| 1,000 | 70.4 | 49.6 | 89.9 | 319.0 | 118.1 / 142.8 |

Arrival starts when the CRIT upload returns and ends when the loopback receiver decodes the webhook. It excludes detection, ingestion and external delivery. The query columns sum Ecto query times on the first staging job and the sole routed worker observed before arrival. Jobs can overlap and the figures exclude gaps between queries. The saturated runs also exceeded the 25 s join target at 26.1 and 27.4 s, with no missed joins or database timeouts. All 40 probes arrived. The four runs do not establish production percentiles.

Immediate staging uses its own queue. Direct delivery skips the Routine peer search. Each first page recorded 34 staging and 37 pre-arrival delivery query events including transaction control, even with no backlog. Staging checks the event, policy, current evidence and recipient restrictions before creating the message. Delivery rechecks authorization and records the attempt before external I/O. Both compete with Routine work for CPU and database capacity.

Two simplification candidates are the latest-version read in `RoutedNotificationWorker.direct/3` followed by the occurrence fetch in `NotificationQualification.message/3`, and the repeated successor check in `admit_routed/2` and `admission/1`. The two occurrence reads immediately after setting the local lock timeout took 4.7 and 2.4 ms combined in the saturated traces. Removing one would explain little of the 50–69 ms overrun. Preserve the locked reread and distinguish a replaced message from an ended one so a concurrent replacement keeps its delivery job.

Healthy admission without a scanner or companion took 37.8, 28.3 and 28.2 ms for the first reports of three fresh assignments. Later medians were 7.2–8.6 ms. With 5,000 simultaneous expirations and a stalled companion, one of six waves exceeded 50 ms. Its first report spent 40.0 of 51.5 ms in 19 database operations. The longest was a 9.2 ms result-stream read. The healthy path performed the same 19 operations in both configurations, including replay, current state and monitoring-gap checks. It did not enqueue a page.

**Commit contention across databases.** At 12:38:10.865–12:38:10.897 UTC on 2027-01-02, `pg_locks` and `pg_blocking_pids` showed dispatcher backend 701 holding the shared-object `AccessExclusiveLock` on database 0, class 1262 (`pg_database`), object 0, subobject 0 during `WalSync`. Routed database backends 786 and 785 waited for it. Their logged commits took 36.8 and 22.7 ms while the holder's took 41.8 ms. This matches [PostgreSQL 18's NOTIFY serialization lock](https://github.com/postgres/postgres/blob/REL_18_STABLE/src/backend/commands/async.c#L840-L868). Mondek uses database notifications to wake workers, including on evidence capture and Routine window membership. The lock is shared across databases on the same PostgreSQL instance. The samples cannot identify the exact emitting call.

That cross-database wait occurred about 11 seconds after the first saturated probe. The `pg_blocking_pids` sampler caught no object lock wait during either first page. A second `pg_locks` sampler started after the first page of run one. In run two it caught backend 1082 waiting for backend 1077 on the same lock 144.9 ms after the upload returned. Both used the routed database. The sample fell between the page's staging and delivery commits and coincided with two Routine staging commits. The worker trace lacked backend IDs, so it cannot establish which jobs were waiting. Short waits can escape sampling. Neither observation establishes the cause of either first-page miss.

**Practical impact.** Both small runs met the 250 ms target, though the first page with ten pending jobs had only 17 ms to spare. One run per configuration gives limited evidence about everyday latency. Under saturation only the first page in each run exceeded the target, by 50–69 ms. Later pages took at most 157.6 ms. For a human recipient the extra fraction of a second is unlikely to matter on its own. The greater risk during a burst is sustained contention delaying ordinary reports or preventing Routine messages from joining their groups.
