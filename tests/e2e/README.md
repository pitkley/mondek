# End-to-end acceptance

Run `devenv shell -- mondek acceptance` from the repository root. It runs native Python and PostgreSQL/LiveView tests, then [acceptance.py](acceptance.py) builds a clean randomly named Compose project and executes collection, failures, recovery, configuration, restart and notification scenarios through the real controller, Linux runner, PostgreSQL and local HTTP target/receiver.

The local fixture provides deterministic failure controls and an ingestion proxy that can drop a response after the controller commits. The harness inspects both controller state and the runner's durable journal, and checks real receiver receipts. It stops/restarts only its own containers, deletes only its own volumes, and preserves evidence under `.local/acceptance/<project>/`. A failure retains completed-step results and bounded service logs before cleanup.

Reconnect samples the runner's bounded spool throughout controller restart while collection continues. Atomic journal snapshots record original payloads, session identity, and loss counters; reconciliation requires admitted evidence sampled before controller readiness and accounts for later eviction. The artifacts include `disconnect-offline.json`, `disconnect-spool-samples.jsonl`, and `disconnect-reconciliation.json`. Native harness regressions reject changed payloads, unexplained loss, and a false pass based only on newly collected post-reconnect evidence.

`devenv shell -- python tests/e2e/output_sustain.py` recreates the packaged controller while an installed runner reports a pending failure. It checks the candidate’s identity after restart, the observation that qualifies the incident, and delivery to the local recording receiver.

## Output context upgrade

Use a local candidate controller and wheel. The manual test installs the published 0.0.21 wheel and needs the pinned 0.0.21 controller image. It uses two disposable Compose projects on loopback. It checks ordinary traffic in both directions, migration, refused feature paths across discovery and submission, a lost receipt, journal downgrade refusal and duplicate identity after restart. A stopped database and journal pair is restored separately. The restored runner must advance only the restored database and recover the same duplicate receipt.

The second test holds an Immediate retry and two Routine members in an open window on the old controller. It restores a stopped backup offline and compares pending work, destination and obligation identities and failed attempts. It then upgrades the original database and checks the retried body and occurrence header, receiver counts across a second startup and rejection of an unnamed version 2 proposal at apply. Both rehearsals require a local Docker engine. Neither installs a provider.

```sh
wheels=$(mktemp -d)
docker build -f controller/Dockerfile -t mondek:context-test .
devenv shell -- uv build runner --wheel --out-dir "$wheels"
devenv shell -- python tests/e2e/context_upgrade.py mondek:context-test "$wheels"/*.whl
devenv shell -- python tests/e2e/choice_upgrade.py mondek:context-test
```

## Packaged notification delegation

After `mondek setup`, use the same local candidate image with the project runner. The [HTTPS rehearsal](choice_https.py) uses a disposable Compose project. It generates a temporary CA with OpenSSL, mounts only its public certificate as the controller trust bundle and serves the [test advisor](fixtures/choice_provider.py) on loopback. It never uses an external notification service.

```sh
devenv shell -- python tests/e2e/choice_https.py mondek:context-test
```

Public preview and apply authorize a silent alternative for the urgent output. After restart the advisor checks the disclosed fields, roles and request identity. The test removes the private configuration, withdraws the publication and restarts again. The urgent output must have no page before rescue. A fresh send-now review must deliver once to the original receiver and reusing its token must fail. Independent Routine and audit sends remain separate.

## Source urgency rehearsals

Run these manually from the repository root in the development environment. The two suites use separate disposable Compose projects, loopback ports, installed wheels and local receivers. Docker needs the pinned 0.0.20 controller and fixture images. The wheel installer needs access to the released 0.0.20 package. Use a fresh wheel directory so the wildcard selects exactly one artifact.

```sh
wheels=$(mktemp -d)
docker build -f controller/Dockerfile -t mondek:urgency-test .
devenv shell -- uv build runner --wheel --out-dir "$wheels"
devenv shell -- python tests/e2e/urgency_upgrade.py mondek:urgency-test "$wheels"/*.whl
devenv shell -- python tests/e2e/notification_urgency.py mondek:urgency-test "$wheels"/*.whl
```

[Upgrade and restore](urgency_upgrade.py) uses a real runner journal and [fault injection around its HTTP transport](urgency_observer.py). It holds an observation across a wheel upgrade, checks monitoring loss with responsive control, drops a webhook reply before migrating PostgreSQL and loses an inventory receipt behind the TLS gateway. The gateway also switches back to the restored controller after feature discovery. Both database timelines retry the same pending occurrence against the same recorder. Expect a repeated call after restore. The test verifies its identity, content and attempt budget and resumes the stopped runner checkpoint separately from the newer journal.

[Generated consumer](notification_urgency.py) runs the starter tests, validates and executes the modified consumer locally, reviews legacy and candidate routing and checks actual failure and recovery calls to both receivers. See [capacity measurements](../../docs/NOTIFICATION-CAPACITY.md) for the separate 5,000-scope profile.

## Runner-owned monitoring

`devenv shell -- mondek gateway-acceptance` exercises two independent node observers through an owned TLS gateway and real controller/PostgreSQL. One private header file is rejected while its peer continues measuring; the denied runner becomes stale, keeps original evidence in its journal and restarts with the same installation. Replacing its credentials restores registration and upload, preserves the complete pre-restart payloads and original ages, and produces new-session fresh evidence and secret-safe recovery logs. The harness retains its exact journal cohort, stored observations and structured events before removing its project and volumes. It uses disposable local test credentials and a generated test certificate. It does not contact an external gateway or validate deployed host networking, service-manager integration or consumer-specific measurements.

`devenv shell -- mondek coverage-acceptance` covers pre-selection declarations with installed consumers: never-installed nodes, environment exclusions, new eligibility, independent Critical/unavailable/stale evidence, complete source withdrawal, rejected discovery, public versus private revisions and original-age replay after real controller/runner restart. It requires new post-deployment measurements to prove accepted-code fallback. All measurement sources and notification recipients are owned local fixtures; no external monitoring is changed.

`devenv shell -- mondek acknowledgement-acceptance` covers incident acknowledgement lifetimes with packaged services: indefinite holds across controller restart, independent maintenance, long durations, stale cancellation, shortened explicit expiry, severity ceilings, recovery and existing notification retries. See [acknowledgements](../../docs/ACKNOWLEDGEMENTS.md).

`devenv shell -- mondek maintenance-acceptance` covers future and long one-off windows with packaged services: activation across restart, exact shortened expiry, overlapping windows and acknowledgement, cancellation, existing retries, truthful recovery and a stable target moving between observers. See [scheduled maintenance](../../docs/MAINTENANCE.md).

Run these commands sequentially, with the persistent demos stopped to avoid competing workloads:

```sh
devenv shell -- mondek parity-acceptance
devenv shell -- mondek consumer-acceptance
devenv shell -- mondek capacity-checks
devenv shell -- mondek browser
devenv shell -- mondek soak
```

`parity-acceptance` covers dedicated Prometheus and node-local runners, source changes and failed imports, withdrawal/restoration, independent target failures, buffered transport across restart, and 500 additional real file results. Its additive-schema deployment preserves operator values and history, measures a newly defaulted field, rejects an incompatible replacement and restores an accepted deployment. `capacity-checks` measures 500 separately scheduled functions; `capacity` groups the same number of results into 50 functions. Both capacity modes require an original offline report from every scheduled check to survive restart, commit unchanged, be acknowledged, and give way to fresh new-session evidence.

`consumer-acceptance` runs locked installed packages against ordinary files, a real process/PID file and Prometheus. It tests file absence/size/age/permissions, process stop/restart and invalid PID input, target rebinding, failed scrape/recovery, malformed replacement settings with retained executable snapshots, and several resources on one node. Its two-query local CLI proof retains original batch evidence with `--results` and is explicitly separate from controller ingestion. A numeric metric runner separately crosses warning and critical equality boundaries through the controller, preserves actual Prometheus sample times, recovers and retains edited thresholds across restart. Peer continuity requires execution after each recorded fault boundary, not merely late arrival of earlier measurements.

The [browser suite](../browser/README.md) covers the real UI, including exact compatible bulk saves, reconnects, concurrent edits, and actual notification delivery/retry. `soak` repeatedly alternates source churn with scoped outage/restart/retry for ten minutes by default. All destructive operations are confined to their randomly named Compose projects; artifacts remain under `.local/acceptance/` or `.local/browser/` after cleanup.

## Installed image and SDK

`devenv shell -- python tests/e2e/install.py --image LOCAL_CONTROLLER_TAG` exercises deploy/compose.yaml under a unique project with only controller/PostgreSQL services. It builds and installs the SDK wheel into an isolated environment outside the checkout, generates and installs a monitoring project, measures live input, verifies firing/recovery mail against an owned local SMTP receiver, and recreates the controller while preserving its database, runner identity and configured retention. It deletes only its own project/volume. CI smoke/full modes use their exact prebuilt controller image. This qualifies local packaging; public registry consumption remains a separate release check.

## Packaged consumer-state upgrade and gateway

Run `devenv shell -- python3 tests/e2e/consumer_state_packaged.py --image LOCAL_CANDIDATE` after building the local candidate controller. It upgrades the existing published 0.0.4 schema through the normal image entrypoint, compares retained monitoring/configuration rows, checks exact state and quota persistence across recreation, and exercises installed SDK workers through an owned HTTPS gateway with rejected-credential controls. It uses only its unique project/volume and a synthetic local SMTP receiver, and retains evidence under `.local/acceptance/`. See [the qualification report](../../docs/CONSUMER-STATE-PACKAGED-QUALIFICATION.md) for baseline prerequisites, tested image IDs and platform limits. This deliberate manual qualification does not pull either controller image or publish artifacts.

## Installed dependency rollout

Run `dependency_rollout.py` with two locally available installed consumer images built from the same SDK revision. Use the [packaged CPU profile build commands](../../docs/RUNNER-CPU-PROFILE.md#reproduce) to produce the base and Kubernetes-client images, then build the local controller and run the isolated case:

```sh
docker build -f controller/Dockerfile -t mondek-rollout:controller .
devenv shell -- python3 tests/e2e/dependency_rollout.py \
  --controller mondek-rollout:controller \
  --baseline mondek-runner-cpu:base --candidate mondek-runner-cpu:kubernetes
```

The fixture retains one runner journal while adding and then removing the installed dependency. Control contact stays online. The fixture independently withholds preparation acknowledgements and the upstream measurement. It checks the persisted gap identity and deadline through authorization and activation, then checks restoration with evidence measured after the hold is released. The brief path must clear before its saved deadline. The prolonged path must open one episode at or after its original deadline and restore that same episode. The scenario disables external delivery and removes only its own Compose project.
