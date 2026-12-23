#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Turn the raw event log of one runner (agent/eval/runners/) into <prefix>.answer.txt and <prefix>.run.json.

usage: runlog.py --runner R --version V --model M --effort E --exit N --raw FILE --prefix P

The verdict fails closed (run.json `invalid`): a harness that exits non-zero or reports an error, an empty answer
(every harness) or one of HolmesGPT's own no-answer messages, a line, event, step or block that is not one of the
known shapes, a log without its start or its result, a tool call outside mcp/allowlist.json that was not denied, or
(claude-code) a tool set offered to the model that differs from the allowlist. What is not known is noted and the
rest of the log is still read, so that calls, tokens and cost of an invalid run are kept; only a log without init or
result is not read at all. A denied attempt is listed in `denied_calls` and does not make the run invalid.
agy does not give the model an MCP result over its inline limit (`results_saved`); runners/agy_result.py puts it back,
and a result that did not reach the model (`results_withheld`) makes the run invalid, as does a release of agy other
than the one in agy.version, on which that was measured. One that agy cut after 48 KiB
(`results_cut`) does not: the model is told and can ask for less. `results_open_attempts` counts
the model's requests for a saved file, all of them denied.
holmes-native keeps its own built-in toolsets (holmes.yaml), so no allowlist applies to it.

The values of ANTHROPIC_API_KEY and of the database password (DB_PASS_FILE, POSTGRES_URL) are replaced by *** in
the files <prefix>.* (the raw log is one of them), and in no other file, before anything else is read."""

import argparse
import json
import os
import re
import sys
from pathlib import Path
from urllib.parse import urlsplit

HERE = Path(__file__).resolve().parent
ALLOWLIST = HERE / "mcp" / "allowlist.json"
PRICES = HERE / "prices.json"
AGY_VERSION = HERE / "agy.version"


class Incomplete(ValueError):
    """The event log cannot be parsed completely."""


def allowed_tools(path=ALLOWLIST):
    """{"server/tool", ...} of the allowlist."""
    allow = json.loads(Path(path).read_text(encoding="utf-8"))
    return {f"{server}/{tool}" for server, spec in allow.items() for tool in spec["tools"]}


def json_lines(text, problems):
    """The objects of a JSON lines file; any other line is noted in `problems` and skipped."""
    events = []
    for n, line in enumerate(text.splitlines(), 1):
        if not line.strip():
            continue
        try:
            event = json.loads(line)
        except ValueError:
            event = None
        if isinstance(event, dict):
            events.append(event)
        else:
            problems.append(f"line {n} is not a JSON object")
    return events


def blank():
    return {
        "answer": "",
        "tool_calls": [],
        "denied_calls": [],
        "steps": None,
        "tokens_in": None,
        "tokens_out": None,
        "tokens_cached": None,
        "tokens_cache_write": None,
        "cost_usd": None,
        "offered": None,
        "charged": False,
        "problems": [],
    }


def claude_name(name):
    """mcp__server__tool -> server/tool; a built-in tool keeps its name under claude:."""
    parts = name.split("__", 2)
    return f"{parts[1]}/{parts[2]}" if len(parts) == 3 and parts[0] == "mcp" else f"claude:{name}"


# the shapes of the streams of Claude Code 2.1.355 and 2.1.356; anything else makes the run invalid
CLAUDE_EVENTS = {
    ("system", "init"),
    ("system", "thinking_tokens"),
    ("system", "api_retry"),
    ("system", "status"),
    ("system", "compact_boundary"),
    ("assistant", None),
    ("user", None),
    ("result", "success"),
    ("result", "error_max_turns"),
    ("rate_limit_event", None),
}
CLAUDE_BLOCKS = {"assistant": {"text", "thinking", "redacted_thinking", "tool_use"}, "user": {"tool_result", "text"}}
# the whole content of the error result of a call to a tool that is not offered (recorded from 2.1.356)
NO_SUCH_TOOL = "<tool_use_error>Error: No such tool available: "


def result_text(content):
    if isinstance(content, list):
        content = "".join(b.get("text", "") for b in content if isinstance(b, dict))
    return content if isinstance(content, str) else ""


def parse_claude(text, subscription=False):
    """`claude -p --output-format stream-json --verbose`. A subscription run that used an API key or paid extra usage is
    invalid, and its cost counts."""
    out = blank()
    calls, results, messages = {}, {}, set()
    inits, finals = [], []
    for e in json_lines(text, out["problems"]):
        kind, subtype = e.get("type"), e.get("subtype")
        if (kind, subtype) not in CLAUDE_EVENTS:
            out["problems"].append(f"unknown event {kind!r} {subtype!r}")
        if kind == "system" and subtype == "init":
            inits.append(e)
        elif kind == "result":
            finals.append(e)
        elif subscription and kind == "rate_limit_event":
            if (e.get("rate_limit_info") or {}).get("isUsingOverage") is not False:
                out["charged"] = True
                out["problems"].append("paid extra usage beyond the subscription")
        elif kind in CLAUDE_BLOCKS:
            message = e.get("message") or {}
            if kind == "assistant" and message.get("id"):
                messages.add(message["id"])
            content = message.get("content")
            if not isinstance(content, list):
                out["problems"].append(f"{kind} content is not a list")
                continue
            for block in content:
                if block.get("type") not in CLAUDE_BLOCKS[kind]:
                    out["problems"].append(f"unknown {kind} block {block.get('type')!r}")
                elif block["type"] == "tool_use":
                    calls[block["id"]] = claude_name(block["name"])
                elif block["type"] == "tool_result":
                    results[block["tool_use_id"]] = (bool(block.get("is_error")), result_text(block.get("content")))
    if not inits or not finals:
        raise Incomplete(f"{len(inits)} init and {len(finals)} result events")
    if len(inits) > 1 or len(finals) > 1:
        out["problems"].append(f"{len(inits)} init and {len(finals)} result events, expected one of each")
    init, result = inits[0], finals[-1]
    if subscription and init.get("apiKeySource") != "none":
        out["charged"] = True
        out["problems"].append(f"an API key was used: {init.get('apiKeySource')}")
    out["offered"] = [claude_name(t) for t in init.get("tools", [])]
    for server in init.get("mcp_servers", []):
        if server.get("status") != "connected":
            out["problems"].append(f"MCP server {server.get('name')} is {server.get('status')}")
    if result.get("is_error") is not False or result.get("subtype") != "success":
        out["problems"].append(f"result is {result.get('subtype')}, is_error {result.get('is_error')}")
    denied = {d.get("tool_use_id") for d in result.get("permission_denials") or []}
    for tool_id, name in calls.items():
        is_error, content = results.get(tool_id, (False, None))
        if tool_id in denied or (is_error and content.startswith(NO_SUCH_TOOL)):
            out["denied_calls"].append(name)
            continue
        if content is None:
            # asked for and neither answered nor denied: it may have run
            out["problems"].append(f"tool call without a result: {name}")
        out["tool_calls"].append(name)
    usage = result.get("modelUsage") or {}
    server = (result.get("usage") or {}).get("server_tool_use") or {}
    if any(server.values()):
        out["problems"].append("server-side tool use (web search or fetch)")
    if (result.get("subagent_stats") or {}).get("spawned"):
        out["problems"].append("a subagent was spawned")
    if usage:
        total = lambda key: sum(m.get(key, 0) for m in usage.values())  # noqa: E731
        out["tokens_cache_write"] = total("cacheCreationInputTokens")
        out["tokens_cached"] = total("cacheReadInputTokens")
        out["tokens_in"] = total("inputTokens") + out["tokens_cached"] + out["tokens_cache_write"]
        out["tokens_out"] = total("outputTokens")
    out["cost_usd"] = result.get("total_cost_usd") or None
    out["steps"] = len(messages)
    out["answer"] = result.get("result") or ""
    return out


def agy_name(tool, params):
    if tool == "call_mcp_tool":
        server, name = (str(params.get(k, "?")).strip('"') for k in ("ServerName", "ToolName"))
        return f"{server}/{name}"
    return f"agy:{tool}"


# the error of a call that a deny rule of the session settings refused, as recorded from agy 1.6.1 and 1.6.2
RULE_DENIAL = re.compile(
    r"permission check failed for (\w+) .*: Permission denied for \1\(.*\)\. Matches user-configured deny rule\.",
    re.DOTALL,
)
AGY_STEPS = {"user_input", "agent_response", "tool", "subagent", "error_message"}


def parse_agy(text, gate_log="", result_log=""):
    """`agy -p --output-format stream-json`; gate_log is what runners/agy_gate.py wrote, result_log what
    runners/agy_result.py wrote. A call is denied only when the gate refused that very call or a deny rule did; every
    other call ran and needs its own `allow`, in order. An MCP call that ran and has no output in the stream counts as
    given to the model only when result_log says restored or cut, or an inline result of no characters."""
    out = blank()
    steps, answers, inits, finals = {}, set(), 0, []
    for e in json_lines(text, out["problems"]):
        kind = e.get("event")
        if kind == "init":
            inits += 1
            continue
        if kind == "result":
            finals.append(e.get("result") or {})
            continue
        if kind != "step_update":
            out["problems"].append(f"unknown event {kind!r}")
            continue
        step = e.get("step_update") or {}
        step_type, index = step.get("step_type"), step.get("step_index")
        if step_type not in AGY_STEPS or step.get("state") not in ("ACTIVE", "DONE", "ERROR"):
            out["problems"].append(f"unknown step type or state {step_type!r} {step.get('state')!r}")
        if not isinstance(index, int):
            out["problems"].append("a step without step_index")
            continue
        if step_type in ("tool", "subagent"):
            seen = steps.setdefault(index, {})
            for key in ("step_type", "tool_name"):
                if step.get(key) and seen.get(key, step[key]) != step[key]:
                    out["problems"].append(f"step {index} changes its {key}")
            params = seen.get("params", {})
            new = (step.get("tool_info") or {}).get("parameters") or {}
            for key in ("ServerName", "ToolName"):
                if new.get(key) and params.get(key) and str(new[key]).strip('"') != str(params[key]).strip('"'):
                    out["problems"].append(f"step {index} changes its {key}")
            seen.update({k: v for k, v in step.items() if v not in (None, "", {})})
            seen["params"] = params | {k: v for k, v in new.items() if v}
        elif step_type == "agent_response" and step.get("usage"):
            answers.add(index)
    if not inits or not finals:
        raise Incomplete(f"{inits} init and {len(finals)} result events")
    if inits > 1 or len(finals) > 1:
        out["problems"].append(f"{inits} init and {len(finals)} result events, expected one of each")
    result = finals[-1]
    gate = [
        (agy_name(g.get("tool"), g.get("args") or {}), g.get("decision")) for g in json_lines(gate_log, out["problems"])
    ]
    if steps and not gate_log.strip():
        out["problems"].append("tool steps and no gate log")
    delivered = {r.get("step"): r for r in json_lines(result_log, out["problems"])}
    saved = withheld = cut = attempts = 0
    for index, step in sorted(steps.items()):
        info = step.get("tool_info") or {}
        tool = step.get("tool_name") or info.get("name")
        name = agy_name(tool, step["params"])
        state = step.get("state")
        if state not in ("DONE", "ERROR"):
            out["problems"].append(f"tool step {index} never ended: {name}")
        error = str((info.get("error") or {}).get("message", ""))
        by_rule = state == "ERROR" and RULE_DENIAL.fullmatch(error.strip()) is not None
        decision = gate.pop(0)[1] if gate and gate[0][0] == name else None
        if by_rule or (state == "ERROR" and decision == "deny"):
            out["denied_calls"].append(name)
            continue
        out["tool_calls"].append(name)
        if decision != "allow":
            out["problems"].append(f"ran without the gate's allow: {name}")
        if tool != "call_mcp_tool":
            continue
        line = delivered.get(index, {})
        how = line.get("delivered")
        # no output in the stream: agy saved it to a file, or something else kept it from the model
        empty = how == "inline" and line.get("chars") == 0
        if how in ("restored", "cut"):
            saved += 1
            cut += how == "cut"
        elif how not in (None, "inline") or (state in ("DONE", "ERROR") and not info.get("output") and not empty):
            saved += 1
            withheld += 1
    for step in steps.values():
        asked = step["params"]
        target = str(asked.get("Uri") or asked.get("AbsolutePath") or "")
        attempts += target.strip('"').endswith("/output.txt")
    out["results"] = {
        "results_saved": saved,
        "results_cut": cut,
        "results_withheld": withheld,
        "results_open_attempts": attempts,
    }
    if withheld:
        out["problems"].append(f"{withheld} MCP results did not reach the model")
    if gate:
        out["problems"].append("gate decisions without a tool step: " + ", ".join(g[0] for g in gate))
    usage = result.get("usage") or {}
    if usage:
        out["tokens_cached"] = usage.get("cache_read_tokens", 0)
        out["tokens_in"] = usage.get("input_tokens", 0) + out["tokens_cached"]
        out["tokens_out"] = usage.get("output_tokens", 0)
    out["steps"] = len(answers)
    out["answer"] = result.get("response") or ""
    if result.get("status") != "SUCCESS":
        out["problems"].append(f"result status {result.get('status')}")
    return out


def holmes_name(call):
    """server/tool of an MCP call; HolmesGPT namespaces a name that two servers share as <server>__<tool>."""
    server, name = call.get("toolset_name"), call.get("tool_name", "?")
    if not server:
        return name
    return f"{server}/{name.removeprefix(server + '__')}"


# what HolmesGPT 0.50.0 puts in place of an answer the model did not give (core/tool_calling_llm.py)
HOLMES_NO_ANSWER = ("The model declined to answer this request:", "The model ended its turn without an answer")


def parse_holmes(text, native=False):
    """`holmes ask --json-output-file`."""
    out = blank()
    try:
        data = json.loads(text)
    except ValueError as e:
        raise Incomplete("the output is not JSON") from e
    if not isinstance(data, dict) or "result" not in data or not isinstance(data.get("tool_calls"), list):
        raise Incomplete("no result or tool_calls in the output")
    recorded = set()
    for call in data["tool_calls"]:
        recorded.add(call.get("tool_call_id"))
        result = call.get("result") or {}
        if native:
            out["tool_calls"].append(call.get("tool_name"))
        elif str(result.get("error") or "").startswith("Failed to find tool "):
            out["denied_calls"].append(call.get("tool_name"))
        else:
            out["tool_calls"].append(holmes_name(call))
    if not data.get("num_compactions"):
        asked = {c.get("id") for m in data.get("messages") or [] for c in m.get("tool_calls") or []}
        if asked - recorded:
            out["problems"].append(f"{len(asked - recorded)} tool calls of the messages are not in tool_calls")
    out["answer"] = data.get("result") or ""
    finish_reason = (data.get("metadata") or {}).get("finish_reason")
    if out["answer"].startswith(HOLMES_NO_ANSWER):
        out["problems"].append("no answer")
    if finish_reason not in (None, "stop", "end_turn"):
        out["problems"].append(f"finish_reason {finish_reason}")
    out["steps"] = data.get("num_llm_calls")
    out["tokens_in"] = data.get("prompt_tokens") or None
    out["tokens_out"] = data.get("completion_tokens") or None
    out["tokens_cached"] = data.get("cached_tokens")
    out["tokens_cache_write"] = data.get("cache_creation_tokens")
    out["cost_usd"] = data.get("total_cost") or None
    return out


def computed_cost(parsed, model, prices):
    """USD from the token counts and prices.json, or None when a count or the model's price is unknown.
    tokens_in includes the cached and the cache-write tokens."""
    price = prices["models"].get(model.split("/")[-1])
    if price is None or parsed["tokens_in"] is None or parsed["tokens_out"] is None:
        return None
    cached, write = parsed["tokens_cached"] or 0, parsed["tokens_cache_write"] or 0
    fresh = parsed["tokens_in"] - cached - write
    usd = fresh * price["input"] + cached * price["cache_read"] + write * price["cache_write"]
    return round((usd + parsed["tokens_out"] * price["output"]) / 1e6, 6)


def cost(runner, parsed, model, prices, subscription=False):
    """(cost_usd, cost_source): reported by the harness, else computed, else unknown; none on a subscription."""
    if runner == "agy" or (subscription and not parsed["charged"]):
        return None, "subscription"
    if parsed["cost_usd"] is not None:
        return parsed["cost_usd"], "reported"
    usd = computed_cost(parsed, model, prices)
    return usd, None if usd is None else "computed"


def verdict(runner, parsed, allow):
    """None, or why the run is invalid."""
    if not isinstance(parsed["answer"], str):
        parsed["problems"].append("the answer is not text")
        parsed["answer"] = ""
    reasons = list(dict.fromkeys(parsed["problems"]))
    if not parsed["answer"].strip():
        reasons.append("no answer")
    if runner != "holmes-native":
        foreign = sorted(set(parsed["tool_calls"]) - allow)
        if foreign:
            reasons.append("executed outside the allowlist: " + ", ".join(foreign))
        if parsed["offered"] is not None and set(parsed["offered"]) != allow:
            extra, missing = set(parsed["offered"]) - allow, allow - set(parsed["offered"])
            reasons.append(f"offered tools differ from the allowlist: extra {sorted(extra)}, missing {sorted(missing)}")
    return "; ".join(reasons) or None


def evaluate(runner, raw, gate_log, model, allow, prices, status=0, subscription=False, result_log="", version=None):
    """(the run.json fields taken from the log, the answer text)."""
    try:
        if runner == "claude-code":
            parsed = parse_claude(raw, subscription)
        elif runner == "agy":
            parsed = parse_agy(raw, gate_log, result_log)
        else:
            parsed = parse_holmes(raw, native=runner == "holmes-native")
        invalid = verdict(runner, parsed, allow)
    except (Incomplete, KeyError, TypeError, AttributeError) as e:
        parsed = blank()
        detail = str(e) if isinstance(e, Incomplete) else f"{type(e).__name__}"
        invalid = f"event log cannot be parsed completely: {detail}"
    if runner == "agy" and version is not None:
        measured = AGY_VERSION.read_text(encoding="utf-8").strip()
        if version != measured:
            other = f"agy {version or 'of an unknown version'}, large MCP results were measured on {measured}"
            invalid = "; ".join(filter(None, [other, invalid]))
    if status:
        invalid = "; ".join(filter(None, [f"the harness exited {status}", invalid]))
    usd, source = cost(runner, parsed, model, prices, subscription)
    fields = {k: parsed[k] for k in ("steps", "tool_calls", "denied_calls", "tokens_in", "tokens_out", "tokens_cached")}
    fields.update({"cost_usd": usd, "cost_source": source, "invalid": invalid})
    fields.update(parsed.get("results", {}))
    if subscription:
        # what the harness says the same tokens cost on an API key; nothing was charged
        fields["list_cost_usd"] = parsed["cost_usd"]
    return fields, parsed["answer"]


def secrets_of(env):
    values = [env.get("ANTHROPIC_API_KEY", ""), urlsplit(env.get("POSTGRES_URL", "")).password or ""]
    path = env.get("DB_PASS_FILE")
    if path and Path(path).is_file():
        values.append(Path(path).read_text(encoding="utf-8").strip())
    return [v for v in values if len(v) >= 8]


def scrub(paths, secrets):
    """Replace every secret value by *** in the files."""
    for path in paths:
        data = path.read_bytes()
        clean = data
        for s in secrets:
            clean = clean.replace(s.encode(), b"***")
        if clean != data:
            path.write_bytes(clean)
            print(f"runlog.py: a secret value was masked in {path.name}", file=sys.stderr)


def main():
    ap = argparse.ArgumentParser()
    for name in ("runner", "version", "model", "effort", "exit", "raw", "prefix"):
        ap.add_argument(f"--{name}", required=True)
    ap.add_argument("--subscription", action="store_true")
    args = ap.parse_args()
    prefix, raw = Path(args.prefix), Path(args.raw)
    scrub([p for p in prefix.parent.glob(prefix.name + ".*") if p.is_file()], secrets_of(os.environ))
    text = raw.read_text(encoding="utf-8", errors="replace") if raw.is_file() else ""
    gate = Path(f"{prefix}.gate.jsonl")
    gate_log = gate.read_text(encoding="utf-8") if gate.is_file() else ""
    results = Path(f"{prefix}.results.jsonl")
    result_log = results.read_text(encoding="utf-8") if results.is_file() else ""
    prices = json.loads(PRICES.read_text(encoding="utf-8"))
    fields, answer = evaluate(
        args.runner,
        text,
        gate_log,
        args.model,
        allowed_tools(),
        prices,
        int(args.exit),
        args.subscription,
        result_log,
        args.version,
    )
    Path(f"{prefix}.answer.txt").write_text(answer + ("\n" if answer else ""), encoding="utf-8")
    row = {
        "runner": args.runner,
        "runner_version": args.version,
        "model": args.model,
        "effort": None if args.effort == "none" else args.effort,
        "exit": int(args.exit),
        **fields,
    }
    Path(f"{prefix}.run.json").write_text(json.dumps(row) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
