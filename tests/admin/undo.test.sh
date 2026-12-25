# A change of the WiFi, the LAN port or the DHCP mode that nobody confirms (because the router can't be reached any more) goes back completely
# after 90 seconds. Here the 90 seconds are 2. And a change that is confirmed stays.
. "$(dirname "$0")/../lib/env.sh" || exit 1
router; C=$L/www2/cgi-bin; sed -i 's/^\([A-Z_]*REVERT_TIMEOUT\)=90/\1=2/; s/^ADV_TIMEOUT=90/ADV_TIMEOUT=2/' $C/wlanbasic.cgi $C/wlanadvanced.cgi $C/lme.cgi
ck "the time to confirm can be shortened for this test" "$(grep -cE '^(LAN_REVERT|DHCP_REVERT|REVERT|ADV)_TIMEOUT=2$' $C/wlanbasic.cgi $C/wlanadvanced.cgi $C/lme.cgi | cut -d: -f2 | tr '\n' ' ')" "1 1 3 "
stub wlanapply 'echo "wlanapply $*" >> /tmp/calls; exit 0'; cp /tmp/b/wlanapply $L/www2/tool/wlanapply; for x in tc ip iptables ifconfig brctl arp; do stub $x "echo \"$x \$*\" >> /tmp/calls; exit 0"; done
printf '#!/bin/sh\necho "dhcp_control $* mode=$(cat /tmp/mib/DHCP_MODE)" >> /tmp/calls\n' > $L/www2/sh/dhcp_control.sh
W5=WLAN_MBSSIB_TBL; W24=WLAN1_MBSSIB_TBL
wifi() { rm -rf /tmp/mib /tmp/w[a-z]*_* /tmp/hotspot_watchdog.pid; mkdir -p /tmp/mib; local t i kv
    for t in $W5 $W24; do for i in 0 1 2 3 4 5; do for kv in ssid=$t$i wlanDisabled=1 wlanMode=0 wlanBand=11 encrypt=6 unicastCipher=0 wpa2UnicastCipher=2 wpaPSK=password$i wscPsk=password$i dotIEEE80211W=0 sha256=0 wep=1 wepKeyType=0 wepDefaultKey=0 authType=0 wpaAuth=2 enable1X=0 wep64Key1=1 \
        txbf=1 txbf_mu=1 mc2u_disable=1 tx_restrict=0 rx_restrict=0 rateAdaptiveEnabled=1 fixedTxRate=0; do printf %s "${kv#*=}" > /tmp/mib/$t.$i.${kv%%=*}; done; done; done
    for kv in CHANNEL=36 WLAN_CHANNELWIDTH=2 WLAN_CONTROLBAND=0 WLAN_11NCOEXIST=0 WLAN_RFPOWER_SCALE=0 AUTO_CHANNEL=0 WLAN1_CHANNEL=6 WLAN1_CHANNELWIDTH=0 WLAN1_CONTROLBAND=0 WLAN1_11NCOEXIST=0 WLAN1_RFPOWER_SCALE=0 WLAN1_AUTO_CHANNEL=0 WLAN_SHORTGI=1 WLAN1_SHORTGI=1; do mib_set ${kv%%=*} ${kv#*=}; done
    mib_set $W5.0.wlanDisabled 0; mib_set $W24.0.wlanDisabled 0; one 0 0 0; hot 1; }
one() { echo "{\"enabled\":$1,\"iface24\":$2,\"iface5\":$3}" > $L/www2/data/merged_ssid.json; }                 # Unified SSID: on or off, which WiFi of 2.4 and of 5 GHz
hot() { sed -i '/^HOTSPOT_\(ENABLED\|INTERFACES\)=/d' $L/globals.env; printf 'HOTSPOT_ENABLED="%s"\nHOTSPOT_INTERFACES="%s"\n' $1 "${2-wlan1 wlan0-vap0}" >> $L/globals.env; cp $L/globals.env /tmp/coin_config.env
    if [ $1 = 1 ]; then sleep 1000 & echo $! > /tmp/hotspot_watchdog.pid; else rm -f /tmp/hotspot_watchdog.pid; fi; }
all() { (cd /tmp/mib && grep -H '' *); }
# waits NAME: until the way back is done (its "pending" file goes as the last thing)
back() { wait_for '! ls /tmp/*_pending >/dev/null 2>&1' 25 || ck "$1: the way back never came" no yes; }
same() { back "$1"; ck "$1: not confirmed, every setting has to be as before" "$(all | diff /tmp/before - | head -n 6)" ""; }
save() { all > /tmp/before; cgi "$@"; ck "saved ($2)" "${OUT:0:2}" OK; ck "the router waits for a confirmation ($2)" "$(ls /tmp/*_pending 2>/dev/null | wc -l)" 1; }
ap() { echo "ssid=$1&disabled=$2&wlanMode=0&wlanBand=11&channel=$3&autoChannel=0&channelwidth=$4&controlband=0&txpower=0$5"; }; NEWPW="encrypt=6&wpa2UnicastCipher=2&psk=newpassword"

sect "WiFi Basic"
wifi; save wlanbasic.cgi "save_ap&band=24" "ssid=NEW&disabled=0&wlanMode=0&wlanBand=10&channel=11&autoChannel=0&channelwidth=1&controlband=1&txpower=2"; ck "the new name is set" "$(mib_get $W24.0.ssid)" NEW; same "name, channel, width, mode and power of 2.4 GHz"
wifi; save wlanbasic.cgi "save_ap&band=5" "$(ap ${W5}0 1 36 2)"; same "5 GHz switched off"
wifi; mib_set $W5.0.wlanDisabled 1; save wlanbasic.cgi "save_ap&band=5" "$(ap ${W5}0 0 36 2)"; same "5 GHz switched on"
wifi; mib_set $W24.0.encrypt 0; save wlanbasic.cgi "save_ap&band=24" "$(ap ${W24}0 1 6 0 '&live=1')"; same "the hotspot's open WiFi switched off"
wifi; one 1 0 1; mib_set $W5.1.encrypt 0; mib_set $W5.1.wlanDisabled 0; mib_set $W24.0.encrypt 0; save wlanbasic.cgi "save_ap&band=24" "ssid=NEW&disabled=1&wlanMode=0&wlanBand=11&channel=1&autoChannel=1&channelwidth=1&controlband=1&txpower=2"; same "a WiFi with one name on both bands"
wifi; save wlanbasic.cgi "save_ap&band=5" "$(ap FIRST 0 36 2)"; cp /tmp/before /tmp/first; cgi wlanbasic.cgi "save_ap&band=5" "$(ap SECOND 0 36 2)"; cgi wlanbasic.cgi "confirm&band=5"; sleep 3; ck "saved twice, the second confirmed: the timer of the first does not touch it" "$(mib_get $W5.0.ssid)" SECOND

sect "Security"
wifi; mib_set $W24.0.encrypt 0; save wlanbasic.cgi "save_security&band=24&idx=0" "$NEWPW"; ck "the password is set" "$(mib_get $W24.0.wpaPSK)" newpassword; same "a password on the hotspot's open WiFi"
wifi; one 1 0 1; mib_set $W5.1.wlanDisabled 0; save wlanbasic.cgi "save_security&band=24&idx=0" "$NEWPW"; ck "one name on both bands: the password is on both" "$(mib_get $W5.1.wpaPSK)" newpassword; same "a password for both bands"
wifi; mib_set $W5.5.wlanDisabled 0; save wlanbasic.cgi "save_security&band=5&idx=5" "$NEWPW"; same "the password of the repeater"
wifi; save wlanbasic.cgi "save_security&band=24&idx=0" "$NEWPW"; cgi wlanbasic.cgi "confirm&band=24"; sleep 3; ck "confirmed: the new password stays" "$(mib_get $W24.0.wpaPSK)" newpassword

sect "the way back opens no door"
# The hotspot's open WiFi is switched off, and before that is confirmed it leaves the hotspot. As it was, it would be an open WiFi in the home network.
wifi; mib_set $W24.0.encrypt 0; hot 1 "wlan1 wlan0-vap0"; save wlanbasic.cgi "save_ap&band=24" "$(ap ${W24}0 1 6 0)"; hot 1 "wlan0-vap0"; back "WiFi taken out of the hotspot"; ck "an open WiFi that left the hotspot meanwhile stays off" "$(mib_get $W24.0.wlanDisabled)" 1
wifi; mib_set $W24.0.encrypt 0; save wlanbasic.cgi "save_security&band=24&idx=0" "$NEWPW"; hot 1 "wlan0-vap0"; back "WiFi with a new password taken out of the hotspot"; ck "the same after a password: open again only if it is off" "$([ "$(mib_get $W24.0.encrypt)$(mib_get $W24.0.wlanDisabled)" != 00 ] && echo safe)" safe

sect "WLAN Advanced"
A="mimo=0&txbf=1&mc2u_disable=1&tx_restrict=10&rx_restrict=20&pmf=1&sha256=1&rate_adaptive=1&shortgi=0"
for v in 0 1; do wifi; save wlanadvanced.cgi "save&band=5&idx=0" "$A&live=$v"; ck "the limit is set" "$(mib_get $W5.0.tx_restrict) $(mib_get WLAN_SHORTGI)" "10 0"; same "WLAN Advanced (live=$v)"; done
wifi; save wlanadvanced.cgi "save&band=5&idx=0" "$A&live=1"; cgi wlanadvanced.cgi "adv_confirm&band=5"; sleep 3; ck "confirmed: it stays" "$(mib_get $W5.0.tx_restrict)" 10

sect "LAN port"
# the switch chip: /tmp/an.PORT is what it offers (1000F 100F 100H 10F 10H), /tmp/pw.PORT whether it is switched off
stub diag 'case "$*" in "port get phy-force-power-down port all") for i in 0 1 2 3; do echo "port:$i  $(cat /tmp/pw.$i)"; done ;; "port get auto-nego port "*) echo "$5 $(cat /tmp/an.$5)" ;;
"port set auto-nego port "*) p=$5; shift 6; o=; for s in 1000f 100f 100h 10f 10h; do case " $* " in *" $s "*) o="$o En" ;; *) o="$o Dis" ;; esac; done; echo $o > /tmp/an.$p ;;
"port set phy-force-power-down port "*) [ "$7" = enable ] && echo Enable > /tmp/pw.$5 || echo Disable > /tmp/pw.$5 ;; esac; exit 0'
port() { local i; for i in 0 1 2 3; do echo "En En En En En" > /tmp/an.$i; echo Disable > /tmp/pw.$i; done; wifi; for i in 0 1 2 3; do mib_set SW_PORT_TBL.$i.Enable 1; done; }; now() { sh $L/www2/sh/lan.sh status; sed -n '/BEGIN_LAN_SPEEDS/,/END_LAN_SPEEDS/p' $L/www2/sh/startup.sh; all | grep SW_PORT; }
post() { login; printf %s "$1" | HTTP_COOKIE="session=$SID" REQUEST_METHOD=POST CONTENT_LENGTH=${#1} QUERY_STRING= sh $C/lme.cgi > /tmp/answer 2>/dev/null; OUT=$(tail -n 1 /tmp/answer); ck "saved ($1)" "$OUT" OK; }
port; now > /tmp/n1; post "port=1&power=disable&speed=1000f"; ck "LAN 1 is off" "$(cat /tmp/pw.0)" Enable; back "LAN port"; ck "not confirmed: LAN 1 has its speed and power again, now and after a restart" "$(now | diff /tmp/n1 -)" ""
port; post "port=1&power=enable&speed=100h+100f"; cgi lme.cgi lan_confirm; now > /tmp/n1; has "confirmed: the speed is set again at every start" "$(cat /tmp/n1)" "ability 100h 100f"; sleep 3; ck "and stays" "$(now | diff /tmp/n1 -)" ""
post "port=1&power=disable&speed=auto"; back "LAN port with a fixed speed"; ck "not confirmed: the fixed speed is back too" "$(now | diff /tmp/n1 -)" ""

sect "DHCP mode"
wifi; mib_set LAN_IP_ADDR 192.168.1.1; mib_set DHCP_MODE 2; mib_set LAN_DHCP 1; mib_set DHCPS 192.168.1.9; all > /tmp/before; cgi lme.cgi dhcp_mode_save "mode=1&relay_server=192.168.1.77"; ck "another DHCP mode is set" "$(mib_get DHCP_MODE) $(mib_get DHCPS)" "1 192.168.1.77"
same "DHCP mode"; ck "and the DHCP server runs in the old mode again" "$(grep dhcp_control /tmp/calls | tail -n 1)" "dhcp_control restart mode=2"
cgi lme.cgi dhcp_mode_save mode=0; cgi lme.cgi dhcp_confirm; sleep 3; ck "confirmed: it stays" "$(mib_get DHCP_MODE)" 0
finish
