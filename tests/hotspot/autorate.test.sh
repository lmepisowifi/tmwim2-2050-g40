#!/bin/bash
# Auto Rate: the hotspot's total speed drops when pings get late under load, rises on a busy line with normal pings, and stays inside the limits.
# The line is made up: ping answers what the test says, and the test moves the bridge's byte counters.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/hotspot.sh"
kbit() { awk '{ r = $1 + 0; if ($1 ~ /[Gg]bit$/) r *= 1000000; else if ($1 ~ /[Mm]bit$/) r *= 1000; print int(r + .5) }'; }
speed() { awk -v i="$1" -v k=$2 '$2 == "class" && $3 == i { for (n = 5; n < NF; n++) if ($n == k) print $(n + 1) }' $T/tc | kbit | sort -u | tr '\n' ' ' | sed 's/ $//'; }
set_up() { new_shop; shop_set GLOBAL_RATE 20mbit PER_USER_RATE 5mbit EQUAL_SHARING_ENABLED 0 QOS_QDISC sfq "$@"; open_shop; lib setup_qos; for m in $A $B; do echo "$m $(($(now) + 9000)) 9000" >> /tmp/active_sessions.txt; done; }
on() { set_up AUTORATE_ENABLED 1 AUTORATE_DL_MIN 4mbit AUTORATE_DL_RATE 10mbit AUTORATE_DL_MAX 16mbit AUTORATE_UL_MIN 2mbit AUTORATE_UL_RATE 5mbit AUTORATE_UL_MAX 8mbit "$@"; lib restore_qos_sessions; }

sect "off"
set_up; lib restore_qos_sessions; ck "the Global Cap, and the fixed speed of each customer, as before" "$(speed 1:1 rate) $(speed 2:1 rate) $(speed 2:411 rate) $(speed 2:411 ceil)" "20000 20000 5000 20000"

sect "on"
on; ck "the totals start at normal, each direction its own" "$(speed 2:1 rate) $(speed 1:1 rate)" "10000 5000"
ck "guarantees divide the lowest total (2 Mbit upload, two customers), the ceiling is the highest" "$(speed 2:411 rate) $(speed 1:412 rate) $(speed 2:411 ceil) $(speed 1:411 ceil)" "1000 1000 16000 16000"
ck "the router's own pings have a class of their own" "$(grep -c ' class 1:96 ' $T/tc)" 1
on AUTORATE_DL_RATE "" AUTORATE_DL_MIN "" AUTORATE_DL_MAX ""; ck "empty speeds: normal is the Global Cap" "$(speed 2:1 rate)" 20000

sect "what a round decides (total, getting through, minimum, normal, maximum, late)"
on
next() { lib "_ar_next $*"; }
ck "late and in use: below what gets through" "$(next 10000 8000 4000 10000 16000 1)" 7200
ck "late, the line full: at least 5 percent down" "$(next 10000 10000 4000 10000 16000 1)" 9000
ck "late but hardly used: not this direction's fault" "$(next 10000 1000 4000 10000 16000 1)" 10000
ck "busy and on time: up" "$(next 10000 9000 4000 10000 16000 0)" 10400
ck "idle: back towards normal, from above and below" "$(next 12000 0 4000 10000 16000 0) $(next 6000 0 4000 10000 16000 0)" "11900 6200"
ck "never under the minimum or over the maximum" "$(next 4100 2500 4000 10000 16000 1) $(next 15900 15800 4000 10000 16000 0)" "4000 16000"

sect "rounds on a made-up line"
mkdir -p $T/sys/br1/statistics
stub ping 'echo "64 bytes from x: seq=0 ttl=58 time=$(cat /tmp/t/rtt) ms"'
# $1 rounds, $2 ping in ms, $3 $4 bytes per round down and up. One shell keeps the memory between rounds, as the loop does.
rounds() {
    echo $2 > $T/rtt
    lib "AUTORATE_SYS=$T/sys; BB_=\$BB; for i in \$(seq $1); do
        t=\$((\$(cat $T/n 2>/dev/null || echo 0) + 1)); echo \$t > $T/n
        printf '%-30s\\n' \"\$((500000 + t)).00 1.00\" 1<> $T/uptime
        echo \$((t * $3)) > $T/sys/br1/statistics/tx_bytes; echo \$((t * $4)) > $T/sys/br1/statistics/rx_bytes
        qos_autorate_tick; sleep 1; done; cat /tmp/hotspot_autorate > $T/state"
}
dl() { awk '{print $1}' $T/state; }; ul() { awk '{print $2}' $T/state; }
on; rm -f $T/n; rounds 5 20 1200000 1000
ck "download busy (9.6 Mbit/s), pings normal: download rises, upload stays" "$([ $(dl) -gt 10000 ] && echo up) $(ul) $(speed 2:1 rate)" "up 5000 $(dl)"
cat > $T/late.sh <<'EOT'
AUTORATE_SYS=/tmp/t/sys
put() { t=$((t + 1)); printf '%-30s\n' "$((600000 + t)).00 1.00" 1<> /tmp/t/uptime; echo $((t * 1200000)) > /tmp/t/sys/br1/statistics/tx_bytes; echo $((t * 1000)) > /tmp/t/sys/br1/statistics/rx_bytes; }
t=0; echo 20 > /tmp/t/rtt; for i in 1 2 3 4 5 6; do put; qos_autorate_tick; sleep 1; done
echo 200 > /tmp/t/rtt; for i in 1 2 3; do put; qos_autorate_tick; sleep 1; done; cat /tmp/hotspot_autorate
EOT
on; lib ". $T/late.sh" > $T/state
ck "pings turn late while download is busy: the total drops under what got through" "$([ $(dl) -lt 9600 ] && echo lower) $(ul) $(speed 2:1 rate)" "lower 5000 $(dl)"
sect "the running hotspot"
new_shop; shop_set AUTORATE_ENABLED 1 AUTORATE_DL_RATE 10mbit QOS_QDISC sfq; net; mkdir -p /tmp/coin_sessions
mkdir -p $T/sys/br1/statistics; echo 0 > $T/sys/br1/statistics/tx_bytes; echo 0 > $T/sys/br1/statistics/rx_bytes
export AUTORATE_SYS=$T/sys; stub ping 'echo "time=20 ms"'; start_hotspot
wait_for '[ -s /tmp/hotspot_autorate ]' 40; ck "the loop runs with the hotspot" "$(kill -0 $(cat /tmp/hotspot_autorate.pid) 2>/dev/null && echo runs) $(speed 2:1 rate)" "runs 10000"
p=$(cat /tmp/hotspot_autorate.pid); kill -9 $(cat /tmp/hotspot_watchdog.pid); wait_for "! kill -0 $p 2>/dev/null" 40; ck "it ends with the hotspot's watchdog" "$(kill -0 $p 2>/dev/null && echo runs)" ""
power_cut
finish
