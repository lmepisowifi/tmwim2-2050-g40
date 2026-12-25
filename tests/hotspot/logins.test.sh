#!/bin/bash
# The owner stays logged in: also with many requests at once and when the router sets its clock after a start. After 10 minutes without a request it ends.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/hotspot.sh"
router; I=/tmp/sessions/$SID; mkdir -p /tmp/sessions; today
ask() { HTTP_COOKIE=session=${2:-$SID} QUERY_STRING=action=none REQUEST_METHOD=GET REMOTE_ADDR=192.168.1.2 sh $L/www2/cgi-bin/$1.cgi 2>/dev/null | tr -d '\r'; }; who() { ask check_auth "$1" | sed '1,/^$/d'; }
all=$(cd $L/www2/cgi-bin; grep -lE '^SESSION_TIMEOUT|SESSION_TIMEOUT=' *.cgi | sed 's/\.cgi$//' | grep -vx 'logout\|auth')
/bin/date +%s > $I; out=0; gone_=0; for k in $(seq 12); do P=; for c in wlansta wlanmac wlanwps wlanbasic; do ask $c > /dev/null & P="$P $!"; done; for j in 1 2 3; do [ "$(who)" = authenticated ] || out=$((out + 1)); [ -f $I ] || { gone_=$((gone_ + 1)); /bin/date +%s > $I; }; done; wait $P; done
ck "many requests at the same moment: never logged out" "$out $gone_" "0 0"; ck "no files are left behind" "$(ls -A /tmp/sessions | grep -vcx $SID)" 0
clock 1000; for c in $all; do echo 970 > $I; ask $c > /dev/null; ck "$c: the clock was set while the owner was logged in, 30 seconds ago" "$([ -f $I ] && echo kept)" kept; done
echo 300 > $I; ck "  700 seconds ago: ends" "$(who) $(ls $I 2>/dev/null)" "anonymous "; echo $(($(/bin/date +%s) - 700)) > $I; ck "10 minutes without a request: ends" "$(who)" anonymous; echo $(($(/bin/date +%s) - 400)) > $I; ck "less: not" "$(who)" authenticated; ck "a login that never was" "$(who ccdd)" anonymous
for c in hotspot lme wlanbasic wlansta; do echo $(($(/bin/date +%s) - 700)) > $I; O=$(ask $c); ck "$c does nothing for a login that has ended" "$(echo "$O" | grep -c login.html) $(ls $I 2>/dev/null)" "1 "; done
finish
