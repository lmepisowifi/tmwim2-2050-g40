# WAN Profiles > Default route: moved completely or not at all. And a LAN port or repeater used as the internet connection: computers at home get
# through it, also after the vendor's firmware emptied the NAT rules or took the default route. With a real DHCP server and real packets.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/admin.sh"
router; echo 1 > /proc/sys/net/ipv4/ip_forward; own_dirs; two_networks; cp /tmp/b/mib /tmp/mib.plain

sect "Default route"
# profile 0 has it and is on, 1 is a bridge, 2 is on without it, 3 is off and has the mark too. wanapply writes down what it restarts
stub mib 'D=/tmp/db; case $1 in get) [ "$2" = ATM_VC_TBL ] || { echo "$2=0"; exit; }; for f in $D/*; do echo "ATM_VC_TBL.${f##*/}:"; sed "s/=/          = /" $f; done ;;
set) [ "$(cat /tmp/refuse 2>/dev/null)" != "$2=$3" ] || { echo "set $2=$3 fail"; exit 1; }; k=${2#ATM_VC_TBL.}; sed -i "s/^${k#*.}=.*/${k#*.}=$3/" $D/${k%%.*}; echo "set $2=$3" ;; commit) echo commit >> /tmp/log; [ ! -f /tmp/nocommit ] ;; esac'
stub wanapply '[ "$1" = check ] && { [ ! -f /tmp/nohelper ]; exit; }; echo "$1 $2" >> /tmp/log; [ "$1 $2" != "$(cat /tmp/stopfail 2>/dev/null)" ] || exit 5'; mv /tmp/b/wanapply $L/www2/tool/wanapply; for x in ipacl domainblk; do cp $L/www2/sh/$x.sh /tmp/$x.sh; echo 'apply_all() { :; }' > $L/www2/sh/$x.sh; done
p() { printf 'ifIndex=%s\nChannelStatus=%s\nChannelMode=%s\nChannelAddrType=1\napplicationtype=2\nNAPT=1\nMTU=1500\nDefaultGW=%s\nWanName=%s\nitfGroup=0\nvlan=0\n' $((65536 + 65280 + $1)) $2 $3 $4 $5 > /tmp/db/$1; }
seed() { mkdir -p /tmp/db; rm -f /tmp/refuse /tmp/nocommit /tmp/nohelper /tmp/stopfail; : > /tmp/log; p 0 1 1 1 net; p 1 1 0 0 br; p 2 1 1 0 second; p 3 0 1 1 off; }
ask() { : > /tmp/log; cgi wan-profile.cgi "$1" "$2"; wait_for '[ ! -f /tmp/wanprofile.applying ]' 10; }; dgw() { echo $(sed -n 's/^DefaultGW=//p' /tmp/db/0 /tmp/db/1 /tmp/db/2 /tmp/db/3); }; ran() { echo $(grep -c "^$1" /tmp/log); }
seed; ask set_dgw idx=2; ck "moved to the second connection, and only that one has it" "$(js 'd["ok"],d.get("applied")') $(dgw)" "True live 0 0 1 0"; ck "the two connections that changed were restarted, the new one last; the others were left alone" "$(grep -v commit /tmp/log | sort | tr '\n' ' ')$(tail -n 1 /tmp/log)" "start 0 start 2 stop 0 stop 2 start 2"
ask set_dgw idx=2; ck "the same again: nothing is restarted" "$(js 'd["changed"]') $(cat /tmp/log)" "0 "; ask set_dgw idx=none; ck "none" "$(dgw)" "0 0 0 0"
seed; for x in 1 3 9 -1 '' '2;x'; do ask set_dgw "idx=$x"; ck "refused for a bridge, one that is off, or one that does not exist: '$x'" "$(js 'd["ok"]') $(dgw) $(cat /tmp/log)" "False 1 0 0 1 "; done
seed; echo "ATM_VC_TBL.2.DefaultGW=1" > /tmp/refuse; ask set_dgw idx=2; ck "the router refuses the value: all as before, both connections run" "$(js 'd["ok"]') $(dgw) $(ran start)" "False 1 0 0 1 2"
seed; touch /tmp/nocommit; ask set_dgw idx=2; ck "it can't be stored: all as before, both connections run" "$(js 'd["ok"]') $(dgw) $(ran start)" "False 1 0 0 1 2"
seed; echo "stop 2" > /tmp/stopfail; ask set_dgw idx=2; ck "the second one can't be stopped: the first one is started again" "$(js 'd["ok"]') $(dgw) $(tail -n 1 /tmp/log)" "False 1 0 0 1 start 0"
seed; touch /tmp/nohelper; ask set_dgw idx=2; ck "without the program that restarts connections: stored, after a restart of the router" "$(js 'd["ok"],d["reboot_required"]') $(dgw)" "True True 0 0 1 0"
seed; ask save "idx=2&name=new"; ck "an ordinary save of a profile restarts only that one" "$(js 'd["ok"]') $(grep -v commit /tmp/log | tr '\n' ' ')" "True stop 2 start 2 "; ck "no lock is left" "$(ls -d /tmp/wanprofile.lock 2>/dev/null)" ""

sect "a LAN port as the internet connection"
cp /tmp/mib.plain /tmp/b/mib; rm -rf /tmp/mib; mib_set LAN_IP_ADDR 192.168.1.1; R=$L/www2/sh; sed -i 's/^WATCHDOG_INTERVAL=15/WATCHDOG_INTERVAL=1/' $R/repurposeaswan.sh; for x in ipacl domainblk; do cp /tmp/$x.sh $R/$x.sh; done
# the provider: 192.168.69.1 with a DHCP server and the internet address 9.9.9.9. It does not know the home network, so nothing comes back without NAT
ip netns add isp; N="ip netns exec isp"; ip -n isp link add ispbr type bridge; ip -n isp link set ispbr up; ip -n isp link set lo up; ip -n isp addr add 192.168.69.1/24 dev ispbr; ip -n isp addr add 9.9.9.9/32 dev lo; mkdir -p /var/lib/misc
for x in eth0.3.0 wlan0-vxd; do ip link add $x type veth peer name p netns isp; ip -n isp link set p name p-$x; ip -n isp link set p-$x master ispbr up; ip link set $x master br0 up; done; ip -n isp link set p-wlan0-vxd down
printf 'start 192.168.69.50\nend 192.168.69.90\ninterface ispbr\noption subnet 255.255.255.0\noption router 192.168.69.1\nlease_file /tmp/isp.leases\npidfile /tmp/isp.pid\n' > /tmp/isp.conf; : > /tmp/isp.leases; $N busybox udhcpd -f /tmp/isp.conf > /dev/null 2>&1 &
online() { ip netns exec home ping -c 1 -W 0.5 9.9.9.9 > /dev/null 2>&1; }; nat() { iptables -t nat -S POSTROUTING | grep -c "o $1 -j MASQUERADE"; }; block() { sed -n '/BEGIN_WAN_REPURPOSE ---/,/END_WAN_REPURPOSE ---/p' $R/startup.sh | grep -v '^#'; }
# The DHCP client pauses 20 s after three lost questions, so there is time enough for a second round. (With LAN Isolation on: see wan-isolation.test.sh)
printf 'LAN_ISOLATE="0"\n' > /tmp/coin_config.env
sh $R/repurposeaswan.sh eth0.3.0 1 < /dev/null > /dev/null 2>&1 &
ck "a computer at home is online" "$(soon online 70)" yes; ck "the port is no part of the home network any more" "$(ls /sys/class/net/br0/brif | grep -c eth0.3.0)" 0; sleep 2; ck "one NAT rule" "$(nat eth0.3.0)" 1
iptables -t nat -F; ck "the vendor's firmware empties the NAT rules: online again by itself" "$(soon '[ $(nat eth0.3.0) = 1 ] && online' 70)" yes
ip route del default; ip link add nas0_0 type veth peer name nas0_far; ip link set nas0_0 up; ip route add default dev nas0_0; ck "it takes the default route: the same" "$(soon online 70)" yes
ip link set eth0.3.0 master br0; ck "it puts the port back into the home network: the same" "$(soon '[ ! -e /sys/class/net/br0/brif/eth0.3.0 ] && online' 70)" yes
printf 0 > /tmp/repurpose_defroute_eth0.3.0; iptables -t nat -F; sleep 3; ck "a second connection, without the default route, gets no NAT rule" "$(nat eth0.3.0)" 0
pkill -f repurposeaswan.sh; pkill udhcpc; rm -f /tmp/repurpose_*; ip addr flush dev eth0.3.0; ip link set eth0.3.0 down

sect "the 5 GHz repeater as the internet connection"
W=WLAN_MBSSIB_TBL; for t in $W WLAN1_MBSSIB_TBL; do for i in 0 1 2 3 4 5; do for kv in ssid=n$i wlanDisabled=1 wlanMode=0 encrypt=4 wpaPSK=password1 wpaAuth=2; do mib_set $t.$i.${kv%%=*} ${kv#*=}; done; done; done; mib_set $W.0.wlanDisabled 0; mib_set $W.5.wlanDisabled 0
stub wlanapply '[ "$1" = check ] && exit 0; if [ "$(cat /tmp/mib/WLAN_MBSSIB_TBL.5.wlanDisabled)" = 0 ]; then ip link set wlan0-vxd master br0 up; else ip link set wlan0-vxd down; fi; exit 0'; mv /tmp/b/wlanapply $L/www2/tool/wlanapply
ip -n isp link set p-wlan0-vxd up; sh -c ". $R/repurpose_lib.sh; rp_registry_add wlan0-vxd; printf 1 > /tmp/repurpose_defroute_wlan0-vxd; rp_startup_regen"; sh $R/repurposeaswan.sh wlan0-vxd 1 < /dev/null > /dev/null 2>&1 &
ck "a computer at home is online" "$(soon online 70)" yes
cgi wlanbasic.cgi "save_iface&band=5&idx=5" "disabled=1&ssid=n5&live=1"; ck "the repeater is switched off: saved" "$OUT" OK; ck "nobody holds on to it" "$(soon '! pgrep -f "repurposeaswan.sh wlan0-vxd" > /dev/null' 20)" yes
cgi wlanbasic.cgi "save_iface&band=5&idx=5" "disabled=0&ssid=n5&live=1"; ck "switched on again: it is the internet connection again, and not a part of the home network" "$OUT $(soon 'online && [ ! -e /sys/class/net/br0/brif/wlan0-vxd ]' 70)" "OK yes"; has "also after the next start" "$(block)" "repurposeaswan.sh wlan0-vxd 1"
[ $bad = 0 ] || tail -n 20 /tmp/repurpose_*.log
finish
