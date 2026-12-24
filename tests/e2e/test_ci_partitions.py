# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
"""Exercise the pilot orchestration with real subprocesses and synthetic reports."""

import asyncio
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

from scripts import ci_partitions as pilot


class PartitionTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        tests = self.root / "controller/test"
        tests.mkdir(parents=True)
        for i in range(1, 7):
            (tests / f"{i}_test.exs").touch()
        mix = self.root / "mix"
        mix.write_text(
            f"#!{sys.executable}\n"
            + """
import json, os, sys, time
from pathlib import Path
env = os.environ
path = Path(env["MONDEK_PARTITION_REPORT"])
count, index = map(int, path.stem.split("-"))
assert env["MONDEK_TEST_DATABASE"].endswith(f"_{count}_{index}")
assert env["PGHOST"] == "127.0.0.1" and env["PGPORT"] == "55433"
assert sys.argv[sys.argv.index("--seed")+1] == "123"
if count > 1:
    assert sys.argv[sys.argv.index("--partitions")+1] == str(count)
    assert env["MIX_TEST_PARTITION"] == str(index)
else:
    assert "MIX_TEST_PARTITION" not in env and "--partitions" not in sys.argv
path.with_suffix(".pid").write_text(str(os.getpid()))
mode = env["CASE"]
if mode == "hang":
    time.sleep(60)
if mode == "missing":
    sys.exit(0)
rows = [[f"test/{i}_test.exs","Module","test","passed"] for i in range(index,7,count)]
if mode == "drift" and count == 3:
    rows[0][2] = "different"
if mode == "duplicate":
    rows[0][0] = "shared"
path.write_text(json.dumps([] if mode == "empty" else rows))
if mode == "fail" and index == 1:
    sys.exit(17)
"""
        )
        mix.chmod(0o755)
        self.enterContext(patch.object(pilot, "ROOT", self.root))
        self.enterContext(
            patch.dict(
                os.environ,
                {
                    "PATH": str(self.root) + os.pathsep + os.environ["PATH"],
                    "MIX_TEST_PARTITION": "99",
                },
            )
        )
        os.environ.pop("DATABASE_URL", None)

    async def run_case(self, mode, order="231"):
        os.environ["CASE"] = mode
        await pilot.compare(order, 123, 55433, self.root / mode, sha="test-revision")

    async def test_pr_requires_full_file_coverage_without_a_serial_reference(self):
        await self.run_case("pr", "3")
        (self.root / "controller/test/forgotten_test.exs").touch()
        with self.assertRaisesRegex(ValueError, "forgotten_test.exs"):
            await self.run_case("partial", "3")

    async def test_complete_order_and_matching_suites(self):
        await self.run_case("success")
        summary = json.loads((self.root / "success/summary.json").read_text())
        self.assertEqual(summary["sha"], "test-revision")
        self.assertEqual(list(summary["variants"]), list("231"))
        for count, result in summary["variants"].items():
            self.assertEqual(result["counts"], {"passed": 6})
            self.assertEqual(len(result["workers"]), int(count))

    async def test_incomplete_or_different_work_cannot_pass(self):
        for mode, error in [
            ("missing", FileNotFoundError),
            ("empty", ValueError),
            ("duplicate", ValueError),
            ("drift", ValueError),
            ("fail", RuntimeError),
        ]:
            with self.subTest(mode=mode), self.assertRaises(error):
                await self.run_case(mode)
        self.assertTrue((self.root / "fail/2-2.json").exists())

    async def test_preflight_guards(self):
        with self.assertRaises(ValueError):
            await self.run_case("invalid", "112")
        os.environ["DATABASE_URL"] = "postgres://unexpected"
        with self.assertRaises(ValueError):
            await self.run_case("unsafe")
        self.assertFalse((self.root / "unsafe").exists())

    async def test_cancellation_reaps_processes(self):
        task = asyncio.create_task(self.run_case("hang"))
        try:
            async with asyncio.timeout(5):
                while len(list((self.root / "hang").glob("*.pid"))) != 2:
                    await asyncio.sleep(0.02)
        finally:
            task.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await task
        for path in (self.root / "hang").glob("*.pid"):
            with self.assertRaises(ProcessLookupError):
                os.kill(int(path.read_text()), 0)
