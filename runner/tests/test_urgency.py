# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
import asyncio
import importlib
import sys
import tempfile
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
from mondek_runner.runtime import Runner
from mondek_runner.state import State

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


class PublicationTests(unittest.IsolatedAsyncioTestCase):
    async def test_cached_inventory_guard_preserves_control(self):
        for check_level, output, excluded, allowed in [
            (Urgency(warn="routine"), None, False, False),
            (None, Urgency(crit="immediate"), False, False),
            (Urgency(crit="routine"), None, True, True),
            (Urgency(), None, False, True),
        ]:
            checks, coverage = inventory(check_level, output, excluded=excluded)
            with tempfile.TemporaryDirectory() as directory:
                state = State(Path(directory))
                state.record_inventory(
                    dict(
                        source_id="demo",
                        source_revision=REV,
                        checks=checks,
                        coverage=coverage,
                    )
                )
                calls = []

                def controller(url, payload, timeout, calls=calls):
                    calls.append(url.rsplit("/", 1)[1])
                    if url.endswith("/inventory"):
                        return {"inventory_revision": 1}
                    return {
                        "assignments": [],
                        "authorized": {},
                        "assignments_authoritative": True,
                    }

                runner = Runner(
                    state,
                    "http://local.invalid",
                    consumer="demo:app",
                    transport=controller,
                )
                runner.inventory_ready.set()
                task = asyncio.create_task(runner.control())
                try:
                    await asyncio.wait_for(runner.registered.wait(), 3)
                    self.assertEqual(
                        calls[:2], ["inventory", "control"] if allowed else ["control"]
                    )
                    if not allowed:
                        self.assertIn("urgency", runner.inventory_publish_error)
                        self.assertIsNone(runner.inventory_sent_session)
                        self.assertNotIn("inventory", runner.connection_diagnostics)
                finally:
                    runner.stopped.set()
                    await task
                    state.close()
