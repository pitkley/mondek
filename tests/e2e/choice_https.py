#!/usr/bin/env python3
# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
"""Run the public notification lifecycle against a packaged controller and local TLS advisor."""

import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from choice_upgrade import PendingUpgrade
from notification_urgency import EXTRA, project
from notification_upgrade import ROOT

API = "/api/v1/notification-project/"


def certificates(folder):
    def run(*args):
        subprocess.run(
            ["openssl", *args], cwd=folder, check=True, stderr=subprocess.DEVNULL
        )

    keys = ["-newkey", "rsa:2048", "-nodes", "-new"]
    run(
        "req",
        *keys,
        "-x509",
        "-days",
        "1",
        "-subj",
        "/CN=Disposable Advisor CA",
        "-keyout",
        "ca.key",
        "-out",
        "ca.pem",
    )
    run(
        "req",
        *keys,
        "-subj",
        "/CN=localhost",
        "-keyout",
        "server.key",
        "-out",
        "server.csr",
    )
    (folder / "ext").write_text(
        "subjectAltName=DNS:localhost\nextendedKeyUsage=serverAuth\n"
    )
    run(
        "x509",
        "-req",
        "-in",
        "server.csr",
        "-CA",
        "ca.pem",
        "-CAkey",
        "ca.key",
        "-CAcreateserial",
        "-days",
        "1",
        "-extfile",
        "ext",
        "-out",
        "server.pem",
    )
    (folder / "ca.key").unlink()
    (folder / "ca.pem").chmod(0o644)


class Trial(PendingUpgrade):
    def urgent_pages(self):
        return [
            (call["path"], call["status"], call["occurrence"])
            for call in self.request("/evidence", fixture=True)
            if any(
                c.get("output_key") == "urgent"
                for item in [call["body"], *call["body"].get("members", [])]
                for c in item.get("contributors", [])
            )
        ]

    def exercise(self, image, folder):
        certificates(folder)
        self.overlay.write_text(
            json.dumps(
                {
                    "services": {
                        "target": {
                            "volumes": [
                                f"{folder}:/tls:ro",
                                "./tests/e2e/fixtures/choice_provider.py:/advisor.py:ro",
                            ]
                        },
                        "controller": {
                            "volumes": [
                                f"{folder}/ca.pem:/etc/ssl/certs/ca-certificates.crt:ro"
                            ],
                            "environment": {
                                "MONDEK_NOTIFICATION_DECISIONS_CONFIG": "/private/advisor.json"
                            },
                        },
                    }
                }
            )
        )
        self.env.update(
            COMPOSE_FILE=os.pathsep.join(
                map(
                    str,
                    [
                        ROOT / "compose.yaml",
                        ROOT / "tests/e2e/fixtures/urgency.compose.yaml",
                        self.overlay,
                    ],
                )
            ),
            URGENCY_CONTROLLER=image,
            PYTHONPATH=str(self.output),
        )
        self.compose("up", "-d", "--wait", "target")
        self.compose("exec", "-T", "-d", "target", "python", "/advisor.py")
        candidate = self.boot()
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
        with self.observe(
            ROOT / "runner/.venv/bin/mondek-runner",
            ["--consumer", "checks:app"],
            self.output,
        ):
            self.eventually("healthy services", lambda: self.ready(1))
            manifest = project(self.snapshot()["runners"][0]["id"])
            omit = dict(recipient="ops", destination="ops", disposition="until_change")
            group = dict(
                id="reboot",
                provider="advisor",
                routes=["page"],
                selectable=[],
                alternatives=[dict(id="silent", sends=[], omissions=[omit])],
            )
            ordinary = manifest
            manifest = ordinary | dict(version=2, choice_groups=[group])
            review = self.request(API + "preview", dict(manifest=manifest))
            assert review["valid"], review["status"]
            assert self.request(
                API + "apply",
                dict(
                    manifest=manifest,
                    revision=review["revision"],
                    review_token=review["review_token"],
                ),
            )["live"]
            self.compose("stop", "controller")
            assert self.boot() == candidate
            self.eventually(
                "advisor loaded",
                lambda: (
                    self.request(API + "preview", dict(manifest=manifest))[
                        "delegated_work"
                    ]["provider"]
                    == "loaded"
                ),
            )
            load.write_text("12")
            [row] = self.eventually(
                "skipped page",
                lambda: self.request(API + "decisions", dict(filter="skipped"))[
                    "items"
                ],
                timeout=25,
            )
            assert row["outcome"] == "silent" and row["delivery"] is None
            self.compose("exec", "-T", "target", "rm", "/private/advisor.json")
            stop = self.request(API + "review-provider-withdrawal", {})
            self.request(
                API + "withdraw-provider", dict(review_token=stop["review_token"])
            )
            self.compose("stop", "controller")
            assert self.boot() == candidate
            preview = self.request(API + "preview", dict(manifest=ordinary))
            assert preview["delegated_work"]["provider"] == "unconfigured"
            assert self.urgent_pages() == []
            body = dict(omission=row["omission"])
            rescue = self.request(API + "review-send-now", body)
            body["review_token"] = rescue["review_token"]
            assert self.request(API + "send-now", body)["reserved"] == 1
            self.request(API + "send-now", body, code=409)
            [receipt] = self.eventually(
                "rescued delivery",
                lambda: self.request(API + "decisions", dict(filter="delivered"))[
                    "items"
                ],
            )
            assert receipt["destination"] == "ops"
            self.compose("stop", "controller")
            assert self.boot() == candidate
            time.sleep(2)
            calls = self.compose(
                "exec", "-T", "target", "cat", "/tmp/requests", capture=True
            ).splitlines()
            assert len(calls) == 1
            assert self.urgent_pages() == [("/ops", 204, receipt["notification"])]
            print(
                "One verified HTTPS decision, one rescued page, stale rescue rejected"
            )


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit("Expected local image and enabled assertions")
    trial = Trial()
    print(trial.output, flush=True)
    with tempfile.TemporaryDirectory() as tmp:
        try:
            trial.exercise(sys.argv[1], Path(tmp))
        finally:
            trial.compose("down", "--volumes")
            trial.log.close()
