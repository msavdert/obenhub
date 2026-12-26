#!/usr/bin/env bash
# Runs once, on the first node, after initdb (Patroni bootstrap.post_bootstrap;
# $1 is a connection URL for the superuser). The roles replicate to the others.
# Same statements as lab/stage3/postgres/post-bootstrap.sh; the passwords come
# from /etc/patroni_env.conf through the patroni.service EnvironmentFile.
set -euo pipefail

# fail closed: psql's \getenv leaves a variable unset when the environment
# variable is missing, so check here first
: "${OTEL_MONITOR_PASSWORD:?OTEL_MONITOR_PASSWORD not set}"
: "${APP_PASSWORD:?APP_PASSWORD not set}"

# \getenv (psql 15+) reads the passwords from the environment, so they never
# appear on a command line (ps)
/usr/lib/postgresql/18/bin/psql -X -v ON_ERROR_STOP=1 "$1" <<'SQL'
\getenv mon_pw OTEL_MONITOR_PASSWORD
\getenv app_pw APP_PASSWORD
-- statements carrying a password must not reach the log or pg_stat_statements
SET pg_stat_statements.track = 'none';
SET log_min_duration_statement = -1;
SET log_statement = 'none';
SET log_min_error_statement = panic;
-- option (a) of the role script: pg_read_all_data, for the sequence query
\set read_all_data on
\ir /etc/patroni/monitoring-role.sql
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
CREATE ROLE app WITH LOGIN PASSWORD :'app_pw';
CREATE DATABASE app OWNER app;
SQL
