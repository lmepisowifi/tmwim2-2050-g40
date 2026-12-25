#!/bin/bash
# Speed limits: every customer gets the own class with the speed of the settings, up and down, the shared speed is divided evenly when the owner wants that,
# and a phone that changes its address or leaves does not keep, or give away, somebody's class.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/hotspot.sh"
X=10.0.0.11; Y=10.0.0.12
kbit() { awk '{ r = $1 + 0; if ($1 ~ /[Gg]bit$/) r *= 1000000; else if ($1 ~ /[Mm]bit$/) r *= 1000; print int(r + .5) }'; }
speed() { awk -v i="$1" -v k=$2 '$2 == "class" && $3 == i { for (n = 5; n < NF; n++) if ($n == k) print $(n + 1) }' $T/tc | kbit | sort -u | tr '\n' ' ' | sed 's/ $//'; }        # CLASS rate|ceil, in kbit
class() { grep -c " class $1 " $T/tc; }; mark() { sed -n "s/^mangle FORWARD .*${1^^} -j MARK --set-xmark \(0x[0-9a-f]*\).*/\1/p" $T/rules | while read -r m; do echo $((m)); done | tr '\n' ' ' | sed 's/ $//'; }
quiet() { rm -f $T/tc.log; }; sync_() { lib restore_qos_sessions; }
# the number of the class comes from the address: 10.0.0.11 is 411
set_up() { new_shop; shop_set GLOBAL_RATE 20mbit PER_USER_RATE 5mbit EQUAL_SHARING_ENABLED 0 QOS_QDISC sfq "$@"; open_shop; lib setup_qos; for m in $A $B; do echo "$m $(($(now) + 9000)) 9000" >> /tmp/active_sessions.txt; done; }

sect "a fixed speed for each customer"
set_up; ck "the shared speed, down and up" "$(speed 1:1 rate) $(speed 2:1 rate)" "20000 20000"; sync_; ck "customer .11: 5 Mbit are guaranteed, all of it when nobody else needs it" "$(speed 1:411 rate) $(speed 1:411 ceil) $(speed 2:411 rate) $(speed 2:411 ceil)" "5000 20000 5000 20000"; ck "and .12" "$(speed 1:412 rate) $(speed 2:412 rate)" "5000 5000"
ck "the uploads of each go to the own class" "$(mark $A) $(mark $B)" "411 412"; ck "and the downloads" "$(grep -c 'filter add dev br1 .*match ip dst 10.0.0.1[12]/32 flowid 2:41[12]$' $T/tc.log)" 2; ck "who has not paid gets the slow lane" "$(class 2:99) $(($(speed 2:99 rate) < 5000))" "1 1"
n=$(wc -l < $T/tc); quiet; sync_; ck "the 30-second check changes nothing that is right" "$(wc -l < $T/tc) $(grep -c 'add\|del\|change' $T/tc.log)" "$n 0"
for r in "5mbps 40000" "512k 512" "2.5mbit 2500"; do set_up PER_USER_RATE "${r% *}" GLOBAL_RATE 1gbit; sync_; ck "the speed '${r% *}'" "$(speed 2:411 rate)" "${r#* }"; done

sect "a speed with a decimal point"
for e in 0 1; do set_up GLOBAL_RATE 12.5mbit EQUAL_SHARING_ENABLED $e; sync_; ck "12.5mbit, Equal Sharing $e" "$(speed 2:411 ceil) $(speed 2:411 rate) $(speed 1:1 rate)" "12500 $([ $e = 0 ] && echo 5000 || echo 6250) 12500"; ck "no lane of the customer is nearly closed" "$(awk '$2 == "class" && $3 ~ /^(411|911):/ { for (n = 5; n < NF; n++) if ($n == "ceil") print $(n + 1) }' $T/tc | kbit | awk '$1 < 4000' | wc -l)" 0; done

sect "Equal Sharing"
set_up EQUAL_SHARING_ENABLED 1; sync_; lib qos_rebalance_equal_share; ck "two customers: half each, and all of it when the other one is idle" "$(speed 2:411 rate) $(speed 2:412 rate) $(speed 1:411 rate) $(speed 2:411 ceil)" "10000 10000 10000 20000"
here 10.0.0.13 $C; echo "$C $(($(now) + 9000)) 9000" >> /tmp/active_sessions.txt; echo "aa:bb:cc:00:00:14 414 0 0 500000000 0 0 $(now)" > /tmp/data_active.txt; here 10.0.0.14 aa:bb:cc:00:00:14; sync_; lib qos_rebalance_equal_share; ck "four, one of them with data: a quarter each" "$(speed 2:411 rate) $(speed 2:412 rate) $(speed 2:413 rate) $(speed 2:414 rate)" "5000 5000 5000 5000"
lib "pause_session $B $(($(now) + 9000)) $(now) 9000"; rm -f /tmp/data_active.txt; lib qos_rebalance_equal_share; ck "two left: half again" "$(speed 2:411 rate) $(speed 2:413 rate)" "10000 10000"

sect "addresses change"
set_up; sync_; lib "del_user_qos $B"; ck "a customer leaves: the class is gone, the other one's is not" "$(class 1:412)$(class 2:412) $(class 1:411)$(class 2:411) $(mark $B)$(mark $A)" "00 11 411"
gone $X; here 10.0.0.31 $A; sync_; ck "a phone gets another address: its own new class and mark, the old class is gone" "$(class 2:431) $(class 2:411) $(mark $A) $(speed 2:431 rate)" "1 0 431 5000"
gone 10.0.0.13; here $X $C; echo "$C $(($(now) + 9000)) 9000" >> /tmp/active_sessions.txt; sync_; ck "the next phone with the old address gets that class for itself" "$(class 2:411) $(mark $C) $(mark $A)" "1 411 431"; lib "del_user_qos $A"; ck "and keeps it when the first one leaves" "$(class 2:411) $(class 2:431) $(mark $C)" "1 0 411"
gone 10.0.0.31; set_up; iptables -t mangle -I FORWARD 1 -i br1 -m mac --mac-source $A -j MARK --set-mark 455; sync_; ck "a mark that was left from an earlier start is replaced" "$(mark $A)" 411

sect "a bigger network"
set_up PORTAL_BITS 23; gone $X; here 10.0.1.40 $A; sync_; c=$(mark $A); ck "10.0.1.40 in a network of 510 addresses has an own class" "$(class 2:$c) $([ "$c" != "$(mark $B)" ] && [ -n "$c" ] && echo own)" "1 own"; people
finish
