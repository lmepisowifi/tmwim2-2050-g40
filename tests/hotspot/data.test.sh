#!/bin/bash
# Data rates: a customer gets the megabytes that were paid for, pays only for the own traffic, is cut off when they are used up and not earlier, and pause,
# switching between time and data, a restart of the hotspot and a power cut keep the rest.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/hotspot.sh"
X=10.0.0.11; Y=10.0.0.12
MB() { echo $(($1 * 1000000)); }
use() { echo $(MB $2) > $T/up.$1; echo $(MB $3) > $T/down.$4; }          # what the counters say so far: MAC, MB up, MB down, the class of the address (411 = .11)
tick() { later 1; lib 'data_env_init; data_tick "" force; data_handle_events "$DATA_EVENTS"'; }
shop() { new_shop; shop_set COIN_RATES "" DATA_RATES "5:500:0 10:1200:0"; open_shop; free_slot; }
shop; slot

sect "buying and using"
pay $X 5; ck "P5 buys 500 MB" "$(f data_bytes) $(running $A) $(data $A) $(allowed $A) $(income)" "500000000 500 500 1 5"; use $A 0 0 411; tick; use $A 20 100 411; tick; ck "120 MB used" "$(running $A)" 380; status $X; ck "the portal shows it" "$(f data_remaining)" 380000000
pay $X 10; ck "P10 more are added" "$(running $A) $(allowed $A)" "1580 1"; pay $Y 5; use $B 0 0 412; tick; use $B 0 50 412; tick; ck "each customer pays for the own traffic" "$(running $A) $(running $B)" "1580 450"
tick; tick; ck "without traffic nothing goes" "$(running $A) $(running $B)" "1580 450"; use $B 0 10 412; tick; use $B 0 30 412; tick; ck "the counters began again at 0: only the new traffic counts" "$(running $B)" 420

sect "pause and switch"
use $A 30 100 411; pause $X; ck "paused: the last bytes are counted, the rest is on flash, closed" "$(running $A) $(data $A) $(allowed $A)" " 1570 0"; later 90000; tick; ck "a day later nothing is gone" "$(data $A)" 1570; signin $X resume=1; ck "resumed" "$(running $A) $(allowed $A)" "1570 1"; signin $X resume=1; ck "a second tap on Resume adds nothing" "$(running $A) $(allowed $A)" "1570 1"
shop_set COIN_RATES "5:90:0"; shop_reload; echo "$A 5" > $D/coin_bank.txt; portal $X "convert&to=time"; ck "time bought meanwhile waits" "$(paused $A) $(running $A)" "90 1570"; signin $X "resume=1&mode=time"; ck "switched to time: data waits" "$(online $A) $(running $A) $(data $A) $(allowed $A)" "90  1570 1"
later 600; signin $X "resume=1&mode=data"; ck "and back: the time waits" "$(paused $A) $(online $A) $(running $A) $(allowed $A)" "80  1570 1"; signin $X "resume=1&mode=gold"; ck "nonsense changes nothing" "$(f ok) $(paused $A) $(running $A)" "false 80 1570"

sect "used up"
use $A 0 0 411; tick; use $A 0 1600 411; tick; wait_for '[ -z "$(running $A)" ]' 5; ck "cut off, and nothing is left on flash" "$(running $A)$(data $A) $(allowed $A)" " 0"; ck "the time that was bought is still there" "$(paused $A)" 80; ck "others stay online" "$(allowed $B)" 1; status $X; ck "the portal shows no data" "$(f data_remaining | sed s/none/0/)" 0
pause $Y; admin remove_user "mac=$A"; lib 'data_flush_all; backup_data_file'; signin $Y resume=1; use $B 0 0 412; tick; use $B 0 900 412; tick; rm -f /tmp/data_active.txt; lib restore_data_file_from_backup; ck "the last data customer is done: the backup does not bring the data back" "$(data $B)" ""; power_cut; open_shop; lib restore_data_file_from_backup; ck "after a power cut neither" "$(data $B)" ""

sect "somebody else's traffic"
shop; pay $X 5; use $A 0 0 411; tick; here $X $B; tick; use $A 0 300 411; tick; ck "the phone left and its address went to another phone: not charged" "$(running $A)" 500; people

sect "a Valid limit"
new_shop; shop_set COIN_RATES "" DATA_RATES "5:500:600 10:1200:0"; open_shop; free_slot; pay $X 5; pause $X; later 30000; signin $X resume=1; ck "back in time" "$(running $A)" 500; pause $X; later 40000; signin $X resume=1; ck "too late" "$(running $A) $(allowed $A)" " 0"
pay $X 5; pause $X; pay $X 10; pause $X; later 40000; signin $X resume=1; ck "data without a limit stays" "$(running $A)" 1200

sect "restart and power cut with the real hotspot"
shop; start_hotspot; pay $X 5; use $A 0 0 411; sleep 1.5; later 5; use $A 0 100 411; wait_for '[ "$(running $A)" = 400 ]' 10; ck "the hotspot meters by itself" "$(running $A)" 400
later 301; wait_for '[ "$(data $A)" = 400 ]' 10; ck "every 5 minutes it is saved" "$(data $A)" 400
lib cleanup_old_hotspot; start_hotspot; ck "the hotspot restarted (an update): still online with the same data" "$(running $A) $(allowed $A)" "400 1"
power_cut; start_hotspot; ck "a power cut: offline, but the data is there" "$(running $A) $(data $A) $(allowed $A)" " 400 0"; signin $X resume=1; ck "and Resume works" "$(running $A) $(allowed $A)" "400 1"
use $A 0 0 411; sleep 1.5; later 5; use $A 0 450 411; wait_for '[ "$(allowed $A)" = 0 ]' 15; ck "used up: the hotspot closes it by itself" "$(allowed $A) $(running $A)$(data $A)" "0 "
finish
