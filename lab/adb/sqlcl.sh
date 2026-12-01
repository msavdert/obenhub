#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# lab/adb/sqlcl.sh USER: SQL on stdin, run in SQLcl as USER over wallet-less
# one-way TLS (ADMIN, OBENHUB_MON or OBENHUB_ACC). Used by run.sh and the
# scenarios of lab/adb; not a general tool.
# The password reaches SQLcl on stdin only (a connect line this script writes),
# never argv or a file; it is read from the environment of the caller
# (ADB_LAB_ADMIN_PW, ADB_LAB_MON_PW, ADB_LAB_ACC_PW) with ADB_LAB_HOST,
# ADB_LAB_PORT and ADB_LAB_SERVICE. The output is filtered of the password and
# of the service name (it carries a tenancy-specific prefix that must not reach
# a log or a results row; the needles go to the filter through its environment, never argv,
# see redact.awk), of ANSI codes and of the connect marker.
# Exit status: 0 when the login worked and no statement failed (the script runs
# `whenever sqlerror exit failure` after the login; a statement that may fail
# says `whenever sqlerror continue` itself), 3 when the login failed, else SQLcl's.
# SQLcl needs JAVA_TOOL_OPTIONS and TERM below when it has no terminal; every
# start costs a few seconds of JVM start and one of the database's sessions
# (the sessions parameter is 30 on both Always Free databases, README).
set -uo pipefail
user=${1:?usage: sqlcl.sh USER < sql}
case "$user" in
  ADMIN) pw=${ADB_LAB_ADMIN_PW:?} ;;
  OBENHUB_MON) pw=${ADB_LAB_MON_PW:?} ;;
  OBENHUB_ACC) pw=${ADB_LAB_ACC_PW:?} ;;
  *) echo "sqlcl.sh: unknown user $user" >&2; exit 2 ;;
esac
host=${ADB_LAB_HOST:?} port=${ADB_LAB_PORT:?} svc=${ADB_LAB_SERVICE:?}
pfx=${svc%%_*}
marker=obenhub-lab-connected
d="(description=(retry_count=3)(retry_delay=3)(address=(protocol=tcps)(port=$port)(host=$host))(connect_data=(service_name=$svc))(security=(ssl_server_dn_match=yes)))"
out=$(mktemp) || exit 1
trap 'rm -f "${out:?}"' EXIT
{
  printf 'set echo off feedback off heading off pagesize 0 linesize 400 trimspool on verify off\n'
  printf 'whenever sqlerror continue\n'
  printf 'connect %s/"%s"@%s\n' "$user" "$pw" "$d"
  printf "select '%s' from dual;\n" "$marker"
  printf 'whenever sqlerror exit failure\n'
  cat
  printf '\nexit\n'
} | JAVA_TOOL_OPTIONS="-Dorg.jline.terminal.dumb=true" TERM=dumb timeout "${ADB_LAB_SQL_TIMEOUT-300}" sql -S /nolog 2>&1 \
  | sed -e 's/\x1b\[[0-9;]*[A-Za-z]//g' -e 's/[[:space:]]*$//' \
  | N1="$pw" N2="$svc" N3="$pfx" N4="${pfx^^}" N5="${pfx,,}" awk -f "$(dirname "${BASH_SOURCE[0]}")/redact.awk" >"$out"
rc=${PIPESTATUS[1]}
if ! grep -q -x "$marker" "$out"; then
  grep -v '^$' "$out" | head -n 5 >&2
  exit 3
fi
grep -v -x "$marker" "$out"
exit "$rc"
