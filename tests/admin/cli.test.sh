#!/bin/bash
# The command "tmwi" does the same as the pages: it asks the same programs, with the values unharmed, and leaves no session behind.
. "$(dirname "$0")/../lib/env.sh" || exit 1
router; echo 1.2.3 > $L/VERSION; t() { sh $L/www2/sh/tmwi.sh "$@" 2>&1; }; echo 'HOTSPOT_INTERFACES="wlan0"' >> $L/globals.env
for T in WLAN_MBSSIB_TBL WLAN1_MBSSIB_TBL; do for i in 0 1 2 3 4 5; do mib_set $T.$i.ssid "Net $i"; mib_set $T.$i.wlanDisabled $((i > 1)); mib_set $T.$i.encrypt 4; mib_set $T.$i.wlanMode 0; mib_set $T.$i.wlanBand 11; mib_set $T.$i.wpaPSK oldpassword; done; done; mib_set CHANNEL 36
stub wanapply 'exit 0'; stub ip 'exit 0'; M=aa:bb:cc:00:00:01; : > /tmp/active_sessions.txt
sect "vouchers"
O=$(t vouchers make 40 1h30m within 1d prefix ab); ck "40 codes, all different, with the beginning" "$(echo "$O" | sort -u | grep -cE '^AB[A-Z2-9]{8}$')" 40; ck "stored with time and limit" "$(grep -cE '^AB[A-Z2-9]{8} 5400 validity_min=1440$' $D/vouchers.txt)" 40
t vouchers add mine 500MB > /dev/null; ck "own data code" "$(tail -n 1 $D/vouchers.txt)" "MINE 0 type=data amount_mb=500"; has "the list" "$(t vouchers)" "MINE"; has "no such amount" "$(t vouchers add x 5x)" "not an amount"
ck "delete one" "$(t vouchers delete MINE; grep -c . $D/vouchers.txt)" "1 deleted.
40"; has "deleting all asks first" "$(t vouchers delete all < /dev/null)" "Add -y"; ck " nothing happened" "$(grep -c . $D/vouchers.txt)" 40; t -y vouchers delete all > /dev/null; ck " with -y" "$(grep -c . $D/vouchers.txt)" 0
t vouchers add small 0500mb > /dev/null; ck "0500 is 500" "$(tail -n 1 $D/vouchers.txt)" "SMALL 0 type=data amount_mb=500"; echo "AB-C2 60" >> $D/vouchers.txt; t vouchers add abc2 1h > /dev/null; ck "delete in small letters, and one from the file by hand" "$(t vouchers delete small AB-C2; cut -d' ' -f1 $D/vouchers.txt)" "2 deleted.
ABC2"; t vouchers delete ABC2 > /dev/null
sect "rates"
t rates time 5=1h 10=3h/1d > /dev/null; ck "time rates" "$(grep '^COIN_RATES=' $L/globals.env)" 'COIN_RATES="5:60:0 10:180:1440"'; has "shown" "$(t rates)" "10      3h        1d"; t rates data 5=1GB > /dev/null; ck "data rates" "$(grep '^DATA_RATES=' $L/globals.env)" 'DATA_RATES="5:1000:0"'
O=$(t rates time 5=1h 7=abc); has "one wrong rate" "$O" "not an amount"; ck " changes nothing" "$(grep '^COIN_RATES=' $L/globals.env)" 'COIN_RATES="5:60:0 10:180:1440"'
sect "customers"
t sessions add AA-BB-CC-00-00-01 30m > /dev/null; ck "30 minutes are 30 minutes" "$(cut -d' ' -f1,3 /tmp/active_sessions.txt)" "$M 1800"; t sessions add $M 1h > /dev/null; ck "an hour more" "$(cut -d' ' -f3 /tmp/active_sessions.txt)" 5400; t sessions take $M 30m > /dev/null; ck "30 minutes less" "$(awk '{print ($2 > 0)}' /tmp/active_sessions.txt)$(grep -c "^$M active 3[56][0-9][0-9] " $D/users.txt)" 11
has "list" "$(t sessions)" "$M"; t sessions pause $M > /dev/null; ck "paused, the time is kept" "$(grep -c "^$M paused 3[56]" $D/users.txt)" 1; has "not a MAC" "$(t sessions add nonsense 1h)" "not a MAC"; t -y sessions remove $M > /dev/null; ck "removed" "$(grep -c "$M" $D/users.txt)" 0
t whitelist add 00:11:22:33:44:55 > /dev/null; ck "whitelist" "$(t whitelist)" 001122334455
sect "WiFi and WAN"
N='Tita Baby'\''s "Net" & 100% + ₱5'; O=$(t wifi name 5 "$N"); ck "a name with every kind of character" "$(mib_get WLAN_MBSSIB_TBL.0.ssid)" "$N"; ck "the rest of that WiFi is as it was" "$(mib_get WLAN_MBSSIB_TBL.0.wlanDisabled)$(mib_get WLAN_MBSSIB_TBL.0.wlanMode)" 00
has "says how to keep it" "$O" "tmwi confirm"; has "confirm" "$(t confirm)" "5 GHz: kept"; ck "nothing left to confirm" "$(t confirm)" "Nothing is waiting."; t wifi password 24.1 'new pass&word' > /dev/null; ck "password" "$(mib_get WLAN1_MBSSIB_TBL.1.wpaPSK)" 'new pass&word'; has "too short" "$(t wifi password 5 short)" "8 to 63"
t -y wifi off 5.1 > /dev/null; ck "off" "$(mib_get WLAN_MBSSIB_TBL.1.wlanDisabled)" 1; has "wrong WiFi" "$(t wifi on 6)" "which WiFi"
for x in unicastCipher=3 wpa2UnicastCipher=3 encrypt=6 wpaAuth=2; do mib_set WLAN_MBSSIB_TBL.1.${x%=*} ${x#*=}; done; t wifi password 5.1 mixedpassword > /dev/null; t confirm > /dev/null; ck "WPA/WPA2 stays WPA/WPA2" "$(for x in encrypt unicastCipher wpa2UnicastCipher wpaPSK; do mib_get WLAN_MBSSIB_TBL.1.$x; echo; done | tr '\n' ' ')" "6 3 3 mixedpassword "
mib_set WLAN_MBSSIB_TBL.1.wpaAuth 1; mib_set WLAN_MBSSIB_TBL.1.rsIpAddr 192.168.1.8; has "a WiFi with RADIUS keeps it" "$(t wifi password 5.1 otherpassword)" RADIUS; ck " nothing changed" "$(mib_get WLAN_MBSSIB_TBL.1.wpaPSK)$(mib_get WLAN_MBSSIB_TBL.1.wpaAuth)" mixedpassword1
echo eth0.3.0 > /tmp/repurpose_active; echo 1 > /tmp/repurpose_defroute_eth0.3.0; echo 192.0.2.1 > /tmp/repurpose_gw_eth0.3.0; has "a LAN port is the WAN" "$(t status)" "WAN        eth0.3.0"; has " a profile cannot take over" "$(t -y wan default none)" "DHCP Client"; echo 0 > /tmp/repurpose_defroute_eth0.3.0; hasnt " without the default route it does not matter" "$(t status)" eth0.3.0; rm /tmp/repurpose_*
sect "all other actions"
for x in acs:set_enabled modules:uninstall tailscale:logout; do ck "actions of ${x%:*}" "$(t actions ${x%:*} | grep -cx ${x#*:})" 1; done
has "call" "$(t call hotspot vouchers_get)" '"vouchers":[]'; has "show" "$(t show hotspot income)" "daily = 0"; t call hotspot voucher_toggle enabled=0 > /dev/null; ck "call with a value is a change" "$(grep '^VOUCHER_ENABLED=' $L/globals.env)" 'VOUCHER_ENABLED="0"'
t call hotspot no_such_thing > /dev/null; ck "a refused call says so to a script" $? 1; has "actions" "$(t actions wan-profile)" set_dgw; has "unknown command" "$(t nonsense)" "unknown command"; has "status" "$(t status)" "1.2.3"; has "help" "$(t)" "tmwi vouchers make"
has "no terminal: stop asks" "$(t hotspot stop < /dev/null)" "Add -y"
# a login shell reads the start files of this machine too. Ubuntu's are for bash: the router's old shell stops at them, and the router has none of them
[ ! -d /etc/profile.d ] || mount -t tmpfs t /etc/profile.d
sed -n '/^busybox grep.*tmwi()/p' $L/www2/sh/startup.sh > /tmp/line; sh /tmp/line; sh /tmp/line; ck "a login shell knows the command, once" "$(grep -c 'tmwi()' /tmp/.profile) $(echo 'tmwi call hotspot vouchers_get; exit' | HOME=/tmp bash -c 'exec -a -sh /bin/sh' 2>/dev/null | grep -c vouchers)" "1 1"; ck "the Terminal page's shell too" "$(grep -c 'HOME=/tmp.*httpd' $L/startup.sh)$(grep -c 'HOME=/tmp.*httpd' $L/ota.sh)" 12
: > /tmp/calls; has "a restart" "$(t -y reboot)" "The router restarts"; ck " it does" "$(wait_for 'grep -q "^reboot" /tmp/calls' 20 && echo yes)" yes
ck "no session and no file stays behind" "$(ls /tmp/sessions | wc -l)$(ls -d /tmp/tmwi.* 2>/dev/null | wc -l)" 00
finish
