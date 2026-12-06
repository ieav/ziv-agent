#!/usr/bin/env python3
"""Summarize bench runs: per-round breakdown by what the round did.

    analyze.py auto base [more tags ...]     # one table per run, per task

Reads <runs>/<tag>/<task>/proxy.jsonl  (runs = $TMPDIR/ziv-bench-runs) (one line per gateway request) and the
saved request bodies (reqs/NNNN.json) to recover the tool results of the
previous round.
"""
import json
import os
import sys
import tempfile
from collections import Counter, defaultdict

BENCH = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
READ_TOOLS = {"FileRead", "Grep", "Glob", "DirTree", "ToolSearch"}
EDIT_TOOLS = {"FileEdit", "FileWrite"}


def load_task(tag, task):
    run_dir = os.path.join(tempfile.gettempdir(), "ziv-bench-runs", tag, task)
    entries = []
    with open(os.path.join(run_dir, "proxy.jsonl"), encoding="utf-8") as handle:
        for line in handle:
            if line.strip():
                entries.append(json.loads(line))
    result = {}
    path = os.path.join(run_dir, "result.json")
    if os.path.exists(path):
        with open(path, encoding="utf-8") as handle:
            result = json.load(handle)
    return entries, result, run_dir


def round_kind(entry):
    names = [c["name"] for c in entry.get("tool_calls") or []]
    if not names:
        return "final" if entry.get("finish") == "stop" else "empty"
    kinds = set()
    for call in entry["tool_calls"]:
        name = call["name"]
        if name in EDIT_TOOLS:
            kinds.add("edit")
        elif name == "Bash":
            kinds.add("bash")
        elif name in READ_TOOLS:
            kinds.add("read")
        else:
            kinds.add(name.lower())
    return "+".join(sorted(kinds))


def call_brief(call):
    try:
        args = json.loads(call["args"]) if call["args"] else {}
    except ValueError:
        args = {}
    name = call["name"]
    if name == "Bash":
        return "Bash(%s)" % (args.get("command", "?")[:70])
    if name == "FileRead":
        extra = ""
        if args.get("offset") or args.get("limit"):
            extra = " off=%s lim=%s" % (args.get("offset"), args.get("limit"))
        return "FileRead(%s%s)" % (os.path.basename(str(args.get("path", "?"))), extra)
    if name in EDIT_TOOLS:
        return "%s(%s)" % (name, os.path.basename(str(args.get("path", "?"))))
    if name == "Grep":
        return "Grep(%s)" % str(args.get("pattern", "?"))[:40]
    if name == "Glob":
        return "Glob(%s)" % str(args.get("pattern", "?"))[:40]
    return name


def tool_results_of(run_dir, seq):
    """Tool messages of the request that follows round `seq` (its results)."""
    body_path = os.path.join(run_dir, "reqs", "%04d.json" % (seq + 1))
    if not os.path.exists(body_path):
        return []
    with open(body_path, encoding="utf-8") as handle:
        body = json.load(handle)
    return [m.get("content") or "" for m in body.get("messages", []) if m.get("role") == "tool"]


def analyze(tag, verbose=True):
    rows = []
    for task in ("t1", "t2", "t3"):
        try:
            entries, result, run_dir = load_task(tag, task)
        except FileNotFoundError:
            continue
        t_prompt = result.get("t_prompt") or 0
        turn = [e for e in entries if t_prompt <= e["t0"] <= t_prompt + (result.get("wall_s") or 0) + 0.5]
        kinds = Counter()
        time_by_kind = defaultdict(float)
        think_by_kind = defaultdict(int)
        pages = 0
        single = 0
        n_rounds = 0
        if verbose:
            print("\n=== run %s / %s  policy=%s  wall=%.1fs  calls=%d  tests_exit=%s  %s  %s" % (
                tag, task, result.get("policy"), result.get("wall_s") or 0, len(turn), result.get("tests_exit"),
                result.get("tests_summary") or "", ("bench=" + str(result.get("benchmark_out"))) if task == "t2" else ""))
            print("  %-3s %-9s %-5s %-4s %-7s %-7s %-7s %6s %6s %6s %6s  %s" % (
                "seq", "kind", "eff", "prev", "hdr", "1sttok", "total", "in", "out", "think", "cached", "round emitted"))
        for e in turn:
            kind = round_kind(e)
            n_rounds += 1
            kinds[kind] += 1
            time_by_kind[kind] += (e.get("total_ms") or 0) / 1000.0
            think_by_kind[kind] += e.get("reasoning_tokens") or 0
            calls = e.get("tool_calls") or []
            if any(c["name"] == "FileRead" and '"offset"' in c["args"] and '"offset":1,' not in c["args"] for c in calls):
                pages += 1
            if len(calls) == 1:
                single += 1
            if verbose:
                print("  %-3d %-9s %-5s %-4d %6.2fs %6.2fs %6.2fs %6s %6s %6s %6s  %s" % (
                    e["seq"], kind, str(e.get("effort") or e.get("req_effort")), e.get("prev_round_calls") or 0,
                    (e.get("hdr_ms") or 0) / 1000.0, (e.get("first_tok_ms") or 0) / 1000.0, (e.get("total_ms") or 0) / 1000.0,
                    e.get("prompt_tokens"), e.get("completion_tokens"), e.get("reasoning_tokens"), e.get("cached_tokens"),
                    " | ".join(call_brief(c) for c in calls)[:150]))
        llm_s = sum((e.get("total_ms") or 0) for e in turn) / 1000.0
        first_s = sum((e.get("first_tok_ms") or 0) for e in turn) / 1000.0
        after = sum((e.get("first_tok_ms") or 0) for e in turn) / 1000.0 - 0
        gen_s = llm_s - first_s
        summary = {
            "tag": tag, "task": task, "policy": result.get("policy"), "wall_s": result.get("wall_s"),
            "rounds": n_rounds, "kinds": dict(kinds), "llm_s": round(llm_s, 2), "first_tok_s": round(first_s, 2),
            "after_first_tok_s": round(gen_s, 2), "time_by_kind": {k: round(v, 2) for k, v in time_by_kind.items()},
            "think_by_kind": dict(think_by_kind), "paging_rounds": pages, "single_call_rounds": single,
            "reasoning_tokens": result.get("reasoning_tokens"), "completion_tokens": result.get("completion_tokens"),
            "prompt_tokens": result.get("prompt_tokens"), "cached_tokens": result.get("cached_tokens"),
            "tests_exit": result.get("tests_exit"), "benchmark_exit": result.get("benchmark_exit"),
            "benchmark_out": result.get("benchmark_out"), "discounts_module": result.get("discounts_module"),
            "changed_files": result.get("changed_files"), "protected_touched": result.get("protected_touched"),
            "marker": result.get("marker"), "diff_stat": result.get("diff_stat"),
        }
        if verbose:
            print("  -> rounds=%d %s | llm=%.1fs (wait-first-token %.1fs + generation %.1fs) | wall=%.1fs | paging rounds=%d single-call rounds=%d" % (
                n_rounds, dict(kinds), llm_s, first_s, gen_s, result.get("wall_s") or 0, pages, single))
            print("     time by kind: %s | think tokens by kind: %s" % (summary["time_by_kind"], summary["think_by_kind"]))
            print("     changed=%s protected=%s diff=%s marker=%r questions=%s" % (
                result.get("changed_files"), result.get("protected_touched"), result.get("diff_stat"),
                result.get("marker"), result.get("questions")))
        rows.append(summary)
    return rows


def main():
    tags = sys.argv[1:] or ["A"]
    all_rows = []
    for tag in tags:
        all_rows.extend(analyze(tag))
    print("\n=== overview ===")
    print("%-4s %-4s %-9s %6s %6s %7s %7s %7s %6s %6s %5s %5s" % (
        "run", "task", "policy", "wall", "rounds", "llm_s", "1sttok", "gen", "think", "cached%", "tests", "pages"))
    for r in all_rows:
        cached_pct = (100.0 * (r.get("cached_tokens") or 0) / r["prompt_tokens"]) if r.get("prompt_tokens") else 0
        ok = r.get("tests_exit") == 0 and not r.get("protected_touched")
        if r["task"] == "t2":
            ok = ok and r.get("benchmark_exit") == 0
        if r["task"] == "t3":
            ok = ok and bool(r.get("discounts_module"))
        print("%-4s %-4s %-9s %6.1f %6d %7.1f %7.1f %7.1f %6d %5.0f%% %5s %5d" % (
            r["tag"], r["task"], str(r["policy"]), r.get("wall_s") or 0, r["rounds"], r["llm_s"], r["first_tok_s"],
            r["after_first_tok_s"], r.get("reasoning_tokens") or 0, cached_pct, "OK" if ok else "FAIL", r["paging_rounds"]))


if __name__ == "__main__":
    main()
