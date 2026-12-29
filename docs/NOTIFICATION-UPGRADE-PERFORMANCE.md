# Notification migration time from 0.0.19

The [duration profile](../controller/profiles/notification_upgrade_performance.exs) times the complete call to `Mondek.Release.migrate/0` with the old pool stopped. It includes opening a new pool, applying all outstanding migrations and stopping that pool. Fixture generation, statistics collection, verification, application boot, backups and restoration are outside the timer.

## Measured workload

Each trial starts at migration `20261227020000` and inserts synthetic rows directly into the published schema. One closed incident has 100,000 delivered updates with 256-character summaries, 100,000 accepted attempts, matching credits and 100,000 completed jobs. Every tenth update has a released reservation and batch. The [nine-message upgrade fixture](ACCEPTANCE-COVERAGE.md#populated-notification-upgrades) adds live work, including individual and group receipts, a reservation and a superseded message with a successor. After migration the profile checks that fixture's evidence and five exact claims, the archive counts and the absence of collection membership.

Three fresh databases of approximately 224 MiB each took **180 ms, 589 ms and 197 ms** to migrate through `20270103010000` (seven migrations). All three passed verification. PostgreSQL 18.6 ran on Linux arm64 in Docker on an Apple M2 with eight virtual CPUs and 7.65 GiB available to Docker. Other development work shared the host.

This measures scans and index creation with a large settled history and little active work. PostgreSQL had just loaded and analyzed the data. A cold restore, a large active queue, competing transactions or slower storage can give very different timings. For a maintenance window, rehearse the [upgrade procedure](UPGRADING.md) against an isolated copy of the installation and include backup, preflight, restart and rollback time.

## Reproduce

From the repository root, with the development dependencies installed, reserve local port 55441 and an unused Compose project. The profile requires the loopback test service and creates and drops its own random database on each invocation. It starts no workers or receivers.

```sh
PGPORT=55441 docker compose -p mondek-large-history up -d --wait postgres
devenv shell -- sh -ec '
  cd controller
  export MIX_ENV=test PGPORT=55441
  for trial in 1 2 3; do
    mix run --no-start profiles/notification_upgrade_performance.exs
  done
'
docker compose -p mondek-large-history down -v
```

Each JSON result lists the migration versions, elapsed milliseconds, database size before upgrade, PostgreSQL version and verified delivery and claim counts. Later revisions may include additional migrations.
