# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
"""Real child processes prove CI lanes overlap and retain failure evidence."""

import json
import os
from pathlib import Path
import shlex
import sys
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from scripts import ci


class ConcurrentCITests(unittest.TestCase):
    def test_smoke_lanes_overlap_and_finish_other_suites_after_failure(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            for relative in ("scripts", "tests/e2e", "tests/browser", ".local/ci"):
                (root / relative).mkdir(parents=True)
            (root / ".local/ci/images.json").write_text(
                json.dumps(
                    {
                        f"{name}/Dockerfile": {"id": f"sha256:{name}"}
                        for name in ("controller", "runner")
                    }
                )
            )
            worker = """
from pathlib import Path
import sys, time
name = Path(__file__).stem
if name in {'acceptance', 'install'}:
    Path(name + '.started').touch()
    peer = 'install' if name == 'acceptance' else 'acceptance'
    deadline = time.monotonic() + 5
    while not Path(peer + '.started').exists():
        if time.monotonic() > deadline:
            raise RuntimeError('peer lane never started')
        time.sleep(0.01)
    Path(name + '.overlapped').touch()
print('output:' + name + ':' + ' '.join(sys.argv[1:]))
sys.exit(17 if name == 'acceptance' else 0)
"""
            for relative in (
                "scripts/runtime_licenses.py",
                "scripts/image_licenses.py",
                "tests/e2e/acceptance.py",
                "tests/e2e/install.py",
                "tests/e2e/gateway.py",
                "tests/browser/run.py",
            ):
                (root / relative).write_text(worker)
            with (
                patch.object(ci, "ROOT", root),
                patch.object(sys, "argv", ["ci.py", "packaged"]),
                patch.dict(os.environ, {"GITHUB_STEP_SUMMARY": str(root / "summary")}),
                self.assertRaisesRegex(SystemExit, "Real acceptance acceptance"),
            ):
                ci.main()
            self.assertTrue((root / "acceptance.overlapped").exists())
            self.assertTrue((root / "install.overlapped").exists())
            rows = json.loads((root / ".local/ci/packaged-timings.json").read_text())
            self.assertEqual(len(rows), 8)
            self.assertEqual(sum(row["returncode"] != 0 for row in rows), 1)
            self.assertEqual(len({row["log"] for row in rows}), 8)
            for row in rows:
                self.assertIn("output:", (root / row["log"]).read_text())
            self.assertIn("Browser lifecycle", [row["stage"] for row in rows])
            self.assertIn("| Fail |", (root / "summary").read_text())

    def run_native(self, failures="", compare=False):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            (root / "scripts").mkdir()
            argv = ["ci.py", "native"]
            if compare:
                argv += [
                    "--controller-processes",
                    "3",
                    "--seed",
                    "42123",
                    "--sha",
                    "revision",
                ]
                (root / "scripts/ci_partitions.py").write_text(
                    "import sys, runpy\n"
                    "assert sys.argv[1:] == ['3','--sha','revision','--seed','42123']\n"
                    "sys.argv[1] = 'test-controller'\n"
                    "runpy.run_path('scripts/worker.py')\n"
                )
            (root / "controller").mkdir()
            worker = root / "scripts/worker.py"
            worker.write_text("""
from pathlib import Path
import os, sys, time
root = Path(__file__).parent.parent
stage = sys.argv[1]
if stage == "compile":
    assert (root / "test-prepare.finished").exists()
    assert os.environ["MIX_ENV"] == "test"
    assert Path.cwd() == root / "controller"
elif stage in {"check", "test-controller"}:
    assert (root / "compile.finished").exists()
    (root / (stage + ".started")).touch()
    peer = "check" if stage == "test-controller" else "test-controller"
    deadline = time.monotonic() + 5
    while not (root / (peer + ".started")).exists():
        if time.monotonic() > deadline:
            raise RuntimeError("peer lane never started")
        time.sleep(0.01)
elif stage == "hex.audit":
    assert (root / "check.finished").exists()
elif stage == "test-python":
    assert (root / "hex.audit.finished").exists()
else:
    assert stage == "test-prepare"
(root / (stage + ".finished")).touch()
sys.exit(17 if stage in os.environ["FAIL_STAGES"].split() else 0)
""")
            for script in (root / "scripts/mondek", root / "mix"):
                script.write_text(
                    f'#!/bin/sh\nexec {shlex.quote(sys.executable)} {shlex.quote(str(worker))} "$1"\n'
                )
                script.chmod(0o755)
            with (
                patch.object(ci, "ROOT", root),
                patch.object(sys, "argv", argv),
                patch.dict(
                    os.environ,
                    {
                        "PATH": str(root) + os.pathsep + os.environ["PATH"],
                        "FAIL_STAGES": failures,
                        "GITHUB_STEP_SUMMARY": str(root / "summary"),
                    },
                ),
            ):
                if failures == "compile":
                    with self.assertRaises(subprocess.CalledProcessError):
                        ci.main()
                elif failures:
                    with self.assertRaisesRegex(SystemExit, "Failed suites"):
                        ci.main()
                else:
                    ci.main()
            rows = json.loads((root / ".local/ci/native-timings.json").read_text())
            return [(row["stage"], row["returncode"]) for row in rows]

    def test_native_compiles_before_overlapping_checks_with_controller(self):
        rows = self.run_native()
        self.assertEqual(len(rows), 6)
        self.assertEqual(
            [stage for stage, _ in rows[:2]],
            ["Prepare native tests", "Compile controller tests"],
        )
        self.assertTrue(all(code == 0 for _, code in rows))

    def test_comparison_keeps_both_complete_lanes_and_passes_fixed_seed(self):
        rows = self.run_native(compare=True)
        self.assertEqual(len(rows), 6)
        self.assertTrue(all(code == 0 for _, code in rows))

    def test_failed_compile_stops_both_lanes(self):
        self.assertEqual(
            self.run_native("compile"),
            [("Prepare native tests", 0), ("Compile controller tests", 17)],
        )

    def test_native_failure_in_either_lane_retains_all_results(self):
        for command, label in [
            ("check", "Code style, types and installed SDK"),
            ("test-controller", "Controller database tests"),
        ]:
            with self.subTest(command=command):
                rows = self.run_native(command)
                self.assertEqual(len(rows), 6)
                self.assertEqual(
                    [(stage, code) for stage, code in rows if code], [(label, 17)]
                )


if __name__ == "__main__":
    unittest.main()
