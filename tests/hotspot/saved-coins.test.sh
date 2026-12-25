#!/bin/bash
# Coins that did not buy anything yet stay the customer's: with time and data rates the customer chooses and converts some or all of them, never more than
# there are. Opening the slot again and again without a coin gets a pause (anti-troll), and any coin or conversion ends it.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/hotspot.sh"
X=10.0.0.11
bank() { new_shop; shop_set DATA_RATES "5:500:0 10:1200:0"; open_shop; [ -z "$1" ] || echo "$A $1" > $D/coin_bank.txt; }
conv() { portal $X "convert&to=$1${2+&amount=$2}"; }
empty() { local i; for i in $(seq ${1:-1}); do free_slot; tap $X; [ -z "$S" ] || report $S 0; done; free_slot; }          # Insert Coin and Done, without a coin
suspended() { portal $X config; f suspended; }
bank; slot

sect "time and data rates: the customer chooses"
pay $X 5; ck "coins are kept until the customer chooses" "$(f choose) $(saved $A) $(online $A)$(running $A)" "true 5 "; ck "they are income already" "$(income)" 5
conv time 5; ck "converted to time: online" "$(f ok) $(f minutes) $(online $A) $(allowed $A) $(saved $A)" "true 90 90 1 "; ck "and not income a second time" "$(income)" 5
bank 20; conv time; ck "without an amount: all of them" "$(f minutes) $(f banked) $(saved $A)" "420 0 "
bank 20; conv time 5; ck "P5 of P20" "$(f minutes) $(f banked) $(saved $A) $(online $A)" "90 15 15 90"; conv time 10; ck "P10 more" "$(f banked) $(online $A)" "5 300"
bank 23; conv time 12; ck "P12 of P23: only P10 buy something, P13 are left" "$(f minutes) $(saved $A)" "210 13"
bank 20; conv data 5; ck "to data" "$(f data_bytes) $(saved $A) $(running $A) $(data $A) $(allowed $A)" "500000000 15 500 500 1"; conv time 10; ck "then P10 to time, which waits while data is running" "$(saved $A) $(paused $A) $(running $A)" "5 210 500"

sect "refused, and nothing is taken"
bank 20; for x in "4 below_minimum" "21 not_enough" "0 bad_amount" "-5 bad_amount" "5.5 bad_amount" "05 bad_amount" "abc bad_amount" " bad_amount" "9999999 bad_amount" "5%20 bad_amount"; do conv time "${x% *}"; ck "convert '${x% *}'" "$(f error) $(saved $A) $(online $A)" "${x##* } 20 "; done
conv gold 5; ck "to something else" "$(f error) $(saved $A)" "bad_type 20"; conv time 20; conv time 5; ck "nothing left" "$(f error) $(online $A)" "no_coins 420"
bank 20; (REMOTE_ADDR=$X REQUEST_METHOD=GET QUERY_STRING="action=convert&to=time&amount=10" sh $H/cgi-bin/coin.sh > $T/c1 2>/dev/null) & p1=$!; (REMOTE_ADDR=$X REQUEST_METHOD=GET QUERY_STRING="action=convert&to=time&amount=15" sh $H/cgi-bin/coin.sh > $T/c2 2>/dev/null) & wait $p1 $!
ck "two conversions at once for P25 of P20: only one is done" "$(cat $T/c1 $T/c2 | grep -c '"ok":true') $(($(saved $A) * 100 + $(online $A)))" "1 $([ "$(saved $A)" = 10 ] && echo 1210 || echo 800)"

sect "opened again and again without a coin"
bank; shop_set DATA_RATES ""; shop_reload; empty 2; ck "twice: not yet" "$(suspended)" false; empty; ck "three times: a break" "$(suspended)" true; portal $X start; ck "Insert Coin is refused" "$(f sid)" none; portal 10.0.0.12 start; ck "others are not" "$(f sid | wc -c)" 17; report "$(f sid)" 0; ck "one message to the owner" "$(sleep .2; grep -c '^anti_troll' $T/alerts)" 1
later 61; ck "after the break it works again" "$(suspended)" false; free_slot; pay $X 5; ck "with the full time" "$(online $A)" 90
echo "$A 1" > $D/coin_bank.txt; empty 3; ck "one saved peso does not help around it" "$(suspended) $(saved $A)" "true 1"
bank; shop_set DATA_RATES ""; shop_reload; empty 2; pay $X 1; ck "a coin counts as a real customer, although it buys nothing yet" "$(saved $A)" 1; empty 2; ck "the count starts again" "$(suspended)" false
bank 5; empty 3; ck "with a choice to make it is the same" "$(suspended) $(saved $A)" "true 5"; conv time; ck "converting works during the break, and ends it" "$(online $A) $(suspended)" "90 false"
new_shop; open_shop; echo "$A 5" > $D/coin_bank.txt; tap $X; report $S 0; ck "saved coins that are enough: Done without a new coin buys the time" "$(f minutes) $(online $A) $(saved $A)" "90 90 "; empty 2; ck "and is not a strike" "$(suspended)" false
new_shop; open_shop; admin coin_strike_set enabled=0; empty 4; ck "switched off by the owner: no break" "$(suspended)" false
new_shop; open_shop; conv time 5; ck "time rates only: there is nothing to convert" "$(f ok)" none
finish
