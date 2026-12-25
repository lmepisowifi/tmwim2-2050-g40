#!/bin/bash
# More power cuts: a Roll Back to a version whose ota.sh knows nothing of the job, a Roll Back or another channel after an update that was cut, a module
# that was being removed. As in interrupted.test.sh, the files that the cut leaves are laid out here.
# timeout: 300
. "$(dirname "$0")/../lib/env.sh" || exit 1; . "$LIB/updates.sh"
fast_sleep '4|5|10'; O="sh $L/ota.sh"; M="sh $L/module_ctl.sh"; sed -n '/--- STEP 1.1: Power cut/,/--- STEP 1.4/p' "$REPO/startup.sh" > /tmp/boot
boot() { rm -f /tmp/ota.lock /tmp/ota_status; [ -z "$1" ] || sh /tmp/boot; $M reconcile > /dev/null 2>&1; }
new() { pkill -f "httpd -h $L/www2"; ip link del br0 2>/dev/null; ip link del wlan1-vap0 2>/dev/null; rm -rf "${SRV:?}/main" "${SRV:?}/rel" /tmp/p; up_router "$1" off; COMP=$(sed -n 's/^COMPONENTS="\(.*\)"/\1/p' "$REPO/ota.sh"); }
unpack() { rm -rf /tmp/p; mkdir /tmp/p; tar -xzf "$SRV/rel/v$1/lmepisowifi-$1.tar.gz" -C /tmp/p; }; left() { ls -d $L/.ota_job $L/.ota_stage $L/*.ota_rb $L/*.ota_old 2>/dev/null | tr '\n' ' '; }
files() { rm -rf /tmp/new; mkdir /tmp/new; (cd "$REPO" && tar -cf - --exclude=./.git --exclude=./tests --exclude=./dist .) | tar -xf - -C /tmp/new; }

files; stable=$(sed -n 's/^version=//p' "$REPO/manifest.txt"); git -C "$REPO" rev-parse -q --verify "v$stable^{commit}" > /dev/null && [ "v$stable" != "$OLD" ] || stable=
for T in $OLD ${stable:+v$stable}; do for cut in www2 iptables startup.sh; do
    sect "Roll Back to $T, cut after $cut"; FROM=/tmp/new; HOTSPOT_VERSION=1.0.0 new $T; small_release 9.0.0; $O apply > /tmp/out 2>&1; quiet; ck "updated" "$(ver)" 9.0.0
    echo '1|5|0|9' > $L/www2/data/nodemcu_ifaces.txt; echo today > $L/www2/uploads/pic.bin; blk_clear REBOOT_SCHED; blk_set REBOOT_SCHED 'echo reboot-today'
    if [ $cut = startup.sh ]; then # everything is done but these two: the real one, with the last lines undone
        cp $L/ota.sh /tmp/ota.new; cp -a $L/ota.sh.ota_old /tmp/ota.old; $O rollback > /tmp/out 2>&1; quiet; cp /tmp/ota.new $L/ota.sh; cp /tmp/ota.old $L/ota.sh.ota_old; echo rollback > $L/.ota_job; boot
    else
        echo rollback > $L/.ota_job; for c in $COMP; do case $c in ota.sh|startup.sh) continue ;; esac; [ -e $L/$c.ota_old ] || continue; if [ -d $L/$c ]; then mv $L/$c $L/$c.ota_rb; else cp -a $L/$c $L/$c.ota_rb; fi; mv $L/$c.ota_old $L/$c; [ $c = $cut ] && break; done; boot new
    fi
    $O cron > /tmp/out 2>&1; quiet; ck "the next check finishes it: one version, nothing is left" "$(ver) $(left)$(git -C "$REPO" show "$T:ota.sh" | cmp - $L/ota.sh && echo same)" "${T#v} same"
    ck "with the settings of today" "$(cat $L/www2/data/nodemcu_ifaces.txt $L/www2/uploads/pic.bin | tr '\n' ' ')$(blk REBOOT_SCHED)" "1|5|0|9 today echo reboot-today"; ck "9.0.0 is not installed again by itself" "$(cat $L/.ota_skip)" 9.0.0
done; done; unset FROM

sect "Roll Back after an update that was cut"
new; echo 'OTA_AUTO="1"' > $L/ota.env; small_release 9.0.1; $O apply > /tmp/out 2>&1; quiet; small_release 9.0.2; echo 9.0.1 > $L/www2/marker; unpack 9.0.2; for c in $COMP; do rm -rf "${L:?}/${c:?}.ota_old"; done; echo "update 9.0.2" > $L/.ota_job
for c in hotspot www2; do mv $L/$c $L/$c.ota_old; mv /tmp/p/$c $L/$c; done; boot new; $O rollback > /tmp/out 2>&1; quiet; ck "the version that the files have" "$(ver) $(cat $L/www2/marker) $(ota_state)" "9.0.1 9.0.1 success"
ck "the one that was cut is not installed again" "$(cat $L/.ota_skip)" 9.0.2; $O cron > /tmp/out 2>&1; quiet; ck " also not by the next check" "$(ver)" 9.0.1

sect "another channel after an update that was cut"
new; echo 'OTA_AUTO="1"' > $L/ota.env; small_release 9.0.0; small_release 9.0.2 9.0.2 dev; unpack 9.0.2; echo "update 9.0.2" > $L/.ota_job; for c in hotspot www2; do mv $L/$c $L/$c.ota_old; mv /tmp/p/$c $L/$c; done; boot new
ck "two versions" "$(ver) $(cat $L/www2/marker)" "9.0.0 9.0.2"; $O cron > /tmp/out 2>&1; quiet; ck "the parts of the other version go back" "$(ver) $(cat $L/www2/marker 2>/dev/null)$(left)" "9.0.0 "; settings "after that" off

sect "a module that was being removed"
for next in uninstall update; do
    new; small_release 9.0.0 9.0.5; A=$D/hotspot.assets; mkdir -p $A/img $A/audio; : > $A/.moving; mv $L/hotspot/img/promo[1-5].* $L/hotspot/img/portal_logo.* $L/hotspot/img/favicon.ico $A/img/ 2>/dev/null; mv $L/hotspot/audio/* $A/audio/; boot new
    ck "after the start the pictures and sounds are back" "$(cat $L/hotspot/img/promo1.png $L/hotspot/audio/coin_sound.ogg | tr '\n' ' ')$(ls -d $A 2>/dev/null)" "png ogg "
    [ $next = update ] || $M uninstall hotspot > /dev/null; ck "$next" "$($M install hotspot)" '{"ok":true,"version":"9.0.5"}'; quiet; $M reconcile; ck "$next: they are still there" "$(cat $L/hotspot/img/promo1.png $L/hotspot/audio/coin_sound.ogg | tr '\n' ' ')" "png ogg "
done

sect "a router without our extra commands, with Tailscale"
stub dirname 'exit 127'; FROM=/tmp/new; HOTSPOT_VERSION=9.0.0 new $OLD; mkdir -p $L/tailscale; echo x > $L/tailscale/tailscaled-small; echo OLD > $L/www2/tailscale.html; echo OLD > $L/www2/cgi-bin/tailscale.cgi; echo installed > $L/modules/tailscale.state; echo 1.0.0 > $L/modules/tailscale.version; small_release 9.0.0
mkdir -p /tmp/a/tailscale /tmp/a/www2/cgi-bin $SRV/rel/v2; echo y > /tmp/a/tailscale/tailscaled-small; echo NEW > /tmp/a/www2/tailscale.html; echo NEW > /tmp/a/www2/cgi-bin/tailscale.cgi; tar -czf $SRV/rel/v2/ts.tar.gz -C /tmp/a tailscale www2
sed -i '/^id=tailscale/,$d' $SRV/main/modules.txt; printf 'id=tailscale\nname=T\nversion=2.0.0\nurl=%s\nsha256=%s\nsize=5\n' "$GHREL/v2/ts.tar.gz" "$(sha $SRV/rel/v2/ts.tar.gz)" >> $SRV/main/modules.txt
$O apply > /tmp/out 2>&1; quiet; ck "its new page belongs to its new version" "$(cat $L/modules/tailscale.version $L/www2/tailscale.html $L/www2/cgi-bin/tailscale.cgi | tr '\n' ' ')" "2.0.0 NEW NEW "
finish
