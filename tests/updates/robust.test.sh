#!/bin/bash
# Updates and modules when something is in the way: a second job, a page that was left open, a full flash, too little memory, an empty state file.
# The router goes on as before, the owner is told once, and the page says what happened.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/updates.sh"
fast_sleep '4|5'; up_router "" on; small_release 9.0.1; O="sh $L/ota.sh"; M="sh $L/module_ctl.sh"; wait_for '[ "$(hs_state)" = "$HS_ON" ]' 60; quiet
dog() { cat /tmp/hotspot_watchdog.pid; }; told() { grep -c "$1" /tmp/told 2>/dev/null || true; }; printf '#!/bin/sh\necho "$1" >> /tmp/told\n' > $L/www2/sh/notify.sh

sect "automatic updates, the switch"
printf 'OTA_CHANNEL="dev"\nOTA_AUTO="1"\nMOD_AUTO_UPDATE="0"' > $L/ota.env; cgi ota.cgi setauto auto=0; ck "off, although the file had no end of line" "$(js 'd["auto"]') $(sort $L/ota.env | tr '\n' ' ')" '0 MOD_AUTO_UPDATE="0" OTA_AUTO="0" OTA_CHANNEL="dev" '
stub mktemp 'exit 1'; $O set_auto 1 > /tmp/o; ck "cannot be written: nothing is said to be saved, nothing changed" "$(cat /tmp/o) $(grep OTA_AUTO $L/ota.env)" ' OTA_AUTO="0"'; rm /tmp/b/mktemp; hash -r; printf 'OTA_AUTO="1"\n' > $L/ota.env

sect "one job at a time"
$O cron > /tmp/out 2>&1; quiet; ck "updated" "$(ver)" 9.0.1; sleep 300 & S1=$!; echo $S1 > /tmp/ota.lock; echo success > /tmp/ota_status
for a in apply rollback; do cgi ota.cgi $a "action=$a"; ck "$a while another job is being finished: the page is told, nothing starts" "$(echo "$HEAD" | grep -c 409) $(echo "$OUT" | grep -c 'still being finished') $(cat /tmp/ota_status) $(ver)" "1 1 success 9.0.1"; done
kill $S1; wait $S1 2>/dev/null; cgi ota.cgi apply "action=apply"; ck "the lock of a program that is gone does not count" "$OUT" OK; wait_for '[ "$(ota_state)" = current ]' 20; quiet
ck "the version is there already: said, nothing is changed, and the way back stays" "$(ota_state) $(ver) $(cat $L/VERSION.ota_old)" "current 9.0.1 9.0.0"

sect "an update that cannot be installed"
printf '#!/bin/sh\necho "$1" >> /tmp/told\n' > $L/www2/sh/notify.sh
small_release 9.0.2; echo x >> $SRV/rel/v9.0.2/lmepisowifi-9.0.2.tar.gz; : > /tmp/told; for i in 1 2 3; do $O cron > /tmp/out 2>&1; quiet; done; ck "told once, not every 6 hours" "$(told 9.0.2) $(ver) $(ota_state)" "1 9.0.1 failed"
touch $SRV/down; $O cron > /tmp/out 2>&1; quiet; ck "no server: the log does not say up to date" "$(grep -c 'up to date' /tmp/ota.log) $(grep -c 'could not look' /tmp/ota.log)" "0 1"; rm $SRV/down

sect "too little room for a module"
echo own > $L/hotspot/audio/coin_sound.ogg; rm -f $L/hotspot/audio/coin_sound.mp3; echo owner > $L/hotspot/img/favicon.ico; rm -rf "$SRV/main" "$SRV/rel"; small_release 9.0.1 9.0.5; P=$(dog)
cp $SRV/main/modules.txt /tmp/reg; sed -i '0,/^size=.*/s//size=900000000000/' $SRV/main/modules.txt; ck "memory: said" "$($M install hotspot)" '{"ok":false,"error":"no_ram"}'; cp /tmp/reg $SRV/main/modules.txt
mount -o remount,size=$(($(du -sk $L | cut -f1) + 600))k $L; ck "flash: said" "$($M install hotspot)" '{"ok":false,"error":"no_space"}'; ck "the hotspot was not even stopped" "$(dog) $(hs_state) $(cat $L/modules/hotspot.version)" "$P $HS_ON 9.0.1"; ck "nothing is left behind" "$(ls -A $L | grep mod_stage; find $L -name '*.mod_new')" ""
big=$(cd $L && du -sk hotspot lmehspt.sh sch iptables | awk '{s+=$1} END{print s}'); f=$(find $L/hotspot $L/sch $L/iptables -type f -exec du -k {} + | sort -rn | awk 'NR==1{print $1}'); mount -o remount,size=$(($(du -sk $L | cut -f1) + f + 1400))k $L
ck "room for the biggest file, not for a second copy of all: it is installed, file by file" "$([ $big -gt $((f + 1400)) ] && echo tight) $($M install hotspot)" 'tight {"ok":true,"version":"9.0.5"}'; mount -o remount,size=300m $L; quiet
ck "the owner's sound and icon were not touched, no shipped sound beside them" "$(cat $L/hotspot/audio/coin_sound.ogg $L/hotspot/img/favicon.ico | tr '\n' ' ')$(ls $L/hotspot/audio | grep -c coin_sound)$(ls -A $L | grep mod_stage)$(find $L -name '*.mod_new')" "own owner 1"; ck "the new files are there, and it runs" "$(cat $L/hotspot/marker) $(wait_for '[ "$(hs_state)" = "$HS_ON" ]' 60; hs_state)" "9.0.5 $HS_ON"

sect "what a power cut can leave"
mkdir -p $L/acs $L/tailscale /config/tailscale; echo x > $L/acs/acsd; echo x > $L/tailscale/tailscaled-small; for m in acs tailscale; do : > $L/modules/$m.state; echo 1.0.0 > $L/modules/$m.version; done; echo 'TS_ENABLED="1"' > /config/tailscale/config.env; blk_clear TAILSCALE
mkdir $L/.mod_stage.hotspot; echo half > $L/hotspot/x.mod_new; $M reconcile; ck "an empty state file does not remove a module" "$(cat $L/modules/acs.state $L/modules/tailscale.state | tr '\n' ' ')$(ls $L/acs/acsd $L/tailscale/tailscaled-small | wc -l)" "installed installed 2"
ck "Tailscale is on: its line is in the start file again" "$(blk TAILSCALE)" "( /lmepisowifi/tailscale/tailscale_ctl.sh boot ) &"; $M reconcile; ck "once" "$(grep -c 'tailscale_ctl.sh boot' $L/www2/sh/startup.sh) $(ls -A $L | grep mod_stage)$(ls $L/hotspot | grep mod_new)" "1 "
: > $L/modules/acs.state; rm $L/modules/acs.version; $M reconcile; ck "without a version it was never finished" "$(cat $L/modules/acs.state) $(ls -d $L/acs 2>/dev/null)" "uninstalled "

sect "the pages of a module are gone"
mkdir -p /tmp/a/acs /tmp/a/www2/cgi-bin $SRV/rel/v1; echo p > /tmp/a/acs/acsd; echo p > /tmp/a/www2/acs.html; echo p > /tmp/a/www2/cgi-bin/acs.cgi; tar -czf $SRV/rel/v1/acs.tar.gz -C /tmp/a acs www2
printf '\nid=acs\nname=A\nversion=1.0.0\nurl=%s\nsha256=%s\nsize=5\n' "$GHREL/v1/acs.tar.gz" "$(sha $SRV/rel/v1/acs.tar.gz)" >> $SRV/main/modules.txt; $M install acs > /tmp/o; echo uninstalled > $L/modules/tailscale.state; $M reconcile; rm $L/www2/acs.html $L/www2/cgi-bin/acs.cgi; $O cron > /tmp/out 2>&1; quiet; ck "the next check brings them back" "$(cat /tmp/o) $(cat $L/www2/acs.html $L/www2/cgi-bin/acs.cgi | tr '\n' ' ')" '{"ok":true,"version":"1.0.0"} p p '
finish
