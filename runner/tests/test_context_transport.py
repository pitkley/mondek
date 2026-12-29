# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
"""Context-enabled generations stay on their original wire path through replay."""

import asyncio
import json
import sqlite3
import tempfile
import unittest
from pathlib import Path

from source_fixtures import assignment

from mondek_runner.api import timestamp
from mondek_runner.config import validate
from mondek_runner.connection_diagnostics import ControllerHTTPError
from mondek_runner.runtime import CONTEXT_FEATURE, URGENCY_FEATURE, Runner
from mondek_runner.state import State, inspect

BASE = "https://local.invalid/api/v1/runner/"
CONTEXT = BASE + "observations/context-v1"
PLAIN = BASE + "observations"
INVENTORY = BASE + "inventory/context-v1"


def declared(generation=1):
    row = assignment(generation=generation, context_admitted=True)
    row["outputs"][0]["context"] = {
        "capacity_band": {
            "values": ["ample", "low"],
            "max_age_seconds": 300,
            "transitions": [["ample", "low"]],
        }
    }
    return row


class ContextTransport(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.directory = Path(tmp.name)
        self.state = State(self.directory)
        self.addCleanup(lambda: self.state.close())
        self.now = 0

    def restart(self):
        self.state.close()
        self.state = State(self.directory)

    def collect(self, config):
        report = self.state.allocate(config, 0, timestamp())
        report.update(
            complete=False, results=[], diagnostic="timeout", evaluated_at=timestamp()
        )
        self.state.complete(report)
        return report

    def runner(self, **kw):
        runner = Runner(
            self.state,
            "https://local.invalid",
            consumer="dummy:app",
            monotonic=lambda: self.now,
            **kw,
        )
        runner.registered.set()
        return runner

    def test_journal_upgrade_preserves_ordinary_bytes_and_assignment_order(self):
        first = self.collect(assignment())
        with self.state.db as db:
            before = db.execute("SELECT payload FROM spool").fetchone()[0]
            db.executescript("""
                DROP INDEX spool_lane;
                DROP INDEX spool_owner;
                ALTER TABLE spool DROP COLUMN assignment_id;
                ALTER TABLE spool DROP COLUMN context;
                DROP VIEW inflight;
                ALTER TABLE pending_runs RENAME TO inflight;
                ALTER TABLE inflight DROP COLUMN context;
            """)
        self.restart()
        self.assertEqual(self.state.batch(context=False), [first])
        self.assertEqual(
            self.state.db.execute("SELECT payload FROM spool").fetchone()[0], before
        )
        interrupted = self.state.allocate(declared(2), 0, timestamp())
        self.state.adopt(assignment(generation=3), 0)
        self.restart()
        last = self.collect(assignment(generation=3))
        self.assertEqual(self.state.batch(context=False), [first])
        self.assertEqual(self.state.batch(context=True), [])
        self.state.acknowledge([first["id"]])
        self.assertEqual(self.state.batch(context=False), [])
        (only,) = self.state.batch(context=True)
        self.assertEqual(only["id"], interrupted["id"])
        self.assertEqual(only["session_id"], interrupted["session_id"])
        self.assertFalse(only["complete"])
        self.state.acknowledge([only["id"]])
        self.assertEqual(self.state.batch(context=False), [last])

    def test_pre_context_boot_aborts_even_when_no_run_was_interrupted(self):
        report = self.collect(declared())
        self.state.close()
        try:
            with sqlite3.connect(self.directory / "runner.sqlite3") as legacy:
                legacy.execute(
                    "CREATE TABLE IF NOT EXISTS inflight("
                    "assignment_id TEXT PRIMARY KEY, payload TEXT NOT NULL)"
                )
                self.assertEqual(
                    legacy.execute("SELECT payload FROM inflight").fetchall(), []
                )
                # The last statement of the 0.0.21 boot transaction must fail,
                # rolling back the new session before ordinary uploads can start.
                with self.assertRaisesRegex(sqlite3.OperationalError, "inflight"):
                    with legacy:
                        legacy.execute(
                            "UPDATE metadata SET value='99' WHERE key='boot'"
                        )
                        legacy.execute("DELETE FROM inflight")
                self.assertEqual(inspect(self.directory)["boot"], 1)
            legacy.close()
        finally:
            self.state = State(self.directory)
        self.assertEqual(self.state.boot, 2)
        self.assertEqual(self.state.batch(context=True), [report])
        self.assertEqual(self.state.batch(context=False), [])

    def test_global_overflow_unblocks_next_generation(self):
        self.state.max_reports = 2
        self.collect(declared())
        next_generation = self.collect(assignment(generation=2))
        sibling = self.collect(assignment("http"))
        self.assertEqual(self.state.batch(context=True), [])
        self.assertEqual(self.state.batch(context=False), [next_generation, sibling])
        self.assertEqual(self.state.status()["dropped"], 1)

    async def test_declared_but_unusable_context_keeps_critical_and_dedicated_path(
        self,
    ):
        config = validate(declared())
        self.state.adopt(config, 0)
        self.restart()

        async def worker(*args, **kwargs):
            return {
                "complete": True,
                "diagnostic": None,
                "results": [
                    {
                        "key": "capacity",
                        "health": "CRIT",
                        "summary": "disk full",
                        "value": 1,
                        "source_at": None,
                        "context": {
                            "capacity_band": {
                                "value": "sensitive",
                                "valid_until": "2099-01-01T00:00:00Z",
                            }
                        },
                    }
                ],
            }

        runner = self.runner(worker=worker)
        cached = runner.active[config["id"]]
        await runner.collect(cached, self.state.allocate(cached, 0, timestamp()))
        (report,) = self.state.batch(context=True)
        self.assertTrue(report["complete"])
        self.assertEqual(report["results"][0]["health"], "CRIT")
        self.assertNotIn("sensitive", json.dumps(report))
        self.assertNotIn("context", report["results"][0])
        self.assertIn("Invalid output context", report["diagnostic"])
        self.assertEqual(self.state.batch(context=False), [])

    def test_invalid_assignment_context_never_replaces_accepted_membership(self):
        self.state.adopt(declared(), 0)
        invalid = declared(2)
        invalid["outputs"][0]["context"] = {}
        with self.assertRaises(ValueError):
            self.runner().reconcile(
                {
                    "assignments": [invalid],
                    "authorized": {},
                    "assignments_authoritative": True,
                }
            )
        self.assertEqual(self.state.assignments(), {declared()["id"]: declared()})

    async def test_inventory_requires_both_features_across_replacement(self):
        inventory = self.state.record_inventory(
            {
                "source_id": "demo",
                "source_revision": "a" * 64,
                "checks": [dict(declared(), urgency={"crit": "immediate"})],
            }
        )
        self.restart()
        calls = []
        features = [CONTEXT_FEATURE, URGENCY_FEATURE]

        def controller(url, payload, timeout):
            calls.append(url)
            if len(calls) == 1:
                raise ControllerHTTPError(url, 404, {})
            return {
                "inventory_revision": 1,
                "admitted_features": features[: len(calls) - 1],
            }

        runner = self.runner(transport=controller)
        runner._observe_urgency_support({"features": features})
        await runner._publish_inventory(inventory)
        self.assertIsNone(runner.inventory_sent_session)
        self.assertIn("context-v1", runner.inventory_publish_error)
        self.assertEqual(runner.inventory_retry_at, 30)
        self.now = 29
        await runner._publish_inventory(inventory)
        self.assertEqual(calls, [INVENTORY])
        runner._observe_urgency_support({"features": [URGENCY_FEATURE]})
        await runner._publish_inventory(inventory)
        self.assertIsNone(runner.inventory_sent_session)
        runner._observe_urgency_support({"features": features})
        await runner._publish_inventory(inventory)
        self.assertEqual(runner.inventory_sent_session, (self.state.session_id, 1))
        self.assertEqual(calls, [INVENTORY] * 3)

    async def test_refusal_isolates_assignment_and_lost_receipt_replays(self):
        first = self.collect(declared())
        last = self.collect(assignment(generation=2))
        calls = []

        def controller(url, payload, timeout):
            rows = payload["reports"]
            calls.append((url, rows))
            if len(calls) == 1:
                raise ControllerHTTPError(url, 404, {})
            reply = {
                "dispositions": [
                    {"id": r["id"], "disposition": "duplicate"} for r in rows
                ]
            }
            if len(calls) == 4:
                reply["admitted_features"] = [CONTEXT_FEATURE]
            return reply

        runner = self.runner(transport=controller)
        runner._observe_urgency_support({})
        ordinary = []

        async def pause(seconds):
            match len(calls):
                case 1:
                    self.assertEqual(runner.context_retry_at, 30)
                    self.assertEqual(runner.status()["context_hold"]["count"], 2)
                    self.assertEqual(
                        inspect(self.directory)["context_hold"]["oldest_at"],
                        first["started_at"],
                    )
                    ordinary.extend(self.collect(assignment("http")) for _ in range(32))
                    self.now = 29
                case 2:
                    self.assertEqual(self.state.batch(), [first, last])
                    self.now = 30
                case 3:
                    self.assertEqual(self.state.batch(), [first, last])
                    runner._observe_urgency_support({"features": [CONTEXT_FEATURE]})
                case 4:
                    self.assertNotIn("context_hold", runner.status())
                case 5:
                    runner.stopped.set()
                case _:
                    self.fail("unexpected upload count")

        runner.pause = pause
        await asyncio.wait_for(runner.upload(), 3)
        self.assertEqual(
            calls,
            [
                (CONTEXT, [first]),
                (PLAIN, ordinary),
                (CONTEXT, [first]),
                (CONTEXT, [first]),
                (PLAIN, [last]),
            ],
        )
        self.assertEqual(self.state.batch(), [])

    async def test_transient_failures_keep_normal_retry_cadence(self):
        inventory = self.state.record_inventory(
            {"source_id": "demo", "source_revision": "a" * 64, "checks": [declared()]}
        )
        for error in (
            ConnectionError("lost reply"),
            TimeoutError(),
            *(ControllerHTTPError(CONTEXT, code, {}) for code in (408, 429, 503)),
        ):
            with self.subTest(error=error):
                await self.assert_transient_retry(inventory, error)

    async def assert_transient_retry(self, inventory, error):
        self.now = 0
        first = self.collect(declared())
        calls = []

        def controller(url, payload, timeout):
            if url == INVENTORY:
                raise error
            (row,) = payload["reports"]
            calls.append((url, self.now, row["id"]))
            if len(calls) == 1:
                raise error
            return {
                "admitted_features": [CONTEXT_FEATURE],
                "dispositions": [{"id": row["id"], "disposition": "duplicate"}],
            }

        runner = self.runner(transport=controller)
        runner._observe_urgency_support({"features": [CONTEXT_FEATURE]})
        await runner._publish_inventory(inventory)
        self.assertEqual(runner.inventory_retry_at, 5)
        ordinary = []

        async def pause(seconds):
            if len(calls) == 1:
                self.assertEqual(runner.context_retry_at, 1)
                self.assertNotIn("gateway", runner.status()["context_hold"]["reason"])
                ordinary.append(self.collect(assignment("http")))
                self.now = 0.1
            elif len(calls) == 2:
                self.now = 1
            else:
                runner.stopped.set()

        runner.pause = pause
        await asyncio.wait_for(runner.upload(), 3)
        self.assertEqual(
            calls,
            [
                (CONTEXT, 0, first["id"]),
                (PLAIN, 0.1, ordinary[0]["id"]),
                (CONTEXT, 1, first["id"]),
            ],
        )
        self.assertEqual(self.state.batch(), [])
