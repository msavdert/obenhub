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
#   - the broker check reads ORA-16532 (no configuration yet) as todo;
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
# the root disk steps are wired around swap, in this order, on every host
for h in ora-au-lab ora-dg-stby ora-dg-obs; do
  ord=$(grep -oE "^\[$h\] (root disk grown|swap|lv_root fills vg_main):" <<<"$OUT" | sed -E 's/^\[[^]]+\] //' | tr '\n' ';')
  if [ "$ord" = "root disk grown:;swap:;lv_root fills vg_main:;" ]; then ok "$h: root disk grown, swap, lv_root fill in order"; else bad "$h: root steps are [$ord]"; fi
done
# shellcheck disable=SC2016  # a regular expression, not an expansion
deny='dnf -y|mkfs|pvcreate|vgcreate|lvcreate|lvextend|growpart|pvresize|mkswap|swapoff|swapon|hostnamectl set|systemctl (enable|start|restart|reboot|daemon-reload)|firewall-cmd .*--add|netca -silent|dbca-run|autoupgrade\.jar|\| "\$1/root\.sh"|install -d|sed -i|restorecon -R|umask 077; cat >|rm -rf|chmod'
# matched against the unescaped command text (cmds.log), not the %q-escaped argv
if grep -qE "$deny" "$FAKE_STATE/cmds.log" "$FAKE_STATE/ssh.stdin"; then
  bad "plan sent a changing command: $(grep -hE "$deny" "$FAKE_STATE/cmds.log" "$FAKE_STATE/ssh.stdin" | head -n 3)"
else ok "plan sent no changing command ($(wc -l <"$FAKE_STATE/cmds.log") ssh calls)"; fi
# the deny list itself must see an escaped-looking command: a self-check of the matcher
for c in 'dnf -y install x' 'rm -rf /u01/x' 'chmod 600 /x' 'growpart /dev/sda 4' 'pvresize /dev/sda4'; do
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

# --- 5b2. network/admin links: the check and apply heredocs, run locally on a temp Oracle base ----------
nt="$T/net"
nl_render() { sed -n "/^$1() {/,/^}/p" "$here/build.sh" | sed -n "/<<'EOS'/,/^EOS/p" | sed '1d;$d' | sed "s#/u01/app/oracle#$nt#g"; }
nl_render chk_netlinks >"$T/nl-chk.sh"
nl_render app_netlinks >"$T/nl-app.sh"
nl_chk() { bash "$T/nl-chk.sh" tnsnames.ora sqlnet.ora listener.ora 2>&1; }
nl_app() { bash "$T/nl-app.sh" tnsnames.ora sqlnet.ora listener.ora >"$T/nl-out" 2>&1; }
mkdir -p "$nt/network/admin"
echo t >"$nt/network/admin/tnsnames.ora"
case $(nl_chk) in "BLOCKED no Oracle home"*) ok "check without any Oracle home is BLOCKED" ;; *) bad "check without homes" "$(nl_chk)" "BLOCKED no Oracle home" ;; esac
if nl_app; then bad "apply without any Oracle home fails" "rc 0" "rc 1"; else ok "apply without any Oracle home fails"; fi
rm -f "$nt/network/admin/tnsnames.ora"
mkdir -p "$nt/product/19.0.0/dbhome_1/network/admin" "$nt/product/26.0.0/dbhome_1/network/admin"
S="$nt/network/admin" H19="$nt/product/19.0.0/dbhome_1/network/admin" H26="$nt/product/26.0.0/dbhome_1/network/admin"
if nl_app; then bad "apply without a shared tnsnames.ora fails" "rc 0" "rc 1"; else ok "apply without a shared tnsnames.ora fails"; fi
case $(nl_chk) in "BLOCKED no $S/tnsnames.ora"*) ok "check without a shared tnsnames.ora is BLOCKED" ;; *) bad "check without tnsnames" "$(nl_chk)" "no ... tnsnames.ora" ;; esac
echo t >"$S/tnsnames.ora"; echo s >"$S/sqlnet.ora"
echo mine >"$H19/sqlnet.ora"
case $(nl_chk) in *"is not a link"*) ok "check reports a missing link" ;; *) bad "check before apply" "$(nl_chk)" "is not a link" ;; esac
if nl_app && nl_app && [ "$(readlink "$H19/tnsnames.ora")" = "$S/tnsnames.ora" ] && [ "$(readlink "$H26/sqlnet.ora")" = "$S/sqlnet.ora" ] \
  && [ "$(cat "$H19/sqlnet.ora.pre-link")" = mine ] && [ ! -L "$H19/listener.ora" ] && [ ! -e "$H19/listener.ora" ] && [ "$(nl_chk)" = ok ]; then
  ok "apply links every home (twice), keeps a real file as .pre-link, skips an absent shared file, check is done"
else bad "apply links" "$(cat "$T/nl-out"; ls -l "$H19")" "links + .pre-link"; fi
rm -f "$H26/tnsnames.ora"
echo other >"$H26/tnsnames.ora"; echo kept >"$H26/tnsnames.ora.pre-link"
case $(nl_chk) in "BLOCKED "*) ok "check marks a file with an existing .pre-link as BLOCKED" ;; *) bad "check with .pre-link" "$(nl_chk)" "BLOCKED ..." ;; esac
if nl_app; then bad "an existing .pre-link stops the apply" "rc 0" "rc 1"; else
  if [ "$(cat "$H26/tnsnames.ora.pre-link")" = kept ] && [ "$(cat "$H26/tnsnames.ora")" = other ]; then ok "an existing .pre-link stops the apply and nothing is overwritten"; else bad "pre-link kept" "$(ls -l "$H26")" "kept + other"; fi
fi
rm -f "$H26/tnsnames.ora"
case $(nl_chk) in *"$H26/tnsnames.ora is not a link"*) ok "only a .pre-link left (link removed) is repairable, not BLOCKED" ;; *) bad "pre-link only" "$(nl_chk)" "is not a link" ;; esac
if nl_app && [ "$(readlink "$H26/tnsnames.ora")" = "$S/tnsnames.ora" ] && [ "$(cat "$H26/tnsnames.ora.pre-link")" = kept ]; then ok "apply relinks next to a kept .pre-link"; else bad "relink next to pre-link" "$(cat "$T/nl-out")" "linked"; fi
ln -sfn /etc/hosts "$H19/sqlnet.ora.wrong" && rm -f "$H19/sqlnet.ora" && mv "$H19/sqlnet.ora.wrong" "$H19/sqlnet.ora" && rm -f "$H19/sqlnet.ora.pre-link"
case $(nl_chk) in *"$H19/sqlnet.ora is not a link"*) ok "check reports a link that points elsewhere" ;; *) bad "wrong link" "$(nl_chk)" "is not a link" ;; esac
nl_app
rm -f "$H26/tnsnames.ora" "$H26/tnsnames.ora.pre-link"
mkdir -p "$nt/product/21.0.0/dbhome_1/network"
ln -s "$S" "$nt/product/21.0.0/dbhome_1/network/admin"
if nl_app && [ -f "$S/tnsnames.ora" ] && [ ! -L "$S/tnsnames.ora" ] && [ "$(cat "$S/tnsnames.ora")" = t ] && [ "$(nl_chk)" = ok ]; then
  ok "a home whose network/admin is the shared directory is left alone"
else bad "shared-dir home" "$(cat "$T/nl-out"; ls -l "$S")" "shared files untouched"; fi

# --- 5c. root grow, root fill and the swap plan, run locally against stub LVM tools and a fake sysfs ---
# The remote scripts are rendered by calling the real functions with an rqs/rxs that keeps stdin,
# then run with stub pvs, lsblk, blockdev, vgs, lvs, df and the changing tools (they only log).
lv="$T/lv"
mkdir -p "$lv/bin"
cat >"$lv/bin/pvs" <<'X'
#!/bin/bash
case "$*" in
  *pv_name*) [ -z "${PVS_FAIL:-}" ] || exit 5; printf '%b' "${PVLIST-  /dev/sda4\n}" ;;
  *pv_size*) [ -z "${PVSZ_FAIL:-}" ] || exit 5; echo "  ${PVB:-}" ;;
esac
X
cat >"$lv/bin/lsblk" <<'X'
#!/bin/bash
case "$*" in *PKNAME*) echo "${PKN-sda}" ;; *) echo "${SWSZ:-0}" ;; esac
X
cat >"$lv/bin/blockdev" <<'X'
#!/bin/bash
[ -z "${BLK_FAIL:-}" ] || { echo "blockdev: fail" >&2; exit 1; }
echo "${DISKB:-}"
X
cat >"$lv/bin/vgs" <<'X'
#!/bin/bash
[ -z "${VGS_FAIL:-}" ] || exit 5
echo "  ${FREE-0}"
X
cat >"$lv/bin/lvs" <<'X'
#!/bin/bash
echo "  ${LVSZ-}"
X
cat >"$lv/bin/df" <<'X'
#!/bin/bash
printf 'Size\n%s\n' "${FSSZ-}"
X
cat >"$lv/bin/blkid" <<'X'
#!/bin/bash
echo 1111-2222
X
for c in growpart pvresize lvextend xfs_growfs; do
  # shellcheck disable=SC2016
  printf '#!/bin/bash\necho "%s $*" >>"$CALLS"\n' "$c" >"$lv/bin/$c"
done
chmod +x "$lv"/bin/*
# render NAME FUNCTION: the remote script of build.sh's FUNCTION, kept as $lv/NAME.sh (fake rqs/rxs: the first argument is NAME)
render() {
  (
    # shellcheck disable=SC2329
    rqs() { cat >"$lv/$1.sh"; }
    # shellcheck disable=SC2329
    rxs() { cat >"$lv/$1.sh"; }
    # shellcheck disable=SC1090
    . <(sed -n '/^ROOTPV_SH=/,/^# swap = RAM/p' "$here/build.sh"; sed -n '/^swap_state() {/,/^}/p' "$here/build.sh")
    "$2" "$1"
  )
}
for pair in "grow:root_grow_state" "agrow:app_root_grow" "fill:root_fill_state" "afill:app_root_fill" "swap:swap_state"; do
  render "${pair%%:*}" "${pair##*:}"
done
SECT=2099200 SECS=75000000
pend=$(((SECT + SECS) * 512))
mksys() { # mksys [extra-partition-start]
  rm -rf "${lv:?}/sys"
  mkdir -p "$lv/sys/sda4" "$lv/sys/sda"
  printf '4\n' >"$lv/sys/sda4/partition"
  printf '%s\n' "${START:-$SECT}" >"$lv/sys/sda4/start"
  printf '%s\n' "${SIZE:-$SECS}" >"$lv/sys/sda4/size"
  ln -s ../sda4 "$lv/sys/sda/sda4"
  if [ -n "${1:-}" ]; then
    mkdir -p "$lv/sys/sda5"
    printf '5\n' >"$lv/sys/sda5/partition"
    printf '%s\n' "$1" >"$lv/sys/sda5/start"
    ln -s ../sda5 "$lv/sys/sda/sda5"
  fi
}
# lrun SCRIPT [VAR=value ...]: run a rendered script; prints its output, its exit code goes to $lv/rc; calls logged to $lv/calls
lrun() {
  local s=$1
  shift
  : >"$lv/calls"
  printf '16777216 kB\n' | sed 's/^/MemTotal:       /' >"$lv/meminfo"
  printf '/dev/mapper/vg_main-lv_swap swap swap defaults 0 0\n' >"$lv/fstab"
  : >"$lv/swaps"
  sed -e "s#/proc/meminfo#$lv/meminfo#g" -e "s#/etc/fstab#$lv/fstab#g" -e "s#/proc/swaps#$lv/swaps#g" "$lv/$s.sh" >"$lv/run.sh"
  # shellcheck disable=SC2046
  local rc=0
  env SYSB="$lv/sys" TESTB="${TESTB--n}" CALLS="$lv/calls" PATH="$lv/bin:$PATH" "$@" bash "$lv/run.sh" 2>&1 || rc=$?
  echo "$rc" >"$lv/rc"
}
# expect NAME WANT-REGEX GOT
expect() { if [[ $3 =~ $2 ]]; then ok "$1"; else bad "$1: wanted /$2/, got [$3]"; fi; }
gib=1073741824
D60=$((60 * gib)) PV=$((SECS * 512))

mksys
expect "root_grow: fresh clone (23 GB tail) is todo" '^todo /dev/sda has [0-9]+ MiB after partition 4' "$(lrun grow DISKB=$D60 PVB=$PV)"
expect "root_grow: grown partition, old PV is todo" '^todo the PV on /dev/sda4 is smaller' "$(lrun grow DISKB=$pend PVB=$((PV - 5 * gib)))"
expect "root_grow: fully grown is done" '^done$' "$(lrun grow DISKB=$pend PVB=$PV)"
expect "root_grow: blockdev failing is block, not done" '^block cannot read the size of /dev/sda' "$(lrun grow BLK_FAIL=1 DISKB=$pend PVB=$PV)"
expect "root_grow: an empty pv_size is block" '^block cannot read the size of the PV' "$(lrun grow DISKB=$pend PVB=)"
expect "root_grow: a failing pvs is block" '^block cannot read the PV' "$(lrun grow PVS_FAIL=1 PVLIST= DISKB=$pend PVB=$PV)"
expect "root_grow: two PVs are block" '^block vg_main has more than one PV' "$(lrun grow 'PVLIST=  /dev/sda4\n  /dev/sdb1\n' DISKB=$pend PVB=$PV)"
expect "root_grow: lsblk giving no disk is block" '^block cannot find the disk' "$(lrun grow PKN= DISKB=$pend PVB=$PV)"
expect "root_grow: a disk that is not a block device is block" '^block /dev/nodisk-x is not a block device' "$(TESTB=-b lrun grow PKN=nodisk-x DISKB=$pend PVB=$PV)"
mksys
printf 'x\n' >"$lv/sys/sda4/start"
expect "root_grow: a non-numeric sysfs start is block" '^block cannot read the start' "$(lrun grow DISKB=$pend PVB=$PV)"
mksys $((SECT + SECS + 4096))
expect "root_grow: a partition after ours is block" '^block sda5 starts after sda4' "$(lrun grow DISKB=$D60 PVB=$PV)"
mksys

: >"$lv/calls"
OUT=$(lrun agrow DISKB=$D60 PVB=$PV)
expect "app_root_grow: fresh clone runs growpart then pvresize" '^$' "$OUT"
if [ "$(tr '\n' ';' <"$lv/calls")" = "growpart /dev/sda 4;pvresize /dev/sda4;" ]; then ok "app_root_grow: calls are growpart /dev/sda 4, pvresize /dev/sda4"; else bad "app_root_grow calls: $(tr '\n' ';' <"$lv/calls")"; fi
lrun agrow DISKB=$pend PVB=$((PV - 5 * gib)) >/dev/null
if [ "$(tr '\n' ';' <"$lv/calls")" = "pvresize /dev/sda4;" ]; then ok "app_root_grow: a cut after growpart only runs pvresize"; else bad "app_root_grow resume calls: $(tr '\n' ';' <"$lv/calls")"; fi
OUT=$(lrun agrow BLK_FAIL=1 DISKB=$pend PVB=$PV)
if [ -z "$(cat "$lv/calls")" ] && [[ $OUT == *"block cannot read the size of /dev/sda"* ]] && [ "$(cat "$lv/rc")" = 2 ]; then ok "app_root_grow: an unreadable probe blocks before any change"; else bad "app_root_grow blocked: [$OUT] calls $(cat "$lv/calls")"; fi

expect "root_fill: free space in vg_main is todo" '^todo vg_main has 20480 MiB free' "$(lrun fill FREE=$((20 * gib)) LVSZ=$((40 * gib)) FSSZ=$((40 * gib)))"
expect "root_fill: cut after lvextend, before the fs grow, is todo" '^todo / is 38912 MiB, lv_root 61440 MiB' "$(lrun fill FREE=0 LVSZ=$((60 * gib)) FSSZ=$((38 * gib)))"
expect "root_fill: filled is done" '^done$' "$(lrun fill FREE=0 LVSZ=$((60 * gib)) FSSZ=$((60 * gib - 4194304)))"
expect "root_fill: an unreadable vg_free is block" '^block cannot read vg_free' "$(lrun fill FREE= LVSZ=$((60 * gib)) FSSZ=$((60 * gib)))"
expect "root_fill: an unreadable lv_size is block" '^block cannot read the size of lv_root' "$(lrun fill FREE=0 LVSZ= FSSZ=$((60 * gib)))"
expect "root_fill: an unreadable df is block" '^block cannot read the size of /' "$(lrun fill FREE=0 LVSZ=$((60 * gib)) FSSZ=n/a)"
lrun afill FREE=$((20 * gib)) >/dev/null
if [ "$(tr '\n' ';' <"$lv/calls")" = "lvextend -r -l +100%FREE /dev/vg_main/lv_root;" ]; then ok "app_root_fill: free space runs lvextend -r"; else bad "app_root_fill free: $(tr '\n' ';' <"$lv/calls")"; fi
lrun afill FREE=0 >/dev/null
if [ "$(tr '\n' ';' <"$lv/calls")" = "xfs_growfs /;" ]; then ok "app_root_fill: no free space (a cut inside lvextend -r) runs xfs_growfs /"; else bad "app_root_fill cut: $(tr '\n' ';' <"$lv/calls")"; fi

# swap plan: RAM 16 GiB, lv_swap 4 GiB, so 12 GiB must come from vg_main
expect "swap plan: fresh clone, tail counted, is todo" '^todo swap is 4 GiB, RAM wants 16 GiB 16' "$(lrun swap SWSZ=$((4 * gib)) FREE=0 DISKB=$D60 PVB=$PV)"
expect "swap plan: growpart done, pvresize not, is todo and not block" '^todo swap is 4 GiB' "$(lrun swap SWSZ=$((4 * gib)) FREE=0 DISKB=$pend PVB=$((PV - 20 * gib)))"
expect "swap plan: nothing to add is block" '^block vg_main has 0 MiB free, need 12288' "$(lrun swap SWSZ=$((4 * gib)) FREE=0 DISKB=$pend PVB=$PV)"
expect "swap plan: an unreadable disk size is block" '^block cannot read the size of /dev/sda' "$(lrun swap SWSZ=$((4 * gib)) FREE=0 BLK_FAIL=1 DISKB=$pend PVB=$PV)"
expect "swap plan: an unreadable vg_free is block" '^block cannot read vg_free' "$(lrun swap SWSZ=$((4 * gib)) FREE= DISKB=$D60 PVB=$PV)"

# --- 5d. the port range: /etc/sysctl.conf (applied after sysctl.d) is commented out and checked ----------------
pr="$T/pr"
mkdir -p "$pr/bin"
for fn in chk_portrange app_portrange; do
  sed -n "/^$fn() {/,/^}\$/p" "$here/build.sh" | sed -n "/<<'EOS'/,/^EOS/p" | sed '1d;$d' |
    sed "s#/etc/sysctl.conf#$pr/sysctl.conf#g" >"$pr/$fn.sh"
done
# fake sysctl: --system applies the lab file, then sysctl.conf (the order of procps), -n prints the result
cat >"$pr/bin/sysctl" <<SYS
#!/bin/bash
if [ "\$1" = --system ]; then
  v=\$(sed -nE 's/^net.ipv4.ip_local_port_range = //p' "$pr/lab.conf" "$pr/sysctl.conf" | tail -n 1)
  echo "\$v" >"$pr/live"
else cat "$pr/live"; fi
SYS
chmod +x "$pr/bin/sysctl"
printf '# preinstall\nnet.ipv4.ip_local_port_range = 9000 65535\nfs.aio-max-nr = 1048576\n' >"$pr/sysctl.conf"
echo '9000 65535' >"$pr/live"
prc() { PATH="$pr/bin:$PATH" bash "$pr/chk_portrange.sh" '32768 60999' "$pr/lab.conf"; }
pre=$(prc)
PATH="$pr/bin:$PATH" bash "$pr/app_portrange.sh" '32768 60999' "$pr/lab.conf"
PATH="$pr/bin:$PATH" bash "$pr/app_portrange.sh" '32768 60999' "$pr/lab.conf"
post=$(prc)
if [ "$pre" != ok ] && [ "$post" = ok ] && [ "$(grep -c '^# lab: overridden' "$pr/sysctl.conf")" = 1 ] && grep -q '^fs.aio-max-nr = 1048576$' "$pr/sysctl.conf"; then ok "app_portrange comments out the sysctl.conf range once, the check then passes"; else bad "port range: pre [$pre] post [$post]: $(tr '\n' '|' <"$pr/sysctl.conf")"; fi
echo 'net.ipv4.ip_local_port_range = 9000 65535' >>"$pr/sysctl.conf"
if [[ $(prc) == *"sysctl.conf sets ip_local_port_range" ]]; then ok "a range re-added to sysctl.conf is todo before any reload"; else bad "re-added range not seen: [$(prc)]"; fi

# --- 5e. a /dev/disk/by-id link: every disk probe gets the kernel name it points to ---------------------
dk="$T/dk"
mkdir -p "$dk/bin"
sed -n '/^disk_state() {/,/^}$/p' "$here/build.sh" | sed -n "/<<'EOS'/,/^EOS/p" | sed '1d;$d' >"$dk/state.sh"
real=$(lsblk -dnpo NAME,TYPE 2>/dev/null | awk '$2 == "disk" {print $1; exit}')
if [ -z "$real" ]; then
  ok "disk link test skipped: no block device on this machine"
else
  ln -s "$real" "$dk/by-id-link"
  for c in lsblk wipefs pvs vgs findmnt; do
    printf '#!/bin/bash\necho "%s $*" >>%s/args\n' "$c" "$dk" >"$dk/bin/$c"
  done
  # lsblk answers one line (no partitions), no fstype; findmnt says not mounted
  printf '#!/bin/bash\necho "lsblk $*" >>%s/args\ncase "$*" in *FSTYPE*) echo ;; *) echo x ;; esac\n' "$dk" >"$dk/bin/lsblk"
  printf '#!/bin/bash\nexit 1\n' >"$dk/bin/findmnt"
  chmod +x "$dk"/bin/*
  dres=$(PATH="$dk/bin:$PATH" bash "$dk/state.sh" "$dk/by-id-link" vg_u01 lv_u01 /u01 2>&1)
  if [ "$dres" = todo ] && grep -q "^lsblk .*$real\$" "$dk/args" && ! grep -q by-id-link "$dk/args"; then ok "disk_state probes the kernel name of a by-id link ($real)"; else bad "disk link: [$dres] $(tr '\n' '|' <"$dk/args")"; fi
  dres=$(PATH="$dk/bin:$PATH" bash "$dk/state.sh" "$dk/missing-link" vg_u01 lv_u01 /u01 2>&1)
  if [[ $dres == "block $dk/missing-link (resolves to ["*"]) is not a block device" ]]; then ok "a link to nothing is BLOCKED"; else bad "missing link: [$dres]"; fi
fi

# --- 5f. broker check: no configuration yet (ORA-16532, dgmgrl exits non-zero) is todo, not blocked ---------
bk="$T/bk"
mkdir -p "$bk"
{
  grep '^brk_nocfg() {.*}$' "$here/build.sh" # a one-line function: a range would read on into the next one
  for fn in brk brk_cfg_status brk_prim_up chk_brk_create chk_brk_mode chk_brk_fsfo; do
    sed -n "/^$fn() {/,/^}\$/p" "$here/build.sh"
  done
} >"$bk/fns.sh"
# stubs: a primary that is up, and dg answering from $bk/out with exit code $bk/rc
# shellcheck disable=SC2329,SC2034  # the stubs and globals are used by the sourced functions
bkc() { # bkc OUTPUT RC [CHECK]: prints the return code of CHECK (default chk_brk_create)
  printf '%s\n' "$1" >"$bk/out"
  (
    # shellcheck disable=SC1091
    . "$bk/fns.sh"
    phome() { echo /u01/app/oracle/product/19c; }
    up() { YN=yes; }
    dg() { cat "$bk/out"; return "$DGRC"; }
    BP=CDB19 BS=CDB19_STBY AU=h DGRC=$2
    r=0; "${3:-chk_brk_create}" || r=$?; echo "$r"
  )
}
r16532=$(bkc $'Connected to "CDB19"\nORA-16532: Oracle Data Guard broker configuration does not exist\n\nConfiguration details cannot be determined by DGMGRL' 1)
rssh=$(bkc 'ssh: connect to host h port 22: Connection refused' 255)
rora=$(bkc $'Connected to "CDB19"\nORA-12514: TNS:listener does not currently know of service' 1)
nocon=$(bkc 'ORA-16532: Oracle Data Guard broker configuration does not exist' 1)
rmode=$(bkc $'Connected to "CDB19"\nORA-16532: Oracle Data Guard broker configuration does not exist' 1 chk_brk_mode)
rfsfo=$(bkc $'Connected to "CDB19"\nORA-16532: Oracle Data Guard broker configuration does not exist' 1 chk_brk_fsfo)
if [ "$r16532" = 1 ] && [ "$rssh" = 2 ] && [ "$rora" = 2 ] && [ "$nocon" = 2 ] && [ "$rmode" = 1 ] && [ "$rfsfo" = 1 ]; then ok "broker checks: ORA-16532 after Connected is todo; ssh failure, another ORA error or no Connected line is blocked"; else bad "broker check: 16532 [$r16532] ssh [$rssh] other ORA [$rora] no Connected [$nocon] mode [$rmode] fsfo [$rfsfo]"; fi

# --- 6. what is never in the scripts that run on a VM ---------------------------------------------------
if grep -nE '^[^#]*export[^#]*\bPW\b' "$here"/files/*.sh; then bad "a VM script exports PW"; else ok "no VM script exports PW"; fi
if grep -nE 'hostname -f' "$here/files/mkstby.sh"; then bad "mkstby.sh uses hostname -f"; else ok "mkstby.sh names the standby host from the config"; fi

if [ "$fails" -ne 0 ]; then echo "test-build: $fails failed"; exit 1; fi
echo "test-build: all passed"
