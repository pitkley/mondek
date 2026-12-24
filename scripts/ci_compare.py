#!/usr/bin/env python3
# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
"""Time the complete native path on disposable GitHub runners only."""

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import time

if __package__:
    from .ci_partitions import ORDERS, inventory
else:
    from ci_partitions import ORDERS, inventory

CACHE_PATHS = (
    "controller/deps",
    "controller/_build",
    ".devenv/profiles/ci/state/mix",
    ".devenv/profiles/ci/state/hex",
    ".devenv/profiles/ci/state/uv-cache",
)


def prepare(root, work, sha, warm):
    subprocess.run(
        ["git", "clone", "--quiet", "--local", "--no-checkout", str(root), str(work)],
        check=True,
    )
    subprocess.run(
        ["git", "checkout", "--quiet", "--detach", sha], cwd=work, check=True
    )
    if warm:
        for path in CACHE_PATHS:
            shutil.copytree(root / path, work / path, symlinks=True)


def measure(work, count, seed, sha, evidence):
    cmd = [
        "devenv",
        "--profile",
        "ci",
        "shell",
        "--",
        "python3",
        "scripts/ci.py",
        "native",
        "--controller-processes",
        count,
        "--seed",
        str(seed),
        "--sha",
        sha,
    ]
    with (evidence / "vmstat.log").open("w") as log:
        monitor = subprocess.Popen(["vmstat", "-w", "5"], stdout=log)
        try:
            start = time.monotonic()
            subprocess.run(cmd, cwd=work, check=True)
            return round(time.monotonic() - start, 2)
        finally:
            monitor.terminate()
            monitor.wait()
            if (work / ".local/ci").is_dir():
                shutil.copytree(work / ".local/ci", evidence, dirs_exist_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("order", choices=ORDERS)
    parser.add_argument("cache", choices=["cold", "warm"])
    args = parser.parse_args()
    if (
        os.getenv("RUNNER_ENVIRONMENT") != "github-hosted"
        or os.getenv("GITHUB_EVENT_NAME") != "workflow_dispatch"
    ):
        parser.error("Use a manual comparison on a GitHub-hosted runner")
    sha = os.environ["GITHUB_SHA"]
    seed = 42000 + int(args.order)
    root = Path.cwd()
    output = root / ".local/comparison"
    summary = {
        "sha": sha,
        "seed": seed,
        "cache": args.cache,
        "order": args.order,
        "seconds": {},
    }
    reference = None
    for count in args.order:
        work = Path(os.environ["RUNNER_TEMP"]) / f"native-{count}"
        evidence = output / count
        evidence.mkdir(parents=True)
        prepare(root, work, sha, args.cache == "warm")
        try:
            seconds = measure(work, count, seed, sha, evidence)
        finally:
            subprocess.run(
                [
                    "docker",
                    "compose",
                    "-p",
                    "mondek-tests",
                    "down",
                    "--volumes",
                    "--remove-orphans",
                ],
                cwd=work,
                check=True,
            )
        reports = [
            evidence / "partitions" / f"{count}-{i}.json"
            for i in range(1, int(count) + 1)
        ]
        actual = inventory(reports)
        if reference is not None and actual != reference:
            raise ValueError(f"Different controller coverage with {count} processes")
        reference = actual
        summary["seconds"][count] = seconds
        print(json.dumps(summary), flush=True)
        (output / "comparison.json").write_text(json.dumps(summary, indent=2) + "\n")


if __name__ == "__main__":
    main()
