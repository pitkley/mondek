# History retention and catch-up

The controller keeps ordinary receipts for seven days and trims unprotected receipts beyond the newest 100,000. Terminal incident, maintenance and abandoned configuration history becomes eligible after thirty days. These are eligibility boundaries, not strict storage caps: current/confirmed measurements, unresolved incidents, unfinished or exhausted delivery, retained evidence references and configuration authority remain protected. Policy apply receipts have a separate lifetime and are not changed here.

An active job recording an individual or group receipt protects every corresponding incident, including superseded peers whose IDs are absent from the job arguments. After settlement and job completion, ordinary eligibility applies again. An abandoned attempt alone does not extend retention indefinitely. Frozen members remain protected until window repair finishes. Settled windows can be removed after the history cutoff once member and attempt references are gone.

Consumer state has [separate quotas and TTL/lifecycle cleanup](CONSUMER-STATE.md). It is not observation history and is not exported into configuration Git. Assignment-local values become inaccessible at retirement; source-wide values survive publication retirement.

## Configure the policy

Set MONDEK_RETENTION_RECEIPT_DAYS (default 7), MONDEK_RETENTION_HISTORY_DAYS (default 30), and MONDEK_RETENTION_MAX_OBSERVATIONS (default 100000) in the controller environment. Environment settings are read at startup; restart the controller to apply changes. Days accept integers from 1 to 36500; the count accepts 1 to 1000000000. Empty, zero, negative, malformed or out-of-range values stop startup with the setting name. There is no unbounded mode.

The Overview API returns the effective policy in its retention summary. Increasing a limit cannot recover already-pruned history. Reducing it makes eligible unprotected records available to the next bounded cleanup pass. A count limit can shorten history below the configured age; references remain protected regardless. Incident opening, latest-failure and closing references protect their observations while the incident is retained; keeping an older failure is independent of the current result or a later recovery. Back up before a deliberate policy reduction.

## Size a fourteen-day lookback

At 32,600–57,600 receipts per day, fourteen days of ordinary history contain about 456,400–806,400 receipts. Use receipts from all runners and all executions in the installation, including executions that report unchanged or unhealthy results. An execution report can contain multiple results in one receipt. Multiply your expected peak daily receipt volume by the desired days and round up for bursts, added checks and runner growth. At 57,600 per day, a count of 1,000,000 leaves room for 193,600 additional receipts, about 24% above the fourteen-day estimate.

For this workload, add these settings to the packaged controller's private environment file:

```dotenv
MONDEK_RETENTION_RECEIPT_DAYS=14
MONDEK_RETENTION_MAX_OBSERVATIONS=1000000
```

The packaged Compose recipe injects these settings from the controller service's `env_file`, selected by `MONDEK_ENV_FILE` and defaulting to `.env`. With the default recipe, `.env` also supplies Compose interpolation values. If you use a separate controller file, put the retention values in that file. Shell exports and Compose's `--env-file` can supply interpolation values such as `MONDEK_ENV_FILE`. Compose does not forward retention values from interpolation alone.

From the installation directory, recreate the controller using the same Compose options you used to start it:

```sh
docker compose up -d --wait --no-deps --force-recreate controller
```

Request `GET /api/v1/overview` through your usual controller access path. The `data.retention` string should report that ordinary measurements expire after 14 days or beyond the newest 1000000 receipts.

An ordinary receipt becomes eligible for trimming when it is older than the age limit or falls outside the newest configured count. The first limit reached determines the lookback for unprotected receipts. Protected receipts can survive both limits, including receipts referred to by current measurements, incidents or retained delivery work. The database can therefore hold more than 1,000,000 receipts even when cleanup has caught up.

## Bounded passes

Each `Sweeper.sweep/1` pass selects at most 1,000 eligible roots per history category. Age and count trimming share a single 1,000-observation budget. Protection predicates run before the limit, so an old protected row cannot indefinitely hide eligible rows behind it. Count trimming determines the globally newest configured count of receipts before excluding protected evidence, with receipt time and ID providing deterministic ordering.

Each cleanup step commits independently. Terminal parent IDs are selected once and reused for all dependent deletes in that step. Shared incidents and their mutually referenced facts and evidence expire atomically. Observation discovery runs without application locks. Deletion locks candidate receipt assignments in ID order, then takes the monitoring-loss lock and recomputes protection from committed data. The [transaction contract](TRANSACTIONS-AND-LOCKS.md) describes the lock order.

Age discovery reads the eligible receipt-time range in index order. Count discovery reads the first excluded row from the existing receipt-time/ID index and uses its inclusive tuple boundary for the oldest eligible batch. The boundary includes the ID when receipt times tie. If that row is absent, count cleanup has no work. Each candidate statement collects protected IDs as a set before testing eligibility. A full discovery batch requests another pass even if the delete recheck finds a new reference and retains some candidates.

The receipt-time/ID index replaced the receipt-time-only index in an earlier migration. Upgrades from before that migration build the new index before dropping the old one. Startup runs migrations before serving the application, and the index build can temporarily block writes.

Receipt writes commit at most 250 candidates at a time to bound how many row-by-row foreign-key checks can hold runner locks in one transaction. Each delete rechecks both the boundary and the protected set in a fresh PostgreSQL statement after acquiring the writer-compatible locks. Matching the discovered receipt ID, assignment and timestamp prevents a retry that re-admitted the same ID from being mistaken for the old receipt. An assignment can publish measurement references while holding its own lock. Monitoring-loss evidence publication uses the loss lock. When a monitoring interruption ends, Mondek discards it if it only joined another notice later or had no delivery work. Interruptions named by outstanding or attempted messages keep copied evidence for closure. These copies alone do not extend raw measurement or maintenance retention. The incident and notification snapshots still protect their referenced history. Deleting a terminal monitoring incident cascades to its interruptions and message links. Typed foreign keys also protect references from other owners.

A dedicated retention worker waits one second between full passes and sixty seconds when caught up. Monitoring reconciliation and notification recovery have their own tick. A timed-out step rolls back and the worker still attempts unrelated steps. Discovery has a ten-second statement budget. Protected writes have a 500 ms statement timeout, a 150 ms lock wait timeout and a two-second database checkout deadline. After a retryable database error, retry delay doubles from one second to at most sixty seconds and resets after a successful pass. Cancellation or connection failure halves the next root limit down to one. The reduced limit holds during catch-up and resets after a drained pass. Each pass selects from durable rows, so cancellation or restart needs no cleanup cursor.

The limit bounds selected roots, **not cascaded child rows, scanned rows, database size or elapsed time**. A single historical incident or maintenance series can own many children. Protected history can grow indefinitely. The implementation does not remove serialization, force expiry of unresolved work or promise a fixed ingestion latency.

## Reproducing the measurement

Use an isolated PostgreSQL Compose project, never an operator installation:

```sh
devenv shell -- sh -c 'PGPORT=55433 docker compose -p mondek-retention-profile up --detach --wait postgres'
devenv shell -- sh -c 'cd controller && PGPORT=55433 MIX_ENV=test mix test profiles/retention.exs --trace'
devenv shell -- sh -c 'cd controller && PGPORT=55433 MIX_ENV=test MONDEK_RETENTION_PROFILE_ROWS=400000 MONDEK_RETENTION_PROFILE_PLAN=1 mix test profiles/retention.exs --trace'
devenv shell -- sh -c 'PGPORT=55433 docker compose -p mondek-retention-profile stop postgres'
```

The opt-in profile guards the database name, host, port and Mix environment before destructive fixture setup. It adds 105,000 or 400,000 synthetic receipts. They include an uninterrupted oldest run of protected receipts, eligible aged receipts and a recent equal-time cohort across the 100,000-receipt count boundary. It refreshes statistics and drains through the normal cleanup entry point while separate clients send control, state and observation requests to an actual HTTP listener. It checks every protected aged receipt and the real incident opening after the drain.

Set `MONDEK_RETENTION_PROFILE_PLAN=1` to capture `EXPLAIN (ANALYZE, BUFFERS)` summaries for both candidate statements after their first cleanup batches. To compare with the earlier query on the same data, set `MONDEK_RETENTION_PROFILE_LEGACY_DIR` to a directory containing the earlier candidate SELECTs as `age.sql` and `count.sql`. The output separates summed sweep time from query-plan probes and reports the continuous HTTP request counts and maximum latency. The profile calls passes directly without the production one-second yield.

In the isolated PostgreSQL 18.6 runs, the optimized candidate queries used the receipt-time/ID index and a hashed protected set. The larger workload removed 296,706 receipts while accepting 706 new reports. Its longest pass was 427 ms, and all 4,000 aged protected receipts survived.

| Synthetic receipts | Age candidate time, previous → current | Count candidate time, previous → current | Passes | Summed sweep time | Slowest runner request |
| --- | ---: | ---: | ---: | ---: | ---: |
| 105,000 | 6.1 → 4.7 ms | 1,290 → 13.3 ms | 4 | 0.81 s | 51 ms |
| 400,000 | 592.9 → 18.8 ms | Timed out at 12 s → 29.1 ms | 297 | 74.05 s | 221 ms |

The count boundary still reads up to the configured count in the index. Long protected runs still require scanning their index entries, and building the protected set depends on the retained reference tables. Retest on the target PostgreSQL host before treating local measurements as a capacity estimate.

## Flapping

An active result stream retains the last incident needed to announce stabilization while flapping or awaiting a qualified end. For episodes spanning older closed incidents, the controller also protects incidents with attempts in that episode and older suppressed resolutions that identify outstanding recipients. Normal retention resumes after stabilization or retirement. Per-stream detection retains at most 20 recent readings, 64 failure starts, 64 timeline segments and 20 boundary events. The retention worker keeps the newest 64 flapping suppressions per open individual incident, across episodes and recipients. The limit applies after catch-up. A busy assignment is skipped and retried on a later pass. A closed incident follows ordinary history retention.

Older unattempted suppression detail is replaced by a count and the last suppressed recovery revision per incident and recipient. The timeline and notification explanation show how many details were removed across retained incidents for that result. Old notification links may expire. Measurements released by compaction remain subject to ordinary age, count and evidence protections. The summary expires with the incident. Attempts, jobs, retry credits, batch reservations, control history, opening and latest failure evidence and outstanding recoveries are independent of this limit. Long-lived incidents with many actual deliveries can still grow.

In a local PostgreSQL 18 test, 512 alternating readings after an accepted warning produced 512 suppressed occurrences referencing 512 distinct observations. The stored occurrence rows alone measured 623,616 bytes with the development webhook. A pass reduced these to 64 rows (77,952 bytes) and one summary for 448 omissions. The median of five client-side count, size and distinct-reference queries dropped from about 1.3 ms to 0.8 ms. This small sample excludes indexes, observations and large rendered messages. It is a sizing example, not a latency guarantee.

## Routine notification history

Collection history follows its notification. Deleting the occurrence removes its membership, including any seal evidence preserved after contention. A frozen member awaiting repair protects its incident. The sweeper removes old sealed or empty windows only after their members and attempt links are gone and any summary has settled before the cutoff. The history view reads timestamps and reasons without loading the shared message body or listing other members.
