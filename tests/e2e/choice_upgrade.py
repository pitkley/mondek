#!/usr/bin/env python3
# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
"""Migrate a real pending Immediate retry and open Routine window from 0.0.21."""

import json
import os
import subprocess
import sys
import time

from context_upgrade import OLD
from notification_upgrade import DATABASE, RESTORED, ROOT, Upgrade
from notification_urgency import EXTRA, Urgency, output, project


class PendingUpgrade(Upgrade, Urgency):
    def resolve_host_ports(self):
        def address(port):
            host, number = (
                self.compose("port", "target", port, capture=True)
                .strip()
                .rsplit(":", 1)
            )
            assert host == "127.0.0.1" and number.isdigit()
            return f"http://{host}:{number}"

        self.base, self.fixture = address("4000"), address("8080")

    def calls(self):
        return self.request("/", fixture=True)

    def history(self, database=DATABASE):
        return self.query(
            """
            SELECT json_agg(json_build_array(o.id,o.obligation_id,o.destination,
                     n.destination_identity,o.message_version) ORDER BY o.id)
            FROM occurrences o JOIN notification_obligations n ON o.obligation_id=n.id
            WHERE o.kind='firing'
        """,
            database,
        )

    def exercise_upgrade(self, image):
        self.env.update(
            COMPOSE_FILE=os.pathsep.join(
                map(
                    str,
                    (
                        ROOT / "compose.yaml",
                        ROOT / "tests/e2e/fixtures/urgency.compose.yaml",
                    ),
                )
            ),
            URGENCY_CONTROLLER=OLD,
            PYTHONPATH=str(self.output),
        )
        python = self.output / "env/bin/python"
        subprocess.run(["uv", "venv", python.parent.parent], check=True)
        subprocess.run(
            ["uv", "pip", "install", "--python", python, "--no-deps", "mondek==0.0.21"],
            check=True,
        )
        code = (
            EXTRA.replace("backlog: BacklogFile", "")
            .replace("int(backlog.read())", "int(Path('load').read_text())")
            .replace("freshness_seconds=20", "freshness_seconds=300")
        )
        (self.output / "checks.py").write_text(
            "from pathlib import Path\nfrom mondek_runner import App, Environment, Target, Output, check, crit, ok\n"
            + code
            + '\napp = App(source_id="my-monitoring", environment=Environment("node-a"), checks=[services])\n'
        )
        load = self.output / "load"
        load.write_text("0")
        original = self.boot()
        with self.observe(
            python.with_name("mondek-runner"), ["--consumer", "checks:app"], self.output
        ):
            self.eventually("healthy services", lambda: self.ready(1))
            manifest = project(self.snapshot()["runners"][0]["id"])
            manifest["routes"][0]["batch"]["window_seconds"] = 45
            path = "/api/v1/notification-project/"
            review = self.request(path + "preview", {"manifest": manifest})
            assert review["valid"], review.get("errors")
            assert self.request(
                path + "apply",
                {
                    "manifest": manifest,
                    "review_token": review["review_token"],
                    "revision": review["revision"],
                },
            )["live"]
            self.compose("exec", "-T", "target", "touch", "/tmp/reject-ops")
            load.write_text("12")
            self.eventually(
                "failed Immediate attempt and two waiting members",
                lambda: self.pending(),
            )
            self.compose("stop", "controller")
        assert self.pending()
        before = self.history()
        assert len(json.loads(before)) == 4
        failed = self.query(
            "SELECT id FROM attempts WHERE status='failed_or_ambiguous' ORDER BY id"
        )
        assert failed
        occurrence = self.query(
            "SELECT id::text FROM occurrences WHERE status='retrying'"
        )
        assert occurrence
        backup = self.postgres("pg_dump", "-Fc", DATABASE)
        self.postgres("createdb", RESTORED)
        self.postgres("pg_restore", "--exit-on-error", "-d", RESTORED, data=backup)
        assert self.pending(RESTORED) and self.history(RESTORED) == before
        assert (
            self.query(
                "SELECT id FROM attempts WHERE status='failed_or_ambiguous' ORDER BY id",
                RESTORED,
            )
            == failed
        )
        rejected = [body for dest, body in self.calls() if dest == "/ops"]
        assert rejected and all(output(body, "firing") == "urgent" for body in rejected)
        self.compose("exec", "-T", "target", "rm", "/tmp/reject-ops")
        self.env["URGENCY_CONTROLLER"] = image
        candidate = self.boot()
        assert original != candidate
        group = {
            "id": "delay",
            "routes": ["page"],
            "selectable": [],
            "alternatives": [
                {
                    "id": "wait",
                    "sends": [],
                    "omissions": [
                        {
                            "recipient": "ops",
                            "destination": "ops",
                            "disposition": "defer",
                            "seconds": 60,
                        }
                    ],
                }
            ],
        }
        preview = manifest | {"version": 2, "choice_groups": [group]}
        proposal = self.request(path + "preview", {"manifest": preview})
        assert proposal["valid"], proposal.get("errors")
        self.request(
            path + "apply",
            {
                "manifest": preview,
                "revision": proposal["revision"],
                "review_token": proposal["review_token"],
            },
            code=422,
        )
        self.eventually(
            "settled deliveries",
            lambda: (
                self.query(
                    "SELECT count(*) FROM occurrences WHERE kind='firing' AND status='delivered'"
                )
                == "4"
            ),
            timeout=120,
        )
        self.compose("stop", "controller")
        assert self.boot() == candidate
        time.sleep(2)
        assert self.history() == before
        assert (
            self.query(
                "SELECT id FROM attempts WHERE status='failed_or_ambiguous' ORDER BY id"
            )
            == failed
        )
        assert self.query("SELECT count(*) FROM notification_selections") == "0"
        calls = self.calls()
        (audit,) = [body for dest, body in calls if dest == "/audit"]
        assert output(audit, "firing") == "secondary"
        accepted = [body for dest, body in calls if dest == "/ops"][len(rejected) :]
        assert len(accepted) == 2, accepted
        (burst,) = [body for body in accepted if body["kind"] == "routine_burst"]
        assert burst["count"] == 2
        assert sorted(output(m, "firing") for m in burst["members"]) == [
            "override",
            "secondary",
        ]
        (urgent,) = [body for body in accepted if body["kind"] == "firing"]
        assert output(urgent, "firing") == "urgent"
        attempts = [
            call
            for call in self.request("/evidence", fixture=True)
            if call["path"] == "/ops" and call["body"]["kind"] == "firing"
        ]
        assert [call["status"] for call in attempts] == [503] * len(rejected) + [204]
        assert all(
            call["occurrence"] == occurrence and call["body"] == urgent
            for call in attempts
        )
        print(
            json.dumps(
                {
                    "rejected": len(rejected),
                    "delivered": 4,
                    "accepted_requests": 3,
                    "images": [original, candidate],
                }
            )
        )

    def pending(self, database=DATABASE):
        return (
            self.query(
                """
            SELECT (SELECT count(*) FROM occurrences WHERE status='retrying')=1 AND
              (SELECT count(*) FROM notification_window_members m JOIN notification_windows w
               ON w.id=m.window_id WHERE w.state='open' AND m.state='waiting')=2
        """,
                database,
            )
            == "t"
        )


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Assertions required")
    trial = PendingUpgrade()
    print(trial.output, flush=True)
    try:
        trial.exercise_upgrade(sys.argv[1])
    finally:
        trial.compose("down", "--volumes")
        trial.log.close()
