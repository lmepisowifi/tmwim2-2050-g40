# updates.sh - for the tests in updates/, after env.sh. It stands in for GitHub and for the owner's router.
#   GitHub:  gh_copy                 a private copy of the repository in $S, with its history and tags. $NEXT is the version that a release gets
#            gh_release VERSION      runs the real step "Pack ..." of release.yml for the tag vVERSION; prints its exit code, its output is in $S/log
#            gh_promote stable|lts [VERSION] [true]   runs the real promote.yml and promote.sh (true: also a lower version)
#            gh_serve                what is on GitHub now is what the routers get: main in $SRV/main, the files of the releases in $SRV/rel
#   Server:  small_release VERSION [HOTSPOT_VERSION] [CHANNEL]   without all that: a package of what is on the router now, straight to $SRV
#            $SRV/down: no server. $SRV/cut: every file ends after that many bytes. $SRV/cutpack: only the packages. $SRV/nomirror: no packages at jsDelivr
#            /tmp/urls: what the router asked for
#   Router:  up_router [REF] on|off|gone   a router with that version and an owner's settings; the hotspot is on, switched off, or not installed
#            settings NAME           all settings, balances, uploads are what the owner made
#            hs_state                portal, dhcp, watchdog, rules, where the WiFi is
S=${S:-/tmp/gh}; SRV=${SRV:-/tmp/srv}; CDN=https://cdn.jsdelivr.net/gh/lmepisowifi/$NAME@main; GHREL=https://github.com/lmepisowifi/$NAME/releases/download
# /sys shows the network cards of the machine until it is mounted again in here
mount -t sysfs s /sys
# The scripts write /etc/resolv.conf and replace it: give this test its own /etc
cp -a /etc /run/bb/etc 2>/dev/null; mount --bind /run/bb/etc /etc; rm -f /etc/resolv.conf*; echo 'nameserver 127.0.0.1' > /etc/resolv.conf
# ... and a name server that knows every name: without one, each look-up of a script takes 10 seconds
python3 -Ic 'import socket
s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.bind(("127.0.0.1",53)); open("/tmp/dns","w")
while 1:
    q,a=s.recvfrom(512); n=q.index(0,12)+5; v6=q[n-3]==28; ip=bytes.fromhex("20010db8"+"0"*22+"53") if v6 else bytes([192,0,2,53])
    s.sendto(q[:2]+b"\x81\x80\0\1\0\1\0\0\0\0"+q[12:n]+b"\xc0\x0c"+q[n-4:n]+b"\0\0\0\x3c\0"+bytes([len(ip)])+ip,a)' > /dev/null 2>&1 < /dev/null & disown; wait_for '[ -e /tmp/dns ]' 10
mkdir -p "$SRV"
stub wget 'o=-; u=; for a; do case $a in http*) u=$a ;; esac; done; while [ $# -gt 0 ]; do case $1 in -O) o=$2; shift ;; -qO-) o=- ;; esac; shift; done
case $u in http://127.0.0.1*) [ "$o" = - ] && exec curl -fs -m 5 "$u"; exec curl -fs -m 5 -o "$o" "$u" ;; esac
S='"$SRV"'; echo "$u" >> /tmp/urls; [ -e $S/down ] && exit 4
case $u in '"$GHREL"'/*) f=$S/rel/${u#*/releases/download/} ;; '"$CDN"'/*) f=$S/main/${u#*@main/}; [ -e $S/nomirror ] && case $u in *@main/dist/*) exit 8 ;; esac ;; *) exit 4 ;; esac
[ -f "$f" ] || exit 8; [ "$o" = - ] && exec cat "$f"
c=; [ -e $S/cut ] && c=$(cat $S/cut); [ -e $S/cutpack ] && case $f in *.tar.gz) c=$(cat $S/cutpack) ;; esac
if [ -n "$c" ]; then head -c "$c" "$f" > "$o"; else cat "$f" > "$o"; fi'
# ota.sh waits 5 seconds at each download, only for its own "sleep 5" to end. fast_sleep SECONDS: these waits are short too
real_sleep=$(command -v sleep); fast_sleep() { stub sleep "case \$1 in $1) set -- 0.3 ;; esac; exec $real_sleep \"\$@\""; }; fast_sleep 5
sha() { sha256sum < "$1" | cut -d' ' -f1; }
vmax() { sort -V | tail -n 1; }

# ---- GitHub ----
# up_step WORKFLOW NAME - the commands of the step whose name begins with NAME, wherever it is in the file
up_step() { python3 -I - "$1" "$2" <<'P'
import re,sys
L=open(sys.argv[1]).read().split('\n'); out=None
for i,l in enumerate(L):
    m=re.match(r'\s*- name:\s*["\']?(.*)',l)
    if m and m.group(1).startswith(sys.argv[2]):
        while not re.match(r'\s*run:\s*[|>]',L[i]): i+=1
        b=L[i+1:]; n=next(len(x)-len(x.lstrip()) for x in b if x.strip()); out=[]
        for x in b:
            if x.strip() and len(x)-len(x.lstrip())<n: break
            out.append(x[n:])
        break
if out is None: sys.exit('no step "%s" in %s'%(sys.argv[2],sys.argv[1]))
print('\n'.join(out))
P
}
g() { git -C "$S/w" "$@"; }
main_file() { git -C "$S/o.git" show "main:$1" 2>/dev/null; }
main_ver() { main_file "$1" | sed -n "s/^${2:-version}=//p" | head -n 1; }
mod_ver() { main_file "$1" | awk -v id="$2" '/^id=/{c=substr($0,4)} c==id&&/^version=/{print substr($0,9);exit}'; }
gh_push() { g add -A && g commit -qm "$1" && g pull -q --rebase origin main && g push -q origin HEAD:main; }
gh_copy() {
    mkdir -p "$S"/{bin,rel,home}; export SIM=$S HOME=$S/home GIT_CONFIG_GLOBAL=$S/home/.gitconfig
    printf '[user]\nname=t\nemail=t@example.com\n[init]\ndefaultBranch=main\n[safe]\ndirectory=*\n[advice]\ndetachedHead=false\n[gc]\nauto=0\n' > "$GIT_CONFIG_GLOBAL"
    # gh: a release is a folder $S/rel/TAG with its files, .pre and .latest are its marks
    cat > "$S/bin/gh" <<'A'
#!/bin/bash
[ "$1" = release ] || exit 9; c=$2; t=$3; shift 3; d=$SIM/rel/$t; echo "$c $t $*" >> $SIM/gh.log
case $c in
 create) [ -d "$d" ] && exit 1; mkdir -p "$d"; p=; while [ $# -gt 0 ]; do case $1 in --title|--notes) shift ;; --prerelease) p=1 ;; -*) ;; *) cp "$1" "$d/" ;; esac; shift; done
   if [ -n "$p" ]; then touch "$d/.pre"; else rm -f $SIM/rel/*/.latest; touch "$d/.latest"; fi ;;
 upload) [ -d "$d" ] || exit 1; while [ $# -gt 0 ]; do case $1 in -R) shift ;; -*) ;; *) cp "$1" "$d/" ;; esac; shift; done ;;
 view) [ -d "$d" ] || { echo "release not found" >&2; exit 1; }
   case "$*" in *isDraft*) [ -e "$d/.pre" ] && echo "false true" || echo "false false" ;; *'| .size'*) echo 5 ;; *) ls "$d" ;; esac ;;
 edit) [ -d "$d" ] || exit 1; case "$*" in *prerelease=false*) rm -f "$d/.pre" ;; esac; case "$*" in *--latest*) rm -f $SIM/rel/*/.latest; touch "$d/.latest" ;; esac ;;
esac
A
    cat > "$S/bin/curl" <<'A'
#!/bin/bash
o=/dev/stdout; u=; while [ $# -gt 0 ]; do case $1 in -o) o=$2; shift ;; --retry|--retry-delay) shift ;; http*) u=$1 ;; esac; shift; done
case $u in https://purge.jsdelivr.net/*) echo "$u" >> $SIM/purge.log ;; */releases/download/*) f=$SIM/rel/${u#*/releases/download/}; [ -f "$f" ] || exit 22; cat "$f" > "$o" ;; *) exit 7 ;; esac
A
    printf '#!/bin/sh\nexit 0\n' > "$S/bin/sleep"; chmod 755 "$S"/bin/*
    git clone -q --shared --bare "$REPO" "$S/o.git" && git -C "$S/o.git" update-ref refs/heads/main "$(git -C "$REPO" rev-parse HEAD)" && git -C "$S/o.git" symbolic-ref HEAD refs/heads/main || return 1
    git -C "$S/o.git" tag -l 'stable-*' 'lts-*' | xargs -r git -C "$S/o.git" tag -d > /dev/null
    # The files as they are in the folder now, without the packages of all the releases before
    git clone -q --shared --no-checkout "$S/o.git" "$S/w"; g symbolic-ref HEAD refs/heads/main
    (cd "$REPO" && tar -cf - --exclude=./.git --exclude=./dist .) | tar -xf - -C "$S/w"
    # All three channels have the version that Dev has, and every file they name is on "GitHub"
    local f u t s l n; f=channels/dev; [ -f "$S/w/$f/manifest.txt" ] || f=.; mkdir -p "$S/w/channels/"{dev,lts}
    for n in manifest modules; do
        while IFS= read -r l; do case $l in
            url=*|default_url=*) u=${l#*=}; t=${u#*/download/}; mkdir -p "$S/rel/${t%/*}"; echo "$t" > "$S/rel/$t"; s=$(sha "$S/rel/$t"); echo "$l" ;;
            sha256=*) echo "sha256=$s" ;; default_sha256=*) echo "default_sha256=$s" ;; default_url_mirror=*) ;; *) echo "$l" ;; esac
        done < "$S/w/$f/$n.txt" > "$S/$n"
    done
    for f in . channels/dev channels/lts; do cp "$S/manifest" "$S/w/$f/manifest.txt"; cp "$S/modules" "$S/w/$f/modules.txt"; done; echo follows=stable >> "$S/w/channels/lts/manifest.txt"
    g add -A && g commit -qm "the state of today" && g push -q origin HEAD:main || return 1
    BASE=$(main_ver manifest.txt); touch "$S/rel/v$BASE/.latest"; n=$(g tag -l 'v[0-9]*' | cut -c2- | vmax); NEXT=${n%.*}.$((${n##*.} + 1))
}
# a fresh checkout of main and the step in it, as GitHub does it
gh_run() { rm -rf "$S/ci"; git clone -q --shared "$S/o.git" "$S/ci"; [ ! -d "$S/ci/src/acs" ] || echo "a program" > "$S/ci/acs/acsd"; [ ! -d "$S/ci/src/doom" ] || { mkdir -p "$S/ci/doom"; echo "a program" > "$S/ci/doom/doomlme"; echo wad > "$S/ci/doom/doom1.wad"; }; (cd "$S/ci" && PATH=$S/bin:${PATH#/tmp/b:} GITHUB_REPOSITORY=lmepisowifi/$NAME GH_TOKEN=x RUNNER_TEMP=$S bash "$1" > "$S/log" 2>&1); echo $?; }
gh_release() { g fetch -q origin; g tag "v$1" origin/main 2>/dev/null && g push -q origin "refs/tags/v$1"; up_step "$S/w/.github/workflows/release.yml" Pack > "$S/step.sh" || return 1; GITHUB_REF_NAME=v$1 GITHUB_EVENT_NAME=push gh_run "$S/step.sh"; }
gh_promote() { up_step "$S/w/.github/workflows/promote.yml" Give > "$S/step.sh"; GITHUB_EVENT_NAME=workflow_dispatch GITHUB_REF_NAME=main IN_CHANNEL=$1 IN_VERSION=${2-} IN_FORCE=${3:-false} gh_run "$S/step.sh"; }
gh_serve() { rm -rf "$SRV/main" "$SRV/rel"; mkdir -p "$SRV/main"; git -C "$S/o.git" archive main | tar -xf - -C "$SRV/main"; cp -r "$S/rel" "$SRV/rel"; }

# ---- a server without GitHub: packages of the files that are in $1 (default: on the router) ----
small_release() { # VERSION HOTSPOT_VERSION CHANNEL
    local d=$SRV/main p=$SRV/rel/v$1 h=${2:-$1}; [ -z "$3" ] || d=$d/channels/$3; mkdir -p "$d" "$p" "$SRV/rel/v$h"
    [ -s "$p/lmepisowifi-$1.tar.gz" ] || (cd ${FROM:-$L} && echo "$1" > www2/marker && tar -czf "$p/lmepisowifi-$1.tar.gz" $COMP; rm -f www2/marker)
    [ -s "$SRV/rel/v$h/lmepisowifi-hotspot-$h.tar.gz" ] || (cd ${FROM:-$L} && echo "$h" > hotspot/marker && tar -czf "$SRV/rel/v$h/lmepisowifi-hotspot-$h.tar.gz" hotspot lmehspt.sh sch iptables www2/hotspot*.html www2/cgi-bin/hotspot.cgi; rm -f hotspot/marker)
    printf 'version=%s\nurl=%s\nsha256=%s\nnotes=Release %s\nnodemcu_version=1.0.0\nnodemcu_md5=0\n' "$1" "$GHREL/v$1/lmepisowifi-$1.tar.gz" "$(sha "$p/lmepisowifi-$1.tar.gz")" "$1" > "$d/manifest.txt"
    printf '# modules\nid=hotspot\nname=Hotspot\nversion=%s\nurl=%s\nsha256=%s\nsize=5\ndescription=d\n\nid=tailscale\nname=T\nversion=1.0.0\nurl=%s\nsha256=0\nsize=5\n' "$h" "$GHREL/v$h/lmepisowifi-hotspot-$h.tar.gz" \
        "$(sha "$SRV/rel/v$h/lmepisowifi-hotspot-$h.tar.gz")" "$GHREL/v1.0.0/x.tar.gz" > "$d/modules.txt"; printf '# Changelog\n- list of %s\n' "${3:-stable}" > "$d/CHANGELOG.md"
}

# ---- the owner's router ----
SH_=www2/sh/startup.sh; WANLINE='( sh /lmepisowifi/www2/sh/repurposeaswan.sh eth0.9.0 1 ) &'
blk() { sed -n "/^# --- BEGIN_$1 ---/,/^# --- END_$1 ---/p" $L/$SH_ | sed '1d;$d'; }          # what is between the marks of the start file
blk_set() { sed -i "/^# --- BEGIN_$1 ---/a $2" $L/$SH_; }
blk_clear() { sed -i "/^# --- BEGIN_$1 ---/,/^# --- END_$1 ---/{/BEGIN_\|END_/!d}" $L/$SH_; }
gset() { sed -i "/^$1=/d" $L/globals.env; echo "$1=\"$2\"" >> $L/globals.env; }; gget() { sed -n "s/^$1=\"*\([^\"]*\)\"*/\1/p" $L/globals.env | tail -n 1; }
ver() { cat $L/VERSION 2>/dev/null; }; ota_state() { cat /tmp/ota_status 2>/dev/null; }
up_router() { # REF on|off|gone
    local v; if [ -n "$1" ]; then COMP=$(git -C "$REPO" show "$1:ota.sh"); else COMP=$(cat "$REPO/ota.sh"); fi; COMP=$(sed -n 's/^COMPONENTS="\(.*\)"/\1/p' <<< "$COMP")
    # only what a package has, with the file rights that a package has
    rm -rf "${L:?}"/* $L/.[a-z]*; if [ -n "$1" ]; then git -C "$REPO" archive "$1" $COMP; else (cd "$REPO" && tar -cf - $COMP); fi | tar -x -C $L; rm -f $L/www2/tailscale.html $L/www2/cgi-bin/tailscale.cgi
    v=${1#v}; [ -n "$v" ] || v=${ROUTER_VERSION:-9.0.0}; echo "$v" > $L/VERSION; mkdir -p $D/custom_portal $L/modules $L/www2/uploads $L/www2/data
    if [ "$2" = gone ]; then echo uninstalled > $L/modules/hotspot.state; (cd $L && rm -rf hotspot lmehspt.sh sch iptables www2/hotspot*.html www2/cgi-bin/hotspot.cgi)
    else echo installed > $L/modules/hotspot.state; echo "${HOTSPOT_VERSION:-$v}" > $L/modules/hotspot.version; echo png > $L/hotspot/img/promo1.png; echo ico > $L/hotspot/img/favicon.ico; rm -f $L/hotspot/audio/coin_sound.*; echo ogg > $L/hotspot/audio/coin_sound.ogg; fi
    echo uninstalled > $L/modules/tailscale.state; cp $L/defaults.env $L/globals.env; gset HOTSPOT_INTERFACES wlan1-vap0; gset PORTAL_IP 10.0.0.1; gset PORTAL_PORT 8081; gset NODEMCU_IP ""; gset NODEMCU_MAC ""; gset GLOBAL_RATE 33mbit
    gset COIN_RATES "1:11 5:66"; gset OWNER_KEY keep; gset HOTSPOT_ENABLED "$([ "$2" = on ] && echo 1 || echo 0)"
    # one customer has paused, the other one is online
    printf 'aa:bb:cc:00:00:01 paused 3000 3600 50m\naa:bb:cc:00:00:02 active 90000 90000 25h\n' > $D/users.txt; [ "$2" != on ] || echo "aa:bb:cc:00:00:02 $(($(cut -d. -f1 /proc/uptime) + 90000)) 90000" > /tmp/active_sessions.txt
    echo 'aa:bb:cc:00:00:03 5000000 9000000 data' > $D/data_balances.txt; echo 'aa:bb:cc:00:00:04 7' > $D/coin_bank.txt; echo 'VC1|3600|0|0' > $D/vouchers.txt; printf 'INCOME_DAY=""\nINCOME_TOTAL="150"\n' > $D/income.env
    echo '<html>mine' > $D/custom_portal/index.html; : > $D/custom_portal.on; echo 'TG=1' > $D/notify.env; echo 'BOT=1' > $D/telegram_bot.env
    echo '[{"id":"wan","visible":false}]' > $L/www2/data/dashboard_layout.json; echo '{"enabled":0,"iface24":1,"iface5":2}' > $L/www2/data/merged_ssid.json; echo '1|24|0|1' > $L/www2/data/nodemcu_ifaces.txt; echo 'GW=192.0.2.1' > $L/www2/data/br0_static.env; echo up > $L/www2/uploads/pic.bin
    blk_set WAN_REPURPOSE "$WANLINE"; blk_set LAN_SPEEDS 'echo lanspeed'; blk_set REBOOT_SCHED 'echo reboot'; blk_set TAILSCALE 'echo ts'; blk_set TELEGRAM_BOT 'echo bot'
    ip link add br0 type bridge; ip addr add 192.168.1.1/24 dev br0; ip link set br0 up; ip link add wlan1-vap0 type veth peer name wlpeer; ip link set wlan1-vap0 up master br0; ip link set wlpeer up
    (cd / && exec setsid busybox httpd -h $L/www2 -p 8080 -c $L/www2/httpd.conf) > /dev/null 2>&1; [ "$2" != on ] || hs_start
}
hs_start() { (cd / && exec setsid sh $L/lmehspt.sh > /tmp/hs.log 2>&1 &); }
hs_state() { local s=
    pgrep -f 'httpd.*hotspot/httpd.conf' > /dev/null && s="$s portal"; pgrep -f 'udhcpd /tmp/hotspot_dhcp.conf' > /dev/null && s="$s dhcp"; { [ -f /tmp/hotspot_watchdog.pid ] && kill -0 "$(cat /tmp/hotspot_watchdog.pid)"; } 2>/dev/null && s="$s watchdog"
    iptables -t nat -S 2>/dev/null | grep -q 'PREROUTING.*HOTSPOT' && s="$s rules"; s="$s wifi-in-$(ip -o link show wlan1-vap0 | sed -n 's/.* master \([^ ]*\).*/\1/p')"; echo $s; }
HS_ON="portal dhcp watchdog rules wifi-in-br1"; HS_OFF="wifi-in-br0"
# Everything that ota.sh and module_ctl.sh began is finished. There is a moment between ota.sh and the new ota.sh that it starts: it has to be quiet twice
busy() { pgrep -f '/lmepisowifi/(ota|module_ctl)\.sh' > /dev/null || [ -d /tmp/lmehspt.starting ]; }
quiet() { local n=0 i=0; while [ $n -lt 8 ] && [ $i -lt ${1:-900} ]; do sleep .1; i=$((i + 1)); if busy; then n=0; else n=$((n + 1)); fi; done; [ $n = 8 ] || ck "the update comes to an end" "still running: $(pgrep -af '/lmepisowifi/' | head -n 5)" ""; }
page_code() { curl -s -m 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:8080/$1"; }
settings() { # NAME [gone]
    ck "$1: settings (globals.env)" "$(grep -E '^(OWNER_KEY|COIN_RATES|GLOBAL_RATE|HOTSPOT_INTERFACES)=' $L/globals.env | sort | tr '\n' ' ')" 'COIN_RATES="1:11 5:66" GLOBAL_RATE="33mbit" HOTSPOT_INTERFACES="wlan1-vap0" OWNER_KEY="keep" '
    ck "$1: the paused customer's time" "$(grep '^aa:bb:cc:00:00:01 ' $D/users.txt | cut -d' ' -f2-4)" "paused 3000 3600"
    local t; t=$(awk -v now="$(cut -d. -f1 /proc/uptime)" '$1 == "aa:bb:cc:00:00:02" { print $2 - now; exit }' /tmp/active_sessions.txt 2>/dev/null); [ -n "$t" ] || t=$(awk '$1 == "aa:bb:cc:00:00:02" { print $3 }' $D/users.txt)
    ck "$1: the time of the customer who is online (90000 s less the minutes of this test)" "$([ "${t:-0}" -gt 89000 ] && [ "$t" -le 90000 ] && echo kept || echo "$t")" kept
    ck "$1: data balance, coins, vouchers, income" "$(cat $D/data_balances.txt $D/coin_bank.txt $D/vouchers.txt | tr '\n' '~')$(sed -n 's/^INCOME_TOTAL="*\([0-9]*\).*/\1/p' $D/income.env)" 'aa:bb:cc:00:00:03 5000000 9000000 data~aa:bb:cc:00:00:04 7~VC1|3600|0|0~150'
    ck "$1: own portal page, alerts, bot" "$(cat $D/custom_portal/index.html $D/notify.env $D/telegram_bot.env | tr '\n' '~')$([ -e $D/custom_portal.on ] && echo on)" '<html>mine~TG=1~BOT=1~on'
    ck "$1: the lines in www2/sh/startup.sh (WAN, LAN ports, reboot, Tailscale, bot)" "$(for t in WAN_REPURPOSE LAN_SPEEDS REBOOT_SCHED TAILSCALE TELEGRAM_BOT; do blk $t; done | tr '\n' '|')" "$WANLINE|echo lanspeed|echo reboot|echo ts|echo bot|"
    ck "$1: www2/sh/startup.sh can still be read by the shell" "$(sh -n $L/$SH_ 2>&1 && [ -s $L/$SH_ ] && echo yes)" yes
    ck "$1: dashboard, Unified SSID, coin slot WiFi, static address, upload" "$(cat $L/www2/data/{dashboard_layout.json,merged_ssid.json,nodemcu_ifaces.txt,br0_static.env} $L/www2/uploads/pic.bin | tr '\n' '~')" '[{"id":"wan","visible":false}]~{"enabled":0,"iface24":1,"iface5":2}~1|24|0|1~GW=192.0.2.1~up~'
    [ "$2" = gone ] || ck "$1: portal picture, icon and coin sound" "$(cat $L/hotspot/img/promo1.png $L/hotspot/img/favicon.ico | tr '\n' ' ')$(cd $L/hotspot/audio && ls coin_sound.*)" "png ico coin_sound.ogg"
}
