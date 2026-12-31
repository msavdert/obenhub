# SPDX-License-Identifier: Apache-2.0
"""Read the alert rules of the packs and the alerts the lab scenarios expect.

The rule files write one alert as `- alert: Name`, an `expr` (one line or a
block scalar), `for`, `labels.severity` and `annotations` with one-line
values. This reads exactly that shape with the standard library (PyYAML is not
a dependency of the repo scripts, so a regex reader it is). Comments inside a
rule are ignored. Anything else fails closed instead of being skipped: a
separate, looser guard finds every YAML key `alert:` in the file (any
indentation, with or without the list dash, also in flow style), and each one
must be exactly `- alert: Name` (a bare name, no quotes, no trailing comment,
the first key of its list item); annotation values must be one line (a block
scalar or a continuation line is an error).

Two tiers of one alert (one name, two severities) are two entries here. A
pack's alerts come from its rules.yml (MetricsQL, vmalert) and its
log-rules.yml (LogsQL, vmalert-logs), read the same way.
"""

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ALERT = re.compile(r"^(\s*)- alert:\s+([A-Za-z_][A-Za-z0-9_]*)\s*$")
# the independent guard: any `alert:` key, whatever the shape around it
LOOSE_ALERT = re.compile(r"^\s*(-\s+)?alert\s*:|[{,]\s*alert\s*:")
BLOCK_SCALAR = re.compile(r"^[|>][+-]?\d*[+-]?$")
SHAPE = "write the alert as `- alert: Name` (bare name, no quotes, no trailing comment, first key of the list item)"


def loose_alert_lines(lines):
    """Line numbers (1-based) of every `alert:` key in the text, comments excluded."""
    return [n for n, line in enumerate(lines, 1) if not line.lstrip().startswith("#") and LOOSE_ALERT.search(line)]


KEY = re.compile(r"^(\s*)([A-Za-z_][\w.]*):\s?(.*)$")


def scalar(text):
    text = text.strip()
    if len(text) >= 2 and text[0] == text[-1] == "'":
        return text[1:-1].replace("''", "'")
    if len(text) >= 2 and text[0] == text[-1] == '"':
        return text[1:-1]
    return text


def parse_rules(path):
    """Return the alerts of one rules file: dicts with name, severity, for, expr, annotations, line."""
    lines = Path(path).read_text(encoding="utf-8").split("\n")
    alerts = []
    for n in loose_alert_lines(lines):
        if not ALERT.match(lines[n - 1]):
            sys.exit(f"{path}:{n}: unsupported alert shape `{lines[n - 1].strip()}`: {SHAPE}")
    i = 0
    while i < len(lines):
        m = ALERT.match(lines[i])
        if not m:
            i += 1
            continue
        indent = len(m.group(1))
        alert = {"name": m.group(2), "line": i + 1, "for": "", "severity": "", "expr": "", "annotations": {}}
        j = i + 1
        section = None
        while j < len(lines):
            raw = lines[j]
            if raw.strip() == "" or raw.lstrip().startswith("#"):
                j += 1
                continue
            lead = len(raw) - len(raw.lstrip())
            # the next rule or group ends this one
            if lead <= indent:
                break
            k = KEY.match(raw)
            if k and lead == indent + 2:
                key, value = k.group(2), k.group(3)
                section = key
                if key == "expr":
                    if BLOCK_SCALAR.match(value.strip()):
                        body = []
                        j += 1
                        while j < len(lines) and (
                            lines[j].strip() == "" or len(lines[j]) - len(lines[j].lstrip()) > indent + 2
                        ):
                            body.append(lines[j])
                            j += 1
                        dedent = min((len(b) - len(b.lstrip()) for b in body if b.strip()), default=0)
                        alert["expr"] = "\n".join(b[dedent:] for b in body).strip("\n")
                        section = None
                        continue
                    alert["expr"] = scalar(value)
                elif key == "for":
                    alert["for"] = scalar(value)
            elif k and lead == indent + 4 and section == "labels" and k.group(2) == "severity":
                alert["severity"] = scalar(k.group(3))
            elif k and lead == indent + 4 and section == "annotations":
                if BLOCK_SCALAR.match(k.group(3).strip()):
                    sys.exit(
                        f"{path}:{j + 1}: annotation {k.group(2)} is a block scalar ({k.group(3).strip()}); write a one-line value"
                    )
                alert["annotations"][k.group(2)] = scalar(k.group(3))
            elif section == "annotations" and lead > indent + 4:
                sys.exit(f"{path}:{j + 1}: annotation value continues on a second line; write a one-line value")
            j += 1
        alerts.append(alert)
        i = j
    found = len(loose_alert_lines(lines))
    if found != len(alerts):
        sys.exit(f"{path}: {found} `alert:` keys, {len(alerts)} parsed; {SHAPE}")
    return alerts


LIMIT_NAME = re.compile(r"obenhub\.[a-z0-9_.]*\.limit(?![\w.])")
# The one form of a threshold (C4): <expr> <op> on() group_left() (<series>{<selector>} or on() vector(<default>))
LIMIT_FORM = re.compile(
    r"(?P<op>>=|<=|>|<) on\(\) group_left\(\) \("
    r"(?P<series>obenhub\.[a-z0-9_.]*\.limit)(?P<sel>\{[^{}]*\})? or on\(\) vector\((?P<default>[0-9]+(?:\.[0-9]+)?)\)\)"
)
# A limit without a default, of an alert that a site opts into: the rules file declares the series with a line
# `# no-default <series>`, and the expression compares with `<op> on() group_left() <series>` and may gate a part
# that compares nothing with `and on() <series>`. A series without that line keeps the one form above.
NO_DEFAULT_LINE = re.compile(r"^# no-default (obenhub\.[a-z0-9_.]*\.limit)$")
NO_DEFAULT_FORM = re.compile(
    r"(?:(?P<op>>=|<=|>|<) on\(\) group_left\(\)|\band on\(\)) (?P<series>obenhub\.[a-z0-9_.]*\.limit)(?![\w.{])"
)
UNIT_LINE = re.compile(r"^# unit (obenhub\.[a-z0-9_.]*\.limit) (\S+)$")
OPS = {">": "above", ">=": "at or above", "<": "below", "<=": "at or below"}


def alert_limits(path, alert):
    """The limit series an alert's expression reads, as dicts (series, selector, default, op), in expression order.

    Every `obenhub.*.limit` name in an expression must sit in the one form
    `<op> on() group_left() (<series>{<selector>} or on() vector(<default>))`
    (whitespace is free, tokens are not); anything else exits with the alert named.
    A series the file declares `# no-default` is read in NO_DEFAULT_FORM instead; its
    default is None.
    """
    expr = " ".join(alert["expr"].split())
    names = LIMIT_NAME.findall(expr)
    found = list(LIMIT_FORM.finditer(expr))
    opted = []
    if names and NO_DEFAULT_FORM.search(expr):
        declared = no_defaults(path)
        opted = [m for m in NO_DEFAULT_FORM.finditer(expr) if m["series"] in declared]
        if any(m["series"] in declared for m in found):
            sys.exit(
                f"{path}:{alert['line']}: {alert['name']}: a `# no-default` series has a default in the expression"
            )
    if len(found) + len(opted) != len(names):
        sys.exit(
            f"{path}:{alert['line']}: {alert['name']}: {len(names)} obenhub.*.limit names but {len(found)} in the form "
            "`<op> on() group_left() (obenhub.<component>.<thing>.limit{...} or on() vector(<default>))`"
        )
    return [
        {"series": m["series"], "selector": (m["sel"] or "")[1:-1], "default": m["default"], "op": m["op"]}
        for m in found
    ] + [{"series": m["series"], "selector": "", "default": None, "op": m["op"]} for m in opted if m["op"]]


def no_defaults(path):
    """The series a rules file declares with a `# no-default <series>` line."""
    return {m[1] for line in Path(path).read_text(encoding="utf-8").split("\n") if (m := NO_DEFAULT_LINE.match(line))}


def units(path):
    """{series: unit} from the `# unit obenhub.<...>.limit <unit>` lines of a rules file."""
    found = {}
    for line in Path(path).read_text(encoding="utf-8").split("\n"):
        m = UNIT_LINE.match(line)
        if m:
            if m.group(1) in found:
                sys.exit(f"{path}: unit of {m.group(1)} given twice")
            found[m.group(1)] = m.group(2)
    return found


# The one form of a limit in a description: vmalert puts the limit in force into the text when it sends
# the alert, and the else branch is the rule's default, in the same style.
#   {{ with query "<series>" }}{{ . | first | value | <format> }}<unit>{{ else }}<default><unit>{{ end }}
# The argument is in backticks when it has a selector: `<series>{severity="warning"}`.
QUERY_FORM = re.compile(
    r"\{\{ with query (?P<q>\\?\"|`)(?P<series>obenhub\.[a-z0-9_.]*\.limit)(?:\{(?P<sel>[^{}]*)\})?(?P=q) \}\}"
    r"\{\{ \. \| first \| value \| (?P<format>humanize1024|humanizePercentage|humanizeDuration|printf \\?\"%\.10g\\?\") \}\}"
    r"(?P<unit>[^{}]*)\{\{ else \}\}(?P<default>[^{}]*)\{\{ end \}\}"
)
# The form of a limit without a default in a description: no else branch, there is nothing to state.
#   {{ with query `<series>` }}{{ . | first | value | <format> }}<unit>{{ end }}
NO_DEFAULT_QUERY_FORM = re.compile(
    r"\{\{ with query (?P<q>\\?\"|`)(?P<series>obenhub\.[a-z0-9_.]*\.limit)(?P=q) \}\}"
    r"\{\{ \. \| first \| value \| (?:humanize1024|humanizePercentage|humanizeDuration|printf \\?\"%\.10g\\?\") \}\}"
    r"(?P<unit>[^{}]*)\{\{ end \}\}"
)
QUERY_ACTION = re.compile(r"\{\{(?:(?!\}\}).)*?\bquery\b")
# The one form of a query that is no limit: a value, or one label, of a series that vmalert looks up with the
# alert's labels when it sends the alert. The else branch is the text for an empty result.
#   {{ with query (printf `<query with %q>` (index $labels "<label>") ...) }}<text>{{ . | first | <take> }}<text>{{ else }}<text>{{ end }}
# <take> is `value | printf "%.10g"` or `label "<label>"`.
LOOKUP_FORM = re.compile(
    r"\{\{ with query \(printf `(?P<query>[^`]*)`(?: \(index \$labels (?P<q>\\?\")[A-Za-z_][\w.]*(?P=q)\))+\) \}\}"
    r"(?P<before>[^{}]*)"
    r"\{\{ \. \| first \| (?:value \| printf \\?\"%\.10g\\?\"|label \\?\"(?P<label>[A-Za-z_][\w.]*)\\?\") \}\}"
    r"(?P<after>[^{}]*)\{\{ else \}\}(?P<none>[^{}]*)\{\{ end \}\}"
)
BINARY = {"Ki": 2**10, "Mi": 2**20, "Gi": 2**30, "Ti": 2**40}


def default_value(text, fmt, unit):
    """The number the else branch states, or None when it is not in the style of the value branch."""
    if fmt == "humanize1024":
        m = re.fullmatch(r"([0-9]+(?:\.[0-9]+)?)(Ki|Mi|Gi|Ti)?", text.removesuffix("B"))
        if unit != "B" or not text.endswith("B") or not m:
            return None
        return float(m[1]) * BINARY.get(m[2], 1)
    if fmt == "humanizePercentage":
        m = re.fullmatch(r"([0-9]+(?:\.[0-9]+)?)%", text)
        return float(m[1]) / 100 if m and not unit else None
    if fmt == "humanizeDuration":
        m = re.fullmatch(r"(?:(\d+)d )?(?:(\d+)h )?(?:(\d+)m )?(\d+)s", text)
        if not m or unit:
            return None
        seconds = sum(int(n or 0) * scale for n, scale in zip(m.groups(), (86400, 3600, 60, 1), strict=True))
        return float(seconds) if seconds and duration_text(seconds) == text else None
    m = re.fullmatch(r"([0-9]+(?:\.[0-9]+)?)" + re.escape(unit), text)
    return float(m[1]) if m else None


def duration_text(seconds):
    """What vmalert's humanizeDuration prints for a whole number of seconds of at least one."""
    minutes, s = divmod(seconds, 60)
    hours, m = divmod(minutes, 60)
    days, h = divmod(hours, 24)
    if days:
        return f"{days}d {h}h {m}m {s}s"
    if h:
        return f"{h}h {m}m {s}s"
    return f"{m}m {s}s" if m else f"{s}s"


def render_annotation(path, tiers, key, text):
    """One annotation of an alert (all its tiers) as a reader of the reference page should see it.

    Each limit query becomes `<default> (unless the lab sets <series>)`. Exits when a query names a
    series or selector that no tier's expression reads, when its default is not the expression's
    `vector(<default>)`, or when the text calls `query` in any other form than this and the lookup
    form (LOOKUP_FORM, which must not read a limit series). A lookup becomes `<label or value>,
    looked up when the alert is sent` in angle brackets, with the text of the else branch after it.
    """
    where = f"{path}:{tiers[0]['line']}: {tiers[0]['name']}: {key}"
    read = {}
    opted = set()
    for tier in tiers:
        for lim in alert_limits(path, tier):
            if lim["default"] is None:
                opted.add(lim["series"])
            else:
                read.setdefault((lim["series"], lim["selector"]), set()).add(float(lim["default"]))
    if QUERY_ACTION.search(LOOKUP_FORM.sub("", NO_DEFAULT_QUERY_FORM.sub("", QUERY_FORM.sub("", text)))):
        sys.exit(
            f"{where}: `query` is used outside the forms "
            '`{{ with query "<series>" }}{{ . | first | value | <format> }}<unit>{{ else }}<default>{{ end }}` and '
            '`{{ with query (printf `<query>` (index $labels "<label>")) }}...{{ else }}<text>{{ end }}`'
        )

    def looked_up(m):
        if LIMIT_NAME.search(m["query"]):
            sys.exit(f"{where}: a limit series is read by the limit form only, not by a lookup")
        found = f"{m['before']}<{m['label'] or 'the value'}, looked up when the alert is sent>{m['after']}"
        return f"{found} [or, when nothing is found: {m['none'] or 'no text'}]"

    def render(m):
        key = (m["series"], (m["sel"] or "").replace('\\"', '"'))  # the YAML escape \" is still in the value
        if key not in read:
            sys.exit(f"{where}: queries {key[0]}{{{key[1]}}}, which the expression does not read")
        if default_value(m["default"], m["format"], m["unit"]) not in read[key] or len(read[key]) != 1:
            sys.exit(
                f"{where}: default `{m['default']}` of {key[0]}{{{key[1]}}} does not state the expression's "
                f"vector({', '.join(f'{v:.10g}' for v in sorted(read[key]))})"
            )
        which = ""
        if key[1]:
            which = " with " + key[1].replace("=", " ").replace('"', "")
        note = f"unless the lab sets {key[0]}{which}"
        # a number that already stands alone in parentheses takes no second pair
        if m.string[: m.start()].endswith("(") and m.string[m.end() :].startswith(")"):
            return f"{m['default']} {note}"
        return f"{m['default']} ({note})"

    def no_default(m):
        if m["series"] not in opted:
            sys.exit(
                f"{where}: queries {m['series']} without an else branch, but the expression does not read it without a default"
            )
        return f"`{m['series']}` as the site records it"

    return LOOKUP_FORM.sub(looked_up, NO_DEFAULT_QUERY_FORM.sub(no_default, QUERY_FORM.sub(render, text)))


def render_annotations(path, tiers, tier):
    """The summary and the description of one tier, each through render_annotation."""
    return {k: render_annotation(path, tiers, k, tier["annotations"].get(k, "")) for k in ("summary", "description")}


RULE_FILES = ("rules.yml", "log-rules.yml")


def packs_with_rules():
    return sorted({p.parent.name for name in RULE_FILES for p in (ROOT / "packs").glob(f"*/{name}")})


def pack_alerts():
    """{pack: [alert, ...]} for every pack with a rules.yml or a log-rules.yml, in file order.

    log-rules.yml holds the LogsQL rules that vmalert-logs evaluates against
    VictoriaLogs (lab/mon/compose.base.yaml); its alerts follow the metric
    alerts of rules.yml and carry `file` set to that name, like every alert.
    """
    found = {}
    for p in packs_with_rules():
        alerts = []
        for name in RULE_FILES:
            path = ROOT / "packs" / p / name
            if path.exists():
                alerts += [dict(a, file=name) for a in parse_rules(path)]
        found[p] = alerts
    return found


def lab_alert_files():
    """Rule files outside the packs that define an alert (none today; the lint fails on one)."""
    found = []
    for base in ("lab", "mon"):
        for path in sorted((ROOT / base).rglob("*")) if (ROOT / base).exists() else []:
            if path.suffix in (".yml", ".yaml") and "tests" not in path.parts and path.is_file():
                if loose_alert_lines(path.read_text(encoding="utf-8").split("\n")):
                    found.append(path)
    return found


EXPECT = re.compile(r"\bEXPECT\+?=\((.*?)\)", re.S)
ENTRY = re.compile(r'"([A-Z][A-Za-z0-9]+):')


def scenario_alerts():
    """{alert name: [scenario script, ...]} from the EXPECT arrays of every lab scenario.

    ALLOW entries (alerts a scenario tolerates) are not read: only what a
    scenario waits for counts as fired by it.
    """
    fired = {}
    scripts = [
        s
        for s in sorted((ROOT / "lab").glob("**/scenarios/**/*.sh"))
        if not s.name.startswith("test-") and s.parent.name != "hard"
    ]
    for path in dict.fromkeys(scripts):
        text = path.read_text(encoding="utf-8")
        for block in EXPECT.findall(text):
            for name in ENTRY.findall(block):
                rel = str(path.relative_to(ROOT))
                if rel not in fired.setdefault(name, []):
                    fired[name].append(rel)
    return fired


def site_url():
    for line in (ROOT / "zensical.toml").read_text(encoding="utf-8").split("\n"):
        m = re.match(r'site_url\s*=\s*"([^"]+)"', line)
        if m:
            return m.group(1).rstrip("/") + "/"
    sys.exit("zensical.toml: no site_url")


def anchor(name):
    """The id the toc extension gives the heading `## <name>`: an alert name is letters and digits only, so the lowercased name."""
    return name.lower()


def runbook_url(pack, name, fired):
    """The runbook_url an alert must carry: the runbook page when a scenario fires it, else its reference entry."""
    page = f"runbooks/{pack}/" if name in fired else f"reference/{pack}-pack-alerts/"
    return f"{site_url()}{page}#{anchor(name)}"


def main():
    """Print the alerts a scenario fires, per pack."""
    fired = scenario_alerts()
    known = {}
    for pack, alerts in pack_alerts().items():
        for a in alerts:
            known[a["name"]] = pack
    by_pack = {}
    for name in sorted(fired):
        by_pack.setdefault(known.get(name, "(no rule)"), []).append(name)
    for pack in sorted(by_pack):
        print(f"{pack}: {' '.join(by_pack[pack])}")


if __name__ == "__main__":
    main()
