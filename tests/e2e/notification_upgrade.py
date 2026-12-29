#!/usr/bin/env python3
# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
"""Rehearse a packaged notification upgrade and backup-based rollback locally."""

from __future__ import annotations

import json
import os
import subprocess
from uuid import UUID

from acceptance import Acceptance, ROOT

RELEASE = "ghcr.io/pitkley/mondek/controller@sha256:28a7eef154a3b05a228fac8d71f5709b8e6ba89ad0c62d029961851bd3af251f"
DATABASE = "mondek_dev"
RESTORED = "mondek_restored"


class Upgrade(Acceptance):
    def __init__(self) -> None:
        super().__init__(dynamic_ports=True)
        self.env = {
            k: v
            for k, v in os.environ.items()
            if not k.startswith(("MONDEK_", "PG", "COMPOSE_", "SMTP_"))
        } | {
            "COMPOSE_DISABLE_ENV_FILE": "1",
            "MONDEK_PORT": "0",
            "MONDEK_FIXTURE_PORT": "0",
            "PGPORT": "0",
            "PGUSER": "mondek",
            "PGDATABASE": DATABASE,
        }
        self.overlay = self.output / "controller.json"
        self.env["COMPOSE_FILE"] = os.pathsep.join(
            map(str, (ROOT / "compose.yaml", self.overlay))
        )
        self.select_controller()

    def select_controller(self, *, release=False, database=DATABASE):
        controller = {"environment": {"PGDATABASE": database}}
        if release:
            controller["image"] = RELEASE
        self.overlay.write_text(json.dumps({"services": {"controller": controller}}))

    def postgres(self, command, *args, data=b""):
        return subprocess.check_output(
            [
                "docker",
                "compose",
                "-p",
                self.project,
                "exec",
                "-T",
                "postgres",
                command,
                "-U",
                "mondek",
                *args,
            ],
            cwd=ROOT,
            env=self.env,
            input=data,
            timeout=90,
        )

    def query(self, sql, database=DATABASE):
        return (
            self.postgres(
                "psql",
                "-XqAt",
                "-v",
                "ON_ERROR_STOP=1",
                "-d",
                database,
                data=sql.encode(),
            )
            .decode()
            .strip()
        )

    def versions(self, database=DATABASE):
        return set(
            self.query("SELECT version FROM schema_migrations", database).splitlines()
        )

    def evidence(self, database=DATABASE):
        return json.loads(
            self.query(
                f"""
          -- Apply only the two new column defaults to the old schema.
          -- Actual values on the upgraded schema always win.
          SELECT json_agg(json_build_array(
            jsonb_build_object('collection_revision', NULL, 'collection_dirty', false) || to_jsonb(o), a
          ) ORDER BY o.id, a.id)
          FROM occurrences o JOIN attempts a ON a.occurrence_id = o.id
          WHERE o.incident_id = '{self.incident_id}' AND o.status = 'delivered'
        """,
                database,
            )
        )

    def boot(self):
        self.compose(
            "up",
            "--detach",
            "--no-build",
            "--wait",
            "--wait-timeout",
            "180",
            "controller",
        )
        self.eventually("ready controller", self.controller_ready)
        container = self.compose("ps", "-q", "controller", capture=True).strip()
        return subprocess.check_output(
            ["docker", "inspect", "-f", "{{.Image}}", container],
            text=True,
            env=self.env,
        ).strip()

    def check_calls(self, expected):
        # The recording fixture lists the newest calls first.
        calls = [
            r["payload"]["kind"]
            for r in reversed(self.records())
            if r["payload"].get("incident_id") == self.incident_id
        ]
        assert calls == expected, (calls, expected)

    def wait_delivery(self, kind):
        self.eventually(
            f"delivered {kind}",
            lambda: any(
                row.get("incident_id") == self.incident_id
                and row["kind"] == kind
                and row["status"] == "delivered"
                for row in self.snapshot()["occurrences"]
            ),
        )

    def prepare(self):
        self.compose("build", "controller", "runner", "target")
        self.select_controller(release=True)
        self.original = self.boot()
        self.compose("up", "--detach", "--no-build", "--no-deps", "runner")
        self.eventually("healthy demo checks", self.coverage)
        self.mode(ready=False)
        self.incident_id = str(
            UUID(self.eventually("HTTP incident", lambda: self.incident("http"))["id"])
        )
        self.wait_delivery("firing")
        self.compose("stop", "runner", "controller")
        self.check_calls(["firing"])
        self.before = self.evidence()
        assert len(self.before) == 1
        self.old = self.versions()
        assert max(self.old) == "20261227020000"
        findings = self.query(
            (ROOT / "scripts/notification_upgrade_check.sql").read_text()
        )
        assert not findings, findings
        self.select_controller()
        self.compose(
            "run",
            "--rm",
            "--no-deps",
            "--entrypoint",
            "/app/bin/mondek",
            "controller",
            "eval",
            "Mondek.Release.check_group_receipts()",
        )
        assert self.versions() == self.old and self.evidence() == self.before
        self.backup = self.postgres("pg_dump", "-Fc", DATABASE)
        return {
            "release": RELEASE,
            "image": self.original,
            "last_migration": max(self.old),
            "backup_bytes": len(self.backup),
            "group_receipt_preflight": "passed",
        }

    def upgrade(self):
        self.select_controller()
        candidate = self.boot()
        assert candidate != self.original
        expected = {
            str(int(p.name.split("_")[0]))
            for p in (ROOT / "controller/priv/repo/migrations").glob("*.exs")
        }
        assert self.versions() == expected and self.old < expected
        assert self.evidence() == self.before
        assert self.incident("http")["id"] == self.incident_id
        self.mode(ready=True)
        self.compose("start", "runner")
        self.wait_delivery("resolved")
        self.compose("stop", "runner", "controller")
        self.check_calls(["firing", "resolved"])
        recovered = self.evidence()
        assert len(recovered) == 2, len(recovered)
        firing, attempt = next(row for row in recovered if row[0]["kind"] == "firing")
        old, old_attempt = self.before[0]
        assert attempt == old_attempt
        # Closing the incident wakes its delivery gates, including the old firing.
        assert firing["gate_revision"] > old["gate_revision"]
        assert firing == old | {"gate_revision": firing["gate_revision"]}
        restarted = self.boot()
        assert restarted == candidate
        assert self.versions() == expected and self.evidence() == recovered
        assert not self.incident("http")
        assert any(
            incident["id"] == self.incident_id
            and incident["closure_reason"] == "measured_recovery"
            for incident in self.snapshot()["incidents"]
        )
        self.compose("stop", "controller")
        self.check_calls(["firing", "resolved"])
        return {
            "image": candidate,
            "migrations": sorted(expected - self.old),
            "deliveries": len(recovered),
        }

    def rollback(self):
        self.postgres("createdb", RESTORED)
        self.postgres("pg_restore", "--exit-on-error", "-d", RESTORED, data=self.backup)
        self.select_controller(release=True, database=RESTORED)
        restored = self.boot()
        assert restored == self.original
        assert self.versions(RESTORED) == self.old
        assert self.evidence(RESTORED) == self.before
        assert self.incident("http")["id"] == self.incident_id
        self.compose("stop", "controller")
        self.check_calls(["firing", "resolved"])
        return {
            "restored_incident": self.incident_id,
            "restored_deliveries": len(self.before),
        }

    def run(self):
        print(self.output, flush=True)
        success = False
        try:
            self.run_step("0.0.19 firing, stopped preflight and backup", self.prepare)
            self.run_step("candidate upgrade, recovery and restart", self.upgrade)
            self.run_step("0.0.19 restore and restart", self.rollback)
            success = True
        finally:
            self.select_controller()
            try:
                self.compose("logs", "--no-color", "--tail", "100")
                (self.output / "results.json").write_text(
                    json.dumps({"success": success, "steps": self.steps}, indent=2)
                )
            finally:
                self.compose("down", "--volumes", "--rmi", "local")
                self.log.close()


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Run without Python optimization to enable assertions")
    Upgrade().run()
