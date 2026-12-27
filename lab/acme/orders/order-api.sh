#!/usr/bin/env bash
# The stand-in for Acme's order API (README.md): pgbench sends its transactions as if they were requests. acme.sh
# copies this file and load/ into the container obenhub-acme-order-api (the server image of slice 1) and runs it.
#   order-api.sh run DATABASE    the load until the container is stopped
#   order-api.sh rate EPOCH      the transactions a second at that time (UTC), for a check without the load
# LOGS is the directory of pgbench's per-transaction log, which Acme's Collector reads (otelcol.yaml). One file per
# run of 5 minutes, the last two are kept.
set -uo pipefail

LOGS=${LOGS:-/var/log/order-api}

# The hourly table of a working day; Saturday and Sunday a third of it; times 90 to 110 percent by the day
# (day * 8 mod 21: another factor on each of 21 days). No randomness.
rate_of() { # EPOCH
  local hour weekday base day factor divisor=1
  read -r hour weekday <<<"$(date -u -d "@$1" '+%H %u')"
  case $hour in
    0[0-5]) base=5 ;; 06) base=10 ;; 07) base=15 ;; 08) base=22 ;; 09 | 10 | 11) base=30 ;; 12) base=25 ;;
    13 | 14 | 15 | 16) base=28 ;; 17) base=24 ;; 18 | 19) base=18 ;; 20 | 21) base=12 ;; *) base=7 ;;
  esac
  day=$(($1 / 86400))
  factor=$((90 + day * 8 % 21))
  [ "$weekday" -lt 6 ] || divisor=3
  awk -v b="$base" -v f="$factor" -v d="$divisor" 'BEGIN { printf "%.2f\n", b * f / 100 / d }'
}

# pgbench flushes its log only when 4 KB are full (pgbench.c at REL_19_0 has no fflush for it): at a few requests a
# second the metric would be up to a minute late, and what ran before requests began to hang would show when they end.
# glibc buffers a terminal by the line, so the log is a link to the terminal of a pseudo-terminal that script(1)
# (util-linux) opens and copies to the file as it comes.
# shellcheck disable=SC2016 # expanded by the sh that script starts
BENCH='stty -onlcr
rm -f /tmp/pgbench-log.*
ln -s /dev/tty "/tmp/pgbench-log.$$"
cd /load || exit 1
exec pgbench -n -h "${PGHOST:-pgbouncer}" -p "${PGPORT:-6432}" -U app -c 8 -j 1 -T "${RUN_SECONDS:-300}" -R "$RATE" \
  -L 2000 -P 10 --log --log-prefix=/tmp/pgbench-log \
  -f place-order.sql@40 -f read-order.sql@30 -f stock-lookup.sql@28 -f report.sql@2 "$DATABASE" \
  >>/proc/1/fd/1 2>>/proc/1/fd/2'

run() { # DATABASE
  local name previous="" bench
  export DATABASE=$1 RATE
  # pgbench ends on the signal, script after it
  trap 'pkill -TERM -x pgbench; wait; exit 0' TERM INT
  rm -f "${LOGS:?}"/requests.*
  while :; do
    RATE=$(rate_of "$(date +%s)")
    name=requests.$(date +%s)
    echo "$(date -u +%FT%TZ) rate $RATE/s"
    script -qfec "$BENCH" /dev/null </dev/null >"$LOGS/$name" &
    bench=$!
    wait "$bench"
    [ -z "$previous" ] || rm -f "${LOGS:?}/$previous"
    previous=$name
    sleep 1
  done
}

case "${1:-}" in
  run) run "$2" ;;
  rate) rate_of "$2" ;;
  *) echo "usage: $0 run DATABASE | rate EPOCH" >&2; exit 2 ;;
esac
