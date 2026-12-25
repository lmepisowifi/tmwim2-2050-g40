# hotspot.sh - for the tests in hotspot/. Second line of a test:   . "$LIB/hotspot.sh"
# Customers are addresses on the hotspot's bridge: $A 10.0.0.11, $B 10.0.0.12, $C 10.0.0.13. The coin slot is a stand-in at 10.0.0.2, the firewall and the
# speed limits (tc) are lists in a file, and the clock (uptime), the date and the boot id are files, so nothing depends on this machine or on today. (awk's systime() is the real date: call "today" first where it counts.)
#   open_shop       the hotspot is "running" for the web programs: network, settings, no background program       shop_set KEY VALUE ... first
#   start_hotspot   the real lmehspt.sh with everything it does                                                power_cut  all is off, /tmp is lost
#   later SECONDS   time passes            at 'YYYY-MM-DD HH:MM'  the date, set by the internet                unset_date  the date after a power cut (1970)
#   slot            the coin slot answers  coins N  N pesos so far in the slot       portal IP ACTION  coin.sh     report SID N [MAC]  coin_result.sh
#   signin IP BODY  login.sh               status IP  status.sh                     pause IP  logout.sh           f KEY  that value of the last answer
A=aa:bb:cc:00:00:11; B=aa:bb:cc:00:00:12; C=aa:bb:cc:00:00:13; NM=ec:fa:bc:00:00:02; KEY=testkey; T=/tmp/t; H=$L/hotspot; M=$'\n'
mkdir -p $T; echo 11111111-1111-4111-8111-000000000001 > $T/boot; printf '%-30s\n' "500000.00 1.00" > $T/uptime
cp -a /etc $T/etc 2>/dev/null; rm -f $T/etc/resolv.conf*; echo "nameserver 127.0.0.1" > $T/etc/resolv.conf; mount --bind $T/etc /etc          # the hotspot writes /etc/resolv.conf
mount -t sysfs none /sys 2>/dev/null; mount --bind $T/uptime /proc/uptime; mount --bind $T/boot /proc/sys/kernel/random/boot_id
ln -sf /run/bb/new /tmp/b/wget; export TZ=PST-8
now() { cut -d. -f1 $T/uptime; }
clock() { printf '%-30s\n' "$1.00 1.00" 1<> $T/uptime; }          # no moment at which the file is empty: a running hotspot reads it all the time
later() { clock $(($(now) + $1)); [ ! -f $T/date ] || echo $(($(cat $T/date) + $1)) > $T/date; }
at() { date -d "$1" +%s > $T/date; cp $T/date /tmp/ntp_synced; ln -sf $T/busybox /tmp/b/busybox; }; unset_date() { at "$(date '+%Y-%m-%d')"; echo 100 > $T/date; rm -f /tmp/ntp_synced; }; today() { rm -f $T/date; ln -sf /run/bb/new /tmp/b/busybox; }
printf '#!/run/bb/sh\n[ "$1" = date ] && { shift; exec /tmp/b/date "$@"; }\nexec /tmp/t/bb/busybox "$@"\n' > $T/busybox; chmod 755 $T/busybox
mkdir -p $T/bb; ln -s /run/bb/new $T/bb/busybox
cat > /tmp/b/date <<'P'
#!/run/bb/sh
b=/tmp/t/bb/busybox; [ -f /tmp/t/date ] || exec $b date "$@"
for x; do [ "$x" = -d ] && exec $b date "$@"; done; read n < /tmp/t/date; exec $b date -d "@$n" "$@"
P
chmod 755 /tmp/b/date; date() { /bin/date "$@"; }
# the firewall: one line per rule in $T/rules, "TABLE CHAIN RULE", in the order of the chain. Upload bytes of a customer for -L: $T/up.MAC
stub iptables 'R=/tmp/t/rules; t=filter; while :; do case $1 in -t) t=$2; shift 2;; -w) shift;; *) break;; esac; done; op=$1; ch=$2; shift; [ $# = 0 ] || shift
n=1; [[ $op = -I && $1 =~ ^[0-9]+$ ]] && { n=$1; shift; }; s=; while [ $# -gt 0 ]; do case $1 in --mac-source) s+=" $1 ${2^^}"; shift 2;; --set-mark) s+=" --set-xmark $(printf 0x%x "$2")/0xffffffff"; shift 2;; *) s+=" $1"; shift;; esac; done; s="$t $ch$s"
exec 9>>/tmp/t/rules.lock; flock 9; touch $R
case $op in -A) echo "$s" >> $R;; -C) grep -qxF -- "$s" $R;; -F) awk -v t="$t" -v c="$ch" "!(\$1==t && (c==\"\" || \$2==c))" $R > $R.n; mv $R.n $R;;
-I) awk -v s="$s" -v k="$t $ch " -v n=$n "index(\$0 \" \",k)==1 { if (++i==n) { print s; d=1 } } { print } END { if (!d) print s }" $R > $R.n; mv $R.n $R;;
-D) grep -qxF -- "$s" $R || exit 1; awk -v s="$s" "\$0==s && !d { d=1; next } { print }" $R > $R.n; mv $R.n $R;;
-S) echo "-P ${ch:-FORWARD} ACCEPT"; awk -v t="$t" -v c="$ch" "\$1==t && (c==\"\" || \$2==c) { sub(/^[^ ]+ /,\"\"); print \"-A \" \$0 }" $R;;
-L) echo "Chain $ch (1 references)"; echo " pkts bytes target prot opt in out source destination"; grep "^$t $ch " $R | while read -r a b r; do j=${r##*-j }; m=; u=0; [[ $r = *--mac-source* ]] && { m=${r#*--mac-source }; m=${m%% *}; u=$(cat /tmp/t/up.${m,,} 2>/dev/null || echo 0); }; echo "$((u/1000)) $u ${j%% *} all -- * * 0.0.0.0/0 0.0.0.0/0${m:+ MAC $m}"; done;; esac'
# the speed limits: $T/tc has "DEV class|qdisc ID PARENT OPTIONS", $T/tc.log every command. Download bytes of a class for -s: $T/down.CLASS
stub tc 'S=/tmp/t/tc; exec 9>>/tmp/t/tc.lock; flock 9; touch $S; one() { echo "$*" >> /tmp/t/tc.log; s=0; [ "$1" = -s ] && { s=1; shift; }; k=$1; o=$2; shift 2; d=; p=; i=; r=; while [ $# -gt 0 ]; do case $1 in dev) d=$2; shift 2;; parent) p=$2; shift 2;; root) p=root; shift;; classid|handle) i=$2; shift 2;; ingress) p=ingress; shift;; *) r="$r $1"; shift;; esac; done
case $k/$o in filter/*) [ $o = show ] || return 0; return 0;; class/show) while read -r a b c e f; do [ "$b" = class ] && [ "$a" = "$d" ] || continue; [ -z "$i" ] || [ "$c" = "$i" ] || continue; [ -z "$p" ] || [ "${c%%:*}" = "${p%%:*}" ] || continue; echo "class htb $c parent $e ${f#htb }"; [ $s = 0 ] || echo " Sent $(cat /tmp/t/down.${c#*:} 2>/dev/null || echo 0) bytes 1 pkt (dropped 0, overlimits 0 requeues 0)"; done < $S;;
qdisc/show) while read -r a b c e f; do [ "$b" = qdisc ] || continue; [ -z "$d" ] || [ "$a" = "$d" ] || continue; if [ "$e" = root ]; then echo "qdisc ${f%% *} $c dev $a root refcnt 2"; else echo "qdisc ${f%% *} $c dev $a parent $e"; fi; done < $S;;
*/add) if [ $k = class ]; then grep -q "^$d class $i " $S && return 2; else grep -q "^$d qdisc [^ ]* $p " $S && return 2; fi; echo "$d $k ${i:-0:} ${p:-none}$r" >> $S;;
class/change|class/replace) grep -q "^$d class $i " $S || return 2; awk -v d="$d" -v i="$i" -v r="$r" "\$1==d && \$2==\"class\" && \$3==i { print \$1,\$2,\$3,\$4 r; next } { print }" $S > $S.n; mv $S.n $S;;
qdisc/replace) echo "$d qdisc ${i:-0:} $p$r" >> $S;;
qdisc/del) grep -q "^$d qdisc [^ ]* ${p:-root} " $S || return 2; if [ "${p:-root}" = root ]; then grep -v "^$d " $S > $S.n; else h=$(awk -v d="$d" -v p="$p" "\$1==d && \$2==\"qdisc\" && \$4==p { print \$3; exit }" $S); awk -v d="$d" -v p="$p" -v h="$h" "\$1==d && ((\$2==\"qdisc\" && \$4==p) || index(\$3,h)==1 || index(\$4,h)==1) { next } { print }" $S > $S.n; fi; mv $S.n $S;;
class/del) grep -q "^$d class $i " $S || return 2; grep -v "^$d class $i " $S > $S.n; mv $S.n $S;; esac; }
if [ "$1" = -batch ]; then while read -r l; do [ -z "$l" ] || one $l; done; else one "$@"; fi'
# shop_set KEY VALUE ... - settings of the owner (globals.env), before open_shop or start_hotspot, or followed by shop_reload
shop_set() { while [ $# -gt 1 ]; do sed -i "/^$1=/d" $L/globals.env; echo "$1=\"$2\"" >> $L/globals.env; shift 2; done; }
lib() { sh -c 'LMEHSPT_LIB_ONLY=1; . /lmepisowifi/lmehspt.sh; [ -f /tmp/coin_config.env ] && . /tmp/coin_config.env; '"$1" 2>> $T/err; }          # a function of lmehspt.sh
shop_reload() { rm -f /tmp/coin_config.env; lib write_coin_config; }
new_shop() { router "$1"; today; sed -i 's/^    sleep 2$/    sleep 0.1/' $L/lmehspt.sh; printf '#!/bin/sh\necho "$3|$1" >> /tmp/t/alerts\n' > $H/notify.sh; chmod 755 $H/notify.sh; rm -rf /tmp/coin_* /tmp/hotspot* /tmp/hs_* /tmp/active_* /tmp/data_* /tmp/rate_* /tmp/free_* $T/rules $T/tc $T/tc.log $T/up.* $T/down.* $T/alerts $T/err
    shop_set NODEMCU_IP 10.0.0.2 NODEMCU_MAC $NM NODEMCU_PORT 9000 COIN_PSK $KEY COIN_RATES "5:90:0 10:210:0" DATA_RATES "" HOTSPOT_BR br1 PORTAL_IP 10.0.0.1 PORTAL_BITS 24 HOTSPOT_INTERFACES "" COIN_TIMEOUT 30 COIN_COOLDOWN 60 MAC_RANDOMIZATION_FIX 0 COIN_REQUIRE_INTERNET 0 VOUCHER_STRIKE_ENABLED 0 VOUCHER_REQUIRE_INTERNET 0; }
net() { ip link add br1 type bridge 2>/dev/null; ip addr add 10.0.0.1/24 dev br1 2>/dev/null; ip link set br1 up; ip addr add 10.0.0.2/32 dev lo 2>/dev/null; people; }
here() { ip neigh replace "$1" lladdr "$2" dev br1 nud permanent; }; gone() { ip neigh del "$1" dev br1 2>/dev/null; }          # a customer: address, MAC
people() { here 10.0.0.2 $NM; here 10.0.0.11 $A; here 10.0.0.12 $B; here 10.0.0.13 $C; }
open_shop() { net; shop_reload; mkdir -p /tmp/coin_sessions; : > /tmp/coin_enabled; : > /tmp/internet_up; lib setup_firewall; }
start_hotspot() { setsid sh $L/lmehspt.sh > $T/start.log 2>&1 < /dev/null & wait_for '[ -s /tmp/hotspot_watchdog.pid ] && kill -0 $(cat /tmp/hotspot_watchdog.pid)' 40 || { echo "  FAIL the hotspot does not start"; tail -n 5 $T/start.log; bad=$((bad + 1)); }; net; : > /tmp/internet_up; }
# every program of the router stops, its memory (/tmp) is empty, and it starts to count from 0 again
power_cut() { local p; for p in $(ps -eo pid=,args= | awk '/lmepisowifi|hotspot|httpd|udhcpd|ntpd/ && !/awk/ && !/node\.py/ { print $1 }'); do [ "$p" = $$ ] || [ "$p" = $PPID ] || kill -9 "$p"; done 2>/dev/null; sleep .1
    find /tmp -mindepth 1 -maxdepth 1 ! -name b ! -name t ! -name mib ! -name calls -exec rm -rf {} +; ip link del br1 2>/dev/null; rm -f $T/rules $T/tc $T/up.* $T/down.*; mkdir -p /tmp/sessions; clock ${1:-40}
    local n=$(($(sed 's/.*-0*//' $T/boot) + 1)); printf '11111111-1111-4111-8111-%012d\n' $n > $T/boot; }
md() { printf %s "$1" | md5sum | cut -d' ' -f1; }
f() { printf '%s' "$OUT" | python3 -Ic "import sys,json
try: v=json.load(sys.stdin).get('$1','none')
except Exception: v='no answer'
print(str(v).lower() if isinstance(v,bool) else v)"; }
body() { OUT=$(tr -d '\r' < $T/${1:-out} | sed '1,/^$/d'); }
portal() { REMOTE_ADDR=$1 REQUEST_METHOD=GET HTTP_COOKIE="$K" QUERY_STRING="action=$2" sh $H/cgi-bin/coin.sh > $T/out 2>> $T/err; body; }
post() { printf %s "$2" | REMOTE_ADDR=${3:-10.0.0.2} REQUEST_METHOD=POST CONTENT_LENGTH=${#2} HTTP_COOKIE="$K" sh $H/cgi-bin/$1 > $T/${4:-out} 2>> $T/err; body $4; }
report() { if [ -n "$3" ]; then post coin_result.sh "sid=$1&amount=$2&sig=$(md $KEY:$1:$2:$3:recover)&recover=1&mac=$3"; else post coin_result.sh "sid=$1&amount=$2&sig=$(md $KEY:$1:$2:end)"; fi; }      # the coin slot's report; with a MAC the one after a lost connection
signin() { rm -f /tmp/hs_rate_*; post login.sh "$2" "$1"; }; pause() { rm -f /tmp/hs_rate_*; post logout.sh "${2:-pause=1}" "$1"; }
status() { REMOTE_ADDR=$1 REQUEST_METHOD=GET HTTP_COOKIE="$K" sh $H/cgi-bin/status.sh > $T/out 2>> $T/err; body; }
admin() { cgi hotspot.cgi "$@"; }
# the coin slot. It takes one session at a time, as the real one, and never reports by itself: the test does (report).
slot() { net; cat > $T/node.py <<'P'
import http.server, hashlib, json, os
from urllib.parse import urlparse, parse_qs
T = '/tmp/t/'; md = lambda s: hashlib.md5(s.encode()).hexdigest(); rd = lambda n: open(T + n).read().strip() if os.path.exists(T + n) else ''
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        u = urlparse(self.path); q = {k: v[0] for k, v in parse_qs(u.query).items()}; s = q.get('sid', ''); cur = rd('n.sid'); c = 200; b = {'ok': True}; open(T + 'n.log', 'a').write(self.path + '\n')
        if u.path == '/start':
            if q.get('sig') != md('testkey:' + s + ':start'): b = {'ok': False, 'error': 'bad_sig'}
            elif cur: c, b = 409, {'ok': False, 'error': 'busy'}
            else: open(T + 'n.sid', 'w').write(s); open(T + 'n.amt', 'w').write('0')
            if rd('n.lost'): self.close_connection = True; return            # its answer gets lost on the way
        elif u.path == '/cancel': b = {'ok': True}; os.path.exists(T + 'n.sid') and cur == s and os.remove(T + 'n.sid')
        else: on = cur == s; a = int(rd('n.amt') or 0) if on else 0; b = {'active': on, 'amount': a, 'remaining': 30, 'sig': md('testkey:%s:%d:status' % (s, a))}
        b = json.dumps(b, separators=(',', ':')).encode(); self.send_response(c); self.send_header('Content-Length', str(len(b))); self.end_headers(); self.wfile.write(b)
http.server.ThreadingHTTPServer(('10.0.0.2', 9000), H).serve_forever()
P
    python3 -I $T/node.py 2>/dev/null & wait_for '(exec 3<>/dev/tcp/10.0.0.2/9000) 2>/dev/null' 15 || echo "  FAIL the stand-in for the coin slot does not start"; }
coins() { echo "$1" > $T/n.amt; }; free_slot() { rm -f $T/n.sid; }
tap() { portal "$1" "start"; S=$(f sid); }                                             # Insert Coin: S is the coin session
insert() { coins "$2"; portal "$1" "poll&sid=$S"; }                                      # the page sees that there are now N pesos in the slot
pay() { free_slot; tap "$1"; insert "$1" "$2"; report "$S" "$2"; free_slot; }           # a whole purchase: IP PESOS
# what the router keeps. Minutes left, rounded: online, paused; saved coins; income today
online() { awk -v m=$1 -v n=$(now) '$1==m { print int(($2-n+30)/60) }' /tmp/active_sessions.txt 2>/dev/null; }
paused() { awk -v m=$1 '$1==m && $2=="paused" { print int(($3+30)/60) }' $D/users.txt 2>/dev/null; }
mins() { local o p; o=$(online $1); p=$(paused $1); echo $((${o:-0} + ${p:-0})); }
saved() { awk -v m=$1 '$1==m { print $2 }' $D/coin_bank.txt 2>/dev/null; }
data() { awk -v m=$1 '$1==m { print int($2/1000000) }' $D/data_balances.txt 2>/dev/null; }          # MB on flash
running() { awk -v m=$1 '$1==m { print int($5/1000000) }' /tmp/data_active.txt 2>/dev/null; }       # MB of a customer who is using data now
income() { sh $H/income.sh get | python3 -Ic "import sys,json; print(json.load(sys.stdin)['${1:-total}'])"; }
allowed() { local n; n=$(grep -c "^filter HOTSPOT_FWD .*${1^^} -j ACCEPT" $T/rules 2>/dev/null); [ "$n" = "$(grep -c "^nat HOTSPOT .*${1^^} -j RETURN" $T/rules 2>/dev/null)" ] && echo "$n" || echo "half open"; }     # how often the firewall lets a customer through: 0 or 1
