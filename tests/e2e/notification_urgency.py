#!/usr/bin/env python3
# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
"""Packaged source urgency through a generated consumer and two local receivers."""

import argparse
from contextlib import contextmanager
import json
import os
from pathlib import Path
import subprocess

from acceptance import Acceptance, ROOT

EXTRA = """
from mondek_runner import Urgency

target = Target("node:node-a/queue:sample", "Node A sample queue", "queue")

@check(
    id="services",
    interval_seconds=5,
    timeout_seconds=3,
    freshness_seconds=20,
    urgency=Urgency(crit="routine"),
    outputs=(
        Output("secondary", target=target),
        Output("urgent", target=target, urgency=Urgency(crit="immediate")),
        Output("override", target=target, urgency=Urgency(crit="immediate")),
    ),
)
def services(backlog: BacklogFile):
    verdict = crit if int(backlog.read()) >= 10 else ok
    for name in ("secondary", "urgent", "override"):
        yield verdict(name, name)
"""


def project(runner):
    source = "my-monitoring"
    health = {"kind": "health", "runner_id": runner, "source_id": source}
    return {
        "version": 1,
        "operator": {"recipient": "ops", "destination": "ops"},
        "recipients": [
            {
                "id": name,
                "fallback": name,
                "destinations": [name],
                "interrupting": [name],
            }
            for name in ("ops", "audit")
        ],
        "mappings": [
            {"id": "all", "recipient": "ops", "match": health},
            {
                "id": "one",
                "recipient": "audit",
                "match": health | {"check_key": "services", "output_key": "secondary"},
            },
            {
                "id": "loss",
                "recipient": "ops",
                "match": {"kind": "runner", "runner_id": runner},
            },
            {
                "id": "coverage",
                "recipient": "ops",
                "match": {"kind": "coverage", "coverage_source_id": source},
            },
        ],
        "overrides": [
            {
                "id": "quiet",
                "priority": 1,
                "source_id": source,
                "check_key": "services",
                "output_key": "override",
                "crit": "routine",
            }
        ],
        "batch_hosts": [
            {
                "host": "sample",
                "environment": "node-a",
                "target_kind": "queue",
                "target_key": "node:node-a/queue:sample",
            }
        ],
        "routes": [
            {
                "id": "collect",
                "priority": 1,
                "recipient": "ops",
                "destinations": ["ops"],
                "match": {"kind": "health", "urgency": "routine"},
                "batch": {"window_seconds": 12},
            },
            {
                "id": "page",
                "priority": 2,
                "recipient": "ops",
                "destinations": ["ops"],
                "match": {"kind": "health", "urgency": "immediate"},
            },
        ],
    }


def output(body, kind):
    assert body["kind"] == kind
    (contributor,) = body["contributors"]
    return contributor["output_key"]


class Urgency(Acceptance):
    def records(self):
        return self.request("/", fixture=True)

    def trial(self, wheel):
        env = self.output / "env"
        consumer = self.output / "consumer"
        python = env / "bin/python"
        runner = env / "bin/mondek-runner"

        def run(*args, cwd=self.output):
            return subprocess.check_output(
                args, cwd=cwd, env=self.env, stderr=self.log, timeout=120
            )

        run("uv", "venv", env)
        run("uv", "pip", "install", "--python", python, wheel)
        run(runner, "init", consumer)
        self.env["PYTHONPATH"] = str(consumer / "src")
        run(python, "-m", "unittest", "discover", "-s", "tests", cwd=consumer)
        module = consumer / "src/monitoring/app.py"
        # The generated binding replaces the decorator output, so backlog
        # must inherit the check preference even though the decorator pages.
        code = module.read_text().replace(
            'expected_keys=("backlog",),',
            'urgency=Urgency(crit="routine"), outputs=(Output("backlog", urgency=Urgency(crit="immediate")),),',
        )
        code = code.replace("    checks=[", "    checks=[services,")
        args = ["--consumer", "monitoring.app:app"]
        self.compose("up", "-d", "--wait", "controller")
        # Reuse the same journal so the legacy installation ID must survive.
        install = [
            "uv",
            "pip",
            "install",
            "--python",
            python,
            "--reinstall",
            "--no-deps",
        ]
        run(*install, "mondek==0.0.20")
        with self.observe(runner, args, consumer):
            self.eventually("legacy check active", lambda: self.ready(1))
            (publisher,) = self.snapshot()["runners"]
            runner_id = publisher["id"]
            self.legacy_preview(runner_id)

        run(*install, wheel)
        module.write_text(code.replace("@check(", EXTRA + "\n@check("))
        run(python, "-m", "unittest", "discover", "-s", "tests", cwd=consumer)
        run(runner, "validate", *args, cwd=consumer)
        assert json.loads(
            run(runner, "run", *args, "--all", "--results", cwd=consumer)
        )["complete"]
        with self.observe(runner, args, consumer):
            self.eventually("both checks active", lambda: self.ready(2))
            (publisher,) = self.snapshot()["runners"]
            assert publisher["id"] == runner_id
            return self.exercise(consumer)

    @contextmanager
    def observe(self, runner, args, consumer):
        with subprocess.Popen(
            [runner, *args, "--state-dir", self.output / "state"],
            cwd=consumer,
            env=self.env
            | {
                "MONDEK_CONTROLLER_URL": self.base,
                "MONDEK_BACKLOG_FILE": str(consumer / "sample-backlog.txt"),
            },
            stdout=self.log,
            stderr=self.log,
        ) as proc:
            try:
                yield
            finally:
                proc.terminate()
                try:
                    proc.wait(15)
                except subprocess.TimeoutExpired:
                    proc.kill()

    def legacy_preview(self, runner_id):
        manifest = project(runner_id)
        manifest["mappings"] = [
            m for m in manifest["mappings"] if m["recipient"] == "ops"
        ]
        manifest["recipients"] = manifest["recipients"][:1]
        manifest["overrides"][0].update(check_key="queue-backlog", output_key="backlog")
        preview = self.request(
            "/api/v1/notification-project/preview", {"manifest": manifest}
        )
        assert preview["valid"]
        (row,) = [r for r in preview["rows"] if r["selector"]["kind"] == "health"]
        assert row["source_urgency"]["current"] == {}
        (choice,) = [a["preference"] for a in row["actions"] if a["severity"] == "CRIT"]
        assert (
            choice["origin"] == "controller_override" and choice["urgency"] == "routine"
        )
        (self.output / "legacy-preview.json").write_text(json.dumps(preview, indent=2))

    def ready(self, count):
        rows = self.snapshot()["assignments"]
        return len(rows) == count and all(
            r["current"]["health"] == "OK"
            and r["current"]["knowledge"] == "fresh"
            and r["authorized_generation"]
            == r["desired_generation"]
            == r["current"]["generation"]
            for r in rows
        )

    def exercise(self, consumer):
        proposal = {"manifest": project(self.snapshot()["runners"][0]["id"])}
        path = "/api/v1/notification-project/"
        review = self.request(path + "preview", proposal)
        (self.output / "preview.json").write_text(json.dumps(review, indent=2))
        assert review["valid"], review.get("errors")
        origins = {
            (row["selector"]["output_key"], action["recipient"]): action["preference"][
                "origin"
            ]
            for row in review["rows"]
            if row["selector"]["kind"] == "health"
            for action in row["actions"]
            if action["severity"] == "CRIT"
        }
        assert origins == {
            ("backlog", "ops"): "source_check",
            ("secondary", "ops"): "source_check",
            ("secondary", "audit"): "source_check",
            ("override", "ops"): "controller_override",
            ("urgent", "ops"): "source_output",
        }, origins
        applied = self.request(
            path + "apply",
            proposal | {key: review[key] for key in ("revision", "review_token")},
        )
        assert applied["live"]
        deliveries = []
        for value, kind, direction in [
            ("12", "firing", "failure"),
            ("0", "resolved", "measured_recovery"),
        ]:
            sample = consumer / "sample-backlog.txt"
            tmp = sample.with_suffix(".tmp")
            tmp.write_text(value + "\n")
            tmp.replace(sample)
            start = len(deliveries) * 3
            self.eventually(
                "direct and grouped " + kind, lambda: len(self.records()) >= start + 3
            )
            records = self.records()[start:]
            assert len(records) == 3, records
            assert not any(
                key in json.dumps(records)
                for key in ("declarations", "source_check", "source_output", "quiet")
            )
            (burst,) = [
                body
                for receiver, body in records
                if receiver == "/ops" and body["kind"] == "routine_burst"
            ]
            assert burst["direction"] == direction and burst["count"] == 3
            assert len(burst["members"]) == 3
            assert {
                output(body, kind if kind == "firing" else direction)
                for body in burst["members"]
            } == {
                "backlog",
                "secondary",
                "override",
            }
            (urgent,) = [
                body
                for receiver, body in records
                if receiver == "/ops" and body["kind"] == kind
            ]
            (audit,) = [body for receiver, body in records if receiver == "/audit"]
            assert output(urgent, kind) == "urgent"
            assert output(audit, kind) == "secondary"
            if kind == "firing":
                assert urgent["urgency"] == "immediate"
                assert audit["urgency"] == "routine"
                assert all(body["urgency"] == "routine" for body in burst["members"])
            deliveries.append(
                {"direction": direction, "direct": 2, "grouped": burst["count"]}
            )
        return {"deliveries": deliveries}

    def rehearse(self, args):
        # Do not let an operator's local consumer or credentials reach this fixture.
        self.env = {
            k: v
            for k, v in os.environ.items()
            if not k.startswith(("MONDEK_", "PG", "COMPOSE_", "SMTP_", "PYTHON"))
        } | {
            "COMPOSE_DISABLE_ENV_FILE": "1",
            "MONDEK_PORT": self.env["MONDEK_PORT"],
            "MONDEK_FIXTURE_PORT": self.env["MONDEK_FIXTURE_PORT"],
            "PGPORT": self.env["PGPORT"],
            "URGENCY_CONTROLLER": args.image,
        }
        self.env["COMPOSE_FILE"] = os.pathsep.join(
            map(
                str,
                [
                    ROOT / "compose.yaml",
                    ROOT / "tests/e2e/fixtures/urgency.compose.yaml",
                ],
            )
        )
        success = False
        try:
            self.run_step("packaged urgency", lambda: self.trial(args.wheel.resolve()))
            success = True
        finally:
            self.finish(success)


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Urgency acceptance requires Python assertions enabled")
    parser = argparse.ArgumentParser()
    parser.add_argument("image")
    parser.add_argument("wheel", type=Path)
    Urgency().rehearse(parser.parse_args())
