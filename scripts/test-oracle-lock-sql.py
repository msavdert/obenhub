#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Fixture tests of the lock and activity queries of the Oracle pack, on a lab database.

usage: test-oracle-lock-sql.py [SID]     (default: CDB19; run CDB26 too, the regular expression engines differ)

The queries of packs/oracledb-dg/queries-locks.yaml and queries-activity.yaml run as they are, except that
V$SESSION, V$TRANSACTION, V$CONTAINERS, V$DATABASE and V$SQLSTATS are replaced by made-up rows in the WITH clause,
so no lock and no session is needed and nothing but SELECT is sent. The cases cover the selection (gate, wait
classes, bounds, order, another instance) and the masking of the statement text. Each mutant is one edit of the
query (every occurrence of its text) that the named case must notice; a mutant that survives, or whose text is no
longer in the query, fails.

Needs ssh to PRIMARY_HOST of lab/oracle/pair.sh (packsql_oracle.py), so it is not part of `mise run check`.
"""

import re
import sys

import packsql
import packsql_oracle as po

LOCKS = po.REPO / "packs/oracledb-dg/queries-locks.yaml"
ACTIVITY = po.REPO / "packs/oracledb-dg/queries-activity.yaml"
SEP, NEWLINE = "\x1f", "\x1e"

SESSION_COLUMNS = {
    "sid": "NUMBER",
    "serial#": "NUMBER",
    "type": "VARCHAR2(10)",
    "username": "VARCHAR2(30)",
    "status": "VARCHAR2(8)",
    "state": "VARCHAR2(19)",
    "program": "VARCHAR2(48)",
    "module": "VARCHAR2(64)",
    "con_id": "NUMBER",
    "taddr": "RAW(8)",
    "sql_id": "VARCHAR2(13)",
    "prev_sql_id": "VARCHAR2(13)",
    "event": "VARCHAR2(64)",
    "wait_class": "VARCHAR2(64)",
    "wait_time_micro": "NUMBER",
    "row_wait_obj#": "NUMBER",
    "p2": "NUMBER",
    "last_call_et": "NUMBER",
    "blocking_session": "NUMBER",
    "blocking_session_status": "VARCHAR2(11)",
    "blocking_instance": "NUMBER",
    "final_blocking_session": "NUMBER",
    "final_blocking_instance": "NUMBER",
}
TX = "enq: TX - row lock contention"
OWN_SID = 136


def literal(value):
    """An Oracle string expression for value: short lines, newline and semicolon as CHR() (SQL*Plus reads both)."""
    parts = []
    for token in re.split(r"([\n;])", value):
        if token == "\n":
            parts.append("CHR(10)")
        elif token == ";":
            parts.append("CHR(59)")
        else:
            parts += ["'" + token[i : i + 200].replace("'", "''") + "'" for i in range(0, len(token), 200)]
    return "\n|| ".join(parts) or "NULL"


def cell(value, kind):
    if value is None:
        expr = "NULL"
    elif kind.startswith("RAW"):
        expr = f"HEXTORAW('{value}')"
    elif kind == "NUMBER":
        expr = str(value)
    else:
        expr = literal(value)
    return f"CAST({expr} AS {kind})"


def table(name, columns, rows):
    """A CTE of made-up rows; an empty one has the columns and no row."""
    selects = []
    for row in rows or [{}]:
        cells = ",\n ".join(f"{cell(row.get(c), k)} AS {c}" for c, k in columns.items())
        selects.append(f"SELECT {cells}\n FROM dual" + ("" if rows else " WHERE 1 = 0"))
    return f"{name} AS (\n" + "\nUNION ALL\n".join(selects) + "\n)"


def session(sid, **kw):
    row = {
        "sid": sid,
        "serial#": sid + 1000,
        "type": "USER",
        "username": "APP",
        "status": "ACTIVE",
        "state": "WAITING",
        "program": "app@host",
        "module": "app",
        "con_id": 3,
        "sql_id": f"s{sid}",
        "event": TX,
        "wait_class": "Application",
        "wait_time_micro": 0,
        "row_wait_obj#": -1,
        "last_call_et": 1,
    }
    row.update({{"serial": "serial#", "row_obj": "row_wait_obj#"}.get(k, k): v for k, v in kw.items()})
    return row


def waiter(sid, by, seconds, root=None, instance=1, valid="VALID", **kw):
    return session(
        sid,
        wait_time_micro=int(seconds * 1_000_000),
        blocking_session=by,
        blocking_session_status=valid,
        blocking_instance=instance,
        final_blocking_session=root or by,
        final_blocking_instance=instance,
        **kw,
    )


def idle(sid, **kw):
    """An idle holder: INACTIVE, no SQL_ID, waiting for its client (wait class Idle)."""
    return session(
        sid,
        status="INACTIVE",
        sql_id=None,
        prev_sql_id=f"p{sid}",
        event="SQL*Net message from client",
        wait_class="Idle",
        **kw,
    )


def build(query, fixture):
    """The query with the dictionary views replaced by the fixture tables."""
    sessions = fixture["sessions"]
    cons = [{"con_id": 1, "name": "CDB$ROOT"}, {"con_id": 3, "name": "PDB19"}]
    # one row that joins no session when a case has none: from an empty fixture view 19.33 folds start_date to an
    # untyped NULL and raises ORA-00932 for SYSDATE - start_date (V$TRANSACTION.START_DATE itself is a column)
    txs = [{"addr": a, "con_id": 3, "age": age} for a, age in (fixture.get("tx") or {"FF": 1}).items()]
    stats = [{"sql_id": i, "sql_text": t} for i, t in fixture.get("stats", {}).items()]
    tx_table = table("fx_tx_rows", {"addr": "RAW(8)", "con_id": "NUMBER", "age": "NUMBER"}, txs)
    tables = [
        table("fx_session", SESSION_COLUMNS, sessions),
        tx_table,
        "fx_transaction AS (SELECT addr, con_id, SYSDATE - age / 86400 AS start_date FROM fx_tx_rows)",
        table("fx_containers", {"con_id": "NUMBER", "name": "VARCHAR2(30)"}, cons),
        table("fx_database", {"db_unique_name": "VARCHAR2(30)"}, [{"db_unique_name": "FIXTURE"}]),
        table("fx_sqlstats", {"sql_id": "VARCHAR2(13)", "sql_text": "VARCHAR2(1000)"}, stats),
    ]
    sql = query["sql"]
    for view in ("session", "transaction", "containers", "database", "sqlstats"):
        sql = sql.replace(f"v${view}", f"fx_{view}")
    # the session that runs the query is a fixture row too: its real SID could be one of the made-up ones
    sql = sql.replace("SYS_CONTEXT('USERENV', 'SID')", f"'{OWN_SID}'")
    assert sql.startswith("WITH "), "the query does not begin with WITH"
    return "WITH " + ",\n".join(tables) + ",\n" + sql[len("WITH ") :]


def wrap(sql, columns):
    cells = " || CHR(31) ||\n".join(f'REPLACE("{c}", CHR(10), CHR(30))' for c in columns)
    return f"SELECT '@@R' || CHR(31) || {cells} || CHR(31) || '@@E'\nFROM (\n{sql}\n);\n"


def parse(text, columns, name):
    code = po.error_code(text)
    if code:
        raise RuntimeError(f"{name}: {code}: {text.strip()[:400]}")
    rows = []
    for found in re.findall("@@R\x1f(.*?)\x1f@@E", text, re.S):
        values = [v.replace(NEWLINE, "\n") for v in found.split(SEP)]
        rows.append(dict(zip(columns, values, strict=True)))
    return rows


def want(rows, expected, keys):
    """None when the rows have exactly the expected values of keys, in order; else what differs."""
    got = [tuple(r[k] for k in keys) for r in rows]
    return None if got == expected else f"got {got}, want {expected}"


ROLE_SID = ("oracledb.lock.role", "oracledb.sid")


def check_chain(rows):
    bad = want(
        rows,
        [("blocker", "100"), ("waiter", "101"), ("waiter", "102")],
        ROLE_SID,
    ) or want(
        rows,
        [
            (
                "1",
                "none",
                "none",
                "none",
                "none",
                "previous",
                "update t set v=? where id = ?",
                "false",
                "PDB19",
                "p100",
            ),
            ("1", "100", "100", "40", "777", "current", "update t set v=? where id = ?", "false", "PDB19", "s101"),
            ("0", "101", "100", "5", "none", "current", "none", "false", "PDB19", "s102"),
        ],
        (
            "oracledb.lock.blocked_session.count",
            "oracledb.blocking.blocker.sid",
            "oracledb.blocking.blocker.root_sid",
            "oracledb.blocking.wait_duration",
            "oracledb.lock.object_id",
            "oracledb.lock.statement",
            "db.query.text",
            "oracledb.lock.truncated",
            "db.namespace",
            "oracledb.sql_id",
        ),
    )
    if bad:
        return bad
    ages = [r["oracledb.lock.transaction_age"] for r in rows]
    if not (ages[0] in ("46", "47", "48") and ages[1] in ("41", "42", "43") and ages[2] == "none"):
        return f"transaction ages {ages}"
    if "its last one" not in rows[0]["body"] or "has waited 40 s on enq: TX" not in rows[1]["body"]:
        return f"bodies {[r['body'] for r in rows]}"
    return None


def check_waiter_order(rows):
    return want(rows, [("blocker", "100"), ("waiter", "101"), ("waiter", "104"), ("waiter", "102")], ROLE_SID)


def none_expected(rows):
    return None if not rows else f"got {len(rows)} rows, want none: {[r['body'] for r in rows]}"


def pair(rows):
    return want(rows, [("blocker", "100"), ("waiter", "101")], ROLE_SID)


def check_waiter_cap(rows):
    ids = [("blocker", "100")] + [("waiter", str(s)) for s in range(212, 202, -1)]
    bad = want(rows, ids, ROLE_SID)
    if bad:
        return bad
    if {r["oracledb.lock.truncated"] for r in rows} != {"true"}:
        return "truncated is not true on every row"
    if rows[0]["oracledb.lock.blocked_session.count"] != "12" or "blocks 12 session(s)" not in rows[0]["body"]:
        return f"blocker {rows[0]['body']}"
    return None


def check_blocker_cap(rows):
    blockers = [r["oracledb.sid"] for r in rows if r["oracledb.lock.role"] == "blocker"]
    waiters = [r["oracledb.sid"] for r in rows if r["oracledb.lock.role"] == "waiter"]
    if "blocks 1 session(s) directly, 3 in all" not in rows[0]["body"]:
        return rows[0]["body"]
    if blockers != ["210"] + [str(s) for s in range(200, 209)]:
        return f"blockers {blockers}"
    if len(waiters) != 10 or waiters[0] != "310":
        return f"waiters {waiters}"
    return None if {r["oracledb.lock.truncated"] for r in rows} == {"true"} else "truncated is not true on every row"


def check_remote(rows):
    bad = want(rows, [("waiter", "101")], ROLE_SID) or want(
        rows,
        [("2", "2", "100")],
        ("oracledb.lock.blocker_instance", "oracledb.lock.root_blocker_instance", "oracledb.blocking.blocker.sid"),
    )
    if bad:
        return bad
    return None if "blocked by sid 100 on instance 2" in rows[0]["body"] else rows[0]["body"]


def check_odd_blockers(rows):
    return want(rows, [("blocker", "50"), ("waiter", "101"), ("waiter", "102")], ROLE_SID) or want(
        rows,
        [("none", "none", "none"), ("APP", "999", "none"), ("APP", "50", "none")],
        ("user.name", "oracledb.blocking.blocker.sid", "oracledb.lock.transaction_age"),
    )


def check_no_instance(rows):
    # a blocker on an unknown instance is not taken for a session of this one, so it has no row
    bad = want(rows, [("waiter", "101")], ROLE_SID)
    return bad or (rows[0]["body"] if "on instance" in rows[0]["body"] else None)


def check_through_others(rows):
    bad = want(rows, [("blocker", "100"), ("waiter", "101")], ROLE_SID)
    return bad or (None if ") blocks none directly, 1 in all" in rows[0]["body"] else rows[0]["body"])


def check_tm(rows):
    return want(rows, [("blocker", "none"), ("waiter", "555")], ("oracledb.lock.role", "oracledb.lock.object_id"))


def check_cycle(rows):
    return want(rows, [("waiter", "101"), ("waiter", "102")], ROLE_SID)


def lock_cases():
    stats = {"p100": "update t set v='a' where id = 1", "s101": "update t set v='b' where id = 2"}
    chain = [
        idle(100, taddr="01"),
        waiter(101, 100, 40, taddr="02", row_obj=777, prev_sql_id="zzz"),
        waiter(102, 101, 5, root=100),
        session(103, sql_id="s103", state="WAITED SHORT TIME"),
    ]
    holder = idle(100)
    many = [holder] + [waiter(s, 100, 11 + s - 200) for s in range(201, 213)]
    blockers = [idle(s) for s in range(200, 211)]
    blockers += [waiter(s + 100, s, 20 + (210 - s)) for s in range(200, 210)]
    blockers += [waiter(310, 210, 11), waiter(311, 310, 11, root=210), waiter(312, 310, 11, root=210)]
    odd = [
        session(50, type="BACKGROUND", username=None, state="WAITED KNOWN TIME", con_id=0),
        waiter(101, 999, 30),
        waiter(102, 50, 20),
    ]
    return {
        "chain": ({"sessions": chain, "tx": {"01": 46, "02": 41}, "stats": stats}, check_chain),
        "waiter-order": (
            {"sessions": [holder, waiter(101, 100, 20), waiter(102, 101, 5, root=100), waiter(104, 100, 50)]},
            check_waiter_order,
        ),
        "gate-short": ({"sessions": [holder, waiter(101, 100, 9.9)]}, none_expected),
        "other-class": (
            {"sessions": [holder, waiter(101, 100, 20, event="library cache lock", wait_class="Concurrency")]},
            pair,
        ),
        "idle-class": ({"sessions": [holder, waiter(101, 100, 100, event="x", wait_class="Idle")]}, none_expected),
        "not-waiting": ({"sessions": [holder, waiter(101, 100, 100, state="WAITED KNOWN TIME")]}, none_expected),
        "no-instance": ({"sessions": [holder, waiter(101, 100, 20, instance=None)]}, check_no_instance),
        "through-others": ({"sessions": [holder, waiter(101, 200, 30, root=100)]}, check_through_others),
        "not-valid": ({"sessions": [holder, waiter(101, 100, 20, valid="UNKNOWN")]}, none_expected),
        "waiter-cap": ({"sessions": many}, check_waiter_cap),
        "blocker-cap": ({"sessions": blockers}, check_blocker_cap),
        "other-instance": ({"sessions": [session(100), waiter(101, 100, 30, instance=2)]}, check_remote),
        "odd-blockers": ({"sessions": odd}, check_odd_blockers),
        "tm": (
            {"sessions": [holder, waiter(101, 100, 20, event="enq: TM - contention", p2=555)]},
            check_tm,
        ),
        "cycle": ({"sessions": [waiter(101, 102, 20), waiter(102, 101, 20)]}, check_cycle),
    }


LONG_NAME = "a" * 185
# (name, statement text as V$SQLSTATS holds it, text of the record)
MASK_CASES = [
    (
        "lab-scenario",
        "update OBENHUB_BLOCK.LOCK_T set v = v + 424242 where id = 1 and 'holder-literal' is not null",
        "update OBENHUB_BLOCK.LOCK_T set v = v + ? where id = ? and ? is not null",
    ),
    ("string-number", "update t set v='SECRET' where id = 42", "update t set v=? where id = ?"),
    ("doubled-quote", "select 'O''SECRET', '', 'a' from dual", "select ?, ?, ? from dual"),
    ("national", "select n'SECRET', N'x' from t1", "select ?, ? from t1"),
    ("q-square", "select q'[SECRET's ] 'SECRET]' from dual", "select ? from dual"),
    (
        "q-others",
        "select q'{SECRET}', q'(SECRET)', Q'<SECRET>', q'!SECRET' !', nq'~SECRET~' from dual",
        "select ?, ?, ?, ?, ? from dual",
    ),
    (
        "numbers",
        "select 1.5e-3, .5, 100f, 12 from t_2 where c3 = :b1 and d = :2",
        "select ?, ?, ?, ? from t_2 where c3 = :b1 and d = :2",
    ),
    (
        "comments",
        "select /* SECRET 4111 */ a from t -- SECRET's\nwhere b = 'SECRET'",
        "select ? a from t ?\nwhere b = ?",
    ),
    ("comment-marks", "select /*+ index(t i1) */ '/* SECRET', '--SECRET' from t", "select ? ?, ? from t"),
    (
        "names",
        'select "Col1", "it\'s", col1, v$x, a#2 from "T 2", t10',
        'select "Col1", "it\'s", col1, v$x, a#2 from "T 2", t10',
    ),
    ("lines", "select 'SECRET\nSECRET' from dual", "select ? from dual"),
    ("plsql", "BEGIN dbms_session.sleep(900); END;", "BEGIN dbms_session.sleep(?); END;"),
    (
        "typed",
        "select date '2026-01-01', interval '5' day, x'1F' from dual",
        "select date ?, interval ? day, x? from dual",
    ),
    ("cut-string", "select '" + "SECRET" * 165, "select ?"),
    ("cut-q", "select q'[" + "SECRET" * 164, "select ?"),
    ("cut-q-other", "select q'!SECRET]' SECRET", "select ?"),
    ("cut-doubled", "select 'SECRET''", "select ?"),
    ("cut-q-brace", "select q'{SECRET} SECRET", "select ?"),
    ("cut-q-paren", "select q'(SECRET) SECRET", "select ?"),
    ("cut-q-angle", "select q'<SECRET> SECRET", "select ?"),
    ("cut-q-open", "select q'", "select ?"),
    ("cut-comment-lines", "select 1 /* SECRET\nSECRET *", "select ? ?"),
    ("long-tokens", "select 123456.789, a123456 from t -- SECRET SECRET", "select ?, a123456 from t ?"),
    ("cut-comment", "select 1 /* SECRET", "select ? ?"),
    ("password", "alter user app identified by SECRETPW", "alter user app identified by ?"),
    (
        "password-quoted",
        'alter user app IDENTIFIED BY "SECRETPW" replace "SECRETOLD"',
        "alter user app IDENTIFIED BY ?",
    ),
    (
        "password-comment",
        "create database link l connect to u identified/* x */by SECRETPW using 'SECRET'",
        "create database link l connect to u identified?by ?",
    ),
    (
        "key-secret",
        "administer key management export keys with secret \"SECRETPW\" to '/tmp/f' identified by SECRET",
        "administer key management export keys with secret ?",
    ),
    (
        "cut-after-mask",
        f"select {LONG_NAME}, 'SECRET-SECRET-SECRET' from t where x = 1",
        f"select {LONG_NAME}, ? from t where x = ?"[:200],
    ),
]


def mask_cases():
    """The masking cases in fixtures of at most 10 waiters each, so that no bound of the query hides one."""
    out = {}
    for start in range(0, len(MASK_CASES), 10):
        group = MASK_CASES[start : start + 10]
        sessions = [idle(100)]
        stats = {}
        for i, (_, text, _) in enumerate(group):
            # the longest wait first, so the rows come in the order of the cases
            sessions.append(waiter(101 + i, 100, 60 - i))
            stats[f"s{101 + i}"] = text

        def check(rows, group=group):
            texts = [r["db.query.text"] for r in rows if r["oracledb.lock.role"] == "waiter"]
            wrong = [
                f"{name}: got {got!r}, want {expected!r}"
                for (name, _, expected), got in zip(group, texts, strict=False)
                if got != expected
            ]
            if len(texts) != len(group):
                wrong.append(f"{len(texts)} waiters, {len(group)} cases")
            if any("SECRET" in value for r in rows for value in r.values()):
                wrong.append("SECRET is in a record")
            return "; ".join(wrong) or None

        out[f"mask-{start // 10 + 1}"] = ({"sessions": sessions, "stats": stats}, check)
    return out


def mask_of(name):
    """The masking fixture that holds the case name."""
    return f"mask-{[c[0] for c in MASK_CASES].index(name) // 10 + 1}"


# (name, text of the query, replacement, the case that must fail)
LOCK_MUTANTS = [
    ("application-only", "s.wait_class <> 'Idle'", "s.wait_class = 'Application'", "other-class"),
    ("idle-counted", " AND s.wait_class <> 'Idle'", "", "idle-class"),
    ("any-state", "s.state = 'WAITING' AND s.blocking_session", "s.blocking_session", "not-waiting"),
    ("status-ignored", "AND s.blocking_session_status = 'VALID'", "", "not-valid"),
    ("instance-none", "NOT IN ('none', TO_CHAR(me.inst))", "<> TO_CHAR(me.inst)", "no-instance"),
    ("others-half-said", "CASE WHEN m.blocks = 0 THEN ' blocks none' END || ", "", "through-others"),
    ("no-gate", "w.wait_us > 10000000", "w.wait_us > 0", "gate-short"),
    ("remote-is-local", "w.blocking_instance = me.inst", "1 = 1", "other-instance"),
    ("no-row-cap", "r.place <= 10", "r.place <= 1000", "waiter-cap"),
    ("truncation-silent", "r.longest_list > 10", "r.longest_list > 1000", "waiter-cap"),
    ("blockers-by-direct", "WHEN 0 THEN NVL(b.n, 0)", "WHEN 0 THEN NVL(d.n, 0)", "blocker-cap"),
    ("waiters-by-wait-only", "ELSE NVL(d.n, 0) END DESC, NVL(d.n, 0) DESC", "ELSE 0 END DESC", "waiter-order"),
    ("current-for-idle", "r.sql_id IS NOT NULL AND r.status = 'ACTIVE'", "r.status IS NOT NULL", "chain"),
    ("tm-object-from-row", "THEN r.p2", "THEN r.row_obj", "tm"),
    (
        "cut-before-mask",
        "REPLACE(x.raw_text, CHR(1), ' ')",
        "REPLACE(SUBSTR(x.raw_text, 1, 200), CHR(1), ' ')",
        mask_of("cut-after-mask"),
    ),
    ("no-q-quote", "[nN]?[qQ]''(", "[nN]?[zZ]''(", mask_of("q-square")),
    ("open-string-kept", "(''''[^'']*)*''?", "(''''[^'']*)*''", mask_of("cut-string")),
    ("comments-kept", "|/[*].*?[*]/|/[*].*?$|", "|", mask_of("comments")),
    ("open-comment-kept", "|/[*].*?$|", "|", mask_of("cut-comment")),
    ("open-q-kept", "|.*?$)", ")", mask_of("cut-q")),
    ("digits-in-names", "|[[:alpha:]_][[:alnum:]_$#]*", "", mask_of("names")),
    ("key-secret-kept", "|with[[:space:]?]+secret", "", mask_of("key-secret")),
    ("password-kept", "'\\1 ?'", "'\\1\\2'", mask_of("password")),
]


def check_activity(rows):
    head = want(
        rows,
        [
            ("3", "90", "a1", "Application", TX, "PDB19", "false"),
            ("2", "7", "a2", "none", "ON CPU", "PDB19", "false"),
            ("1", "5", "none", "User I/O", "db file sequential read", "CDB$ROOT", "false"),
        ],
        (
            "oracledb.activity.session.count",
            "oracledb.activity.longest_age",
            "oracledb.sql_id",
            "oracledb.wait_class",
            "oracledb.event",
            "db.namespace",
            "oracledb.activity.truncated",
        ),
    )
    if head:
        return head
    body = "3 session(s) waiting on enq: TX - row lock contention (Application), sql_id a1, container PDB19, longest call 90 s"
    return None if rows[0]["body"] == body else rows[0]["body"]


def check_activity_cap(rows):
    if len(rows) != 20:
        return f"{len(rows)} groups"
    if rows[0]["oracledb.sql_id"] != "g21" or any(r["oracledb.sql_id"] == "g01" for r in rows):
        return f"order {[r['oracledb.sql_id'] for r in rows]}"
    return None if {r["oracledb.activity.truncated"] for r in rows} == {"true"} else "truncated is not true"


def activity_cases():
    busy = [session(100 + i, sql_id="a1", last_call_et=30 * (i + 1)) for i in range(3)]
    busy += [
        session(110 + i, sql_id="a2", state="WAITED KNOWN TIME", wait_class="Application", last_call_et=7)
        for i in range(2)
    ]
    busy.append(
        session(120, sql_id=None, event="db file sequential read", wait_class="User I/O", con_id=1, last_call_et=5)
    )
    left_out = [
        session(130, status="INACTIVE"),
        session(131, type="BACKGROUND"),
        session(132, username="SYSDG"),
        session(133, username="C##OBENHUB_MON"),
        session(134, username="OBENHUB_MON"),
        session(135, event="PL/SQL lock timer", wait_class="Idle"),
        session(OWN_SID),
    ]
    groups = [session(200 + i, sql_id=f"g{i:02d}", last_call_et=i) for i in range(1, 22)]
    return {
        "activity": ({"sessions": busy + left_out}, check_activity),
        "activity-cap": ({"sessions": groups}, check_activity_cap),
    }


ACTIVITY_MUTANTS = [
    ("idle-sampled", "AND NOT (s.state = 'WAITING' AND s.wait_class = 'Idle')", "", "activity"),
    ("own-sampled", "AND NVL(s.username, 'unknown') <> 'SYSDG'", "", "activity"),
    ("itself-sampled", "AND s.sid <> TO_NUMBER(SYS_CONTEXT('USERENV', 'SID'))", "", "activity"),
    ("last-wait-as-current", "CASE WHEN s.state = 'WAITING' THEN s.event ELSE 'ON CPU' END", "s.event", "activity"),
    ("no-group-cap", "r.place <= 20", "r.place <= 1000", "activity-cap"),
]


def main(argv):
    sid = argv[1] if len(argv) > 1 else "CDB19"
    po.check_sids([sid])
    runs = []  # (label, sql, columns, check, is_mutant)
    for path, cases, mutants in (
        (LOCKS, {**lock_cases(), **mask_cases()}, LOCK_MUTANTS),
        (ACTIVITY, activity_cases(), ACTIVITY_MUTANTS),
    ):
        query = packsql.read_queries(path, tag="ora-min")[0]
        columns = query["columns"]
        for name, (fixture, check) in cases.items():
            runs.append((name, build(query, fixture), columns, check, False))
        for name, old, new, case in mutants:
            if old not in query["sql"]:
                raise SystemExit(f"mutant {name}: its text is not in {path.name}")
            mutant = {**query, "sql": query["sql"].replace(old, new)}
            fixture, check = cases[case]
            runs.append((f"mutant {name} (case {case})", build(mutant, fixture), columns, check, True))

    script = po.INSTANCE_SQL + "".join(
        f"PROMPT @@C {i}\n{wrap(sql, columns)}" for i, (_, sql, columns, _, _) in enumerate(runs)
    )
    out = po.sqlplus(po.lab_host(), sid, script)
    version = po.instance(out, sid)[0]
    blocks = re.split(r"^@@C (\d+)$", out, flags=re.M)[1:]
    texts = {int(n): t for n, t in zip(blocks[0::2], blocks[1::2], strict=True)}
    failed = 0
    for i, (name, _, columns, check, is_mutant) in enumerate(runs):
        try:
            problem = check(parse(texts[i], columns, name))
        except (RuntimeError, ValueError, KeyError) as err:
            # a mutant must be noticed by a result, not by SQL that no longer parses
            print(f"FAIL {name}: {err}", file=sys.stderr)
            failed += 1
            continue
        if is_mutant:
            ok, line = problem is not None, "killed" if problem else "SURVIVED"
        else:
            ok, line = problem is None, "ok" if problem is None else problem
        print(f"{'ok  ' if ok else 'FAIL'} {name}: {line}", file=sys.stdout if ok else sys.stderr)
        failed += not ok
    print(f"{sid} version_full {version}: {len(runs)} runs, {failed} failed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
