-- The monitoring role of the PostgreSQL labs: the account the Collector's
-- postgresql receiver and the sql_query list (queries.yaml) log in with.
-- Run with psql by slice1 (primary and subscriber), stage3 and pgha, after the
-- caller has set the psql variable mon_pw (\getenv mon_pw OTEL_MONITOR_PASSWORD,
-- or \set on stdin): the password never appears in argv or in a file. The
-- caller also silences logging and pg_stat_statements for the session, because
-- these statements carry the password. lab/k8s declares the same role as a
-- CloudNativePG managed role (lab/k8s/cnpg/cluster.yaml). Safe to run again:
-- an existing role keeps its grants and gets the password reset.

-- no password in CREATE: the ALTER below sets it, whether the role is new or not
SELECT 'CREATE ROLE otel_monitor LOGIN'
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'otel_monitor') \gexec
SELECT format('ALTER ROLE otel_monitor WITH LOGIN PASSWORD %L', :'mon_pw') \gexec

-- read-only access to the statistics views and functions the queries use
GRANT pg_monitor TO otel_monitor;
-- the reserved connection slots: monitoring keeps working when the application
-- has used up max_connections (the connections-exhausted scenario)
-- (the role exists from PostgreSQL 16; on 15 there is nothing to grant, found by
-- scripts/test-pack-sql.py). Granted only when the caller may grant it: a
-- superuser always may; the administrator of a managed service may not
-- (Supabase's postgres has no ADMIN option on it, measured 2026-11-28 by
-- deploy/test/managed-test.sh), and the GRANT would fail there. The CASE keeps
-- pg_has_role() from running when the role does not exist (it raises then).
SELECT 'GRANT pg_use_reserved_connections TO otel_monitor'
WHERE CASE WHEN EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pg_use_reserved_connections')
  THEN pg_has_role(current_user, 'pg_use_reserved_connections', 'MEMBER WITH ADMIN OPTION') ELSE false END \gexec
-- bounds every monitoring query to 5 s
ALTER ROLE otel_monitor SET statement_timeout = '5s';

-- Sequence values (postgresql.sequence.highest_utilization, queries-slow.yaml)
-- need SELECT or USAGE on each sequence; pg_monitor gives neither (PostgreSQL
-- 15 to 19 docs, view-pg-sequences: last_value reads as NULL without them).
-- Without a grant the sequence query returns no rows and
-- postgresql.sequence.unreadable.count counts what is not seen. Two options,
-- the operator chooses (docs/guides/monitor/index.md):
-- (a) pg_read_all_data: read access to every table, view and sequence of every
--     database, data included (docs, predefined-roles). Opt-in only: run this
--     script with `-v read_all_data=on`. The GRANT is not guarded: it fails
--     where the caller may not grant the role (Aiven's avnadmin, measured
--     2026-11-28), so an asked-for grant is never skipped silently. The labs
--     use this option.
-- (b) SELECT on the sequences only: packs/postgresql/monitoring-role-sequences.sql,
--     run in every database the slow tier reads and again as every role that
--     owns or creates sequences there (default privileges are per creator).
\if :{?read_all_data}
\else
\set read_all_data off
\endif
\if :read_all_data
GRANT pg_read_all_data TO otel_monitor;
\endif
