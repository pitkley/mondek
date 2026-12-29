# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
"""Installed-wheel observer for urgency_upgrade.py. All HTTP calls use real transport."""

import asyncio
import json
from pathlib import Path
import sys
from urllib.error import HTTPError

import mondek_runner
from mondek_runner.runtime import Runner
from mondek_runner.state import State
from mondek_runner.transport import post_json


async def swap(runner, state):
    from mondek_runner.bundle import snapshot

    runner.inventory = state.record_inventory(
        await snapshot("checks:app", runner.bundle_dir)
    )

    def control():
        reply = post_json(
            runner.controller_url + "/api/v1/runner/control",
            {
                "version": 1,
                "installation_id": state.installation_id,
                "session_id": state.session_id,
                "boot": state.boot,
                "status": runner.status(),
                "prepared": {},
                "active": {},
                "wait_seconds": 0,
            },
            8,
        )
        runner._observe_urgency_support(reply)

    control()
    assert runner.urgency_supported
    Path("supported").touch()
    # Parent restores the release behind the same gateway before our POST.
    assert input() == "restored"
    await runner._publish_inventory(runner.inventory)
    assert runner.inventory_publish_error and runner.inventory_sent_session is None
    control()
    assert not runner.urgency_supported


async def observe(url, directory, mode, version):
    assert hasattr(mondek_runner, "Urgency") == (version == "candidate")
    state = State(directory)
    requests = []
    replies = []
    refusals = []
    controls = []
    dropped = False
    queued = [r["id"] for r in state.batch()]

    def transport(endpoint, payload, timeout):
        nonlocal dropped
        path = endpoint.split("/runner/")[-1]
        requests.append(path)
        if path == "observations" and mode == "queue" and replies:
            raise ConnectionError("controlled outage")
        try:
            response = post_json(endpoint, payload, timeout)
        except HTTPError as error:
            if path == "inventory/urgency-v1":
                refusals.append(error.code)
            raise
        if path == "control":
            controls.append(response.get("features", []))
        if path == "inventory/urgency-v1" and mode == "lost" and not dropped:
            dropped = True
            raise ConnectionError("controlled receipt loss")
        if path == "observations":
            replies.extend(response["dispositions"])
        return response

    runner = Runner(state, url, consumer="checks:app", transport=transport)
    if mode == "swap":
        try:
            await swap(runner, state)
            assert requests == ["inventory/urgency-v1"]
            assert refusals == [404], refusals
        finally:
            state.close()
        return
    task = asyncio.create_task(runner.run())
    try:
        async with asyncio.timeout(45):
            while not task.done():
                await asyncio.sleep(0.1)
                if runner.inventory_error:
                    raise AssertionError(runner.inventory_error)
                if not runner.registered.is_set():
                    continue
                if mode == "refused":
                    if (
                        runner.inventory_publish_error
                        and len(controls) >= (7 if queued else 2)
                        and not state.batch()
                    ):
                        if queued:
                            assert (
                                "Collection stopped for 1 check"
                                in runner.status()["diagnostic"]
                            )
                        assert {r["id"] for r in replies} == set(queued)
                        assert set(refusals) == {404}, refusals
                        assert "inventory" not in requests
                        assert "inventory/urgency-v1" in requests
                        assert runner.inventory_sent_session is None
                        break
                elif mode == "queue":
                    if (
                        state.batch()
                        and replies
                        and requests.count("observations") >= 2
                    ):
                        assert replies[0]["disposition"] == "current"
                        break
                elif runner.inventory_sent_session and any(
                    x["disposition"] == "current" for x in replies
                ):
                    if mode == "lost":
                        assert dropped and requests.count("inventory/urgency-v1") >= 2
                    break
            else:
                await task
                raise AssertionError("runner stopped")
        if mode in ("declared", "lost"):
            assert "inventory" not in requests and "inventory/urgency-v1" in requests
        assert all(
            any(
                r["id"] == key
                and r["disposition"] in ("current", "historical", "duplicate")
                for r in replies
            )
            for key in queued
        )
        result = dict(
            installation=state.installation_id,
            revision=runner.inventory["inventory_revision"],
            queued=queued,
            requests=requests,
            replies=replies,
            blocked=len(runner.blocked_revisions),
        )
        Path("receipt.json").write_text(json.dumps(result))
    finally:
        runner.stopped.set()
        await task
        state.close()


if __name__ == "__main__":
    asyncio.run(observe(*sys.argv[1:]))
