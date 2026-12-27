#!/bin/bash
# The whitelist: a device on it is always online with one rule in the firewall, however often it is added; off the list it is closed, unless it has paid.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/hotspot.sh"
X=10.0.0.11; W=aabbcc000011; F=$D/whitelist.txt
new_shop; open_shop; slot
admin whitelist_add mac=$W; ck "added: online at once" "$(f ok) $(allowed $A)" "true 1"; admin whitelist_add mac=$W; admin whitelist_add mac=AA:BB:CC:00:00:11; ck "added twice more, also written differently: still once" "$(allowed $A) $(grep -c . $F)" "1 1"
for k in 1 2 3 4 5; do (HTTP_COOKIE=session=$SID QUERY_STRING=action=whitelist_add REQUEST_METHOD=POST CONTENT_LENGTH=16 sh $L/www2/cgi-bin/hotspot.cgi <<< mac=aabbcc000012 > /dev/null 2>&1) & P="$P $!"; done; wait $P; ck "five requests at the same moment" "$(allowed $B) $(grep -c 000012 $F)" "1 1"
admin whitelist_add mac=aabb; ck "half an address is refused" "$(f ok) $(grep -c . $F)" "false 2"
for k in 1 2 3; do iptables -t nat -I HOTSPOT 1 -m mac --mac-source $A -j RETURN; iptables -I HOTSPOT_FWD 1 -m mac --mac-source $A -j ACCEPT; done; admin whitelist_del mac=$W; ck "removed: closed, also when old copies of the rule were there" "$(allowed $A) $(allowed $B)" "0 1"; admin whitelist_del mac=aabbcc000012

sect "a device that also paid"
pay $X 5; admin whitelist_add mac=$W; admin whitelist_add mac=$W; admin whitelist_del mac=$W; ck "removed from the list: the paid time stays" "$(allowed $A) $(online $A)" "1 90"; admin whitelist_add mac=$W; start_hotspot; ck "the hotspot starts: still open" "$([ "$(allowed $A)" -ge 1 ] && echo open)" open
later 5500; wait_for '[ -z "$(online $A)" ]' 10; sleep .3; ck "the paid time ends: still on the list" "$(allowed $A)" 1; admin kick mac=$A; ck "Kick does not cut it off" "$(allowed $A)" 1; admin whitelist_del mac=$W; ck "off the list: closed" "$(allowed $A)" 0; kill -9 $(cat /tmp/hotspot_watchdog.pid)
printf '# phones\naabbcc000011\nAA:BB:CC:00:00:11\r\naa-bb-cc-00-00-11\n\naabbcc000013\nxyz\n' > $F; : > $T/rules; lib setup_whitelist; ck "a file edited by hand: each device once" "$(allowed $A) $(allowed $C) $(grep -c 'HOTSPOT_FWD .*mac-source' $T/rules)" "1 1 2"

sect "a listed device and the sessions around it"
listed() { echo $(grep -c "^filter HOTSPOT_FWD .*-i br1 .*${1^^} -j ACCEPT" $T/rules) $(grep -c "^nat HOTSPOT .*-i br1 .*${1^^} -j RETURN" $T/rules); }
fresh() { kill -9 $(cat /tmp/hotspot_watchdog.pid 2>/dev/null) 2>/dev/null; sleep .2; new_shop; rm -f $T/rules /tmp/active_sessions.txt $D/users.txt $D/coin_bank.txt; open_shop; free_slot; admin whitelist_add mac=$W; }
fresh; start_hotspot; shop_set MAC_RANDOMIZATION_FIX 1; shop_reload; REMOTE_ADDR=10.0.0.12 QUERY_STRING=action=config sh $H/cgi-bin/coin.sh > $T/out 2>/dev/null; K=$(tr -d '\r' < $T/out | sed -n 's/^Set-Cookie: \([^;]*\).*/\1/p'); pay 10.0.0.12 5; status $X; ck "a paying phone changes to the listed address: it has the time" "$(online $A)" 90; K=
later 5500; wait_for '[ -z "$(online $A)" ]' 10; sleep .3; ck "the time ends: still on the list and online" "$(listed $A) $(allowed $A)" "1 1 1"
fresh; pay $X 5; later 5500; : > $T/rules; start_hotspot; sleep 2; ck "the hotspot starts after the paid time ran out" "$(listed $A) $(allowed $A)" "1 1 1"
sed -i "/${A^^}/d" $T/rules; wait_for '[ "$(listed $A)" = "1 1" ]' 15; ck "rules that are gone are put back" "$(listed $A)" "1 1"
sleep 7; ck "and only once" "$(allowed $A)" 1
admin whitelist_del mac=$W; sleep 7; ck "removed from the list: not put back" "$(allowed $A)" 0; kill -9 $(cat /tmp/hotspot_watchdog.pid)

sect "an old iptables that cannot list its rules"
: > $T/rules; rm $F; mv /tmp/b/iptables $T/iptables; printf '#!/bin/sh\ncase " $* " in *" -S "*) exit 2 ;; esac\nexec /tmp/t/iptables "$@"\n' > /tmp/b/iptables; chmod 755 /tmp/b/iptables; for k in 1 2 3; do admin whitelist_add mac=$W; done; ck "added three times" "$(allowed $A)" 1; admin whitelist_del mac=$W; ck "removed" "$(allowed $A)" 0
finish
