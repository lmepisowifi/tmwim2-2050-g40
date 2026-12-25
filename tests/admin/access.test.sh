# Hotspot > Controls > Router Access: customers of the hotspot can't open Telnet, SSH and FTP of the router unless the owner allows it. The portal,
# the admin page and the home network are not touched. Real connections from a customer and from a computer at home.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/admin.sh"
router; own_dirs; two_networks; iptables -N inacc; I=$L/www2/sh/ipacl.sh
for x in telnet=2 ssh=2 ftp=3 tftp=2 snmp=2; do mib_set ACC_TBL.0.${x%=*} ${x#*=}; done
python3 -c "
import socket, threading
def go(p):
    s = socket.create_server(('0.0.0.0', p), backlog=50)
    while 1: c, _ = s.accept(); c.sendall(b'hi\n'); c.close()
for p in (21, 22, 23, 2222, 80, 8080): threading.Thread(target=go, args=(p,)).start()" &
cat > /tmp/try.py <<'E2'
# which of these ports of ADDRESS answer
import socket, sys, threading
r = {}
def t(p):
    try: s = socket.create_connection((sys.argv[1], p), timeout=1.5); s.settimeout(3); r[p] = s.recv(9) == b'hi\n'
    except OSError: r[p] = False
a = [threading.Thread(target=t, args=(p,)) for p in map(int, sys.argv[2].split())]; [x.start() for x in a]; [x.join() for x in a]; print(*sorted(p for p in r if r[p]))
E2
try_() { ip netns exec $1 python3 -I /tmp/try.py $2 "${3:-21 22 23 80 8080}"; }; cust() { try_ cust 10.0.0.1; }; set_() { cgi hotspot.cgi router_access_set "service=$1&enabled=$2"; }
page() { cgi hotspot.cgi config_get; js '*[d["block_" + x] for x in ("telnet", "ssh", "ftp")]'; }
wait_for '[ "$(try_ home 192.168.1.1)" = "21 22 23 80 8080" ]' 15 || ck "the test's own services answer" no yes
sleep 1000 & echo $! > /tmp/hotspot_watchdog.pid

sect "as shipped"
ck "the page shows all three as blocked" "$(page)" "True True True"; sed -i '/^HOTSPOT_BLOCK_/d' $L/globals.env; ck "also on a router whose settings are older than these switches" "$(page)" "True True True"
sh $I hotspot br1; sh $I hotspot br1; ck "a customer reaches only the portal and the admin page" "$(cust)" "80 8080"; ck "the same at the router's address in the home network" "$(try_ cust 192.168.1.1)" "80 8080"; ck "the home network reaches everything" "$(try_ home 192.168.1.1)" "21 22 23 80 8080"
ck "one rule in front, however often the hotspot starts" "$(iptables -S INPUT | grep -c HOTSPOT_SVC)" 1
if ip6tables -S INPUT > /dev/null 2>&1; then ck "IPv6 is closed as well" "$(ip6tables -S HOTSPOT_SVC | grep -c 'dport \(21\|22\|23\) .*DROP')" 3; fi

sect "the switches"
set_ telnet 0; ck "Telnet allowed" "$(js 'd["ok"],d["blocked"],d["still_closed"]') $(cust)" "True False False 23 80 8080"; set_ ssh 0; ck "SSH allowed" "$(cust)" "22 23 80 8080"; set_ ftp 0; ck "FTP allowed" "$(cust)" "21 22 23 80 8080"; ck "the page shows it" "$(page)" "False False False"
has "SNMP stays closed" "$(iptables -S HOTSPOT_SVC)" "dport 161 -j DROP"
set_ telnet 1; ck "Telnet blocked again: at once" "$(cust)" "21 22 80 8080"; iptables -F HOTSPOT_SVC; sh $I hotspot br1; ck "the same after the next start of the hotspot" "$(cust)" "21 22 80 8080"
iptables -F HOTSPOT_SVC; sh $I apply_all > /dev/null 2>&1; ck "and after the next start of the router" "$(cust)" "21 22 80 8080"
set_ telnet 0; for x in telnet ssh ftp; do (set_ $x 1) & P="$P $!"; done; wait $P; ck "three switches tapped at once: all three hold" "$(cust)" "80 8080"
mib_set ACC_TBL.0.telnet 0; set_ telnet 0; ck "Telnet that is closed for the home network stays closed for customers, and the page is told" "$(js 'd["blocked"],d["still_closed"]') $(cust)" "False True 80 8080"; mib_set ACC_TBL.0.telnet 2
set_ web 1; ck "another service is refused" "$(js 'd["ok"]')" False; set_ ssh 2; ck "another value is refused" "$(js 'd["ok"]')" False
SID=0 ; g=$(md5sum < $L/globals.env); printf 'service=ssh&enabled=0' | HTTP_COOKIE="session=ffff" REQUEST_METHOD=POST CONTENT_LENGTH=21 QUERY_STRING=action=router_access_set sh $L/www2/cgi-bin/hotspot.cgi > /tmp/answer 2>/dev/null; ck "without a login nothing changes" "$(grep -c '"ok":true' /tmp/answer) $(md5sum < $L/globals.env)" "0 $g"; SID=abcdef0123456789
kill $(cat /tmp/hotspot_watchdog.pid); rm /tmp/hotspot_watchdog.pid; iptables -F HOTSPOT_SVC; set_ ssh 0; ck "while the hotspot is stopped it is only stored" "$(js 'd["ok"]') $(grep -c '^HOTSPOT_BLOCK_SSH="0"' $L/globals.env) $(iptables -S HOTSPOT_SVC | grep -c dport)" "True 1 0"

if [ -f $L/www2/cgi-bin/services.cgi ]; then
    sect "System > Services"; set_ telnet 0; cgi services.cgi set "service=telnet&level=0"; ck "Telnet blocked there: for customers too" "$(cust)" "22 80 8080"
    for p in 80 53 8080 022; do cgi services.cgi set_port "service=ssh&port=$p"; hasnt "SSH can't have port $p, which is used or no number" "$OUT" '"ok":true'; done
    cgi services.cgi set_port 'service=ssh&port=2222'; has "SSH on port 2222" "$OUT" '"ok":true'; set_ ssh 1; sh $I hotspot br1; ck "blocked for customers on the new port" "$(try_ cust 10.0.0.1 "2222 80")" "80"
fi
finish
