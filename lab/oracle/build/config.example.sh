# Copy to config.sh (untracked, gitignored) and edit. Sourced by build.sh after
# lab/oracle/pair.sh, which names the hosts, the first pair's SIDs and the
# domain; this file adds what only the build needs. The tracked values are the
# ones of the lab the README describes.
# shellcheck shell=bash disable=SC2034

# Addresses of the three VMs: they go into /etc/hosts and the cloud-init hosts
# template of every VM (the VMs have static addresses from the Proxmox clones).
PRIMARY_IP=10.0.0.12
STANDBY_IP=10.0.0.14
OBSERVER_IP=10.0.0.15

# The second pair and the 26ai database. The observer script, the wallet and
# the Oracle Net aliases name these literally, so change them there too.
PRIMARY_PDB=PDB19
PRIMARY2_SID=CDB19B
PRIMARY2_PDB=PDB19B
STANDBY2_SID=CDB19B_STBY
CDB26_SID=CDB26
CDB26_PDB=PDB26

# DBCA total memory in MB per database, the fast recovery area (MB, on /u02/fra),
# and the processes parameter the lab runs with. DBCA is not told about it; the
# build checks it after DBCA and, when it differs, sets it in the spfile and
# restarts the instance (not while fast-start failover is enabled for it). The
# live lab got 320 from DBCA's own default (assumption: the same on a rebuild).
MEM_PRIMARY=3072
MEM_PRIMARY2=2048
MEM_CDB26=3072
FRA_SIZE_MB=20480
DB_PROCESSES=320
# Longest wait for one DBCA run, minutes (the runbook measured 12 to 63).
DBCA_MAX_MIN=120

# One 19c home on every VM, one 26ai home on the primary VM. RU19 and RU26 are
# the versions `sqlplus -V` must report; PATCH19 and PATCH26 are the AutoUpgrade
# `patch=` values (pinned, so the staged media are the ones it resolves).
HOME19=/u01/app/oracle/product/19.0.0/dbhome_1
HOME26=/u01/app/oracle/product/26.0.0/dbhome_1
RU19=19.33
RU26=23.26.3
PATCH19=RECOMMENDED:19.33
PATCH26=RECOMMENDED:23.26.3

# Installation media, staged on this box (no My Oracle Support access in the
# build): one directory per home with the gold image, patches_info.json, the
# patches it lists and autoupgrade.jar, and remote.sha256 (sha256sum format,
# paths relative to MEDIA_DIR) next to them. They are copied to
# /u01/stage/software/<set> on each VM. Never commit them.
MEDIA_DIR=/home/agent/oracle-media
MEDIA_SET19=db1933
MEDIA_SET26=db26

# The 1Password reference of the database admin password (SYS, SYSTEM, PDB
# admin and the observer wallet): item obenhub-oracle-dba, field password, in the
# vault dotfiles that this box's service account reads. The value must be 16 or
# more characters of letters, digits, _ and #, a letter first (it passes through
# printf, stdin and RMAN connect strings unquoted). Resolved on this box with
# `op read`; it goes to the VMs on stdin only. The build stops (plan: BLOCKED)
# until the reference resolves.
OP_DBA_PW_REF='op://dotfiles/obenhub-oracle-dba/password'

# Data disks (blank) and the ephemeral port range workaround of the Hetzner
# network (outbound source ports below 32768 hang).
# By Proxmox disk slot, not sdX: the kernel's sdX order changes between boots (seen on the
# first reboot of a clone, where the 120 GB scsi1 disk came up as sda and the root disk as sdb).
DATA_DISK_U01=/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi1
DATA_DISK_U02=/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi2
PORT_RANGE='32768 60999'
