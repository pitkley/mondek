#!/usr/bin/env python3
# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
"""Exercise installed SDKs against isolated pre-context and upgraded controllers."""

import asyncio
import json
from pathlib import Path
import shutil
import subprocess
import sys
from urllib.error import HTTPError

OLD = "ghcr.io/pitkley/mondek/controller@sha256:2808a5d9a5115e95ae91fef8a936b850af3cd58e68bff75e34c7364cf11037f0"
CHECK = """from datetime import datetime, timedelta, timezone
from mondek_runner import App, Environment, check, ok, Output, Urgency, ContextField, ContextValue
@check(id="probe",interval_seconds=2,timeout_seconds=2,freshness_seconds=8,
       outputs=(Output("health", context={"copy": ContextField(("verified",), 300)}),),
       urgency=Urgency(crit="routine"))
def probe():
    until = (datetime.now(timezone.utc) + timedelta(seconds=120)).strftime("%Y-%m-%dT%H:%M:%SZ")
    return ok("health", "measured", context={"copy": ContextValue("verified", until)})
@check(id="ordinary",expected_keys=("health",),interval_seconds=2,timeout_seconds=2,freshness_seconds=8)
def ordinary():
    return ok("health", "ordinary")
app=App(source_id="upgrade", environment=Environment("prod"),checks=[probe,ordinary])
"""


async def observer(origin, mode, old):
    from mondek_runner.runtime import Runner
    from mondek_runner.state import State
    from mondek_runner.transport import post_json

    state = State(Path("journal"))
    paths, refused, replies = [], [], []
    committed = []
    queued = state.batch(context=True) if mode in ("swap", "resume") else []
    legacy = mode in ("plain", "plain-drop", "plain-resume")
    if mode == "plain-resume":
        queued = state.batch()
    mixed = []
    inventory = "inventory/context-v1"
    observations = "observations/context-v1"

    def transport(url, data, timeout):
        path = url.split("/runner/")[-1]
        paths.append(path)
        # Keep the control plane on the new version and switch the write
        # endpoint after discovery to model a gateway cutover.
        if mode == "swap" and path in (inventory, observations):
            url = old + "/api/v1/runner/" + path
        try:
            response = post_json(url, data, timeout)
        except HTTPError as exc:
            refused.append((path, exc.code))
            raise
        if path == inventory:
            assert set(response["admitted_features"]) == {
                "notification_context_v1",
                "notification_urgency_v1",
            }
        if path == "observations" and not legacy:
            assert all(
                "context" not in result
                for report in data["reports"]
                for result in report["results"]
            )
            if (observations, 404) in refused:
                mixed.extend(
                    row
                    for row in response["dispositions"]
                    if row["disposition"] == "current"
                )
        elif path.startswith("observations"):
            if mode in ("drop", "plain-drop"):
                committed.extend(response["dispositions"])
                raise ConnectionError("controlled receipt loss")
            replies.extend(response["dispositions"])
        return response

    runner = Runner(state, origin, consumer="checks:app", transport=transport)
    if mode == "swap":
        control = post_json(
            origin + "/api/v1/runner/control",
            {
                "version": 1,
                "boot": state.boot,
                "installation_id": state.installation_id,
                "session_id": state.session_id,
                "features": ["notification_context_v1"],
                "status": runner.status(),
                "wait_seconds": 0,
                "prepared": {},
                "active": {},
            },
            8,
        )
        runner._observe_urgency_support(control)
        assert runner.context_supported
    task = asyncio.create_task(runner.run())
    try:
        async with asyncio.timeout(45):
            while not task.done():
                await asyncio.sleep(0.1)
                assert not runner.inventory_error, runner.inventory_error
                if (
                    mode == "refused"
                    and (inventory, 404) in refused
                    and runner.registered.is_set()
                ):
                    break
                if (
                    mode == "swap"
                    and runner.context_supported
                    and mixed
                    and (observations, 404) in refused
                    and (inventory, 404) in refused
                ):
                    assert queued and queued[0] == state.batch(context=True)[0]
                    assert runner.status()["context_hold"]["count"] >= 1
                    break
                if mode in ("drop", "plain-drop") and committed:
                    assert committed[0]["disposition"] == "current", committed
                    held = state.batch() if legacy else state.batch(context=True)
                    assert held[0]["id"] == committed[0]["id"]
                    break
                if mode in ("resume", "plain-resume") and replies:
                    assert queued and replies[0]["id"] == queued[0]["id"]
                    assert replies[0]["disposition"] == "duplicate", replies
                    assert replies[0]["original_disposition"] == "current"
                    break
                if mode == "plain" and replies:
                    assert replies[0]["disposition"] == "current"
                    break
            else:
                await task
                raise AssertionError("runner stopped")
        if not legacy:
            assert not {
                "inventory",
                "inventory/urgency-v1",
            }.intersection(paths), paths
        print(mode, paths, committed, replies, mixed, flush=True)
    finally:
        runner.stopped.set()
        await task
        state.close()


def run(image, wheel):
    from notification_upgrade import DATABASE, RESTORED, Upgrade
    from urgency_upgrade import CHECK as PLAIN

    old, candidate = Upgrade(), Upgrade()
    print(candidate.output, flush=True)
    python = candidate.output / "venv/bin/python"

    def install(package):
        subprocess.run(
            [
                "uv",
                "pip",
                "install",
                "--python",
                python,
                "--no-deps",
                "--reinstall",
                package,
            ],
            check=True,
        )

    def exercise(server, mode, name):
        directory = candidate.output / name
        directory.mkdir(exist_ok=True)
        code = PLAIN.format(extra="", options="") if mode.startswith("plain") else CHECK
        (directory / "checks.py").write_text(code)
        subprocess.run(
            [python, Path(__file__).resolve(), "observer", server.base, mode, old.base],
            cwd=directory,
            env={**candidate.env, "PYTHONPATH": str(directory)},
            check=True,
            timeout=65,
        )

    def boot(server, tag, database=DATABASE):
        server.overlay.write_text(
            json.dumps(
                {
                    "services": {
                        "controller": {
                            "image": tag,
                            "environment": {"PGDATABASE": database},
                        }
                    }
                }
            )
        )
        server.steps.append(server.boot())

    try:
        subprocess.run(["uv", "venv", python.parent.parent], check=True)
        for server in (old, candidate):
            server.compose("build", "target")
            boot(server, OLD)
        install("mondek==0.0.21")
        exercise(candidate, "plain-drop", "legacy")
        candidate.compose("stop", "controller")
        boot(candidate, image)
        exercise(candidate, "plain-resume", "legacy")
        install(Path(wheel).resolve(strict=True))
        exercise(old, "plain", "plain")
        exercise(old, "refused", "cold")
        exercise(candidate, "drop", "context")
        candidate.compose("stop", "controller")
        backup = candidate.postgres("pg_dump", "-Fc", DATABASE)
        shutil.copytree(candidate.output / "context", candidate.output / "restored")
        boot(candidate, image)
        assert candidate.steps[-1] == candidate.steps[-2] != candidate.steps[0]
        install("mondek==0.0.21")
        downgrade = subprocess.run(
            [
                python,
                "-I",
                "-c",
                "from mondek_runner.state import State; State('journal')",
            ],
            cwd=candidate.output / "context",
            capture_output=True,
            text=True,
            timeout=15,
        )
        assert downgrade.returncode and "cannot modify inflight" in downgrade.stderr, (
            downgrade
        )
        install(Path(wheel).resolve(strict=True))
        exercise(candidate, "swap", "context")
        exercise(candidate, "resume", "context")
        assert (
            int(
                candidate.query(
                    "SELECT count(*) FROM observations WHERE payload #>> '{results,0,context,copy,value}'='verified' AND disposition='current'"
                )
            )
            >= 1
        )
        candidate.compose("stop", "controller")
        candidate.postgres("createdb", RESTORED)
        candidate.postgres("pg_restore", "--exit-on-error", "-d", RESTORED, data=backup)
        boot(candidate, image, RESTORED)
        boots = "SELECT sum(boot) FROM runners"
        original_boots = candidate.query(boots)
        restored_boots = int(candidate.query(boots, RESTORED))
        exercise(candidate, "resume", "restored")
        assert int(candidate.query(boots, RESTORED)) == restored_boots + 1
        assert candidate.query(boots) == original_boots
        for db in (DATABASE, RESTORED):
            assert (
                candidate.query(
                    "SELECT (SELECT count(*) FROM notification_provider_publications) + "
                    "(SELECT count(*) FROM notification_selections)",
                    db,
                )
                == "0"
            )
        (candidate.output / "results.json").write_text(
            json.dumps({"images": candidate.steps, "success": True})
        )
    finally:
        for server in (old, candidate):
            server.compose("down", "--volumes", "--rmi", "local")
            server.log.close()


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Assertions required")
    if sys.argv[1] == "observer":
        asyncio.run(observer(*sys.argv[2:]))
    else:
        run(*sys.argv[1:])
