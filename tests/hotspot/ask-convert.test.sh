#!/bin/bash
# "Ask before converting coins" with only time or only data rates: nothing is granted until the customer converts, and no coin is lost or spent twice.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/hotspot.sh"
X=10.0.0.11
fresh() { new_shop; shop_set "$@"; open_shop; free_slot; slot; }

sect "off: as before"
fresh ASK_CONVERT 0; pay $X 5; ck "coins become time by themselves" "$(online $A) $(saved $A)" "90 "; portal $X "convert&to=time"; ck "there is no conversion" "$(f minutes)" none

sect "time only"
fresh ASK_CONVERT 1
portal $X config; ck "the page is told to ask" "$(f ask_convert)" true
free_slot; tap $X; insert $X 7; report $S 7; ck "nothing is granted at once: the coins are saved" "$(online $A)$(allowed $A) $(saved $A) $(income)" "0 7 7"
report $S 7; ck "a second report changes nothing" "$(saved $A) $(income)" "7 7"
portal $X "poll&sid=$S"; ck "the page opens the choice" "$(f status) $(f choose) $(f preview_minutes)" "complete true 90"
portal $X "convert&to=data"; ck "there is no data to buy" "$(f error) $(saved $A)" "type_disabled 7"
portal $X "convert&to=time"; ck "converted: online, the rest stays saved" "$(online $A) $(allowed $A) $(saved $A)" "90 1 2"
portal $X "convert&to=time"; ck "a second tap cannot spend them again" "$(f error) $(online $A) $(saved $A)" "below_minimum 90 2"
pay $X 5; portal $X "convert&to=time&amount=5"; ck "part of the coins, while running: the time is added" "$(online $A) $(saved $A) $(income)" "180 2 12"

sect "data only"
fresh ASK_CONVERT 1 COIN_RATES "" DATA_RATES "5:500"
pay $X 5; ck "nothing is granted at once" "$(running $A)$(data $A) $(saved $A)" " 5"
portal $X "convert&to=time"; ck "there is no time to buy" "$(f error)" type_disabled
portal $X "convert&to=data"; ck "converted to data" "$(running $A) $(saved $A) $(allowed $A)" "500  1"

sect "the setting is switched off with coins saved"
fresh ASK_CONVERT 1; pay $X 5; shop_set ASK_CONVERT 0; shop_reload; pay $X 5; ck "they count with the next coins" "$(online $A) $(saved $A) $(income)" "210  10"
finish
