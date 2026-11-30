#!/usr/bin/env bash
# Tests of build.sh against a fake ssh: no VM, no network, no docker, no real op.
#   - --plan never calls a changing helper and sends no changing command;
#   - a probe that fails (ssh exit 255) is BLOCKED, never read as "absent";
#   - a guard that blocks stops an apply before it acts;
#   - the admin password is never in argv or in a PW= assignment of a remote
#     command line, and wallet.sh (the only password script the fake runs in
#     apply mode) gets it as its first stdin line;
#   - observer units: a dead observer behind an active unit is restarted (the
#     verb is recorded and asserted), an observer running outside the unit is
#     stopped before the unit starts, a unit that is not enabled is enabled;
#   - a state that is already done sends no changing command;
#   - the listener apply script adds a missing _DGMGRL entry once (run
#     locally on a copy of listener.ora, the heredoc cut out of build.sh).
# Not tested here: the broker, standby, swap and DBCA apply paths (the fake has
# no dgmgrl, sqlplus or lvm).
# The fake ssh answers from files in a state directory. It runs with an empty
# HOME and no agent, and the test refuses to run when `ssh` is not the fake.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T:?}"' EXIT
mkdir -p "$T/bin" "$T/home"

# --- the fakes -----------------------------------------------------------------
cat >"$T/bin/ssh" <<'FAKE'
#!/usr/bin/env bash
# fake ssh of test-build.sh: logs argv, answers from files in $FAKE_STATE
S=${FAKE_STATE:?}
while [ "${1:-}" = -o ]; do shift 2; done
host=$1
shift
cmd=$*
printf '%s\t%s\n' "$host" "$cmd" >>"$S/ssh.log"
cat >"$S/stdin.raw"
# the same command with the shell quoting taken off (what the VM shell sees)
case $cmd in
  *"bash -c "*) rest=${cmd#*bash -c }; eval "u=($rest)"; printf '%s\n' "${u[0]}" >>"$S/cmds.log" ;;
  *"bash -s --"*) rest=${cmd#*bash -s --}; eval "u=($rest)"; printf 'bash -s -- %s\n' "${u[*]}" >>"$S/cmds.log" ;;
  *) printf '%s\n' "$cmd" >>"$S/cmds.log" ;;
esac
in=$(<"$S/stdin.raw")
if [ -n "${FAKE_FAIL_RE:-}" ] && [[ $cmd =~ $FAKE_FAIL_RE ]]; then
  echo "ssh: connect to host $host port 22: Connection refused (fake)" >&2
  exit 255
fi
inner="" script=""
case $cmd in
  *"bash -c "*) rest=${cmd#*bash -c }; eval "a=($rest)"; inner=${a[0]} ;;
  *"bash -s --"*) script=$in; printf '### %s\n%s\n' "$host" "$in" >>"$S/ssh.stdin" ;;
  *) inner=$cmd ;;
esac
key() { printf '%s' "$host$1" | tr '/@' '__'; }
case $inner in
  true | *"sudo -n true"*) exit 0 ;;
  "umask 077; cat > '"*)
    dest=$(sed -n "s/.* mv '[^']*' '\([^']*\)'.*/\1/p" <<<"$inner")
    own=$(sed -n "s/.* chown \([^ ]*\) .*/\1/p" <<<"$inner")
    mode=$(sed -n "s/.* chmod \([0-9]*\) .*/\1/p" <<<"$inner")
    k=$(key "$dest")
    cp "$S/stdin.raw" "$S/f_$k"
    printf '%s:%s' "$own" "$mode" >"$S/m_$k"
    exit 0 ;;
  "sha256sum '"*)
    dest=$(sed -n "s/^sha256sum '\([^']*\)'.*/\1/p" <<<"$inner")
    k=$(key "$dest")
    if [ -f "$S/f_$k" ]; then sha256sum <"$S/f_$k" | cut -d' ' -f1; fi
    exit 0 ;;
  "stat -c %U:%G:%a '"*)
    dest=$(sed -n "s/^stat -c %U:%G:%a '\([^']*\)'.*/\1/p" <<<"$inner")
    k=$(key "$dest")
    if [ -f "$S/m_$k" ]; then cat "$S/m_$k"; fi
    exit 0 ;;
  *"systemctl enable dg-observer@"*)
    c=$(grep -o 'dg-observer@[a-z0-9]*' <<<"$inner" | head -n 1 | cut -d@ -f2)
    echo "enable $c" >>"$S/verbs"
    touch "$S/unit_enabled_$c"
    exit 0 ;;
  *"systemctl restart dg-observer@"*)
    c=$(grep -o 'dg-observer@[a-z0-9]*' <<<"$inner" | head -n 1 | cut -d@ -f2)
    echo "restart $c" >>"$S/verbs"
    touch "$S/unit_active_$c" "$S/obs_alive_$c"
    exit 0 ;;
  *"systemctl start dg-observer@"*)
    # a oneshot with RemainAfterExit that is already active does nothing on start
    c=$(grep -o 'dg-observer@[a-z0-9]*' <<<"$inner" | head -n 1 | cut -d@ -f2)
    echo "start $c" >>"$S/verbs"
    if [ ! -f "$S/unit_active_$c" ]; then
      # starting while an observer already runs outside the unit fails
      if [ -f "$S/obs_alive_$c" ]; then echo "observer already running (fake)" >&2; exit 1; fi
      touch "$S/unit_active_$c" "$S/obs_alive_$c"
    fi
    exit 0 ;;
  *"is-enabled dg-observer@"*)
    c=$(grep -o 'dg-observer@[a-z0-9]*' <<<"$inner" | head -n 1 | cut -d@ -f2)
    if [ -f "$S/unit_enabled_$c" ]; then echo yes; else echo no; fi
    exit 0 ;;
  *"observer.sh stop"*)
    c=$(sed -n 's/.*observer.sh stop \([a-z0-9]*\).*/\1/p' <<<"$inner")
    echo "stop $c" >>"$S/verbs"
    rm -f "$S/obs_alive_$c"
    exit 0 ;;
  *"is-active dg-observer@"*)
    c=$(grep -o 'dg-observer@[a-z0-9]*' <<<"$inner" | head -n 1 | cut -d@ -f2)
    if [ -f "$S/unit_active_$c" ]; then echo yes; else echo no; fi
    exit 0 ;;
  *"observer.sh status"*)
    c=$(sed -n 's/.*observer.sh status \([a-z0-9]*\).*/\1/p' <<<"$inner")
    if [ -f "$S/obs_alive_$c" ]; then echo yes; else echo no; fi
    exit 0 ;;
  *"scripts/wallet.sh"*)
    first=${in%%$'\n'*}
    if [ "$first" = "$FAKE_PW" ]; then touch "$S/wallet" "$S/pw_ok"; exit 0; fi
    exit 1 ;;
  "if "*"; then echo yes; else echo no; fi") echo no; exit 0 ;;
esac
case $script in
  *"W=/u01/app/oracle/dg/wallet"*) if [ -f "$S/wallet" ]; then echo ok; else echo "no wallet in the fake"; fi ;;
esac
exit 0
FAKE
cat >"$T/bin/op" <<'FAKE'
#!/usr/bin/env bash
# fake op: only `op read`
[ "${FAKE_OP_FAIL:-0}" = 1 ] && exit 1
printf '%s\n' "${FAKE_OP_VALUE-$FAKE_PW}"
FAKE
chmod +x "$T/bin/ssh" "$T/bin/op"

# --- the environment: no real ssh, no agent, no config ---------------------------------
export HOME="$T/home"
unset SSH_AUTH_SOCK SSH_AGENT_PID
export PATH="$T/bin:$PATH"
[ "$(command -v ssh)" = "$T/bin/ssh" ] || { echo "test-build: ssh is not the fake, refusing to run" >&2; exit 1; }
[ "$(command -v op)" = "$T/bin/op" ] || { echo "test-build: op is not the fake, refusing to run" >&2; exit 1; }
FAKE_PW='Fake_Password_0123456789'
export FAKE_PW
cp "$here/../pair.example.sh" "$T/pair.sh"
sed -e "s#^MEDIA_DIR=.*#MEDIA_DIR=$T/no-such-media#" "$here/config.example.sh" >"$T/config.sh"
export PAIR_FILE="$T/pair.sh" BUILD_CONFIG="$T/config.sh"

fails=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fails=$((fails + 1)); }
n=0
# run_build ARGS...: a fresh fake state; OUT and RC hold the result
run_build() {
  n=$((n + 1))
  FAKE_STATE="$T/state$n"
  mkdir -p "$FAKE_STATE"
  : >"$FAKE_STATE/ssh.log"
  : >"$FAKE_STATE/ssh.stdin"
  : >"$FAKE_STATE/cmds.log"
  export FAKE_STATE
  RC=0
  OUT=$("$here/build.sh" "$@" 2>&1 </dev/null) || RC=$?
}
no_password_in() { # every file given
  ! grep -qF "$FAKE_PW" "$@"
}

# --- 1. --plan: nothing changes ------------------------------------------------------------
run_build all --plan
if grep -q "internal error" <<<"$OUT"; then bad "plan reached a changing helper: $(grep 'internal error' <<<"$OUT")"; else ok "plan reached no changing helper"; fi
if grep -qE 'would do|BLOCKED|done' <<<"$OUT" && grep -q '^== autostart' <<<"$OUT"; then ok "plan ran every phase"; else bad "plan stopped early: $(tail -n 3 <<<"$OUT")"; fi
# shellcheck disable=SC2016  # a regular expression, not an expansion
deny='dnf -y|mkfs|pvcreate|vgcreate|lvcreate|lvextend|mkswap|swapoff|swapon|hostnamectl set|systemctl (enable|start|restart|reboot|daemon-reload)|firewall-cmd .*--add|netca -silent|dbca-run|autoupgrade\.jar|\| "\$1/root\.sh"|install -d|sed -i|restorecon -R|umask 077; cat >|rm -rf|chmod'
# matched against the unescaped command text (cmds.log), not the %q-escaped argv
if grep -qE "$deny" "$FAKE_STATE/cmds.log" "$FAKE_STATE/ssh.stdin"; then
  bad "plan sent a changing command: $(grep -hE "$deny" "$FAKE_STATE/cmds.log" "$FAKE_STATE/ssh.stdin" | head -n 3)"
else ok "plan sent no changing command ($(wc -l <"$FAKE_STATE/cmds.log") ssh calls)"; fi
# the deny list itself must see an escaped-looking command: a self-check of the matcher
for c in 'dnf -y install x' 'rm -rf /u01/x' 'chmod 600 /x'; do
  if grep -qE "$deny" <<<"$c"; then ok "the deny list matches an unescaped '$c'"; else bad "the deny list does not match '$c'"; fi
done
if grep -q 'media .*: BLOCKED - .*does not exist on this box' <<<"$OUT"; then ok "a missing MEDIA_DIR set is BLOCKED, the plan goes on"; else bad "missing media not reported as BLOCKED"; fi
if no_password_in "$FAKE_STATE/ssh.log" "$FAKE_STATE/cmds.log"; then ok "plan: password not in argv"; else bad "plan: password in argv"; fi

# --- 2. a failing probe is BLOCKED, never "absent" -----------------------------------------------
FAKE_FAIL_RE='oratab' run_build dbca --plan
if grep -q 'database CDB19: BLOCKED' <<<"$OUT" && ! grep -qE 'database CDB19: (would do|done)' <<<"$OUT"; then ok "ssh 255 on the oratab probe: BLOCKED"; else bad "oratab probe failure not BLOCKED: $(grep CDB19 <<<"$OUT" | head -n 2)"; fi
FAKE_FAIL_RE='pgrep' run_build dbca --plan
if grep -q 'database CDB19: BLOCKED - cannot probe for a running DBCA' <<<"$OUT"; then ok "ssh 255 on the DBCA probe: BLOCKED"; else bad "DBCA probe failure not BLOCKED: $(grep CDB19 <<<"$OUT" | head -n 2)"; fi
FAKE_FAIL_RE='/u02/oradata' run_build dbca --plan
if grep -q 'database CDB19: BLOCKED - cannot probe /u02/oradata/CDB19' <<<"$OUT"; then ok "ssh 255 on the leftover-files probe: BLOCKED"; else bad "leftover probe failure not BLOCKED: $(grep CDB19 <<<"$OUT" | head -n 2)"; fi

# --- 3. a blocked guard stops an apply before it acts ----------------------------------------------
FAKE_FAIL_RE='oratab' run_build dbca
if [ "$RC" != 0 ] && grep -q 'refused' <<<"$OUT" && ! grep -q 'dbca-run' "$FAKE_STATE/ssh.log"; then ok "apply with a failing guard stops before DBCA"; else bad "apply went past a failing guard (rc $RC)"; fi
if no_password_in "$FAKE_STATE/ssh.log" "$FAKE_STATE/ssh.stdin"; then ok "refused apply: password not in argv"; else bad "refused apply: password in argv"; fi

# --- 4. the password rule and the reference --------------------------------------------------------------
FAKE_OP_VALUE='short' run_build dbca --plan
if grep -q 'does not match the password rule' <<<"$OUT"; then ok "a weak password is BLOCKED in the plan"; else bad "weak password not reported"; fi
FAKE_OP_FAIL=1 run_build dbca --plan
if grep -q 'does not resolve' <<<"$OUT"; then ok "an unresolved reference is BLOCKED in the plan"; else bad "unresolved reference not reported"; fi
FAKE_OP_VALUE='short' run_build observer
if [ "$RC" != 0 ] && grep -q 'password rule' <<<"$OUT" && ! grep -q 'wallet' "$FAKE_STATE/ssh.log"; then ok "a weak password stops the apply before any VM is touched"; else bad "weak password did not stop the apply (rc $RC)"; fi

# --- 5. observer phase: password on stdin only, dead observer restarted ---------------------------------
run_build observer
if [ "$RC" = 0 ] && grep -q 'wallet: ok' <<<"$OUT" && grep -q 'observer units: ok' <<<"$OUT"; then ok "observer phase applied against the fake"; else bad "observer phase failed (rc $RC): $(tail -n 4 <<<"$OUT")"; fi
if [ -f "$FAKE_STATE/pw_ok" ]; then ok "wallet.sh got the password as its first stdin line"; else bad "wallet.sh did not get the password on stdin"; fi
if no_password_in "$FAKE_STATE/ssh.log" "$FAKE_STATE/cmds.log" "$FAKE_STATE/ssh.stdin"; then ok "password not in the fake ssh's argv"; else bad "password found in argv"; fi
# a PW=... or PW="$PW" assignment in any remote command line (a script on stdin may assign its own PW from stdin)
if grep -nE '(^|[^A-Za-z_])PW=' "$FAKE_STATE/cmds.log"; then bad "a remote command line assigns PW"; else ok "no remote command line assigns PW"; fi
if no_password_in <(printf '%s' "$OUT"); then ok "password not in the build output"; else bad "password found in the output"; fi
if [ "$(tr '\n' ' ' <"$FAKE_STATE/verbs")" = "enable cdb19 start cdb19 enable cdb19b start cdb19b " ]; then ok "inactive observer units are enabled and started"; else bad "unit verbs: $(tr '\n' ' ' <"$FAKE_STATE/verbs")"; fi
# done path: the same state again sends no changing command
cp "$FAKE_STATE/cmds.log" "$FAKE_STATE/cmds.first"
: >"$FAKE_STATE/cmds.log"
: >"$FAKE_STATE/verbs"
RC=0
OUT=$("$here/build.sh" observer 2>&1 </dev/null) || RC=$?
if [ "$RC" = 0 ] && grep -q 'observer units: done' <<<"$OUT" && grep -q 'wallet: done' <<<"$OUT" && ! grep -qE "$deny|wallet\.sh" "$FAKE_STATE/cmds.log" && [ ! -s "$FAKE_STATE/verbs" ]; then ok "a state that is done sends no changing command"; else bad "done path (rc $RC): $(grep -hE "$deny|wallet\.sh" "$FAKE_STATE/cmds.log" | head -n 2) verbs: $(tr '\n' ' ' <"$FAKE_STATE/verbs")"; fi

# fresh_state: a state dir with every listed file already there
fresh_state() {
  n=$((n + 1))
  FAKE_STATE="$T/state$n"
  mkdir -p "$FAKE_STATE"
  : >"$FAKE_STATE/cmds.log"
  export FAKE_STATE
  RC=0
}
# the files and the wallet of the first run, so that only the units are at issue
seed_files() { cp "$T/state1/"f_* "$T/state1/"m_* "$T/state1/wallet" "$FAKE_STATE/" 2>/dev/null || true; }
# a unit that is active with a dead observer: restart, not start
fresh_state
seed_files
touch "$FAKE_STATE/unit_active_cdb19" "$FAKE_STATE/unit_active_cdb19b" "$FAKE_STATE/unit_enabled_cdb19" "$FAKE_STATE/unit_enabled_cdb19b"
OUT=$("$here/build.sh" observer 2>&1 </dev/null) || RC=$?
if [ "$RC" = 0 ] && [ "$(tr '\n' ' ' <"$FAKE_STATE/verbs")" = "enable cdb19 restart cdb19 enable cdb19b restart cdb19b " ]; then ok "an active unit with a dead observer is restarted (verb restart, not start)"; else bad "dead observer: rc $RC, verbs $(tr '\n' ' ' <"$FAKE_STATE/verbs" 2>/dev/null): $(tail -n 2 <<<"$OUT")"; fi
# an observer running outside the unit, unit inactive: stop it, then start the unit
fresh_state
seed_files
touch "$FAKE_STATE/obs_alive_cdb19" "$FAKE_STATE/obs_alive_cdb19b" "$FAKE_STATE/unit_enabled_cdb19" "$FAKE_STATE/unit_enabled_cdb19b"
OUT=$("$here/build.sh" observer 2>&1 </dev/null) || RC=$?
if [ "$RC" = 0 ] && [ "$(tr '\n' ' ' <"$FAKE_STATE/verbs")" = "enable cdb19 stop cdb19 start cdb19 enable cdb19b stop cdb19b start cdb19b " ]; then ok "a hand-started observer is stopped before the unit starts"; else bad "outside observer: rc $RC, verbs $(tr '\n' ' ' <"$FAKE_STATE/verbs" 2>/dev/null): $(tail -n 2 <<<"$OUT")"; fi
# an active unit with a live observer that is not enabled: only enable, no restart
fresh_state
seed_files
touch "$FAKE_STATE/unit_active_cdb19" "$FAKE_STATE/obs_alive_cdb19" "$FAKE_STATE/unit_active_cdb19b" "$FAKE_STATE/obs_alive_cdb19b"
OUT=$("$here/build.sh" observer 2>&1 </dev/null) || RC=$?
if [ "$RC" = 0 ] && [ "$(tr '\n' ' ' <"$FAKE_STATE/verbs")" = "enable cdb19 enable cdb19b " ]; then ok "an active, live, not enabled unit is only enabled"; else bad "not enabled: rc $RC, verbs $(tr '\n' ' ' <"$FAKE_STATE/verbs" 2>/dev/null): $(tail -n 2 <<<"$OUT")"; fi

# --- 5b. the listener apply script adds a missing _DGMGRL entry once --------------------------------
# the heredoc of app_listener, run locally on a copy of listener.ora with fake lsnrctl and pgrep
lt="$T/lsnr"
mkdir -p "$lt/bin" "$lt/net"
sed -n "/^app_listener() {/,/^}/p" "$here/build.sh" | sed -n "/<<'EOS'/,/^EOS/p" | sed '1d;$d' |
  sed "s#/u01/app/oracle/network/admin#$lt/net#g" >"$lt/script.sh"
printf '#!/bin/sh\necho "$@" >>%s/lsnr.log\n' "$lt" >"$lt/bin/lsnrctl"
printf '#!/bin/sh\nexit 0\n' >"$lt/bin/pgrep"
chmod +x "$lt/bin/lsnrctl" "$lt/bin/pgrep"
cat >"$lt/net/listener.ora" <<'LORA'
LISTENER =
  (DESCRIPTION = (ADDRESS = (PROTOCOL = TCP)(HOST = x)(PORT = 1521)))

SID_LIST_LISTENER =
  (SID_LIST =
    (SID_DESC = (GLOBAL_DBNAME = CDB19) (ORACLE_HOME = /u01/app/oracle/product/19) (SID_NAME = CDB19))
  )
LORA
lrc=0
PATH="$lt/bin:$PATH" bash "$lt/script.sh" /u01/app/oracle/product/19 CDB19=/u01/app/oracle/product/19 >"$lt/out" 2>&1 || lrc=$?
PATH="$lt/bin:$PATH" bash "$lt/script.sh" /u01/app/oracle/product/19 CDB19=/u01/app/oracle/product/19 >>"$lt/out" 2>&1 || lrc=$?
cnt=$(grep -c 'GLOBAL_DBNAME = CDB19_DGMGRL) (ORACLE_HOME = /u01/app/oracle/product/19) (SID_NAME = CDB19)' "$lt/net/listener.ora" || true)
if [ "$lrc" = 0 ] && [ "$cnt" = 1 ] && grep -q reload "$lt/lsnr.log" && [ "$(grep -c 'GLOBAL_DBNAME = CDB19)' "$lt/net/listener.ora")" = 1 ]; then ok "app_listener adds the missing _DGMGRL entry once (two runs) and reloads"; else bad "listener _DGMGRL: rc $lrc, entries $cnt: $(tail -n 3 "$lt/out")"; fi

# --- 6. what is never in the scripts that run on a VM ---------------------------------------------------
if grep -nE '^[^#]*export[^#]*\bPW\b' "$here"/files/*.sh; then bad "a VM script exports PW"; else ok "no VM script exports PW"; fi
if grep -nE 'hostname -f' "$here/files/mkstby.sh"; then bad "mkstby.sh uses hostname -f"; else ok "mkstby.sh names the standby host from the config"; fi

if [ "$fails" -ne 0 ]; then echo "test-build: $fails failed"; exit 1; fi
echo "test-build: all passed"
