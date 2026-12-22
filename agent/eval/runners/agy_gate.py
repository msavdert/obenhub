#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""agy PreToolUse hook of the runner `agy`: allow call_mcp_tool for an allowlisted server and tool, deny everything
else, anything that cannot be read, and every call once MAX calls were allowed. Each decision is one line of LOG.

usage: agy_gate.py ALLOWLIST LOG MAX   (the hook's JSON on stdin)"""

import json
import sys


def decide(call, allow, used, limit):
    """(decision, reason, tool name) for the `toolCall` object of the hook."""
    name, args = call.get("name"), call.get("args") or {}
    if name != "call_mcp_tool":
        return "deny", "only allowlisted MCP tools are allowed", name
    server, tool = (str(args.get(k, "")).strip('"') for k in ("ServerName", "ToolName"))
    if tool not in allow.get(server, {}).get("tools", {}):
        return "deny", "not in the allowlist", name
    if used >= limit:
        return "deny", "tool call limit of the run reached: answer now", name
    return "allow", "allowlisted", name


def main():
    allowlist, log, limit = sys.argv[1], sys.argv[2], int(sys.argv[3])
    decision, reason, name, args = "deny", "the hook could not read the call", None, None
    try:
        with open(allowlist, encoding="utf-8") as f:
            allow = json.load(f)
        call = json.load(sys.stdin)["toolCall"]
        args = call.get("args")
        try:
            with open(log, encoding="utf-8") as f:
                used = sum(1 for line in f if json.loads(line)["decision"] == "allow")
        except FileNotFoundError:
            used = 0
        decision, reason, name = decide(call, allow, used, limit)
    except Exception as e:  # deny on any problem
        reason = "hook: " + type(e).__name__
    try:
        with open(log, "a", encoding="utf-8") as f:
            f.write(json.dumps({"tool": name, "args": args, "decision": decision}) + "\n")
    except OSError:
        decision, reason = "deny", "the hook could not write its log"
    print(json.dumps({"decision": decision, "reason": reason}))


if __name__ == "__main__":
    main()
