#!/bin/bash
# What an update, a module and Roll Back do to the programs that run at that moment, and to time that is used up.
# timeout: 300
. "$(dirname "$0")/../lib/env.sh" || exit 1; . "$LIB/updates.sh"
fast_sleep '4|5'; N=$L/www2/sh/notify.sh
# (a shell that runs $(...) is there twice for a moment, under the same name: only those count whose parent is not one of them)
count() { local p l=" $(pgrep -f "$1" | tr '\n' ' ')" n=0; for p in $l; do case "$l" in *" $(ps -o ppid= -p $p 2>/dev/null | tr -d ' ') "*) ;; *) [ ! -d /proc/$p ] || n=$((n + 1)) ;; esac; done; echo $n; }; oldest() { pgrep -of "$1"; }; lib_() { sh -c 'LMEHSPT_LIB_ONLY=1; . /lmepisowifi/lmehspt.sh; [ -f /tmp/coin_config.env ] && . /tmp/coin_config.env; '"$1" > /dev/null 2>&1; }
new_files() { rm -rf /tmp/new; mkdir /tmp/new; (cd "$REPO" && tar -cf - --exclude=./.git --exclude=./tests --exclude=./dist .) | tar -xf - -C /tmp/new; }

sect "the Telegram bot: two refreshes at the same moment"
router; mv /tmp/b/wget /tmp/wget.up; stub wget 'sleep 3; exit 1'; printf 'BOT_AUTOSTART="1"\nBOT_TOKEN="1:x"\nALLOWED_USER_IDS="1"\n' > $D/telegram_bot.env; printf 'TG_BOT_TOKEN="1:x"\nTG_CHAT_ID="1"\nNOTIFY_ENABLED="1"\n' > $D/notify.env
sh $N --bot-autostart > /dev/null 2>&1; wait_for '[ "$(count "notify.sh --bot$")" = 1 ]' 10; for i in 1 2 3 4; do echo "# $i" >> $N; sh $N --bot-refresh & a=$!; sh $N --bot-refresh & wait $a $!; sleep .4; n="$n$(count 'notify.sh --bot$')"; done
ck "one bot afterwards, the one that the switch knows" "$n $(oldest 'notify.sh --bot$')" "1111 $(cat /tmp/telegram_bot.pid)"; ck "no lock is left" "$(ls -d /tmp/telegram_bot.refresh 2>/dev/null)" ""
mkdir /tmp/telegram_bot.refresh; echo "# old lock" >> $N; p=$(cat /tmp/telegram_bot.pid); sh $N --bot-refresh; ck "a lock that was left does not stop it for ever" "$([ "$(cat /tmp/telegram_bot.pid)" != "$p" ] && count 'notify.sh --bot$')" 1; kill -9 $(pgrep -f 'notify.sh --bot$'); mv /tmp/wget.up /tmp/b/wget

sect "a module arrives while the hotspot is still starting"
new_files; FROM=/tmp/new; HOTSPOT_VERSION=1.0.0 up_router "" off; small_release 9.0.0; gset HOTSPOT_ENABLED 1
mv /tmp/b/wget /tmp/b/wget.r; printf '#!/bin/bash\ncase "$*" in *lmepisowifi-hotspot-*) while [ ! -e /tmp/coin_enabled ]; do sleep .05; done ;; esac; exec /tmp/b/wget.r "$@"\n' > /tmp/b/wget; chmod 755 /tmp/b/wget
hs_start; sleep .5; ck "the module" "$(sh $L/module_ctl.sh install hotspot)" '{"ok":true,"version":"9.0.0"}'; quiet; wait_for '[ "$(hs_state)" = "$HS_ON" ] && [ -e /tmp/coin_enabled ]' 40; sleep 3
ck "the hotspot runs, with the coin slot, once" "$(hs_state) $([ -e /tmp/coin_enabled ] && echo coin) $(ls -d /tmp/lmehspt.starting 2>/dev/null)" "$HS_ON coin "; ck "no part of one file read as another" "$(grep -c 'not found\|yntax error' /tmp/hs.log)" 0
mv /tmp/b/wget.r /tmp/b/wget

[ -n "$OLD" ] || finish
sect "$OLD, updated, and back"
pkill -f "httpd -h $L/www2"; pkill -9 -f lmehspt.sh; new_files; echo "# newer" >> /tmp/new/www2/sh/repurposeaswan.sh; rm -rf "$SRV/main" "$SRV/rel" /tmp/active_sessions.txt; HOTSPOT_VERSION=1.0.0 up_router $OLD on; wait_for '[ "$(hs_state)" = "$HS_ON" ]' 60; quiet; was=$(ver); small_release 9.0.0
# a port used as WAN: the program of the version before runs
ip link add eth0.3.0 type veth peer name p-e03; ip link set eth0.3.0 up; rm -f /tmp/.profile; stub udhcpc 'exec sleep 600'
sh $L/www2/sh/repurposeaswan.sh eth0.3.0 0 < /dev/null > /dev/null 2>&1 & wait_for '[ -s /tmp/repurpose_eth0.3.0.pid ]' 20; p=$(cat /tmp/repurpose_eth0.3.0.pid)
sh $L/ota.sh apply > /dev/null 2>&1; quiet; ck "updated" "$(ver) $(ota_state)" "9.0.0 success"; wait_for '[ "$(cat /tmp/repurpose_eth0.3.0.pid)" != '$p' ]' 30; q=$(cat /tmp/repurpose_eth0.3.0.pid)
ck "the port as WAN: the program was started again, once, with the new code" "$([ "$p" != "$q" ] && kill -0 $q && echo new) $(kill -0 $p 2>/dev/null && echo old) $(cat /tmp/repurpose_eth0.3.0.sum)" "new  $(sha $L/www2/sh/repurposeaswan.sh)"
ck "same choice for the default route" "$(cat /tmp/repurpose_defroute_eth0.3.0)" 0; sh $L/ota.sh cron > /dev/null 2>&1; quiet; ck "the next check leaves it alone" "$(cat /tmp/repurpose_eth0.3.0.pid)" "$q"
ck "the command tmwi is there without a restart, once" "$(grep -c 'tmwi()' /tmp/.profile) $(sh -c '. /tmp/.profile; tmwi nonsense' 2>&1 | grep -c 'unknown command')" "1 1"
# everybody uses up time and data
wait_for '[ "$(hs_state)" = "$HS_ON" ]' 60; : > /tmp/active_sessions.txt; printf 'aa:bb:cc:00:00:01 paused 3000 3600 50m\naa:bb:cc:00:00:02 paused 90000 90000 25h\n' > $D/users.txt; echo 'aa:bb:cc:00:00:03 5000000 9000000 data' > $D/data_balances.txt; lib_ '_lock; backup_users_file; backup_data_file; _unlock'
ck "the copies have them" "$(cat $D/users.txt_backup_[ab] | grep -c 25h) $(cat $D/data_balances.txt_backup_[ab] | grep -c 5000000)" "1 1"
for m in 01 02; do lib_ "_lock; _users_file_replace_excl aa:bb:cc:00:00:$m; _unlock"; done; lib_ '_lock; _data_file_stage_excl aa:bb:cc:00:00:03 && _data_file_commit; _unlock'; ck "used up" "$(cat $D/users.txt $D/data_balances.txt | wc -l)" 0
sh $L/ota.sh rollback > /dev/null 2>&1; quiet; wait_for '[ "$(hs_state)" = "$HS_ON" ]' 60; sleep 6; ck "back" "$(ver) $(ota_state)" "$was success"; ck "nobody gets used-up time or data back" "$(cat $D/users.txt $D/data_balances.txt)" ""
finish
