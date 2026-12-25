#!/bin/bash
# A download that is damaged, cut off or missing, a full flash, or a version that does not run: the router keeps the version it has, and goes on working.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/updates.sh"
fast_sleep '4|5'; up_router "" on; small_release 9.0.1; wait_for '[ "$(hs_state)" = "$HS_ON" ]' 60; quiet; ck "the hotspot runs" "$(hs_state)" "$HS_ON"
echo 'OTA_AUTO="1"' > $L/ota.env; O="sh $L/ota.sh"; $O cron > /tmp/out 2>&1
wait_for '[ "$(ver)" = 9.0.1 ]' 60; quiet; ck "a good download is installed (so the server of this test works)" "$(ver) $(ota_state)" "9.0.1 success"; wait_for '[ "$(hs_state)" = "$HS_ON" ]' 60
rm -rf $SRV; mkdir -p $SRV; small_release 9.0.2; cp -r $SRV/. /tmp/good2
# all files with their contents, and the programs that run
now() { (cd $L && find . -type f ! -path './hotspot_data/*' ! -name '.ota_*' ! -name VERSION.ota_old -print0 | sort -z | xargs -0 md5sum | md5sum); pgrep -f 'httpd|lmehspt.sh|udhcpd' | head -n 1; cat /tmp/hotspot_watchdog.pid; page_code login.html; }
same() { # NAME [WANTED-STATE]
    quiet; ck "$1: nothing on the router changed and nothing was restarted" "$(ver) $(now | tr '\n' ' ')" "9.0.1 $BEFORE"; ck "$1: nothing is left in the flash" "$(cd $L && ls -A | grep -E 'stage|_rb$|installing')" ""; [ -z "$2" ] || ck "$1: the page says" "$(ota_state)" "$2"
    rm -rf $SRV; cp -r /tmp/good2 $SRV; }
BEFORE=$(now | tr '\n' ' '); M=$SRV/main/manifest.txt
apply() { rm -f /tmp/ota_status; $O apply > /tmp/out 2>&1; }

sect "damaged"
sed -i 's/^sha256=..../sha256=0000/' $M; apply; same "wrong checksum in the manifest" failed
printf x >> $SRV/rel/v9.0.2/lmepisowifi-9.0.2.tar.gz; apply; same "the package was changed" failed
echo 1000000 > $SRV/cutpack; apply; same "the package is cut off" failed; echo 0 > $SRV/cutpack; apply; same "the package is empty" failed
at=$(grep -b '^sha256' $M | cut -d: -f1); i=0; for n in 0 12 $((at / 2)) $at $((at + 30)); do i=$((i + 1)); echo $n > $SRV/cut; if [ $((i % 2)) = 1 ]; then apply; else $O cron > /tmp/out 2>&1; fi; same "manifest cut off after $n bytes"; done
echo '<html><body>429: Too Many Requests</body></html>' > $M; ck "an error page instead of the manifest: the page gets an error, not a version" "$(OUT=$($O check); js '"error" in d')" True; apply; same "an error page instead of the manifest" failed
(cd /tmp && mkdir x && echo hello > x/readme && tar -czf $SRV/rel/v9.0.2/lmepisowifi-9.0.2.tar.gz x); sed -i "s/^sha256=.*/sha256=$(sha $SRV/rel/v9.0.2/lmepisowifi-9.0.2.tar.gz)/" $M; apply; same "a package with something else in it" failed
sed -i "s,^url=.*,url=https://github.com/somebody/else/releases/download/v9.0.2/lmepisowifi-9.0.2.tar.gz," $M; : > /tmp/urls; apply; ck "a package of another repository is not even asked for" "$(grep -c somebody /tmp/urls)" 0; same "a package of another repository" failed
sect "no server"
touch $SRV/down; cgi ota.cgi check; ck "no server: the page gets an error and the version of the router" "$(js '"error" in d, d["current"]')" "True 9.0.1"; $O cron > /tmp/out 2>&1; apply; same "no server" failed

sect "the flash is full"
full() { mount -o remount,size=$(($(du -sk $L | cut -f1) + $1))k $L; }
for c in $COMP; do rm -rf "$L/$c.ota_old"; done; BEFORE=$(now | tr '\n' ' '); full 700; apply; same "no room for the package" failed; mount -o remount,size=300m $L
# room for the package, but not for a big upload of the owner beside it
head -c 9000000 /dev/zero > $L/hotspot/audio/bg_music.mp3; mkdir /tmp/x2; tar -xzf /tmp/good2/rel/v9.0.2/lmepisowifi-9.0.2.tar.gz -C /tmp/x2; for c in $COMP; do rm -rf "$L/$c.ota_old"; done; BEFORE=$(now | tr '\n' ' ')
full $(($(du -sk /tmp/x2 | cut -f1) + 4000)); apply; same "no room for the owner's uploads" failed; ck "the upload is still there" "$(stat -c %s $L/hotspot/audio/bg_music.mp3)" 9000000; mount -o remount,size=300m $L; rm $L/hotspot/audio/bg_music.mp3

sect "a version that does not run"
rm -rf /tmp/x2; mkdir /tmp/x2; tar -xzf /tmp/good2/rel/v9.0.2/lmepisowifi-9.0.2.tar.gz -C /tmp/x2; rm /tmp/x2/www2/login.html; rm -rf $SRV; FROM=/tmp/x2 small_release 9.0.2
FILES=$(now | head -n 1); fast_sleep '2|4|5'; $O cron > /tmp/out 2>&1; quiet
ck "the admin page of the new version does not answer: back to the old one" "$(ver) $(ota_state)" "9.0.1 rolledback"; ck "the files are the old ones" "$(now | head -n 1)" "$FILES"; wait_for '[ "$(page_code login.html)" = 200 ]' 20; ck "the admin page answers again" "$(page_code login.html)" 200
wait_for '[ "$(hs_state)" = "$HS_ON" ]' 60; ck "the hotspot runs again" "$(hs_state)" "$HS_ON"; settings "after the failed version"; : > /tmp/urls; $O cron > /tmp/out 2>&1; quiet; ck "the next check does not try that version again by itself" "$(ver) $(grep -c lmepisowifi-9.0.2 /tmp/urls)" "9.0.1 0"

sect "a power cut while the files are exchanged"
rm -rf $SRV; cp -r /tmp/good2 $SRV; sed 's/^log() {/&  case "$*" in *"swapped www2") kill -9 $$ ;; esac;/' $L/ota.sh > /tmp/cut.sh; (sh /tmp/cut.sh apply; :) > /tmp/out 2>&1; quiet
ck "the new start file already has the owner's lines" "$(cat $L/www2/marker) $(blk WAN_REPURPOSE)|$(blk REBOOT_SCHED)|$(blk TAILSCALE)" "9.0.2 $WANLINE|echo reboot|echo ts"; ck "each part is there, the old or the new one" "$(for c in $COMP; do [ -e $L/$c ] || [ -e $L/$c.ota_old ] || echo $c; done)" ""

sect "good again"
rm -f /tmp/ota.lock; for c in $COMP; do [ -e "$L/$c" ] || mv "$L/$c.ota_old" "$L/$c"; done; mkdir -p $SRV/main/dist; echo '<html>' > $SRV/main/dist/lmepisowifi-9.0.2.tar.gz; echo "url_mirror=$CDN/dist/lmepisowifi-9.0.2.tar.gz" >> $M
mkdir -p /tmp/coin_sessions; echo 1 > /tmp/coin_sessions/0123456789abcdef; rm -f /tmp/ota_status; (sh $L/ota.sh apply > /tmp/out 2>&1 &); wait_for '[ "$(ota_state)" = waiting ]' 30; ck "a customer is inserting coins: the update waits" "$(ota_state) $(ver)" "waiting 9.0.1"; rm /tmp/coin_sessions/*
wait_for '[ "$(ver)" = 9.0.2 ]' 30; quiet; ck "the mirror sends something else: taken from GitHub, and installed when the coins are in" "$(ver) $(ota_state)" "9.0.2 success"; settings "at the end"

sect "the backup of the version before is in the way"
rm -rf $SRV; mkdir -p /tmp/x3; tar -xzf /tmp/good2/rel/v9.0.2/lmepisowifi-9.0.2.tar.gz -C /tmp/x3; FROM=/tmp/x3 small_release 9.0.3; full 700; apply; mount -o remount,size=300m $L
ck "it makes room and the update is installed" "$(ls -d $L/www2.ota_old 2>/dev/null) $(ver) $(ota_state)" "$L/www2.ota_old 9.0.3 success"
finish
