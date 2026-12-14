#!/usr/bin/env python3
"""Streamable-HTTP MCP mock for the env-gated test in src/mcp/mod.zig:

    python3 scripts/mcp_http_mock.py <port> &
    ZIV_MCP_HTTP_MOCK=<port> zig build test

POST /mcp speaks JSON-RPC: initialize (returns Mcp-Session-Id), tools/list,
tools/call. `echo_header` returns the value of a request header so the test
can prove that mcp.json `headers` really reach the server."""
import json, sys, uuid
from http.server import BaseHTTPRequestHandler, HTTPServer

TOOLS = [
    {"name": "fetch_weather", "description": "weather for a city",
     "inputSchema": {"type": "object", "properties": {"city": {"type": "string"}}}},
    {"name": "echo_header", "description": "echo a request header",
     "inputSchema": {"type": "object", "properties": {"name": {"type": "string"}}}},
]


class H(BaseHTTPRequestHandler):
    def _send(self, obj, sid=None):
        body = json.dumps(obj).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        if sid:
            self.send_header("Mcp-Session-Id", sid)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.send_response(405)
        self.end_headers()

    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0))
        req = json.loads(self.rfile.read(n) if n else b"{}")
        m, rid = req.get("method"), req.get("id")
        if m == "initialize":
            return self._send({"jsonrpc": "2.0", "id": rid, "result": {
                "protocolVersion": "2025-06-18", "capabilities": {"tools": {}},
                "serverInfo": {"name": "mock-http", "version": "0"}}}, sid=str(uuid.uuid4()))
        if m == "tools/list":
            return self._send({"jsonrpc": "2.0", "id": rid, "result": {"tools": TOOLS}})
        if m == "tools/call":
            a = req.get("params", {}).get("arguments", {})
            if req["params"]["name"] == "echo_header":
                text = self.headers.get(a.get("name", ""), "")
            else:
                text = f"sunny in {a.get('city', '?')}"
            return self._send({"jsonrpc": "2.0", "id": rid, "result": {
                "content": [{"type": "text", "text": text}], "isError": False}})
        if rid is None:
            self.send_response(202)
            self.end_headers()
            return
        self._send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": f"no {m}"}})

    def log_message(self, *a):
        pass


if __name__ == "__main__":
    HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
