#!/usr/bin/env python3
"""Minimal stdio MCP mock (newline-delimited JSON-RPC) for the pty suite.

    {"command": "python3", "args": ["<path>/mcp_stdio_mock.py"]}  in mcp.json

initialize → tools/list (one tool, `echo`) → tools/call. Also logs the argv it
was started with so a test can prove mcp.json `args` reached the process."""
import json, os, sys

argv_log = os.environ.get("MOCK_ARGV_LOG")
if argv_log:
    with open(argv_log, "w") as f:
        f.write("\n".join(sys.argv[1:]))

for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        req = json.loads(line)
    except json.JSONDecodeError:
        continue
    m, rid = req.get("method"), req.get("id")
    if m == "initialize":
        res = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "mock-stdio", "version": "0"}}
    elif m == "tools/list":
        res = {"tools": [{"name": "echo", "description": "echo", "inputSchema": {"type": "object", "properties": {"msg": {"type": "string"}}}}]}
    elif m == "tools/call":
        res = {"content": [{"type": "text", "text": "echo: " + str(req.get("params", {}).get("arguments", {}).get("msg", ""))}], "isError": False}
    elif rid is None:
        continue  # notification
    else:
        print(json.dumps({"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": m}}), flush=True)
        continue
    print(json.dumps({"jsonrpc": "2.0", "id": rid, "result": res}), flush=True)
