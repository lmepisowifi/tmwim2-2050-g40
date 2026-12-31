# A running session whose firewall rule is gone gets it back; a paused, ended or cut-off one does not.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/hotspot.sh"
new_shop; open_shop
UA=AA:BB:CC:00:00:11; UB=AA:BB:CC:00:00:12
rule() { grep -cxF -- "$1" $T/rules; }; fw() { rule "filter HOTSPOT_FWD -m mac --mac-source $1 -j ACCEPT"; }; nat() { rule "nat HOTSPOT -m mac --mac-source $1 -j RETURN"; }
check() { lib 'if sessions_short; then echo short; restore_missing_rules; else echo whole; fi'; }
echo "$A $(($(now) + 600)) 600" > /tmp/active_sessions.txt
ck "a session without its rules is noticed" "$(check)" short
ck "and gets both" "$(fw $UA) $(nat $UA)" "1 1"
ck "then nothing is missing" "$(check)" whole
sed -i '/^filter HOTSPOT_FWD .*--mac-source/d' $T/rules
ck "only the rule that lets the traffic out is gone" "$(check) $(fw $UA) $(nat $UA)" "short 1 1"
sed -i '/--mac-source/d' $T/rules
echo "filter HOTSPOT_FWD -i br1 -m mac --mac-source $UA -j ACCEPT" >> $T/rules
ck "a whitelist rule does not stand in for it" "$(check) $(fw $UA)" "short 1"
echo "$B $(($(now) - 1)) 600" > /tmp/active_sessions.txt
ck "a session that is over gets nothing" "$(check) $(fw $UB)" "whole 0"
: > /tmp/active_sessions.txt
echo "$B 500 0 0 1000 0 0 1" > /tmp/data_active.txt
ck "a data session gets its rules" "$(check) $(fw $UB)" "short 1"
sed -i '/--mac-source/d' $T/rules; echo "$B 500 0 0 0 0 0 1" > /tmp/data_active.txt
ck "a cut-off data session does not" "$(check) $(fw $UB)" "whole 0"
# The WAN pages rebuild the firewall from another process, and the watchdog looks while that is half done: still one copy of each rule,
# so that a pause really closes the phone.
: > /tmp/data_active.txt
echo "$A $(($(now) + 600)) 600" > /tmp/active_sessions.txt
lib 'setup_firewall'; check > /dev/null; lib 'restore_fw_sessions'
ck "the watchdog looked during a rebuild: one copy of each rule" "$(fw $UA) $(nat $UA)" "1 1"
pause 10.0.0.11 > /dev/null
ck "after a pause the phone is closed" "$(fw $UA) $(nat $UA)" "0 0"

# A firewall that is busy (iptables -C answers 4) is not a missing rule.
echo "$A $(($(now) + 600)) 600" > /tmp/active_sessions.txt
lib 'restore_fw_sessions'; cp /tmp/b/iptables $T/ipt.real; stub iptables 'case " $* " in *" -C "*) exit 4 ;; esac; exec /tmp/t/ipt.real "$@"'
lib '_lock; restore_missing_rules; _unlock'
ck "a busy firewall gets no second copy" "$(fw $UA) $(nat $UA)" "1 1"
cp $T/ipt.real /tmp/b/iptables
finish
