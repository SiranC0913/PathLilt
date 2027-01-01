"""Validate paired worker samples and produce a deterministic CSV (Python 3.11+).

Run: python summarize.py samples.csv summary.csv

A is stable, B is development. Each version's latency and response bytes use
all its successful observations. Byte columns are medians, with ranges given
separately. Deltas are medians of B - A within successful pairs, overall and
by execution order. Empty metrics mean no eligible observations.

Warmup counts include failed attempts and belong only to resident rows.
Failures are counted even when untimed. Failure latency uses positive times
only. The input retains individual statuses and all warmup measurements.
"""

import argparse
import csv
import re
import sys
from decimal import Decimal
from pathlib import Path
from statistics import median
from typing import NamedTuple


HEADER = "mode,round,case,order,version,ns,bytes,status".split(",")
PRIMARY = "mode,case,a_ms,b_ms,a_p95_ms,b_p95_ms,delta_ms,ab_ms,ba_ms,a_bytes,b_bytes".split(",")
ROUNDS = {"fresh": 30, "warmup": 5, "resident": 100}
CASES = ("miss", "count", "page", "all", "stats", "group", "year", "top", "compare")


class Sample(NamedTuple):
    ns: int
    size: int
    ok: bool


def parse_sample(row, line):
    ns, size, status = row[5:]
    if not re.fullmatch(r"[a-z][a-z0-9_-]*", status):
        raise ValueError(f"line {line}: invalid status")
    if not all(re.fullmatch(r"[0-9]+", field) for field in (ns, size)):
        raise ValueError(f"line {line}: expected unsigned integers for ns and bytes")
    sample = Sample(int(ns), int(size), status == "ok")
    if sample.ok and (not sample.ns or not sample.size):
        raise ValueError(f"line {line}: successful samples require positive ns and bytes")
    return sample


def read_pairs(source):
    rows = csv.reader(source, strict=True)
    if next(rows, None) != HEADER:
        raise ValueError("expected header " + ",".join(HEADER))
    groups = {(mode, case): [] for mode in ROUNDS for case in CASES}
    counts = dict.fromkeys(ROUNDS, 0)
    for first in rows:
        line = rows.line_num
        second = next(rows, None)
        if second is None or len(first) != len(HEADER) or len(second) != len(HEADER):
            raise ValueError(f"line {line}: expected two adjacent eight-field records")
        mode, number, case, order = first[:4]
        if (mode, case) not in groups or second[:4] != first[:4]:
            raise ValueError(f"line {line}: unknown mode/case or mismatched pair")
        expected_mode = next((key for key, n in ROUNDS.items()
                              if counts[key] < n * len(CASES)), None)
        if mode != expected_mode:
            raise ValueError(f"line {line}: {mode} before the preceding mode finished")

        # Nine distinct cases must finish each round before the next can begin.
        current = counts[mode] // len(CASES) + 1
        group = groups[mode, case]
        if current > ROUNDS[mode] or number != str(current) or len(group) != current - 1:
            raise ValueError(f"line {line}: unexpected round or repeated case in {mode}")
        expected = "AB" if current % 2 else "BA"
        if order != expected or (first[4], second[4]) != tuple(expected):
            raise ValueError(f"line {line}: expected {expected} in round {current}")
        left = parse_sample(first, line)
        right = parse_sample(second, rows.line_num)
        group.append((left, right) if order == "AB" else (right, left))
        counts[mode] += 1

    for mode, rounds in ROUNDS.items():
        expected = rounds * len(CASES)
        if counts[mode] != expected:
            raise ValueError(f"{mode}: expected {expected} pairs, found {counts[mode]}")
    return groups


def median_ms(values):
    # Seven decimal places in ms preserve half-nanosecond midpoints.
    return format(median(map(Decimal, values)) / 1_000_000, ".7f") if values else ""


def p95_ms(values):
    if not values:
        return ""
    rank = (95 * len(values) + 99) // 100
    return format(Decimal(sorted(values)[rank - 1]) / 1_000_000, ".7f")


def summarize(source):
    groups = read_pairs(source)
    for mode in ("fresh", "resident"):
        for case in CASES:
            pairs = groups[mode, case]
            warmup = groups["warmup", case] if mode == "resident" else []
            # Split before filtering so a failure never changes the order labels.
            ab, ba = (
                [b.ns - a.ns for a, b in pairs[offset::2] if a.ok and b.ok]
                for offset in (0, 1)
            )
            row = {"mode": mode, "case": case}
            for i, version in enumerate(("a", "b")):
                samples = [pair[i] for pair in pairs]
                times = [s.ns for s in samples if s.ok]
                sizes = [s.size for s in samples if s.ok]
                failed = [s.ns for s in samples if not s.ok and s.ns]
                row[f"{version}_ms"] = median_ms(times)
                row[f"{version}_p95_ms"] = p95_ms(times)
                row[f"{version}_bytes"] = median(map(Decimal, sizes)) if sizes else ""
                row[f"{version}_bytes_min"] = min(sizes, default="")
                row[f"{version}_bytes_max"] = max(sizes, default="")
                row[f"{version}_ok"] = len(times)
                row[f"{version}_fail"] = len(samples) - len(times)
                row[f"{version}_fail_timed"] = len(failed)
                row[f"{version}_fail_ms"] = median_ms(failed)
                row[f"{version}_warmup"] = len(warmup)
                row[f"{version}_warmup_fail"] = sum(not pair[i].ok for pair in warmup)
            row.update(
                delta_ms=median_ms(ab + ba), ab_ms=median_ms(ab), ba_ms=median_ms(ba),
                pairs=len(ab) + len(ba), ab_pairs=len(ab), ba_pairs=len(ba),
            )
            yield row


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("samples", type=Path)
    parser.add_argument("summary", type=Path)
    args = parser.parse_args()
    try:
        if args.summary.exists() and args.samples.samefile(args.summary):
            raise ValueError("samples and summary must be different files")
        with args.samples.open(encoding="utf-8-sig", newline="") as source:
            rows = list(summarize(source))
        columns = PRIMARY + [key for key in rows[0] if key not in PRIMARY]
        with args.summary.open("w", encoding="utf-8", newline="") as target:
            writer = csv.DictWriter(target, fieldnames=columns, lineterminator="\n")
            writer.writeheader()
            writer.writerows(rows)
    except (OSError, ValueError, csv.Error) as exc:
        parser.error(str(exc))
    failures = sum(row[key] for row in rows for key in row if key.endswith("_fail"))
    if failures:
        print(f"Warning: {failures} failed observations including warmups.", file=sys.stderr)


if __name__ == "__main__":
    main()
