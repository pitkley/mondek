# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
import asyncio
import importlib
import json
import subprocess
import sys
import tempfile
import threading
import unittest
from dataclasses import FrozenInstanceError
from hashlib import sha256
from pathlib import Path
from unittest.mock import patch

from mondek_runner import (
    App,
    Binding,
    Environment,
    Output,
    Placement,
    Target,
    Urgency,
    check,
)
from mondek_runner.authoring import canonical
from mondek_runner.bundle import (
    canonical_check_metadata,
    create_snapshot,
    load_snapshot,
    validate_loaded_app,
)
from mondek_runner.connection_diagnostics import ControllerHTTPError
from mondek_runner.runtime import Runner
from mondek_runner.state import State
from mondek_runner.transport import post_json

REV = "a" * 64


def inventory(urgency=None, output=None, *, replace=False, excluded=False):
    @check(
        id="probe",
        outputs=(Output("queue", urgency=output),),
        urgency=urgency,
        placement=Placement(requires=("logs",)) if excluded else None,
    )
    def probe():
        raise AssertionError("inventory must not execute a check")

    app = App(
        source_id="demo",
        environment=Environment("prod"),
        checks=[
            Binding(
                probe,
                target=Target("web", "Web"),
                outputs=(Output("queue"),) if replace else (),
            )
        ],
    )
    checks = app.metadata(REV)
    return checks, app.coverage_metadata(checks)


class UrgencyTests(unittest.TestCase):
    def test_legacy_identity(self):
        legacy = inventory()
        self.assertEqual(
            sha256(canonical(legacy)).hexdigest(),
            "c2735682d9680e636fdfc91c3a82974cadac9668ba9e1154a61ef05c6da747dc",
        )
        self.assertEqual(legacy, inventory(Urgency(), Urgency()))
        checks, _ = legacy
        custom = inventory()[0]
        custom[0]["urgency"] = {}
        custom[0]["outputs"][0]["urgency"] = {}
        self.assertEqual(canonical_check_metadata(custom, REV), checks)

    def test_sparse_preferences_and_replacement(self):
        base = Urgency(warn="routine", crit="routine")
        exception = Urgency(crit="immediate")
        checks, coverage = inventory(base, exception)
        self.assertEqual(checks[0]["urgency"], {"warn": "routine", "crit": "routine"})
        self.assertEqual(checks[0]["outputs"][0]["urgency"], {"crit": "immediate"})
        self.assertEqual(inventory(base, exception, replace=True), inventory(base))
        for other, scope in [inventory(base), inventory(None, exception)]:
            self.assertNotEqual(
                other[0]["definition_revision"], checks[0]["definition_revision"]
            )
            self.assertNotEqual(
                scope["candidates"][0]["definition_revision"],
                coverage["candidates"][0]["definition_revision"],
            )
            self.assertEqual(
                scope["candidates"][0]["outputs"], coverage["candidates"][0]["outputs"]
            )
        with self.assertRaises(FrozenInstanceError):
            base.crit = "immediate"

    def test_expanded_environments_and_excluded_coverage(self):
        @check(
            id="probe",
            environments=(Environment("east"), Environment("west")),
            expected_keys=("queue",),
            urgency=Urgency(crit="routine"),
        )
        def probe():
            pass

        app = App(source_id="demo", environment=Environment("east"), checks=[probe])
        rows = app.metadata(REV)
        manifest = {"inventory": {"source_revision": REV, "checks": rows}}
        self.assertEqual({row["environment"] for row in rows}, {"east", "west"})
        for row in rows:
            self.assertEqual(row["urgency"], {"crit": "routine"})
            self.assertNotIn("urgency", row["outputs"][0])
            validate_loaded_app(app, manifest, {}, REV, row["key"])
        probe.mondek_definition["urgency"] = Urgency(crit="immediate")
        with self.assertRaisesRegex(ValueError, "selected check differs"):
            validate_loaded_app(app, manifest, {}, REV, rows[0]["key"])
        checks, before = inventory(excluded=True)
        changed, after = inventory(Urgency(warn="routine"), excluded=True)
        self.assertEqual(checks, [])
        self.assertEqual(changed, [])
        self.assertNotEqual(
            before["candidates"][0]["definition_revision"],
            after["candidates"][0]["definition_revision"],
        )
        self.assertNotIn("urgency", after["candidates"][0])

    def test_strict_authoring_and_custom_metadata(self):
        for value in ["Routine", "unspecified", True, 1, {}, []]:
            with self.assertRaises(ValueError):
                Urgency(crit=value)
        with self.assertRaises(ValueError):
            Output("queue", urgency={"crit": "routine"})
        with self.assertRaises(ValueError):
            check(expected_keys=("queue",), urgency="routine")
        for raw in [
            None,
            False,
            [],
            {"warn": None},
            {"crit": "unspecified"},
            {"other": "routine"},
        ]:
            for nested in (True, False):
                checks = inventory()[0]
                row = checks[0]["outputs"][0] if nested else checks[0]
                row["urgency"] = raw
                with self.assertRaisesRegex(ValueError, "urgency"):
                    canonical_check_metadata(checks, REV)

    def test_declared_snapshot_reloads_in_full_and_per_check(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            module = "ordinary_urgency"
            (root / f"{module}.py").write_text("""
from mondek_runner import App, Environment, Output, Urgency, check

@check(id="probe", environments=(Environment("east"), Environment("west")),
       urgency=Urgency(warn="routine"),
       outputs=(Output("queue", urgency=Urgency(crit="immediate")),))
def probe(): pass

app=App(source_id="demo", environment=Environment("east"), checks=[probe])
""")
            self.addCleanup(sys.modules.pop, module, None)
            with (
                patch.object(sys, "path", [str(root), *sys.path]),
                patch.object(sys, "dont_write_bytecode", True),
            ):
                bundles = root / "bundles"
                accepted = create_snapshot(module + ":app", bundles)
                self.assertEqual(len(accepted["checks"]), 2)
                for key in [None, *(row["key"] for row in accepted["checks"])]:
                    sys.modules.pop(module, None)
                    _, restored = load_snapshot(
                        bundles, accepted["source_revision"], check_key=key
                    )
                    self.assertEqual(restored, accepted)

    def test_editing_one_declaration_revises_the_whole_source(self):
        module = "urgency_siblings"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            path = root / f"{module}.py"
            source = """
from mondek_runner import App, Environment, Urgency, check
@check(id="probe", expected_keys=("queue",))
def probe(): pass
@check(id="peer", expected_keys=("queue",))
def peer(): pass
app=App(source_id="demo", environment=Environment("prod"), checks=[probe,peer])
"""
            self.addCleanup(sys.modules.pop, module, None)
            with (
                patch.object(sys, "path", [str(root), *sys.path]),
                patch.object(sys, "dont_write_bytecode", True),
            ):
                path.write_text(source)
                first = create_snapshot(module + ":app", root / "bundles")
                sys.modules.pop(module, None)
                path.write_text(
                    source.replace(
                        'id="probe"', 'id="probe", urgency=Urgency(warn="routine")'
                    )
                )
                second = create_snapshot(module + ":app", root / "bundles")

            self.assertNotEqual(first["source_revision"], second["source_revision"])
            before = {row["key"]: dict(row) for row in first["checks"]}
            after = {row["key"]: dict(row) for row in second["checks"]}
            for key in ("probe", "peer"):
                self.assertNotEqual(
                    before[key].pop("definition_revision"),
                    after[key].pop("definition_revision"),
                )
            self.assertEqual(after["probe"].pop("urgency"), {"warn": "routine"})
            self.assertEqual(before, after)

    def test_snapshot_identity_and_spool(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            module = "urgency_fixture"
            (root / f"{module}.py").write_text("""
from mondek_runner import App, Binding, Environment, Target, check
@check(id="probe", expected_keys=("queue",))
def probe(): pass
class Consumer(App):
    def metadata(self, revision):
        checks=super().metadata(revision)
        if self.preference is not None:
            checks[0]["urgency"]=self.preference
        return checks
    preference=None
app=Consumer(source_id="demo", environment=Environment("prod"),
    checks=[Binding(probe,target=Target("web","Web"))])
""")
            self.addCleanup(sys.modules.pop, module, None)
            state = State(root / "state")
            try:
                with (
                    patch.object(sys, "path", [str(root), *sys.path]),
                    patch.object(sys, "dont_write_bytecode", True),
                ):

                    def snapshot():
                        return create_snapshot(module + ":app", root / "bundles")

                    app = importlib.import_module(module).app
                    first = snapshot()
                    state.record_inventory(first)
                    report = dict(
                        id="event",
                        assignment_id="probe",
                        sequence=1,
                        started_at="2026-01-01T00:00:00Z",
                    )
                    state.complete(report)
                    app.preference = {}
                    self.assertEqual(first, snapshot())
                    self.assertEqual(
                        state.record_inventory(first)["inventory_revision"], 1
                    )
                    app.preference = {"warn": "routine"}
                    changed = snapshot()
                    self.assertNotEqual(
                        changed["source_revision"], first["source_revision"]
                    )
                    self.assertEqual(
                        state.record_inventory(changed)["inventory_revision"], 2
                    )
                    for key in (None, "probe"):
                        _, restored = load_snapshot(
                            root / "bundles", changed["source_revision"], check_key=key
                        )
                        self.assertEqual(restored, changed)
                    self.assertEqual(state.batch(), [report])
            finally:
                state.close()


FEATURE = "notification_urgency_v1"
PATH = "http://local.invalid/api/v1/runner/inventory/urgency-v1"
RECEIPT = {"inventory_revision": 1, "admitted_features": [FEATURE]}
CONTROL = {"assignments": [], "authorized": {}, "assignments_authoritative": True}


class PublicationTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.directory = Path(directory.name)
        self.now = 0
        self.calls = []

    def runner(self, transport, check_level=None, output=None, excluded=False):
        checks, coverage = inventory(check_level, output, excluded=excluded)
        path = self.directory / str(len(self.calls))
        state = State(path)
        state.record_inventory(
            dict(
                source_id="demo", source_revision=REV, checks=checks, coverage=coverage
            )
        )
        state.close()
        restored = State(path)
        self.addCleanup(restored.close)
        runner = Runner(
            restored,
            "http://local.invalid",
            consumer="demo:app",
            transport=transport,
            monotonic=lambda: self.now,
        )
        runner.inventory_ready.set()
        return runner

    def test_startup_and_publication_diagnostics(self):
        runner = self.runner(None, Urgency(crit="routine"))
        runner.active = {"probe": {"source_revision": REV}}
        runner.blocked_revisions[REV] = "verification pending"
        self.assertNotIn("Collection stopped", runner.status().get("diagnostic", ""))
        runner.blocked_revisions[REV] = "SDK mismatch"
        self.assertIn(
            "Collection stopped for 1 check blocked", runner.status()["diagnostic"]
        )
        self.assertIn(
            "/inventory/urgency-v1",
            runner._inventory_failure(ControllerHTTPError(PATH, 403, {}), True),
        )
        self.assertIn(
            "4 MiB",
            runner._inventory_failure(
                ValueError("outgoing request exceeds payload cap"), True
            ),
        )

    async def test_first_post_before_control_and_legacy_compatibility(self):
        def controller(url, payload, timeout):
            self.calls.append(url)
            if url.endswith("/control"):
                return {**CONTROL, "features": [FEATURE]}
            return RECEIPT if url == PATH else {"inventory_revision": 1}

        for check_level, output, excluded, dedicated in [
            (Urgency(warn="routine"), None, False, True),
            (None, Urgency(crit="immediate"), False, True),
            (Urgency(crit="routine"), None, True, False),
            (Urgency(), None, False, False),
        ]:
            runner = self.runner(controller, check_level, output, excluded)
            task = asyncio.create_task(runner.control())
            try:
                await asyncio.wait_for(runner.registered.wait(), 3)
                expected = PATH if dedicated else PATH.removesuffix("/urgency-v1")
                self.assertEqual(
                    self.calls[-2:],
                    [expected, "http://local.invalid/api/v1/runner/control"],
                )
                self.assertEqual(
                    runner.inventory_sent_session, (runner.state.session_id, 1)
                )
                self.assertIsNone(runner.inventory_publish_error)
            finally:
                runner.stopped.set()
                await task

    async def test_unsupported_controller_keeps_polling_then_retries_on_upgrade(self):
        def controller(url, payload, timeout):
            self.calls.append(url)
            if url == PATH:
                if len(self.calls) == 1:
                    raise ControllerHTTPError(url, 404, {})
                return RECEIPT
            if len(self.calls) == 2:
                return CONTROL
            return {**CONTROL, "features": [FEATURE]}

        runner = self.runner(controller, Urgency(crit="immediate"))

        async def pause(seconds):
            if len(self.calls) == 2:
                self.assertIn("unsupported", runner.inventory_publish_error)
                self.assertEqual(runner.inventory_retry_at, 60)
                self.assertTrue(runner.registered.is_set())
                self.now = 30
            if len(self.calls) >= 5:
                runner.stopped.set()

        runner.pause = pause
        await asyncio.wait_for(runner.control(), 3)
        self.assertEqual(
            [url.split("/")[-1] for url in self.calls],
            ["urgency-v1", "control", "control", "urgency-v1", "control"],
        )
        self.assertIsNone(runner.inventory_publish_error)

    async def test_ambiguous_receipts_and_downgrade_never_use_plain_endpoint(self):
        for response in [
            {"inventory_revision": 1},
            {**RECEIPT, "inventory_revision": True},
            {**RECEIPT, "inventory_revision": 2},
            {**RECEIPT, "admitted_features": FEATURE},
            ControllerHTTPError(PATH, 403, {}),
            ControllerHTTPError(PATH, 404, {}),
            ControllerHTTPError(PATH, 405, {}),
            ControllerHTTPError(PATH, 413, {}),
            ControllerHTTPError(PATH, 409, {}),
            TimeoutError(),
        ]:

            def transport(url, payload, timeout, response=response):
                self.calls.append(url)
                if isinstance(response, Exception):
                    raise response
                return response

            runner = self.runner(transport, Urgency(warn="routine"))
            runner._observe_urgency_support({"features": [FEATURE]})
            await runner._publish_inventory(runner.inventory)
            self.assertIsNone(runner.inventory_sent_session)
            self.assertIn("urgency", runner.inventory_publish_error)
            if getattr(response, "code", None) in (403, 404):
                self.assertIn("gateway grants", runner.inventory_publish_error)
            self.assertEqual(self.calls[-1], PATH)

    async def test_changed_hint_republishes_once_and_fences_old_reply(self):
        posted = threading.Event()
        release = threading.Event()

        def transport(url, payload, timeout):
            self.calls.append(url)
            if len(self.calls) == 2:
                posted.set()
                release.wait(3)
            return RECEIPT

        runner = self.runner(transport, Urgency(crit="routine"))
        await runner._publish_inventory(runner.inventory)
        runner._observe_urgency_support({"features": [FEATURE]})
        await runner._publish_inventory(runner.inventory)
        self.assertEqual(self.calls, [PATH])
        runner._observe_urgency_support({})
        task = asyncio.create_task(runner._publish_inventory(runner.inventory))
        try:
            self.assertTrue(await asyncio.to_thread(posted.wait, 2))
            runner._observe_urgency_support({"features": [FEATURE]})
        finally:
            release.set()
            await task
        self.assertIsNone(runner.inventory_sent_session)
        await runner._publish_inventory(runner.inventory)
        self.assertEqual(self.calls, [PATH] * 3)
        self.assertEqual(runner.inventory_sent_session, (runner.state.session_id, 1))

    async def test_reconnect_rechecks_admission_and_preserves_spool(self):
        def transport(url, payload, timeout):
            self.calls.append(url.rsplit("/", 1)[1])
            if url == PATH:
                if len(self.calls) == 1:
                    return RECEIPT
                raise ControllerHTTPError(url, 404, {})
            if len(self.calls) == 3:
                raise TimeoutError()
            return {**CONTROL, "features": [FEATURE]}

        runner = self.runner(transport, Urgency(crit="immediate"))
        report = dict(
            id="event",
            assignment_id="probe",
            sequence=1,
            started_at="2026-01-01T00:00:00Z",
        )
        runner.state.complete(report)

        async def pause(seconds):
            if len(self.calls) >= 5:
                runner.stopped.set()

        runner.pause = pause
        await asyncio.wait_for(runner.control(), 3)
        self.assertEqual(
            self.calls, ["urgency-v1", "control", "control", "urgency-v1", "control"]
        )
        self.assertTrue(runner.registered.is_set())
        self.assertIsNone(runner.inventory_sent_session)
        self.assertIn("gateway grants", runner.inventory_publish_error)
        self.assertEqual(runner.state.batch(), [report])

    def test_inventory_body_limit(self):
        with patch(
            "mondek_runner.transport.subprocess.run",
            return_value=subprocess.CompletedProcess([], 0, b'{"response":{}}'),
        ) as send:
            size = 4 * 1024 * 1024 - len(json.dumps({"x": ""}, separators=(",", ":")))
            post_json(PATH, {"x": "x" * size}, 15)
            self.assertEqual(len(send.call_args.kwargs["input"]), 4 * 1024 * 1024)
            with self.assertRaisesRegex(ValueError, "payload cap"):
                post_json(PATH, {"x": "x" * (size + 1)}, 15)
            send.assert_called_once()
