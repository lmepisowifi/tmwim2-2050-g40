#!/bin/bash
# Free WiFi: the minutes the owner allows, once per waiting time and device, also when two taps come at once or the phone changes its address, and it ends.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/hotspot.sh"
X=10.0.0.11; Y=10.0.0.12; Z=10.0.0.13
shop() { new_shop; at '2026-05-10 12:00'; shop_set FREE_WIFI_ENABLED 1 FREE_WIFI_MINUTES 10 FREE_WIFI_COOLDOWN 1440 FREE_WIFI_EXPIRY_MODE none "$@"; open_shop; }
shop FREE_WIFI_ENABLED 0; signin $X free=1; ck "off, as shipped: refused" "$(f error) $(allowed $A)" "free_disabled 0"
shop; status $X; ck "the portal offers it" "$(f free_wait)" 0; signin $X free=1; ck "10 minutes" "$(f ok) $(f remaining) $(online $A) $(allowed $A)" "true 600 10 1"; ck "it is no income" "$(income)" 0; signin $X free=1; ck "a second tap adds nothing" "$(f error) $(online $A)" "already_online 10"
later 300; pause $X; signin $X free=1; ck "pausing does not give another turn" "$(f error) $(paused $A)" "free_wait 5"; signin $X resume=1; later 86400; signin $X resume=1; ck "the day after: a new turn" "$(signin $X free=1; f ok)" true
shop; today; echo "$A $(($(date +%s) - 300)) 1" > $D/free_claims.txt; status $X; ck "the portal says how long to wait" "$((($(f free_wait) + 30) / 60))" 1435
shop; for k in 1 2 3; do (printf free=1 | REMOTE_ADDR=$X REQUEST_METHOD=POST CONTENT_LENGTH=6 sh $H/cgi-bin/login.sh > $T/w$k 2>/dev/null) & W="$W $!"; done; wait $W; ck "three taps at the same moment: one turn" "$(cat $T/w? | grep -c '"ok":true') $(online $A) $(allowed $A)" "1 10 1"
shop FREE_WIFI_COOLDOWN 0; signin $X free=1; admin remove_user "mac=$A"; later 9000000; signin $X free=1; ck "once per device, when the owner sets it so" "$(f error)" free_wait; signin $Y free=1; ck "others can" "$(f ok)" true
shop; unset_date; signin $X free=1; ck "the date is not known after a power cut: not now" "$(f error) $(allowed $A)" "clock_not_ready 0"; at '2026-05-10 13:00'; rm /tmp/internet_up; signin $X free=1; ck "without internet the turn is not used up" "$(f error)" no_internet; : > /tmp/internet_up; signin $X free=1; ck "with it, it works" "$(f ok)" true
shop; echo "$A paused 1200 1200 20m" > $D/users.txt; signin $X free=1; ck "paused paid time: both" "$(online $A)" 30

sect "it ends"
for how in "free=1" "resume=0&free=1" "voucher=V"; do shop; printf 'V1 600\nV2 600\n' > $D/vouchers.txt; admin whitelist_add mac=$B; k=0; for m in $A $B; do echo "$m $(now) 300" >> /tmp/active_sessions.txt; iptables -t nat -I HOTSPOT 1 -m mac --mac-source $m -j RETURN; iptables -I HOTSPOT_FWD 1 -m mac --mac-source $m -j ACCEPT; done
    h=$how; [ "$how" = voucher=V ] && h=voucher=V1; signin $X "$h"; r=$(f ok); signin $Y "${h/V1/V2}"; ck "$how in the very second in which the old session ends" "$r $(f ok)" "true true"; start_hotspot; later 700; wait_for '[ -z "$(online $A)$(online $B)" ]' 10; ck "  afterwards it is closed, but a device on the whitelist stays online" "$(allowed $A) $(allowed $B)" "0 1"; kill -9 $(cat /tmp/hotspot_watchdog.pid); done

sect "the phone changes its MAC address"
shop MAC_RANDOMIZATION_FIX 1; REMOTE_ADDR=$X sh $H/cgi-bin/status.sh > $T/out 2>/dev/null; K=$(tr -d '\r' < $T/out | sed -n 's/^Set-Cookie: \([^;]*\).*/\1/p'); signin $X free=1; admin remove_user "mac=$A"; gone $X; signin $Z free=1; ck "a new address gives no new turn" "$(f ok) $(f error)" "false free_wait"; people; gone $Z; signin $X free=1; ck "nor does going back" "$(f error)" free_wait; K=; people
finish
