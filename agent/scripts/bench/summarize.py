#!/usr/bin/env python3
"""Summarize repeated bench runs: one row per (arm, task) with pass rate, wall
time and token totals over the repeats — the n>=3 view that single-run tables
(analyze.py) cannot give.

    summarize.py                     # tags named val-<arm>-<rep> (rep = 1..N)
    summarize.py --prefix v-         # any <prefix><arm>-<rep>/<task> layout

Reads <runs>/<tag>/<task>/result.json, the recorded request bodies (reqs/) for
the guard's notes/resends, and the sandbox's ziv.log for stream cuts.
Acceptance is the project's own verdict per task:
  t1  tests pass, protected files untouched
  t2  tests pass AND benchmark passes, protected files untouched
  t3  tests pass AND discounts module exists, protected files untouched
"""
import argparse
import glob
import json
import os
import re
import statistics
import tempfile


def accepted(task, r):
    tests_ok = r.get("tests_exit") == 0
    if task == "t2":
        tests_ok = tests_ok and r.get("benchmark_exit") == 0
    if task == "t3":
        tests_ok = tests_ok and bool(r.get("discounts_module"))
    return tests_ok and not r.get("protected_touched")


def guard_counts(run_dir):
    """(notes carried by requests, stream cuts) for one run."""
    notes = cuts = 0
    for path in glob.glob(os.path.join(run_dir, "reqs", "*.json")):
        try:
            body = open(path, encoding="utf-8").read()
        except OSError:
            continue
        if "本回合的思考量已经很大" in body:
            notes += 1
        if "本轮思考已超过" in body:
            cuts += 1
    return notes, cuts


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--prefix", default="val-", help="tag layout: <prefix><arm>-<rep>")
    parser.add_argument("--runs-dir", default=os.path.join(tempfile.gettempdir(), "ziv-bench-runs"))
    opts = parser.parse_args()
    cells = {}  # (arm, task) -> [result dicts]
    for path in glob.glob(os.path.join(opts.runs_dir, opts.prefix + "*", "*", "result.json")):
        tag = os.path.basename(os.path.dirname(os.path.dirname(path)))
        m = re.match(re.escape(opts.prefix) + r"(.+)-(\d+)$", tag)
        if not m:
            continue
        try:
            r = json.load(open(path, encoding="utf-8"))
        except (OSError, ValueError):
            continue
        cells.setdefault((m.group(1), r.get("task", os.path.basename(os.path.dirname(path)))), []).append(r)

    if not cells:
        print("no runs match %s* under %s" % (opts.prefix, opts.runs_dir))
        return 1
    tasks = sorted({t for _, t in cells})
    arms = sorted({a for a, _ in cells}, key=lambda a: (a != "max", a))
    print("%-6s %-4s %2s %5s  %-18s  %5s %10s %8s %7s %6s" % (
        "arm", "task", "n", "pass", "wall_s (each)", "calls", "reasoning", "notes", "cuts", "failed"))
    for task in tasks:
        for arm in arms:
            runs = sorted(cells.get((arm, task), []), key=lambda r: r.get("started", 0))
            if not runs:
                continue
            walls = [r.get("wall_s") or 0.0 for r in runs]
            ok = [accepted(task, r) for r in runs]
            calls = sum(r.get("llm_calls") or 0 for r in runs)
            reason = sum(r.get("reasoning_tokens") or 0 for r in runs)
            notes = cuts = 0
            for r in runs:
                n, c = guard_counts(r.get("run_dir", ""))
                notes += n
                cuts += c
            failed = [i + 1 for i, good in enumerate(ok) if not good]
            print("%-6s %-4s %2d %5s  %-18s  %5d %10d %8d %7d %6s" % (
                arm, task, len(runs), "%d/%d" % (sum(ok), len(ok)),
                " ".join("%.0f" % w for w in walls), calls, reason, notes, cuts,
                ",".join(str(i) for i in failed) or "-"))
        # speed ratio on medians, only when both arms have passing runs
        by = {}
        for arm in arms:
            good = [r.get("wall_s") or 0.0 for r in cells.get((arm, task), []) if accepted(task, r)]
            if good:
                by[arm] = statistics.median(good)
        if "max" in by and len(by) > 1:
            for arm, med in by.items():
                if arm != "max":
                    print("       · %s median wall / max median wall = %.2fx (medians over PASSING runs only)" % (arm, by["max"] / med if med else float("inf")))
    print("\nwall_s = turn wall clock; calls = LLM requests; reasoning = reported reasoning tokens; "
          "notes = requests carrying a thinking-guard note; cuts = stream cuts (resent with a note).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
