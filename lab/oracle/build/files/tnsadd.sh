#!/bin/bash
# Adds the four Data Guard aliases to $TNS_ADMIN/tnsnames.ora when missing.
# Ported from tnsadd.sh of the owner's runbook (step 8); host names and port
# are filled in by build.sh. DBCA and netca rewrite tnsnames.ora, so this runs
# after the last DBCA. No set -u (see primprep.sh).
export ORACLE_BASE=/u01/app/oracle TNS_ADMIN=/u01/app/oracle/network/admin
F=$TNS_ADMIN/tnsnames.ora
mkdir -p "$TNS_ADMIN"; touch "$F"
[ -f "$F.pre-dg" ] || cp -p "$F" "$F.pre-dg"
add() { # alias host service
  if grep -qiE "^$1[[:space:]]*=" "$F"; then echo "exists: $1"; return; fi
  cat >> "$F" <<E

$1 =
  (DESCRIPTION =
    (ADDRESS = (PROTOCOL = TCP)(HOST = $2)(PORT = @PORT@))
    (CONNECT_DATA =
      (SERVER = DEDICATED)
      (SERVICE_NAME = $3)
    )
  )
E
  echo "added: $1"
}
add @PRIMARY_SID@ @PRIMARY_FQDN@ @PRIMARY_SID@
add @PRIMARY2_SID@ @PRIMARY_FQDN@ @PRIMARY2_SID@
add @STANDBY_SID@ @STANDBY_FQDN@ @STANDBY_SID@
add @STANDBY2_SID@ @STANDBY_FQDN@ @STANDBY2_SID@
if [ ! -f "$TNS_ADMIN/sqlnet.ora" ]; then
  printf 'NAMES.DIRECTORY_PATH= (TNSNAMES, EZCONNECT)\n' > "$TNS_ADMIN/sqlnet.ora"
  echo "sqlnet.ora created"
fi
chmod 640 "$F"
