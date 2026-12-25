#!/bin/bash
# Balances, saved coins, vouchers and income survive a power cut, a damaged file and a full flash. Time that was used up does not come back.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/hotspot.sh"
X=10.0.0.11; Y=10.0.0.12
new_shop; at '2026-05-10 12:00'; shop_set COIN_RATES "5:90:0 10:210:0" DATA_RATES ""; slot

sect "a power cut with the real hotspot"
start_hotspot; pay $X 10; pay $Y 7; later 600; pause $Y; echo "KEEP1 3600" > $D/vouchers.txt; ck "one online, one paused" "$(online $A) $(paused $B) $(saved $B)" "200 80 2"
later 301; wait_for '[ "$(awk -v m=$A "\$1==m{print \$3}" $D/users.txt)" -lt 11800 ]' 10; ck "every 5 minutes the time left is saved" "$(awk -v m=$A '$1==m { print int($3/60) }' $D/users.txt)" 194; wait_for '[ -s $D/users.txt_backup_a ] && [ -s $D/users.txt_backup_b ]' 5; ck "with a copy, and the income too" "$(ls $D/users.txt_backup_[ab] $D/income.env_backup_[ab] 2>/dev/null | grep -c .)" 4
tap $X; insert $X 5; sleep .2; power_cut; start_hotspot
ck "after the power cut nobody is online" "$(allowed $A) $(allowed $B) $(online $A)" "0 0 "; ck "both have their time, paused" "$(paused $A) $(paused $B)" "195 80"; ck "saved coins, vouchers and income" "$(saved $B) $(grep -c KEEP1 $D/vouchers.txt) $(income)" "2 1 17"
# what startup.sh does with the coins that were in the slot
s=$(ls $D/coin_pending | head -n 1); ck "the coins of the interrupted session are on flash" "$(cut -d' ' -f2,3 $D/coin_pending/$s)" "$A 5"; sed -n '/^    # --- STEP 1.5b/,/^    ) &/p' $L/startup.sh | sed 's/^    ) &/    )/' > $T/replay.sh; sh $T/replay.sh; ck "and are credited at the start, once" "$(online $A) $(income) $(ls $D/coin_pending | wc -l)" "285 22 0"
sh $T/replay.sh; ck "  not again" "$(online $A) $(income)" "285 22"; signin $Y resume=1; ck "Resume works for the other one" "$(online $B) $(allowed $B)" "80 1"

sect "a damaged file"
power_cut; : > $D/users.txt; : > $D/income.env; start_hotspot; ck "both files are empty after the cut: the copies are used" "$([ "$(paused $A)" -gt 100 ] && echo time) $([ "$(income)" -ge 17 ] && echo income)" "time income"
power_cut; cp $D/users.txt $T/good; for i in a b; do { echo "garbage"; echo "aa:bb:cc:00:00:99 paused -5 x"; cat $T/good; echo "$B pau"; } > $D/users.txt_backup_$i; done; : > $D/users.txt; start_hotspot; ck "a copy that is damaged too: only its good lines" "$(grep -c . $D/users.txt) $(grep -c 'garbage\|:99\|pau$' $D/users.txt)" "$(grep -c . $T/good) 0"

sect "time that was used up"
admin remove_user "mac=$A"; admin remove_user "mac=$B"; pay $X 5; later 301; wait_for 'grep -q "^$A" $D/users.txt_backup_a && grep -q "^$A" $D/users.txt_backup_b || { later 301; sleep 1; false; }' 10; later 6000; wait_for '[ -z "$(cat $D/users.txt)" ]' 10; ck "the last customer is done, the list is empty" "$(cat $D/users.txt)" ""; sleep 1.5; ck "a second later still" "$(cat $D/users.txt)" ""
power_cut; start_hotspot; ck "and after a power cut" "$(cat $D/users.txt)" ""; kill -9 $(cat /tmp/hotspot_watchdog.pid)

sect "Pause on boot is switched off"
for how in "5 coin" "0 voucher" "0 resume" "0 admin"; do new_shop; shop_set PAUSE_ON_BOOT 0; at '2026-05-10 12:00'; echo "$A active 18000 18000 5h 0m" > $D/users.txt; echo "FREE1 600" > $D/vouchers.txt; open_shop; free_slot
    case $how in *coin) pay $X 5 ;; *voucher) signin $X voucher=FREE1 ;; *resume) signin $X resume=1 ;; *) admin add_time "mac=$A&minutes=10" ;; esac; ck "5 hours from before the power cut, then ${how#* }: added up" "$(mins $A)" "$(case $how in *coin) echo 390 ;; *resume) echo 300 ;; *) echo 310 ;; esac)"; done

sect "the flash is full"
new_shop; mount -t tmpfs -o size=512k t $D; at '2026-05-10 12:00'; shop_set DATA_RATES "5:500:0"; shop_set COIN_RATES "5:90:600"; b=$(cat $T/boot)
for i in $(seq 10 59); do echo "aa:bb:cc:00:02:$i paused 18000 18000 5h 0m" >> $D/users.txt; echo "aa:bb:cc:00:02:$i 18000 $(($(now) - 50)) $(($(now) + 90000)) $b" >> $D/rate_validity.txt; echo "aa:bb:cc:00:01:$i 500000000 900000000 data" >> $D/data_balances.txt; echo "aa:bb:cc:00:03:$i 4" >> $D/coin_bank.txt; done
sh $H/income.sh add 98000; open_shop; free_slot; count() { echo $(grep -c . $D/users.txt $D/rate_validity.txt $D/data_balances.txt $D/coin_bank.txt | cut -d: -f2) $(income); }; ck "before" "$(count)" "50 50 50 50 98000"
echo "$A $(($(now) + 5000)) 5000" > /tmp/active_sessions.txt; echo "aa:bb:cc:00:01:10 505 10 10 300000000 0 0 $(now)" > /tmp/data_active.txt
dd if=/dev/zero of=$D/fill bs=1k count=1000 2>/dev/null; lib '_lock; sync_to_persistent_db; rv_snapshot_live '$(now)'; data_flush_all; backup_users_file; backup_income_file; backup_data_file; _users_file_replace_excl aa:bb:cc:00:02:10; _unlock'; ck "the 5-minute save: nobody loses anything" "$(count)" "50 50 50 50 98000"
sh $H/income.sh add 5; ck "the income of before is kept" "$(($(income) >= 98000))" 1; echo "aa:bb:cc:00:03:10 $(now) $(now) 1" > /tmp/coin_sessions/00112233445566aa; report 00112233445566aa 1; ck "a coin: nothing is lost, and nothing is called saved that is not" "$(count | cut -d' ' -f1-4) $([ "$(f banked)" = "$(saved aa:bb:cc:00:03:10)" ] || [ "$(f banked)" = none ] && echo true)" "50 50 50 50 true"
rm -f $D/fill /tmp/hotspot_data_empty_expected; lib '_lock; sync_to_persistent_db; data_flush_all; _unlock'; ck "with room again it saves" "$(grep -c . $D/users.txt) $(data aa:bb:cc:00:01:10)" "51 300"; umount $D
finish
