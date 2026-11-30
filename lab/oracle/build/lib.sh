#!/usr/bin/env bash
# shellcheck shell=bash disable=SC2029,SC2154,SC2034
# Helpers of build.sh; sourced, never run. The caller has set $bdir (this
# directory), sourced lab/pgha/lab-config.sh, pair.sh and config.sh, and set
# -euo pipefail. $PLAN is 1 for --plan.
#
# Read-only and mutating remote calls are separate functions, and that is what
# makes --plan provable: every check goes through rqs/rqc (read-only), every
# change through rxs/rxc/rxpush, which stop the program when $PLAN is 1. A
# check that only reads is the only thing that runs in a plan.
#   rqs HOST USER [ARG...] < script   run a script on HOST as opc|root|oracle
#   rqc HOST USER 'command'           run one command line (stdin is /dev/null)
#   rxs / rxc                         the same for changes (rxc keeps stdin)
# A step is a check function (0 done, 1 to do, 2 refuse; WHY says why) and an
# apply function; step() runs the check, applies in a build, reports in a plan
# and checks again after an apply.

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=30 -o ServerAliveCountMax=40)
PLAN=${PLAN:-0}
TODO=0
BLOCKED=0
WHY=""
DBPW=""

say() { printf '[%s] %s\n' "$1" "$2"; }
die() { echo "build: $*" >&2; exit 1; }

# --- remote calls --------------------------------------------------------------
_pre() { # USER -> command prefix
  case $1 in
    root) echo "cd / && sudo bash -s --" ;;
    oracle) echo "cd / && sudo -u oracle bash -s --" ;;
    opc) echo "bash -s --" ;;
    *) die "internal: unknown user $1" ;;
  esac
}
_prec() { # USER -> command prefix for one command string
  case $1 in
    root) echo "cd / && sudo bash -c" ;;
    oracle) echo "cd / && sudo -u oracle bash -c" ;;
    opc) echo "bash -c" ;;
    *) die "internal: unknown user $1" ;;
  esac
}
_ssh_s() { # HOST USER [ARG...]: the script comes on stdin
  local host=$1 user=$2 a q=""
  shift 2
  for a in "$@"; do q+=" $(printf '%q' "$a")"; done
  ssh "${SSH_OPTS[@]}" "$host" "$(_pre "$user")$q"
}
_ssh_c() { # HOST USER COMMAND: stdin passes through
  ssh "${SSH_OPTS[@]}" "$1" "$(_prec "$2") $(printf '%q' "$3")"
}
_nomut() { [ "$PLAN" != 1 ] || die "internal error: a changing call ($*) in plan mode"; }
rqs() { _ssh_s "$@"; }
rqc() { _ssh_c "$@" </dev/null; }
rxs() { _nomut "rxs $1"; _ssh_s "$@"; }
rxc() { _nomut "rxc $1"; _ssh_c "$@"; }

# push HOST OWNER:GROUP MODE DEST < content: install a file as root, atomically
rxpush() {
  _nomut "push $4"
  local dest=$4
  ssh "${SSH_OPTS[@]}" "$1" "cd / && sudo bash -c $(printf '%q' "umask 077; cat > '$dest.new' && chown $2 '$dest.new' && chmod $3 '$dest.new' && mv '$dest.new' '$dest'")"
}

# --- facts about the three hosts -------------------------------------------------
fqdn_of() { echo "$1.$DOMAIN"; }
ip_of() {
  case $1 in
    "$PRIMARY_HOST") echo "$PRIMARY_IP" ;;
    "$STANDBY_HOST") echo "$STANDBY_IP" ;;
    "$OBSERVER_HOST") echo "$OBSERVER_IP" ;;
  esac
}
# the home the listener of a host runs from (none on the observer)
lsnr_home() { case $1 in "$PRIMARY_HOST") echo "$HOME26" ;; "$STANDBY_HOST") echo "$HOME19" ;; esac; }
all_hosts() { echo "$PRIMARY_HOST $STANDBY_HOST $OBSERVER_HOST"; }

# render FILE: a file of files/ with its @PLACEHOLDERS@ filled in and its lint
# directives and "# build:" notes left out (so the result is the text the VMs
# run); the listener home is the one of $RENDER_HOST
render() {
  sed -e '/^# shellcheck /d' -e '/^# build: /d' \
    -e "s#@HOME19@#$HOME19#g" -e "s#@HOME26@#$HOME26#g" \
    -e "s#@LSNR_HOME@#$(lsnr_home "${RENDER_HOST:-$PRIMARY_HOST}")#g" \
    -e "s#@PRIMARY_FQDN@#$(fqdn_of "$PRIMARY_HOST")#g" -e "s#@STANDBY_FQDN@#$(fqdn_of "$STANDBY_HOST")#g" \
    -e "s#@PORT@#$LISTENER_PORT#g" \
    -e "s#@PRIMARY_SID@#$PRIMARY_SID#g" -e "s#@STANDBY_SID@#$STANDBY_SID#g" \
    -e "s#@PRIMARY2_SID@#$PRIMARY2_SID#g" -e "s#@STANDBY2_SID@#$STANDBY2_SID#g" \
    -e "s#@ALIASES@#$PRIMARY_SID $STANDBY_SID $PRIMARY2_SID $STANDBY2_SID#g" \
    "$bdir/files/$1"
}

# file_state HOST FILE DEST OWNER:GROUP MODE: 0 when DEST has the rendered content
# of FILE and that owner and mode (sets WHY otherwise)
file_state() {
  local host=$1 src=$2 dest=$3 own=$4 mode=$5 want have meta
  want=$(render "$src" | sha256sum | cut -d' ' -f1)
  # "; true" inside: a missing file is not an error here, an ssh or sudo failure is
  have=$(rqc "$host" root "sha256sum '$dest' 2>/dev/null | cut -d' ' -f1; true") || { WHY="cannot read $dest on $host (ssh or sudo failed)"; return 2; }
  meta=$(rqc "$host" root "stat -c %U:%G:%a '$dest' 2>/dev/null; true") || { WHY="cannot stat $dest on $host (ssh or sudo failed)"; return 2; }
  if [ -z "$have" ]; then WHY="$dest is missing"; return 1; fi
  if [ "$have" != "$want" ]; then WHY="$dest differs from files/$src"; return 1; fi
  if [ "$meta" != "$own:$mode" ]; then WHY="$dest is $meta, want $own:$mode"; return 1; fi
  return 0
}
file_push() { render "$2" | rxpush "$1" "$4" "$5" "$3"; }

# --- the step harness ------------------------------------------------------------
step() { # HOST NAME CHECK APPLY
  local host=$1 name=$2 chk=$3 app=$4 rc=0
  WHY=""
  "$chk" "$host" || rc=$?
  [ -n "$WHY" ] || WHY="state could not be read or does not match"
  case $rc in
    0) say "$host" "$name: done" ;;
    2)
      BLOCKED=$((BLOCKED + 1))
      say "$host" "$name: BLOCKED - $WHY"
      [ "$PLAN" = 1 ] || die "$name on $host refused: $WHY"
      ;;
    *)
      TODO=$((TODO + 1))
      if [ "$PLAN" = 1 ]; then
        say "$host" "$name: would do - $WHY"
      else
        say "$host" "$name: $WHY; applying"
        "$app" "$host"
        WHY=""
        rc=0
        "$chk" "$host" || rc=$?
        [ "$rc" = 0 ] || die "$name on $host: not done after applying ($WHY)"
        say "$host" "$name: ok"
      fi
      ;;
  esac
}

# --- the admin password ------------------------------------------------------------
# Plan: only prove that the reference resolves. Build: read it into a shell
# variable; it leaves this shell on stdin of ssh and nowhere else.
# The password rule: it goes into RMAN connect strings, DBCA and mkstore through
# stdin and printf, so only letters, digits, _ and # are allowed, a letter first
# (Oracle needs quotes around a password that starts with a digit), 16 or more
# characters. The value itself is never printed.
PW_RE='^[A-Za-z][A-Za-z0-9_#]{15,}$'
pw_check() {
  local v
  if ! v=$(op read "$OP_DBA_PW_REF" 2>/dev/null); then
    BLOCKED=$((BLOCKED + 1))
    say plan "BLOCKED - OP_DBA_PW_REF does not resolve for this box's 1Password service account; dbca, standby and observer would stop"
  elif ! [[ $v =~ $PW_RE ]]; then
    BLOCKED=$((BLOCKED + 1))
    say plan "BLOCKED - the value of OP_DBA_PW_REF does not match the password rule (letters, digits, _ and #, a letter first, 16 or more characters)"
  else
    say plan "OP_DBA_PW_REF resolves and matches the password rule (value not shown)"
  fi
}
pw_load() {
  [ -n "$DBPW" ] && return 0
  DBPW=$(op read "$OP_DBA_PW_REF") || die "op read failed"
  # the whole value, so a multi-line value fails
  [[ $DBPW =~ $PW_RE ]] || { DBPW=""; die "the admin password does not match the password rule (letters, digits, _ and #, a letter first, 16 or more characters)"; }
}
# pw_stdin: the password as the first stdin line
pw_stdin() { printf '%s\n' "$DBPW"; }

# --- waiting -----------------------------------------------------------------------
# wait_for MINUTES SECONDS_BETWEEN DESCRIPTION command...: bounded polling; one
# line at the start, one every 10 minutes, one at the end
wait_for() {
  local max=$1 gap=$2 what=$3 t0 now last
  shift 3
  t0=$(date +%s)
  last=$t0
  say wait "$what (up to $max min)"
  while ! "$@"; do
    now=$(date +%s)
    if [ $((now - t0)) -ge $((max * 60)) ]; then die "gave up waiting for $what after $max min"; fi
    if [ $((now - last)) -ge 600 ]; then say wait "$what: $(((now - t0) / 60)) min so far"; last=$now; fi
    sleep "$gap"
  done
  say wait "$what: ready after $((($(date +%s) - t0) / 60)) min"
}

ssh_up() { ssh "${SSH_OPTS[@]}" -o ConnectTimeout=5 "$1" true </dev/null 2>/dev/null; }
# ssh_check HOST: like ssh_up but says why it failed; a changed host key (a
# rebuilt VM on a reused address) is for the operator to accept, never for us
ssh_check() {
  local err
  err=$(ssh "${SSH_OPTS[@]}" -o ConnectTimeout=5 "$1" true </dev/null 2>&1 >/dev/null) && return 0
  echo "$err" >&2
  case $err in
    *"HOST IDENTIFICATION HAS CHANGED"* | *"Host key verification failed"*)
      echo "build: the host key of $1 is unknown or changed (a rebuilt VM on a reused address?). Check that it is the new VM, then run ssh-keygen -R $1 (and for its IP) and ssh to it once by hand. The build never accepts host keys by itself." >&2
      ;;
  esac
  return 1
}

reboot_host() {
  local host=$1 before
  before=$(rqc "$host" opc 'cat /proc/sys/kernel/random/boot_id')
  say "$host" "rebooting"
  rxc "$host" root 'systemctl reboot' </dev/null || true
  sleep 30
  # shellcheck disable=SC2329  # called by wait_for
  booted() { [ "$(ssh "${SSH_OPTS[@]}" -o ConnectTimeout=5 "$host" 'cat /proc/sys/kernel/random/boot_id' </dev/null 2>/dev/null || true)" != "$before" ] && ssh_up "$host"; }
  wait_for 10 10 "$host after the reboot" booted
}

# --- Oracle helpers ------------------------------------------------------------------
# Guards must not fail open: a probe that could not run (ssh 255, sudo, a broken
# shell) is not "absent" and not "not running". yn and oratab_home return 2 / the
# ssh status then, and every guard turns that into BLOCKED.
# yn HOST USER 'condition': YN is yes or no; returns 2 when the probe itself failed
YN=""
yn() {
  local out
  out=$(rqc "$1" "$2" "if $3; then echo yes; else echo no; fi") || { YN=err; return 2; }
  case $out in yes | no) YN=$out ;; *) YN=err; return 2 ;; esac
}
# up HOST SID: YN is yes when the instance's pmon runs
up() { yn "$1" opc "pgrep -f '^ora_pmon_$2\$' >/dev/null"; }
# oratab_home HOST SID: the home of SID in /etc/oratab, empty if absent; nonzero
# when /etc/oratab could not be read
oratab_home() { rqc "$1" opc "if [ -e /etc/oratab ]; then awk -F: -v s='$2' '\$1==s {print \$2}' /etc/oratab; fi"; }
# osql HOST SID HOME < sql: SQL as SYSDBA through the bequeath connection
# (selects only; a change uses osqlx). Errors are not hidden: callers look for
# the markers they selected.
_osql() {
  _ssh_c "$1" oracle "export ORACLE_SID=$2 ORACLE_HOME=$3 ORACLE_BASE=/u01/app/oracle TNS_ADMIN=/u01/app/oracle/network/admin; exec $3/bin/sqlplus -s -L / as sysdba"
}
osql() { _osql "$@"; }
osqlx() { _nomut "osqlx $1"; _osql "$@"; }
# sq HOST SID HOME < sql: read-only SQL, SQ holds the output without blanks;
# returns 2 when ssh or sqlplus did not run
SQ=""
sq() { SQ=$(osql "$@" 2>&1) || return 2; SQ=$(tr -d ' \r' <<<"$SQ"); }
# dg HOST SID HOME 'command': one dgmgrl command with operating-system
# authentication (dg is read-only, dgx changes)
_dg() {
  _ssh_c "$1" oracle "export ORACLE_SID=$2 ORACLE_HOME=$3 ORACLE_BASE=/u01/app/oracle TNS_ADMIN=/u01/app/oracle/network/admin; $3/bin/dgmgrl -silent / $(printf '%q' "$4")" </dev/null
}
dg() { _dg "$@" 2>&1; }
dgx() { _nomut "dgx $1"; _dg "$@" 2>&1; }
