# WLAN > WiFi Basic > "2.4 GHz backup": the 2.4 GHz repeater takes over while the 5 GHz one can't connect, and goes off again. The two are never in
# use together: that would be a loop, which stops the whole network. With a real bridge, real ebtables and real packets.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/admin.sh"
router; own_dirs; mount -t sysfs s /sys; rm /tmp/b/ebtables; W5=WLAN_MBSSIB_TBL.5; W2=WLAN1_MBSSIB_TBL.5; B=$L/www2/sh/repeater_backup.sh
stub mib 'mkdir -p /tmp/mib; c=$1; shift; case $c in get) [ -f "/tmp/mib/$1" ] || exit 1; case "$1" in *_TBL.*) printf "%s:\n%-18s = %s\n\n" "${1%.*}" "${1##*.}" "$(cat "/tmp/mib/$1")" ;; *) echo "$1=$(cat "/tmp/mib/$1")" ;; esac ;;
set) printf %s "$2" > "/tmp/mib/$1" ;; commit) rm -rf /tmp/flash; cp -r /tmp/mib /tmp/flash ;; esac; exit 0'
# the vendor starts a repeater: when it is on, into the home network and up
stub wlanapply '[ "$1" = check ] && exit 0; if [ "$2" = 2g ]; then i=wlan1-vxd; t=WLAN1; else i=wlan0-vxd; t=WLAN; fi; ip link set $i down; [ "$(cat /tmp/mib/${t}_MBSSIB_TBL.5.wlanDisabled)" != 0 ] || ip link set $i master br0 up; exit 0'; mv /tmp/b/wlanapply $L/www2/tool/wlanapply
# the main router: a bridge in its own space (192.168.50.1). /tmp/up/0 and /tmp/up/1: its 5 GHz and 2.4 GHz can be reached
ip netns add main 2>/dev/null || { mkdir -p /run/netns; ip netns add main; }; ip -n main link add mbr type bridge; ip -n main addr add 192.168.50.1/24 dev mbr; ip -n main link set mbr up; ip -n main link set lo up
ip link add br0 type bridge; ip addr add 192.168.50.2/24 dev br0; ip link set br0 up; mkdir -p /tmp/up /tmp/proc; for i in 0 1; do ip link add wlan$i-vxd type veth peer name u$i netns main; ip -n main link set u$i master mbr up; echo 1 > /tmp/up/$i; done; ip link set wlan0-vxd master br0 up
# what the WiFi driver says about the two connections
( while :; do for i in 0 1; do d=/tmp/proc/wlan$i-vxd; mkdir -p $d; m=000000000000; if [ -e /tmp/up/$i ]; then [ $(( $(cat /sys/class/net/wlan$i-vxd/flags) & 1 )) = 0 ] || { ip -n main link set u$i up; m=aabbccddee0$i; }; else ip -n main link set u$i down; fi
    printf '  Beacon\n    bssid: %s\n    ssid: x\n' $m > $d/b; mv $d/b $d/mib_bssdesc; w=0; [ ! -e /tmp/badpw$i ] || w=14; printf '    4-way status: %s\n    4-way finished: %s\n' $w $((w == 0)) > $d/a; mv $d/a $d/mib_auth; done; sleep .2; done ) 2>/dev/null &
for t in WLAN WLAN1; do for i in 0 5; do for kv in wlanDisabled=0 wlanMode=0 encrypt=4 wpaAuth=2 enable1X=0 unicastCipher=0 wpa2UnicastCipher=2 dotIEEE80211W=0 sha256=0 ssid=$t.$i wpaPSK=key-$t-$i wscPsk=key-$t-$i LME_BSSID_LOCKING=000000000000; do mib_set ${t}_MBSSIB_TBL.$i.${kv%%=*} "${kv#*=}"; done; done; done
mib_set $W2.wlanDisabled 1; mib_set REPEATER_ENABLED1 1; mib_set REPEATER_ENABLED2 0; mib_set REPEATER_SSID1 x; mib_set REPEATER_SSID2 x; mib_set $W5.ssid ' Main "R" & 5 '; mib_set $W5.wpaPSK 'p$w `x` "1"'; mib commit
export RB_PROC=/tmp/proc RB_STEP=1 RB_DOWN=3 RB_BOOTWAIT=5 RB_STABLE=3 RB_TRY=5 RB_PAUSE=6
st() { sh $B status | cut -d' ' -f1; }; till() { soon "[ \"\$(st)\" = $1 ]" ${2:-45} > /dev/null; st; }; net() { soon 'ping -c 1 -W 0.5 192.168.50.1 > /dev/null 2>&1' 10; }; off2() { echo "$(mib_get $W2.wlanDisabled)$(cat /tmp/flash/$W2.wlanDisabled)"; }
# loop: a few broadcasts, and how often they come back
loop() { local a b; a=$(cat /sys/class/net/br0/statistics/rx_packets); for _ in 1 2 3; do ping -b -c 1 -W 0.3 192.168.50.255 > /dev/null 2>&1; done; b=$(cat /sys/class/net/br0/statistics/rx_packets); if [ $((b - a)) -lt 300 ]; then echo no; else echo yes; fi; }

sect "both on by hand"
ip link set wlan1-vxd master br0 up; sleep .5; ck "(both repeaters in the home network are a loop, and this test sees it)" "$(loop)" yes; ip link set wlan1-vxd down; sleep .5
cgi wlanbasic.cgi "save_iface&band=24&idx=5" "disabled=0&live=1"; ck "the page refuses to switch 2.4 GHz on beside 5 GHz" "$([ "$OUT" != OK ] && echo refused) $(off2)" "refused 11"

sect "5 GHz goes away and comes back"
cgi wlanbasic.cgi rb_set on=1; ck "the backup is switched on" "$OUT $(till main)" "OK main"; ck "2.4 GHz stays off" "$(off2)" 11; cgi wlanbasic.cgi "save_iface&band=24&idx=5" "disabled=0&live=1"; ck "nobody can switch it on by hand" "$([ "$OUT" != OK ] && echo refused) $(off2)" "refused 11"
rm /tmp/up/0; ck "5 GHz can't connect: 2.4 GHz takes over" "$(till backup) $(net)" "backup yes"; ck "with the same name and password, spaces and signs too" "$(mib_get $W2.ssid)|$(mib_get $W2.wpaPSK)" ' Main "R" & 5 |p$w `x` "1"'; ck "it is on in the memory only, not in the saved settings" "$(off2)" 01
echo 1 > /tmp/up/0; soon 'grep -q aabb /tmp/proc/wlan0-vxd/mib_bssdesc' 10 > /dev/null; ck "5 GHz is back and both are connected for a moment: no loop" "$(loop)" no; ck "5 GHz is in use again, 2.4 GHz is off" "$(till main) $(off2) $(net)" "main 11 yes"
: > /tmp/badpw0; ck "5 GHz refuses the password: 2.4 GHz takes over, no loop" "$(till backup) $(loop)" "backup no"
ebtables -F; ck "the vendor's firmware empties the bridge rules meanwhile: they come back" "$(soon '[ $(ebtables -L | grep -c wlan0-vxd) = 4 ]' 15)" yes; rm /tmp/badpw0; till main > /dev/null

sect "nothing can be reached"
rm /tmp/up/*; ck "2.4 GHz is tried, and goes off for a while" "$(till pause) $(off2)" "pause 11"; ck "then it is tried again" "$(till trying)" trying; echo 1 > /tmp/up/0; ck "5 GHz is there first" "$(till main) $(net)" "main yes"; echo 1 > /tmp/up/1

sect "power cut while 2.4 GHz is in use, after another page saved its settings"
rm /tmp/up/0; till backup > /dev/null; mib commit; ck "(now 2.4 GHz is on in the saved settings)" "$(off2)" 00; kill -9 $(cat /tmp/repeater_backup.pid); ebtables -F; echo 1 > /tmp/up/0; sh $B boot < /dev/null > /dev/null 2>&1 & ck "after the start 2.4 GHz is off, in the saved settings as well" "$(till main) $(soon '[ "$(off2)" = 11 ]' 15) $(loop)" "main yes no"

sect "its own name and password, and switched off"
cgi wlanbasic.cgi rb_set 'on=1&psk=short'; ck "a password of 5 characters is refused" "$([ "$OUT" != OK ] && echo refused)" refused; cgi wlanbasic.cgi rb_set 'on=1&ssid=Other%202G&psk=other%20pass%2B1&keep=1'; ck "saved" "$OUT $(till main)" "OK main"
rm /tmp/up/0; ck "2.4 GHz connects with them" "$(till backup) $(mib_get $W2.ssid)|$(mib_get $W2.wpaPSK)" "backup Other 2G|other pass+1"
mib_set $W5.wlanDisabled 1; ck "the 5 GHz repeater is switched off by the owner: the backup goes off too" "$(till off5) $(mib_get $W2.wlanDisabled)" "off5 1"; mib_set $W5.wlanDisabled 0; till backup > /dev/null
cgi wlanbasic.cgi rb_set on=0; ck "the backup is switched off while it is in use: all as before" "$OUT $(soon '[ "$(st)" = stopped ]' 20) $(off2) $(ebtables -L | grep -c 'vxd .*DROP')" "OK yes 11 0"; sh $B boot; ck "it does not start by itself" "$(st)" stopped
finish
