#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Grade one agent answer against an answer key (ADR 0012, roadmap L2).

usage: judge.py ANSWER_KEY.yaml ANSWER_TEXT_FILE

The judge model gets only the answer key and the answer text: no model name, no arm, no tool log.
It is claude-opus-5-5 through the Anthropic Messages API (urllib, standard library only; the
anthropic SDK is not installed), temperature 0 (the API answers 400 "temperature is deprecated for this
model" for claude-opus-5-5 on 2026-12-21; the request is then repeated without it and judge_temperature is
null), ANTHROPIC_API_KEY from the environment.

stdout: one JSON object {facts: [{id, met, quote}], root_cause_correct, score, judge_model,
judge_input_tokens, judge_output_tokens, judge_cost_usd}. Exit 2 on a failure.

Cost: the per-token prices below are the LiteLLM cost map entry for claude-opus-5-5 as shipped
with holmesgpt 0.50.0 (assumption: they match the current price list).
"""

import json
import os
import re
import sys
import time
import urllib.error
import urllib.request

MODEL = "claude-opus-5-5"
PRICE_IN, PRICE_OUT = 4e-06, 2e-05  # USD per token
API = "https://api.anthropic.com/v1/messages"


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


def main():
    if len(sys.argv) != 3:
        die("usage: judge.py ANSWER_KEY.yaml ANSWER_TEXT_FILE")
    apikey = os.environ.get("ANTHROPIC_API_KEY", "")
    if not apikey:
        die("ANTHROPIC_API_KEY is not set (run under `opwith obenhub-llm`)")
    key = load_key(sys.argv[1])
    with open(sys.argv[2], encoding="utf-8") as f:
        answer = f.read()
    resp = call(build_prompt(key, answer), apikey)
    text = "".join(b.get("text", "") for b in resp.get("content", []) if b.get("type") == "text")
    facts, root_cause_correct = parse_verdict(text, key)
    usage = resp.get("usage", {})
    tin, tout = usage.get("input_tokens", 0), usage.get("output_tokens", 0)
    out = {
        "facts": facts,
        "root_cause_correct": root_cause_correct,
        "score": round(sum(x["met"] for x in facts) / len(facts), 4),
        "judge_model": MODEL,
        "judge_temperature": 0 if resp.get("_temperature", True) else None,
        "judge_input_tokens": tin,
        "judge_output_tokens": tout,
        "judge_cost_usd": round(tin * PRICE_IN + tout * PRICE_OUT, 6),
    }
    print(json.dumps(out))


if __name__ == "__main__":
    main()
