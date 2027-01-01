#!/usr/bin/env python3
# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
"""Repeat direct workloads while another VM exercises installed choices on the same PostgreSQL server."""

from concurrent.futures import ThreadPoolExecutor
from itertools import count
import json
from math import ceil, isfinite
import os
from pathlib import Path
import subprocess
import sys
import threading
import time

CONTROLLER = Path(__file__).resolve().parents[2] / "controller"
MODES = {"enabled": "reply:accepted", "stalled": "excess:0", "saturated": "excess:10"}


def run(log, args, **env):
    with log.open("x") as output:
        return subprocess.run(
            ["mix", *args.split()],
            cwd=CONTROLLER,
            env=os.environ | {"MIX_ENV": "test"} | env,
            stdout=output,
            stderr=subprocess.STDOUT,
        ).returncode


def evaluate(name, path):
    lines = path.read_text().splitlines()

    def records(tag, count):
        rows = [
            json.loads(line.lstrip(".").removeprefix(tag + " "))
            for line in lines
            if line.lstrip(".").startswith(tag + " ")
        ]
        if len(rows) != count:
            raise ValueError(f"{path}: expected {count} {tag} samples")
        return rows

    if name == "inventory":
        rows = records("MEASURE", 35)
        misses = []
        for key, field, limit in [
            ("apply", "ms", 450),
            ("apply", "locked_ms", 200),
            ("scan", "ms", 250),
            ("shared-500", "ms", 100),
            ("shared-500", "queries", 20),
        ]:
            values = [r[field] for r in rows if r["name"] == key]
            if len(values) != 7 or max(values) > limit:
                misses.append(f"{key}.{field}")
        for key in ("shared-50", "shared-500"):
            if [r["queries"] for r in rows if r["name"] == key] != [
                r["queries"] for r in rows if r["name"] == "shared-1"
            ]:
                misses.append("query growth")
                break
        return misses
    if name == "expiry":
        rows = records("EXPIRY", 50)
        misses = []
        for mode, field, p95, peak in [
            ("serialized", "admission_ms", 180, 250),
            ("overlap", "admission_ms", 325, 450),
            ("overlap", "assignment_query_ms", 175, None),
            ("many", "admission_ms", None, 450),
            ("many", "assignment_query_ms", None, 250),
            ("serialized", "scan_ms", 200, 300),
            ("overlap", "scan_ms", 200, 300),
            ("serialized", "queries", None, 29),
            ("overlap", "queries", None, 29),
        ]:
            subset = [r for r in rows if r["mode"] == mode and r["iteration"]]
            count = 7 if mode == "many" else 20
            if sorted(r["iteration"] for r in subset) != list(range(1, count + 1)):
                raise ValueError(f"{path}: missing or repeated {mode} iteration")
            values = sorted(r[field] for r in subset)
            if (peak is not None and values[-1] > peak) or (
                p95 is not None and values[ceil(0.95 * count) - 1] > p95
            ):
                misses.append(f"{mode}.{field}")
        return misses
    if name == "mass_expiry":
        return [
            f"mass wave {r['trial']}"
            for r in records("MASS", 3)
            if r["elapsed_ms"] > 10000
            or r["requests"] * 1000 < 9 * r["elapsed_ms"]
            or r["errors"]
            or r["p95_latency_ms"] >= 50
            or r["p95_checkout_ms"] >= 5
        ]
    if name != "routine":
        raise ValueError(name)
    result = json.loads(lines[-1])
    misses = list(result["issues"])
    for label, failed in {
        "page": len(result["samples"]) != 10
        or max(s["call_ms"] for s in result["samples"]) > 250,
        "collection": result["routine_calls"] != 100
        or result["routine_messages"] != 1000
        or result["group_size"] != 10
        or result["windows"]["members"] != 1000
        or result["windows"]["missed"]
        or result["direct"]
        or result["invalid_members"],
        "join": result["windows"]["max_join_ms"] > 25_000,
        "settlement": result["windows"]["max_receipt_to_settle_ms"] > 3000,
        "drain": result["elapsed_ms"] > 45_000,
        "ingestion": result["continued"]["errors"]
        or result["continued"]["p95_latency_ms"] >= 50,
        "checkout": max(
            result["database"]["p95_checkout_ms"],
            result["continued"]["p95_checkout_ms"],
        )
        >= 5,
        "timeouts": result["database"]["lock_or_statement_timeouts"] > 1,
    }.items():
        if failed and label not in misses:
            misses.append(label)
    return misses


def companion_timings(folder, mode):
    """Include complete batches, even waves outside the direct workload clocks."""
    series = {}
    worst_batch = {}
    paths = list(folder.glob("load-*"))
    if not paths:
        raise ValueError(f"{folder}: missing companion logs")

    def record(name, values, count):
        if len(values) != count or not all(isfinite(x) and x >= 0 for x in values):
            raise ValueError(f"{path}: invalid {name} samples")
        batch.setdefault(name, []).extend(values)

    for path in paths:
        batch = {}
        waves = []
        for line in path.read_text().splitlines():
            tag, _, body = line.lstrip(".").partition(" ")
            if tag not in ("REPLY", "DISPATCH"):
                continue
            row = json.loads(body)
            waves.append(row["wave"])
            if mode == "enabled":
                if tag != "REPLY" or row["reply"] != "accepted":
                    raise ValueError(f"{path}: expected accepted choices")
                record("page", row["lag_ms"], 7)
                record("silence", row["silence_ms"], 1)
            else:
                excess = 10 if mode == "saturated" else 0
                if tag != "DISPATCH" or row["excess"] != excess:
                    raise ValueError(f"{path}: expected {excess} excess choices")
                record("started", row["lag_ms"]["started"], 8)
                record("queued", row["lag_ms"]["queued"], 32)
                if excess:
                    record("refused", row["refusal_ms"], excess)
        if sorted(waves) != list(range(1, 11)):
            raise ValueError(f"{path}: missing or repeated companion waves")

        for name, values in batch.items():
            series.setdefault(name, []).extend(values)
            p95 = sorted(values)[ceil(0.95 * len(values)) - 1]
            worst_batch[name] = max(worst_batch.get(name, 0), p95)

    result = {}
    for name, values in series.items():
        values.sort()
        p50, p95, peak = (values[ceil(p * len(values)) - 1] for p in (0.50, 0.95, 1))
        result[name] = dict(
            count=len(values),
            p50=p50,
            p95=p95,
            max=peak,
            worst_batch_p95=worst_batch[name],
            passed=worst_batch[name] <= 250 and p95 <= 250 and peak <= 500,
        )
    return result


def compare(root, mode):
    folder = root / mode
    folder.mkdir()
    ready = threading.Event()
    stop = threading.Event()
    completed = []
    failures = []

    def load():
        for batch in count(1):
            if stop.is_set():
                break
            start = len(completed)
            with (folder / f"load-{batch}").open("x") as log:
                with subprocess.Popen(
                    [
                        "mix",
                        "test",
                        "profiles/notification_dispatch_test.exs",
                        "--seed",
                        "0",
                        "--only",
                        MODES[mode],
                    ],
                    cwd=CONTROLLER,
                    env=os.environ
                    | dict(
                        MIX_ENV="test",
                        MONDEK_TEST_DATABASE="mondek_dispatch_profile90",
                        MONDEK_DISPATCH_INSTALLED="1",
                        MONDEK_DISPATCH_WAVES="10",
                    ),
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    text=True,
                ) as proc:
                    for line in proc.stdout:
                        log.write(line)
                        if line.lstrip(".").startswith(("REPLY ", "DISPATCH ")):
                            completed.append(time.monotonic())
                            ready.set()
                if proc.returncode or len(completed) - start != 10:
                    failures.append(log.name)
                if len(completed) == start:
                    raise RuntimeError(f"No dispatch samples in {log.name}")

    with ThreadPoolExecutor(max_workers=1) as pool:
        future = pool.submit(load)
        try:
            while not ready.wait(1):
                if future.done():
                    future.result()
                    raise RuntimeError("Dispatch exited before the first sample")
            workloads = [
                (
                    "inventory",
                    "test profiles/notification_urgency_test.exs",
                    dict(
                        MONDEK_TEST_DATABASE="mondek_urgency_profile",
                        PROFILE_URGENCY="pending",
                    ),
                ),
                (
                    "expiry",
                    "test profiles/notification_expiry_test.exs --seed 0",
                    dict(MONDEK_TEST_DATABASE="mondek_expiry_profile"),
                ),
                (
                    "mass_expiry",
                    "test profiles/notification_mass_expiry_test.exs --seed 0",
                    dict(MONDEK_TEST_DATABASE="mondek_expiry_profile"),
                ),
                (
                    "routine",
                    "run --no-start profiles/notification_routed.exs --windows matched continued on",
                    {},
                ),
            ]
            for name, args, env in workloads:
                if future.done():
                    future.result()
                start = len(completed)
                code = run(folder / name, args, **env)
                waves = len(completed) - start
                misses = evaluate(name, folder / name) if not code else []
                print(
                    json.dumps(
                        dict(
                            mode=mode,
                            workload=name,
                            completed_waves=waves,
                            last_wave_monotonic=completed[-1],
                            exit_code=code,
                            missed_gates=misses,
                        )
                    ),
                    flush=True,
                )
                if not waves or code or misses:
                    failures.append(str(folder / name))
        finally:
            stop.set()
        future.result()
    try:
        timings = companion_timings(folder, mode)
    except (ValueError, KeyError, TypeError) as error:
        failures.append(f"{mode} companion logs: {error}")
    else:
        print(json.dumps(dict(mode=mode, companion=timings)), flush=True)
        for name, result in timings.items():
            if not result["passed"]:
                failures.append(f"{mode} companion {name}")
    return failures


if __name__ == "__main__":
    if (
        any(
            os.getenv(k)
            for k in (
                "DATABASE_URL",
                "MONDEK_NOTIFICATION_CONFIG_FILE",
                "MONDEK_NOTIFICATION_DECISIONS_CONFIG",
                "MONDEK_DISPATCH_INSTALLED",
                "MONDEK_EXPIRY_SERIES",
            )
        )
        or os.environ.get("PGHOST", "127.0.0.1") != "127.0.0.1"
        or os.getenv("PGPORT", "") in ("", "5432", "55432")
    ):
        raise SystemExit(
            "Use a disposable local PostgreSQL port and unset profile and notification overrides"
        )
    root = Path(sys.argv[1])
    root.mkdir()
    failures = [failure for mode in MODES for failure in compare(root, mode)]
    if failures:
        raise SystemExit(f"Review failed or incomplete runs in {failures}")
