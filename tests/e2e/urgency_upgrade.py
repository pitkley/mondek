#!/usr/bin/env python3
# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
"""Local cross-version rehearsal with installed wheels and isolated releases."""

import json
from pathlib import Path
import shutil
import subprocess
import sys

from notification_upgrade import Upgrade, DATABASE, RESTORED, ROOT

OLD = "ghcr.io/pitkley/mondek/controller@sha256:172fdd5db6098f95d148f22e70af91d8fd8925021f5f2c1d94a0f37f358168d8"
CHECK = """from mondek_runner import App, Environment, check, ok{extra}
@check(id="probe",expected_keys=("health",),interval_seconds=2,timeout_seconds=2,freshness_seconds=8{options})
def probe():
    return ok("health", "measured")
app=App(source_id="upgrade", environment=Environment("prod"),checks=[probe])
"""


class Matrix(Upgrade):
    def install(self, version):
        self.version = version
        package = "mondek==0.0.20" if version == "released" else self.wheel
        subprocess.run(
            [
                "uv",
                "pip",
                "install",
                "--python",
                self.python,
                "--reinstall",
                "--no-deps",
                package,
            ],
            check=True,
        )

    def start(self, image, database=DATABASE):
        gateway = {
            "image": self.project + "-target",
            "user": "0:0",
            "command": ["python", "/gateway.py"],
            "ports": ["127.0.0.1:0:8443"],
            "volumes": [
                f"{ROOT}/tests/fixtures/gateway.py:/gateway.py:ro",
                f"{self.certs}:/certs:ro",
                f"{self.certs}:/gateway:ro",
            ],
        }
        self.overlay.write_text(
            json.dumps(
                {
                    "services": {
                        "controller": {
                            "image": image,
                            "environment": {
                                "PGDATABASE": database,
                                "MONDEK_MONITORING_LOSS_GRACE_SECONDS": "2",
                            },
                        },
                        "gateway": gateway,
                    }
                }
            )
        )
        image_id = self.boot()
        self.steps.append(dict(controller=image_id, database=database))
        print("ready", image, database, flush=True)

    def observe(self, name, mode="plain", gateway=False):
        declared = mode in ("refused", "lost", "declared", "swap")
        self.source.joinpath("checks.py").write_text(
            CHECK.format(
                extra=", Urgency" if declared else "",
                options=',urgency=Urgency(crit="routine")' if declared else "",
            )
        )
        url = self.base
        env = {k: v for k, v in self.env.items() if not k.startswith("PYTHON")}
        env["PYTHONPATH"] = str(self.source)
        if gateway:
            self.compose("up", "-d", "--no-build", "gateway")
            url = (
                "https://"
                + self.compose("port", "gateway", "8443", capture=True).strip()
            )
            headers = self.output / "headers.json"
            headers.write_text(
                json.dumps(
                    {
                        "origin": url,
                        "headers": {
                            "Authorization": "test",
                            "X-Test-Observer": "fixture",
                        },
                    }
                )
            )
            headers.chmod(0o600)
            env.update(
                SSL_CERT_FILE=str(self.certs / "cert.pem"),
                MONDEK_CONTROLLER_HEADERS_FILE=str(headers),
            )
        args = [
            self.python,
            Path(__file__).with_name("urgency_observer.py").resolve(),
            url,
            self.output / name,
            mode,
            self.version,
        ]
        if mode == "swap":
            with subprocess.Popen(
                args, cwd=self.output, env=env, stdin=subprocess.PIPE
            ) as proc:
                try:
                    self.eventually(
                        "candidate control",
                        (self.output / "supported").exists,
                        timeout=15,
                    )
                    self.compose("stop", "controller")
                    self.start(OLD, RESTORED)
                    proc.communicate(input=b"restored\n", timeout=20)
                    assert proc.returncode == 0
                finally:
                    if proc.poll() is None:
                        proc.kill()
            return
        subprocess.run(args, cwd=self.output, env=env, check=True, timeout=65)
        result = json.loads((self.output / "receipt.json").read_text())
        self.steps.append(dict(observer=name, mode=mode, wheel=self.version, **result))
        print(name, mode, self.version, result, flush=True)
        return result

    def delivery(self, runner_id, database=DATABASE):
        # The receiver records the call before dropping the reply. A retry
        # must preserve the occurrence and spend one more credit.
        rows = self.query(
            f"""
            SELECT json_build_array(o.id,o.destination,c.limit,c.spent,o.status,
              (SELECT count(*) FROM attempts WHERE occurrence_id=o.id))
            FROM occurrences o JOIN correlation_credits c ON c.occurrence_id=o.id
            JOIN monitoring_incidents i ON i.id=o.monitoring_incident_id
            WHERE i.runner_id='{runner_id}' AND o.kind='firing'
            ORDER BY i.opened_at DESC LIMIT 1
        """,
            database,
        )
        return json.loads(rows) if rows else None

    def check_replay(self, runner_id, before, database=DATABASE):
        self.eventually(
            "receipt retried",
            lambda: self.delivery(runner_id, database)[4] == "delivered",
        )
        after = self.delivery(runner_id, database)
        assert before[:3] == after[:3] and after[3] == after[5] == before[3] + 1, (
            before,
            after,
        )
        calls = [
            row["payload"]
            for row in self.records()
            if row["payload"]["occurrence_id"] == before[0]
        ]
        assert len(calls) == after[3] + int(database == RESTORED)
        assert all(body == calls[0] for body in calls)
        self.steps.append(
            dict(database=database, before=before, after=after, calls=len(calls))
        )
        print("Receiver replay", database, before, after, flush=True)

    def run(self, image, wheel):
        self.wheel = Path(wheel).resolve(strict=True)
        print(self.output, flush=True)
        self.source = self.output / "consumer"
        self.source.mkdir()
        self.certs = self.output / "certs"
        self.certs.mkdir()
        self.certs.joinpath("mode.json").write_text('{"fixture":"test"}')
        subprocess.run(
            [
                "openssl",
                "req",
                "-x509",
                "-newkey",
                "rsa:2048",
                "-nodes",
                "-days",
                "1",
                "-subj",
                "/CN=localhost",
                "-addext",
                "subjectAltName=IP:127.0.0.1",
                "-keyout",
                "key.pem",
                "-out",
                "cert.pem",
            ],
            cwd=self.certs,
            check=True,
            stderr=self.log,
        )
        subprocess.run(["uv", "venv", self.output / "venv"], check=True)
        self.python = self.output / "venv/bin/python"
        success = False
        try:
            self.compose("build", "target")
            self.start(OLD)
            self.install("released")
            self.observe("upgrade", "queue")
            self.mode(webhook="drop")
            self.install("candidate")
            replay = self.observe("upgrade", "refused")
            assert replay["queued"] and replay["blocked"]
            assert (
                self.query(f"""
                SELECT count(*) FROM monitoring_incidents i
                JOIN runners r ON r.id=i.runner_id
                JOIN monitoring_gaps g ON g.identity=ANY(i.active_gap_ids)
                WHERE i.status='open' AND i.runner_id='{replay["installation"]}'
                AND r.last_seen_at>now()-interval '10 seconds'
                AND g.details->>'source_id'='upgrade'
                AND g.details->>'knowledge' IN ('awaiting','stale')
                """)
                == "1"
            )
            cold = self.observe("cold", "refused")
            cached = self.observe("cold", "refused")
            assert (cached["installation"], cached["revision"]) == (
                cold["installation"],
                cold["revision"],
            )
            self.observe("plain")
            self.observe("across", "queue")
            self.compose("stop", "controller")
            runner_id = replay["installation"]
            before = self.delivery(runner_id)
            assert before and before[4] == "retrying" and before[3] == before[5] > 0, (
                before
            )
            self.mode(webhook="ok")
            # Snapshot only a stopped journal. Keep the advanced copy for
            # reconciliation after rollback instead of overwriting it.
            shutil.copytree(self.output / "upgrade", self.output / "matching")
            backup = self.postgres("pg_dump", "-Fc", DATABASE)
            self.start(image)
            self.check_replay(runner_id, before)
            receipt = self.observe("cold", "lost", gateway=True)
            assert receipt["revision"] == cold["revision"] == 1
            assert (
                self.query(
                    f"SELECT desired_generation FROM assignments WHERE urgency_admitted AND runner_id='{cold['installation']}'"
                )
                == "1"
            )
            across = self.observe("across", "declared")
            assert across["queued"]
            admitted = self.observe("upgrade", "declared")
            assert admitted["installation"] == runner_id
            for key in replay["queued"] + across["queued"]:
                assert (
                    self.query(
                        f"SELECT generation, disposition FROM observations WHERE id='{key}'"
                    )
                    == "1|historical"
                )
            removed = self.observe("upgrade")
            assert (
                self.query(
                    f"SELECT count(*) FROM assignments WHERE runner_id='{removed['installation']}' AND NOT urgency_admitted AND authorized_generation=desired_generation"
                )
                == "1"
            )
            self.install("released")
            self.observe("legacy")
            self.install("candidate")
            self.postgres("createdb", RESTORED)
            self.postgres("pg_restore", "-e", "-d", RESTORED, data=backup)
            self.observe("swapped", "swap", gateway=True)
            self.check_replay(runner_id, before, RESTORED)
            self.install("released")
            self.observe("plain")
            restored = self.observe("matching")
            assert restored["installation"] == runner_id
            success = True
            print("Upgrade and matched restore passed", flush=True)
        finally:
            try:
                (self.output / "results.json").write_text(
                    json.dumps({"success": success, "steps": self.steps}, indent=2)
                )
                self.compose("logs", "--no-color", "--tail", "100")
            finally:
                try:
                    self.compose("down", "--volumes", "--rmi", "local")
                finally:
                    self.log.close()


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Assertions required")
    Matrix().run(*sys.argv[1:])
