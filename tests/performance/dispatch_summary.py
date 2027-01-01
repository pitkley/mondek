#!/usr/bin/env python3
# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
"""Check three complete, independent installed dispatcher profile logs."""

from collections import defaultdict
import json
from math import ceil, isfinite
from pathlib import Path
import re
import sys


def summarize(path):
    logs = path.read_text()
    if not re.search(r"^Result: 119 passed$", logs, re.M):
        raise ValueError(f"{path}: expected all 119 profile tests to pass")
    (identity,) = re.findall(r"^\.*TRIAL (.+)$", logs, re.M)
    metadata = json.loads(identity)
    if not metadata["clean"]:
        raise ValueError(f"{path}: uncommitted controller changes")
    series = defaultdict(dict)

    def record(name, wave, times, count):
        if (
            wave in series[name]
            or len(times) != count
            or not all(isfinite(x) and x >= 0 for x in times)
        ):
            raise ValueError(f"{path}: invalid {name} wave {wave}")
        series[name][wave] = times

    for kind, body in re.findall(
        r"^\.*(REPLY|DISPATCH|RESTART|SPACED) (.+)$", logs, re.M
    ):
        row = json.loads(body)
        if kind == "SPACED":
            for key in ("attempt_ms", "receiver_ms"):
                record(key, 1, [r[key] for r in row], 10)
            continue
        wave = row["wave"]
        if kind == "REPLY":
            if row["reply"] == "accepted":
                record("silence", wave, row["silence_ms"], 1)
                record("page", wave, row["lag_ms"], 7)
            record(row["reply"], wave, row["lag_ms"] + row.get("silence_ms", []), 8)
            continue
        if kind == "RESTART":
            prefix = "restart"
            for key in ("overdue_ms", "downtime_ms"):
                record(key, wave, [row[key]], 1)
        else:
            prefix = {0: "stalled", 10: "saturated"}[row["excess"]]
            if row["excess"]:
                record("refused", wave, row["refusal_ms"], 10)
        for group, count in (("started", 8), ("queued", 32)):
            values = row["lag_ms"][group]
            record(f"{prefix}_{group}", wave, values, count)
            if kind == "RESTART":
                record(
                    f"deadline_{group}",
                    wave,
                    [x + row["overdue_ms"] for x in values],
                    count,
                )

    expected = set(
        "accepted silence page invalid abstain outage connection withdrawal refused downtime_ms overdue_ms attempt_ms receiver_ms".split()
    )
    expected.update(
        f"{p}_{s}"
        for p in ("stalled", "saturated", "restart", "deadline")
        for s in ("started", "queued")
    )
    if expected != set(series):
        raise ValueError(
            f"{path}: unexpected or absent series {expected ^ set(series)}"
        )
    result = {}
    for name, waves in sorted(series.items()):
        spaced = name in ("attempt_ms", "receiver_ms")
        if set(waves) != set(range(1, 2 if spaced else 14)):
            raise ValueError(f"{path}: missing waves for {name}")
        values = sorted(x for times in waves.values() for x in times)
        p50, p95, peak = (values[ceil(p * len(values)) - 1] for p in (0.50, 0.95, 1))
        limits = (500, 1000) if name.startswith("restart_") else (250, 500)
        if spaced:
            limits = (250, 250)
        passed = p95 <= limits[0] and peak <= limits[1]
        if name.startswith("deadline_") or name in ("downtime_ms", "overdue_ms"):
            passed = None
        result[name] = dict(
            count=len(values), p50=p50, p95=p95, max=peak, passed=passed
        )
    return metadata, result


if __name__ == "__main__":
    paths = [Path(name) for name in sys.argv[1:]]
    if len(paths) != 3 or len({p.read_bytes() for p in paths}) != 3:
        raise SystemExit("Supply three distinct installed profile logs")
    metadata, results = zip(*(summarize(path) for path in paths))
    if len({m["database"] for m in metadata}) != 3 or any(
        len({m[key] for m in metadata}) != 1 for key in ("commit", "host", "postgres")
    ):
        raise SystemExit(
            "Require different databases on one host, server version and revision"
        )
    print(json.dumps(results, indent=2, allow_nan=False))
    if any(row["passed"] is False for result in results for row in result.values()):
        raise SystemExit("At least one dispatcher latency gate failed")
