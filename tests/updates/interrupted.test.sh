#!/bin/bash
# The power goes off in the middle of an update or a rollback. A folder is exchanged with two renames; what lies in the flash between them is laid
# out here, then the router "starts" and the next check comes. Nothing may be missing, the job is finished, and the owner's settings are his.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/updates.sh"
fast_sleep '4|5'; O="sh $L/ota.sh"; sed -n '/--- STEP 1.1: Power cut/,/--- STEP 1.4/p' "$REPO/startup.sh" > /tmp/boot; ck "startup.sh has the part that repairs" "$(grep -c 'ota_rb .ota_old' /tmp/boot)" 1
boot() { pkill -f "httpd -h $L/www2"; sleep .3; sh /tmp/boot; (cd / && exec setsid busybox httpd -h $L/www2 -p 8080 -c $L/www2/httpd.conf) > /dev/null 2>&1; }; all() { for c in $COMP; do [ -e $L/$c ] || echo "no $c"; done; ls -d $L/*.ota_rb $L/.ota_stage $L/.ota_job 2>/dev/null; }
new() { pkill -f "httpd -h $L/www2"; ip link del br0 2>/dev/null; ip link del wlan1-vap0 2>/dev/null; up_router "" off; COMP=$(sed -n 's/^COMPONENTS="\(.*\)"/\1/p' $L/ota.sh); echo 'OTA_AUTO="0"' > $L/ota.env; rm -rf "$SRV/main" "$SRV/rel"; cp -r $L /tmp/tree 2>/dev/null; small_release 9.0.1; }
# half PART ...: 9.0.1 was being installed: these parts are exchanged already, the last one has only its old name
half() { mkdir -p /tmp/p; tar -xzf $SRV/rel/v9.0.1/lmepisowifi-9.0.1.tar.gz -C /tmp/p; echo "update 9.0.1" > $L/.ota_job; local last; for last; do :; done; for c; do if [ -d $L/$c ]; then mv $L/$c $L/$c.ota_old; else cp -a $L/$c $L/$c.ota_old; fi; [ $c = $last ] || { rm -rf $L/$c; mv /tmp/p/$c $L/$c; }; done; mkdir -p $L/.ota_stage; echo x > $L/.ota_stage/x; }

for parts in "hotspot" "hotspot www2" "hotspot www2 lmehspt.sh ota.sh" "hotspot www2 lmehspt.sh ota.sh defaults.env defaults.ota.env startup.sh module_ctl.sh sch"; do
    sect "update, cut at ${parts##* }"; new; [ "$parts" = hotspot ] || { half $parts; [ "${parts##* }" != www2 ] || rm -rf $L/www2; }; [ "$parts" != hotspot ] || half hotspot
    boot; ck "after the start: all parts are there, the unpacked rest is gone" "$(for c in $COMP; do [ -e $L/$c ] || echo "no $c"; done; ls -d $L/.ota_stage 2>/dev/null) $(wait_for '[ "$(page_code login.html)" = 200 ]' 10; page_code login.html)" " 200"
    $O cron > /tmp/out 2>&1; quiet; ck "the next check finishes it, also with automatic updates off" "$(ver) $(ota_state) $(cat $L/www2/marker)$(all)" "9.0.1 success 9.0.1"; settings "cut at ${parts##* }" off
    $O rollback > /tmp/out 2>&1; quiet; ck "the way back leads to the old version in all parts" "$(ver) $(ota_state) $(cat $L/www2/marker $L/hotspot/marker 2>/dev/null)$(all)" "9.0.0 success "; settings "rolled back" off
done

sect "a rollback, cut at www2"
new; $O apply > /tmp/out 2>&1; quiet; ck "updated" "$(ver)" 9.0.1; echo '1|5|0|9' > $L/www2/data/nodemcu_ifaces.txt; echo rollback > $L/.ota_job; mv $L/hotspot $L/hotspot.ota_rb; mv $L/hotspot.ota_old $L/hotspot; mv $L/www2 $L/www2.ota_rb
boot; ck "after the start the page is there" "$([ -d $L/www2 ] && echo yes) $(wait_for '[ "$(page_code login.html)" = 200 ]' 10; page_code login.html)" "yes 200"; $O cron > /tmp/out 2>&1; quiet
ck "the next check finishes the rollback" "$(ver) $(ota_state) $(cat $L/www2/marker $L/hotspot/marker 2>/dev/null)$(all)" "9.0.0 success "; ck "with the settings of today" "$(cat $L/www2/data/nodemcu_ifaces.txt)" '1|5|0|9'

sect "a flash with room for two versions, not for three"
new; $O apply > /tmp/out 2>&1; quiet; s=$(du -sk $L | cut -f1); small_release 9.0.2; mount -o remount,size=$((s + 900))k $L; $O apply > /tmp/out 2>&1; quiet; mount -o remount,size=300m $L; ck "the second update fits too" "$(ver) $(ota_state)$(all)" "9.0.2 success"; settings "full flash" off; ck "the package does not stay in memory" "$(ls /tmp/*/bundle.tar.gz 2>/dev/null)" ""

sect "what the owner deletes after an update stays deleted"
new; gset HOTSPOT_ENABLED 1; $O apply > /tmp/out 2>&1; quiet; $O cron > /tmp/out 2>&1; quiet; rm -f $L/hotspot/img/promo1.png $L/hotspot/audio/coin_sound.ogg; $O cron > /tmp/out 2>&1; quiet; ck "picture and sound" "$(ls $L/hotspot/img/promo1.png $L/hotspot/audio/coin_sound.ogg 2>/dev/null)" ""

sect "the Terminal closes"
new; bash -c 'trap - HUP; sh /lmepisowifi/ota.sh apply > /tmp/out 2>&1 & p=$!; while [ ! -s /tmp/ota.lock ]; do sleep .02; done; sleep .1; for i in $(seq 40); do kill -HUP $p 2>/dev/null || break; sleep .1; done; wait $p'; quiet; ck "the update goes on to the end" "$(ver) $(ota_state) $(ls /tmp/ota.lock 2>/dev/null)" "9.0.1 success "
finish
