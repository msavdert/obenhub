#!/usr/bin/env bash
# Test the load's rhythm, lab/acme/orders/order-api.sh rate: the hourly table and its edges, Saturday and Sunday,
# the factor of the day. No docker, no network. Needs GNU date.
set -euo pipefail

script="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lab/acme/orders/order-api.sh"
bad=0

rate() { # "DATE TIME" (UTC) EXPECTED
  local got
  got=$(bash "$script" rate "$(date -u -d "$1" +%s)")
  [ "$got" = "$2" ] || {
    echo "rate at $1: $got, expected $2" >&2
    bad=1
  }
}

# 2026-12-24 is a Thursday with the factor 90 percent: both sides of every step of the table
while read -r at want; do
  rate "2026-12-24 $at" "$want"
done <<'END'
00:00:00 4.50
05:59:59 4.50
06:00:00 9.00
06:59:59 9.00
07:00:00 13.50
07:59:59 13.50
08:00:00 19.80
08:59:59 19.80
09:00:00 27.00
11:59:59 27.00
12:00:00 22.50
12:59:59 22.50
13:00:00 25.20
16:59:59 25.20
17:00:00 21.60
17:59:59 21.60
18:00:00 16.20
19:59:59 16.20
20:00:00 10.80
21:59:59 10.80
22:00:00 6.30
23:59:59 6.30
END

# two working days differ: Wednesday 2026-12-16 has 110 percent
rate "2026-12-16 10:00:00" 33.00
# a third on Saturday (92 percent) and Sunday (100 percent), not on the Friday (105) before or the Monday (108) after
rate "2026-12-18 23:59:59" 7.35
rate "2026-12-19 00:00:00" 1.53
rate "2026-12-19 10:00:00" 9.20
rate "2026-12-20 23:59:59" 2.33
rate "2026-12-21 00:00:00" 5.40

exit "$bad"
