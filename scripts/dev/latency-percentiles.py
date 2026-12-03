#!/usr/bin/env python3
"""Compute latency percentiles from a Transcripted events.jsonl log.

performance-budget.rb scores a handful of p95 gates and fails the build. This is
the exploratory counterpart: it reports the full distribution (p50/p90/p95/p99)
for every numeric latency key actually present in the log, so you can see which
stage owns the tail instead of only whether a gate passed.
"""
from __future__ import annotations

import argparse
import json
import math
import re
import statistics
import sys
from collections import defaultdict
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path

DEFAULT_EVENTS_PATH = str(
    Path.home() / "Library/Application Support/Transcripted/logs/events.jsonl"
)

# Numeric context keys are emitted as strings; anything non-numeric (including
# the sanitizer's redaction placeholder) is skipped rather than counted as zero.
LATENCY_SUFFIXES = ("_ms", "_s", "_seconds", "rtf")
DICTATION_STOP_EVENT = "dictation_stop_latency_measured"
DELIVERIES = ("pasted", "copied", "failed", "unknown")
BUILD_REVISION = re.compile(r"[A-Za-z0-9._-]{1,80}")


def parse_ts(raw: str):
    if not isinstance(raw, str):
        return None
    try:
        parsed = datetime.fromisoformat(raw.replace("Z", "+00:00"))
    except ValueError:
        return None
    return parsed if parsed.tzinfo else parsed.replace(tzinfo=timezone.utc)


def numeric(value):
    if isinstance(value, bool) or not isinstance(value, (int, float, str)):
        return None
    try:
        parsed = float(value)
    except (ValueError, OverflowError):
        return None
    return parsed if math.isfinite(parsed) else None


def pct(ordered, q):
    """Nearest-rank percentile — never invents a value between two samples."""
    rank = max(1, min(len(ordered), math.ceil(q * len(ordered))))
    return ordered[rank - 1]


@dataclass
class Samples:
    event_counts: dict = field(default_factory=lambda: defaultdict(int))
    values: dict = field(default_factory=lambda: defaultdict(list))
    redacted: dict = field(default_factory=lambda: defaultdict(int))

    def add(self, name, context):
        self.event_counts[name] += 1
        for key, raw in context.items():
            if not key.endswith(LATENCY_SUFFIXES):
                continue
            parsed = numeric(raw)
            if parsed is not None:
                self.values[name, key].append(parsed)
            elif isinstance(raw, str) and "redact" in raw.lower():
                self.redacted[name, key] += 1

    def report(self, min_samples):
        events = {}
        for (name, key), samples in sorted(self.values.items()):
            if len(samples) < min_samples:
                continue
            ordered = sorted(samples)
            events.setdefault(name, {"samples": self.event_counts[name], "keys": {}})
            events[name]["keys"][key] = {
                "n": len(ordered),
                "min": round(ordered[0], 3),
                "p50": round(pct(ordered, 0.50), 3),
                "p90": round(pct(ordered, 0.90), 3),
                "p95": round(pct(ordered, 0.95), 3),
                "p99": round(pct(ordered, 0.99), 3),
                "max": round(ordered[-1], 3),
                "mean": round(statistics.fmean(ordered), 3),
            }
        return {
            "events": events,
            "redactedKeys": {f"{n}.{k}": c for (n, k), c in self.redacted.items()},
        }


def print_report(report):
    for name, block in report["events"].items():
        print(f"\n=== {name}  ({block['samples']} events) ===")
        print(f"{'key':<36} {'n':>5} {'p50':>10} {'p90':>10} {'p95':>10} {'p99':>10} {'max':>10}")
        # Sort by p99 so the stage owning the tail is always the first row.
        rows = sorted(block["keys"].items(), key=lambda kv: kv[1]["p99"], reverse=True)
        for key, stats in rows:
            print(f"{key:<36} {stats['n']:>5} {stats['p50']:>10.1f} {stats['p90']:>10.1f} "
                  f"{stats['p95']:>10.1f} {stats['p99']:>10.1f} {stats['max']:>10.1f}")

    if report["redactedKeys"]:
        print("\n=== redacted timing keys (present but unreadable locally) ===")
        for key, count in sorted(report["redactedKeys"].items(), key=lambda kv: -kv[1]):
            print(f"  {count:>5}x  {key}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("events", nargs="?", default=DEFAULT_EVENTS_PATH,
                        help=f"events.jsonl path (default: {DEFAULT_EVENTS_PATH})")
    parser.add_argument("--since", help="ISO8601 lower bound on event timestamp")
    parser.add_argument("--event", action="append", dest="events_filter",
                        help="Only score this event name (repeatable)")
    parser.add_argument("--dictation-stop", action="store_true",
                        help="Group dictation stop events by build revision and paste delivery")
    parser.add_argument("--build-revision",
                        help="Match the exact recorded revision (local builds use git rev-parse --short=12 HEAD)")
    parser.add_argument("--delivery", choices=DELIVERIES,
                        help="Only report this paste delivery (implies --dictation-stop)")
    parser.add_argument("--min-samples", type=int, default=5,
                        help="Skip keys with fewer samples than this (default: 5)")
    parser.add_argument("--json", dest="json_out", help="Write the full report as JSON here")
    args = parser.parse_args()
    group_dictation = args.dictation_stop or args.delivery is not None

    since = parse_ts(args.since) if args.since else None
    if args.since and since is None:
        print(f"Could not parse --since {args.since!r}", file=sys.stderr)
        return 2

    pooled = Samples()
    cohorts: dict[tuple[str, str], Samples] = defaultdict(Samples)
    skipped = 0

    with open(args.events, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            line = line.strip()
            if not line:
                continue
            try:
                entry = json.loads(line)
            except json.JSONDecodeError:
                skipped += 1
                continue
            if not isinstance(entry, dict):
                skipped += 1
                continue

            name = entry.get("event") or entry.get("name") or "?"
            if not isinstance(name, str):
                skipped += 1
                continue
            if args.events_filter and name not in args.events_filter:
                continue
            if group_dictation and name != DICTATION_STOP_EVENT:
                continue
            if since is not None:
                ts = parse_ts(entry.get("timestamp", ""))
                if ts is None or ts < since:
                    continue

            context = entry.get("context") or {}
            if not isinstance(context, dict):
                context = {}
            revision = context.get("build_revision")
            if args.build_revision is not None and revision != args.build_revision:
                continue
            if group_dictation:
                if not isinstance(revision, str) or not BUILD_REVISION.fullmatch(revision):
                    revision = "unknown"
                delivery = context.get("delivery")
                if delivery not in DELIVERIES:
                    delivery = "unknown"
                if args.delivery is not None and delivery != args.delivery:
                    continue
                cohorts[revision, delivery].add(name, context)
            else:
                pooled.add(name, context)

    if group_dictation and not cohorts:
        print("No matching dictation stop events found.", file=sys.stderr)
        return 1
    if not group_dictation and not pooled.values and not pooled.redacted:
        print("No latency keys found.", file=sys.stderr)
        return 1

    if group_dictation:
        report = {"cohorts": []}
        for (revision, delivery), samples in sorted(cohorts.items()):
            cohort = samples.report(args.min_samples)
            event_count = samples.event_counts[DICTATION_STOP_EVENT]
            counts = {key: len(values) for (_, key), values in sorted(samples.values.items())}
            cohort.update(buildRevision=revision, delivery=delivery,
                          samples=event_count, sampleCounts=counts)
            report["cohorts"].append(cohort)
            print(f"\n--- build {revision}, delivery {delivery} ({event_count} events) ---")
            for key, count in counts.items():
                if count < args.min_samples:
                    print(f"  {key}: n={count} (below --min-samples {args.min_samples})")
            if not counts:
                print("  No numeric latency samples.")
            print_report(cohort)
    else:
        report = pooled.report(args.min_samples)
        print_report(report)

    if skipped:
        print(f"\n({skipped} unparseable lines skipped)")

    if args.json_out:
        with open(args.json_out, "w", encoding="utf-8") as handle:
            json.dump(report, handle, indent=2, sort_keys=True)
        print(f"\nwrote {args.json_out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
