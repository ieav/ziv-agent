#!/usr/bin/env python3
"""Replay one recorded ziv request against the gateway, N times per effort level.

Isolates the effect of `reasoning_effort`: identical bytes except that one
field.  The key is read from the settings file and only ever put in the
Authorization header — never printed or written.

    replay.py --req runs/A/t1/reqs/0003.json --efforts max high low --samples 3 --out probe.jsonl
"""
import argparse
import http.client
import json
import os
import ssl
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from proxy import UPSTREAM_HOST, UPSTREAM_PATH, sse_summary, usage_fields  # noqa: E402


def api_key(settings_path):
    with open(settings_path, encoding="utf-8") as handle:
        settings = json.load(handle)
    return settings["api_keys"]["openai"]


def send(body_bytes, key):
    conn = http.client.HTTPSConnection(UPSTREAM_HOST, timeout=900, context=ssl.create_default_context())
    headers = {
        "Content-Type": "application/json",
        "Accept": "text/event-stream",
        "Authorization": "Bearer " + key,
    }
    conn.request("POST", UPSTREAM_PATH, body=body_bytes, headers=headers)
    t_sent = time.time()
    resp = conn.getresponse()
    t_hdr = time.time()
    if resp.status != 200:
        error = resp.read()
        conn.close()
        return {"status": resp.status, "error": error[:800].decode("utf-8", "replace")}
    raw = bytearray()
    t_first_tok = None
    while True:
        chunk = resp.read1(65536)
        if not chunk:
            break
        now = time.time()
        if t_first_tok is None and (b'"content"' in chunk or b'"reasoning_content"' in chunk or b'"tool_calls"' in chunk):
            t_first_tok = now
        raw.extend(chunk)
    t_end = time.time()
    conn.close()
    summary = sse_summary(bytes(raw))
    out = {
        "status": 200,
        "hdr_ms": (t_hdr - t_sent) * 1000.0,
        "first_tok_ms": ((t_first_tok or t_end) - t_sent) * 1000.0,
        "total_ms": (t_end - t_sent) * 1000.0,
    }
    out.update(usage_fields(summary["usage"]))
    out.update({
        "finish": summary["finish"],
        "reasoning_chars": summary["reasoning_chars"],
        "content_chars": summary["content_chars"],
        "tool_calls": summary["tool_calls"],
    })
    return out


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--req", required=True)
    parser.add_argument("--efforts", nargs="+", default=["max", "high", "low"])
    parser.add_argument("--samples", type=int, default=1)
    parser.add_argument("--out", default=None)
    parser.add_argument("--label", default="")
    parser.add_argument("--settings", default=os.path.expanduser("~/.config/ziv/settings.json"))
    args = parser.parse_args()
    key = api_key(args.settings)
    with open(args.req, "rb") as handle:
        body = json.loads(handle.read())
    messages = body.get("messages") or []
    print("req=%s label=%s messages=%d last_role=%s tools=%d" % (
        args.req, args.label, len(messages), messages[-1].get("role") if messages else None, len(body.get("tools") or [])), flush=True)
    out_handle = open(args.out, "a", encoding="utf-8") if args.out else None
    for effort in args.efforts:
        for sample in range(1, args.samples + 1):
            variant = dict(body)
            variant.pop("reasoning_effort", None)
            if effort != "none":
                variant["reasoning_effort"] = effort
            result = send(json.dumps(variant, ensure_ascii=False).encode(), key)
            record = {"req": args.req, "label": args.label, "effort": effort, "sample": sample,
                      "t": time.time(), "result": result}
            if out_handle:
                out_handle.write(json.dumps(record, ensure_ascii=False) + "\n")
                out_handle.flush()
            if result.get("status") == 200:
                print("effort=%-5s sample=%d first_tok=%6.2fs total=%6.2fs out=%5s think=%5s cached=%s finish=%-10s calls=%s" % (
                    effort, sample, result["first_tok_ms"] / 1000.0, result["total_ms"] / 1000.0,
                    result["completion_tokens"], result["reasoning_tokens"], result["cached_tokens"],
                    result["finish"], ",".join("%s%s" % (c["name"] or "?", "" if c["args_ok"] else "!BAD") for c in result["tool_calls"]) or "-"), flush=True)
            else:
                print("effort=%-5s sample=%d FAILED status=%s error=%s" % (effort, sample, result.get("status"), result.get("error", "")[:300]), flush=True)
    if out_handle:
        out_handle.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
