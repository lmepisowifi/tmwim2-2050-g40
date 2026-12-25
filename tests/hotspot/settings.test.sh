#!/bin/bash
# What the owner sets on the hotspot pages works at once, is still set after a restart of the hotspot, and two saves at the same moment lose nothing.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/hotspot.sh"
new_shop; open_shop
live() { sed -n "s/^$1=\"\(.*\)\"\$/\1/p" /tmp/coin_config.env | tail -n 1; }; kept() { sed -n "s/^$1=\"\(.*\)\"\$/\1/p" $L/globals.env | tail -n 1; }

sect "every switch"
while read -r action var v2; do for v in $v2 $((1 - v2)); do admin $action enabled=$v; ck "$action $v: works at once, and is kept" "$(f ok) $(live $var) $(kept $var)" "true $v $v"; [ $v != $v2 ] || { shop_reload; ck "$action $v: still set after a restart of the hotspot" "$(live $var)" $v; }; done; done <<'E'
coin_strike_set COIN_STRIKE_ENABLED 0
voucher_strike_set VOUCHER_STRIKE_ENABLED 1
coin_queue_set COIN_QUEUE_ENABLED 0
coin_internet_set COIN_REQUIRE_INTERNET 1
voucher_internet_set VOUCHER_REQUIRE_INTERNET 1
voucher_toggle VOUCHER_ENABLED 0
coin_toggle COIN_ENABLED 0
pause_on_boot_set PAUSE_ON_BOOT 0
mac_fix_set MAC_RANDOMIZATION_FIX 1
auto_switch_set AUTO_SWITCH 1
free_wifi_set FREE_WIFI_ENABLED 1
E

sect "rates, speeds and times"
admin config_set "coin_rates=1%3A15%205%3A100%3A600&coin_timeout=45&global_rate=30mbit&per_user_rate=3mbit&coin_cooldown=120"; ck "saved" "$(f ok) $(live COIN_RATES) $(live COIN_TIMEOUT) $(live GLOBAL_RATE)" "true 1:15 5:100:600 45 30mbit"; shop_reload; ck "after a restart" "$(live COIN_RATES) $(live COIN_TIMEOUT) $(live GLOBAL_RATE) $(live PER_USER_RATE) $(live COIN_COOLDOWN)" "1:15 5:100:600 45 30mbit 3mbit 120"
slot; tap 10.0.0.11; insert 10.0.0.11 6; report $S 6; ck "the new rates are used" "$(online $A)" 115
b=$(cat $L/globals.env /tmp/coin_config.env | md5sum); for x in "coin_rates=1%3A7.5" "coin_rates=5%3A90%22%3Breboot%3B%22" "coin_timeout=30%24(reboot)" "global_rate=fast" "coin_timeout=60&per_user_rate=%60id%60"; do admin config_set "$x"; ck "refused, and nothing is changed: $x" "$(f ok) $([ "$(cat $L/globals.env /tmp/coin_config.env | md5sum)" = "$b" ] && echo same)" "false same"; done; hasnt "no command from a field was run" "$(cat /tmp/calls 2>/dev/null)" reboot

sect "two saves at the same moment"
save() { HTTP_COOKIE=session=$SID QUERY_STRING=action=$1 REQUEST_METHOD=POST CONTENT_LENGTH=${#2} sh $L/www2/cgi-bin/hotspot.cgi <<< "$2" > /dev/null 2>&1; }; login; n=$(grep -c = /tmp/coin_config.env); lost=0; short=0
for k in $(seq 10); do v=$((k % 2)); save free_wifi_set enabled=$v & a=$!; save coin_queue_set enabled=$v & c=$!; save free_wifi_set require_internet=$v & wait $a $c $!; [ "$(live FREE_WIFI_ENABLED)$(kept FREE_WIFI_ENABLED)$(live COIN_QUEUE_ENABLED)$(kept COIN_QUEUE_ENABLED)$(live FREE_WIFI_REQUIRE_INTERNET)" = $v$v$v$v$v ] || lost=$((lost + 1)); [ "$(grep -c = /tmp/coin_config.env)" -ge "$n" ] || short=$((short + 1)); done; ck "10 times three saves at once: lost, cut short" "$lost $short" "0 0"

sect "a save while the hotspot starts"
new_shop; shop_set FREE_WIFI_ENABLED 1; cp /usr/bin/sleep $T/startup; $T/startup 4 & (sh $L/lmehspt.sh > /dev/null 2>&1 < /dev/null &); sleep 1; admin free_wifi_set enabled=0; ck "saved while it waits for the router's own start" "$(f ok)" true
wait_for '[ -s /tmp/hotspot_watchdog.pid ]' 40; ck "is still set when it runs" "$(live FREE_WIFI_ENABLED) $(kept FREE_WIFI_ENABLED)" "0 0"; ck "and the file is complete" "$([ "$(grep -c = /tmp/coin_config.env)" -ge "$n" ] && echo complete)" complete
finish
