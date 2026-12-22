# Notification delivery capacity

## Decision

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
