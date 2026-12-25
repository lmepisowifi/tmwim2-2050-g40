#!/bin/bash
# Paid time: pause and resume keep every minute, a "Valid" limit ends only the time it belongs to and stands still while the router is off, time that ran out
# closes the internet, and a phone that changes its address keeps its time but does not get it twice.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/hotspot.sh"
X=10.0.0.11; Y=10.0.0.12; Z=10.0.0.13
new_shop; open_shop; slot

sect "pause and resume"
pay $X 5; later 1800; status $X; ck "the portal shows what is left" "$(f logged_in) $(f remaining)" "true 3600"; pause $X; ck "paused: closed, 60 minutes kept" "$(f ok) $(online $A) $(paused $A) $(allowed $A)" "true  60 0"
status $X; ck "the portal shows the paused time" "$(f has_paused) $(f remaining)" "true 3600"; later 90000; ck "a day later nothing is gone" "$(paused $A)" 60
signin $X resume=1; ck "resumed" "$(f remaining) $(online $A) $(paused $A) $(allowed $A)" "3600 60  1"; signin $X resume=1; ck "a second tap on Resume adds nothing" "$(online $A) $(allowed $A)" "60 1"
pause $X; pause $X; ck "a second tap on Pause loses nothing" "$(paused $A) $(allowed $A)" "60 0"; pause $Y; ck "somebody without time cannot pause" "$(f ok)" false; signin $Y resume=1; ck "or resume" "$(f error) $(online $B)" "no_paused_session "
for q in "resume=0" "resume=2" "resume=00&free=1"; do signin $Y "$q"; ck "'$q' opens nothing" "$(allowed $B) $(online $B)" "0 "; done

sect "the owner adds and takes time"
signin $X resume=1; admin add_time "mac=$A&minutes=30"; ck "30 minutes more while online" "$(js 'd["ok"]') $(online $A)" "True 90"; admin remove_time "mac=$A&minutes=60"; ck "60 less" "$(online $A)" 30; pause $X
admin add_time "mac=$A&minutes=30"; ck "more while paused: still paused" "$(paused $A) $(online $A)" "60 "; signin $X resume=1; admin kick "mac=$A"; ck "Kick: offline, but the time is kept" "$(allowed $A) $(paused $A)" "0 60"; admin sessions; has "the Sessions page shows the customer" "$OUT" "$A"
admin remove_user "mac=$A"; ck "Remove: gone" "$(paused $A)$(online $A)" ""

# P5 = 90 minutes, to be used within 9 hours
sect "a Valid limit"
valid() { new_shop; shop_set COIN_RATES "5:90:540 10:210:0"; open_shop; free_slot; }
valid; pay $X 5; later 1800; pause $X; later 28000; signin $X resume=1; ck "back in time: the rest is there" "$(online $A)" 60
valid; pay $X 5; later 1800; pause $X; later 31000; status $X; ck "too late: the portal shows no time" "$(f remaining)" 0; signin $X resume=1; ck "and nothing is resumed" "$(online $A) $(allowed $A)" " 0"
valid; pay $X 5; pause $X; pay $X 10; pause $X; later 40000; signin $X resume=1; ck "time without a limit stays when the other one's limit passes" "$(online $A)" 210
valid; pay $X 5; later 600; pause $X; later 33000; pay $X 5; ck "a coin after the limit buys its own time only" "$(online $A)" 90
valid; pay $X 5; later 600; pause $X; later 33000; echo "GOOD1 3600" > $D/vouchers.txt; signin $X voucher=GOOD1; ck "so does a voucher" "$(online $A)" 60
valid; shop_set DATA_RATES "5:500:0"; shop_reload; echo "$A 5" > $D/coin_bank.txt; portal $X "convert&to=time"; later 600; pause $X; later 33000; echo "$A 5" > $D/coin_bank.txt; portal $X "convert&to=time"; ck "and converted coins" "$(mins $A)" 90
# the router was off or restarted: another boot, and the uptime starts again
boot() { local n=$(($(sed 's/.*-0*//' $T/boot) + 1)); printf '11111111-1111-4111-8111-%012d\n' $n > $T/boot; rm -f /tmp/rate_validity_live.txt /tmp/active_sessions.txt $T/rules; clock 1$n$n$n; open_shop; }
valid; pay $X 5; later 1800; pause $X; boot; later 36000; status $X; ck "a restart while paused: the limit stands still until the customer is back" "$(f remaining)" 3600; signin $X resume=1; ck "10 hours later all of it is there" "$(online $A)" 60; pause $X; later 32000; signin $X resume=1; ck "from then on the limit counts again" "$(online $A)" ""

sect "time that has run out"
new_shop; open_shop; free_slot; pay $X 5; pay $Y 10; start_hotspot; ck "both online after the start of the hotspot" "$(allowed $A) $(allowed $B)" "1 1"; later 5000; ck "not yet" "$(allowed $A)" 1; later 460; wait_for '[ "$(allowed $A)" = 0 ] && [ -z "$(online $A)" ]' 15; ck "90 minutes are over: closed" "$(allowed $A) $(online $A)$(paused $A)" "0 "; ck "the other customer stays online" "$(allowed $B) $(online $B)" "1 119"
wait_for 'grep -q ^session_expired $T/alerts' 5; ck "the owner is told once" "$(grep -c ^session_expired $T/alerts)" 1; status $X; ck "the portal says it is over" "$(f logged_in) $(f has_paused)" "false none"
pay $X 5; ck "a new coin opens it again" "$(allowed $A) $(online $A)" "1 90"; later 1200; sleep 2; ck "a running hotspot leaves it alone" "$(allowed $A) $(online $A) $(online $B)" "1 70 99"
kill -9 $(cat /tmp/hotspot_watchdog.pid)

sect "the phone changes its MAC address"
new_shop; shop_set MAC_RANDOMIZATION_FIX 1; open_shop; free_slot; pay $X 5; REMOTE_ADDR=$X sh $H/cgi-bin/status.sh > $T/out 2>/dev/null; K=$(tr -d '\r' < $T/out | sed -n 's/^Set-Cookie: \([^;]*\).*/\1/p'); ck "the portal gives the phone a cookie" "$([ -n "$K" ] && echo yes)" yes
gone $X; status $Z; ck "the new address has the time" "$(f logged_in) $(online $C) $(allowed $C)" "true 90 1"; ck "the old one has nothing" "$(online $A) $(paused $A) $(allowed $A)" "  0"
people; echo "$A paused 1200 1500 20m" >> $D/users.txt; gone $Z; status $X; ck "back to an address with paused time: both are added" "$(online $A) $(online $C) $(allowed $A)" "110  1"
K=
finish
