# Notification delivery capacity

## Decision

Use independent Oban queues. Keep four slots for the single active destination, two for deliverable historical work, one for paused or unavailable deliveries and one dedicated to case reconciliation. The last two queues perform no receiver I/O. Separating them lets expired case acknowledgements end while blocked deliveries wait for rechecks. Both native and case batch sends use the receiver's capacity. Oban owns execution, retry and rescue. The scheduler signals the queues of the actual jobs it releases.

File mode starts a bounded producer for each listed inactive entry, even with no waiting jobs, because a later closure may be owed. Slots are assigned by sorted inactive IDs at each startup. Handover reassigns jobs by frozen identity before the new controller admits delivery. For future fan-out, use two slots per active destination when several are active. Retain four for a sole active destination and allow two per draining endpoint with outstanding work. Requalify those limits with real multi-destination transactions before enabling them. A saturated destination can still delay itself. Limits apply per controller.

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

## Targets for the next qualification

With a running scheduler and free capacity at the healthy destination, aim for a first call within 250 ms of eligibility under the timed workload and within two seconds of enqueue for the cold backlog. Exclude held, retry-delayed and abandoned jobs from these targets. For the synchronized release workload require zero ingestion errors, per-run p95 ingestion below 50 ms and p95 checkout wait below 5 ms. Accept up to twice the four-slot drain time for a slow endpoint allocated two slots. One reporter and a database round trip after each simulated delivery did not saturate the pool. Treat the 34-slot limit as provisional. Repeat with concurrent reporters, actual fan-out and case locks. Check for measurable checkout contention against an idle baseline and increase offered load if necessary before drawing conclusions about pool capacity. Keep the four-slot single-destination behavior.
