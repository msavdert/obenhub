#!/usr/bin/env bash
# Scenario filesystem-inodes: on one replica, an ext4 filesystem of 64 MiB made with few inodes (mkfs.ext4 -N 2048) in a file of its own, mounted at /mnt/obenhub-fault, is filled with empty files until no inode is left (lib-filesystem.sh: never / and nothing of PostgreSQL, so this proves the signal and not the outage). Creating one more file then fails with "No space left on device" although df shows space, which the run asserts. Expect HostFilesystemInodesLow (critical tier: it fires at once) for that node and nothing else. Inject first clears a leftover on every node; revert unmounts, deletes and checks; the unit obenhub-fsloop does the same for a run that died.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-filesystem.sh"

EXPECT=()
VICTIM=""
EXTRA_JSON=null

# df_facts NODE: inodes available, bytes available and used of the test filesystem
df_facts() { rn "$1" df --output=iavail,avail,used -B1 "$FS_MNT" | awk 'NR==2 {print $1, $2, $3}'; }

inject() {
  local created iavail avail used
  fs_clear_all || { log "refusing: could not clear a leftover $FS_UNIT unit, $FS_IMG or $FS_MNT"; return 1; }
  VICTIM=$(first_replica)
  [ -n "$VICTIM" ] || return 1
  fs_room "$VICTIM" 64 || { log "refusing: no room in /var/tmp on $VICTIM"; return 1; }
  EXPECT=("HostFilesystemInodesLow:$VICTIM")
  fs_guard "$VICTIM" || return 1
  fs_make "$VICTIM" 64 defaults mkfs.ext4 -q -F -N 2048 || return 1
  log "creating empty files on $FS_MNT of $VICTIM until no inode is left"
  # "true" and not ":": a failed redirection of a special built-in ends the shell
  # shellcheck disable=SC2016
  created=$(rn "$VICTIM" sh -c 'i=0; while [ "$i" -lt 20000 ] && true 2>/dev/null >"$1/f$i"; do i=$((i + 1)); done; echo "$i"' sh "$FS_MNT") || return 1
  [[ $created =~ ^[0-9]+$ ]] || return 1
  read -r iavail avail used < <(df_facts "$VICTIM")
  [ "${iavail:-}" = 0 ] || { log "refusing: $created files created but ${iavail:-unknown} inodes are left"; return 1; }
  # the space is not the cause: more than half of it is free
  [ "$avail" -gt "$used" ] || { log "refusing: the space is short too ($avail bytes available, $used used)"; return 1; }
  fs_cannot_create "$VICTIM" "No space left on device" || { FAILS+=("creating a file does not fail with 'No space left on device'"); return 1; }
  EXTRA_JSON=$(jq -n -c --arg v "$VICTIM" --argjson f "$created" --argjson a "$avail" --argjson u "$used" \
    '{victim: $v, files_created: $f, bytes_available: $a, bytes_used: $u}')
  log "$created files, no inode left, $avail bytes available"
}
after_detect() {
  [ "$(psql_n "$VICTIM" -c 'SELECT 1')" = 1 ] || { FAILS+=("PostgreSQL on $VICTIM not answering"); return 1; }
  log "PostgreSQL on $VICTIM answers"
}
revert() { fs_revert; }
run_scenario filesystem-inodes
