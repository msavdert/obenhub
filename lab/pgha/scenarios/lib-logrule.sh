#!/usr/bin/env bash
# Used by filesystem-shutdown.sh and file-descriptors.sh (source after lib.sh): the two halves of a
# host log rule, read from packs/host/log-rules.yml, so that no scenario keeps a copy of a filter.

HOST_LOG_RULES=$LAB_DIR/../../packs/host/log-rules.yml

# log_rule_halves ALERT: two lines, the LogsQL filters of the two halves of the alert's expression.
# It reads the form `_time:5m PREFIX ((A) or (B)) | ...`, PREFIX possibly empty; a line is PREFIX and
# one of A, B. Any other form is an error. Parentheses inside quoted strings are not read as such.
log_rule_halves() {
  python3 -I -c '
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r"- alert: " + sys.argv[2] + r"\n\s+expr: \x27(.*)\x27\n", text)
if not m:
    sys.exit("no single-quoted expr for " + sys.argv[2])
query = m.group(1).replace("\x27\x27", "\x27").split(" | ")[0]
if not query.startswith("_time:5m "):
    sys.exit("expr does not start with _time:5m")
query = query[len("_time:5m "):]


def groups(s):
    """(start, end) of the parenthesised groups at the top level of s."""
    found, depth, start, quoted = [], 0, 0, False
    for i, c in enumerate(s):
        if c == chr(34):
            quoted = not quoted
        elif not quoted and c == "(":
            if depth == 0:
                start = i
            depth += 1
        elif not quoted and c == ")":
            depth -= 1
            if depth == 0:
                found.append((start, i + 1))
    return found


outer = groups(query)
if not outer or outer[-1][1] != len(query):
    sys.exit("expr does not end in a group")
start, end = outer[-1]
prefix, body = query[:start], query[start + 1:end - 1]
halves = groups(body)
if len(halves) != 2 or halves[0][0] != 0 or halves[1][1] != len(body) or body[halves[0][1]:halves[1][0]] != " or ":
    sys.exit("expr is not ((A) or (B))")
for a, b in halves:
    print(prefix + body[a + 1:b - 1])
' "$HOST_LOG_RULES" "$1"
}
