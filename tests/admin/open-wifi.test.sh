#!/bin/bash
# A WiFi without a password belongs to the hotspot. A regular user without the Security page cannot bring it into the home network: not while the
# hotspot starts, not with two requests at the same moment. And after 90 seconds without "Keep" a WiFi comes back with its own password.
. "$(dirname "$0")/../lib/env.sh" || exit 1
router; mkdir -p /tmp/sessions_user /tmp/mib; T=WLAN1_MBSSIB_TBL; G=$L/globals.env; U=$(printf 'b2%.0s' {1..32}); W=$L/www2/cgi-bin
for x in wlan_apply iwpriv logger; do stub $x 'echo "'$x' $*" >> /tmp/calls; exit 0'; done; for x in wlanapply lanapply wanapply; do printf '#!/bin/sh\nexit 0\n' > $L/www2/tool/$x; done
sed -i 's/^REVERT_TIMEOUT=90/REVERT_TIMEOUT=3/' $W/wlanbasic.cgi
# the other request: /tmp/hook.set.KEY runs once just before that value is written, /tmp/hook.got.KEY just after it was read
mv /tmp/b/mib /tmp/b/mib.r; printf '#!/bin/bash\nh=/tmp/hook.set.$2; if [ "$1" = set ] && mv "$h" "$h.now" 2>/dev/null; then . "$h.now"; fi\n/tmp/b/mib.r "$@"; c=$?\nh=/tmp/hook.got.$2; if [ "$1" = get ] && mv "$h" "$h.now" 2>/dev/null; then . "$h.now"; fi\nexit $c\n' > /tmp/b/mib; chmod 755 /tmp/b/mib
may() { printf 'ENABLED=1\nNAME=staff\nHASH=$6$x$y\nPERM=%s\n' "$*" > $L/webuser.conf; }
user() { date +%s > /tmp/sessions_user/$U; printf '%s' "$3" | HTTP_COOKIE="session=$U" REMOTE_ADDR=192.168.1.5 QUERY_STRING="action=$2" REQUEST_METHOD=POST CONTENT_LENGTH=${#3} sh $W/$1 > /tmp/answer 2>/tmp/stderr; OUT=$(tr -d '\r' < /tmp/answer); }
code() { sed -n 's/.*Status: \([0-9]*\).*/\1/p' <<< "$OUT" | head -n 1; }
sleep 900 & RUN=$!
hotspot() { rm -rf /tmp/lmehspt.starting /tmp/hotspot_watchdog.pid; sed -i '/^HOTSPOT_ENABLED=\|^HOTSPOT_INTERFACES=\|^HOTSPOT_BR=/d' $G; printf 'HOTSPOT_ENABLED="1"\nHOTSPOT_BR="br1"\nHOTSPOT_INTERFACES="%s"\n' "$2" >> $G
    case $1 in runs) echo $RUN > /tmp/hotspot_watchdog.pid ;; starts) mkdir /tmp/lmehspt.starting; cp /bin/sleep /tmp/lmehspt; echo $RUN > /tmp/lmehspt.starting/pid ;; esac; }
g() { sed -n "s/^$1=\"\(.*\)\"/\1/p" $G; }
wifi() { rm -f /tmp/wbasic* /tmp/wsec* /tmp/hook.*; for i in 0 1 2 3 4 5; do for kv in ssid=Net$i wlanDisabled=1 wlanMode=0 encrypt=4 wpaPSK=home-password wscPsk=home-password wlanBand=10 wpaAuth=2 unicastCipher=0 wpa2UnicastCipher=2; do mib_set $T.$i.${kv%%=*} "${kv#*=}"; done; done; }
open_() { mib_set $T.$1.encrypt 0; mib_set $T.$1.wpaPSK ''; mib_set $T.$1.wscPsk ''; }
out='sed -i "s/^HOTSPOT_INTERFACES=.*/HOTSPOT_INTERFACES=\"eth0.2.0\"/" '$G

sect "switched on at the moment when it leaves the hotspot"
may wlanbasic:w; wifi; open_ 1; hotspot runs "wlan1-vap0 eth0.2.0"; user wlanbasic.cgi 'save_iface&band=24&idx=1' 'ssid=Net1&disabled=0'; ck "an open WiFi of the hotspot can be switched on" "$(code) $(mib_get $T.1.wlanDisabled)" "200 0"
wifi; open_ 1; echo "$out" > /tmp/hook.set.$T.1.wlanDisabled; user wlanbasic.cgi 'save_iface&band=24&idx=1' 'ssid=New&disabled=0'; ck "an extra WiFi stays off, with its old name" "$(code) $(mib_get $T.1.wlanDisabled) $(mib_get $T.1.ssid)" "409 1 Net1"
wifi; open_ 0; hotspot runs "wlan1 eth0.2.0"; echo "$out" > /tmp/hook.set.$T.0.wlanDisabled; user wlanbasic.cgi 'save_ap&band=24' 'ssid=New&disabled=0&wlanMode=0&wlanBand=10'; ck "the main WiFi too" "$(code) $(mib_get $T.0.wlanDisabled) $(mib_get $T.0.ssid)" "409 1 Net0"

sect "and the other way round"
may hotspot-ifaces:w hotspot:w; on="printf 0 > /tmp/mib/$T.1.wlanDisabled"
wifi; open_ 1; hotspot runs "wlan1-vap0 eth0.2.0"; user hotspot.cgi ifaces_set 'hotspot_br=br1&hotspot_interfaces=eth0.2.0'; has "a WiFi that is off can leave the hotspot" "$OUT" '"ok":true'; ck "saved" "$(g HOTSPOT_INTERFACES)" eth0.2.0
wifi; open_ 1; hotspot runs "wlan1-vap0 eth0.2.0"; echo "$on" > /tmp/hook.got.$T.1.wlanDisabled; user hotspot.cgi ifaces_set 'hotspot_br=br7&hotspot_interfaces=eth0.2.0'; has "switched on meanwhile: it stays in the hotspot" "$OUT" open_wifi_needs_security; ck "nothing was changed" "$(g HOTSPOT_INTERFACES) $(g HOTSPOT_BR) $(g HOTSPOT_ENABLED)" "wlan1-vap0 eth0.2.0 br1 1"
wifi; open_ 1; echo "$on" > /tmp/hook.got.$T.1.wlanDisabled; user hotspot.cgi hotspot_stop ''; has "Stop, and switched on meanwhile" "$OUT" open_wifi_needs_security; ck "the hotspot goes on" "$(g HOTSPOT_ENABLED) $(grep -c '^HOTSPOT_ENABLED="*0' $L/lmehspt.sh /tmp/coin_config.env 2>/dev/null | grep -vc ':0')" "1 0"

sect "the way back after 90 seconds, when the hotspot was starting"
may wlanbasic:w hotspot-ifaces:w; wifi; open_ 0; mib_set $T.0.wlanDisabled 0; hotspot starts "wlan1 eth0.2.0"; user wlanbasic.cgi 'save_ap&band=24' 'ssid=Net0&disabled=1&wlanMode=0&wlanBand=10'; ck "off" "$(code) $(mib_get $T.0.wlanDisabled)" "200 1"
user hotspot.cgi ifaces_set 'hotspot_br=br1&hotspot_interfaces=eth0.2.0'; wait_for '[ ! -e /tmp/wbasic24_pending ]' 15; ck "it left the hotspot meanwhile: it does not come back on" "$(ls /tmp/wbasic24_pending 2>/dev/null) $(mib_get $T.0.wlanDisabled)" " 1"
wifi; open_ 1; mib_set $T.1.wlanDisabled 0; hotspot starts "wlan1-vap0 eth0.2.0"; cgi wlanbasic.cgi 'save_security&band=24&idx=1' 'encrypt=4&psk=new-password'; ck "the admin sets a password and does not confirm" "$(mib_get $T.1.encrypt)" 4
eval "$out"; wait_for '[ "$(mib_get $T.1.encrypt)" = 0 ]' 15; sleep .5; ck "open again, but off" "$(mib_get $T.1.encrypt) $(mib_get $T.1.wlanDisabled)" "0 1"

sect "from access point to client and back"
wifi; mib_set $T.0.wlanDisabled 0; hotspot runs eth0.2.0; cgi wlanbasic.cgi 'save_ap&band=24' 'ssid=Net0&disabled=0&wlanMode=1&wlanBand=10'; ck "client" "$(mib_get $T.0.wlanMode)" 1
cgi wlanbasic.cgi 'sta_connect&band=24' 'ssid=Neighbour&encrypt=4&psk=their-password'; ck "connected to another network" "$(mib_get $T.0.ssid) $(mib_get $T.0.wpaPSK)" "Neighbour their-password"; ck "the passwords in /tmp are for root only" "$(find /tmp/wbasic24_sec -perm 600)" /tmp/wbasic24_sec
wait_for '[ ! -e /tmp/wbasic24_pending ]' 15; ck "not confirmed: the own name, mode, encryption and password" "$(for k in ssid wlanMode encrypt wpaPSK wscPsk; do mib_get $T.0.$k; echo; done | tr '\n' ' ')$(ls /tmp/wbasic24_sec 2>/dev/null)" "Net0 0 4 home-password home-password "

sect "the vendor's second account"
mib_set SUSER_NAME boss; mib_set SUSER_PASSWORD old-secret; rm -f /tmp/mib/USER_NAME; P='&cur_passwd=old-secret'
cgi lme.cgi account_settings "suser_name=vendor$P"; has "no answer from the settings: no new name" "$OUT" "do not answer"; ck "the old one stays" "$(mib_get SUSER_NAME)" boss
mib_set USER_NAME vendor; cgi lme.cgi account_settings "suser_name=vendor$P"; has "the vendor's name is taken" "$OUT" "uses this name"; mib_set USER_NAME ''; cgi lme.cgi account_settings "suser_name=chief$P"; ck "a router without a second account: the admin can be renamed" "$(mib_get SUSER_NAME)" chief
finish
