#!/usr/bin/env bash
# Scenario auth-failures: a throwaway client container on the lab's mon network tries to log in to pg-primary over TCP once a second as obenhub_auth_probe, a role that does not exist, with a random password made for this run (no real credential is used or read). pg_hba.conf of slice1 sends any role from that network to scram-sha-256, and PostgreSQL answers an unknown role there the same as a wrong password: FATAL with SQLSTATE 28P01 in the jsonlog. Expect PostgresAuthenticationFailures for pg-primary (packs/postgresql/log-rules.yml: more than 10 such lines in 5 minutes; vmalert-logs evaluates it every minute against VictoriaLogs). after_detect counts the 28P01 lines of the probe role in VictoriaLogs.
# Revert: remove the client container (it also stops by itself after PROBE_LIFETIME seconds); the alert resolves once 5 minutes hold 10 failures or fewer (about 5 minutes after the last attempt).
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresAuthenticationFailures:pg-primary")
PROBE_C=obenhub-slice1-auth-probe
PROBE_ROLE=obenhub_auth_probe
MON_NET=${PROJECT}_mon
# the loop ends on its own (coreutils timeout in the Debian-based image, --rm
# removes the container) so a harness killed before revert does not leave it
# running: the detection timeout, the hold and 5 minutes of margin
PROBE_LIFETIME=$((DETECT_TIMEOUT + HOLD_AFTER_DETECT + 300))

probe_failures() { vl "_time:>$T_INJECT service.name:=postgresql service.instance.id:=pg-primary state_code:=28P01 user:=$PROBE_ROLE | stats count() n" | jq -r '.n // 0'; }
probe_gone() { ! docker inspect "$PROBE_C" >/dev/null 2>&1; }
inject() {
  [ "$(psql_p -c "SELECT count(*) FROM pg_roles WHERE rolname = '$PROBE_ROLE'")" = 0 ] \
    || { FAILS+=("role $PROBE_ROLE exists on pg-primary: the probe must use a role that cannot log in"); return 1; }
  docker rm -f "$PROBE_C" >/dev/null 2>&1
  # the password is random and belongs to no role; passed by name, not in argv
  PGPASSWORD=$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n') docker run -d --rm --name "$PROBE_C" --network "$MON_NET" -e PGPASSWORD \
    --entrypoint timeout "$PG_IMAGE" "$PROBE_LIFETIME" sh -c "while :; do psql -h pg-primary -U $PROBE_ROLE -d postgres -X -At -c 'SELECT 1' >/dev/null 2>&1; sleep 1; done" >/dev/null \
    || { FAILS+=("cannot start the client container $PROBE_C"); return 1; }
  log "client $PROBE_C tries to log in as $PROBE_ROLE once a second, for at most ${PROBE_LIFETIME}s"
}
after_detect() {
  local n
  n=$(probe_failures) || n=""
  log "28P01 lines of $PROBE_ROLE in VictoriaLogs since the injection: ${n:-unreadable}"
  [ -n "$n" ] && [ "$n" -gt 10 ] 2>/dev/null || { FAILS+=("VictoriaLogs holds ${n:-no} 28P01 lines of $PROBE_ROLE, more than 10 expected"); return 1; }
  EXTRA_JSON=$(jq -n -c --argjson n "$n" '{probe_failures_at_detect: $n}')
}
revert() {
  docker rm -f "$PROBE_C" >/dev/null 2>&1
  wait_until 30 "client container gone" probe_gone
}
run_scenario auth-failures
