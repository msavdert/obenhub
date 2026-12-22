#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Check the running MCP servers of mcp.sh against mcp/allowlist.json: each server must list exactly the
allowlisted tools (another version of an image that adds a tool fails here) and answer one harmless call.

usage: check.py [--describe]

With --describe it prints the allowlisted tools with their descriptions and argument schemas, as the servers give
them: the runner `agy` puts this into its agent file, because agy without its default components does not tell the
model which MCP tools exist."""

import json
import sys
import urllib.request
from pathlib import Path

PROBES = {
    "metrics": ("query", {"query": "vector(1)"}),
    "logs": ("query", {"query": "*", "start": "5m", "limit": 1}),
    "postgres": ("query_database", {"query": "SELECT 1"}),
}


def rpc(url, method, params, session, mid=1):
    body = {"jsonrpc": "2.0", "method": method, "params": params}
    if mid is not None:
        body["id"] = mid
    headers = {"content-type": "application/json", "accept": "application/json, text/event-stream"}
    if session:
        headers["mcp-session-id"] = session
    request = urllib.request.Request(url, json.dumps(body).encode(), headers)
    with urllib.request.urlopen(request, timeout=60) as r:
        text = r.read().decode()
        session = r.headers.get("mcp-session-id") or session
    if text.startswith(("event:", "data:")):
        text = [x[5:] for x in text.splitlines() if x.startswith("data:")][-1]
    return (json.loads(text) if text.strip() else None), session


def connect(url):
    """(session, {name: tool}) of one server."""
    info = {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "check", "version": "1"}}
    _, session = rpc(url, "initialize", info, None)
    rpc(url, "notifications/initialized", {}, session, None)
    listed, _ = rpc(url, "tools/list", {}, session)
    return session, {t["name"]: t for t in listed["result"]["tools"]}


def describe(allow, tools):
    """The text for agy: `tools` is {server: {name: tool}}."""
    out = [
        "Your tools are those of the MCP servers below. Call each with call_mcp_tool: ServerName is the server,",
        "ToolName the tool, Arguments a JSON object that matches the tool's schema. There is no other tool.",
    ]
    for server, spec in allow.items():
        for name in spec["tools"]:
            tool = tools[server][name]
            schema = json.dumps(tool.get("inputSchema", {}), separators=(",", ":"))
            out += [
                "",
                f"ServerName {server}, ToolName {name}",
                tool.get("description", "").strip(),
                f"Schema: {schema}",
            ]
    return "\n".join(out)


def check(name, spec):
    """A list of problems of one server."""
    url = spec["host_url"]
    session, listed = connect(url)
    have = set(listed)
    want = set(spec["tools"])
    problems = [f"{name}: tool {t} is missing" for t in sorted(want - have)]
    problems += [f"{name}: tool {t} is not in the allowlist" for t in sorted(have - want)]
    tool, args = PROBES[name]
    answer, _ = rpc(url, "tools/call", {"name": tool, "arguments": args}, session)
    if "error" in answer or answer["result"].get("isError"):
        problems.append(f"{name}: {tool} failed: {json.dumps(answer)[:300]}")
    return problems


def main():
    allow = json.loads((Path(__file__).resolve().parent / "allowlist.json").read_text(encoding="utf-8"))
    if sys.argv[1:] == ["--describe"]:
        print(describe(allow, {n: connect(s["host_url"])[1] for n, s in allow.items()}))
        return
    problems = []
    for name, spec in allow.items():
        try:
            problems += check(name, spec)
        except (OSError, KeyError, ValueError, IndexError) as e:
            problems.append(f"{name}: {type(e).__name__}: {e}")
    for p in problems:
        print(p, file=sys.stderr)
    if not problems:
        print("ok: " + ", ".join(f"{n} {len(s['tools'])} tools" for n, s in allow.items()))
    sys.exit(1 if problems else 0)


if __name__ == "__main__":
    main()
