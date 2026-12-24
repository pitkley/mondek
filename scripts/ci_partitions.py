#!/usr/bin/env python3
# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
"""Run and verify isolated Mix test partitions on a shared precompiled build."""

import argparse
import asyncio
from collections import Counter
import itertools
import json
import os
from pathlib import Path
import secrets
import signal
import time

ROOT = Path(__file__).resolve().parents[1]
ORDERS = ["".join(order) for order in itertools.permutations("123")]


def inventory(reports):
    tests = Counter()
    files = set()
    for report in reports:
        rows = json.loads(report.read_text())
        if not isinstance(rows, list) or not any(row[3] == "passed" for row in rows):
            raise ValueError(f"No passing tests in {report}")
        owned = set()
        for file, module, name, status in rows:
            if file in files or status not in {"passed", "skipped", "excluded"}:
                raise ValueError(
                    f"Duplicate file or invalid result in {report}: {file}"
                )
            owned.add(file)
            tests[file, module, name, status] += 1
        files.update(owned)
    return tests


async def run_worker(output, env, count, index, seed, files):
    stem = f"{count}-{index}"
    report = output / f"{stem}.json"
    command = [
        "mix",
        "run",
        "--no-start",
        "--no-compile",
        "profiles/partition.exs",
        "--no-compile",
        "--seed",
        str(seed),
        "--formatter",
        "ExUnit.CLIFormatter",
        "--formatter",
        "Mondek.PartitionReport",
    ]
    if count > 1:
        command.extend(["--partitions", str(count)])
        env["MIX_TEST_PARTITION"] = str(index)
    env["MONDEK_PARTITION_REPORT"] = str(report)
    log = output / f"{stem}.log"
    start = time.monotonic()
    with log.open("x") as stream:
        process = await asyncio.create_subprocess_exec(
            *command,
            *files,
            cwd=ROOT / "controller",
            env=env,
            stdout=stream,
            stderr=asyncio.subprocess.STDOUT,
            start_new_session=True,
        )
        try:
            code = await process.wait()
        except asyncio.CancelledError:
            if process.returncode is None:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                await process.wait()
            raise
    seconds = round(time.monotonic() - start, 2)
    print(f"{stem} finished in {seconds}s with exit {code}", flush=True)
    return code, seconds, report


async def compare(order, seed, port, output, *, sha, files=()):
    if "DATABASE_URL" in os.environ:
        raise ValueError("Unset DATABASE_URL before running controller partitions")
    if order not in (*ORDERS, "1", "2", "3"):
        raise ValueError("Expected a single process count or all three in order")
    env = os.environ | {"PGHOST": "127.0.0.1", "PGPORT": str(port), "MIX_ENV": "test"}
    env.pop("MIX_TEST_PARTITION", None)
    prefix = "mondek_ci_" + secrets.token_hex(6)
    output.mkdir(parents=True, exist_ok=False)
    summary = {
        "order": order,
        "seed": seed,
        "sha": sha,
        "variants": {},
    }
    reference = None
    for count in map(int, order):
        started = time.monotonic()
        print(f"Starting {count} process(es), seed {seed}", flush=True)
        async with asyncio.TaskGroup() as group:
            workers = [
                group.create_task(
                    run_worker(
                        output,
                        env | {"MONDEK_TEST_DATABASE": f"{prefix}_{count}_{index}"},
                        count,
                        index,
                        seed,
                        files,
                    )
                )
                for index in range(1, count + 1)
            ]
        elapsed = round(time.monotonic() - started, 2)
        results = [worker.result() for worker in workers]
        failed = [report.stem for code, _, report in results if code]
        if failed:
            for stem in failed:
                print(f"Last output from partition {stem}", flush=True)
                print(
                    "\n".join(
                        (output / f"{stem}.log")
                        .read_text(errors="replace")
                        .splitlines()[-80:]
                    ),
                    flush=True,
                )
            raise RuntimeError(f"Failed partitions: {failed}. See logs in {output}")
        actual = inventory([report for _, _, report in results])
        if not files:
            controller = ROOT / "controller"
            expected = {
                str(p.relative_to(controller))
                for p in (controller / "test").rglob("*_test.exs")
            }
            reported = {key[0] for key in actual}
            if reported != expected:
                raise ValueError(
                    f"Controller file coverage mismatch: missing {sorted(expected - reported)}, unexpected {sorted(reported - expected)}"
                )
        if reference is None:
            reference = actual
        elif actual != reference:
            raise ValueError(
                f"Coverage mismatch for {count}: missing {(reference - actual).total()}, extra {(actual - reference).total()}"
            )
        times = [seconds for _, seconds, _ in results]
        counts = Counter()
        for key, n in actual.items():
            counts[key[-1]] += n
        result = {
            "wall_seconds": elapsed,
            "workers": times,
            "summed_seconds": round(sum(times), 2),
            "counts": counts,
        }
        summary["variants"][count] = result
        print(json.dumps(result), flush=True)
        (output / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")


async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("order", choices=[*ORDERS, "1", "2", "3"])
    parser.add_argument("--seed", type=int)
    parser.add_argument("--sha", required=True)
    args = parser.parse_args()
    if not args.sha:
        parser.error("Expected a source revision")
    task = asyncio.current_task()
    asyncio.get_running_loop().add_signal_handler(signal.SIGTERM, task.cancel)
    await compare(
        args.order,
        args.seed if args.seed is not None else 41000 + int(args.order),
        55433,
        ROOT / ".local/ci/partitions",
        sha=args.sha,
    )


if __name__ == "__main__":
    asyncio.run(main())
