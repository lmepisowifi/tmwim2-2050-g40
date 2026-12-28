# What the owner saves on the pages LAN, Bridging, Loop Detection, Security, Hotspot > DHCP, Portal, Sessions and Whitelist arrives in the router's
# settings as typed, and what would lock him out or cost a customer paid time is refused.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/admin.sh"
router; own_dirs; cp $D/../globals.env /tmp/shipped.env; for x in tc ip arp ping; do stub $x "echo \"$x \$*\" >> /tmp/calls; exit 0"; done
sed -i 's#/bin/brctl#/tmp/b/brctl#g; s#/bin/ifconfig#ifconfig#g; s#/bin/loopback#/tmp/b/loopback#g' $L/www2/cgi-bin/lme.cgi
stub wlanapply 'echo "wlanapply $*" >> /tmp/calls; exit 0'; cp /tmp/b/wlanapply $L/www2/tool/wlanapply; stub lanapply 'echo "lanapply $*" >> /tmp/calls; exit $(cat /tmp/chip 2>/dev/null || echo 0)'; cp /tmp/b/lanapply $L/www2/tool/lanapply
stub ifconfig 'echo "ifconfig $*" >> /tmp/calls; [ "$*" != br0 ] || echo "     inet addr:192.168.18.1  Bcast:192.168.18.255  Mask:255.255.255.0"; exit 0'; printf '#!/bin/sh\necho "dhcp_control $*" >> /tmp/calls\n' > $L/www2/sh/dhcp_control.sh
no() { ck "$1" "$([ "$OUT" = OK ] || printf %s "$OUT" | grep -q '"ok":true' && echo taken || echo refused)" refused; }; g() { sed -n "s/^$1=\"\(.*\)\"/\1/p" $L/globals.env | tail -n 1; }

sect "LAN Settings: a new address"
lan() { for kv in LAN_IP_ADDR=192.168.1.1 LAN_SUBNET=255.255.255.0 DHCP_MODE=2 LAN_DHCP_POOL_START=192.168.1.100 LAN_DHCP_POOL_END=192.168.1.200 LAN_DHCP_GATEWAY=192.168.1.1; do mib_set ${kv%%=*} ${kv#*=}; done; }; lan; : > /tmp/calls
now() { echo "$(mib_get LAN_IP_ADDR) $(mib_get LAN_DHCP_POOL_START) $(mib_get LAN_DHCP_POOL_END) $(mib_get LAN_DHCP_GATEWAY)"; }
cgi lme.cgi lan_ip_save 'ip=192.168.50.1&subnet=255.255.255.0'; ck "the DHCP range and gateway move with it" "$(js 'd["ip"]') $(now)" "192.168.50.1 192.168.50.1 192.168.50.100 192.168.50.200 192.168.50.1"; ck "it is used at once, and the DHCP server starts again" "$(soon 'grep -q "^dhcp_control restart" /tmp/calls' 10) $(grep -c '^ifconfig br0 192.168.50.1 ' /tmp/calls)" "yes 1"
lan; P=$(g PORTAL_IP); P=${P:-$(sed -n 's/^PORTAL_IP="\(.*\)"/\1/p' $L/lmehspt.sh | head -n 1)}; echo "PORTAL_IP=\"$P\"" >> $L/globals.env
for x in "${P%.*}.7&subnet=255.255.255.0" "192.168.1.0&subnet=255.255.255.0" "192.168.1.255&subnet=255.255.255.0" "127.0.0.1&subnet=255.0.0.0" "192.168.1.1&subnet=255.0.255.0" "192.168.1.300&subnet=255.255.255.0"; do cgi lme.cgi lan_ip_save "ip=$x"; ck "refused, nothing changes: $x (the hotspot's network, or no address for a router)" "$(now)" "192.168.1.1 192.168.1.100 192.168.1.200 192.168.1.1"; done

sect "LAN > Bridging"
stub brctl 'echo "brctl $*" >> /tmp/calls; exit 0'; mib_set BR_AGEING_TIME 7200; mib_set BR_STP_ENABLED 0; : > /tmp/calls; cgi lme.cgi bridge_save 'age=600&stp=0'; ck "ageing time saved and used" "$(js 'd["ok"],d["live"]') $(mib_get BR_AGEING_TIME) $(grep -c '^brctl setageing br0 600' /tmp/calls)" "True True 600 1"
for a in 'age=9&stp=0' 'age=65536&stp=0' 'age=&stp=0' 'age=6;x&stp=0' 'age=600'; do cgi lme.cgi bridge_save "$a"; no "refused: $a"; done; ck "nothing changed by those" "$(mib_get BR_AGEING_TIME)" 600
: > /tmp/calls; echo 8 > /tmp/chip; cgi lme.cgi bridge_save 'age=600&stp=1'; ck "STP that the switch chip refuses is not switched on in the bridge alone, and the page is told" "$(js 'd["ok"],d["live"]') $(grep -c 'stp br0 on' /tmp/calls)" "True False 0"; rm /tmp/chip

if [ -f $L/www2/loopdetect.html ]; then
    sect "LAN > Loop Detection"; cp /tmp/b/mib /tmp/b/mib.plain; echo 0 > /tmp/vl
    # the table of VLANs, one line each
    stub mib 'T=/tmp/vl; n() { wc -l < $T; }; k=$2; i=${k#*.}; i=${i%%.*}; case "$1 $k" in "get LBD_VLAN_TBL.NUM") echo "NUM=$(n)" ;; "get LBD_VLAN_TBL."*) echo "vid=$(sed -n $((i + 1))p $T)" ;; "add LBD_VLAN_TBL") echo 0 >> $T; echo "LBD_VLAN_TBL.NUM=$(n)" ;; "del LBD_VLAN_TBL."*) sed -i $((i + 1))d $T ;; "set LBD_VLAN_TBL."*) sed -i "$((i + 1))s/.*/$3/" $T ;; *) exec /tmp/b/mib.plain "$@" ;; esac'
    for kv in LBD_ENABLE=1 LBD_EXIST_PERIOD=5 LBD_CANCEL_PERIOD=300 LBD_ETHER_TYPE=65530 LBD_PORT_STATUS=00,01 PON_MODE=1; do mib_set ${kv%%=*} ${kv#*=}; done; cgi lme.cgi loop_get; no "a firmware without the program: not offered"; stub loopback :
    v='[d[k] for k in ("on","every","retry","type","vlans","ports")]'; cgi lme.cgi loop_get; ck "the page shows the settings, and the loop on LAN 2" "$(js "$v")" "[1, 5, 300, 'FFFA', '0', [0, 1]]"; cgi lme.cgi loop_save 'on=1&every=10&retry=600&type=fff9&vlans=0%2C45%2C+46%2C45'; ck saved "$(js 'd["ok"]')" True; cgi lme.cgi loop_get; ck "read back" "$(js "$v")" "[1, 10, 600, 'FFF9', '0,45,46', [0, 1]]"
    for a in every=0 every=61 retry=9 type=GGGG type=0800 vlans=4095 vlans=; do b="on=1&every=5&retry=300&type=FFFA&vlans=0&"; k=${a%%=*}; cgi lme.cgi loop_save "$(printf %s "$b" | sed "s/&$k=[^&]*&/\&$a\&/;s/&$//")"; no "refused: $a"; done; cgi lme.cgi loop_get; ck "nothing changed by those" "$(js "$v")" "[1, 10, 600, 'FFF9', '0,45,46', [0, 1]]"; mv /tmp/b/mib.plain /tmp/b/mib
fi

sect "WLAN > Security: WEP"
W=WLAN1_MBSSIB_TBL; wifi() { local t i kv; for t in WLAN_MBSSIB_TBL $W; do for i in 0 1 2 3 4 5; do for kv in ssid=Net$i encrypt=4 wpaPSK=password1 wlanDisabled=1 wep=0 wlanMode=0 wep64Key1= wep128Key1=; do mib_set $t.$i.${kv%%=*} ${kv#*=}; done; done; done; }; wifi; S='save_security&band=24&idx=1'; wep() { echo "$(mib_get $W.$1.encrypt) $(mib_get $W.$1.wep)"; }
cgi wlanbasic.cgi "$S" 'encrypt=1&wep=1&wepKeyType=1&wepKeyIdx=0&wepKey=6162636465'; ck "a short key: WEP is on, not an open network" "$(wep 1) $(mib_get $W.1.wep64Key1)" "1 1 6162636465"; cgi wlanbasic.cgi "$S" 'encrypt=1&wep=2&wepKeyType=1&wepKeyIdx=0&wepKey=6162636465666768696a6b6c6d'; ck "a long one" "$(wep 1) $(mib_get $W.1.wep128Key1)" "1 2 6162636465666768696a6b6c6d"
cgi wlanbasic.cgi 'save_security&band=24&idx=2' 'encrypt=0&wep=1&wepKeyType=0&wepKeyIdx=0&wepKey=6162636465'; ck "a WEP key together with \"open\", as old pages sent it, does not open the network" "$(mib_get $W.2.encrypt)" 4
printf 'NODEMCU_IP="10.0.0.2"\nNODEMCU_MAC="021122334499"\nCOIN_PSK="k"\n' > /tmp/coin_config.env; echo '1|1|24|3' > $L/www2/data/nodemcu_ifaces.txt; cgi wlanbasic.cgi 'save_security&band=24&idx=3' 'encrypt=1&wep=1&wepKeyType=1&wepKeyIdx=0&wepKey=6162636465'; ck "WEP is refused on the WiFi of the coin slot, which can't use it" "$(mib_get $W.3.encrypt)" 4

sect "Hotspot > DHCP"
cp /tmp/shipped.env $L/globals.env; X=$D/nodemcus_extra.txt; for kv in PORTAL_IP=10.0.0.1 PORTAL_BITS=24 DHCP_START=5 DHCP_END=254 NODEMCU_IP=10.0.0.2 NODEMCU_MAC=ecfabcc8d65a COIN_PSK=psk1; do sed -i "/^${kv%%=*}=/d" $L/globals.env; echo "${kv%%=*}=\"${kv#*=}\"" >> $L/globals.env; done; printf '2|Two|10.0.0.3|aabbccddee02|8080|p2|1\n3|Three|10.0.0.4|aabbccddee03|8080|p3|1\n' > $X; cp $L/globals.env /tmp/coin_config.env
dhcp() { cgi hotspot.cgi dhcp_set "gateway=$1&bits=$2&dhcp_start=$3&dhcp_end=$4&dns=1.1.1.1"; }; slots() { echo "$(g NODEMCU_IP) $(cut -d'|' -f3 $X | tr '\n' ' ')"; }
while read -r t; do dhcp $t; no "refused: gateway, mask, range = $t"; done <<'T'
10.0.0.1 24 10.0.0.5 10.0.1.9
10.0.0.1 21 10.0.0.5 10.0.1.9
10.0.0.0 24 10.0.0.5 10.0.0.9
10.0.0.9 24 10.0.0.5 10.0.0.20
10.0.0.1 24 10.0.0.50 10.0.0.20
10.0.0.1 22 10.0.0.5 10.0.3.255
192.168.18.5 24 192.168.18.20 192.168.18.90
10.0.0.1 22 10.0.0.4 10.0.3.254
T
ck "nothing was saved by those" "$(g PORTAL_IP) $(g DHCP_START) $(g DHCP_END)" "10.0.0.1 5 254"; dhcp 10.0.0.1 22 10.0.0.5 10.0.3.254; ck "a bigger network: saved, the coin slots keep their addresses" "$(js 'd["ok"]') $(g PORTAL_BITS) $(g DHCP_END) $(slots)" "True 22 1022 10.0.0.2 10.0.0.3 10.0.0.4 "
cgi hotspot.cgi dhcp_get; ck "the page shows it" "$(js 'd["bits"],d["dhcp_end"]')" "22 10.0.3.254"; dhcp 20.0.4.1 24 20.0.4.10 20.0.4.200; ck "a new gateway: the coin slots move behind it" "$(js 'd["ok"]') $(slots)" "True 20.0.4.2 20.0.4.3 20.0.4.4 "

sect "Sessions and Whitelist: a device on the whitelist keeps its internet"
iptables -t nat -N HOTSPOT; iptables -N HOTSPOT_FWD; C=aa:bb:cc:00:00:01; rules() { echo "$(iptables -t nat -S HOTSPOT | grep -ci "$C") $(iptables -S HOTSPOT_FWD | grep -ci "$C")"; }
online() { echo "$C $(($(cut -d. -f1 /proc/uptime) + 3600)) 3600" > /tmp/active_sessions.txt; iptables -t nat -I HOTSPOT 1 -m mac --mac-source $C -j RETURN; iptables -I HOTSPOT_FWD 1 -m mac --mac-source $C -j ACCEPT; }
cgi hotspot.cgi whitelist_add mac=aabbcc000001; cgi hotspot.cgi whitelist_add mac=aabbcc000001; ck "added twice: one rule" "$(rules)" "1 1"; online; cgi hotspot.cgi kick mac=$C; ck "Kick takes its paid session, not its free access" "$(rules)" "1 1"; online; cgi hotspot.cgi remove_user mac=$C; ck "so does Remove" "$(rules)" "1 1"
cgi hotspot.cgi whitelist_del mac=aabbcc000001; ck "taken off the whitelist: no access" "$(rules)" "0 0"; online; cgi hotspot.cgi kick mac=$C; ck "a normal customer is cut off by Kick" "$(rules)" "0 0"
rm -f /tmp/active_sessions.txt; cgi hotspot.cgi users_import "mode=merge&data=$C+paused+7200+7200+2h%0Aaa:bb:cc:00:00:02+paused+99999999999999+1+x%0Aaa:bb:cc:00:00:03+paused+0900+0900+x"; ck "Import: the time of the file, an impossible one is left out" "$(sort $D/users.txt | awk '{ printf "%s:%s ", substr($1, 16), $3 }')" "01:7200 03:900 "
cgi hotspot.cgi coin_toggle enabled=0; ck "coins switched off: also after the next start" "$(g COIN_ENABLED)" 0

sect "Hotspot > Portal"
E=$D/portal.env; v() { ( . $E; eval "printf %s \"\$$1\"" ); }; I=$L/hotspot/img; A=$L/hotspot/audio; pic=$(printf PNGDATA | base64)
cgi hotspot.cgi portal_set 'title=Juan+%26+Maria%3B+WiFi&brand=x&footer=Salamat+po'; ck "signs in the title are kept" "$(v PORTAL_TITLE)" "Juan & Maria; WiFi"; cgi hotspot.cgi portal_set 'title=%24(touch+/tmp/x)%60touch+/tmp/x%60%22;touch+/tmp/x&brand=b&footer=Salamat+po'; v PORTAL_TITLE > /dev/null; ck "text that looks like a command stays text" "$(ls /tmp/x 2>/dev/null)" ""
cgi hotspot.cgi portal_upload "img_slot=logo&img_ext=png&img_data=$pic"; ck "a new logo keeps the other texts" "$(v PORTAL_FOOTER)|$(v PORTAL_LOGO)" "Salamat po|/img/portal_logo.png"; cgi hotspot.cgi portal_set 'title=a&brand=b&footer='; ck "an empty footer is empty" "$(v PORTAL_FOOTER)" ""
cgi hotspot.cgi portal_set "title=a&brand=b&footer=$(python3 -c "print('%E2%82%B1' * 67)")"; ck "a footer that is too long is not cut inside a character" "$(v PORTAL_FOOTER | iconv -f utf8 -t utf8 > /dev/null 2>&1 && [ -n "$(v PORTAL_FOOTER)" ] && echo whole)" whole
rm -f $I/promo1.* $A/coin_sound.*; echo old > $I/promo1.jpg; cgi hotspot.cgi portal_upload "img_slot=promo1&img_ext=png&img_data=!!!!"; ck "a broken picture leaves the old one" "$(cat $I/promo1.jpg)" old; cgi hotspot.cgi portal_upload "img_slot=promo1&img_ext=png&img_data=$pic"; ck "a good one takes its place" "$(ls $I | grep promo1)" promo1.png
echo old > $A/coin_sound.mp3; cgi hotspot.cgi portal_audio_upload "audio_slot=coin_sound&audio_ext=ogg&audio_data=!!!!"; ck "a broken sound leaves the old one" "$(cat $A/coin_sound.mp3)" old; cgi hotspot.cgi portal_audio_upload "audio_slot=coin_sound&audio_ext=ogg&audio_data=$pic"; ck "a good one takes its place" "$(ls $A | grep coin_sound)" coin_sound.ogg
cgi hotspot.cgi nodemcu_add 'title=x&ip=10.0.0.9&mac=aabbccddee01&port=8080&psk=ab%7Ccd&enabled=1'; no "a coin slot key with |, which its file can't hold"; cgi hotspot.cgi ifaces_set 'hotspot_interfaces=eth0.2.0&portal_port=8080'; no "the portal on port 8080, where these pages are"; cgi hotspot.cgi config_set coin_timeout=010; no "a number with a zero in front"
sect "WLAN > Basic: a new name restarts that WiFi"
# written into the running driver, the name reaches the answers to scans but not the beacon, and phones see both names
wifi; for i in 0 1; do mib_set $W.$i.wlanDisabled 0; done; rn() { : > /tmp/calls; cgi wlanbasic.cgi "$@"; echo "$OUT $(grep -c 'set_mib ssid=' /tmp/calls) $(grep -o 'wlanapply restart .*' /tmp/calls | tr '\n' ';')"; }
ap() { echo "ssid=$1&disabled=0&wlanMode=0&wlanBand=$(mib_get $W.0.wlanBand)&channel=6&autoChannel=0&channelwidth=0&controlband=0&txpower=0"; }
rn 'save_ap&band=24' "$(ap Net0)&live=1" > /dev/null
ck "the main WiFi: the whole band, nothing written into the running driver" "$(rn 'save_ap&band=24' "$(ap Shop)&live=1")" "OK 0 wlanapply restart 2g all;"
ck "an extra WiFi: only that one" "$(rn 'save_iface&band=24&idx=1' 'ssid=Staff&disabled=0&live=1')" "OK 0 wlanapply restart 2g 1;"
finish
