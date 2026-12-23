#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Grade one agent answer against an answer key (ADR 0012, roadmap L2).

usage: judge.py ANSWER_KEY.yaml ANSWER_TEXT_FILE | judge.py --check

The judge model gets only the answer key and the answer text: no model name, no arm, no tool log.
It is claude-opus-5-5 through the Anthropic Messages API (urllib, standard library only; the
anthropic SDK is not installed), temperature 0 (the API answers 400 "temperature is deprecated for this
model" for claude-opus-5-5 on 2026-12-21; the request is then repeated without it and judge_temperature is
null), ANTHROPIC_API_KEY from the environment. JUDGE_AUTH=subscription (default api) asks the same model with the
same prompt through Claude Code on the person's own login instead, as the claude-code runner does; the harness adds
its own text to the prompt and temperature cannot be set. --check only tests that the chosen way is usable.

stdout: one JSON object {facts: [{id, met, quote}], root_cause_correct, score, judge_model,
judge_input_tokens, judge_output_tokens, judge_cost_usd, judge_cost_source}. Exit 2 on a failure. On a subscription
judge_cost_usd is null. When Claude Code reports that a key or paid extra usage was used all the same there is no
verdict: exit 2 with {judge_error, judge_cost_usd (null when not reported), judge_cost_source "charged"} on stdout.

Cost: the per-token prices below are the LiteLLM cost map entry for claude-opus-5-5 as shipped
with holmesgpt 0.50.0 (assumption: they match the current price list).
"""

import importlib.util
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

MODEL = "claude-opus-5-5"
PRICE_IN, PRICE_OUT = 4e-06, 2e-05  # USD per token
API = "https://api.anthropic.com/v1/messages"
HERE = pathlib.Path(__file__).resolve().parent
# the release the runner is pinned to; common.sh's helpers keep keys, CLAUDE.md files and memory out
CLAUDE = """. "$0/runners/common.sh"
bin=$(claude_bin 2.1.356) || { echo "no Claude Code 2.1.356 on the host" >&2; exit 69; }
claude_login "$bin" || { echo "Claude Code is not on a claude.ai login; a key could be charged" >&2; exit 69; }
[ $# -gt 0 ] || exit 0
claude_env timeout -k 10 180 "$bin" "$@"
"""


def die(msg):
    print(f"judge.py: {msg}", file=sys.stderr)
    sys.exit(2)


def scalar(s):
    s = s.strip()
    if len(s) >= 2 and s[0] == s[-1] and s[0] in "\"'":
        s = s[1:-1]
    return s


def load_key(path):
    """The answer key subset of YAML: `scenario:`, `root_cause:`, the optional `page:` and `question:` of run.sh (not
    sent to the judge), and `facts:` with `- id:` items whose `text:` and `source:` are single-line scalars. Comments
    start a line with #."""
    key = {"facts": []}
    cur = None
    with open(path, encoding="utf-8") as f:
        for raw in f:
            line = raw.rstrip("\n")
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            m = re.match(r"^(scenario|root_cause|page|question):\s*(.+)$", line)
            if m:
                key[m.group(1)] = scalar(m.group(2))
                continue
            if line.strip() == "facts:":
                continue
            m = re.match(r"^\s+- id:\s*(.+)$", line)
            if m:
                cur = {"id": scalar(m.group(1))}
                key["facts"].append(cur)
                continue
            m = re.match(r"^\s+(text|source):\s*(.+)$", line)
            if m and cur is not None:
                cur[m.group(1)] = scalar(m.group(2))
                continue
            die(f"{path}: cannot read line: {line}")
    if "root_cause" not in key or not key["facts"] or any("text" not in x for x in key["facts"]):
        die(f"{path}: needs root_cause and facts with id and text")
    return key


def build_prompt(key, answer):
    facts = "\n".join(f"- {x['id']}: {x['text']}" for x in key["facts"])
    return (
        "You grade the final answer of an engineer who investigated a PostgreSQL incident. "
        "Below are the answer key and the answer. Judge only against the key.\n\n"
        f"ROOT CAUSE (key): {key['root_cause']}\n\nREQUIRED FACTS (key):\n{facts}\n\n"
        "RULES: a fact is met only if the answer states it or states something that clearly implies it "
        "(an exact name must match; a number may be rounded). A fact the answer only hedges as one of "
        "several possibilities, or that contradicts the key, is not met. root_cause_correct is true only "
        "if the answer's main conclusion is the key's root cause, not merely a related symptom. "
        "quote is a short verbatim excerpt of the answer that supports the verdict, or an empty string.\n\n"
        f"ANSWER:\n<<<\n{answer}\n>>>\n\n"
        'Reply with JSON only, no other text: {"facts": [{"id": "...", "met": true, "quote": "..."}], '
        '"root_cause_correct": true}. Include every required fact id exactly once.'
    )


def parse_verdict(text, key):
    """The judge's verdict from its reply text, strictly: the first JSON object that decodes to a dict with a
    `facts` list; every fact a dict with a known, unique id and a boolean `met`; every key fact present;
    `root_cause_correct` a boolean. Returns ([{id, met, quote}] in key order, root_cause_correct); exit 2 otherwise."""
    dec = json.JSONDecoder()
    verdict = None
    for m in re.finditer(r"\{", text):
        try:
            obj, _ = dec.raw_decode(text, m.start())
        except ValueError:
            continue
        if isinstance(obj, dict) and "facts" in obj:
            verdict = obj
            break
    if verdict is None:
        die(f"no JSON object with facts in the judge reply: {text[:200]}")
    items = verdict["facts"]
    if not isinstance(items, list) or not all(isinstance(x, dict) for x in items):
        die("judge reply: facts is not a list of objects")
    known = {k["id"] for k in key["facts"]}
    by_id = {}
    for x in items:
        i = x.get("id")
        if not isinstance(i, str) or i not in known:
            die(f"judge reply has an unknown fact id: {i!r}")
        if i in by_id:
            die(f"judge reply has fact {i} twice")
        if x.get("met") is not True and x.get("met") is not False:
            die(f"judge reply: met of {i} is not a boolean: {x.get('met')!r}")
        by_id[i] = x
    facts = []
    for k in key["facts"]:
        v = by_id.get(k["id"])
        if v is None:
            die(f"judge reply lacks fact {k['id']}")
        facts.append({"id": k["id"], "met": v["met"], "quote": str(v.get("quote", ""))[:400]})
    rcc = verdict.get("root_cause_correct")
    if rcc is not True and rcc is not False:
        die(f"judge reply: root_cause_correct is not a boolean: {rcc!r}")
    return facts, rcc


def call(prompt, apikey, temperature=True):
    req_body = {"model": MODEL, "max_tokens": 1500, "messages": [{"role": "user", "content": prompt}]}
    if temperature:
        req_body["temperature"] = 0
    body = json.dumps(req_body).encode()
    req = urllib.request.Request(
        API,
        data=body,
        method="POST",
        headers={"x-api-key": apikey, "anthropic-version": "2023-06-01", "content-type": "application/json"},
    )
    for attempt in range(4):
        try:
            with urllib.request.urlopen(req, timeout=120) as r:
                resp = json.load(r)
                resp["_temperature"] = temperature
                return resp
        except urllib.error.HTTPError as e:
            if e.code in (429, 500, 502, 503, 529) and attempt < 3:
                time.sleep(5 * (attempt + 1))
                continue
            msg = e.read()[:300].decode("utf-8", "replace")
            if e.code == 400 and temperature and "temperature" in msg:
                # 2026-12-21: claude-opus-5-5 answers 400 "`temperature` is deprecated for this model"
                return call(prompt, apikey, temperature=False)
            die(f"HTTP {e.code}: {msg}")
        except (urllib.error.URLError, TimeoutError) as e:
            if attempt < 3:
                time.sleep(5 * (attempt + 1))
                continue
            die(f"network: {e}")


def claude(args, prompt=""):
    """-> (exit code, stdout, stderr)"""
    with tempfile.TemporaryDirectory() as cwd:
        cmd = ["bash", "-c", CLAUDE, str(HERE), *args]
        p = subprocess.run(cmd, input=prompt, capture_output=True, text=True, errors="replace", cwd=cwd)
    return p.returncode, p.stdout, p.stderr


def charge(stream):
    """What was charged in spite of the login, read from every event that is there, also when the run broke off:
    None, or (reason, cost in USD or None)."""
    reason = usd = None
    for line in stream.split("\n"):
        try:
            e = json.loads(line)
        except ValueError:
            continue
        if not isinstance(e, dict):
            continue
        if e.get("type") == "rate_limit_event" and (e.get("rate_limit_info") or {}).get("isUsingOverage") is not False:
            reason = "paid extra usage beyond the subscription"
        if e.get("subtype") == "init" and e.get("apiKeySource") != "none":
            reason = "an API key was used"
        if e.get("type") == "result":
            usd = e.get("total_cost_usd") or None
    return reason and (reason, usd)


def call_subscription(prompt):
    """-> (reply text, tokens in, tokens out)"""
    spec = importlib.util.spec_from_file_location("runlog", HERE / "runlog.py")
    runlog = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(runlog)
    args = ["-p", "--model", MODEL, "--tools", "", "--strict-mcp-config", "--permission-mode", "dontAsk"]
    args += ["--setting-sources", "", "--disable-slash-commands", "--no-chrome", "--no-session-persistence"]
    args += ["--system-prompt", "You are a strict grader.", "--max-turns", "1"]
    args += ["--output-format", "stream-json", "--verbose"]
    rc, stream, err = claude(args, prompt)
    if charged := charge(stream):
        reason, usd = charged
        print(json.dumps({"judge_error": reason, "judge_cost_usd": usd, "judge_cost_source": "charged"}))
        die(reason)
    if rc:
        die(f"Claude Code exit {rc}: {(err or stream)[-300:]}")
    try:
        r = runlog.parse_claude(stream, subscription=True)
    except runlog.Incomplete as e:
        die(f"Claude Code: {e}")
    if r["problems"]:
        die(f"Claude Code: {'; '.join(r['problems'])}")
    models = [m for e in runlog.json_lines(stream, []) if e.get("type") == "result" for m in e.get("modelUsage") or {}]
    if models != [MODEL]:
        die(f"Claude Code: answered by {models}, not {MODEL}")
    return r["answer"], r["tokens_in"], r["tokens_out"]


def main():
    auth = os.environ.get("JUDGE_AUTH") or "api"
    if auth not in ("api", "subscription"):
        die("JUDGE_AUTH is neither api nor subscription")
    apikey = os.environ.get("ANTHROPIC_API_KEY", "")
    if auth == "api" and not apikey:
        die("ANTHROPIC_API_KEY is not set (run under `opwith obenhub-llm`)")
    if sys.argv[1:] == ["--check"]:
        if auth == "subscription":
            rc, _, err = claude([])
            if rc:
                die(err.strip()[-300:])
        return
    if len(sys.argv) != 3:
        die("usage: judge.py ANSWER_KEY.yaml ANSWER_TEXT_FILE | judge.py --check")
    key = load_key(sys.argv[1])
    with open(sys.argv[2], encoding="utf-8") as f:
        answer = f.read()
    temperature = None
    if auth == "subscription":
        text, tin, tout = call_subscription(build_prompt(key, answer))
        usd, source = None, "subscription"
    else:
        resp = call(build_prompt(key, answer), apikey)
        text = "".join(b.get("text", "") for b in resp.get("content", []) if b.get("type") == "text")
        usage = resp.get("usage", {})
        tin, tout = usage.get("input_tokens", 0), usage.get("output_tokens", 0)
        usd, source = round(tin * PRICE_IN + tout * PRICE_OUT, 6), "computed"
        temperature = 0 if resp.get("_temperature", True) else None
    facts, root_cause_correct = parse_verdict(text, key)
    out = {
        "facts": facts,
        "root_cause_correct": root_cause_correct,
        "score": round(sum(x["met"] for x in facts) / len(facts), 4),
        "judge_model": MODEL,
        "judge_temperature": temperature,
        "judge_input_tokens": tin,
        "judge_output_tokens": tout,
        "judge_cost_usd": usd,
        "judge_cost_source": source,
    }
    print(json.dumps(out))


if __name__ == "__main__":
    main()
