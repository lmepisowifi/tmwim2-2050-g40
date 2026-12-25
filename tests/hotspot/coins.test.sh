#!/bin/bash
# A coin gives the right time and is counted as income once and only once: a report sent twice or late, several customers at once, a page that is
# closed, a phone that changes its address, a power cut or a restart while coins are being inserted.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/hotspot.sh"
X=10.0.0.11; Y=10.0.0.12
fresh() { new_shop; open_shop; free_slot; }
fresh; slot

sect "a normal purchase"
tap $X; ck "Insert Coin opens the slot" "$(echo -n $S | wc -c)" 16; ck "nobody is online before paying" "$(allowed $A)" 0
insert $X 5; ck "the page shows the coins and what they buy" "$(f status) $(f amount) $(f minutes)" "active 5 90"; ck "no time before the slot has reported" "$(online $A)$(allowed $A)" 0
report $S 5; ck "P5 buys 90 minutes" "$(f minutes) $(online $A)" "90 90"; ck "the firewall lets the customer through" "$(allowed $A)" 1; ck "income" "$(income)" 5; ck "the time is on flash" "$(cut -d' ' -f1-4 $D/users.txt)" "$A active 5400 5400"
portal $X "poll&sid=$S"; ck "the page is told that it is done" "$(f status) $(f minutes)" "complete 90"
free_slot; pay $X 10; ck "P10 more is added to the running time" "$(online $A) $(allowed $A) $(income)" "300 1 15"
pay $Y 17; ck "P17 = P10 + P5, and P2 are kept for the next time" "$(f minutes) $(online $B) $(saved $B) $(income)" "300 300 2 32"
pay $Y 3; ck "P3 more: with the saved P2 enough for P5" "$(online $B) $(saved $B) $(income)" "390  35"
later 600; pause $X; pay $X 5; ck "coins for paused time: all of it runs" "$(online $A) $(paused $A) $(allowed $A)" "380  1"

sect "nobody can invent a coin"
fresh; tap $X; insert $X 5
post coin_result.sh "sid=$S&amount=50&sig=$(md wrongkey:$S:50:end)"; ck "a report with a wrong key" "$(f error)" "Bad sig"
post coin_result.sh "sid=$S&amount=50&sig=$(md $KEY:$S:5:end)"; ck "another amount than the signed one" "$(f error)" "Bad sig"
post coin_result.sh "sid=$S&amount=5&sig=$(md $KEY:$S:5:end)" $Y; ck "a report from a customer's address" "$(f error)" Forbidden
here 10.0.0.2 aa:bb:cc:00:00:99; report $S 5; ck "the slot's address, but another device" "$(f error)" "MAC mismatch"; here 10.0.0.2 $NM
report 0123456789abcdef 5; ck "a session that never was" "$(f error)" "Session not found"; portal $Y "poll&sid=$S"; ck "another customer cannot read or take over the session" "$(f error)" "Session mismatch"
ck "after all that: no time, no income" "$(online $A)$(online $B)$(cat $D/users.txt 2>/dev/null) $(income)" " 0"; report $S 5; ck "the real report still counts" "$(online $A) $(income)" "90 5"

sect "the coin slot reports more than once"
fresh; pay $X 5; report $S 5; ck "the same report again gives nothing" "$(online $A) $(income)" "90 5"; report $S 5 $A; ck "and by its second way, after a lost connection" "$(f duplicate)" true; ck "credited once" "$(online $A) $(income)" "90 5"
fresh; tap $X; insert $X 5; mkdir /tmp/hotspot_session.lock; echo $$ > /tmp/hotspot_session.lock/pid
(post coin_result.sh "sid=$S&amount=5&sig=$(md $KEY:$S:5:end)" "" o1) & p1=$!; (post coin_result.sh "sid=$S&amount=5&sig=$(md $KEY:$S:5:$A:recover)&recover=1&mac=$A" "" o2) & p2=$!
wait_for '[ "$(ps -ef | grep -c "[c]oin_result.sh")" -ge 2 ]'; sleep .3; rm -rf /tmp/hotspot_session.lock; wait $p1 $p2; ck "two reports at the same moment" "$(online $A) $(income) $(cat $T/o1 $T/o2 | grep -c duplicate)" "90 5 1"
for i in 1 2 3 4 5 6 7 8; do m=aa:bb:cc:00:01:0$i; here 10.0.0.10$i $m; s=$(md $i | cut -c1-16); echo "$m $(now) $(now) 1" > /tmp/coin_sessions/$s; P="$P $s"; done
fresh; mkdir -p /tmp/coin_sessions; i=0; for s in $P; do i=$((i + 1)); echo "aa:bb:cc:00:01:0$i $(now) $(now) 1" > /tmp/coin_sessions/$s; done
W=; for s in $P; do for k in 1 2; do (post coin_result.sh "sid=$s&amount=7&sig=$(md $KEY:$s:7:end)" "" "p$s$k") & W="$W $!"; done; done; wait $W
ck "eight customers pay P7 at once, every report comes twice: everybody has 90 minutes" "$(for i in 1 2 3 4 5 6 7 8; do online aa:bb:cc:00:01:0$i; done | sort | uniq -c | tr -s ' ')" " 8 90"
ck "and P2 saved" "$(sort $D/coin_bank.txt | cut -d' ' -f2 | uniq -c | tr -s ' ')" " 8 2"; ck "income once" "$(income)" 56; ck "all are on flash" "$(grep -c ' active 5400 ' $D/users.txt)" 8; ck "all are let through" "$(grep -c 'HOTSPOT_FWD .*aa:bb:cc:00:01:0. -j ACCEPT' -i $T/rules)" 8

sect "the slot is busy"
fresh; tap $X; s1=$S; insert $X 5; later 25; insert $X 10; later 25; insert $X 15; ck "inserting for longer than a minute: a second customer has to wait" "$(portal $Y start; f queued)" true; portal $X "poll&sid=$s1"; ck "and does not end the first one's session" "$(f status) $(f amount)" "active 15"
report $s1 15; ck "who gets the time for all coins" "$(online $A) $(income)" "300 15"; free_slot; tap $Y; ck "then the second one's turn" "$(echo -n $S | wc -c)" 16
fresh; echo 1 > $T/n.lost; portal $X start; rm $T/n.lost; ck "the slot's answer to Insert Coin gets lost: the customer is told" "$(f error | grep -ci offline)" 1; wait_for '[ ! -f $T/n.sid ]' 10; ck "and the slot is closed again, not blocked for everybody" "$(ls $T/n.sid 2>/dev/null)" ""

sect "the customer closes the page"
fresh; tap $X; insert $X 5; later 200; portal $Y start; ck "the slot waits for the page, nobody else gets it" "$(f queued)" true; later 140; report $S 5; ck "the report comes after 340 seconds: the time is credited" "$(online $A) $(income)" "90 5"
fresh; tap $X; s1=$S; insert $X 5; later 400; free_slot; tap $Y; ck "it never comes: the next customer gets the slot" "$(echo -n $S | wc -c)" 16; ck "the coins are saved for the first one" "$(saved $A) $(income)" "5 5"
report $s1 5 $A; ck "a very late report gives nothing twice" "$(f duplicate) $(online $A) $(saved $A) $(income)" "true  5 5"
report $S 0; free_slot; tap $X; ck "the saved coins count at the next Insert Coin" "$(f amount) $(f minutes)" "5 90"

sect "the phone changes its MAC address while coins are being inserted"
fresh; shop_set MAC_RANDOMIZATION_FIX 1; shop_reload; REMOTE_ADDR=$X QUERY_STRING=action=config sh $H/cgi-bin/coin.sh > $T/out 2>/dev/null; K=$(tr -d '\r' < $T/out | sed -n 's/^Set-Cookie: \([^;]*\).*/\1/p'); tap $X; insert $X 10; gone $X; rm -f /tmp/hotspot_ip_map.txt
portal 10.0.0.13 "poll&sid=$S"; ck "the page goes on" "$(f status) $(f amount)" "active 10"; report $S 10 $A; ck "the new address gets the time, not the old one" "$(online $C)/$(online $A)" 210/; K=; people

sect "power cut and restart while coins are being inserted"
fresh; tap $X; insert $X 10; ck "the coins are on flash before anything is credited" "$(cut -d' ' -f2,3 $D/coin_pending/$S)" "$A 10"
cp $H/income.sh $T/i.sh; printf '#!/bin/sh\nkill -9 $PPID\n' > $H/income.sh; report $S 10 > /dev/null 2>&1; cp $T/i.sh $H/income.sh; ck "a cut right after the time was credited leaves nothing to credit again" "$(online $A) $(ls $D/coin_pending | wc -l)" "210 0"
# what startup.sh does with the coins of the flash: the same program, without a network address
replay() { OUT=$(COIN_BOOT_REPLAY=1 REMOTE_ADDR= SID=$1 AMOUNT=$2 SIG=$(md $KEY:$1:$2:$A:recover) RECOVER_MAC=$A NODE_ID=1 sh $H/cgi-bin/coin_result.sh 2>/dev/null | tail -n 1); }
fresh; tap $X; insert $X 5; s1=$S; rm -rf /tmp/coin_*; shop_reload; mkdir -p /tmp/coin_sessions; replay $s1 5; ck "the router alone restarted: the coins it knew are credited at the start" "$(online $A) $(income)" "90 5"
report $s1 10 $A; ck "another P5 fell while it was off: they are added when the slot reports" "$(online $A) $(income)" "180 10"; report $s1 10 $A; ck "once" "$(online $A) $(income)" "180 10"
fresh; tap $X; insert $X 5; s1=$S; lib coin_state_tidy; report $s1 5; ck "the hotspot restarted (an update): the coin session goes on" "$(online $A) $(income)" "90 5"
lib coin_state_tidy; report $s1 5; ck "and a repeated report after the restart gives nothing twice" "$(online $A) $(income)" "90 5"; report $s1 5 $A; ck "nor does the second way" "$(online $A) $(income)" "90 5"
finish
