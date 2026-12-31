# SPDX-License-Identifier: Apache-2.0
"""Run every query of packs/postgresql/queries.yaml, queries-slow.yaml, queries-locks.yaml, queries-sequences.yaml, queries-activity.yaml and queries-wal.yaml on every supported major.

One throwaway container per major (packs/postgresql/tests/images.sh), the
monitoring role applied as postgres, each query run as otel_monitor. A query
carries `# pg-min: <N>` in its comment block. Expected: it succeeds on majors
>= N and fails with an object-missing SQL error (SQLSTATE 42703, 42883, 42P01 or
42704) on majors < N; a connection error or any other failure
is a mismatch, and so is a query without pg-min. On success every
value_column and attribute_column of the query's metrics must be a column of
the result. Leftover containers with the test's label are removed at start. Prints a matrix; exit 1 on
any mismatch. A generated packs/postgresql/queries-pg<M>.yaml must run without error on major M. Containers are removed by label on exit, also on a signal.
"""

import csv
import io
import re
import signal
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor

import packsql

# SQLSTATEs of "the object does not exist on this major": undefined column,
# function, table, object. Anything else (42501 privilege, 42601 syntax, ...) is a failure.
MISSING_STATES = {"42703", "42883", "42P01", "42704"}


def data_rows(p):
    """Number of result rows of a psql run with header (-A, footer off)."""
    return max(len([ln for ln in p.stdout.split("\n") if ln]) - 1, 0)


def check_own_statements(fleet, major, ext, errors, label):
    """The database rows equal the view's sums of the other roles; a database with statements of the monitor only
    (monitor_only, with a sort that spilled) keeps its row, at 0."""
    view = (
        "SELECT datname, coalesce(sum(total_exec_time) FILTER (WHERE NOT mine) / 1000, 0), "
        "coalesce(sum(calls) FILTER (WHERE NOT mine), 0), coalesce(sum(temp_blks_written) FILTER (WHERE NOT mine), 0), "
        "coalesce(sum(temp_blks_written) FILTER (WHERE mine), 0) "
        "FROM pg_stat_statements JOIN pg_database d ON d.oid = dbid, "
        "LATERAL (SELECT userid = (SELECT usesysid FROM pg_user WHERE usename = current_user)) m(mine) GROUP BY datname"
    )
    p = fleet.psql(major, view, tuples=True)
    want = {ln.split("\t")[0]: ln.split("\t")[1:] for ln in p.stdout.split("\n") if ln}
    own = want.get("monitor_only", ["", "", "", "0"])
    if p.returncode != 0 or own[1:3] != ["0", "0"] or own[3] == "0" or int(want.get("postgres", ["", "0"])[1]) == 0:
        errors.append(f"precondition of own statements, {label} on {major}: {p.stderr.strip()[-100:]} {want}")
        return
    for q in ext:
        p = fleet.psql(major, q["sql"], header=True)
        got = {ln.split("\t")[1]: ln.split("\t")[2:5] for ln in p.stdout.split("\n") if ln.startswith("database\t")}
        if got.keys() != want.keys():
            errors.append(f"own statements, {label} on {major}: databases {sorted(got)}, want {sorted(want)}")
            continue
        for db, (seconds, calls, blocks) in got.items():
            w = want[db]
            if calls != w[1] or blocks != w[2] or abs(float(seconds) - float(w[0])) > 1e-6:
                errors.append(f"own statements, {label} on {major}, {db}: {seconds, calls, blocks}, want {w[:3]}")


def check_extension_paths(fleet, fleet_np, queries, majors):
    """The guard of the pg_stat_statements query (ADR 0009, decision 2), in every case.

    fleet loads the library (shared_preload_libraries), fleet_np does not. Each
    case must succeed (exit 0, no error) and give:

    - extension missing (library preloaded, before CREATE EXTENSION): no rows;
    - extension created: one 'instance' row and a 'database' row of database
    postgres (the happy path);
    - at both extension versions the sums leave out the calling role's own
    statements (check_own_statements);
    - extension created at SQL version 1.8, before pg_stat_statements_info
    (1.9): the database rows still come out, no instance row, no error;
    - a database that had statements and was dropped: no row with an empty
    name (the totals of a dropped database are left out), the filter of the
    query's WHERE clause;
    - role without pg_read_all_settings, with the extension created and the
    library preloaded: no rows. Two roles: one with no grants and one with
    pg_read_all_stats only. Each is first shown to be refused
    current_setting('shared_preload_libraries') with SQLSTATE 42501, so the
    case exercises what it claims, and the second to read the view directly;
    - extension created, library not preloaded (fleet_np): no rows, for the
    monitoring role and for a superuser; reading the view directly is shown
    to fail there.

    Returns the list of mismatch lines.
    """
    # queries-wal.yaml reads the view without a guard (off in the pack); check_wal_writers has its cases
    ext = [q for q in queries if q["file"] == packsql.QUERIES.name and "pg_stat_statements" in q["sql"]]
    errors = []
    setting = "SELECT current_setting('shared_preload_libraries')"
    pw = ["-c", r"\getenv pw PGPASSWORD"]
    make_roles = (
        "SELECT format('CREATE ROLE %I LOGIN PASSWORD %L', r, :'pw') FROM unnest(ARRAY['guard_plain', 'guard_stats']) r \\gexec\n"
        "GRANT pg_read_all_stats TO guard_stats;"
    )

    def run_guard(f, major, role, want, label):
        for q in ext:
            p = f.psql(major, q["sql"], role=role, header=True)
            if p.returncode != 0:
                errors.append(f"{label} on {major} as {role}: exit {p.returncode}: {p.stderr.strip()[:160]}")
                continue
            lines = [ln for ln in p.stdout.split("\n") if ln][1:]
            if want == "none" and lines:
                errors.append(f"{label} on {major} as {role}: {len(lines)} rows, want none")
            if want in ("rows", "totals"):
                kinds = [ln.split("\t")[0] for ln in lines]
                names = [ln.split("\t")[1] for ln in lines if ln.startswith("database\t")]
                instances = 1 if want == "rows" else 0
                if kinds.count("instance") != instances or "postgres" not in names or "" in names:
                    errors.append(
                        f"{label} on {major} as {role}: rows {kinds} {names}, "
                        f"want {instances} instance, database postgres, no empty name"
                    )

    for major in majors:
        run_guard(fleet, major, "otel_monitor", "none", "extension missing")
        p = fleet.psql(major, "CREATE EXTENSION pg_stat_statements VERSION '1.8'", role="postgres")
        if p.returncode != 0:
            errors.append(f"CREATE EXTENSION VERSION '1.8' on {major}: {p.stderr.strip()[-200:]}")
            continue
        fleet.psql(major, "SELECT 1")  # at least one tracked statement of database postgres
        p = fleet.psql(major, "SELECT to_regclass('pg_stat_statements_info') IS NULL", role="postgres", tuples=True)
        if p.stdout.strip() != "t":
            errors.append(f"precondition on {major}: version 1.8 has pg_stat_statements_info ({p.stdout.strip()})")
        p = fleet.psql(major, "CREATE DATABASE monitor_only", role="postgres")
        spill = (
            "SET work_mem = '64kB'; SELECT count(*) FROM (SELECT g FROM generate_series(1, 50000) g ORDER BY g DESC) s"
        )
        p2 = fleet.psql(major, spill, extra=["-d", "monitor_only"])
        if p.returncode or p2.returncode:
            errors.append(f"monitor's own database on {major}: {(p.stderr + p2.stderr).strip()[-200:]}")
        run_guard(fleet, major, "otel_monitor", "totals", "extension at version 1.8")
        check_own_statements(fleet, major, ext, errors, "version 1.8")
        p = fleet.psql(major, "ALTER EXTENSION pg_stat_statements UPDATE", role="postgres")
        if p.returncode != 0:
            errors.append(f"ALTER EXTENSION UPDATE on {major}: {p.stderr.strip()[-200:]}")
            continue
        fleet.psql(major, "SELECT 1")
        run_guard(fleet, major, "otel_monitor", "rows", "extension created")
        check_own_statements(fleet, major, ext, errors, "latest version")
        p = fleet.psql(major, "CREATE DATABASE guard_gone", role="postgres")
        p2 = fleet.psql(major, "SELECT 1 AS in_gone", role="postgres", extra=["-d", "guard_gone"])
        p3 = fleet.psql(major, "DROP DATABASE guard_gone", role="postgres")
        if p.returncode or p2.returncode or p3.returncode:
            errors.append(f"dropped database setup on {major}: {(p.stderr + p2.stderr + p3.stderr).strip()[-200:]}")
        else:
            p = fleet.psql(
                major,
                "SELECT count(*) FROM pg_stat_statements WHERE dbid NOT IN (SELECT oid FROM pg_database)",
                role="postgres",
                tuples=True,
            )
            if p.stdout.strip() in ("", "0"):
                errors.append(f"precondition on {major}: no statement of a dropped database in the view")
            run_guard(fleet, major, "otel_monitor", "rows", "dropped database")
        p = fleet.psql(major, make_roles, role="postgres", extra=pw)
        if p.returncode != 0:
            errors.append(f"guard roles on {major}: {p.stderr.strip()[-200:]}")
            continue
        for role in ("guard_plain", "guard_stats"):
            p = fleet.psql(major, setting, role=role)
            if p.returncode == 0 or "42501" not in p.stderr:
                errors.append(
                    f"precondition on {major}: {role} reads shared_preload_libraries ({p.stderr.strip()[:100]})"
                )
            run_guard(fleet, major, role, "none", "no pg_read_all_settings")
        p = fleet.psql(major, "SELECT count(*) FROM pg_stat_statements", role="guard_stats")
        if p.returncode != 0:
            errors.append(f"precondition on {major}: guard_stats cannot read the view: {p.stderr.strip()[:100]}")

        p = fleet_np.psql(major, "CREATE EXTENSION pg_stat_statements", role="postgres")
        if p.returncode != 0:
            errors.append(f"CREATE EXTENSION (not preloaded) on {major}: {p.stderr.strip()[-200:]}")
            continue
        p = fleet_np.psql(major, "SELECT count(*) FROM pg_stat_statements", role="postgres")
        if p.returncode == 0 or "shared_preload_libraries" not in p.stderr:
            errors.append(f"precondition on {major}: the view reads without the library ({p.stderr.strip()[:100]})")
        run_guard(fleet_np, major, "otel_monitor", "none", "not preloaded")
        run_guard(fleet_np, major, "postgres", "none", "not preloaded")
    print(
        f"extension guard: {len(ext)} queries, {len(majors)} majors: extension missing, created, "
        "own statements left out, version 1.8, dropped database, no pg_read_all_settings (no grants, pg_read_all_stats only), not preloaded"
    )
    return errors


SLOW_SETUP = """
ALTER SYSTEM SET autovacuum = off;
SELECT pg_reload_conf();
CREATE TABLE sv_a (i int) WITH (autovacuum_vacuum_threshold = 5, autovacuum_vacuum_scale_factor = 0);
CREATE TABLE sv_b (i int) WITH (autovacuum_vacuum_threshold = 100000, autovacuum_vacuum_scale_factor = 0);
CREATE TABLE sv_c (i int) WITH (autovacuum_enabled = off, autovacuum_vacuum_threshold = 5, autovacuum_vacuum_scale_factor = 0);
CREATE TABLE sv_e (i int) WITH (autovacuum_enabled = false);
CREATE TABLE sv_d (i int);
CREATE TABLE sv_f (i int) WITH (autovacuum_vacuum_threshold = 0, autovacuum_vacuum_scale_factor = 0.5);
CREATE TABLE sv_g (i int) WITH (autovacuum_vacuum_threshold = 0, autovacuum_vacuum_scale_factor = 0.5);
INSERT INTO sv_f SELECT generate_series(1, 1000);
INSERT INTO sv_g SELECT generate_series(1, 1000);
ANALYZE sv_f;
ANALYZE sv_g;
INSERT INTO sv_a SELECT generate_series(1, 100);
INSERT INTO sv_b SELECT generate_series(1, 100);
INSERT INTO sv_c SELECT generate_series(1, 100);
INSERT INTO sv_d SELECT generate_series(1, 10);
DELETE FROM sv_a;
DELETE FROM sv_b;
DELETE FROM sv_c;
DELETE FROM sv_d;
DELETE FROM sv_f WHERE i <= 400;
DELETE FROM sv_g WHERE i <= 600;
CREATE TABLE sv_j (i int) WITH (autovacuum_vacuum_threshold = 5, autovacuum_vacuum_scale_factor = 0);
INSERT INTO sv_j SELECT generate_series(1, 100);
VACUUM sv_j;
DELETE FROM sv_j;
"""
# 18 and later cap the threshold (autovacuum_vacuum_max_threshold); 500 would not be reached by 150 dead tuples, the cap of 100 is
SLOW_SETUP_18 = """
CREATE TABLE sv_h (i int) WITH (autovacuum_vacuum_threshold = 0, autovacuum_vacuum_scale_factor = 0.5, autovacuum_vacuum_max_threshold = 100);
INSERT INTO sv_h SELECT generate_series(1, 1000);
ANALYZE sv_h;
DELETE FROM sv_h WHERE i <= 150;
ALTER SYSTEM SET autovacuum_vacuum_max_threshold = 100;
SELECT pg_reload_conf();
CREATE TABLE sv_i (i int) WITH (autovacuum_vacuum_threshold = 0, autovacuum_vacuum_scale_factor = 0.5, autovacuum_vacuum_max_threshold = -1);
INSERT INTO sv_i SELECT generate_series(1, 1000);
ANALYZE sv_i;
DELETE FROM sv_i WHERE i <= 300;
"""


def check_slow_values(fleet, queries, majors):
    """The slow-tier queries return the values the setup implies (README, "Slow tier").

    Autovacuum is switched off in the container so that nothing races the
    counts. Expected in database postgres: pending tables sv_a (storage
    parameters, 100 > 5), sv_g (600 > 0.5 * 1000) and, from 18, sv_h (150 over
    its cap of 100) and sv_f (400 over the global cap of 100); not sv_b (100 <
    100000, and not over the cap of 100 from 18), sv_d (10 < 50), sv_f below 18
    (400 < 500), sv_i (300 < 500: its per-table -1 lifts the global cap);
    disabled sv_c and sv_e (`off` and `false`), which are not pending although
    sv_c is far past its threshold; not sv_j (100 > 5, but a VACUUM finished on
    it within three autovacuum_naptime intervals, the recency condition that
    keeps small hot tables autovacuum keeps up with out). The settings read 0 for autovacuum and 1
    for track_counts. The no-row case on a standby is not tested here.
    """
    by_metric = {q["metric"]: q for q in queries}
    errors = []

    def one(major):
        out = []
        p = fleet.psql(major, SLOW_SETUP + (SLOW_SETUP_18 if major >= 18 else ""), role="postgres")
        if p.returncode != 0:
            return [f"slow setup on {major}: {p.stderr.strip()[-200:]}"]
        want_pending = 4 if major >= 18 else 2
        for metric, want in (
            ("postgresql.collection.slow_heartbeat", "1\tpostgres"),
            ("postgresql.autovacuum.pending_table.count", f"postgres\t{want_pending}\t2"),
            ("postgresql.autovacuum.enabled", "postgres\t0\t1"),
        ):
            for _ in range(10):  # the reload of autovacuum = off and the statistics flush are asynchronous
                p = fleet.psql(major, by_metric[metric]["sql"], tuples=True)
                got = p.stdout.strip()
                if p.returncode == 0 and got == want:
                    break
                time.sleep(1)
            else:
                out.append(f"{metric} on {major}: want {want!r}, got {got!r} {p.stderr.strip()[-120:]}")
        return out

    with ThreadPoolExecutor(len(majors)) as ex:
        for res in ex.map(one, majors):
            errors += res
    print(
        f"slow tier values: {len(majors)} majors, storage parameters, scale factor, disabled and recently vacuumed tables, settings"
    )
    return errors


def check_slot_safe_wal(fleet, queries, majors):
    """safe_wal_size and the WAL counter (F5), on every major, as the monitoring role.

    By metric: the query of postgresql.replication_slot.safe_wal_size has no row for
    a slot while max_slot_wal_keep_size is -1 (the NULL case, filtered), one row with a
    value in (0, keep + one segment] once it is set to 64MB (the finite case), and no row for a slot
    that is lost (about 200 MB written and a CHECKPOINT with the slot unconsumed); a slot
    created without reserving WAL (no restart_lsn) has no row either.
    postgresql.wal.written returns one row on the primary whose value grows after a
    WAL record. Returns the list of mismatch lines.
    """
    by_metric = {q["metric"]: q for q in queries}
    safe_sql = by_metric["postgresql.replication_slot.safe_wal_size"]["sql"]
    wal_sql = by_metric["postgresql.wal.written"]["sql"]

    def rows(major, sql):
        p = fleet.psql(major, sql, tuples=True)
        if p.returncode != 0:
            return None, p.stderr.strip()[-160:]
        return [ln for ln in p.stdout.split("\n") if ln], ""

    def one(major):
        out = []

        def adm(sql):
            p = fleet.psql(major, sql, role="postgres")
            if p.returncode != 0:
                out.append(f"slot setup on {major}: {p.stderr.strip()[-160:]}")
            return p.returncode == 0

        if not adm(
            "SELECT pg_create_physical_replication_slot('sw_reserved', true);"
            "SELECT pg_create_physical_replication_slot('sw_noreserve', false)"
        ):
            return out
        got, err = rows(major, safe_sql)
        if got != []:
            out.append(f"safe_wal_size on {major} with max_slot_wal_keep_size -1: want no row, got {got} {err}")
        if not adm("ALTER SYSTEM SET max_slot_wal_keep_size = '64MB'; SELECT pg_reload_conf()"):
            return out
        for _ in range(10):
            got, err = rows(major, safe_sql)
            if got:
                break
            time.sleep(1)
        ok = got is not None and len(got) == 1 and got[0].split("\t")[0] == "sw_reserved"
        if ok:
            val = float(got[0].split("\t")[2])
            ok = (
                0 < val <= 80 * 1024 * 1024
            )  # the limit plus up to one 16 MB segment of slack (restart_lsn is mid-segment)
        if not ok:
            out.append(
                f"safe_wal_size on {major} with 64MB: want one row for sw_reserved in (0, 80 MiB], got {got} {err}"
            )
        got1, _ = rows(major, wal_sql)
        # transactional: the commit flushes it, a message without a transaction waits for the WAL writer
        adm("SELECT pg_logical_emit_message(true, 'obenhub', 'x')")
        got2, err = rows(major, wal_sql)
        if not (got1 and got2 and len(got1) == 1 and len(got2) == 1 and int(got2[0]) > int(got1[0]) > 0):
            out.append(f"wal.written on {major}: want one growing row, got {got1} then {got2} {err}")
        # 200 MB past the limit, before any CHECKPOINT: the slot is unreserved and the raw
        # safe_wal_size is negative; the query must give a row of 0, not a negative number
        adm(
            "CREATE TABLE sw_fill AS SELECT g, repeat('x', 100) AS pad FROM generate_series(1, 1500000) g;"
            "SELECT pg_switch_wal()"
        )
        p = fleet.psql(
            major,
            "SELECT wal_status, safe_wal_size FROM pg_replication_slots WHERE slot_name = 'sw_reserved'",
            tuples=True,
        )
        raw = p.stdout.strip()
        got, err = rows(major, safe_sql)
        if raw.startswith("unreserved"):
            if not (
                int(raw.split("\t")[1]) < 0
                and got
                and got[0].split("\t")[0] == "sw_reserved"
                and float(got[0].split("\t")[2]) == 0
            ):
                out.append(
                    f"safe_wal_size on {major} for an unreserved slot: want one row of 0 (raw {raw!r}), got {got} {err}"
                )
            else:
                print(f"  unreserved case reached on {major}: raw {raw.split(chr(9))[1]} -> 0")
        else:
            out.append(f"unreserved case not reached on {major} (status {raw!r}); the clamp is untested there")
        # then CHECKPOINT: the slot is lost, safe_wal_size is NULL
        adm("CHECKPOINT; CHECKPOINT")
        for _ in range(10):
            got, err = rows(major, safe_sql)
            if got == []:
                break
            time.sleep(1)
        else:
            p = fleet.psql(
                major, "SELECT wal_status FROM pg_replication_slots WHERE slot_name = 'sw_reserved'", tuples=True
            )
            out.append(
                f"safe_wal_size on {major} for a lost slot: want no row, got {got} (wal_status {p.stdout.strip()!r})"
            )
        return out

    errors = []
    with ThreadPoolExecutor(len(majors)) as ex:
        for res in ex.map(one, majors):
            errors += res
    print(f"slot safe_wal_size and WAL counter: {len(majors)} majors, NULL for -1, finite, lost and no-reserve slots")
    return errors


LOCK_SETUP = """
CREATE TABLE lr (i int); CREATE TABLE lc_a (i int); CREATE TABLE lc_b (i int); CREATE TABLE la (i int);
CREATE TABLE lb_u (i int); CREATE TABLE lb_w (i int); CREATE TABLE lp (i int);
CREATE TABLE lp_big AS SELECT generate_series(1, 100000) AS i;
ALTER TABLE lp_big SET (parallel_workers = 3);
CREATE FUNCTION lp_read(i int) RETURNS bigint LANGUAGE plpgsql STABLE PARALLEL SAFE COST 10000
    AS 'BEGIN IF i % 100 = 0 THEN RETURN (SELECT count(*) FROM lp); END IF; RETURN 0; END';
"""
PARALLEL = (
    "SET parallel_setup_cost = 0; SET parallel_tuple_cost = 0; SET min_parallel_table_scan_size = 0; "
    "SET max_parallel_workers_per_gather = 3; SET parallel_leader_participation = off; "
    "SELECT sum(lp_read(i)) FROM lp_big;"
)


# statement, the row lock it ends with
LOCK_CLAUSES = [
    ("SELECT 1 FROM t FOR UPDATE", "UPDATE"),
    ("select 1 from t for  no key\nupdate;", "NO KEY UPDATE"),
    ("SELECT 1 FROM t FOR SHARE NOWAIT", "SHARE"),
    ("SELECT 1 FROM t FOR KEY SHARE OF t, u SKIP LOCKED ; ", "KEY SHARE"),
    ("SELECT 1 FROM t FOR SHARE OF t FOR UPDATE OF u", "UPDATE"),
    ("SELECT * FROM t WHERE note = 'wait for update'", ""),
    ('SELECT 1 FROM t FOR UPDATE OF "My T", "a-b" SKIP LOCKED;;', "UPDATE"),
    ("SELECT 1 -- all rows\nFROM t FOR UPDATE", "UPDATE"),
    ("UPDATE t SET a = 1", ""),
    ("UPDATE t SET a = 1 -- reserved for update", ""),
    ("SELECT 1 FROM t -- rows kept for share;\n", ""),
    ("BEGIN; CREATE POLICY p ON t FOR UPDATE", ""),
    ("CREATE TABLE u AS SELECT 1 FROM t FOR UPDATE SKIP LOCKED", "UPDATE"),
    ("SELECT 1 FROM t WHERE platform = 1 AND x = 'for update' ORDER BY share", ""),
]


def check_lock_sessions(fleet, queries, majors):
    """The lock records query (queries-locks.yaml), on every major.

    Cases, one after another on a server, because one run has one set of
    limits and pg_locks is server-wide; the majors run side by side.

    plain: a session holds ACCESS EXCLUSIVE, a second one reads the table. No
    row before the wait is 10 s old, then the blocker and the waiter. A role
    with no grants gets two rows too, without an SQL error.
    chain: HEAD blocks B, B blocks C: one blocker, two waiters.
    readers: 25 readers, an ALTER TABLE behind them, 3 readers behind it: 10
    blocker rows do not push out the ALTER TABLE and the sessions behind it,
    and the run says it is truncated.
    deep: HEAD blocks MIDDLE, on which 12 sessions have queued for longer:
    HEAD is found although MIDDLE is not among the 10 longest waits.
    parallel: the workers of a parallel query wait, their leader does not: one
    waiter, the leader, and pg_blocking_pids(leader) covers the workers.

    Returns the list of mismatch lines.
    """
    sql = next(q["sql"] for q in queries if q["file"] == packsql.QUERIES_LOCKS.name)

    def rows(major, role="otel_monitor"):
        p = fleet.psql(major, sql, role=role, header=True)
        if p.returncode != 0:
            return None, p.stderr.strip()[-200:]
        lines = [ln.split("\t") for ln in p.stdout.split("\n") if ln]
        return [dict(zip(lines[0], ln, strict=True)) for ln in lines[1:]], ""

    connected = "postgresql.backend.connection.start"

    def scalar(major, query):
        return fleet.psql(major, query, role="postgres", tuples=True).stdout.strip()

    def until(major, condition, seconds=90):
        """Poll an SQL condition; fixed sleeps raced on a loaded host."""
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            if scalar(major, f"SELECT {condition}") == "t":
                return True
            time.sleep(0.5)
        return False

    def waiting(n):
        """At least n processes wait for a lock, each with its waitstart set."""
        return f"(SELECT count(waitstart) FROM pg_locks WHERE NOT granted) >= {n}"

    old_enough = (
        "(SELECT bool_and(waitstart < clock_timestamp() - interval '11 seconds') FROM pg_locks WHERE NOT granted)"
    )

    def bg(major, app, statement, copies=1):
        """Sessions of their own: one that keeps its stdin open for more statements, or `copies` of one."""
        args = ["docker", "exec", "-i", "-e", "PGPASSWORD", "-e", f"PGAPPNAME={app}", fleet.name(major)]
        psql = "psql -h 127.0.0.1 -U postgres -d postgres -X -q"
        if copies > 1:
            args += ["sh", "-c", f'for i in $(seq {copies}); do {psql} -c "$0" & done; wait', statement]
        else:
            args += psql.split()
        proc = subprocess.Popen(
            args,
            stdin=subprocess.PIPE,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            env={**fleet.env, "PGPASSWORD": fleet.password},
            text=True,
        )
        if copies == 1:
            send(proc, statement)
        return proc

    def send(proc, statement):
        proc.stdin.write(statement + "\n")
        proc.stdin.flush()

    def lock(table):
        return f"BEGIN; LOCK TABLE {table} IN ACCESS EXCLUSIVE MODE;"

    def held(table):
        return f"EXISTS (SELECT 1 FROM pg_locks WHERE relation = '{table}'::regclass AND granted AND mode = 'AccessExclusiveLock')"

    def by_app(got, app):
        return [r for r in got if r["postgresql.application_name"] == app]

    def shape(got):
        """(blocker applications, waiter applications, the values of the truncated column)"""
        return (
            [r["postgresql.application_name"] for r in got if r["postgresql.lock.role"] == "blocker"],
            [r["postgresql.application_name"] for r in got if r["postgresql.lock.role"] == "waiter"],
            {r.get("postgresql.lock.truncated") for r in got},
        )

    def edge(waiter, blocker):
        return waiter["postgresql.blocking.pids"] == "{" + blocker["postgresql.pid"] + "}"

    def one(major):
        out = []
        p = fleet.psql(
            major,
            LOCK_SETUP + "CREATE ROLE lr_bare LOGIN PASSWORD :'pw';",
            role="postgres",
            extra=["-v", f"pw={fleet.password}"],
        )
        if p.returncode != 0:
            return [f"lock records setup on {major}: {p.stderr.strip()[-200:]}"]
        procs = []

        def need(name, condition):
            if not until(major, condition):
                out.append(f"lock records, {name} on {major}: not reached: {condition}")

        def judge(name, check):
            need(name, old_enough)
            got, err = rows(major)
            try:
                ok = got is not None and check(got)
            except (KeyError, IndexError, ValueError):
                ok = False
            if not ok:
                out.append(f"lock records, {name} on {major}: {got} {err}")

        def end():
            sessions = "FROM pg_stat_activity WHERE application_name LIKE 'lr\\_%'"
            scalar(major, f"SELECT count(pg_terminate_backend(pid)) {sessions}")
            need("end", f"NOT EXISTS (SELECT 1 {sessions})")
            for proc in procs:
                proc.stdin.close()
                proc.wait(timeout=60)
            procs.clear()

        # plain
        procs.append(bg(major, "lr_head", lock("lr") + " SELECT pg_sleep(300);"))
        need("plain", held("lr"))
        padding = "x" * 300
        procs.append(bg(major, "lr_waiter", f"SELECT '{padding}' FROM lr for  update;"))
        need("plain", waiting(1))
        got, err = rows(major)
        # the wait is read after the query: when it is still short, the query saw a shorter one
        short = (
            "(SELECT bool_and(waitstart > clock_timestamp() - interval '9 seconds') FROM pg_locks WHERE NOT granted)"
        )
        if scalar(major, f"SELECT {short}") == "t" and got != []:
            out.append(f"lock records, plain on {major} before 10 s: want no row, got {got} {err}")

        def plain(got):
            b, w = got
            return (
                shape(got) == (["lr_head"], ["lr_waiter"], {"false"})
                and b["postgresql.lock.blocked_session.count"] == "1"
                and "pg_sleep" in b["db.query.text"]
                and (b["postgresql.lock.clause"], w["postgresql.lock.clause"]) == ("", "FOR UPDATE")
                and len(w["db.query.text"]) == 200
                and edge(w, b)
                and int(w["postgresql.blocking.wait_duration"]) >= 10
                and f"blocked by {b['postgresql.pid']}" in w["body"]
                # both connect over TCP from 127.0.0.1; a Unix socket has port -1
                and {(r["network.peer.address"], int(r["network.peer.port"]) > 0) for r in got} == {("127.0.0.1", True)}
                and all(re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", r[connected]) for r in got)
            )

        judge("plain", plain)
        got, err = rows(major, "lr_bare")
        if got is None or len(got) != 2:
            out.append(f"lock records on {major} without grants: want two rows and no error, got {got} {err}")
        elif any(r["network.peer.address"] or r["network.peer.port"] or r[connected] for r in got):
            out.append(f"lock records on {major} without grants: want no client address or start, got {got}")
        for statement, want in LOCK_CLAUSES:
            quoted = "'" + statement.replace("'", "''") + "'"
            expression = re.search(r"(CASE WHEN r\.query .*) AS clause\n", sql)[1].replace("r.query", quoted)
            found = scalar(major, f"SELECT {expression}")
            if found != want:
                out.append(f"lock clause on {major} of {statement!r}: got {found!r}, want {want!r}")
        end()

        # chain
        procs.append(bg(major, "lr_head", lock("lc_a") + " SELECT pg_sleep(300);"))
        need("chain", held("lc_a"))
        procs.append(bg(major, "lr_b", lock("lc_b") + " SELECT count(*) FROM lc_a;"))
        need("chain", waiting(1))
        procs.append(bg(major, "lr_c", "SELECT count(*) FROM lc_b;"))
        need("chain", waiting(2))

        def chain(got):
            (head,), (b,), (c,) = (by_app(got, a) for a in ("lr_head", "lr_b", "lr_c"))
            return (
                shape(got) == (["lr_head"], ["lr_b", "lr_c"], {"false"})
                and edge(b, head)
                and edge(c, b)
                and b["postgresql.lock.blocked_session.count"] == "1"
                and head["postgresql.lock.blocked_session.count"] == "1"
            )

        judge("chain", chain)
        end()

        # readers
        procs.append(bg(major, "lr_reader", "BEGIN; SELECT count(*) FROM la; SELECT pg_sleep(300);", copies=25))
        need(
            "readers",
            "(SELECT count(*) FROM pg_locks WHERE relation = 'la'::regclass AND granted) = 25",
        )
        procs.append(bg(major, "lr_alter", "ALTER TABLE la ADD COLUMN x int;"))
        need("readers", waiting(1))
        procs.append(bg(major, "lr_queued", "SELECT count(*) FROM la;", copies=3))
        need("readers", waiting(4))

        def readers(got):
            alter = by_app(got, "lr_alter")[0]
            return (
                shape(got) == (["lr_reader"] * 10, ["lr_alter"] + ["lr_queued"] * 3, {"true"})
                and alter["postgresql.lock.blocked_session.count"] == "3"
                and len(alter["postgresql.blocking.pids"].split(",")) == 10
                and "blocks at least 3 session(s)" in alter["body"]
                and all(edge(r, alter) for r in by_app(got, "lr_queued"))
            )

        judge("readers", readers)
        end()

        # deep
        procs.append(bg(major, "lr_head", lock("lb_w") + " SELECT pg_sleep(300);"))
        need("deep", held("lb_w"))
        middle = bg(major, "lr_middle", lock("lb_u"))
        procs.append(middle)
        need("deep", held("lb_u"))
        procs.append(bg(major, "lr_queued", "SELECT count(*) FROM lb_u;", copies=12))
        need("deep", waiting(12))
        send(middle, "SELECT count(*) FROM lb_w;")
        need("deep", waiting(13))

        def deep(got):
            head = by_app(got, "lr_head")[0]
            mid = by_app(got, "lr_middle")[0]
            behind = by_app(got, "lr_queued")
            unknown = [r for r in behind if r["postgresql.blocking.pids"] == ""]
            return (
                shape(got) == (["lr_head"], ["lr_middle"] + ["lr_queued"] * 9, {"true"})
                and edge(mid, head)
                and mid["postgresql.lock.blocked_session.count"] == "10"
                and all("blockers not looked up" in r["body"] for r in unknown)
                and all(edge(r, mid) for r in behind if r not in unknown)
            )

        judge("deep", deep)
        end()

        # third level: the ten longest waits are behind second, second behind first, first behind the head
        procs.append(bg(major, "lr_head", lock("lb_w") + " SELECT pg_sleep(300);"))
        need("third level", held("lb_w"))
        first = bg(major, "lr_first", lock("lc_a"))
        second = bg(major, "lr_second", lock("lb_u"))
        procs.extend([first, second])
        need("third level", held("lc_a"))
        need("third level", held("lb_u"))
        procs.append(bg(major, "lr_queued", "SELECT count(*) FROM lb_u;", copies=12))
        need("third level", waiting(12))
        send(second, "SELECT count(*) FROM lc_a;")
        need("third level", waiting(13))
        send(first, "SELECT count(*) FROM lb_w;")
        need("third level", waiting(14))

        def third(got):
            (head,), (one,), (two,) = (by_app(got, a) for a in ("lr_head", "lr_first", "lr_second"))
            return (
                shape(got) == (["lr_head"], ["lr_second", "lr_first"] + ["lr_queued"] * 8, {"true"})
                and edge(one, head)
                and edge(two, one)
                and two["postgresql.lock.blocked_session.count"] == "10"
            )

        judge("third level", third)
        end()

        # parallel
        procs.append(bg(major, "lr_head", lock("lp") + " SELECT pg_sleep(300);"))
        need("parallel", held("lp"))
        procs.append(bg(major, "lr_parallel", PARALLEL))
        need("parallel", waiting(2))
        leader = "(SELECT pid FROM pg_stat_activity WHERE application_name = 'lr_parallel' AND leader_pid IS NULL)"
        need("parallel", f"NOT EXISTS (SELECT 1 FROM pg_locks WHERE NOT granted AND pid = {leader})")

        def parallel(got):
            head, waiter = got
            covered = scalar(major, f"SELECT DISTINCT unnest(pg_blocking_pids({leader}))")
            return (
                shape(got) == (["lr_head"], ["lr_parallel"], {"false"})
                and covered == head["postgresql.pid"]
                and waiter["postgresql.pid"] == scalar(major, f"SELECT {leader}")
                and edge(waiter, head)
                and head["postgresql.lock.blocked_session.count"] == "1"
            )

        judge("parallel", parallel)
        end()
        fleet.psql(
            major,
            "DROP TABLE lr, lc_a, lc_b, la, lb_u, lb_w, lp, lp_big; DROP FUNCTION lp_read(int); DROP ROLE lr_bare",
            role="postgres",
        )
        return out

    errors = []
    with ThreadPoolExecutor(len(majors)) as ex:
        for res in ex.map(one, majors):
            errors += res
    print(
        f"lock records: {len(majors)} majors, no row below 10 s, plain, chain, readers, deep, third level, "
        "parallel, no grants"
    )
    return errors


def check_activity(fleet, queries, majors):
    """The activity samples query (queries-activity.yaml), on every major.

    Sessions in a database of their own: 3 in the same pg_sleep, the first 3 s before the others, one idle in a
    transaction that locks a table, one that waits for that table (no query id yet), one idle and one of the monitoring
    role (no rows). Then statements that differ in their shape, so in their query id: at 20 groups nothing is marked, at
    22 there are 20 rows, all marked, with the group of 3 first. Parallel workers are not tested.
    """
    sql = next(q["sql"] for q in queries if q["file"] == packsql.QUERIES_ACTIVITY.name)

    def session(major, statement, role="postgres"):
        """A session in database act that runs the statement and stays connected."""
        psql = ["psql", "-h", "127.0.0.1", "-U", role, "-d", "act", "-X", "-q"]
        proc = subprocess.Popen(
            ["docker", "exec", "-i", "-e", "PGPASSWORD", fleet.name(major), *psql],
            stdin=subprocess.PIPE,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            env={**fleet.env, "PGPASSWORD": fleet.password},
            text=True,
        )
        proc.stdin.write(statement + "\n")
        proc.stdin.flush()
        return proc

    def running(major, condition):
        """A superuser's session in database act meets the condition, within 60 s."""
        sql = f"SELECT EXISTS (SELECT 1 FROM pg_stat_activity WHERE datname = 'act' AND usename = 'postgres' AND {condition})"
        for _ in range(120):
            if fleet.psql(major, sql, role="postgres", tuples=True).stdout.strip() == "t":
                return True
            time.sleep(0.5)
        return False

    def one(major):
        out, procs = [], []

        def rows():
            p = fleet.psql(major, sql, header=True)
            lines = p.stdout.rstrip("\n").split("\n")
            if p.returncode != 0 or not lines[0]:
                return [{"error": p.stderr.strip()[-200:]}]
            head = lines[0].split("\t")
            return [
                r
                for r in (dict(zip(head, x.split("\t"), strict=True)) for x in lines[1:])
                if r["db.namespace"] == "act"
            ]

        def until(want):
            for _ in range(60):
                got = rows()
                if want(got):
                    return None
                time.sleep(1)
            return got

        p = fleet.psql(major, "CREATE DATABASE act", role="postgres")
        if p.returncode != 0:
            return [f"activity setup on {major}: {p.stderr.strip()[-200:]}"]
        try:
            procs.append(session(major, "SELECT pg_sleep(300);"))
            if not running(major, "wait_event = 'PgSleep'"):
                return [f"activity on {major}: the first session did not start"]
            time.sleep(3)
            procs += [session(major, "SELECT pg_sleep(300);") for _ in range(2)]
            procs.append(session(major, "SET statement_timeout = 0; SELECT pg_sleep(300);", role="otel_monitor"))
            procs.append(session(major, "CREATE TABLE act_t (); BEGIN; LOCK TABLE act_t;"))
            if not running(major, "state = 'idle in transaction'"):
                return [f"activity on {major}: the table was not locked"]
            procs += [session(major, "SELECT * FROM act_t;"), session(major, "SELECT 1;")]

            def grouped(got):
                by = {(r.get("postgresql.state"), r.get("postgresql.wait_event.name")): r for r in got}
                asleep, idle, waits = (
                    by.get(k)
                    for k in (("active", "PgSleep"), ("idle in transaction", "ClientRead"), ("active", "relation"))
                )
                return (
                    len(got) == 3
                    and asleep
                    and idle
                    and waits
                    and [r["postgresql.activity.session.count"] for r in (asleep, idle, waits)] == ["3", "1", "1"]
                    and [r["postgresql.wait_event.type"] for r in (asleep, idle, waits)]
                    == ["Timeout", "Client", "Lock"]
                    and asleep["postgresql.queryid"] not in ("", idle["postgresql.queryid"])
                    and waits["postgresql.queryid"] == ""
                    and {r["postgresql.activity.truncated"] for r in got} == {"false"}
                )

            bad = until(grouped)
            if bad is not None:
                return [f"activity groups on {major}: {bad}"]
            ages = "extract(epoch FROM clock_timestamp() - query_start)"
            p = fleet.psql(
                major,
                f"SELECT min({ages}), max({ages}) FROM pg_stat_activity WHERE datname = 'act' AND usename = 'postgres'"
                " AND wait_event = 'PgSleep'",
                role="postgres",
                tuples=True,
            )
            youngest, oldest = (float(x) for x in p.stdout.split())
            got = next(float(r["postgresql.activity.longest_age"]) for r in rows() if "3" in r.values())
            if oldest - youngest < 2.5 or not oldest - 0.1 <= got <= oldest + 30:
                out.append(f"activity age on {major}: {got}, sessions {youngest} to {oldest}")

            def add(numbers):
                return [session(major, f"SELECT pg_sleep(300){', 1' * n};") for n in numbers]

            def marks(got):
                return len(got), {r["postgresql.activity.truncated"] for r in got}

            procs += add(range(1, 18))
            bad = until(lambda got: marks(got) == (20, {"false"}))
            if bad is not None:
                out.append(f"activity below the cap on {major}: {marks(bad)}")
            procs += add(range(18, 20))
            bad = until(lambda got: marks(got) == (20, {"true"}) and got[0]["postgresql.activity.session.count"] == "3")
            if bad is not None:
                out.append(f"activity cap on {major}: {marks(bad)}, first {bad[0]}")
        finally:
            fleet.psql(major, "DROP DATABASE act WITH (FORCE)", role="postgres")
            for p in procs:
                p.kill()
        return out

    errors = []
    with ThreadPoolExecutor(len(majors)) as ex:
        for res in ex.map(one, majors):
            errors += res
    print(
        f"activity samples: {len(majors)} majors, grouped, idle left out, monitoring role left out, no id in a table lock wait, cap of 20 marked"
    )
    return errors


def check_wal_writers(fleet, queries, majors):
    """The WAL records query (queries-wal.yaml), on every major.

    In a database of its own with pg_stat_statements, after a reset: one INSERT by two roles is one row of 2 entries and
    2 calls; a write of the monitoring role has no row; the text of CREATE ROLE ... PASSWORD and of a
    statement with a URL is cut, a password on a later line with the lines after it; a long statement keeps its line
    breaks and at most 1000 characters; every row has the time it counts since, its own one from 17 (not with the
    extension at 1.10); a role without pg_read_all_stats gets no row; a standby none. Then a new statement run by 30
    roles after 21 statements that wrote more, their entries 68 s old: from 17 it is one row of 30 entries (the group by
    bytes per second; more than 20 rows, at most 40), before 17 it is not (the documented gap: the 20 by total only). A
    small old statement is in neither, and all rows are marked.
    Takes over a minute per major.
    """
    sql = next(q["sql"] for q in queries if q["file"] == packsql.QUERIES_WAL.name)
    db = ["-d", "walw"]
    pw = ["-c", r"\getenv pw PGPASSWORD"]

    def one(major):
        out = []

        def adm(statement):
            p = fleet.psql(major, statement, role="postgres", extra=db)
            if p.returncode != 0:
                out.append(f"wal setup on {major}: {p.stderr.strip()[-200:]}")

        def rows(role="otel_monitor", extra=db):
            p = fleet.psql(major, sql, role=role, extra=[*extra, "--csv"])  # statement texts have line breaks
            if p.returncode != 0:
                out.append(f"wal query on {major} as {role}: {p.stderr.strip()[-200:]}")
                return []
            return list(csv.DictReader(io.StringIO(p.stdout)))

        def of(got, start):
            return [r for r in got if r["db.query.text"].startswith(start)]

        p = fleet.psql(major, "CREATE DATABASE walw", role="postgres")
        if p.returncode != 0:
            return [f"wal setup on {major}: {p.stderr.strip()[-200:]}"]
        adm("CREATE EXTENSION pg_stat_statements")
        p = fleet.psql(
            major,
            "SELECT format('CREATE ROLE %I LOGIN PASSWORD %L', r, :'pw') "
            "FROM unnest(ARRAY['wal_writer', 'wal_plain']) r \\gexec\n"
            "CREATE TABLE ww (i bigint, note text); GRANT INSERT ON ww TO wal_writer, otel_monitor;\n"
            "SELECT pg_stat_statements_reset();",
            role="postgres",
            extra=[*db, *pw],
        )
        if p.returncode != 0:
            return [f"wal setup on {major}: {p.stderr.strip()[-200:]}"]
        insert = "INSERT INTO ww (i) SELECT g FROM generate_series(1, 2000) g"
        adm(insert)
        p = fleet.psql(major, insert, role="wal_writer", extra=db)
        p2 = fleet.psql(
            major, "SET default_transaction_read_only = off; INSERT INTO ww (note) VALUES ('monitor')", extra=db
        )
        if p.returncode or p2.returncode:
            out.append(f"wal setup on {major}: {(p.stderr + p2.stderr).strip()[-200:]}")
        adm("CREATE ROLE wal_login PASSWORD 'PLANTED-1'")
        adm("COMMENT ON TABLE ww IS 'postgresql://u:PLANTED-2@h/d'")
        adm("COMMENT ON COLUMN ww.i IS 'first line\npassword PLANTED-3\nPLANTED-4'")
        adm("INSERT INTO ww (i)\n\n   SELECT g FROM generate_series(1, 100) g\n WHERE g > 0" + " AND g > 0" * 150)
        got = rows()
        two = of(got, "INSERT INTO ww (i) SELECT g FROM generate_series($1, $2) g")
        two = [r for r in two if " WHERE " not in r["db.query.text"]]
        facts = [(r["postgresql.statement.calls"], r["postgresql.statement.entries"], r["db.namespace"]) for r in two]
        if facts != [("2", "2", "walw")] or not int(two[0]["postgresql.statement.wal.written"]) > 0:
            out.append(f"wal on {major}: want one row of 2 entries for the INSERT of two roles, got {two}")
        else:
            first, latest = (
                two[0]["postgresql.statement.stats_since"],
                two[0]["postgresql.statement.latest_stats_since"],
            )
            if not first <= latest or (first < latest) != (major >= 17):
                out.append(f"wal on {major}: earliest and latest start of two entries: {first}, {latest}")
        if of(got, "INSERT INTO ww (note)"):
            out.append(f"wal on {major}: the monitoring role's write is listed")
        for start, want in (
            ("CREATE ROLE wal_login", "CREATE ROLE wal_login PASSWORD***[cut]"),
            ("COMMENT ON TABLE ww", "COMMENT ON TABLE ww IS 'postgresql://***[cut]"),
            ("COMMENT ON COLUMN ww.i", "COMMENT ON COLUMN ww.i IS 'first line\npassword***[cut]"),
        ):
            texts = [r["db.query.text"] for r in of(got, start)]
            if texts != [want]:
                out.append(f"wal on {major}: want {want!r}, got {texts}")
        if any("PLANTED" in v for r in got for v in r.values()):
            out.append(f"wal on {major}: a planted secret is in the records")
        long = [r["db.query.text"] for r in got if " WHERE " in r["db.query.text"]]
        # psql drops the blank line of the statement before it sends it
        if len(long) != 1 or not 900 < len(long[0]) <= 1000 or "\n   SELECT" not in long[0]:
            out.append(f"wal on {major}: long statement {[(len(x), x[:120]) for x in long]}")
        if not all(
            re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{6}Z", r[f"postgresql.statement.{key}"])
            for r in got
            for key in ("stats_since", "latest_stats_since")
        ):
            out.append(f"wal on {major}: stats_since {[r['postgresql.statement.stats_since'] for r in got]}")
        # 17 and later: each entry's own time, so not all equal; below: the reset time of the whole view
        since = {r["postgresql.statement.stats_since"] for r in got}
        own = {r["postgresql.statement.own_stats_since"] for r in got}
        if (len(since) == 1) != (major < 17) or own != {"false" if major < 17 else "true"}:
            out.append(f"wal on {major}: {len(since)} different stats_since among {len(got)} rows, own {own}")
        if major >= 17:  # the view follows the extension's version, not the server's
            p = fleet.psql(major, "CREATE DATABASE walw110", role="postgres")
            p2 = fleet.psql(
                major, "CREATE EXTENSION pg_stat_statements VERSION '1.10'", role="postgres", extra=["-d", "walw110"]
            )
            older = rows(extra=["-d", "walw110"])
            if p.returncode or p2.returncode or {r["postgresql.statement.own_stats_since"] for r in older} != {"false"}:
                out.append(f"wal on {major}: extension 1.10: {(p.stderr + p2.stderr).strip()[-200:]} {older[:1]}")
        if {r["postgresql.statement.wal.truncated"] for r in got} != {"false"}:
            out.append(f"wal on {major}: marked truncated with {len(got)} rows")
        if rows(role="wal_plain"):
            out.append(f"wal on {major}: a role without pg_read_all_stats gets rows")
        standby = (
            "pg_basebackup -U postgres -c fast -D /tmp/walstandby -R -X stream "
            "&& pg_ctl -D /tmp/walstandby -w -l /tmp/walstandby.log -o '-p 5434 -c shared_preload_libraries=pg_stat_statements' start"
        )
        p = packsql.run(["docker", "exec", "-u", "postgres", fleet.name(major), "sh", "-c", standby], check=False)
        if p.returncode != 0:
            out.append(f"wal on {major}: standby: {p.stderr.strip()[-200:]}")
        else:
            on_standby = [*db, "-p", "5434"]
            p = fleet.psql(major, "SELECT pg_is_in_recovery()", extra=on_standby, tuples=True)
            if p.stdout.strip() != "t" or rows(extra=on_standby):
                out.append(f"wal on {major}: standby: rows, or not in recovery: {p.stdout!r}")
            packsql.run(
                ["docker", "exec", "-u", "postgres", fleet.name(major), "pg_ctl", "-D", "/tmp/walstandby", "stop"],
                check=False,
            )
        adm("DROP ROLE wal_login")
        fill = "INSERT INTO {} SELECT g, repeat('x', 40) FROM generate_series(1, {}) g"
        adm(
            "".join(f"CREATE TABLE ww_old_{n} (i int, t text);" for n in range(21))
            + "".join(f"CREATE ROLE wal_t{n};" for n in range(30))
            + "CREATE TABLE ww_new (i int, t text); GRANT INSERT ON ww_new TO PUBLIC"
        )
        adm("SELECT pg_stat_statements_reset()")
        adm(";".join(fill.format(f"ww_old_{n}", 2100) for n in range(21)))
        adm("INSERT INTO ww_new (i) VALUES (1)")  # old, seldom used and small: outside both groups, so rows are marked
        time.sleep(68)  # over 60 * 2100 / 2000 s: then the new statement's bytes per second are the larger ones
        adm("".join(f"SET ROLE wal_t{n}; {fill.format('ww_new', 66)};\n" for n in range(30)))  # 1980 rows in all
        got = rows()
        new = of(got, "INSERT INTO ww_new")
        old = of(got, "INSERT INTO ww_old_")
        if of(got, "INSERT INTO ww_new (i)"):
            out.append(f"wal on {major}: the small old statement is listed")
        marks = {r["postgresql.statement.wal.truncated"] for r in got}
        sizes = [int(r["postgresql.statement.wal.written"]) for r in got]
        if marks != {"true"} or sizes != sorted(sizes, reverse=True):
            out.append(f"wal on {major}: want all rows marked, largest first, got {marks} {sizes}")
        if len(old) < 20 or (new and not int(new[0]["postgresql.statement.wal.written"]) < sizes[19]):
            out.append(f"wal on {major}: setup: {len(old)} old statements, the new one is not below them: {sizes}")
        many = [(r["postgresql.statement.entries"], r["postgresql.statement.calls"]) for r in new]
        if major >= 17 and not (many == [("30", "30")] and 20 < len(got) <= 40):
            out.append(
                f"wal on {major}: want the new writer of 30 roles as one of 21 to 40 rows, got {many} of {len(got)}"
            )
        if major < 17 and (new or len(got) != 20):
            out.append(f"wal on {major}: want 20 rows without the new writer, got {len(new)} of {len(got)}")
        # later checks drop otel_monitor, which a grant in one of these databases would prevent
        for name in ("walw", "walw110") if major >= 17 else ("walw",):
            p = fleet.psql(major, f"DROP DATABASE {name} WITH (FORCE)", role="postgres")
            if p.returncode != 0:
                out.append(f"wal cleanup on {major}: {p.stderr.strip()[-200:]}")
        roles = ", ".join(["wal_writer", "wal_plain", *(f"wal_t{n}" for n in range(30))])
        p = fleet.psql(major, f"DROP ROLE {roles}", role="postgres")
        if p.returncode != 0:
            out.append(f"wal cleanup on {major}: {p.stderr.strip()[-200:]}")
        return out

    errors = []
    with ThreadPoolExecutor(len(majors)) as ex:
        for res in ex.map(one, majors):
            errors += res
    print(
        f"WAL records: {len(majors)} majors, a row per statement, monitoring role left out, text cut, bounds, standby none"
    )
    return errors


def check_locks_indexes(fleet, queries, majors):
    """The lock-table, invalid-index and unvalidated-constraint queries (F5c), on every major.

    Lock table: the limit is max_locks_per_transaction * (max_connections +
    max_prepared_transactions) of the server; a transaction that writes a row (its transactionid lock is one entry), holds 100
    advisory locks and a lock on 5 tables (fast-path, not counted) raises the
    count by exactly 101, and a second session waiting for one of those
    advisory locks (same object, not granted) adds nothing. Invalid indexes: a
    failed CREATE UNIQUE INDEX CONCURRENTLY counts; an index another role is
    building (CREATE INDEX CONCURRENTLY waiting for an open writer) does not,
    which also shows that otel_monitor (pg_monitor) sees that role's rows of
    pg_stat_progress_create_index; after the build it is valid and the count
    stays at the one failed index. Constraints: NOT VALID counts, VALIDATE
    CONSTRAINT removes it. Returns the list of mismatch lines.
    """
    by_metric = {q["metric"]: q for q in queries}
    lock_sql = by_metric["postgresql.lock.waiting_session.count"]["sql"]
    idx_sql = by_metric["postgresql.index.invalid.count"]["sql"]
    con_sql = by_metric["postgresql.constraint.unvalidated.count"]["sql"]

    def one_row(major, sql, cols):
        p = fleet.psql(major, sql, tuples=True)
        f = p.stdout.strip().split("\t")
        if p.returncode != 0 or len(f) != cols:
            return None, f"{p.stdout.strip()!r} {p.stderr.strip()[-160:]}"
        return f, ""

    def bg(major, sql):
        """Start sql in a session of its own as postgres without waiting for it."""
        args = ["docker", "exec", "-i", "-e", "PGPASSWORD", fleet.name(major)]
        args += [
            "psql",
            "-h",
            "127.0.0.1",
            "-U",
            "postgres",
            "-d",
            "postgres",
            "-X",
            "-q",
            "-v",
            "ON_ERROR_STOP=1",
            "-f",
            "-",
        ]
        proc = subprocess.Popen(
            args,
            stdin=subprocess.PIPE,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            text=True,
            env={**fleet.env, "PGPASSWORD": fleet.password},
        )
        proc.stdin.write(sql)
        proc.stdin.close()
        return proc

    def lock_count(major):
        f, err = one_row(major, lock_sql, 4)
        return (int(f[2]), int(f[3])) if f else (None, err)

    def until(fn, want, tries=60):
        for _ in range(tries):
            got = fn()
            if got == want:
                return got
            time.sleep(1)
        return got

    def scalar(major, sql):
        return fleet.psql(major, sql, role="postgres", tuples=True).stdout.strip()

    def end_sleepers(major):
        """End the background sessions that keep a transaction open, once the checks that need it are done."""
        scalar(major, "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE wait_event = 'PgSleep'")

    def one(major):
        out = []
        p = fleet.psql(
            major,
            "CREATE TABLE lk1 (i int); CREATE TABLE lk2 (i int); CREATE TABLE lk3 (i int); CREATE TABLE lk4 (i int);"
            "CREATE TABLE lk5 (i int); CREATE TABLE ixa (a int); INSERT INTO ixa VALUES (1), (1);"
            "CREATE TABLE ixb (b int); CREATE TABLE cx (c int); INSERT INTO cx VALUES (-1)",
            role="postgres",
        )
        if p.returncode != 0:
            return [f"F5c setup on {major}: {p.stderr.strip()[-200:]}"]
        # lock table
        sets = (
            fleet.psql(
                major,
                "SELECT current_setting('max_locks_per_transaction')::int, current_setting('max_connections')::int,"
                "current_setting('max_prepared_transactions')::int",
                role="postgres",
                tuples=True,
            )
            .stdout.strip()
            .split("\t")
        )
        want_limit = int(sets[0]) * (int(sets[1]) + int(sets[2])) if len(sets) == 3 else None
        base, limit = lock_count(major)
        if base is None or limit != want_limit:
            out.append(f"lock table on {major}: base {base}, limit {limit!r}, want limit {want_limit}")
            return out
        holder = bg(
            major,
            "BEGIN; INSERT INTO lk1 VALUES (1); SELECT count(pg_advisory_xact_lock(g)) FROM generate_series(1, 100) g;"
            "SELECT count(*) FROM lk1, lk2, lk3, lk4, lk5; SELECT pg_sleep(600); COMMIT;",
        )
        got = until(lambda: lock_count(major)[0], base + 101)
        if got != base + 101:
            out.append(
                f"lock table on {major} (holder exit {holder.poll()}, {holder.stderr.read()[-200:] if holder.poll() is not None else ''}): an xid, 100 advisory locks and 5 fast-path table locks: count {got}, want {base + 101}"
            )
        waiter = bg(major, "SELECT pg_advisory_xact_lock(1); SELECT 1")
        waiting = "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND NOT granted"
        if until(lambda: scalar(major, waiting), "1") != "1":
            out.append(f"lock table on {major}: the second session does not wait for the advisory lock")
        got = lock_count(major)[0]
        if got != base + 101:
            out.append(
                f"lock table on {major}: a waiter on a held advisory lock changed the count to {got}, want {base + 101}"
            )
        end_sleepers(major)
        for proc in (holder, waiter):
            proc.wait(timeout=60)
        got = until(lambda: lock_count(major)[0], base)
        if got != base:
            out.append(f"lock table on {major}: after the sessions ended the count is {got}, want {base}")
        # invalid indexes
        f, err = one_row(major, idx_sql, 2)
        idx0 = int(f[1]) if f else None
        if f is None or f[0] != "postgres" or idx0 != 0:
            out.append(f"invalid indexes on {major}: start {f} {err}, want postgres 0")
            return out
        p = fleet.psql(major, "CREATE UNIQUE INDEX CONCURRENTLY ixa_u ON ixa (a)", role="postgres")
        if p.returncode == 0:
            out.append(f"invalid indexes on {major}: the unique build on a duplicate did not fail")
        f, err = one_row(major, idx_sql, 2)
        if f is None or int(f[1]) != 1:
            out.append(f"invalid indexes on {major}: after the failed build {f} {err}, want 1")
        writer = bg(major, "BEGIN; INSERT INTO ixb VALUES (1); SELECT pg_sleep(600); COMMIT;")
        # the build waits only for a transaction that already holds its lock on the table
        writing = (
            "SELECT count(*) FROM pg_locks WHERE relation = 'ixb'::regclass AND mode = 'RowExclusiveLock' AND granted"
        )
        if until(lambda: scalar(major, writing), "1") != "1":
            out.append(f"invalid indexes on {major}: the writer holds no lock on ixb")
        builder = bg(major, "CREATE INDEX CONCURRENTLY ixb_i ON ixb (b)")

        def prog():
            p = fleet.psql(major, "SELECT count(*) FROM pg_stat_progress_create_index", tuples=True)
            return p.stdout.strip()

        if until(prog, "1") != "1":
            out.append(
                f"invalid indexes on {major}: otel_monitor sees no pg_stat_progress_create_index row of the build"
            )

        def invalid():
            p = fleet.psql(major, "SELECT count(*) FROM pg_index WHERE NOT indisvalid", role="postgres", tuples=True)
            return p.stdout.strip()

        # the progress row is there before the new index is committed to the catalog, so wait for that too
        raw = until(invalid, "2")
        f, err = one_row(major, idx_sql, 2)
        if raw != "2" or f is None or int(f[1]) != 1:
            out.append(f"invalid indexes on {major}: during the build catalog {raw!r} (want 2), query {f} (want 1)")
        end_sleepers(major)
        for proc in (writer, builder):
            proc.wait(timeout=60)
        f, err = one_row(major, idx_sql, 2)
        if f is None or int(f[1]) != 1:
            out.append(f"invalid indexes on {major}: after the build {f} {err}, want 1 (the failed ixa_u)")
        # partitioned parent index ON ONLY (invalid until the partition indexes are attached) is not counted,
        # an invalid index on a leaf partition is
        p = fleet.psql(
            major,
            "CREATE TABLE pt (a int) PARTITION BY RANGE (a); CREATE TABLE pt1 PARTITION OF pt FOR VALUES FROM (0) TO (10);"
            "CREATE TABLE pt2 PARTITION OF pt FOR VALUES FROM (10) TO (20); INSERT INTO pt2 VALUES (11), (11);"
            "CREATE INDEX pt_i ON ONLY pt (a)",
            role="postgres",
        )
        if p.returncode != 0:
            out.append(f"partitioned setup on {major}: {p.stderr.strip()[-200:]}")
            return out
        raw = fleet.psql(
            major,
            "SELECT count(*) FROM pg_index WHERE NOT indisvalid AND indexrelid = 'pt_i'::regclass",
            role="postgres",
            tuples=True,
        )
        f, err = one_row(major, idx_sql, 2)
        if raw.stdout.strip() != "1" or f is None or int(f[1]) != 1:
            out.append(
                f"partitioned index on {major}: parent invalid {raw.stdout.strip()!r} (want 1), count {f} (want 1)"
            )
        fleet.psql(major, "CREATE UNIQUE INDEX CONCURRENTLY pt2_u ON pt2 (a)", role="postgres")
        f, err = one_row(major, idx_sql, 2)
        if f is None or int(f[1]) != 2:
            out.append(f"partitioned index on {major}: invalid leaf index {f} {err}, want 2 (ixa_u and pt2_u)")
        # constraints
        f, err = one_row(major, con_sql, 2)
        c0 = int(f[1]) if f else None
        if f is None or f[0] != "postgres" or c0 != 0:
            out.append(f"constraints on {major}: start {f} {err}, want postgres 0")
            return out
        p = fleet.psql(major, "ALTER TABLE cx ADD CONSTRAINT cx_ck CHECK (c > 0) NOT VALID", role="postgres")
        f, err = one_row(major, con_sql, 2)
        if p.returncode != 0 or f is None or int(f[1]) != 1:
            out.append(f"constraints on {major}: NOT VALID {f} {err} {p.stderr.strip()[-120:]}, want 1")
        fleet.psql(major, "DELETE FROM cx; ALTER TABLE cx VALIDATE CONSTRAINT cx_ck", role="postgres")
        f, err = one_row(major, con_sql, 2)
        if f is None or int(f[1]) != 0:
            out.append(f"constraints on {major}: after VALIDATE {f} {err}, want 0")
        return out

    errors = []
    with ThreadPoolExecutor(len(majors)) as ex:
        for res in ex.map(one, majors):
            errors += res
    print(
        f"lock table, invalid indexes, unvalidated constraints: {len(majors)} majors, fast-path and waiting rows, running build"
    )
    return errors


ROLE_SEQUENCES_SQL = packsql.REPO / "packs/postgresql/monitoring-role-sequences.sql"
INT4_MAX = 2147483647
INT8_MAX = 9223372036854775807


def check_sequences(fleet, queries, majors):
    """The sequence queries of the slow tier (F5), on every major, in a database of their own.

    Each step adds one sequence whose share is higher than every earlier one, so
    the highest share per database equals the new sequence's share and each
    computation is checked on its own: a bare sequence (its max_value), a serial
    int4, an identity int8, a bigint sequence OWNED BY an int4 column (the
    column's maximum caps it, deptype 'a'), a descending sequence owned by an
    int2 column (the column's minimum), a bigint sequence owned by a column of a
    domain over int4, identity columns of int4 and int2 whose sequences were
    widened to bigint (deptype 'i' caps them), min_value 1000 with increment 10,
    a CYCLE sequence, a sequence never read from (skipped) and, last, a range of
    no width (min_value above the owning int4 column's maximum: 1). Privilege
    cases: otel_monitor with pg_monitor only gets no utilization row and the
    unreadable count; pg_read_all_data (option a) reads all; SELECT on one
    sequence reads that one; monitoring-role-sequences.sql (option b) reads the
    existing ones and, by default privileges, one created afterwards by the same
    role. A database without sequences reports 0. At every step the sequence
    records (queries-sequences.yaml) must agree: their highest share is the
    slow tier's value when that is above 0.5, and there is none otherwise. Then
    12 more sequences above 0.5: exactly 10 are named and the reading says it is
    truncated. Last, a standby of the server (pg_basebackup, in the same
    container): no record there.
    Returns the list of mismatch lines.
    """
    by_metric = {q["metric"]: q for q in queries}
    util_sql = by_metric["postgresql.sequence.highest_utilization"]["sql"]
    unread_sql = by_metric["postgresql.sequence.unreadable.count"]["sql"]
    names_sql = next(q["sql"] for q in queries if q["file"] == packsql.QUERIES_SEQUENCES.name)
    option_b = ROLE_SEQUENCES_SQL.read_text(encoding="utf-8")
    db = ["-d", "seqtest"]
    serial = 1 + 2 * (INT4_MAX - 1) // 10
    ident = 1 + 3 * (INT8_MAX - 1) // 10
    wide = 1 + 4 * (INT4_MAX - 1) // 10
    desc = -1 - 32767 // 2
    dom = 1 + 55 * (INT4_MAX - 1) // 100
    id4 = 1 + 60 * (INT4_MAX - 1) // 100
    id2 = 1 + 65 * (32767 - 1) // 100
    desc_share = (-1 - desc) / (-1 + 32768)
    cyc_share = 0.75
    # (step, setup SQL as postgres, expected highest share or None for no row, expected unreadable count)
    steps = [
        ("no sequences", "", 0.0, 0),
        (
            "bare, pg_monitor only",
            "CREATE SEQUENCE sq_bare MINVALUE 1 MAXVALUE 1001; SELECT setval('sq_bare', 101)",
            None,
            1,
        ),
        ("bare, pg_read_all_data", "GRANT pg_read_all_data TO otel_monitor", 0.1, 0),
        (
            "serial int4",
            f"CREATE TABLE t_serial (id serial); SELECT setval('t_serial_id_seq', {serial})",
            (serial - 1) / (INT4_MAX - 1),
            0,
        ),
        (
            "identity int8",
            f"CREATE TABLE t_ident (id bigint GENERATED ALWAYS AS IDENTITY);"
            f"SELECT setval(pg_get_serial_sequence('t_ident', 'id'), {ident})",
            (ident - 1) / (INT8_MAX - 1),
            0,
        ),
        (
            "bigint sequence owned by an int4 column",
            "CREATE SEQUENCE sq_wide; CREATE TABLE t_narrow (id int DEFAULT nextval('sq_wide'));"
            f"ALTER SEQUENCE sq_wide OWNED BY t_narrow.id; SELECT setval('sq_wide', {wide})",
            (wide - 1) / (INT4_MAX - 1),
            0,
        ),
        (
            "descending, owned by an int2 column",
            "CREATE SEQUENCE sq_desc INCREMENT -1; CREATE TABLE t_desc (id smallint DEFAULT nextval('sq_desc'));"
            f"ALTER SEQUENCE sq_desc OWNED BY t_desc.id; SELECT setval('sq_desc', {desc})",
            desc_share,
            0,
        ),
        (
            "bigint sequence owned by a domain over int4",
            "CREATE DOMAIN d_int4 AS integer; CREATE SEQUENCE sq_dom;"
            "CREATE TABLE t_dom (id d_int4 DEFAULT nextval('sq_dom'));"
            f"ALTER SEQUENCE sq_dom OWNED BY t_dom.id; SELECT setval('sq_dom', {dom})",
            (dom - 1) / (INT4_MAX - 1),
            0,
        ),
        (
            "identity int4, sequence widened to bigint",
            "CREATE TABLE t_id4 (id int GENERATED BY DEFAULT AS IDENTITY);"
            "ALTER SEQUENCE t_id4_id_seq AS bigint;"
            f"SELECT setval('t_id4_id_seq', {id4})",
            (id4 - 1) / (INT4_MAX - 1),
            0,
        ),
        (
            "identity int2, sequence widened to bigint",
            "CREATE TABLE t_id2 (id smallint GENERATED BY DEFAULT AS IDENTITY);"
            "ALTER SEQUENCE t_id2_id_seq AS bigint;"
            f"SELECT setval('t_id2_id_seq', {id2})",
            (id2 - 1) / (32767 - 1),
            0,
        ),
        (
            "min_value 1000, increment 10",
            "CREATE SEQUENCE sq_step MINVALUE 1000 INCREMENT 10 MAXVALUE 11000; SELECT setval('sq_step', 8000)",
            0.7,
            0,
        ),
        (
            "CYCLE",
            "CREATE SEQUENCE sq_cyc MINVALUE 1 MAXVALUE 1001 CYCLE; SELECT setval('sq_cyc', 751)",
            cyc_share,
            0,
        ),
        ("never read from", "CREATE SEQUENCE sq_new", cyc_share, 0),
        ("pg_read_all_data revoked", "REVOKE pg_read_all_data FROM otel_monitor", None, 11),
        ("SELECT on one sequence", "GRANT SELECT ON SEQUENCE sq_bare TO otel_monitor", 0.1, 10),
        ("monitoring-role-sequences.sql", option_b, cyc_share, 0),
        (
            "created after option b",
            "CREATE SEQUENCE sq_later MINVALUE 1 MAXVALUE 1001; SELECT setval('sq_later', 951)",
            0.95,
            0,
        ),
        (
            "range of no width",
            "CREATE SEQUENCE sq_hi MINVALUE 3000000000; CREATE TABLE t_hi (id int DEFAULT nextval('sq_hi'));"
            "ALTER SEQUENCE sq_hi OWNED BY t_hi.id",
            1.0,
            0,
        ),
    ]

    def one(major):
        out = []
        p = fleet.psql(major, "CREATE DATABASE seqtest", role="postgres")
        if p.returncode != 0:
            return [f"sequences on {major}: CREATE DATABASE: {p.stderr.strip()[-160:]}"]
        for name, setup, want_util, want_unread in steps:
            if setup:
                p = fleet.psql(major, setup, role="postgres", extra=db)
                if p.returncode != 0:
                    out.append(f"sequences on {major}: {name}: setup: {p.stderr.strip()[-160:]}")
                    return out
            p = fleet.psql(major, util_sql, extra=db, tuples=True)
            rows = [ln.split("\t") for ln in p.stdout.split("\n") if ln]
            if p.returncode != 0:
                out.append(f"sequences on {major}: {name}: utilization query: {p.stderr.strip()[-160:]}")
            elif want_util is None:
                if rows:
                    out.append(f"sequences on {major}: {name}: utilization {rows}, want no row")
            elif len(rows) != 1 or rows[0][0] != "seqtest" or abs(float(rows[0][1]) - want_util) > 1e-9:
                out.append(f"sequences on {major}: {name}: utilization {rows}, want seqtest {want_util!r}")
            p = fleet.psql(major, names_sql, extra=db, header=True)
            lines = [ln.split("\t") for ln in p.stdout.split("\n") if ln and not ln.startswith("(")]
            named = [dict(zip(lines[0], ln, strict=False)) for ln in lines[1:]] if lines else []
            shares = [float(r["postgresql.sequence.utilization"]) for r in named]
            want_top = want_util if want_util is not None and want_util > 0.5 else None
            if p.returncode != 0:
                out.append(f"sequences on {major}: {name}: names query: {p.stderr.strip()[-160:]}")
            elif (want_top is None) != (not shares) or (shares and abs(shares[0] - want_top) > 1e-9):
                out.append(f"sequences on {major}: {name}: names {shares}, the highest must be {want_top!r}")
            elif shares != sorted(shares, reverse=True) or len(shares) > 10 or any(x <= 0.5 for x in shares):
                out.append(f"sequences on {major}: {name}: names not bounded or not ordered: {shares}")
            p = fleet.psql(major, unread_sql, extra=db, tuples=True)
            got = p.stdout.strip()
            if p.returncode != 0 or got != f"seqtest\t{want_unread}":
                out.append(
                    f"sequences on {major}: {name}: unreadable {got!r}, want {want_unread} {p.stderr.strip()[-120:]}"
                )
        many = "".join(
            f"CREATE SEQUENCE sq_many{i} MINVALUE 1 MAXVALUE 1001; SELECT setval('sq_many{i}', {600 + i});"
            for i in range(12)
        )
        p = fleet.psql(major, many + "GRANT pg_read_all_data TO otel_monitor", role="postgres", extra=db)
        if p.returncode != 0:
            out.append(f"sequences on {major}: many: setup: {p.stderr.strip()[-160:]}")
        p = fleet.psql(major, names_sql, extra=db, header=True)
        lines = [ln.split("\t") for ln in p.stdout.split("\n") if ln and not ln.startswith("(")]
        flags = [dict(zip(lines[0], ln, strict=False))["postgresql.sequence.truncated"] for ln in lines[1:]]
        if p.returncode != 0 or flags != ["true"] * 10:
            out.append(f"sequences on {major}: many: want 10 truncated records, got {flags} {p.stderr.strip()[-120:]}")
        standby = (
            "pg_basebackup -U postgres -D /tmp/standby -R -X stream "
            "&& pg_ctl -D /tmp/standby -w -l /tmp/standby.log -o '-p 5433' start"
        )
        p = packsql.run(["docker", "exec", "-u", "postgres", fleet.name(major), "sh", "-c", standby], check=False)
        if p.returncode != 0:
            out.append(f"sequences on {major}: standby: {p.stderr.strip()[-200:]}")
        else:
            on_standby = [*db, "-p", "5433"]
            p = fleet.psql(major, "SELECT pg_is_in_recovery()", extra=on_standby, tuples=True)
            if p.stdout.strip() != "t":
                out.append(f"sequences on {major}: standby: not in recovery: {p.stdout!r} {p.stderr.strip()[-120:]}")
            p = fleet.psql(major, names_sql, extra=on_standby, tuples=True)
            if p.returncode != 0 or p.stdout.strip():
                out.append(f"sequences on {major}: standby: names {p.stdout!r} {p.stderr.strip()[-120:]}, want none")
            packsql.run(
                ["docker", "exec", "-u", "postgres", fleet.name(major), "pg_ctl", "-D", "/tmp/standby", "stop"],
                check=False,
            )
        # the role is server-wide and later checks expect it without this grant
        p = fleet.psql(major, "REVOKE pg_read_all_data FROM otel_monitor", role="postgres")
        if p.returncode != 0:
            out.append(f"sequences on {major}: REVOKE: {p.stderr.strip()[-160:]}")
        # the grants and default privileges of seqtest name otel_monitor: drop them with the database, or
        # check_role_scripts cannot drop the role
        p = fleet.psql(major, "DROP DATABASE seqtest", role="postgres")
        if p.returncode != 0:
            out.append(f"sequences on {major}: DROP DATABASE: {p.stderr.strip()[-160:]}")
        return out

    errors = []
    with ThreadPoolExecutor(len(majors)) as ex:
        for res in ex.map(one, majors):
            errors += res
    print(
        f"sequences: {len(majors)} majors, {len(steps)} steps: column ceilings, descending, privilege options a and b"
    )
    return errors


def check_sequences_non_owner(fleet, majors):
    """monitoring-role-sequences.sql (option b) run by a non-superuser that owns one sequence, on every major.

    In a database of its own, postgres owns sq_pg and the role seq_owner (no
    superuser, CREATE on schema public) owns sq_own, both in schema public. The
    script, run as seq_owner with ON_ERROR_STOP, must succeed (a GRANT on
    sq_pg would fail with an ERROR), grant otel_monitor SELECT on sq_own and
    not on sq_pg, and cover sq_after, which seq_owner creates afterwards
    (default privileges). Returns the list of mismatch lines.
    """
    option_b = ROLE_SEQUENCES_SQL.read_text(encoding="utf-8")
    db = ["-d", "seqown"]
    check = (
        "SELECT string_agg(s || '=' || has_sequence_privilege('otel_monitor', s, 'SELECT'), ',' ORDER BY s)"
        " FROM unnest(ARRAY['sq_after', 'sq_own', 'sq_pg']) s"
    )

    def one(major):
        out = []
        p = fleet.psql(
            major,
            "CREATE DATABASE seqown; CREATE ROLE seq_owner; GRANT ALL ON DATABASE seqown TO seq_owner",
            role="postgres",
        )
        if p.returncode != 0:
            return [f"option b as non-owner on {major}: setup: {p.stderr.strip()[-160:]}"]
        p = fleet.psql(
            major,
            "GRANT CREATE ON SCHEMA public TO seq_owner; CREATE SEQUENCE sq_pg;"
            "SET ROLE seq_owner; CREATE SEQUENCE sq_own; RESET ROLE",
            role="postgres",
            extra=db,
        )
        if p.returncode != 0:
            return [f"option b as non-owner on {major}: setup: {p.stderr.strip()[-160:]}"]
        p = fleet.psql(
            major, "SET ROLE seq_owner;\n" + option_b + "\nCREATE SEQUENCE sq_after;\n", role="postgres", extra=db
        )
        if p.returncode != 0:
            out.append(f"option b as non-owner on {major}: script failed: {p.stderr.strip()[-200:]}")
        else:
            p = fleet.psql(major, check, role="postgres", extra=db, tuples=True)
            got = p.stdout.strip()
            if got != "sq_after=true,sq_own=true,sq_pg=false":
                out.append(f"option b as non-owner on {major}: {got!r}, want sq_after and sq_own granted, sq_pg not")
        # the default privileges and grants name otel_monitor and seq_owner: drop them with the database
        p = fleet.psql(major, "DROP DATABASE seqown; DROP ROLE seq_owner", role="postgres")
        if p.returncode != 0:
            out.append(f"option b as non-owner on {major}: cleanup: {p.stderr.strip()[-160:]}")
        return out

    errors = []
    with ThreadPoolExecutor(len(majors)) as ex:
        for res in ex.map(one, majors):
            errors += res
    print(f"option b as a non-superuser owner: {len(majors)} majors")
    return errors


ROLE_LIMITED_SQL = packsql.REPO / "packs/postgresql/monitoring-role-limited.sql"
# the unguarded grant monitoring-role.sql had before the managed-service guide
# (G1d): a regression check must fail with it
OLD_RESERVED_GRANT = (
    "SELECT 'GRANT pg_use_reserved_connections TO otel_monitor'\n"
    "WHERE EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pg_use_reserved_connections') \\gexec\n"
)
ROLE_CHECK_ROLES = ["pg_monitor", "pg_read_all_stats", "pg_use_reserved_connections", "pg_read_all_data"]


def check_role_scripts(fleet, majors):
    """The role scripts as a non-superuser administrator (G1d), on majors 16 and later.

    A managed service's administrator has CREATEROLE and the ADMIN option on some
    predefined roles only (Supabase: pg_monitor, not pg_use_reserved_connections;
    Aiven: pg_read_all_stats only, measured 2026-11-28). In one transaction that is
    rolled back, as postgres: create such an administrator, drop the fleet's
    otel_monitor, SET ROLE to the administrator, run the script, RESET ROLE and read
    which predefined roles otel_monitor holds. Cases: monitoring-role.sql succeeds
    and grants pg_monitor without pg_use_reserved_connections; the same file with the
    old unguarded grant fails (so this check catches the regression);
    monitoring-role-limited.sql grants what each administrator may grant.
    pg_read_all_data (option a of the sequence query) is opt-in: never granted
    without `read_all_data` set on, granted with it, and the GRANT fails, not
    skipped, when the administrator may not grant it (Aiven's avnadmin).
    Returns the list of mismatch lines.
    """
    role_sql = packsql.ROLE_SQL.read_text(encoding="utf-8")
    guarded = re.search(r"SELECT 'GRANT pg_use_reserved_connections TO otel_monitor'\n.*?\\gexec\n", role_sql, re.S)
    if not guarded:
        return ["role scripts: the pg_use_reserved_connections grant was not found in monitoring-role.sql"]
    old_sql = role_sql.replace(guarded.group(0), OLD_RESERVED_GRANT)
    limited_sql = ROLE_LIMITED_SQL.read_text(encoding="utf-8")
    opt_in = "\\set read_all_data on\n" + role_sql
    opt_off = "\\set read_all_data off\n" + role_sql
    # name, script, roles the administrator holds WITH ADMIN OPTION, expect success, roles otel_monitor must
    # hold (pg_has_role USAGE counts inherited roles: pg_monitor brings pg_read_all_stats); a failing case
    # names the role its error must mention instead
    cases = [
        (
            "monitoring-role.sql, admin on pg_monitor",
            role_sql,
            ["pg_monitor"],
            True,
            {"pg_monitor", "pg_read_all_stats"},
        ),
        ("old unguarded grant, admin on pg_monitor", old_sql, ["pg_monitor"], False, "pg_use_reserved_connections"),
        (
            "monitoring-role.sql, read_all_data off, admin on pg_monitor and pg_read_all_data",
            opt_off,
            ["pg_monitor", "pg_read_all_data"],
            True,
            {"pg_monitor", "pg_read_all_stats"},
        ),
        (
            "monitoring-role.sql, read_all_data on, admin on pg_monitor and pg_read_all_data",
            opt_in,
            ["pg_monitor", "pg_read_all_data"],
            True,
            {"pg_monitor", "pg_read_all_stats", "pg_read_all_data"},
        ),
        (
            "monitoring-role.sql, read_all_data on, admin on pg_monitor only",
            opt_in,
            ["pg_monitor"],
            False,
            "pg_read_all_data",
        ),
        (
            "monitoring-role-limited.sql, admin on pg_monitor",
            limited_sql,
            ["pg_monitor"],
            True,
            {"pg_monitor", "pg_read_all_stats"},
        ),
        (
            "monitoring-role-limited.sql, admin on pg_read_all_stats",
            limited_sql,
            ["pg_read_all_stats"],
            True,
            {"pg_read_all_stats"},
        ),
    ]
    held_sql = (
        "SELECT 'RESULT', coalesce(string_agg(r, ',' ORDER BY r), '') FROM unnest(ARRAY["
        + ", ".join(f"'{r}'" for r in ROLE_CHECK_ROLES)
        + "]) r WHERE pg_has_role('otel_monitor', r, 'USAGE');\n"
    )

    def one(major):
        out = []
        for name, script, admin_of, want_ok, want_held in cases:
            sql = (
                "BEGIN;\nCREATE ROLE rt_admin CREATEROLE;\n"
                + "".join(f"GRANT {r} TO rt_admin WITH ADMIN OPTION;\n" for r in admin_of)
                + "DROP ROLE otel_monitor;\nSET ROLE rt_admin;\n"
                + script
                + "\nRESET ROLE;\n"
                + held_sql
                + "ROLLBACK;\n"
            )
            p = fleet.psql(
                major, sql, role="postgres", extra=["-c", r"\getenv mon_pw OTEL_MONITOR_PASSWORD"], tuples=True
            )
            if not want_ok:
                if p.returncode == 0 or want_held not in p.stderr:
                    out.append(
                        f"role scripts on {major}: {name}: want the GRANT of {want_held} to fail, got exit {p.returncode}"
                    )
                continue
            if p.returncode != 0:
                out.append(f"role scripts on {major}: {name}: {p.stderr.strip()[-200:]}")
                continue
            res = [ln.split("\t", 1)[1] for ln in p.stdout.split("\n") if ln.startswith("RESULT\t")]
            held = set(filter(None, res[0].split(","))) if res else None
            if held != want_held:
                out.append(f"role scripts on {major}: {name}: otel_monitor holds {held}, want {want_held}")
        return out

    errors = []
    big = [m for m in majors if m >= 16]
    with ThreadPoolExecutor(max(len(big), 1)) as ex:
        for res in ex.map(one, big):
            errors += res
    print(f"role scripts as a non-superuser administrator: {len(big)} majors, {len(cases)} cases")
    return errors


def check_io_timing(fleet, queries, majors):
    """The pg_stat_io query (from 16): a 'time' row only while the timing of its object is on.

    With track_io_timing off (the default) there is no time row, while operations are counted; with it on, time rows
    appear; turned off again the accumulated time stays in the view and must not be reported. Returns mismatch lines.
    """
    [q] = [q for q in queries if "pg_stat_io" in q["sql"]]
    errors = []

    def times(major):
        p = fleet.psql(major, q["sql"], header=True)
        if p.returncode != 0:
            errors.append(f"pg_stat_io query on {major}: {p.stderr.strip()[-200:]}")
            return []
        rows = [ln.split("\t") for ln in p.stdout.split("\n")[1:] if ln]
        if not any(r[0] == "operations" and int(r[4]) > 0 for r in rows):
            errors.append(f"pg_stat_io query on {major}: no operations counted")
        return [r for r in rows if r[0] == "time"]

    def setting(major, value, name="track_io_timing"):
        for stmt in (f"ALTER SYSTEM SET {name} = {value}", "SELECT pg_reload_conf()"):
            p = fleet.psql(major, stmt, role="postgres")
            if p.returncode != 0:
                errors.append(f"{name} {value} on {major}: {p.stderr.strip()[-200:]}")
        time.sleep(1)

    for major in [m for m in majors if m >= q["pg_min"]]:
        if times(major):
            errors.append(f"track_io_timing off on {major}: time rows reported")
        setting(major, "on")
        # a session's statistics are published when it ends; extends of a new table are timed
        fleet.psql(major, "CREATE TABLE io_probe AS SELECT g FROM generate_series(1, 100000) g", role="postgres")
        got = times(major)
        if not got or any(float(r[5]) <= 0 for r in got):
            errors.append(f"track_io_timing on, {major}: time rows {got}")
        setting(major, "off")
        if times(major):
            errors.append(f"track_io_timing off again on {major}: time rows reported")
        if major >= 18:  # the object wal has a setting of its own
            setting(major, "on", "track_wal_io_timing")
            fleet.psql(major, "INSERT INTO io_probe SELECT g FROM generate_series(1, 100000) g", role="postgres")
            got = times(major)
            if {r[2] for r in got} != {"wal"}:
                errors.append(f"only track_wal_io_timing on, {major}: time rows {got}, expected object wal alone")
            setting(major, "off", "track_wal_io_timing")
        fleet.psql(major, "DROP TABLE io_probe", role="postgres")
    return errors


def check_generated_files(fleet, majors):
    """Every query of a generated queries-pg<M>.yaml (scripts/gen-pg-queries.py) succeeds on major M, with its columns.

    The matrix above shows each query of queries.yaml failing below its pg-min; this is the other half: the file an
    install on M uses must have no query that fails there. Returns the list of mismatch lines.
    """
    errors = []
    found = 0
    for major in majors:
        path = packsql.QUERIES.parent / f"queries-pg{major}.yaml"
        if not path.exists():
            continue
        found += 1
        for q in packsql.read_queries_file(path):
            p = fleet.psql(major, q["sql"], header=True)
            if p.returncode != 0:
                lines = p.stderr.strip().splitlines()
                errors.append(
                    f"{path.name} query {q['n']} ({q['metric']}) on {major}: {lines[0][:120] if lines else p.returncode}"
                )
                continue
            got = set(p.stdout.split("\n", 1)[0].split("\t"))
            missing = [c for c in q["columns"] if c not in got]
            if missing:
                errors.append(
                    f"{path.name} query {q['n']} ({q['metric']}) on {major}: missing columns {','.join(missing)}"
                )
    print(f"generated query files run: {found}")
    return errors


def main():
    queries = packsql.read_queries()
    images = packsql.read_images()
    majors = sorted(images)
    if not queries or not majors:
        print("no queries or no images found", file=sys.stderr)
        return 1
    bad = [q for q in queries if q["pg_min"] is None]
    for q in bad:
        print(f"query {q['n']} ({q['metric']}) has no '# pg-min: <N>' comment", file=sys.stderr)

    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    t0 = time.monotonic()
    results = {}  # (n, major) -> "ok" | "err:<sqlstate>" | "fail:<text>"
    with packsql.Fleet(majors, images) as fleet, packsql.Fleet(majors, images, preload=False) as fleet_np:
        fleet.start()
        fleet_np.start()
        t1 = time.monotonic()

        def work(job):
            q, major = job
            # queries-wal.yaml needs the extension in its database, the guard cases need it missing in postgres
            extra = ["-d", "walmatrix"] if q["file"] == packsql.QUERIES_WAL.name else []
            p = fleet.psql(major, q["sql"], header=True, extra=extra)
            if p.returncode == 0:
                got = set(p.stdout.split("\n", 1)[0].split("\t"))
                missing = [c for c in q["columns"] if c not in got]
                return job, ("cols:" + ",".join(missing)) if missing else "ok"
            m = re.search(r"ERROR:\s+(\w{5}):", p.stderr)
            if m and p.returncode == 3:
                return job, f"err:{m.group(1)}"
            lines = p.stderr.strip().splitlines()
            return job, "fail:" + (lines[0][:120] if lines else f"exit {p.returncode}")

        for m in majors:
            for db, sql in (
                ("postgres", "CREATE DATABASE walmatrix"),
                ("walmatrix", "CREATE EXTENSION pg_stat_statements"),
            ):
                p = fleet.psql(m, sql, role="postgres", extra=["-d", db])
                if p.returncode != 0:
                    raise RuntimeError(f"walmatrix on {m}: {p.stderr.strip()[-200:]}")
        jobs = [(q, m) for q in queries for m in majors]
        with ThreadPoolExecutor(8) as ex:
            for (q, major), res in ex.map(work, jobs):
                results[(q["n"], major)] = res
        for m in majors:
            fleet.psql(m, "DROP DATABASE walmatrix", role="postgres")
        ext_errors = (
            check_extension_paths(fleet, fleet_np, queries, majors)
            + check_slow_values(fleet, queries, majors)
            + check_slot_safe_wal(fleet, queries, majors)
            + check_sequences(fleet, queries, majors)
            + check_locks_indexes(fleet, queries, majors)
            + check_lock_sessions(fleet, queries, majors)
            + check_activity(fleet, queries, majors)
            + check_wal_writers(fleet, queries, majors)
            + check_sequences_non_owner(fleet, majors)
            + check_role_scripts(fleet, majors)
            + check_generated_files(fleet, majors)
            + check_io_timing(fleet, queries, majors)
        )

    mismatches = 0
    print("query  metric" + " " * 44 + "pg-min  " + "  ".join(f"{m:>5}" for m in majors))
    for q in queries:
        cells = []
        for m in majors:
            res = results[(q["n"], m)]
            want_ok = q["pg_min"] is not None and m >= q["pg_min"]
            if res == "ok":
                good = want_ok
                cell = "ok"
            elif res.startswith("err:") and res[4:] in MISSING_STATES:
                good = q["pg_min"] is not None and not want_ok
                cell = "sqlerr"
            elif res.startswith("cols:"):
                good = False
                cell = "COLS"
            else:
                good = False
                cell = "FAIL"
            if not good:
                mismatches += 1
                cell += "!"
                print(f"mismatch: query {q['n']} on {m}: {res}", file=sys.stderr)
            cells.append(f"{cell:>5}")
        print(
            f"{q['n']:>5}  {q['metric']:<50}{q['pg_min'] if q['pg_min'] is not None else '-':>6}  " + "  ".join(cells)
        )
    print(f"setup {t1 - t0:.0f}s, queries {time.monotonic() - t1:.0f}s, majors {majors}")
    for line in ext_errors:
        print(f"mismatch: {line}", file=sys.stderr)
    mismatches += len(ext_errors)
    if mismatches or bad:
        print(f"FAILED: {mismatches} mismatches, {len(bad)} queries without pg-min", file=sys.stderr)
        return 1
    print("pack SQL matches pg-min on every supported major")
    return 0


if __name__ == "__main__":
    sys.exit(main())
