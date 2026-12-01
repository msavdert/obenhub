#!/usr/bin/env bash
# Build the Oracle lab of lab/oracle/README.md from three blank Oracle Linux 9
# VMs (fresh clones of the cloud-init template: user opc with passwordless
# sudo, static IP, blank disks scsi1 and scsi2, the observer only scsi1), from this box
# over ssh. It ends where scripts/provision.sh starts.
#
# Usage: build.sh <phase|all> [--plan]
#   phases, in order: host media homes listener dbca dgprep standby broker
#   observer autostart
#
# Every phase looks at the live state first and does only what is missing. A run
# cut between or inside steps resumes by running it again, except: a failed or
# killed DBCA, a half-made LVM setup and a half-installed home are BLOCKED and
# need manual cleanup (the message says what), and so does any probe that gets
# no answer or an empty one. State is read from the
# system (mounts, rpm, oratab and pmon, dgmgrl, systemctl), never from marker
# files. --plan changes nothing: it prints, per host and step, "done" or "would
# do ..." (or "BLOCKED" where a build would refuse) and exits 1 if anything is
# blocked. The read-only guarantee is structural, see lib.sh: a changing remote
# call stops the program in plan mode.
#
# Sources: the owner's runbooks "Oracle Database - 19c Host Preparation on
# Oracle Linux 9", "19c Installation ... via AutoUpgrade", "26ai Installation
# ... via AutoUpgrade", "Oracle AutoUpgrade - Download and Create Oracle Home"
# and "Oracle Data Guard - 19c Lab with Broker FSFO and Observer" (the scripts
# in files/ are the ones of the last, see their headers). The runbooks say they
# were reconstructed and not replayed: the live lab is the reference where they
# differ.
# Config: lab/oracle/pair.sh and build/config.sh (copies of the .example files).
# The database admin password is read on this box with op read and goes to a VM
# on the stdin of ssh and nowhere else: not in argv, not in an environment
# variable, not in a file or a log (on the VM it lives in a shell variable of
# the script that reads it and flows into pipes).
# shellcheck disable=SC2029  # remote command lines are built here on purpose
set -Eeuo pipefail

bdir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
dir="$(cd "$bdir/.." && pwd)"
# shellcheck source=/dev/null
. "$dir/../pgha/lab-config.sh"
# PAIR_FILE and BUILD_CONFIG exist for lab/oracle/build/test-build.sh
lab_config "${PAIR_FILE:-$dir/pair.sh}"
lab_config "${BUILD_CONFIG:-$bdir/config.sh}"

PHASES=(host media homes listener dbca dgprep standby broker observer autostart)
usage() { echo "usage: build.sh <${PHASES[*]}|all> [--plan]" >&2; exit 2; }

phase=""
PLAN=0
for a in "$@"; do
  case $a in
    --plan) PLAN=1 ;;
    -*) usage ;;
    *) [ -z "$phase" ] || usage; phase=$a ;;
  esac
done
[ -n "$phase" ] || usage
if [ "$phase" != all ]; then
  ok=0
  for p in "${PHASES[@]}"; do [ "$p" = "$phase" ] && ok=1; done
  [ "$ok" = 1 ] || usage
fi

# shellcheck source=lab/oracle/build/lib.sh
. "$bdir/lib.sh"
trap 'echo "build: failed at line $LINENO (rerun the same command to resume)" >&2' ERR

AU=$PRIMARY_HOST
SB=$STANDBY_HOST
OB=$OBSERVER_HOST
# one line per database of the primary VM: SID PDB MEMORY VERSION
DBS=("$PRIMARY_SID $PRIMARY_PDB $MEM_PRIMARY 19" "$PRIMARY2_SID $PRIMARY2_PDB $MEM_PRIMARY2 19" "$CDB26_SID $CDB26_PDB $MEM_CDB26 26")
# the two Data Guard pairs: primary standby
PAIRS=("$PRIMARY_SID $STANDBY_SID" "$PRIMARY2_SID $STANDBY2_SID")
DB_ADMIN_PASSWORD_NEEDED="dbca standby observer"

BASE_PKGS="qemu-guest-agent tmux vim-enhanced bash-completion"
PKGS19="oracle-database-preinstall-19c java-11-openjdk-headless gcc make binutils perl glibc-devel libaio-devel libxcrypt-compat unzip zip tar wget curl sysstat chrony policycoreutils-python-utils"
PKGS26="oracle-ai-database-preinstall-26ai"

has_db() { [ "$1" = "$AU" ]; }
ensure_scripts_dir() { rxc "$1" root "install -d -o oracle -g oinstall -m 750 /home/oracle/scripts" </dev/null; }

# ==============================================================================
# host
# ==============================================================================
chk_hostname() {
  local have
  have=$(rqc "$1" opc hostname) || { WHY="cannot read the host name of $1"; return 2; }
  [ "$have" = "$(fqdn_of "$1")" ] && return 0
  WHY="host name is $have, want $(fqdn_of "$1")"
  return 1
}
app_hostname() { rxc "$1" root "hostnamectl set-hostname $(fqdn_of "$1")" </dev/null; }

# the three name lines, for /etc/hosts and for the cloud-init template (where
# the VM's own name is the jinja pair {{fqdn}} {{hostname}})
hosts_lines() {
  local h
  for h in $(all_hosts); do echo "$(ip_of "$h") $(fqdn_of "$h") $h"; done
}
tmpl_lines() {
  local h
  for h in $(all_hosts); do
    if [ "$h" = "$1" ]; then echo "$(ip_of "$h") {{fqdn}} {{hostname}}"; else echo "$(ip_of "$h") $(fqdn_of "$h") $h"; fi
  done
}
chk_hosts() {
  local out
  out=$(rqs "$1" root "$(hosts_lines)" "$(tmpl_lines "$1")" "$1" <<'EOS'
hl=$1 tl=$2 own=$3
check() { # file lines
  [ -f "$1" ] || return 0
  while IFS= read -r l; do
    grep -qxF "$l" "$1" || { echo "$1 lacks: $l"; exit 0; }
  done <<<"$2"
  if grep -vE '^[[:space:]]*#' "$1" | grep -E '^(127\.0\.0\.1|::1)[[:space:]]' | grep -qE "(^|[[:space:]])($own|[{][{]fqdn[}][}])([[:space:]]|\$)"; then
    echo "$1 maps the host name to loopback"; exit 0
  fi
}
check /etc/hosts "$hl"
check /etc/cloud/templates/hosts.redhat.tmpl "$tl"
echo ok
EOS
  ) || { WHY="cannot inspect the hosts files on $1 (ssh or sudo failed)"; return 2; }
  [ "$out" = ok ] && return 0
  [ -n "$out" ] || { WHY="hosts check returned nothing (no marker)"; return 2; }
  WHY=$out
  return 1
}
app_hosts() {
  local names
  names=$(all_hosts | tr ' ' '|')
  rxs "$1" root "$(hosts_lines)" "$(tmpl_lines "$1")" "$names" <<'EOS'
set -e
fix() { # file lines pattern: replace the lines naming the three VMs by the wanted ones
  L=$2 P=$3 awk '/^[[:space:]]*#/ {print; next}
    $0 ~ ENVIRON["P"] { if (!d) { print ENVIRON["L"]; d = 1 } next }
    { print }
    END { if (!d) print ENVIRON["L"] }' "$1" > "$1.new"
  cat "$1.new" > "$1"
  rm -f "$1.new"
}
fix /etc/hosts "$1" "$3"
[ -f /etc/cloud/templates/hosts.redhat.tmpl ] && fix /etc/cloud/templates/hosts.redhat.tmpl "$2" "$3|[{][{]fqdn[}][}]"
exit 0
EOS
}

pkg_list() { if has_db "$1"; then echo "$BASE_PKGS $PKGS19 $PKGS26"; else echo "$BASE_PKGS $PKGS19"; fi; }
chk_pkgs() {
  local miss
  # shellcheck disable=SC2046,SC2086
  miss=$(rqs "$1" opc $(pkg_list "$1") <<'EOS'
printf 'MISSING:'
for p in "$@"; do rpm -q "$p" >/dev/null 2>&1 || printf '%s ' "$p"; done
echo
echo END
EOS
  ) || { WHY="cannot query rpm on $1 (ssh failed)"; return 2; }
  case $miss in
    "MISSING:"$'\n'END) return 0 ;;
    MISSING:*END) WHY="packages missing: $(head -n 1 <<<"${miss#MISSING:}")"; return 1 ;;
    *) WHY="rpm query on $1 returned no END marker"; return 2 ;;
  esac
}
kernel_stale() { # 0 when a newer kernel than the running one is installed
  rqs "$1" opc <<'EOS'
run=$(uname -r)
new=$(rpm -q kernel-uek-core --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' 2>/dev/null | sort -V | tail -1)
[ -n "$new" ] && [ "$new" != "$run" ]
EOS
}
app_pkgs() {
  local h=$1
  # the first run on a blank clone: update, then the packages; reboot when the update brought a kernel
  yn "$h" opc 'rpm -q oracle-database-preinstall-19c >/dev/null 2>&1' || die "cannot probe rpm on $h (ssh or sudo failed)"
  if [ "$YN" = no ]; then
    say "$h" "dnf update (a few minutes)"
    rxc "$h" root 'dnf -y update' </dev/null >/dev/null
    rxc "$h" root "dnf -y install $BASE_PKGS" </dev/null >/dev/null
    if kernel_stale "$h"; then reboot_host "$h"; fi
  fi
  say "$h" "dnf install of the Oracle packages"
  # shellcheck disable=SC2086
  rxc "$h" root "dnf -y install $(pkg_list "$h")" </dev/null >/dev/null
}

PORTFILE=/etc/sysctl.d/99-zz-lab-portrange.conf
chk_portrange() {
  local out
  out=$(rqs "$1" root "$PORT_RANGE" "$PORTFILE" <<'EOS'
want=$1 f=$2
grep -qxF "net.ipv4.ip_local_port_range = $want" "$f" 2>/dev/null || { echo "$f is missing or differs"; exit 0; }
# /etc/sysctl.conf is applied after every sysctl.d file: an active line there wins at the next reload
if grep -qE '^[[:space:]]*net\.ipv4\.ip_local_port_range[[:space:]]*=' /etc/sysctl.conf 2>/dev/null; then echo "/etc/sysctl.conf sets ip_local_port_range"; exit 0; fi
[ "$(sysctl -n net.ipv4.ip_local_port_range | awk '{print $1" "$2}')" = "$want" ] || { echo "ip_local_port_range is $(sysctl -n net.ipv4.ip_local_port_range)"; exit 0; }
echo ok
EOS
  ) || { WHY="cannot read the port range on $1"; return 2; }
  [ "$out" = ok ] && return 0
  [ -n "$out" ] || { WHY="port range check returned nothing (no marker)"; return 2; }
  WHY=$out
  return 1
}
app_portrange() {
  rxs "$1" root "$PORT_RANGE" "$PORTFILE" <<'EOS'
{
  echo "# Lab: upstream drops SNATed TCP with source port <32768; keep ephemeral range above it (deviates from Oracle 9000-65500)"
  echo "net.ipv4.ip_local_port_range = $1"
} > "$2"
# the preinstall rpms also write 9000 65535 into /etc/sysctl.conf, which sysctl --system applies
# after every sysctl.d file: comment that line out (the check reads that file too)
sed -i --follow-symlinks -E 's/^([[:space:]]*net\.ipv4\.ip_local_port_range[[:space:]]*=.*)$/# lab: overridden by 99-zz-lab-portrange.conf: \1/' /etc/sysctl.conf
sysctl --system >/dev/null
EOS
}

disks_of() { if has_db "$1" || [ "$1" = "$SB" ]; then echo "u01 u02"; else echo "u01"; fi; }
D_DEV="" D_VG="" D_LV="" D_MNT=""
disk_select() { # u01|u02
  D_MNT=/$1 D_VG=vg_$1 D_LV=lv_$1
  if [ "$1" = u01 ]; then D_DEV=$DATA_DISK_U01; else D_DEV=$DATA_DISK_U02; fi
}
# disk_state HOST: done | todo | block REASON. Fails closed: a disk with a
# partition, a signature or a PV, a mounted /u01 or /u02 or an existing volume
# group of that name is never touched.
disk_state() {
  rqs "$1" root "$D_DEV" "$D_VG" "$D_LV" "$D_MNT" <<'EOS'
# the configured path may be a /dev/disk/by-id link: compare and probe the kernel name it points to
dev=$(readlink -f "$1") vg=$2 lv=$3 mnt=$4
if findmnt -n "$mnt" >/dev/null 2>&1; then
  src=$(findmnt -n -o SOURCE "$mnt")
  if [ "$src" = "/dev/mapper/$vg-$lv" ] && grep -qE "^UUID=[^ ]+ +$mnt +xfs" /etc/fstab; then echo done
  else echo "block $mnt is mounted from $src (or has no UUID line in fstab), not from $vg/$lv"; fi
  exit 0
fi
[ -b "$dev" ] || { echo "block $1 (resolves to [$dev]) is not a block device"; exit 0; }
[ "$(lsblk -nro NAME "$dev" | wc -l)" = 1 ] || { echo "block $dev has partitions or holders"; exit 0; }
[ -z "$(lsblk -nro FSTYPE "$dev")" ] || { echo "block $dev carries a filesystem signature"; exit 0; }
[ -z "$(wipefs -n "$dev" 2>/dev/null)" ] || { echo "block $dev carries a signature (wipefs -n)"; exit 0; }
pvs --noheadings -o pv_name 2>/dev/null | grep -qw "$dev" && { echo "block $dev is a physical volume"; exit 0; }
vgs --noheadings -o vg_name 2>/dev/null | grep -qw "$vg" && { echo "block volume group $vg exists"; exit 0; }
grep -qE "[[:space:]]$mnt[[:space:]]" /etc/fstab && { echo "block fstab names $mnt but it is not mounted"; exit 0; }
echo todo
EOS
}
chk_disk() {
  local s
  s=$(disk_state "$1")
  case $s in
    done) return 0 ;;
    todo) WHY="$D_DEV is blank: LVM $D_VG/$D_LV, xfs, mount $D_MNT"; return 1 ;;
    *) WHY=${s#block }; return 2 ;;
  esac
}
app_disk() {
  [ "$(disk_state "$1")" = todo ] || die "the disk guard of $D_DEV changed under us"
  rxs "$1" root "$D_DEV" "$D_VG" "$D_LV" "$D_MNT" <<'EOS'
set -e
dev=$(readlink -f "$1") vg=$2 lv=$3 mnt=$4
pvcreate -y "$dev"
vgcreate "$vg" "$dev"
lvcreate -y -n "$lv" -l 100%FREE "$vg"
mkfs.xfs "/dev/$vg/$lv"
mkdir -p "$mnt"
echo "UUID=$(blkid -s UUID -o value "/dev/$vg/$lv") $mnt xfs defaults,noatime 0 0" >> /etc/fstab
systemctl daemon-reload
mount "$mnt"
restorecon -R "$mnt"
EOS
}

# The OL9 template's vg_main sits on a partition sized for a 37 GB disk. A clone with a bigger
# root disk gets the partition and the PV grown to the disk's end (root_grow, before swap), and
# whatever swap leaves free goes to lv_root (root_fill, after swap); lv_root takes all of it.
# Shared by both and by swap_state's plan: rootpv reads the PV of vg_main, its disk, partition
# number, the unpartitioned tail (tail) and the partition-minus-PV gap (psz, pvsz) in bytes. It
# is fail closed: anything unreadable, not numeric, not one PV or not growable calls blk, which
# the caller defines (a state script prints "block ..." and exits 0, an apply script exits 2).
# SYSB and TESTB are overridden by test-build.sh only.
# shellcheck disable=SC2016  # the script runs on the VM
ROOTPV_SH='num() { case $1 in ""|*[!0-9]*) return 1 ;; esac; }
rootpv() {
  local sb=${SYSB:-/sys/class/block} tb=${TESTB:--b} pvs_out b pk st sz o os x
  pvs_out=$(pvs --noheadings -o pv_name -S vg_name=vg_main 2>/dev/null | tr -d " " | sed "/^\$/d") || pvs_out=
  [ -n "$pvs_out" ] || blk "cannot read the PV of vg_main"
  [ "$(printf "%s\n" "$pvs_out" | wc -l)" -eq 1 ] || blk "vg_main has more than one PV: [$(echo $pvs_out)]"
  pv=$pvs_out
  case $pv in /dev/sd?[0-9]*|/dev/vd?[0-9]*|/dev/nvme*p[0-9]*) ;; *) blk "vg_main is not on one disk partition: [$pv]" ;; esac
  b=$(basename "$pv"); pk=$(lsblk -no PKNAME "$pv" 2>/dev/null | head -1)
  [ -n "$pk" ] || blk "cannot find the disk of $pv"
  disk=/dev/$pk
  [ $tb "$disk" ] || blk "$disk is not a block device"
  n=$(cat "$sb/$b/partition" 2>/dev/null) || n=; num "$n" || blk "cannot read the partition number of $pv"
  st=$(cat "$sb/$b/start" 2>/dev/null) || st=; num "$st" || blk "cannot read the start of $pv"
  sz=$(cat "$sb/$b/size" 2>/dev/null) || sz=; num "$sz" || blk "cannot read the size of $pv"
  for x in "$sb/$pk"/*/; do
    [ -e "${x}partition" ] || continue
    [ "$(basename "$x")" = "$b" ] && continue
    os=$(cat "${x}start" 2>/dev/null) || os=; num "$os" || blk "cannot read the start of $(basename "$x")"
    [ "$os" -gt "$st" ] && blk "$(basename "$x") starts after $b, the partition cannot be grown"
  done
  o=$(blockdev --getsize64 "$disk" 2>/dev/null) || o=; num "$o" || blk "cannot read the size of $disk"
  pvsz=$(pvs --noheadings --units b --nosuffix -o pv_size "$pv" 2>/dev/null | tr -d " ") || pvsz=; num "$pvsz" || blk "cannot read the size of the PV $pv"
  tail=$(( o - (st + sz) * 512 )); psz=$(( sz * 512 ))
}'
root_grow_state() {
  rqs "$1" root <<EOS
blk() { echo "block \$*"; exit 0; }
$ROOTPV_SH
rootpv
# 64 MiB of slack: alignment and LVM metadata
if [ "\$tail" -gt 67108864 ]; then echo "todo \$disk has \$((tail / 1048576)) MiB after partition \$n"; exit 0; fi
if [ \$((psz - pvsz)) -gt 67108864 ]; then echo "todo the PV on \$pv is smaller than its partition"; exit 0; fi
echo done
EOS
}
chk_root_grow() {
  local s
  s=$(root_grow_state "$1")
  case $s in
    done) return 0 ;;
    todo*) WHY=${s#todo }; return 1 ;;
    *) WHY=${s#block }; [ -n "$WHY" ] || WHY="no answer from $1"; return 2 ;;
  esac
}
app_root_grow() {
  rxs "$1" root <<EOS
set -e
blk() { echo "block \$*" >&2; exit 2; }
$ROOTPV_SH
rootpv
# growpart exits 1 for NOCHANGE: run it only while the tail is there
if [ "\$tail" -gt 67108864 ]; then growpart "\$disk" "\$n"; fi
pvresize "\$pv"
EOS
}
# done = no free space left in vg_main and the mounted / as big as lv_root (1 GiB of slack for
# the XFS log): lvextend -r cut between the lv and the filesystem leaves vg_free 0 and a small /
# shellcheck disable=SC2016
ROOTFILL_SH='num() { case $1 in ""|*[!0-9]*) return 1 ;; esac; }
free=$(vgs --noheadings --units b --nosuffix -o vg_free vg_main 2>/dev/null | tr -d " ") || free=
num "$free" || blk "cannot read vg_free of vg_main"'
root_fill_state() {
  rqs "$1" root <<EOS
blk() { echo "block \$*"; exit 0; }
$ROOTFILL_SH
lvsz=\$(lvs --noheadings --units b --nosuffix -o lv_size vg_main/lv_root 2>/dev/null | tr -d " ") || lvsz=
num "\$lvsz" || blk "cannot read the size of lv_root"
fssz=\$(df -B1 --output=size / 2>/dev/null | tail -n 1 | tr -d " ") || fssz=
num "\$fssz" || blk "cannot read the size of /"
if [ "\$free" -gt 1073741824 ]; then echo "todo vg_main has \$((free / 1048576)) MiB free for lv_root"; exit 0; fi
if [ "\$lvsz" -gt \$((fssz + 1073741824)) ]; then echo "todo / is \$((fssz / 1048576)) MiB, lv_root \$((lvsz / 1048576)) MiB"; exit 0; fi
echo done
EOS
}
chk_root_fill() {
  local s
  s=$(root_fill_state "$1")
  case $s in
    done) return 0 ;;
    todo*) WHY=${s#todo }; return 1 ;;
    *) WHY=${s#block }; [ -n "$WHY" ] || WHY="no answer from $1"; return 2 ;;
  esac
}
app_root_fill() {
  rxs "$1" root <<EOS
set -e
blk() { echo "block \$*" >&2; exit 2; }
$ROOTFILL_SH
# a cut inside lvextend -r leaves vg_free 0 and the filesystem small: only grow it then
if [ "\$free" -gt 1073741824 ]; then lvextend -r -l +100%FREE /dev/vg_main/lv_root; else xfs_growfs /; fi
EOS
}

# swap = RAM rounded up to a GiB, at most 16 GiB (Oracle's rule for 2 to 16 GB of RAM)
swap_state() {
  { printf '%s\n' 'blk() { echo "block $*"; exit 0; }' "$ROOTPV_SH"; cat <<'EOS'; } | rqs "$1" root
gib=$(( ($(awk '/^MemTotal/ {print $2}' /proc/meminfo) + 1048575) / 1048576 ))
[ "$gib" -gt 16 ] && gib=16
want=$((gib * 1073741824))
have=$(lsblk -bnro SIZE /dev/vg_main/lv_swap 2>/dev/null | head -1)
[ -n "$have" ] || { echo "block /dev/vg_main/lv_swap does not exist"; exit 0; }
# a cut after the new swap signature and before the fstab edit leaves the right size and a stale UUID= in fstab
fu=$(awk '$1 !~ /^#/ && $3 == "swap" && $1 ~ /^UUID=/ {sub(/^UUID=/, "", $1); print $1; exit}' /etc/fstab)
cu=$(blkid -s UUID -o value /dev/vg_main/lv_swap 2>/dev/null || true)
if [ "$have" -ge "$want" ]; then
  if [ -n "$fu" ] && [ "$fu" != "$cu" ]; then echo "todo the fstab swap UUID is not the device's $gib"; exit 0; fi
  # an interrupted resize can leave size and UUID right while swap is off, or on at the old
  # signature's size: done needs the device active at (nearly) its full size (KiB in /proc/swaps)
  act=$(awk -v d="$(readlink -f /dev/vg_main/lv_swap)" '$1 == d {print $3 * 1024; exit}' /proc/swaps)
  [ -n "$act" ] || { echo "todo swap on lv_swap is not active $gib"; exit 0; }
  [ "$act" -ge $((have - 16777216)) ] || { echo "todo active swap is smaller than lv_swap $gib"; exit 0; }
  echo done; exit 0
fi
awk '$1 !~ /^#/ && $3 == "swap"' /etc/fstab | grep -q . || { echo "block fstab has no swap line"; exit 0; }
free=$(vgs --noheadings --units b --nosuffix -o vg_free vg_main 2>/dev/null | tr -d ' ') || free=
num "$free" || blk "cannot read vg_free of vg_main"
# root_grow runs first: in a plan, count the space it will add to vg_main, the unpartitioned
# disk tail and the partition-minus-PV gap (a cut between the partition grow and the PV resize)
rootpv
# the same 64 MiB threshold as root_grow: slack it leaves alone is not counted
[ "$tail" -gt 67108864 ] && free=$((free + tail))
[ $((psz - pvsz)) -gt 67108864 ] && free=$((free + psz - pvsz))
[ "$free" -ge $((want - have)) ] || { echo "block vg_main has $((free / 1048576)) MiB free, need $(((want - have) / 1048576))"; exit 0; }
echo "todo swap is $((have / 1073741824)) GiB, RAM wants $gib GiB $gib"
EOS
}
chk_swap() {
  local s
  s=$(swap_state "$1")
  case $s in
    done) return 0 ;;
    todo*) WHY=${s#todo }; WHY=${WHY% *}; return 1 ;;
    *) WHY=${s#block }; return 2 ;;
  esac
}
app_swap() {
  local gib
  gib=$(swap_state "$1" | awk '/^todo/ {print $NF}')
  [ -n "$gib" ] || die "swap guard changed under us"
  rxs "$1" root "$gib" <<'EOS'
set -e
dev=/dev/vg_main/lv_swap
# swapoff only when the device is active (a rerun after a cut finds it off)
if grep -q "^$(readlink -f $dev) " /proc/swaps; then swapoff $dev; fi
# lvextend only when it is smaller (a rerun after a cut finds it at size)
[ "$(lsblk -bnro SIZE $dev | head -1)" -ge $(($1 * 1073741824)) ] || lvextend -L "${1}G" $dev
mkswap /dev/vg_main/lv_swap
# a UUID= swap line in fstab goes stale with mkswap: write the new UUID
uuid=$(blkid -s UUID -o value /dev/vg_main/lv_swap)
sed -i -E "s#^UUID=[^[:space:]]+([[:space:]]+[^[:space:]]+[[:space:]]+swap([[:space:]]|\$))#UUID=$uuid\1#" /etc/fstab
systemctl daemon-reload
swapon -a
EOS
}

dir_specs() { # path:mode
  cat <<EOF
/u01:775
/u01/app:775
/u01/app/oracle:775
/u01/app/oracle/product:775
/u01/app/oracle/product/19.0.0:775
/u01/app/oracle/network:775
/u01/app/oracle/network/admin:775
/u01/app/oraInventory:770
/u01/stage:775
/u01/stage/autoupgrade:775
/u01/stage/software:775
/u01/stage/logs:775
/u01/tmp:775
EOF
  if has_db "$1"; then echo "/u01/app/oracle/product/26.0.0:775"; fi
  if [ "$1" != "$OB" ]; then printf '/u02:775\n/u02/oradata:775\n/u02/fra:775\n'; fi
}
chk_dirs() {
  local out
  # shellcheck disable=SC2046
  out=$(rqs "$1" root $(dir_specs "$1") <<'EOS'
id oracle >/dev/null 2>&1 || { echo "the oracle user does not exist yet"; exit 0; }
for s in "$@"; do
  p=${s%:*} m=${s##*:}
  [ -d "$p" ] || { echo "$p is missing"; exit 0; }
  [ "$(stat -c %U:%G "$p")" = oracle:oinstall ] || { echo "$p is $(stat -c %U:%G "$p"), want oracle:oinstall"; exit 0; }
  # the mode is checked where it matters (the inventory); the live lab has 755 on /u01 and /u02
  [ "$m" != 770 ] || [ "$(stat -c %a "$p")" = 770 ] || { echo "$p is mode $(stat -c %a "$p"), want 770"; exit 0; }
done
for p in /u01 /u02; do
  [ -d "$p" ] && stat -c %C "$p" | grep -q unlabeled_t && { echo "$p is unlabeled_t (restorecon)"; exit 0; }
done
echo ok
EOS
  ) || { WHY="cannot inspect the directories on $1"; return 2; }
  [ "$out" = ok ] && return 0
  [ -n "$out" ] || { WHY="directory check returned nothing (no marker)"; return 2; }
  WHY=$out
  return 1
}
app_dirs() {
  # shellcheck disable=SC2046
  rxs "$1" root $(dir_specs "$1") <<'EOS'
set -e
for s in "$@"; do
  p=${s%:*} m=${s##*:}
  if [ -d "$p" ]; then chown oracle:oinstall "$p"; [ "$m" != 770 ] || chmod 770 "$p"; else install -d -o oracle -g oinstall -m "$m" "$p"; fi
done
for p in /u01 /u02; do
  [ -d "$p" ] && stat -c %C "$p" | grep -q unlabeled_t && restorecon -R "$p"
done
exit 0
EOS
}

chk_sshkeys() {
  yn "$1" root 'test -s /home/oracle/.ssh/authorized_keys' || { WHY="cannot probe $1"; return 2; }
  [ "$YN" = yes ] && return 0
  WHY="/home/oracle/.ssh/authorized_keys is missing"
  return 1
}
app_sshkeys() {
  rxc "$1" root 'install -d -m 700 -o oracle -g oinstall /home/oracle/.ssh && install -m 600 -o oracle -g oinstall /home/opc/.ssh/authorized_keys /home/oracle/.ssh/authorized_keys' </dev/null
}

chk_profile() {
  yn "$1" root "grep -q '^export ORACLE_BASE=/u01/app/oracle' /home/oracle/.bash_profile 2>/dev/null && grep -q '^export TNS_ADMIN=' /home/oracle/.bash_profile && grep -q '^export ORAENV_ASK=YES' /home/oracle/.bash_profile" || { WHY="cannot probe $1"; return 2; }
  [ "$YN" = yes ] && return 0
  WHY="the Oracle exports are missing in /home/oracle/.bash_profile"
  return 1
}
app_profile() {
  rxs "$1" oracle <<'EOS'
cat >> ~/.bash_profile <<'E'

# Oracle: shared settings; per-database settings come from ". oraenv"
export ORACLE_BASE=/u01/app/oracle
export TNS_ADMIN=$ORACLE_BASE/network/admin
export ORAENV_ASK=YES
E
EOS
}

chk_firewall() {
  local out
  out=$(rqs "$1" root "$LISTENER_PORT" <<'EOS'
rpm -q firewalld >/dev/null 2>&1 || { echo "firewalld is not installed"; exit 0; }
firewall-cmd --state >/dev/null 2>&1 || { echo "firewalld is not running"; exit 0; }
firewall-cmd --permanent --query-port="$1/tcp" >/dev/null 2>&1 && firewall-cmd --query-port="$1/tcp" >/dev/null 2>&1 && { echo ok; exit 0; }
echo "port $1/tcp is not open"
EOS
  ) || { WHY="cannot inspect firewalld on $1"; return 2; }
  [ "$out" = ok ] && return 0
  [ -n "$out" ] || { WHY="firewall check returned nothing (no marker)"; return 2; }
  WHY=$out
  return 1
}
app_firewall() {
  rxs "$1" root "$LISTENER_PORT" <<'EOS'
set -e
rpm -q firewalld >/dev/null 2>&1 || dnf -y install firewalld
systemctl enable --now firewalld
firewall-cmd --permanent --add-port="$1/tcp"
firewall-cmd --reload
EOS
}

phase_host() {
  local h d
  for h in $(all_hosts); do
    step "$h" "host name" chk_hostname app_hostname
    step "$h" "name resolution" chk_hosts app_hosts
    step "$h" "packages" chk_pkgs app_pkgs
    # after every preinstall rpm: it sets 9000 65500 unless it finds our value
    step "$h" "ip_local_port_range" chk_portrange app_portrange
    for d in $(disks_of "$h"); do
      disk_select "$d"
      step "$h" "disk /$d" chk_disk app_disk
    done
    step "$h" "root disk grown" chk_root_grow app_root_grow
    step "$h" "swap" chk_swap app_swap
    step "$h" "lv_root fills vg_main" chk_root_fill app_root_fill
    step "$h" "directories" chk_dirs app_dirs
    step "$h" "oracle ssh key" chk_sshkeys app_sshkeys
    step "$h" "oracle profile" chk_profile app_profile
    if [ "$h" != "$OB" ]; then step "$h" "firewall $LISTENER_PORT/tcp" chk_firewall app_firewall; fi
  done
}

# ==============================================================================
# media
# ==============================================================================
MEDIA_VERIFIED=0
media_sets_of() { if has_db "$1"; then echo "$MEDIA_SET19 $MEDIA_SET26"; else echo "$MEDIA_SET19"; fi; }
M_SET=""
# media_names: the files of $M_SET on this box, one per line
media_names() { local f; for f in "$MEDIA_DIR/$M_SET"/*; do [ -e "$f" ] && basename "$f"; done; return 0; }
# media_sha NAME: its sha256 from remote.sha256 (paths relative to MEDIA_DIR)
media_sha() { awk -v p="$M_SET/$1" '$2 == p {print $1}' "$MEDIA_DIR/remote.sha256"; }
# the sha256 on the VM is compared, not the size: a copy can be cut short or damaged
chk_media() {
  local h=$1 have n exp miss="" names
  [ -d "$MEDIA_DIR/$M_SET" ] || { WHY="$MEDIA_DIR/$M_SET does not exist on this box"; return 2; }
  [ -s "$MEDIA_DIR/remote.sha256" ] || { WHY="$MEDIA_DIR/remote.sha256 is missing"; return 2; }
  names=$(media_names | tr '\n' ' ')
  [ -n "$names" ] || { WHY="$MEDIA_DIR/$M_SET is empty"; return 2; }
  # "; true": a missing file is not an error here, an ssh or sudo failure is
  have=$(rqc "$h" root "cd /u01/stage/software/$M_SET 2>/dev/null && sha256sum -- $names 2>/dev/null; true") || { WHY="cannot read the media on $h (ssh or sudo failed)"; return 2; }
  for n in $names; do
    exp=$(media_sha "$n")
    [ -n "$exp" ] || { WHY="$M_SET/$n is not in remote.sha256"; return 2; }
    grep -qxF "$exp  $n" <<<"$have" || miss="$miss $n"
  done
  [ -z "$miss" ] && return 0
  WHY="$M_SET: missing or with another sha256:$miss"
  return 1
}
app_media() {
  local h=$1 n want got
  if [ "$MEDIA_VERIFIED" = 0 ]; then
    say box "checking $MEDIA_DIR against remote.sha256"
    (cd "$MEDIA_DIR" && sha256sum --quiet -c remote.sha256) || die "the media in $MEDIA_DIR do not match remote.sha256"
    MEDIA_VERIFIED=1
  fi
  grep -q "\"patchFolder\": \"/u01/stage/software/$M_SET\"" "$MEDIA_DIR/$M_SET/patches_info.json" ||
    die "patchFolder in $M_SET/patches_info.json is not /u01/stage/software/$M_SET"
  rxc "$h" oracle "mkdir -p /u01/stage/software/$M_SET" </dev/null
  for n in $(media_names); do
    want=$(media_sha "$n")
    [ -n "$want" ] || die "$M_SET/$n is not in remote.sha256"
    got=$(rqc "$h" root "sha256sum /u01/stage/software/$M_SET/$n 2>/dev/null; true" | cut -d' ' -f1) || die "cannot read $n on $h"
    [ "$got" != "$want" ] || continue
    say "$h" "copying $M_SET/$n ($(du -h "$MEDIA_DIR/$M_SET/$n" | cut -f1))"
    rxc "$h" oracle "cat > /u01/stage/software/$M_SET/$n.part" <"$MEDIA_DIR/$M_SET/$n"
    got=$(rqc "$h" oracle "sha256sum /u01/stage/software/$M_SET/$n.part" | cut -d' ' -f1)
    [ "$got" = "$want" ] || die "sha256 of $n on $h is $got, want $want"
    rxc "$h" oracle "mv /u01/stage/software/$M_SET/$n.part /u01/stage/software/$M_SET/$n" </dev/null
  done
}
phase_media() {
  local h
  for h in $(all_hosts); do
    for M_SET in $(media_sets_of "$h"); do step "$h" "media $M_SET" chk_media app_media; done
  done
}

# ==============================================================================
# homes: AutoUpgrade create_home from the staged gold image (no keystore, no
# download), then the root scripts; one home at a time (a second create_home
# before orainstRoot.sh fails with INS-32035)
# ==============================================================================
H_OH="" H_WANT="" H_NAME="" H_SET="" H_TV="" H_PATCH=""
home_select() { # 19|26
  if [ "$1" = 19 ]; then
    H_OH=$HOME19 H_WANT=$RU19 H_NAME=db19_home H_SET=$MEDIA_SET19 H_TV=19 H_PATCH=$PATCH19
  else
    H_OH=$HOME26 H_WANT=$RU26 H_NAME=db26_home H_SET=$MEDIA_SET26 H_TV=26 H_PATCH=$PATCH26
  fi
}
chk_home() {
  local s
  s=$(rqs "$1" root "$H_OH" "$H_WANT" <<'EOS'
oh=$1 want=$2
[ -e "$oh" ] || { echo todo; exit 0; }
[ -x "$oh/bin/sqlplus" ] || { echo "block $oh exists but has no bin/sqlplus (a half-built home: autoupgrade -clear_recovery_data, remove it, rerun)"; exit 0; }
v=$(ORACLE_HOME=$oh "$oh/bin/sqlplus" -V 2>/dev/null | grep -Eo '[0-9]+(\.[0-9]+){4}' | tail -1)
case $v in "$want".*) echo done ;; *) echo "block $oh is $v, want $want (a build does not patch a home in place)" ;; esac
EOS
  ) || { WHY="cannot inspect $H_OH on $1 (ssh or sudo failed)"; return 2; }
  case $s in
    done) return 0 ;;
    todo) WHY="$H_OH is missing: AutoUpgrade create_home from /u01/stage/software/$H_SET"; return 1 ;;
    "") WHY="$H_OH: the check printed nothing"; return 2 ;;
    *) WHY=${s#block }; return 2 ;;
  esac
}
app_home() {
  local h=$1 cfg=$H_NAME.cfg
  printf '%s\n' \
    "global.global_log_dir=/u01/stage/logs/$H_NAME" \
    "global.folder=/u01/stage/software/$H_SET" \
    "" \
    "home1.target_version=$H_TV" \
    "home1.patch=$H_PATCH" \
    "home1.gold_image=YES" \
    "home1.download=NO" \
    "home1.target_home=$H_OH" \
    "home1.home_settings.edition=EE" \
    "home1.home_settings.oracle_base=/u01/app/oracle" \
    "home1.home_settings.inventory_location=/u01/app/oraInventory" \
    "home1.home_settings.inventory_group=oinstall" \
    "home1.home_settings.read_only=NO" |
    rxpush "$h" oracle:oinstall 644 "/u01/stage/autoupgrade/$cfg"
  say "$h" "AutoUpgrade create_home for $H_OH (3 to 5 minutes)"
  rxc "$h" oracle "set -o pipefail; mkdir -p /u01/stage/logs/$H_NAME; cd /u01/stage/autoupgrade && java -jar /u01/stage/software/$H_SET/autoupgrade.jar -patch -config $cfg -mode create_home -noconsole 2>&1 | tee /u01/stage/logs/create_home_$H_NAME.out | tail -n 12" </dev/null
}
chk_rootsh() {
  local out
  out=$(rqs "$1" root "$H_OH" <<'EOS'
[ -f /etc/oraInst.loc ] || { echo "orainstRoot.sh has not run (no /etc/oraInst.loc)"; exit 0; }
[ "$(stat -c %U "$1/bin/oradism" 2>/dev/null)" = root ] || { echo "root.sh of $1 has not run (bin/oradism is not root-owned)"; exit 0; }
echo ok
EOS
  ) || { WHY="cannot inspect root scripts on $1"; return 2; }
  [ "$out" = ok ] && return 0
  [ -n "$out" ] || { WHY="root script check returned nothing (no marker)"; return 2; }
  WHY=$out
  return 1
}
app_rootsh() {
  # root.sh asks for the local bin directory; Enter takes the default (assumption: not replayed)
  rxs "$1" root "$H_OH" <<'EOS'
set -e
[ -f /etc/oraInst.loc ] || /u01/app/oraInventory/orainstRoot.sh
printf '\n\n\n' | "$1/root.sh"
EOS
}
phase_homes() {
  local h v
  for h in $(all_hosts); do
    for v in 19 26; do
      if [ "$v" = 26 ] && ! has_db "$h"; then continue; fi
      home_select "$v"
      step "$h" "home $H_OH" chk_home app_home
      step "$h" "root scripts $H_OH" chk_rootsh app_rootsh
    done
  done
}

# ==============================================================================
# listener
# ==============================================================================
static_pairs() { # SID=home ... of the static entries of a host; nonzero when /etc/oratab cannot be read
  local sid h sids
  if has_db "$1"; then sids="$PRIMARY_SID $PRIMARY2_SID"; else sids="$STANDBY_SID $STANDBY2_SID"; fi
  for sid in $sids; do
    h=$(oratab_home "$1" "$sid") || return 2
    echo "$sid=${h:-$HOME19}"
  done
}
chk_listener() {
  local out pairs
  pairs=$(static_pairs "$1") || { WHY="cannot read /etc/oratab on $1"; return 2; }
  # shellcheck disable=SC2086
  out=$(rqs "$1" root $pairs <<'EOS'
T=/u01/app/oracle/network/admin
grep -qE '^LISTENER[[:space:]]*=' $T/listener.ora 2>/dev/null || { echo "no listener.ora with LISTENER (netca)"; exit 0; }
for p in "$@"; do
  sid=${p%%=*} oh=${p#*=}
  for g in "$sid" "${sid}_DGMGRL"; do
    grep -qE "GLOBAL_DBNAME *= *$g\) *\(ORACLE_HOME *= *$oh\) *\(SID_NAME *= *$sid\)" $T/listener.ora || { echo "static entry $g ($oh) is missing"; exit 0; }
  done
done
pgrep -u oracle -f 'tnslsnr LISTENER' >/dev/null || { echo "the listener is not running"; exit 0; }
echo ok
EOS
  ) || { WHY="cannot inspect the listener on $1"; return 2; }
  [ "$out" = ok ] && return 0
  [ -n "$out" ] || { WHY="listener check returned nothing (no marker)"; return 2; }
  WHY=$out
  return 1
}
app_listener() {
  local lh pairs
  lh=$(lsnr_home "$1")
  pairs=$(static_pairs "$1") || die "cannot read /etc/oratab on $1"
  # shellcheck disable=SC2086
  rxs "$1" oracle "$lh" $pairs <<'EOS'
export ORACLE_BASE=/u01/app/oracle TNS_ADMIN=/u01/app/oracle/network/admin
lh=$1; shift
export ORACLE_HOME=$lh PATH=$lh/bin:$PATH
T=$TNS_ADMIN
mkdir -p "$T"
if ! grep -qE '^LISTENER[[:space:]]*=' $T/listener.ora 2>/dev/null; then
  netca -silent -responseFile "$lh/assistants/netca/netca.rsp" || exit 1
  grep -qE '^LISTENER[[:space:]]*=' $T/listener.ora || { echo "netca wrote no listener"; exit 1; }
fi
if ! grep -q '^SID_LIST_LISTENER' $T/listener.ora; then
  {
    echo
    echo "# Data Guard static services (broker restarts, RMAN duplicate)."
    echo "SID_LIST_LISTENER ="
    echo "  (SID_LIST ="
    for p in "$@"; do
      sid=${p%%=*} oh=${p#*=}
      for g in "$sid" "${sid}_DGMGRL"; do
        echo "    (SID_DESC = (GLOBAL_DBNAME = $g) (ORACLE_HOME = $oh) (SID_NAME = $sid))"
      done
    done
    echo "  )"
  } >> $T/listener.ora
else
  for p in "$@"; do
    sid=${p%%=*} oh=${p#*=}
    grep -qE "GLOBAL_DBNAME *= *$sid\) *\(ORACLE_HOME *= *$oh\)" $T/listener.ora || { echo "SID_LIST_LISTENER exists without $sid ($oh): edit $T/listener.ora by hand"; exit 1; }
    # the broker needs ${sid}_DGMGRL: add the entry to the existing SID_LIST once
    if ! grep -qE "GLOBAL_DBNAME *= *${sid}_DGMGRL\) *\(ORACLE_HOME *= *$oh\) *\(SID_NAME *= *$sid\)" $T/listener.ora; then
      # only the multi-line form this build writes: a one-line SID_LIST_LISTENER is left to a person
      grep -qE '^SID_LIST_LISTENER[[:space:]]*=[[:space:]]*$' $T/listener.ora || { echo "SID_LIST_LISTENER in $T/listener.ora is not in the multi-line form: add ${sid}_DGMGRL by hand"; exit 1; }
      E="    (SID_DESC = (GLOBAL_DBNAME = ${sid}_DGMGRL) (ORACLE_HOME = $oh) (SID_NAME = $sid))" \
        awk '/^SID_LIST_LISTENER[[:space:]]*=[[:space:]]*$/ { f = 1 }
          { print }
          f && !d && /\(SID_LIST[[:space:]]*=/ { print ENVIRON["E"]; d = 1 }
          END { if (!d) exit 3 }' $T/listener.ora > $T/listener.ora.new || { rm -f $T/listener.ora.new; echo "no (SID_LIST = in $T/listener.ora: edit it by hand"; exit 1; }
      cat $T/listener.ora.new > $T/listener.ora
      rm -f $T/listener.ora.new
    fi
  done
fi
# reload with the lsnrctl of the home the listener runs from (not the database's)
if pgrep -u oracle -f 'tnslsnr LISTENER' >/dev/null; then lsnrctl reload >/dev/null; else lsnrctl start >/dev/null; fi
exit 0
EOS
}
phase_listener() {
  local h
  for h in $AU $SB; do step "$h" "listener from $(lsnr_home "$h")" chk_listener app_listener; done
}

# ==============================================================================
# dbca (primary VM): one database at a time, detached, polled
# ==============================================================================
DB_SID="" DB_PDB="" DB_MEM="" DB_V=""
db_select() { DB_SID=$1 DB_PDB=$2 DB_MEM=$3 DB_V=$4; }
db_home() { if [ "$DB_V" = 26 ]; then echo "$HOME26"; else echo "$HOME19"; fi; }
chk_dbca() {
  local h=$1 oh
  # a DBCA that is still running (a detached run from before) comes first: it may
  # already have written oratab, and it must not be raced
  yn "$h" root "pgrep -u oracle -f '[b]in/dbca' >/dev/null" || { WHY="cannot probe for a running DBCA on $h"; return 2; }
  [ "$YN" = no ] || { WHY="a DBCA is still running on $h (a detached run): wait for it; log /u01/stage/logs/dbca_*.log"; return 2; }
  oh=$(oratab_home "$h" "$DB_SID") || { WHY="cannot read /etc/oratab on $h"; return 2; }
  [ -z "$oh" ] || return 0
  up "$h" "$DB_SID" || { WHY="cannot probe $DB_SID on $h"; return 2; }
  [ "$YN" = no ] || { WHY="instance $DB_SID runs but is not in /etc/oratab (leftover of a killed DBCA?)"; return 2; }
  yn "$h" root "test -n \"\$(ls /u02/oradata/$DB_SID 2>/dev/null)\"" || { WHY="cannot probe /u02/oradata/$DB_SID on $h"; return 2; }
  [ "$YN" = no ] || { WHY="/u02/oradata/$DB_SID has files but $DB_SID is not in /etc/oratab (leftover; dbca -deleteDatabase or remove by hand)"; return 2; }
  WHY="$DB_SID ($DB_PDB, $DB_MEM MB, home $(db_home)) does not exist"
  return 1
}
dbca_finished() { # 0 when DBCA's wrapper wrote its exit code; dies when it vanished
  local r
  r=$(rqc "$1" oracle "cat /u01/stage/logs/dbca_$DB_SID.rc 2>/dev/null || { pgrep -u oracle -f '[b]in/dbca' >/dev/null && echo RUNNING || echo GONE; }") || return 1 # a dropped ssh is retried
  case $r in
    RUNNING) return 1 ;;
    GONE) die "DBCA for $DB_SID is neither running nor finished; see /u01/stage/logs/dbca_$DB_SID.log on $1" ;;
    0) return 0 ;;
    *) die "DBCA for $DB_SID exited $r; $(rqc "$1" oracle "tail -n 15 /u01/stage/logs/dbca_$DB_SID.log")" ;;
  esac
}
app_dbca() {
  local h=$1 oh rc
  oh=$(db_home)
  rqc "$h" oracle "test -x $oh/bin/dbca" || die "$oh/bin/dbca is missing on $h (homes phase)"
  ensure_scripts_dir "$h"
  render dbca-run.sh | rxpush "$h" oracle:oinstall 750 /home/oracle/scripts/dbca-run.sh
  # the guard once more, right before acting (as app_disk does)
  rc=0
  WHY=""
  chk_dbca "$h" || rc=$?
  [ "$rc" = 1 ] || die "the DBCA guard for $DB_SID changed under us (rc $rc: $WHY)"
  say "$h" "DBCA $DB_SID started detached; $DB_PDB, $DB_MEM MB (12 to 63 minutes, never wrapped in timeout)"
  pw_stdin | rxc "$h" oracle "bash /home/oracle/scripts/dbca-run.sh $DB_SID $DB_PDB $DB_MEM $oh $FRA_SIZE_MB"
  wait_for "$DBCA_MAX_MIN" 30 "DBCA $DB_SID" dbca_finished "$h"
  [ -n "$(oratab_home "$h" "$DB_SID")" ] || die "DBCA finished but $DB_SID is not in /etc/oratab"
}
# Order matters on a resume: nothing is reported done while it could not be
# verified, and the oratab flag Y (autostart) is set last, after the rest worked.
chk_dbpost() {
  local h=$1 oh flag m procs
  oh=$(oratab_home "$h" "$DB_SID") || { WHY="cannot read /etc/oratab on $h"; return 2; }
  [ -n "$oh" ] || { WHY="$DB_SID is not created yet"; return 1; }
  up "$h" "$DB_SID" || { WHY="cannot probe $DB_SID on $h"; return 2; }
  [ "$YN" = yes ] || { WHY="instance $DB_SID is down: start it, open and save the PDB state, check processes, then flag Y"; return 1; }
  sq "$h" "$DB_SID" "$oh" <<SQL || { WHY="sqlplus did not run on $h"; return 2; }
set pages 0 feed off head off
select 'LOG='||log_mode from v\$database;
select 'FSFO='||fs_failover_status from v\$database;
select 'SAVED='||count(*) from dba_pdb_saved_states where con_name='$DB_PDB';
select 'PROC='||value from v\$parameter where name='processes';
SQL
  for m in LOG FSFO SAVED PROC; do
    grep -q "^$m=" <<<"$SQ" || { WHY="the query on $DB_SID returned no $m: $(head -c 200 <<<"$SQ")"; return 2; }
  done
  grep -q '^LOG=ARCHIVELOG' <<<"$SQ" || { WHY="$DB_SID is not in ARCHIVELOG mode"; return 2; }
  grep -q '^SAVED=[1-9]' <<<"$SQ" || { WHY="$DB_PDB has no saved state (opens with the CDB)"; return 1; }
  procs=$(sed -n 's/^PROC=//p' <<<"$SQ")
  if [ "$procs" != "$DB_PROCESSES" ]; then
    if ! grep -q '^FSFO=DISABLED' <<<"$SQ"; then
      WHY="processes is $procs, want $DB_PROCESSES, but fast-start failover is enabled for $DB_SID: a restart is not done by the build; change it by hand in a window"
      return 2
    fi
    WHY="processes is $procs, want $DB_PROCESSES (set and restart)"
    return 1
  fi
  flag=$(rqc "$h" opc "awk -F: -v s='$DB_SID' '\$1==s {print \$3}' /etc/oratab") || { WHY="cannot read /etc/oratab on $h"; return 2; }
  [ "$flag" = Y ] || { WHY="oratab flag of $DB_SID is $flag, want Y (autostart)"; return 1; }
  return 0
}
app_dbpost() {
  local h=$1 oh
  oh=$(oratab_home "$h" "$DB_SID") || die "cannot read /etc/oratab on $h"
  [ -n "$oh" ] || die "$DB_SID is not in /etc/oratab"
  up "$h" "$DB_SID" || die "cannot probe $DB_SID on $h"
  if [ "$YN" = no ]; then
    say "$h" "starting $DB_SID"
    osqlx "$h" "$DB_SID" "$oh" <<'SQL'
whenever sqlerror exit failure
startup
SQL
  fi
  # a PDB can be MOUNTED after a start: open it, then save the state
  osqlx "$h" "$DB_SID" "$oh" <<SQL
whenever sqlerror exit failure
declare m varchar2(20);
begin
  select open_mode into m from v\$pdbs where name='$DB_PDB';
  if m = 'MOUNTED' then execute immediate 'alter pluggable database $DB_PDB open'; end if;
end;
/
alter pluggable database $DB_PDB save state;
SQL
  sq "$h" "$DB_SID" "$oh" <<'SQL' || die "sqlplus did not run on $h"
set pages 0 feed off head off
select 'FSFO='||fs_failover_status from v$database;
select 'PROC='||value from v$parameter where name='processes';
SQL
  if ! grep -q "^PROC=$DB_PROCESSES\$" <<<"$SQ"; then
    grep -q '^FSFO=DISABLED' <<<"$SQ" || die "fast-start failover is enabled for $DB_SID: not restarting it for processes"
    osqlx "$h" "$DB_SID" "$oh" <<SQL
whenever sqlerror exit failure
alter system set processes=$DB_PROCESSES scope=spfile;
shutdown immediate
startup
SQL
  fi
  # last: autostart only for a database that is complete
  rxc "$h" root "sed -i -E 's#^($DB_SID:[^:]+):N\$#\\1:Y#' /etc/oratab" </dev/null
}
phase_dbca() {
  local line
  for line in "${DBS[@]}"; do
    # shellcheck disable=SC2086
    db_select $line
    step "$AU" "database $DB_SID" chk_dbca app_dbca
    step "$AU" "database $DB_SID autostart, save state, processes" chk_dbpost app_dbpost
  done
}

# ==============================================================================
# dgprep: primary prerequisites, Oracle Net aliases
# ==============================================================================
chk_primprep() {
  local h=$1 oh m srl logs
  oh=$(oratab_home "$h" "$DB_SID") || { WHY="cannot read /etc/oratab on $h"; return 2; }
  [ -n "$oh" ] || { WHY="$DB_SID is not in /etc/oratab here"; return 1; }
  up "$h" "$DB_SID" || { WHY="cannot probe $DB_SID on $h"; return 2; }
  [ "$YN" = yes ] || { WHY="$DB_SID is not running here"; return 1; }
  sq "$h" "$DB_SID" "$oh" <<'SQL' || { WHY="sqlplus did not run on $h"; return 2; }
set pages 0 feed off head off
select 'FL='||force_logging||',FB='||flashback_on from v$database;
select 'SRL='||count(*) from v$standby_log;
select 'LOGS='||count(*) from v$log;
select 'SFM='||value from v$parameter where name='standby_file_management';
select 'BRK='||value from v$parameter where name='dg_broker_start';
SQL
  for m in FL SRL LOGS SFM BRK; do
    grep -q "^$m=" <<<"$SQ" || { WHY="the query on $DB_SID returned no $m: $(head -c 200 <<<"$SQ")"; return 2; }
  done
  srl=$(sed -n 's/^SRL=//p' <<<"$SQ")
  logs=$(sed -n 's/^LOGS=//p' <<<"$SQ")
  if grep -q '^FL=YES,FB=YES' <<<"$SQ" && grep -q '^SFM=AUTO' <<<"$SQ" && grep -q '^BRK=TRUE' <<<"$SQ" &&
    [ "$srl" -ge $((logs + 1)) ]; then return 0; fi
  WHY="force logging, flashback, standby redo logs ($srl of $logs+1), standby_file_management or dg_broker_start not as primprep.sh sets them"
  return 1
}
app_primprep() {
  ensure_scripts_dir "$1"
  render primprep.sh | rxpush "$1" oracle:oinstall 750 /home/oracle/scripts/primprep.sh
  rxc "$1" oracle "bash /home/oracle/scripts/primprep.sh $DB_SID" </dev/null
}
chk_tns() {
  local miss
  # shellcheck disable=SC2086
  miss=$(rqs "$1" root $PRIMARY_SID $STANDBY_SID $PRIMARY2_SID $STANDBY2_SID <<'EOS'
F=/u01/app/oracle/network/admin/tnsnames.ora
printf 'MISSING:'
for a in "$@"; do grep -qiE "^$a[[:space:]]*=" $F 2>/dev/null || printf '%s ' "$a"; done
echo
echo END
EOS
  ) || { WHY="cannot read tnsnames.ora on $1 (ssh failed)"; return 2; }
  case $miss in
    "MISSING:"$'\n'END) return 0 ;;
    MISSING:*END) WHY="tnsnames.ora lacks: $(head -n 1 <<<"${miss#MISSING:}")"; return 1 ;;
    *) WHY="the tnsnames.ora check on $1 returned no END marker"; return 2 ;;
  esac
}
app_tns() {
  ensure_scripts_dir "$1"
  render tnsadd.sh | rxpush "$1" oracle:oinstall 750 /home/oracle/scripts/tnsadd.sh
  rxc "$1" oracle "bash /home/oracle/scripts/tnsadd.sh" </dev/null
}
phase_dgprep() {
  local h line
  for line in "${PAIRS[@]}"; do
    # shellcheck disable=SC2086
    set -- $line
    DB_SID=$1
    step "$AU" "primary prerequisites $DB_SID" chk_primprep app_primprep
  done
  # after the last DBCA: DBCA and netca rewrite tnsnames.ora
  for h in $(all_hosts); do step "$h" "Oracle Net aliases" chk_tns app_tns; done
}

# ==============================================================================
# standby: RMAN duplicate from the active primary, one pair at a time
# ==============================================================================
SP="" SS=""
# what to do by hand after a failed or interrupted duplicate (the build never
# removes files by itself)
standby_cleanup_hint() {
  echo "cleanup on $SB as oracle, then rerun the build: ORACLE_SID=$SS $HOME19/bin/sqlplus / as sysdba <<< 'shutdown abort'; rm -rf /u02/oradata/$SP /u02/fra/$SP /u02/fra/$SS /u01/app/oracle/admin/$SS; rm -f $HOME19/dbs/spfile$SS.ora $HOME19/dbs/init$SS.ora; the log is /u01/stage/logs/dg/duplicate_$SS.log"
}
chk_standby() {
  local h=$1 oh
  oh=$(oratab_home "$h" "$SS") || { WHY="cannot read /etc/oratab on $h"; return 2; }
  if [ -n "$oh" ]; then return 0; fi
  up "$h" "$SS" || { WHY="cannot probe $SS on $h"; return 2; }
  [ "$YN" = no ] || { WHY="instance $SS runs but is not in /etc/oratab (a failed duplicate); $(standby_cleanup_hint)"; return 2; }
  yn "$h" root "test -n \"\$(find /u02/oradata/$SP /u02/fra/$SP /u02/fra/$SS -type f 2>/dev/null | head -n 1)\"" || { WHY="cannot probe /u02 on $h"; return 2; }
  [ "$YN" = no ] || { WHY="files of a duplicate exist under /u02 but $SS is not in /etc/oratab; $(standby_cleanup_hint)"; return 2; }
  WHY="$SS does not exist: RMAN duplicate from active $SP"
  return 1
}
app_standby() {
  local h=$1 ph rc=0
  ph=$(oratab_home "$AU" "$SP") || die "cannot read /etc/oratab on $AU"
  [ -n "$ph" ] || die "$SP is not in /etc/oratab on $AU (phases dbca and dgprep)"
  up "$AU" "$SP" || die "cannot probe $SP on $AU"
  [ "$YN" = yes ] || die "$SP is not running on $AU (phases dbca and dgprep)"
  ensure_scripts_dir "$h"
  RENDER_HOST=$h render mkstby.sh | rxpush "$h" oracle:oinstall 750 /home/oracle/scripts/mkstby.sh
  # the guard once more, right before acting (as app_disk does)
  WHY=""
  chk_standby "$h" || rc=$?
  [ "$rc" = 1 ] || die "the duplicate guard for $SS changed under us (rc $rc: $WHY)"
  # the primary's password file, streamed through this box and never stored on it
  say "$h" "password file of $SP streamed to orapw$SS (mode 640)"
  rxc "$AU" root "cat $ph/dbs/orapw$SP" </dev/null |
    rxc "$h" oracle "umask 027; cat > $HOME19/dbs/orapw$SS"
  say "$h" "RMAN duplicate $SP -> $SS (a few minutes)"
  pw_stdin | rxc "$h" oracle "ORACLE_HOME=$HOME19 bash /home/oracle/scripts/mkstby.sh $SP $SS" || die "the duplicate of $SS failed; $(standby_cleanup_hint)"
  rxc "$h" root "grep -q '^$SS:' /etc/oratab || echo '$SS:$HOME19:N' >> /etc/oratab" </dev/null
}
phase_standby() {
  local line
  for line in "${PAIRS[@]}"; do
    # shellcheck disable=SC2086
    set -- $line
    SP=$1 SS=$2
    step "$SB" "standby $SS" chk_standby app_standby
  done
}

# ==============================================================================
# broker: configuration dgconfig per pair, MaxAvailability, FSFO
# ==============================================================================
BP="" BS=""
phome() { oratab_home "$AU" "$BP"; }
# brk 'command': dgmgrl on the primary; BRK_OUT holds the output. Returns 2 when
# there is no usable answer (ssh failed, the instance is down: no "Connected")
BRK_OUT=""
brk() {
  local oh
  oh=$(phome) && [ -n "$oh" ] || { BRK_OUT="no home of $BP in /etc/oratab"; return 2; }
  BRK_OUT=$(dg "$AU" "$BP" "$oh" "$1") || return 2
  grep -q '^Connected' <<<"$BRK_OUT" || return 2
}
brkx() {
  local out oh
  oh=$(phome)
  out=$(dgx "$AU" "$BP" "$oh" "$1")
  if grep -qE '^(Error:|ORA-[0-9]+|DGM-[0-9]+)' <<<"$out"; then echo "$out" >&2; die "dgmgrl: $1 failed"; fi
}
# brk_cfg_status: the word after "Configuration Status:" in BRK_OUT, on that line
# or on the next one (ASSUMPTION: dgmgrl 19c prints it on the next line; not
# replayed against a live broker); empty when there is no such line
brk_cfg_status() {
  awk '/^Configuration Status:/ { sub(/^Configuration Status:[[:space:]]*/, ""); if ($0 == "") getline; print $1; exit }' <<<"$BRK_OUT"
}
# brk_nocfg: after a failed brk, 0 when dgmgrl connected and said there is no
# configuration yet: it prints ORA-16532 and exits non-zero (seen live on 19c,
# 2026-11-30). The checks read that as to-do (the configuration step makes it);
# any other failure stays blocked.
brk_nocfg() { grep -q '^Connected' <<<"$BRK_OUT" && grep -q '^ORA-16532:' <<<"$BRK_OUT"; }
brk_ready() { # configuration SUCCESS and apply lag 0 (a failed query is "not yet": the wait is bounded)
  local c
  brk "show configuration" || return 1
  c=$(brk_cfg_status)
  brk "show database $BS" || return 1
  [ "$c" = SUCCESS ] && grep -qE 'Apply Lag:[[:space:]]+0 seconds' <<<"$BRK_OUT"
}
brk_prim_up() { # 0 usable; sets WHY and returns 1 (no primary yet) or 2 (cannot tell)
  local oh
  oh=$(phome) || { WHY="cannot read /etc/oratab on $AU"; return 2; }
  [ -n "$oh" ] || { WHY="$BP is not in /etc/oratab"; return 1; }
  up "$AU" "$BP" || { WHY="cannot probe $BP on $AU"; return 2; }
  [ "$YN" = yes ] || { WHY="$BP is not running"; return 1; }
}
chk_brk_create() {
  local st m
  brk_prim_up || return $?
  if ! brk "show configuration"; then
    brk_nocfg && { WHY="no broker configuration yet (ORA-16532; brokercreate.sh creates it)"; return 1; }
    WHY="dgmgrl on $BP gave no usable answer: $(head -c 200 <<<"$BRK_OUT")"; return 2
  fi
  grep -qiE "^[[:space:]]*${BS}[[:space:]]+-[[:space:]]+(\(\*\)[[:space:]]+)?Physical standby" <<<"$BRK_OUT" || { WHY="no broker configuration with $BS (brokercreate.sh creates it or continues a partial one)"; return 1; }
  # done only with a positive status (a configuration whose enable failed is DISABLED)
  st=$(brk_cfg_status)
  case $st in
    SUCCESS | WARNING) ;;
    DISABLED) WHY="the configuration is DISABLED (a partial create; brokercreate.sh enables it)"; return 1 ;;
    *) WHY="the configuration status is '${st:-missing}', want SUCCESS or WARNING"; return 2 ;;
  esac
  # a partial create (the database added, the properties not set) is not done
  for m in $BP $BS; do
    brk "show database verbose $m" || { WHY="dgmgrl show database on $BP gave no usable answer"; return 2; }
    grep -qiE "LogXptMode[[:space:]]+=[[:space:]]+'SYNC'" <<<"$BRK_OUT" && grep -q "StaticConnectIdentifier.*_DGMGRL" <<<"$BRK_OUT" && continue
    WHY="$m is in the configuration but LogXptMode or StaticConnectIdentifier is not set (a partial create; brokercreate.sh continues it)"
    return 1
  done
  return 0
}
app_brk_create() {
  ensure_scripts_dir "$AU"
  render brokercreate.sh | rxpush "$AU" oracle:oinstall 750 /home/oracle/scripts/brokercreate.sh
  rxc "$AU" oracle "bash /home/oracle/scripts/brokercreate.sh $BP $BS" </dev/null
  wait_for 20 20 "broker configuration $BP/$BS SUCCESS with apply lag 0" brk_ready
}
# fb_state: FB is YES or NO for the standby; returns 2 when it cannot be read
FB=""
fb_state() {
  local sh
  sh=$(oratab_home "$SB" "$BS") || { WHY="cannot read /etc/oratab on $SB"; return 2; }
  [ -n "$sh" ] || { WHY="$BS is not in /etc/oratab on $SB"; return 1; }
  up "$SB" "$BS" || { WHY="cannot probe $BS on $SB"; return 2; }
  [ "$YN" = yes ] || { WHY="$BS is not running"; return 1; }
  sq "$SB" "$BS" "$sh" <<'SQL' || { WHY="sqlplus did not run on $SB"; return 2; }
set pages 0 feed off head off
select 'FB='||flashback_on from v$database;
SQL
  grep -q '^FB=' <<<"$SQ" || { WHY="the query on $BS returned no FB: $(head -c 200 <<<"$SQ")"; return 2; }
  if grep -q '^FB=YES' <<<"$SQ"; then FB=YES; else FB=NO; fi
}
# apply_on: 0 when the broker says the standby's intended state is APPLY-ON
# (ASSUMPTION: the "Intended State:" line of show database; not replayed live)
apply_on() {
  brk "show database $BS" || return 2
  grep -qE 'Intended State:[[:space:]]+APPLY-ON' <<<"$BRK_OUT"
}
chk_brk_flashback() {
  local rc=0
  fb_state || return $?
  apply_on || rc=$?
  if [ "$rc" = 2 ]; then
    brk_nocfg && { WHY="no broker configuration yet"; return 1; }
    WHY="dgmgrl on $BP gave no usable answer for $BS"; return 2
  fi
  if [ "$FB" = YES ] && [ "$rc" = 0 ]; then return 0; fi
  if [ "$FB" = YES ]; then WHY="flashback is on on $BS but redo apply is not APPLY-ON"; else WHY="flashback is off on $BS"; fi
  return 1
}
app_brk_flashback() {
  local sh
  sh=$(oratab_home "$SB" "$BS")
  fb_state || die "cannot read flashback of $BS: $WHY"
  if [ "$FB" != YES ]; then
    # flashback on a standby only with redo apply stopped, and only after apply started once;
    # a rerun that finds apply already off (a cut after apply-off) must not wait for lag 0
    local ar=0
    apply_on || ar=$?
    [ "$ar" != 2 ] || die "dgmgrl on $BP gave no usable answer for the apply state of $BS"
    if [ "$ar" = 0 ]; then
      wait_for 20 20 "apply lag 0 on $BS" brk_ready
      brkx "edit database $BS set state='apply-off'"
    fi
    osqlx "$SB" "$BS" "$sh" <<'SQL'
whenever sqlerror exit failure
alter database flashback on;
SQL
  fi
  # every path ends with apply on
  brkx "edit database $BS set state='apply-on'"
  wait_for 20 20 "apply lag 0 on $BS" brk_ready
}
chk_brk_mode() {
  brk_prim_up || return $?
  if ! brk "show configuration"; then
    brk_nocfg && { WHY="no broker configuration yet"; return 1; }
    WHY="dgmgrl on $BP gave no usable answer"; return 2
  fi
  grep -qE 'Protection Mode:[[:space:]]+MaxAvailability' <<<"$BRK_OUT" && return 0
  WHY="protection mode is not MaxAvailability"
  return 1
}
app_brk_mode() { brkx "edit configuration set protection mode as maxavailability"; }
chk_brk_fsfo() {
  local conf
  brk_prim_up || return $?
  if ! brk "show configuration verbose"; then
    brk_nocfg && { WHY="no broker configuration yet"; return 1; }
    WHY="dgmgrl on $BP gave no usable answer"; return 2
  fi
  conf=$BRK_OUT
  brk "show fast_start failover" || { WHY="dgmgrl on $BP gave no usable answer"; return 2; }
  if grep -qE 'Fast-Start Failover:[[:space:]]+Enabled' <<<"$BRK_OUT" && grep -qE 'Threshold:[[:space:]]+30 seconds' <<<"$BRK_OUT" &&
    grep -qE "FastStartFailoverPmyShutdown[[:space:]]+=[[:space:]]+'TRUE'" <<<"$conf"; then return 0; fi
  WHY="fast-start failover is not enabled with a 30 second threshold and FastStartFailoverPmyShutdown TRUE"
  return 1
}
app_brk_fsfo() {
  brkx "edit database $BP set property FastStartFailoverTarget=$BS"
  brkx "edit database $BS set property FastStartFailoverTarget=$BP"
  brkx "edit configuration set property FastStartFailoverThreshold=30"
  brkx "edit configuration set property FastStartFailoverPmyShutdown=TRUE"
  # already enabled (only a property was missing): do not enable twice
  if brk "show fast_start failover" && grep -qE 'Fast-Start Failover:[[:space:]]+Enabled' <<<"$BRK_OUT"; then return 0; fi
  brkx "enable fast_start failover"
}
phase_broker() {
  local line
  for line in "${PAIRS[@]}"; do
    # shellcheck disable=SC2086
    set -- $line
    BP=$1 BS=$2
    step "$AU" "broker $BP/$BS configuration" chk_brk_create app_brk_create
    step "$SB" "broker $BP/$BS flashback on the standby" chk_brk_flashback app_brk_flashback
    step "$AU" "broker $BP/$BS MaxAvailability" chk_brk_mode app_brk_mode
    step "$AU" "broker $BP/$BS fast-start failover" chk_brk_fsfo app_brk_fsfo
  done
}

# ==============================================================================
# observer
# ==============================================================================
UNIT_DIR=/etc/systemd/system
chk_obs_files() {
  file_state "$1" observer.sh /home/oracle/scripts/observer.sh oracle:oinstall 750 &&
    file_state "$1" 'dg-observer@.service' "$UNIT_DIR/dg-observer@.service" root:root 644
}
app_obs_files() {
  ensure_scripts_dir "$1"
  file_push "$1" observer.sh /home/oracle/scripts/observer.sh oracle:oinstall 750
  file_push "$1" 'dg-observer@.service' "$UNIT_DIR/dg-observer@.service" root:root 644
  rxc "$1" root "systemctl daemon-reload" </dev/null
}
chk_wallet() {
  local out
  out=$(rqs "$1" root <<'EOS'
W=/u01/app/oracle/dg/wallet
[ -s $W/cwallet.sso ] && [ -s $W/ewallet.p12 ] || { echo "no wallet in $W"; exit 0; }
for d in /u01/app/oracle/dg/cdb19 /u01/app/oracle/dg/cdb19b; do [ -d $d ] || { echo "$d is missing"; exit 0; }; done
F=/u01/app/oracle/network/admin/sqlnet.ora
grep -q WALLET_LOCATION $F 2>/dev/null && grep -q 'SQLNET.WALLET_OVERRIDE *= *TRUE' $F || { echo "sqlnet.ora has no wallet lines"; exit 0; }
echo ok
EOS
  ) || { WHY="cannot inspect the wallet on $1"; return 2; }
  [ "$out" = ok ] && return 0
  [ -n "$out" ] || { WHY="wallet check returned nothing (no marker)"; return 2; }
  WHY=$out
  return 1
}
app_wallet() {
  local h=$1 a
  ensure_scripts_dir "$h"
  render wallet.sh | rxpush "$h" oracle:oinstall 750 /home/oracle/scripts/wallet.sh
  pw_stdin | rxc "$h" oracle "ORACLE_HOME=$HOME19 bash /home/oracle/scripts/wallet.sh"
  # the wallet logs in as SYS without a password, on every alias
  for a in $PRIMARY_SID $STANDBY_SID $PRIMARY2_SID $STANDBY2_SID; do
    rxc "$h" oracle "export ORACLE_HOME=$HOME19 TNS_ADMIN=/u01/app/oracle/network/admin; echo \"select 'LOGIN_OK' from dual;\" | \$ORACLE_HOME/bin/sqlplus -s -L /@$a as sysdba | grep -q LOGIN_OK" </dev/null ||
      die "the wallet login to $a failed on $h"
  done
}
chk_obs_units() {
  local c
  for c in cdb19 cdb19b; do
    yn "$1" opc "[ \"\$(systemctl is-enabled dg-observer@$c.service)\" = enabled ]" || { WHY="cannot probe dg-observer@$c on $1"; return 2; }
    [ "$YN" = yes ] || { WHY="dg-observer@$c is not enabled"; return 1; }
    yn "$1" opc "[ \"\$(systemctl is-active dg-observer@$c.service)\" = active ]" || { WHY="cannot probe dg-observer@$c on $1"; return 2; }
    [ "$YN" = yes ] || { WHY="dg-observer@$c is not active"; return 1; }
    yn "$1" oracle "bash /home/oracle/scripts/observer.sh status $c >/dev/null" || { WHY="cannot probe the observer of $c on $1"; return 2; }
    [ "$YN" = yes ] || { WHY="dg-observer@$c is active but its observer process is dead"; return 1; }
  done
}
app_obs_units() {
  local c active alive
  say "$1" "starting the observers (each waits for its pair, up to 15 minutes)"
  for c in cdb19 cdb19b; do
    yn "$1" opc "[ \"\$(systemctl is-active dg-observer@$c.service)\" = active ]" || die "cannot probe dg-observer@$c on $1"
    active=$YN
    yn "$1" oracle "bash /home/oracle/scripts/observer.sh status $c >/dev/null" || die "cannot probe the observer of $c on $1"
    alive=$YN
    rxc "$1" root "systemctl enable dg-observer@$c.service" </dev/null
    if [ "$active" = yes ]; then
      # a oneshot with RemainAfterExit stays active when its observer died: only a restart runs it again
      [ "$alive" = yes ] || rxc "$1" root "systemctl restart dg-observer@$c.service" </dev/null
    else
      # an observer started by hand would make the unit's own start fail: stop it first
      [ "$alive" = no ] || rxc "$1" oracle "bash /home/oracle/scripts/observer.sh stop $c" </dev/null
      rxc "$1" root "systemctl start dg-observer@$c.service" </dev/null
    fi
  done
}
phase_observer() {
  RENDER_HOST=$OB
  step "$OB" "observer files" chk_obs_files app_obs_files
  step "$OB" "wallet" chk_wallet app_wallet
  step "$OB" "observer units" chk_obs_units app_obs_units
}

# ==============================================================================
# autostart: oracle-db.service
# ==============================================================================
chk_autostart() {
  local h=$1 start=start_all.primary.sh s flag want=enabled
  RENDER_HOST=$h
  [ "$h" = "$SB" ] && start=start_all.standby.sh
  file_state "$h" "$start" /home/oracle/scripts/start_all.sh oracle:oinstall 750 || return $?
  file_state "$h" stop_all.sh /home/oracle/scripts/stop_all.sh oracle:oinstall 750 || return $?
  file_state "$h" oracle-db.service "$UNIT_DIR/oracle-db.service" root:root 644 || return $?
  s=$(rqc "$h" opc "systemctl is-enabled oracle-db.service; true") || { WHY="cannot probe oracle-db.service on $h"; return 2; }
  [ "$s" = "$want" ] || { WHY="oracle-db.service is ${s:-unknown}"; return 1; }
  if [ "$h" = "$AU" ]; then
    s=$(rqc "$h" opc "systemctl is-active oracle-db.service; true") || { WHY="cannot probe oracle-db.service on $h"; return 2; }
    [ "$s" = active ] || { WHY="oracle-db.service is not active (its ExecStop runs at shutdown only while active)"; return 1; }
  fi
  if [ "$h" = "$SB" ]; then
    for s in $STANDBY_SID $STANDBY2_SID; do
      flag=$(rqc "$h" opc "awk -F: -v s='$s' '\$1==s {print \$3}' /etc/oratab") || { WHY="cannot read /etc/oratab on $h"; return 2; }
      [ "$flag" = Y ] || { WHY="oratab flag of $s is not Y"; return 1; }
    done
  fi
  return 0
}
app_autostart() {
  local h=$1 start=start_all.primary.sh s
  RENDER_HOST=$h
  [ "$h" = "$SB" ] && start=start_all.standby.sh
  ensure_scripts_dir "$h"
  file_push "$h" "$start" /home/oracle/scripts/start_all.sh oracle:oinstall 750
  file_push "$h" stop_all.sh /home/oracle/scripts/stop_all.sh oracle:oinstall 750
  file_push "$h" oracle-db.service "$UNIT_DIR/oracle-db.service" root:root 644
  rxc "$h" root "systemctl daemon-reload" </dev/null
  if [ "$h" = "$SB" ]; then
    for s in $STANDBY_SID $STANDBY2_SID; do rxc "$h" root "sed -i -E 's#^($s:[^:]+):N\$#\\1:Y#' /etc/oratab" </dev/null; done
    # enable only: a start would run start_all.sh against running standbys (never --now while they run)
    rxc "$h" root "systemctl enable oracle-db.service" </dev/null
  else
    rxc "$h" root "systemctl enable --now oracle-db.service" </dev/null
  fi
}
# Network configuration lives in $ORACLE_BASE/network/admin, which only a
# process started with TNS_ADMIN set reads. An instance started without it
# (a scenario's startup mount, a broker restart) could not resolve its
# LOCAL_LISTENER alias nor the DGConnectIdentifier aliases, so it never
# registered with the listener and the broker could not reach it: the
# reinstate after fsfo-failover failed with ORA-16664/ORA-16653 (Oracle full
# suite 2026-12-01). Each home's default network/admin links to the shared files.
NET_FILES=(tnsnames.ora sqlnet.ora listener.ora)
chk_netlinks() {
  local out
  out=$(rqs "$1" root "${NET_FILES[@]}" <<'EOS'
S=/u01/app/oracle/network/admin
[ -f $S/tnsnames.ora ] || { echo "BLOCKED no $S/tnsnames.ora yet (phase dgprep writes it)"; exit 0; }
n=0
for d in /u01/app/oracle/product/*/*/network/admin; do
  [ -d "$d" ] || continue
  n=$((n + 1))
  [ "$(readlink -f "$d")" = "$(readlink -f $S)" ] && continue
  for f in "$@"; do
    [ -f "$S/$f" ] || continue
    [ "$(readlink "$d/$f")" = "$S/$f" ] && continue
    if { [ -e "$d/$f" ] || [ -L "$d/$f" ]; } && { [ -e "$d/$f.pre-link" ] || [ -L "$d/$f.pre-link" ]; }; then echo "BLOCKED $d/$f and $d/$f.pre-link both exist: resolve by hand"; exit 0; fi
    echo "$d/$f is not a link to $S/$f"; exit 0
  done
done
[ "$n" -gt 0 ] || { echo "BLOCKED no Oracle home with network/admin under /u01/app/oracle/product"; exit 0; }
echo ok
EOS
  ) || { WHY="cannot inspect network/admin on $1"; return 2; }
  [ "$out" = ok ] && return 0
  [ -n "$out" ] || { WHY="network/admin check returned nothing (no marker)"; return 2; }
  WHY=${out#BLOCKED }
  [ "$out" = "$WHY" ] || return 2
  return 1
}
app_netlinks() {
  rxs "$1" oracle "${NET_FILES[@]}" <<'EOS'
S=/u01/app/oracle/network/admin
[ -f $S/tnsnames.ora ] || { echo "no $S/tnsnames.ora: run phase dgprep first"; exit 1; }
n=0
for d in /u01/app/oracle/product/*/*/network/admin; do
  [ -d "$d" ] || continue
  n=$((n + 1))
  # a home whose network/admin already is the shared directory: linking would loop the files
  [ "$(readlink -f "$d")" = "$(readlink -f $S)" ] && continue
  for f in "$@"; do
    [ -f "$S/$f" ] || continue
    [ "$(readlink "$d/$f")" = "$S/$f" ] && continue
    # a file or another link there would shadow the shared one: keep it aside once, never overwrite a kept one
    if [ -e "$d/$f" ] || [ -L "$d/$f" ]; then
      if [ -e "$d/$f.pre-link" ] || [ -L "$d/$f.pre-link" ]; then echo "$d/$f and $d/$f.pre-link both exist: resolve by hand"; exit 1; fi
      mv "$d/$f" "$d/$f.pre-link" || exit 1
    fi
    ln -s "$S/$f" "$d/$f" || exit 1
  done
done
[ "$n" -gt 0 ] || { echo "no Oracle home with network/admin under /u01/app/oracle/product"; exit 1; }
exit 0
EOS
}
phase_autostart() {
  local h
  # the links first: oracle-db.service sets TNS_ADMIN itself, a restart outside it does not
  for h in $(all_hosts); do step "$h" "network/admin links in every home" chk_netlinks app_netlinks; done
  for h in $AU $SB; do step "$h" "oracle-db.service" chk_autostart app_autostart; done
}

# ==============================================================================
main() {
  local p h run=("$phase")
  [ "$phase" = all ] && run=("${PHASES[@]}")
  for h in $(all_hosts); do
    ssh_check "$h" || die "cannot reach $h over ssh (BatchMode, user from ~/.ssh/config)"
    rqc "$h" opc 'sudo -n true' || die "no passwordless sudo on $h"
  done
  for p in "${run[@]}"; do
    case " $DB_ADMIN_PASSWORD_NEEDED " in
      *" $p "*) if [ "$PLAN" = 1 ]; then pw_check; else pw_load; fi; break ;;
    esac
  done
  [ "$PLAN" = 1 ] && say plan "read-only: nothing below changes a VM"
  for p in "${run[@]}"; do
    echo "== $p"
    "phase_$p"
  done
  if [ "$PLAN" = 1 ]; then
    say plan "$TODO step(s) would run, $BLOCKED blocked"
    [ "$BLOCKED" = 0 ] || exit 1
  else
    say build "done"
  fi
}
main
