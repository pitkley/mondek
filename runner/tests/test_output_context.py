# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
"""Output context declarations, worker boundary and shared v1 vectors."""

import json
import unittest
from dataclasses import replace
from itertools import permutations
from pathlib import Path
from unittest.mock import patch

from source_fixtures import assignment, worker_source

from mondek_runner import (
    App,
    Binding,
    ContextField,
    ContextValue,
    Environment,
    Output,
    Urgency,
    build_result,
    check,
    crit,
    defer,
    ok,
    unknown,
    warn,
)
from mondek_runner.bundle import canonical_check_metadata
from mondek_runner.output_context import (
    strip_invalid_context,
    validate_context_schema,
    validate_output_context,
)
from mondek_runner.worker import run

VECTORS = json.loads(
    (
        Path(__file__).resolve().parents[2] / "contracts/v1/output_context.json"
    ).read_text()
)
FIELD = ContextField(("verified", "unavailable"), 900, (("verified", "unavailable"),))
VALUE = ContextValue("verified", "2026-12-29T10:15:00Z")
REVISION = "a" * 64


def inventory(context=None, override=False):
    @check(
        id="backup",
        outputs=(Output("restore", context=context),),
        urgency=Urgency(crit="immediate"),
    )
    def backup():
        raise AssertionError("inventory should not execute a consumer")

    app = App(
        source_id="demo",
        environment=Environment("prod"),
        checks=[Binding(backup, outputs=(Output("restore"),) if override else ())],
    )
    checks = app.metadata(REVISION)
    return checks, app.coverage_metadata(checks)


class OutputContextTests(unittest.TestCase):
    def test_snapshot_identity_and_binding_replacement(self):
        declaration = {"restore_point": FIELD}
        checks, coverage = inventory(declaration)
        self.assertEqual(checks[0]["outputs"][0]["context"], VECTORS["schema"])
        self.assertEqual(checks[0]["urgency"], {"crit": "immediate"})
        self.assertEqual(canonical_check_metadata(checks, REVISION), checks)
        self.assertEqual(inventory(declaration, override=True), inventory())
        earlier, earlier_coverage = inventory()
        self.assertNotEqual(
            earlier[0]["definition_revision"], checks[0]["definition_revision"]
        )
        self.assertNotEqual(
            earlier_coverage["candidates"][0]["definition_revision"],
            coverage["candidates"][0]["definition_revision"],
        )
        self.assertNotIn("context", earlier[0]["outputs"][0])
        checks[0]["outputs"][0]["context"]["restore_point"]["max_age_seconds"] = 901
        revised = canonical_check_metadata(checks, REVISION)
        self.assertNotEqual(
            checks[0]["definition_revision"], revised[0]["definition_revision"]
        )

    def test_schema_validation_before_normalization(self):
        checks, _ = inventory()
        for value in [
            *VECTORS["invalid_schemas"],
            None,
            {},
            {"x": {}},
            {"code": {**VECTORS["schema"]["restore_point"], "max_age_seconds": 900.0}},
        ]:
            checks[0]["outputs"][0]["context"] = value
            with self.subTest(value=value), self.assertRaises(ValueError):
                canonical_check_metadata(checks, REVISION)
        with self.assertRaises(ValueError):
            Output("restore", context=VECTORS["schema"])
        for pairs in [(("a", "a"),), (("a", "b"), ("a", "b"))]:
            with self.assertRaises(ValueError):
                ContextField(("a", "b"), 30, pairs)

    def test_combined_schema_and_value_budgets(self):
        codes = tuple(f"code{i:028}" for i in range(16))
        field = ContextField(codes, 60, tuple(permutations(codes, 2)))
        with self.assertRaisesRegex(ValueError, "16384"):
            validate_output_context({"restore": {"key": field.to_dict()}})
        context = {
            code: ContextValue(code, "2026-12-29T10:15:00.123456Z")
            for code in codes[:8]
        }
        largest = ok("restore", "good", context=context).to_dict()["context"]
        self.assertLessEqual(len(json.dumps(largest, separators=(",", ":"))), 1024)

    def test_worker_wire_compatibility_and_builder(self):
        for helper in (ok, warn, crit, unknown):
            self.assertNotIn("context", helper("restore", "measured").to_dict())
            self.assertEqual(
                helper(
                    "restore", "measured", context={"restore_point": VALUE}
                ).to_dict()["context"],
                VECTORS["context"],
            )
        result = (
            build_result(
                "restore",
                ok_summary="ok",
                fail_summary="failed",
                context={"restore_point": VALUE},
            )
            .crit("failed")
            .finalize()
        )
        self.assertEqual(result.to_dict()["context"], VECTORS["context"])
        with self.assertRaises(ValueError):
            replace(
                defer("restore", "waiting", owner_check="other", owner_output="other"),
                context={"restore_point": VALUE},
            ).to_dict()

    def test_result_context_is_a_snapshot(self):
        values = {"restore_point": VALUE}
        direct = crit("restore", "failed", context=values)
        built = build_result(
            "restore", ok_summary="ok", fail_summary="failed", context=values
        ).finalize()
        values.clear()
        for result in (direct, built):
            self.assertEqual(result.to_dict()["context"], VECTORS["context"])
            with self.assertRaises(TypeError):
                result.context["restore_point"] = VALUE

    def test_shared_report_vectors_and_no_new_age_on_replay(self):
        validate_context_schema(VECTORS["schema"])
        outputs = [{"key": "restore", "context": VECTORS["schema"]}]
        for context in [
            VECTORS["context"],
            *VECTORS["invalid_contexts"],
            None,
            {},
            {
                "restore_point": {
                    "value": "verified",
                    "valid_until": "2026-12-29T10:01:00+00:00",
                }
            },
        ]:
            result = crit("restore", "failed", source_at=VECTORS["source_at"]).to_dict()
            result["context"] = context
            report = {"results": [result], "evaluated_at": "2026-12-29T12:00:00Z"}
            with self.subTest(context=context):
                self.assertEqual(
                    strip_invalid_context(report, outputs),
                    context != VECTORS["context"],
                )
                self.assertEqual("context" in result, context == VECTORS["context"])
                self.assertEqual(result["health"], "CRIT")
        result["source_at"] = None
        result["context"] = VECTORS["context"]
        self.assertTrue(strip_invalid_context(report, outputs))
        report["evaluated_at"] = VECTORS["source_at"]
        result["context"] = VECTORS["context"]
        self.assertFalse(strip_invalid_context(report, outputs))
        self.assertTrue(strip_invalid_context(report, []))


class WorkerTests(unittest.IsolatedAsyncioTestCase):
    async def test_invalid_context_does_not_hide_measured_critical(self):
        def probe(*, params):
            return crit(
                "capacity",
                "failed",
                context={"restore_point": ContextValue("bad private value", "invalid")},
            )

        config = assignment()
        config["outputs"][0]["context"] = VECTORS["schema"]
        frames = []
        with (
            worker_source(probe, config),
            patch("mondek_runner.worker.emit", side_effect=frames.append),
        ):
            await run(config, prepare=True)
            self.assertIn("context admission", frames.pop()["diagnostic"])
            config["context_admitted"] = True
            await run(config, prepare=True)
            self.assertTrue(frames.pop()["prepared"])
            await run(config)
        self.assertNotIn("private", json.dumps(frames))
        result = frames[0]["result"]
        self.assertTrue(frames[-1]["context_omitted"])
        self.assertEqual(result["health"], "CRIT")
        self.assertNotIn("context", result)
