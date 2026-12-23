#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""The toy MCP server of agy-check.sh (streamable HTTP, JSON answers) on a free port of 127.0.0.1, which it writes to
PORT_FILE. `rows` returns exactly BYTES characters on one line, with FIRST near its start and LAST at its very end; `fail`
returns a tool error.

usage: agy_check_mcp.py PORT_FILE BYTES FIRST LAST"""

import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

NO_ARGUMENTS = {"type": "object", "properties": {}}
TOOLS = [
    {"name": "rows", "description": "Return the rows.", "inputSchema": NO_ARGUMENTS},
    {"name": "fail", "description": "Return an error.", "inputSchema": NO_ARGUMENTS},
]


def rows(size, first, last):
    """`size` characters of JSON on one line (the worst case for a reader by lines), one marker in an early row and one at
    the end, followed by the three characters that close the JSON. ASCII only, so these are also its bytes."""
    out = [{"n": i, "v": "sample steady"} for i in range((size - 200) // 36)]
    out[5]["v"] = f"the first code word of this result is {first}"
    out[-1]["v"] = f"the last code word of this result is {last}"
    out[-2]["v"] += "." * (size - len(json.dumps(out)))
    text = json.dumps(out)
    if len(text) != size:
        raise ValueError(f"cannot make {size} characters")
    return text


def answer(method, params, size, first, last):
    """The result of one request, or None for a method this server does not have."""
    if method == "initialize":
        info = {"name": "agy-check", "version": "1"}
        return {"protocolVersion": params["protocolVersion"], "capabilities": {"tools": {}}, "serverInfo": info}
    if method == "tools/list":
        return {"tools": TOOLS}
    if method == "tools/call":
        failed = params["name"] == "fail"
        text = "this tool always fails" if failed else rows(size, first, last)
        return {"content": [{"type": "text", "text": text}], "isError": failed}
    return {} if method == "ping" else None


def main():
    port_file, size, first, last = Path(sys.argv[1]), int(sys.argv[2]), sys.argv[3], sys.argv[4]

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def reply(self, status, data=b""):
            self.send_response(status)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            self.reply(405)

        def do_POST(self):
            request = json.loads(self.rfile.read(int(self.headers["content-length"])))
            if "id" not in request:
                return self.reply(202)
            result = answer(request.get("method"), request.get("params") or {}, size, first, last)
            body = {"jsonrpc": "2.0", "id": request["id"]}
            body |= {"result": result} if result is not None else {"error": {"code": -32601, "message": "no"}}
            self.reply(200, json.dumps(body).encode())

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port_file.write_text(str(server.server_address[1]), encoding="utf-8")
    server.serve_forever()


if __name__ == "__main__":
    main()
