# A LAN port as the internet connection while Hotspot > Controls > LAN Isolation is on (as shipped): the network behind that port can't open anything
# in the home network, but computers at home still get their answers from the internet.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/admin.sh"
router; echo 1 > /proc/sys/net/ipv4/ip_forward; own_dirs; two_networks; mib_set LAN_IP_ADDR 192.168.1.1; R=$L/www2/sh; sed -i 's/^WATCHDOG_INTERVAL=15/WATCHDOG_INTERVAL=1/' $R/repurposeaswan.sh
# the provider's side: 192.168.69.1 with a DHCP server and a web server at the internet address 9.9.9.9
ip netns add isp; ip link add eth0.3.0 type veth peer name far netns isp; ip link set eth0.3.0 master br0 up; ip -n isp link set far up; ip -n isp link set lo up; ip -n isp addr add 192.168.69.1/24 dev far; ip -n isp addr add 9.9.9.9/32 dev lo; ip -n isp route add 192.168.1.0/24 via 192.168.69.50
printf 'start 192.168.69.50\nend 192.168.69.50\ninterface far\noption subnet 255.255.255.0\noption router 192.168.69.1\nlease_file /tmp/isp.leases\npidfile /tmp/isp.pid\n' > /tmp/isp.conf; : > /tmp/isp.leases; mkdir -p /tmp/w /var/lib/misc; echo hello > /tmp/w/index.html
ip netns exec isp busybox udhcpd -f /tmp/isp.conf > /dev/null 2>&1 & ip netns exec isp busybox httpd -f -p 80 -h /tmp/w & ip netns exec home busybox httpd -f -p 80 -h /tmp/w &
# ten connections, one after the other: "all" when every one of them got its answer
ten() { local n=0 i; for i in 1 2 3 4 5 6 7 8 9 10; do [ "$(ip netns exec $1 curl -s -m 1 http://$2/index.html)" = hello ] && n=$((n+1)); done; [ $n = 10 ] && echo all || echo "$n of 10"; }
begin() { printf 'LAN_ISOLATE="%s"\n' $1 > /tmp/coin_config.env; sh $R/repurposeaswan.sh eth0.3.0 1 < /dev/null > /dev/null 2>&1 & wait_for 'ip route show default | grep -q eth0.3.0 && iptables -t nat -S POSTROUTING | grep -q eth0.3.0 && grep -q "Setup complete" /tmp/repurpose_eth0.3.0.log' 70; sleep 2; }
begin 0; ck "LAN Isolation off: a computer at home is online through the LAN port" "$(ten home 9.9.9.9)" all
pkill -f repurposeaswan.sh; pkill udhcpc; rm -f /tmp/repurpose_*; ip addr flush dev eth0.3.0; iptables -F FORWARD; iptables -t nat -F
begin 1; ck "LAN Isolation on: a computer at home is online through the LAN port (the rule that closes the home network must let the answers in)" "$(ten home 9.9.9.9)" all
ck "nobody behind the LAN port can open something in the home network" "$(ip netns exec isp curl -s -m 2 http://192.168.1.9/index.html)" ""
finish
