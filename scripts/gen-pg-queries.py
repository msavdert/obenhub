#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Generate packs/postgresql/queries-pg<M>.yaml, the fast query file for a supported major below the highest pg-min.

gen-pg-queries.py           write the files
gen-pg-queries.py --check   fail (exit 1, with a diff) when a file on disk is stale, missing or not one the generator writes

A query with `# pg-min: N` fails with an SQL error on majors below N (README of the pack, "PostgreSQL version"),
every scrape. For each supported major M (packs/postgresql/tests/images.sh) below the highest pg-min of
queries.yaml, the generated file is queries.yaml without the entries whose pg-min is above M, the entry and
the comment block directly above it; the rest is byte-identical. Majors from the highest pg-min up use
queries.yaml itself. queries-slow.yaml, queries-locks.yaml, queries-sequences.yaml and queries-activity.yaml have no variant: the generator fails
when one of their entries needs a major above the lowest supported one.
"""

import difflib
import sys

import packsql

PACK = packsql.QUERIES.parent


def target(major):
    return PACK / f"queries-pg{major}.yaml"


def render(major, lines, entries, ranges):
    """The text of queries-pg<major>.yaml: the header, then queries.yaml less the entries that need a newer major."""
    drop = [(e, r) for e, r in zip(entries, ranges, strict=True) if e["pg_min"] > major]
    keep = [True] * len(lines)
    for _, (a, b) in drop:
        for i in range(a, b):
            keep[i] = False
    head = [
        f"# Generated from queries.yaml by scripts/gen-pg-queries.py for PostgreSQL {major}; do not edit.",
        "# Left out, because the query needs a newer major than this file is for (pg-min):",
    ]
    head += [f"#   {e['metric']} (pg-min {e['pg_min']})" for e, _ in drop]
    head.append(
        f'# Set OBENHUB_PG_QUERY_FILE={target(major).name} on PostgreSQL {major}; packs/postgresql/README.md, "PostgreSQL version".'
    )
    return "\n".join(head + [ln for ln, k in zip(lines, keep, strict=True) if k]).rstrip("\n") + "\n"


def plan():
    """Return {path: text} of every file the generator writes."""
    entries = packsql.read_queries_file(packsql.QUERIES)
    missing = [e for e in entries if e["pg_min"] is None]
    if missing:
        raise SystemExit(
            f"queries.yaml: {len(missing)} entries without '# pg-min: <N>' (first metric {missing[0]['metric']})"
        )
    majors = sorted(packsql.read_images())
    lowest = majors[0]
    for path in packsql.QUERY_FILES[1:]:  # none of these has a per-major file
        for e in packsql.read_queries_file(path):
            if e["pg_min"] is None or e["pg_min"] > lowest:
                raise SystemExit(
                    f"{path.name}: {e['metric']} has pg-min {e['pg_min']}, above the lowest supported major "
                    f"{lowest}; it has no per-major file yet, extend this generator"
                )
    top = max(e["pg_min"] for e in entries)
    ranges = packsql.entry_ranges(packsql.QUERIES)
    lines = packsql.QUERIES.read_text(encoding="utf-8").split("\n")
    return {target(m): render(m, lines, entries, ranges) for m in majors if m < top}


def main(argv):
    if argv not in ([], ["--check"]):
        print(__doc__, file=sys.stderr)
        return 2
    want = plan()
    if argv == ["--check"]:
        bad = False
        for path, text in sorted(want.items()):
            have = path.read_text(encoding="utf-8") if path.exists() else None
            if have != text:
                bad = True
                diff = difflib.unified_diff(
                    (have or "").splitlines(),
                    text.splitlines(),
                    f"{path.name} (committed)",
                    f"{path.name} (generated)",
                    lineterm="",
                )
                print(f"{path.relative_to(packsql.REPO)} is {'missing' if have is None else 'stale'}:", file=sys.stderr)
                print("\n".join(list(diff)[:60]), file=sys.stderr)
        for path in sorted(PACK.glob("queries-pg*.yaml")):
            if path not in want:
                bad = True
                print(
                    f"{path.relative_to(packsql.REPO)} is not a file the generator writes: remove it", file=sys.stderr
                )
        if bad:
            print("run: python3 scripts/gen-pg-queries.py", file=sys.stderr)
            return 1
        print(f"{len(want)} generated query files are current")
        return 0
    for path in PACK.glob("queries-pg*.yaml"):
        if path not in want:
            path.unlink()
    for path, text in want.items():
        path.write_text(text, encoding="utf-8")
        print(f"wrote {path.relative_to(packsql.REPO)}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
