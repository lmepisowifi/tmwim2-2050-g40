#!/bin/bash
# timeout: 240
# With real packets and the real firewall: who has not paid gets the portal and nothing else, who has paid is online until the time is over, also when the
# stock firmware resets the firewall or the hotspot is started twice; Stop stops it.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/hotspot.sh"
rm /tmp/b/iptables; for x in iptables-legacy iptables; do [ -x /usr/sbin/$x ] && ln -sf /usr/sbin/$x /tmp/b/iptables && iptables -t nat -L > /dev/null 2>&1 && break; done
iptables -N lme_try; iptables -A lme_try -m mac --mac-source $A -j ACCEPT || { echo "  FAIL this machine's kernel cannot do what the test needs (iptables -m mac)"; exit 1; }; iptables -F lme_try; iptables -X lme_try
# two phones on the WiFi (wl0, wl1), a computer in the LAN, and "the internet" 9.9.9.0/24
new_shop; shop_set HOTSPOT_INTERFACES "wl0 wl1" DHCP_DNS 9.9.9.53 MAC_RANDOMIZATION_FIX 1; mib_set LAN_IP_ADDR 192.168.1.1; ip link add br0 type bridge; ip addr add 192.168.1.1/24 dev br0; ip link set br0 up
space() { unshare -n sleep 9999 & N=$!; wait_for '[ "$(readlink /proc/$N/ns/net)" != "$(readlink /proc/$$/ns/net)" ]' 5; }; space; P1=$N; space; P2=$N; space; I=$N; space; PC=$N; one() { nsenter -t $P1 -n "$@"; }; two() { nsenter -t $P2 -n "$@"; }; inet() { nsenter -t $I -n "$@"; }; pc() { nsenter -t $PC -n "$@"; }
phone() { ip link add wl$1 type veth peer name p0; ip link set p0 netns $2; ip link set wl$1 master br0 up; nsenter -t $2 -n sh -c "ip link set lo up; ip link set p0 address $3; ip addr add $4/24 dev p0; ip link set p0 up; ip route add default via 10.0.0.1"; }; phone 0 $P1 $A 10.0.0.11; phone 1 $P2 $B 10.0.0.12
ip link add lan1 type veth peer name p0; ip link set p0 netns $PC; ip link set lan1 master br0 up; pc sh -c 'ip link set lo up; ip addr add 192.168.1.50/24 dev p0; ip link set p0 up; ip route add default via 192.168.1.1'
ip link add wan type veth peer name u0; ip link set u0 netns $I; ip addr add 9.9.9.1/24 dev wan; ip link set wan up; inet sh -c 'ip link set lo up; ip addr add 9.9.9.9/24 dev u0; ip addr add 9.9.9.53/24 dev u0; ip link set u0 up; ip route add 10.0.0.0/24 via 9.9.9.1'; iptables -t nat -A POSTROUTING -s 192.168.1.0/24 -o wan -j MASQUERADE
mkdir $T/web; echo "the internet" > $T/web/index.html; echo "a computer in the LAN" > $T/web/pc; cat > $T/dns.py <<'P'
import socket, threading
def s(ip, name):
    x = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); x.bind((ip, 53))
    while 1: d, a = x.recvfrom(999); x.sendto(name, a)
threading.Thread(target=s, args=('9.9.9.53', b'dns')).start(); s('9.9.9.9', b'vpn')
P
inet python3 -I $T/dns.py & inet busybox httpd -f -p 80 -h $T/web & pc busybox httpd -f -p 80 -h $T/web & slot; two true
web() { nsenter -t $1 -n curl -s --max-time 3 "$2" 2>/dev/null; }; net_of() { case $(web $1 http://9.9.9.9/) in "the internet") echo online ;; *'<html'*|*'<!DOCTYPE'*) echo portal ;; *) echo "${2:-nothing}" ;; esac; }
ping_() { nsenter -t $1 -n ping -c 1 -W 1 9.9.9.9 > /dev/null 2>&1 && echo online || echo blocked; }; until_() { local e=$((SECONDS + ${3:-20})) r; while r=$($1); [ "$r" != "$2" ] && [ $SECONDS -lt $e ]; do sleep .2; done; echo "$r"; }          # COMMAND ANSWER SECONDS
ask() { one python3 -Ic "import socket; x=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); x.settimeout(2)
try: x.sendto(b'q',('$1',53)); print(x.recv(9).decode())
except Exception: print('no answer')"; }
count() { local n=0 p; for p in /proc/[0-9]*; do [ "$(tr '\0' ' ' 2>/dev/null < $p/cmdline)" = "sh /lmepisowifi/lmehspt.sh " ] || [ "$(tr '\0' ' ' 2>/dev/null < $p/cmdline)" = "/bin/sh /lmepisowifi/lmehspt.sh " ] || continue; [ "$(awk '{ print $4 }' $p/stat 2>/dev/null)" = 1 ] && ! pgrep -f -P ${p#/proc/} ping > /dev/null && n=$((n + 1)); done; echo $n; }
dogs() { for k in 1 2 3 4; do count; sleep .3; done | sort -n | head -n 1; }          # how many hotspots are running; short helpers of one do not count
real() { ip neigh flush dev br1 nud permanent; here 10.0.0.2 $NM; }          # the phones answer for themselves

start_hotspot; real; sect "before the payment"
ck "a web page leads to the portal" "$(until_ "net_of $P1" portal)" portal; ck "everything else is blocked" "$(ping_ $P1)" blocked; ck "the portal answers, and knows the phone" "$(OUT=$(web $P1 http://10.0.0.1/cgi-bin/status.sh); f logged_in; f mac)" "false$M$A"
ck "names are looked up by the hotspot's own server only: no tunnel through port 53" "$(ask 9.9.9.53) $(ask 9.9.9.9)" "dns dns"; hasnt "a computer in the LAN cannot be reached" "$(web $P1 http://192.168.1.50/pc)" "a computer in the LAN"; ck "the LAN itself is online" "$(net_of $PC)" online
sect "paid"
OUT=$(web $P1 "http://10.0.0.1/cgi-bin/coin.sh?action=start"); S=$(f sid); coins 5; web $P1 "http://10.0.0.1/cgi-bin/coin.sh?action=poll&sid=$S" > /dev/null; report $S 5; free_slot; ck "the phone inserts P5: online" "$(f minutes) $(net_of $P1) $(ping_ $P1)" "90 online online"; ck "the other phone is not" "$(net_of $P2) $(ping_ $P2)" "portal blocked"; ck "the LAN stays closed" "$(web $P1 http://192.168.1.50/pc)" ""
sect "the stock firmware resets its firewall"
wipe() { iptables -F; iptables -t nat -F PREROUTING; iptables -t nat -F POSTROUTING; }; wipe; ck "who has not paid is blocked again within seconds" "$(until_ "ping_ $P2" blocked 15)" blocked; ck "and gets the portal" "$(until_ "net_of $P2" portal 15)" portal; ck "who has paid stays online" "$(until_ "net_of $P1" online 15)" online
sect "a copied cookie"
one curl -s -c $T/jar http://10.0.0.1/cgi-bin/status.sh > /dev/null; two curl -s -b $T/jar http://10.0.0.1/cgi-bin/status.sh > /dev/null; ck "it does not take over the time while the first phone is there" "$(net_of $P1) $(net_of $P2)" "online portal"
sect "the time is over"
later 5500; ck "blocked" "$(until_ "ping_ $P1" blocked 15)" blocked; ck "and back at the portal" "$(until_ "net_of $P1" portal 5)" portal
sect "started twice, stopped"
ck "one hotspot runs" "$(dogs)" 1; (sh $L/lmehspt.sh > /dev/null 2>&1 < /dev/null &); sleep 3; until_ dogs 1 20 > /dev/null; sleep 1; ck "after another start: one" "$(dogs)" 1; real; ck "and it blocks" "$(until_ "ping_ $P1" blocked 10)" blocked
admin hotspot_stop; ck "Stop: none, and it stays so" "$(sleep 2; dogs) $(ls -d /sys/class/net/br1 2>/dev/null) $(iptables -S | grep -c 'j HOTSPOT_FWD')" "0  0"
cp /usr/bin/sleep $T/startup; shop_set HOTSPOT_ENABLED 1; $T/startup 5 & (sh $L/lmehspt.sh > /dev/null 2>&1 < /dev/null &); sleep 1; (sh $L/lmehspt.sh > /dev/null 2>&1 < /dev/null &); admin hotspot_start; ck "Start pressed while the router is still starting: one" "$(until_ dogs 1 30)" 1; admin hotspot_stop > /dev/null; until_ dogs 0 10 > /dev/null
shop_set HOTSPOT_ENABLED 1; $T/startup 4 & w=$!; (sh $L/lmehspt.sh > /dev/null 2>&1 < /dev/null &); sleep 1; admin hotspot_stop > /dev/null; wait $w; ck "Stop pressed while it is starting: it does not start" "$(sleep 5; dogs) $(ls -d /sys/class/net/br1 2>/dev/null)" "0 "
finish
