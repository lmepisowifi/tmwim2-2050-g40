#!/bin/bash
# The Hotspot module: removing it takes the captive portal away and keeps the customers' balances, installing it brings everything back.
# Also rolling the web interface back after the module was installed or removed, and own pictures and sounds.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/updates.sh"
fast_sleep '4|5'; up_router "" on; cp -r $L /tmp/tree; small_release 9.0.0; O="sh $L/ota.sh"; printf 'OTA_AUTO="1"\n' > $L/ota.env; wait_for '[ "$(hs_state)" = "$HS_ON" ]' 60; quiet; ck "the hotspot runs" "$(hs_state)" "$HS_ON"
FROM=/tmp/tree       # the packages are made of this
files() { (cd $L && ls -d hotspot lmehspt.sh sch iptables www2/hotspot*.html www2/cgi-bin/hotspot.cgi 2>/dev/null | wc -l); }; ALL=$(files); mc() { sh $L/module_ctl.sh "$@"; }
# install - on the Modules page, until it says how it ended
install() { cgi modules.cgi install "id=hotspot"; ck "$1: the page starts it" "$(js 'd["started"]')" True; wait_for 'cgi modules.cgi "install_status&id=hotspot"; [ "$(js "d[\"status\"]")" = done ]' 90; R=$(js 'd["result"]["error"] if d["result"].get("error") else d["result"]["version"]'); quiet; }
on() { wait_for '[ "$(hs_state)" = "$HS_ON" ]' 60; ck "$1: the hotspot runs" "$(hs_state) $(gget HOTSPOT_ENABLED)" "$HS_ON 1"; }
off() { ck "$1: the hotspot WiFi is back in the LAN, without the portal and its rules" "$(hs_state)" "$HS_OFF"; ck "$1: no packet goes to a rule of the hotspot any more" "$({ iptables -S; iptables -t nat -S; iptables -t mangle -S; } | grep '^-A [A-Z]* ' | grep 'HOTSPOT\|10\.0\.0\.\|br1')$([ -e /sys/class/net/br1 ] && echo br1)" ""; ck "$1: its files are gone" "$(files) $(cat $L/modules/hotspot.state)" "0 uninstalled"; }

sect "remove it while it runs"
echo insert_bg_music > $D/.audio_cleared; rm $L/hotspot/audio/insert_bg_music.mp3      # as the Portal page does it
gone() { cgi modules.cgi uninstall "id=hotspot"; quiet; ck "$1: the page" "$(js 'd["ok"]')" True; off "$1"; settings "$1" gone; }
gone "removed"; ck "the admin page answers, the page of the hotspot is not there" "$(page_code login.html) $(page_code hotspot.html)" "200 404"; mc reconcile; $O cron > /tmp/out 2>&1; quiet; off "after a restart and the next check"

sect "installing that goes wrong"
cp -r $SRV /tmp/good; again() { rm -rf $SRV; cp -r /tmp/good $SRV; }; none() { ck "$1: the page says why" "$R" "$2"; off "$1"; ck "$1: no lock is left" "$(ls $L/modules | grep -c installing)" 0; again; }
sed -i '0,/^sha256=..../s//sha256=0000/' $SRV/main/modules.txt; install "wrong checksum"; none "wrong checksum" checksum_mismatch; echo 200000 > $SRV/cutpack; install "cut off"; none "cut off" checksum_mismatch
sed -i '0,/^url=/s,^url=.*,url=https://github.com/somebody/else/releases/download/v1/x.tar.gz,' $SRV/main/modules.txt; install "package of another repository"; none "package of another repository" url_outside_repo
touch $SRV/down; install "no server"; none "no server" registry_fetch_failed; mount -o remount,size=$(($(du -sk $L | cut -f1) + 700))k $L; install "full flash"; mount -o remount,size=300m $L; none "full flash" apply_failed

sect "install it"
install "installed"; ck "installed: the version" "$R $(cat $L/modules/hotspot.version)" "9.0.0 9.0.0"; on "installed"; ck "installed: all its files and pages" "$(files) $(page_code hotspot.html)" "$ALL 200"; settings "installed"
ck "own coin sound instead of the shipped one, and the sound that the owner removed stays away" "$(ls $L/hotspot/audio | tr '\n' ' ')" "coin_sound.ogg "

sect "an update of the module alone"
small_release 9.0.0 9.0.1; $O cron > /tmp/out 2>&1; quiet; on "module update"; ck "module update: only the module is new" "$(ver) $(cat $L/modules/hotspot.version) $(cat $L/hotspot/marker)" "9.0.0 9.0.1 9.0.1"; settings "module update"
small_release 9.0.0 9.0.2; mkdir -p /tmp/coin_sessions; echo 1 > /tmp/coin_sessions/0123456789abcdef; $O cron > /tmp/out 2>&1; quiet; ck "a customer is inserting coins: the module update waits for the next check" "$(cat $L/modules/hotspot.version)" 9.0.1; rm /tmp/coin_sessions/*
sed -i 's/^MOD_AUTO_UPDATE=.*//' $L/ota.env; mc set_auto 0 > /dev/null; $O cron > /tmp/out 2>&1; quiet; ck "module updates switched off" "$(cat $L/modules/hotspot.version)" 9.0.1
cgi hotspot.cgi hotspot_stop ""; wait_for '[ "$(hs_state)" = "$HS_OFF" ]' 30; ck "Stop on Hotspot > Controls" "$(hs_state) $(gget HOTSPOT_ENABLED)" "$HS_OFF 0"; mc set_auto 1 > /dev/null; $O cron > /tmp/out 2>&1; quiet
ck "the update of a hotspot that is switched off does not start it" "$(cat $L/modules/hotspot.version) $(hs_state) $(gget HOTSPOT_ENABLED)" "9.0.2 $HS_OFF 0"

sect "roll back the web interface after the module changed"
small_release 9.0.3 9.0.2; $O apply > /tmp/out 2>&1; quiet; gone "removed after the update"; $O rollback > /tmp/out 2>&1; quiet; ck "rolled back" "$(ver)" 9.0.0; off "rolled back, the module stays removed"
small_release 9.0.4 9.0.2; $O apply > /tmp/out 2>&1; quiet; off "updated without the module"; install "installed after the update"; on "installed after the update"
blk_clear REBOOT_SCHED; blk_set REBOOT_SCHED 'echo reboot'; blk_clear WAN_REPURPOSE; echo 'GW=192.0.2.9' > $L/www2/data/br0_static.env; echo new > $L/hotspot/audio/bg_music.mp3
# pressed twice
(sh $L/ota.sh rollback > /tmp/out 2>&1 &); $O rollback > /tmp/out2 2>&1; quiet
ck "rolled back: the version" "$(ver) $(ota_state)" "9.0.0 success"; ck "rolled back: the pages of the module are there" "$(files) $(page_code hotspot.html)" "$ALL 200"; on "rolled back"
ck "rolled back: the settings of today, not those of the day of the update" "$(cat $L/www2/data/br0_static.env) $(blk REBOOT_SCHED) $(cat $L/hotspot/audio/bg_music.mp3)$(blk WAN_REPURPOSE)" "GW=192.0.2.9 echo reboot new"
ck "rolled back: each part is there once" "$(for c in $COMP; do [ -e $L/$c ] || echo "no $c"; done; ls -d $L/*.ota_* 2>/dev/null)" ""; $O cron > /tmp/out 2>&1; quiet; ck "what the owner removed does not come back at the next check" "$(blk WAN_REPURPOSE)" ""
finish
