#!/bin/bash
# Stable, Dev and Long-term: a router gets what its channel has, keeps the owner's choice, and never goes to a lower version by itself.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/updates.sh"
fast_sleep '4|5'; ROUTER_VERSION=9.0.2 up_router "" off; O="sh $L/ota.sh"; E=$L/ota.env
chk() { OUT=$($O check); js 'd["channel"], d["latest"], d["update_available"], d["ahead"]'; }; cron() { $O cron > /tmp/out 2>&1; quiet; }; now() { echo "$(ver) $(cat $L/modules/hotspot.version)"; }
envs() { echo $(cat $E); }; modver() { sh $L/module_ctl.sh list | python3 -Ic 'import json,sys; d=json.load(sys.stdin)["modules"][0]; print(d["version"],d["available"])'; }

sect "the choice"
small_release 9.0.2; small_release 9.0.4 9.0.4 dev; small_release 9.0.1 9.0.1 lts; mkdir -p $SRV/main/channels/stable; printf '# Changelog\n- the list of Stable\n' > $SRV/main/channels/stable/CHANGELOG.md
rm -f $E; ck "a new router follows Stable" "$($O get_channel) / $(chk)" "stable / stable 9.0.2 False False"; ck "and shows the changes of Stable" "$($O changelog | tail -n 1)" "- the list of Stable"
printf 'OTA_AUTO="0"\nMOD_AUTO_UPDATE="1"' > $E; ck "settings from before there were channels: Stable" "$($O get_channel)" stable
cgi ota.cgi setchannel "channel=dev"; ck "Dev is chosen on the page" "$OUT $(chk)" '{"channel":"dev"} dev 9.0.4 True False'; ck "the other settings stay" "$(envs)" 'OTA_AUTO="0" MOD_AUTO_UPDATE="1" OTA_CHANNEL="dev"'
ck "the changes of Dev" "$($O changelog | tail -n 1)" "- list of dev"; ck "the Modules page offers the module of Dev" "$(modver)" "9.0.2 9.0.4"; cgi ota.cgi config; ck "the page knows the channel" "$(js 'd["channel"], d["auto"]')" "dev 0"
cgi ota.cgi setchannel "channel=lts"; ck "Long-term has a lower version: the router is ahead, no update" "$(chk)" "lts 9.0.1 False True"; ck "and its module is not offered" "$(modver)" "9.0.2 9.0.2"; ck "one line in the settings" "$(grep -c OTA_CHANNEL $E)" 1
for x in "channel=beta" "channel=" "" "channel=;id"; do cgi ota.cgi setchannel "$x"; hasnt "page: \"$x\" is refused" "$OUT" '"channel"'; done; ck "and changes nothing" "$($O get_channel)" lts
OUT=$(printf 'channel=dev' | HTTP_COOKIE="session=00" QUERY_STRING="action=setchannel" REQUEST_METHOD=POST CONTENT_LENGTH=11 sh $L/www2/cgi-bin/ota.cgi); ck "without a login nothing is changed" "$($O get_channel)" lts
for x in 'OTA_CHANNEL=""' 'OTA_CHANNEL="beta"' 'OTA_CHANNEL="../dev"' 'OTA_CHANNEL='; do echo "$x" > $E; ck "a damaged setting ($x) means Stable" "$($O get_channel) / $(chk)" "stable / stable 9.0.2 False False"; done
printf 'OTA_CHANNEL="dev"\n' > $E; mv $SRV/main/channels/dev /tmp/x; ck "a channel without files is an error, not the version of Stable" "$(OUT=$($O check); js '"error" in d')" True; cron; ck "and changes nothing" "$(now)" "9.0.2 9.0.2"; mv /tmp/x $SRV/main/channels/dev

sect "automatic updates"
printf 'OTA_AUTO="0"\nMOD_AUTO_UPDATE="0"\nOTA_CHANNEL="dev"\n' > $E; cron; ck "off: the owner is only told" "$(now) $(cat $D/.ota_notified)" "9.0.2 9.0.2 9.0.4"
cgi ota.cgi setauto "auto=1"; printf 'MOD_AUTO_UPDATE="1"\n' >> $E; cron; ck "on: installed with its module, and the channel is kept" "$(now) $($O get_channel)" "9.0.4 9.0.4 dev"
cgi ota.cgi setchannel "channel=stable"; cron; ck "back to Stable, which is lower: the router keeps its version" "$(now) / $(chk)" "9.0.4 9.0.4 / stable 9.0.2 False True"
$O apply > /tmp/out 2>&1; quiet; ck "also when somebody presses a button that is still there" "$(now)" "9.0.4 9.0.4"
small_release 9.0.5 9.0.4; cron; ck "until Stable is higher; the Hotspot module did not change and stays" "$(now)" "9.0.5 9.0.4"
small_release 9.0.10 9.0.10 lts; echo follows=stable >> $SRV/main/channels/lts/manifest.txt; cgi ota.cgi setchannel "channel=lts"; cron; ck "9.0.10 is higher than 9.0.5" "$(now) $($O get_channel)" "9.0.10 9.0.10 lts"

sect "roll back"
cgi ota.cgi rollback "action=rollback"; wait_for '[ "$(ver)" = 9.0.5 ]' 30; quiet; ck "the page's button: the version before" "$(ver) $(ota_state)" "9.0.5 success"; cron; ck "the automatic update leaves the version alone that was rolled back" "$(ver)" 9.0.5
small_release 9.0.11 9.0.10 lts; cron; ck "but installs the one after it" "$(ver)" 9.0.11; $O rollback > /tmp/out 2>&1; quiet; $O apply > /tmp/out 2>&1; quiet; ck "by hand the owner can install it again" "$(ver) $([ -e $L/.ota_skip ] && echo skipped)" "9.0.11 "
settings "after five updates and two rollbacks"; ck "the hotspot is still switched off" "$(hs_state) $(gget HOTSPOT_ENABLED)" "$HS_OFF 0"

sect "firmware of the coin slot"
gset NODEMCU_IP 127.0.0.1; gset NODEMCU_PORT 9098; gset COIN_PSK p; mkdir -p /tmp/nm; F=$L/hotspot/firmware/coin_nodemcu.bin; mkdir -p ${F%/*}; echo fw > $F; md=$(md5sum < $F | cut -d' ' -f1)
# a NodeMCU: it says its version and writes down what it is asked
cat > /tmp/nm/nm.py <<'P'
import http.server,json
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(s):
        open('/tmp/nm/asked','a').write(s.path+'\n'); fw=open('/tmp/nm/fw').read().strip()
        if s.path.startswith('/update'): open('/tmp/nm/fw','w').write('1.4.2'); r={'ok':True}
        else: r={'nonce':'n1'} if s.path=='/nonce' else {'fw':fw}
        s.send_response(200); s.end_headers(); s.wfile.write(json.dumps(r,separators=(',',':')).encode())
    def log_message(s,*a): pass
http.server.HTTPServer(('127.0.0.1',9098),H).serve_forever()
P
echo 1.4.2 > /tmp/nm/fw; python3 -I /tmp/nm/nm.py > /dev/null 2>&1 & disown; wait_for 'curl -s -o /dev/null http://127.0.0.1:9098/version' 10; fast_sleep '4|5|10'
nm() { : > /tmp/nm/asked; echo $2 > /tmp/nm/fw; sed -i "s/^nodemcu_version=.*/nodemcu_version=1.4.2/;s/^nodemcu_md5=.*/nodemcu_md5=$3/" $SRV/main/channels/lts/manifest.txt; $O nodemcu > /dev/null 2>&1; ck "NodeMCU: $1" "$(grep -c '^/update' /tmp/nm/asked)" $4; }
nm "an older one gets the firmware of the release" 1.3.5 $md 1; ck "NodeMCU: signed with its key" "$(grep '^/update' /tmp/nm/asked)" "/update?md5=$md&token=$(printf 'p:n1:%s:update' $md | md5sum | cut -d' ' -f1)"
nm "the same version is left alone" 1.4.2 $md 0; nm "a newer one is left alone" 1.10.0 $md 0; nm "the file on the router is not the one of the release: nothing is sent" 1.3.5 0123 0
finish
