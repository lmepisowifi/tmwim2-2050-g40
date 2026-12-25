# What has to be there again after a restart (LAN port speed, timezone, restart schedule, a LAN port as WAN) is written into the start file
# www2/sh/startup.sh, also on a router without the command "sync". And the scheduled restart: at the right minute and day, and never in a loop.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/admin.sh"
router; own_dirs; S=$L/www2/sh/startup.sh; REPEAT='while :; do sleep 1; done'; mib_set SW_PORT_TBL.0.Enable 1
block() { sed -n "/BEGIN_$1 ---/,/END_$1 ---/p" $S | grep -v '^#'; }
post() { login; printf %s "$1" | HTTP_COOKIE="session=$SID" REQUEST_METHOD=POST CONTENT_LENGTH=${#1} QUERY_STRING= sh $L/www2/cgi-bin/lme.cgi > /tmp/answer 2>/dev/null; OUT=$(tail -n 1 /tmp/answer); }
stub diag 'case "$*" in *"get phy-force"*) for i in 0 1 2 3; do echo "port:$i  Disable"; done ;; *"get auto-nego port "*) echo "$5 En En En En En" ;; esac; exit 0'
whole() { ck "$1: the start file is whole and can be run" "$(sh -n $S 2>&1) $(stat -c %a $S) $(ls $S.* 2>/dev/null) $(grep -c 'BEGIN_\|END_' $S)" " 755  $MARKS"; }; MARKS=$(grep -c 'BEGIN_\|END_' $S)

for sync in with without; do
    sect "a router $sync the command sync"; cp $REPO/www2/sh/startup.sh $S; chmod 755 $S
    if [ $sync = without ]; then rm /tmp/b/busybox; stub sync 'echo "sync: not found" >&2; exit 127'; stub busybox '[ "$1" != sync ] || { echo "sync: applet not found" >&2; exit 127; }
exec -a busybox /run/bb/new "$@"'; ck "(there is no sync here)" "$(sh -c 'sync; busybox sync' 2>&1 | grep -c 'not found')" 2; fi
    cgi lme.cgi reboot_sched_set 'mode=time&tod_time=08%3A09&days=1,3'; ck "restart schedule saved" "$OUT" OK; has "the restart schedule starts with the router" "$(block REBOOT_SCHED)" reboot_sched.sh; ck "08:09 is stored as 8:09" "$(grep -c '^tod_time=8:09$\|^days=1,3$' $L/reboot_sched.conf)" 2
    cgi lme.cgi reboot_sched_get; ck "the page shows it again" "$(js 'd["mode"],d["tod_time"].lstrip("0")')" "time 8:09"; whole "restart schedule"
    post 'port=1&power=enable&speed=100h+100f'; cgi lme.cgi lan_confirm; has "the speed of LAN port 1 is set at every start" "$(block LAN_SPEEDS)" "port 0 ability 100h 100f"; whole "LAN port speed"
    if [ -f $L/www2/timezone.html ]; then cgi lme.cgi timezone_settings 'tz=PST-8&zoneinfo=Asia%2FManila'; has "the timezone is set at every start" "$(block TIMEZONE)" "PST-8"; whole "timezone"; cgi lme.cgi timezone_settings 'tz=%24(id)'; hasnt "text that is no timezone is refused" "$(block TIMEZONE)" "id"; fi
    rm -f /tmp/repurpose_*; sh -c ". $L/www2/sh/repurpose_lib.sh; rp_registry_add eth0.3.0; printf 1 > /tmp/repurpose_defroute_eth0.3.0; rp_startup_regen"; has "a LAN port that is a WAN is one again after the start" "$(block WAN_REPURPOSE)" "repurposeaswan.sh eth0.3.0 1"; whole "LAN port as WAN"
    has "the restart schedule is still there after the other saves" "$(block REBOOT_SCHED)" reboot_sched.sh
    cgi lme.cgi reboot_sched_set mode=none; ck "schedule switched off: gone from the start file, and nothing waits" "$OUT $(block REBOOT_SCHED) $(ls $L/reboot_sched.conf 2>/dev/null) $(pgrep -f sh/reboot_sched.sh)" "OK   "
done

sect "the scheduled restart"
# The clock here is E0 + the uptime, "sleep" only moves both, and "reboot" writes down when it came. Time zone UTC+8, as in the Philippines.
stub busybox 'u=$(cat /tmp/up); case "$1" in date) shift; TZ=CST-8 exec date -d "@$(( $(cat /tmp/e0) + u ))" "$@" ;; sleep) echo $((u + ${2%%.*})) > /tmp/up; [ $((u + ${2%%.*})) -le "$(cat /tmp/end)" ] || kill $PPID; exit 0 ;;
awk) case "$*" in *"/proc/uptime"*) echo $u; exit 0 ;; esac ;; esac; exec -a busybox /run/bb/new "$@"'
stub reboot 'cat /tmp/up > /tmp/res; exit 0'
# run UPTIME SECONDS CLOCK: the uptime at which it restarts, or "stays on". CLOCK is the time when the router started, or 1970
run() { echo $1 > /tmp/up; echo $(($1 + $2)) > /tmp/end; if [ "$3" = 1970 ]; then echo 0 > /tmp/e0; else TZ=CST-8 date -d "$3" +%s > /tmp/e0; fi; rm -f /tmp/res /tmp/reboot_sched_fired; timeout 60 sh $L/www2/sh/reboot_sched.sh > /dev/null 2>&1; cat /tmp/res 2>/dev/null || echo "stays on"; }
at() { printf 'mode=time\ntod_time=%s\ndays=%s\n' "$1" "$2" > $L/reboot_sched.conf; }
in_() { local r; r=$(run "$2" "$3" "$4"); if [ "$r" -ge "$5" ] 2>/dev/null && [ "$r" -lt "$6" ]; then pass=$((pass+1)); else bad=$((bad+1)); printf '  FAIL %s\n       restarted at uptime: %s\n       want %s to %s\n' "$1" "$r" "$5" "$6"; fi; }
# without the internet the clock starts at 1970, which is 8:00 in the Philippines
for t in 8:00 8:02 8:12; do at $t; ck "at $t, and the clock is not set yet: no restart, or it would restart for ever" "$(run 35 900 1970)" "stays on"; done; at 8:00 4; ck "the same with days" "$(run 35 900 1970)" "stays on"
at 8:00; in_ "at 8:00, the router started at 7:30" 1500 600 "2026-12-23 07:30:00" 1800 1860
ck "it starts again within the same minute: no second restart" "$(run 20 300 "2026-12-23 08:00:10")" "stays on"
at 8:09; in_ "at 8:09 (no octal number)" 1500 300 "2026-12-23 07:40:00" 1740 1800; at 04:00; in_ "at 04:00, written with a zero" 1500 600 "2026-12-23 03:30:00" 1800 1860
at 23:59; in_ "at 23:59 on the last day of the year" 1500 600 "2026-12-31 23:30:00" 1740 1800; at 0:00; in_ "at 0:00 it is the new day" 1500 600 "2026-12-31 23:30:00" 1800 1860
at 0:00 5; in_ "at 0:00 on Fridays: the Friday that begins now" 1500 600 "2026-12-31 23:30:00" 1800 1860; at 0:00 4; ck "at 0:00 on Thursdays: not when Friday begins" "$(run 1500 600 "2026-12-31 23:30:00")" "stays on"
at 8:00 0,3; in_ "on Sundays and Wednesdays, on a Wednesday" 1500 600 "2026-12-23 07:30:00" 1800 1860; at 8:00 0,2; ck "on Sundays and Tuesdays, on a Wednesday: no restart" "$(run 1500 600 "2026-12-23 07:30:00")" "stays on"
printf 'mode=uptime\nuptime_secs=3600\n' > $L/reboot_sched.conf; in_ "after an hour, also when the clock was never set" 3300 600 1970 3600 3660
printf 'mode=uptime\nuptime_secs=60\n' > $L/reboot_sched.conf; in_ "a very short time in an old file: 10 minutes are left to switch it off" 35 900 1970 600 660
finish
