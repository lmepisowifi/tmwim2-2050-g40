#!/bin/bash
# The most important test: a router with the release before, and the one that Stable has, installs this version with ITS OWN ota.sh and keeps everything.
# The packages come from the real steps of release.yml and promote.yml. Hotspot on, switched off, not installed; automatic updates on and off.
# timeout: 300
. "$(dirname "$0")/../lib/env.sh" || exit 1
[ -n "$1" ] || { mount -t tmpfs t /mnt; S=/mnt/gh; SRV=/mnt/srv; }
. "$LIB/updates.sh"

if [ -n "$1" ]; then # one router: REF on|off|gone AUTO NEW-VERSION then(next|rollback)
    FROM_=$1 HS=$2 AUTO=$3 NEW=$4 THEN=$5; was=${FROM_#v}; N="$was, hotspot $HS"; cp -rs /mnt/srv/. "$SRV"
    [ $HS != gone ] || stub dirname 'exit 127' # one router without our extra commands: the old ota.sh loses files of www2 there, and the new one has to bring them back
    REG=$(git -C "$REPO" show "$FROM_:modules.txt" | awk '/^id=/{c=substr($0,4)} c=="hotspot"&&/^version=/{print substr($0,9);exit}'); HOTSPOT_VERSION=$REG up_router $FROM_ $HS; [ -s $L/ota.sh ] || { ck "the files of $FROM_ are in the repository's history" no yes; finish; }
    if [ $HS = on ]; then want=$HS_ON; wait_for '[ "$(hs_state)" = "$want" ]' 60 && ! busy || ck "$N: the hotspot runs before the update" "$(hs_state)" "$want"; quiet; else want=$HS_OFF; fi
    state() { [ $HS != on ] || wait_for '[ "$(hs_state)" = "$want" ]' 60; ck "$1: the hotspot is in the state it was in" "$(hs_state)" "$want"; ck "$1: HOTSPOT_ENABLED" "$(gget HOTSPOT_ENABLED)" "$([ $HS = on ] && echo 1 || echo 0)"
        [ $HS != gone ] || ck "$1: nothing of the Hotspot module comes back" "$(cat $L/modules/hotspot.state; cd $L && ls -d hotspot lmehspt.sh sch iptables www2/hotspot*.html www2/cgi-bin/hotspot.cgi 2>/dev/null)" uninstalled; }
    printf 'OTA_AUTO="%s"\n' "$AUTO" > $L/ota.env
    if [ "$AUTO" = 1 ]; then sh $L/ota.sh cron > /tmp/out 2>&1
    else
        # the owner is told, and presses the button. (Not with a switched-off hotspot under the M2's 1.6.4: its module update starts it, and no new version can change that)
        { [ $HS = off ] && ! grep -q 'it stays off' $L/module_ctl.sh; } || { sh $L/ota.sh cron > /tmp/out 2>&1; quiet; ck "$N: automatic updates are off, so the check installs nothing" "$(ver) $(cat $D/.ota_notified)" "$was $NEW"; }
        cgi ota.cgi apply "action=apply"; ck "$N: the button Update" "$OUT" OK; wait_for '[ "$(ota_state)" = success ] || [ "$(ota_state)" = rolledback ] || [ "$(ota_state)" = failed ]' 90
    fi
    quiet; N="$was to $NEW, hotspot $HS"; ck "$N: the new version is installed" "$(ver) $(ota_state)" "$NEW success"; [ "$(ver)" = "$NEW" ] || sed 's/^/       /' /tmp/ota.log
    wait_for '[ "$(page_code login.html)" = 200 ]' 20; ck "$N: the admin page answers" "$(page_code login.html) $(cgi ota.cgi status; js 'd["version"]')" "200 $NEW"; state "$N"; settings "$N" $HS
    [ $HS = gone ] || ck "$N: version of the Hotspot module" "$(cat $L/modules/hotspot.version)" "$(awk '/^id=/{c=substr($0,4)} c=="hotspot"&&/^version=/{print substr($0,9);exit}' "$SRV/main/modules.txt")"
    [ $HS != on ] || ck "$N: the owner's own portal page is shown" "$(curl -s -m 5 http://10.0.0.1:8081/custom/index.html)" '<html>mine'
    mkdir /tmp/new; tar -xzf "$SRV/rel/v$NEW/lmepisowifi-$NEW.tar.gz" -C /tmp/new; skip='^./www2/data/|^./hotspot/(audio|img)/|^./www2/sh/startup.sh$'; [ $HS != gone ] || skip="$skip|^./(hotspot|sch|iptables)/|^./lmehspt.sh|^./www2/hotspot|^./www2/cgi-bin/hotspot.cgi"
    # (a running hotspot writes its address into some of its files)
    [ $HS = on ] || ck "$N: files of the new version that did not arrive (the old ota.sh copies the names in its COMPONENTS)" "$(cd /tmp/new && find . -type f | grep -vE "$skip" | while read -r f; do cmp -s "$f" "$L/$f" || echo "$f"; done | head -n 5)" ""
    ck "$N: programs that cannot be started" "$(cd $L && find ota.sh module_ctl.sh startup.sh www2/cgi-bin www2/sh/*.sh $([ $HS = gone ] || echo lmehspt.sh hotspot/cgi-bin/*.sh) -type f ! -perm -u+x)" ""
    ck "$N: nothing half-done is left in the flash" "$(cd $L && ls -A | grep -E 'stage|_rb$|installing|^ota\.env\.')" ""
    sect "$N: the next check"; : > /tmp/urls; cgi ota.cgi check; ck "$N: up to date" "$(js 'd["latest"], d["update_available"], d["ahead"], d["channel"]')" "$NEW False False stable"
    sh $L/ota.sh set_auto 1 > /dev/null; sh $L/ota.sh cron > /tmp/out 2>&1; quiet; ck "$N: the check downloads and changes nothing" "$(ver) $(grep -c 'tar.gz' /tmp/urls)" "$NEW 0"
    if [ $THEN = next ]; then # the new ota.sh has to be able to update too: a router that can not would stay on this version for ever
        FROM=/tmp/new; n=${NEW%.*}.$((${NEW##*.} + 1)); rm -rf "$SRV/main"; small_release "$n"; sh $L/ota.sh cron > /tmp/out 2>&1; quiet
        N="$NEW to the version after it, hotspot $HS"; ck "$N: the new ota.sh installs it" "$(ver) $(ota_state) $(cat $L/www2/marker)" "$n success $n"; state "$N"; settings "$N" $HS
    else
        cgi ota.cgi rollback "action=rollback"; wait_for '[ "$(ver)" = "$was" ] && [ "$(ota_state)" = success ]' 60; quiet; N="back from $NEW to $was, hotspot $HS"
        ck "$N: the version" "$(ver) $(ota_state)" "$was success"; wait_for '[ "$(page_code login.html)" = 200 ]' 20; ck "$N: the admin page answers" "$(page_code login.html)" 200; state "$N"; settings "$N" $HS
        ck "$N: the files of $was" "$(git -C "$REPO" show "$FROM_:ota.sh" | cmp - $L/ota.sh && echo same)" same
    fi
    finish
fi

[ -n "$OLD" ] || { ck "the release before is there as a git tag (actions/checkout needs fetch-depth: 0)" "no tag" "v..."; finish; }
sect "the release"; gh_copy || { cat "$S/log"; ck "a copy of the repository" no yes; finish; }
echo '# a change in the Hotspot module, so that its own package is made and installed too' >> "$S/w/lmehspt.sh"; gh_push "hotspot"
ck "release.yml makes $NEXT" "$(gh_release "$NEXT")" 0; [ "$(main_ver channels/dev/manifest.txt)" = "$NEXT" ] || tail -n 20 "$S/log"
ck "promote.yml gives it to Stable" "$(gh_promote stable)" 0; ck "every router hears of $NEXT" "$(main_ver manifest.txt)" "$NEXT"; [ $bad = 0 ] || { tail -n 20 "$S/log"; finish; }
gh_serve; rm -rf "$S/ci" "$S/w"
# Stable can be some releases behind: the routers of the customers jump from there
stable=$(sed -n 's/^version=//p' "$REPO/manifest.txt"); git -C "$REPO" rev-parse -q --verify "v$stable^{commit}" > /dev/null && [ "v$stable" != "$OLD" ] || stable=
one() { IN_TEST= S= SRV= PATH=${PATH#/tmp/b:} bash "$0" "$@" > "/mnt/out.$1.$2" 2>&1 < /dev/null; grep -q '^RESULT' "/mnt/out.$1.$2" || printf '  FAIL this part of the test stopped half-way\nRESULT 0 ok, 1 failed\n' >> "/mnt/out.$1.$2"; }
# They wait most of the time, so all of them run at once
one "$OLD" on 1 "$NEXT" next & one "$OLD" off 0 "$NEXT" rollback & one "$OLD" gone 0 "$NEXT" next &
if [ -n "$stable" ]; then one "v$stable" on 0 "$NEXT" rollback & one "v$stable" off 1 "$NEXT" next & fi; wait
for f in /mnt/out.*; do sect "${f#/mnt/out.}"; grep -v '^RESULT' "$f"; set -- $(sed -n 's/^RESULT \([0-9]*\) ok, \([0-9]*\) failed/\1 \2/p' "$f"); pass=$((pass + ${1:-0})); bad=$((bad + ${2:-1})); done
finish
