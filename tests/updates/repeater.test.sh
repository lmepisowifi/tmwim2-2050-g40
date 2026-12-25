#!/bin/bash
# WLAN > WiFi Basic, "2.4 GHz backup" of the repeater: it takes over when 5 GHz is gone, also after an update, whose files come without the right to run.
# Real bridges and packets: two cables are the two radios, their other ends are in a second network, the one of the main router. Both open at once = a loop.
. "$(dirname "$0")/../lib/env.sh" || exit 1
command -v /usr/sbin/ebtables > /dev/null || { echo "ebtables is not installed"; exit 2; }
mount -t sysfs s /sys; router; rm /tmp/b/ebtables; mkdir -p /tmp/{proc,up,uz}; export RB_PROC=/tmp/proc RB_UDP=/tmp/uz RB_STEP=1 RB_DOWN=3 RB_BOOTWAIT=5 RB_STABLE=3 RB_TRY=8 RB_PAUSE=8
# the settings as they are in the flash: what "mib commit" saved
sed 's,^set) ,commit) rm -rf /tmp/flash; cp -r /tmp/mib /tmp/flash ;;\n&,' /tmp/b/mib > /tmp/x; cat /tmp/x > /tmp/b/mib
# the program that starts a repeater: into the bridge and up, or down
cat > $L/www2/tool/wlanapply <<'M'
#!/bin/sh
[ "$1" = check ] && exit 0; [ "$2" = 2g ] && { i=wlan1-vxd; t=WLAN1; } || { i=wlan0-vxd; t=WLAN; }
ip link set $i down; [ "$(cat /tmp/mib/${t}_MBSSIB_TBL.5.wlanDisabled)" = 0 ] && { ip link set $i master br0; ip link set $i up; }; exit 0
M
unshare -n sleep 1000 & NP=$!; disown; U="nsenter -t $NP -n"; wait_for '[ "$(readlink /proc/$NP/ns/net)" != "$(readlink /proc/self/ns/net)" ]' 10
$U ip link set lo up; $U ip link add upbr type bridge; $U ip addr add 192.168.50.1/24 dev upbr; $U ip link set upbr up; ip link add br0 type bridge; ip addr add 192.168.50.2/24 dev br0; ip link set br0 up
for i in 0 1; do ip link add wlan$i-vxd type veth peer name u$i; ip link set u$i netns $NP; $U ip link set u$i master upbr; $U ip link set u$i up; : > /tmp/up/$i; done; ip link set wlan0-vxd master br0; ip link set wlan0-vxd up
# what the WiFi driver says: connected when the interface is up and the main router (/tmp/up/N) has that band
driver() { while :; do for i in 0 1; do d=/tmp/proc/wlan$i-vxd; mkdir -p $d; b=000000000000; if [ -e /tmp/up/$i ]; then $U ip link set u$i up; [ $(($(cat /sys/class/net/wlan$i-vxd/flags) & 1)) = 1 ] && b=aabbccddee0$i; else $U ip link set u$i down; fi
    printf '    bssid: %s\n    ssid: x\n' $b > $d/b; mv $d/b $d/mib_bssdesc; printf '    4-way status: 0\n    4-way finished: 1\n' > $d/a; mv $d/a $d/mib_auth; done; sleep .2; done; }
driver > /dev/null 2>&1 & disown
for t in WLAN WLAN1; do for i in 0 5; do for k in wlanDisabled:0 wlanMode:0 encrypt:4 wpaAuth:2 enable1X:0 unicastCipher:0 wpa2UnicastCipher:2 dotIEEE80211W:0 sha256:0 ssid:"$t.$i" wpaPSK:"key-$t-$i" wscPsk:"key-$t-$i"; do mib_set ${t}_MBSSIB_TBL.$i.${k%%:*} "${k#*:}"; done; done; done
mib_set WLAN1_MBSSIB_TBL.5.wlanDisabled 1; mib_set REPEATER_ENABLED1 1; mib_set REPEATER_ENABLED2 0; mib_set WLAN_MBSSIB_TBL.5.ssid ' Main "R" & 5 '; mib_set WLAN_MBSSIB_TBL.5.wpaPSK 'p$w `x` "1"'; mib commit
RB="sh $L/www2/sh/repeater_backup.sh"; st() { $RB status | cut -d' ' -f1; }; until_() { wait_for "[ \"\$(st)\" = $1 ]" 40; st; }
net() { local i; for i in 1 2 3; do ping -c 1 -W 1 192.168.50.1 > /dev/null 2>&1 && { echo yes; return; }; done; echo no; }
# one broadcast that comes round again and again is a loop
loop() { local a; a=$(cat /sys/class/net/br0/statistics/rx_packets); ping -b -c 3 -i .2 -W 1 192.168.50.255 > /dev/null 2>&1; [ $(($(cat /sys/class/net/br0/statistics/rx_packets) - a)) -lt 100 ] && echo no || echo yes; }
saved() { cat /tmp/flash/WLAN1_MBSSIB_TBL.5.wlanDisabled; }

cgi wlanbasic.cgi rb_set "on=1"; ck "switched on in the page" "$OUT $(until_ main)" "OK main"
# an update puts new files in place, and the router starts again
chmod 644 $L/www2/tool/*; kill -9 "$(cat /tmp/repeater_backup.pid)"; rm -f /tmp/repeater_backup.*; $RB start; ck "after an update and a restart" "$(until_ main)" main; ck "internet over 5 GHz, no loop" "$(net) $(loop)" "yes no"
rm /tmp/up/0; ck "5 GHz is gone: 2.4 GHz takes over" "$(until_ backup)" backup; [ "$(st)" = backup ] || tail -n 5 /tmp/repeater_backup.log
ck "internet over 2.4 GHz, no loop" "$(net) $(loop)" "yes no"; ck "with the name and password of the 5 GHz one" "$(mib_get WLAN1_MBSSIB_TBL.5.ssid)|$(mib_get WLAN1_MBSSIB_TBL.5.wpaPSK)" ' Main "R" & 5 |p$w `x` "1"'; ck "in the flash 2.4 GHz is off, so there is no loop after a power cut" "$(saved)" 1
: > /tmp/up/0; ck "5 GHz is back" "$(until_ main)" main; ck "it is used again, no loop" "$(net) $(loop)" "yes no"; ck "and the 2.4 GHz repeater is off" "$(mib_get WLAN1_MBSSIB_TBL.5.wlanDisabled)$(($(cat /sys/class/net/wlan1-vxd/flags) & 1))" 10
cgi wlanbasic.cgi rb_set "on=0"; wait_for '! pgrep -f repeater_backup.sh > /dev/null' 20; ck "switched off: nothing is left running, no port stays shut" "$OUT $(pgrep -fc repeater_backup.sh) $(ebtables -L | grep -c DROP) $(net) $(saved)" "OK 0 0 yes 1"
finish
