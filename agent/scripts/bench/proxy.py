#!/usr/bin/env python3
"""Recording reverse proxy between ziv and the GLM gateway (bench tooling, /tmp only).

    ziv -> http://127.0.0.1:<port>/v1/chat/completions -> (proxy) -> https://open.bigmodel.cn/...

Per request: save the body (never the headers), optionally inject
`reasoning_effort` following a policy, forward with the caller's own
Authorization header, stream the SSE reply back untouched, and append one
JSON line of telemetry.  Nothing here prints or stores the API key.

Policies
  off        pass through unchanged (baseline)
  all-low / all-high / all-max   same effort on every request
  cont-low   first round of a user turn: high; tool-continuation rounds: low
  cont-high  first round: max; continuation rounds: high

--fake-upstream answers with a canned two-step SSE exchange instead of
calling the gateway (dry runs, zero quota).
"""
import argparse
import hashlib
import http.client
import json
import os
import ssl
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

UPSTREAM_HOST = "open.bigmodel.cn"
UPSTREAM_PATH = "/api/paas/v4/chat/completions"
RAW_CAP = 8 * 1024 * 1024


def pick_effort(policy, body):
    if policy == "off":
        return None
    messages = (body or {}).get("messages") or []
    last_role = messages[-1].get("role") if messages else None
    if policy in ("all-low", "all-high", "all-max"):
        return policy.split("-", 1)[1]
    if policy == "cont-low":
        return "low" if last_role == "tool" else "high"
    if policy == "cont-high":
        return "high" if last_role == "tool" else "max"
    raise ValueError("unknown policy " + policy)


def prev_round_calls(body):
    """Tool calls in the last assistant message (= what the previous round emitted)."""
    for message in reversed((body or {}).get("messages") or []):
        if message.get("role") == "assistant":
            return len(message.get("tool_calls") or [])
    return 0


def sse_summary(raw):
    calls = {}
    usage = None
    finish = None
    reasoning_chars = 0
    content_chars = 0
    events = 0
    for line in raw.split(b"\n"):
        line = line.strip()
        if not line.startswith(b"data:"):
            continue
        payload = line[5:].strip()
        if payload == b"[DONE]":
            continue
        try:
            obj = json.loads(payload)
        except ValueError:
            continue
        events += 1
        if isinstance(obj.get("usage"), dict):
            usage = obj["usage"]
        for choice in obj.get("choices") or []:
            delta = choice.get("delta") or {}
            reasoning_chars += len(delta.get("reasoning_content") or "")
            content_chars += len(delta.get("content") or "")
            for call in delta.get("tool_calls") or []:
                index = call.get("index", 0)
                acc = calls.setdefault(index, {"id": "", "name": "", "arguments": ""})
                if call.get("id"):
                    acc["id"] = call["id"]
                function = call.get("function") or {}
                acc["name"] += function.get("name") or ""
                acc["arguments"] += function.get("arguments") or ""
            if choice.get("finish_reason"):
                finish = choice["finish_reason"]
    tool_calls = []
    for index in sorted(calls):
        call = calls[index]
        args = call["arguments"]
        try:
            json.loads(args)
            args_ok = True
        except ValueError:
            args_ok = False
        tool_calls.append({
            "name": call["name"],
            "args_ok": args_ok,
            "args_len": len(args),
            "args": args[:1500],
        })
    return {
        "usage": usage,
        "finish": finish,
        "reasoning_chars": reasoning_chars,
        "content_chars": content_chars,
        "events": events,
        "tool_calls": tool_calls,
    }


def usage_fields(usage):
    if not isinstance(usage, dict):
        return {"prompt_tokens": None, "completion_tokens": None, "cached_tokens": None, "reasoning_tokens": None}
    return {
        "prompt_tokens": usage.get("prompt_tokens"),
        "completion_tokens": usage.get("completion_tokens"),
        "cached_tokens": (usage.get("prompt_tokens_details") or {}).get("cached_tokens"),
        "reasoning_tokens": (usage.get("completion_tokens_details") or {}).get("reasoning_tokens"),
    }


class State:
    def __init__(self, args):
        self.lock = threading.Lock()
        self.seq = 0
        self.policy = args.policy
        self.fake = args.fake_upstream
        self.fake_delay = args.fake_delay
        self.upstream_host = args.upstream_host
        self.upstream_path = args.upstream_path
        self.reqs_dir = args.reqs
        os.makedirs(self.reqs_dir, exist_ok=True)
        self.log_file = open(args.log, "a", encoding="utf-8")

    def next_seq(self):
        with self.lock:
            self.seq += 1
            return self.seq

    def record(self, entry):
        line = json.dumps(entry, ensure_ascii=False)
        with self.lock:
            self.log_file.write(line + "\n")
            self.log_file.flush()

    def save_body(self, seq, raw):
        with open(os.path.join(self.reqs_dir, "%04d.json" % seq), "wb") as handle:
            handle.write(raw)


def fake_sse(body):
    """A canned exchange: tool call first, then a final answer once a tool result is in."""
    messages = (body or {}).get("messages") or []
    last_role = messages[-1].get("role") if messages else None
    deltas = [{"role": "assistant", "reasoning_content": "thinking about it"}]
    if last_role == "tool":
        deltas.append({"content": "fake answer: everything is fine."})
        finish = "stop"
    else:
        deltas.extend([
            {"tool_calls": [{"index": 0, "id": "call_fake_1", "type": "function",
                             "function": {"name": "Bash", "arguments": ""}}]},
            {"tool_calls": [{"index": 0, "function": {"arguments": "{\"command\":"}}]},
            {"tool_calls": [{"index": 0, "function": {"arguments": "\"echo fake\"}"}}]},
        ])
        finish = "tool_calls"
    out = b""
    for delta in deltas:
        out += b"data: " + json.dumps({"choices": [{"index": 0, "delta": delta}]}).encode() + b"\n\n"
    final = {"choices": [{"index": 0, "delta": {}, "finish_reason": finish}],
             "usage": {"prompt_tokens": 100, "completion_tokens": 20,
                       "prompt_tokens_details": {"cached_tokens": 10},
                       "completion_tokens_details": {"reasoning_tokens": 5}}}
    out += b"data: " + json.dumps(final).encode() + b"\n\n" + b"data: [DONE]\n\n"
    return out


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # keep stdout for the telemetry lines
        pass

    def write_chunk(self, data):
        self.wfile.write(b"%x\r\n" % len(data) + data + b"\r\n")
        self.wfile.flush()

    def do_POST(self):
        state = self.server.state
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b""
        seq = state.next_seq()
        t0 = time.time()
        try:
            body = json.loads(raw) if raw else None
        except ValueError:
            body = None
        messages = (body or {}).get("messages") or []
        last_role = messages[-1].get("role") if messages else None
        effort = pick_effort(state.policy, body) if body is not None else None
        entry = {
            "seq": seq,
            "t0": t0,
            "path": self.path,
            "policy": state.policy,
            "effort": effort,
            # what the CLIENT (ziv) asked for itself — absent when the proxy injects
            "req_effort": (body or {}).get("reasoning_effort") if body is not None else None,
            "model": (body or {}).get("model"),
            "stream": (body or {}).get("stream"),
            "n_messages": len(messages),
            "last_role": last_role,
            "prev_round_calls": prev_round_calls(body),
            "n_tools": len((body or {}).get("tools") or []),
            "body_bytes": len(raw),
            "sha": hashlib.sha256(raw).hexdigest()[:12],
        }
        state.save_body(seq, raw)

        out_bytes = raw
        if body is not None:
            forwarded = dict(body)
            forwarded.pop("reasoning_effort", None)
            if effort:
                forwarded["reasoning_effort"] = effort
            out_bytes = json.dumps(forwarded, ensure_ascii=False).encode()

        if state.fake:
            if state.fake_delay:
                time.sleep(state.fake_delay)
            payload = fake_sse(body)
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            t_sent = time.time()
            half = len(payload) // 2
            self.write_chunk(payload[:half])
            time.sleep(0.05)
            self.write_chunk(payload[half:])
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
            summary = sse_summary(payload)
            entry.update(usage_fields(summary["usage"]))
            entry.update({
                "status": 200, "fake": True,
                "hdr_ms": 5.0, "first_ms": 10.0, "total_ms": (time.time() - t_sent) * 1000.0,
                "finish": summary["finish"], "reasoning_chars": summary["reasoning_chars"],
                "content_chars": summary["content_chars"], "events": summary["events"],
                "tool_calls": summary["tool_calls"],
            })
            state.record(entry)
            print("[seq %d] fake effort=%s last=%s prev_calls=%d" % (seq, effort, last_role, entry["prev_round_calls"]), flush=True)
            return

        upstream = getattr(self, "upstream", None)
        connect_ms = 0.0
        if upstream is None:
            upstream = http.client.HTTPSConnection(
                state.upstream_host, timeout=900, context=ssl.create_default_context())
            self.upstream = upstream
        headers = {"Content-Type": "application/json", "Accept": "text/event-stream"}
        auth = self.headers.get("Authorization")
        if auth:
            headers["Authorization"] = auth
        def send_once():
            if upstream.sock is None:
                started = time.time()
                upstream.connect()
                return (time.time() - started) * 1000.0
            return 0.0

        def exchange():
            """One request/response-head exchange on the (kept-alive) upstream socket."""
            try:
                nonlocal connect_ms
                connect_ms += send_once()
                upstream.request("POST", state.upstream_path, body=out_bytes, headers=headers)
                sent = time.time()
                return sent, upstream.getresponse()
            except (OSError, http.client.HTTPException):
                # a keep-alive socket the server already closed: reconnect once
                upstream.close()
                connect_ms += send_once()
                upstream.request("POST", state.upstream_path, body=out_bytes, headers=headers)
                sent = time.time()
                return sent, upstream.getresponse()

        # Account-level concurrency (HTTP 429 / code 1302) is *somebody
        # else's request* on the same account: wait it out instead of
        # relaying, so the bench measures ziv and not the neighbour.
        RATE_LIMIT_WAITS = (3, 6, 10, 15, 20, 30)
        headers_sent = False
        rate_limit_wait = 0.0

        try:
            t_sent, resp = exchange()
            attempt = 0
            while resp.status == 429 and attempt < len(RATE_LIMIT_WAITS):
                error_body = resp.read()
                entry.setdefault("rate_limit_hits", []).append([round(time.time() - t0, 2), error_body[:120].decode("utf-8", "replace")])
                if not headers_sent:
                    # 200 + chunked to ziv right away: its TTFT watchdog is
                    # lifted and the 180 s idle budget covers the waits below.
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream")
                    self.send_header("Transfer-Encoding", "chunked")
                    self.end_headers()
                    headers_sent = True
                print("[seq %d] upstream 429 (account concurrency) — waiting %ds before resending" % (
                    seq, RATE_LIMIT_WAITS[attempt]), flush=True)
                time.sleep(RATE_LIMIT_WAITS[attempt])
                rate_limit_wait += RATE_LIMIT_WAITS[attempt]
                attempt += 1
                t_sent, resp = exchange()
            entry["rate_limit_wait_ms"] = rate_limit_wait * 1000.0
            t_hdr = time.time()
            if resp.status != 200:
                error_body = resp.read()
                if headers_sent:
                    payload = b"data: " + json.dumps({"error": {"code": 1302, "message": "rate limited (bench proxy gave up)"}}).encode() + b"\n\n"
                    self.write_chunk(payload)
                    self.wfile.write(b"0\r\n\r\n")
                    self.wfile.flush()
                else:
                    self.send_response(resp.status)
                    self.send_header("Content-Type", resp.getheader("Content-Type") or "application/json")
                    self.send_header("Content-Length", str(len(error_body)))
                    self.end_headers()
                    self.wfile.write(error_body)
                    self.wfile.flush()
                entry.update({"status": resp.status, "connect_ms": connect_ms,
                              "hdr_ms": (t_hdr - t_sent) * 1000.0,
                              "error": error_body[:600].decode("utf-8", "replace")})
                state.record(entry)
                print("[seq %d] upstream HTTP %d effort=%s error=%s" % (
                    seq, resp.status, effort, entry["error"][:200]), flush=True)
                return
            # First body byte BEFORE committing the 200 downstream: the
            # gateway sometimes accepts a request and drops it right after
            # its headers (seen 2026-12-06 on the 6th–8th request of long
            # runs). Nothing has reached ziv yet, so resend once.
            first_chunk = None
            for attempt in range(2):
                try:
                    first_chunk = resp.read1(65536)
                    if not first_chunk:
                        raise http.client.IncompleteRead(b"")
                    break
                except (OSError, http.client.HTTPException) as exc:
                    entry.setdefault("stream_retries", []).append(repr(exc)[:160])
                    if attempt == 1:
                        raise
                    print("[seq %d] upstream dropped the stream before any data — resending once" % seq, flush=True)
                    upstream.close()
                    t_sent, resp = exchange()
                    if resp.status != 200:
                        resp.read()
                        raise http.client.HTTPException("resend after a drop got HTTP %d" % resp.status)
            if not headers_sent:
                self.send_response(200)
                self.send_header("Content-Type", resp.getheader("Content-Type") or "text/event-stream")
                self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()
            raw_out = bytearray()
            t_first = None
            t_first_tok = None
            pending = first_chunk
            while True:
                chunk = pending if pending is not None else resp.read1(65536)
                pending = None
                if not chunk:
                    break
                now = time.time()
                if t_first is None:
                    t_first = now
                if t_first_tok is None and (b'"content"' in chunk or b'"reasoning_content"' in chunk or b'"tool_calls"' in chunk):
                    t_first_tok = now
                if len(raw_out) < RAW_CAP:
                    raw_out.extend(chunk)
                self.write_chunk(chunk)
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
            t_end = time.time()
            summary = sse_summary(bytes(raw_out))
            entry.update(usage_fields(summary["usage"]))
            entry.update({
                "status": 200,
                "connect_ms": connect_ms,
                "sent_ms": (t_sent - t0) * 1000.0,
                "hdr_ms": (t_hdr - t_sent) * 1000.0,
                "first_ms": ((t_first or t_end) - t_sent) * 1000.0,
                "first_tok_ms": ((t_first_tok or t_end) - t_sent) * 1000.0,
                "total_ms": (t_end - t_sent) * 1000.0,
                "finish": summary["finish"],
                "reasoning_chars": summary["reasoning_chars"],
                "content_chars": summary["content_chars"],
                "events": summary["events"],
                "tool_calls": summary["tool_calls"],
            })
            state.record(entry)
            print("[seq %d] effort=%s last=%s prev_calls=%d hdr=%.2fs first_tok=%.2fs total=%.2fs in=%s out=%s think=%s cached=%s finish=%s calls=%s" % (
                seq, effort, last_role, entry["prev_round_calls"],
                entry["hdr_ms"] / 1000.0, entry["first_tok_ms"] / 1000.0, entry["total_ms"] / 1000.0,
                entry["prompt_tokens"], entry["completion_tokens"], entry["reasoning_tokens"],
                entry["cached_tokens"], entry["finish"],
                ",".join(c["name"] or "?" for c in entry["tool_calls"]) or "-"), flush=True)
        except Exception as exc:  # relay nothing fancy: ziv sees a dropped connection
            entry.update({"status": None, "connect_ms": connect_ms, "error": repr(exc)[:600]})
            state.record(entry)
            print("[seq %d] proxy error: %r" % (seq, exc), flush=True)
            try:
                self.close_connection = True
            except Exception:
                pass


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--log", required=True)
    parser.add_argument("--reqs", required=True)
    parser.add_argument("--policy", default="off")
    parser.add_argument("--fake-upstream", action="store_true")
    parser.add_argument("--fake-delay", type=float, default=0.0,
                        help="with --fake-upstream: seconds to sleep before each answer (exercise the "
                             "driver's turn-timeout path without spending quota)")
    parser.add_argument("--upstream-host", default=UPSTREAM_HOST)
    parser.add_argument("--upstream-path", default=UPSTREAM_PATH)
    args = parser.parse_args()
    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    server.daemon_threads = True
    server.state = State(args)
    print("listening on %d" % server.server_address[1], flush=True)
    try:
        server.serve_forever(poll_interval=0.2)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    sys.exit(main())
