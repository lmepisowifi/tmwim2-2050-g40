#!/bin/bash
# Coin slots (NodeMCU): a new router has none, one that is in use stays after an update, each gets an address of its own, and it is told when the portal moves.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/hotspot.sh"
G=$L/globals.env; MAC1=112233445566
slots() { admin nodemcus_get; js "' '.join('%s:%s:%s:%s' % (n['id'], n['ip'] or '-', (n['mac'] or '-').replace(':', '').lower(), 'on' if n['enabled'] else 'off') for n in d['nodemcus']) or 'none'"; }
unit1() { shop_reload; sh -c '. /tmp/coin_config.env; echo "${NODEMCU_IP:--} ${NODEMCU_MAC:--} ${COIN_PSK:--}"'; }
bare() { router; today; rm -f /tmp/coin_config.env /tmp/coin_enabled $G; }          # as delivered, the hotspot has never been started
# the release before had a coin slot in its defaults.env, which the update puts aside as defaults.env.ota_old
old_defaults() { sed 's/^NODEMCU_IP=.*/NODEMCU_IP="10.0.0.2"/; s/^NODEMCU_MAC=.*/NODEMCU_MAC="aabbccddeeff"/; s/^COIN_PSK=.*/COIN_PSK="old-test-key"/' $L/defaults.env; }

sect "which coin slot a router has"
bare; ck "a new router: none" "$(slots)" none; ck "after the first start too" "$(unit1)" "- - -"
bare; old_defaults > $L/defaults.env.ota_old; ck "updated before its first start: none" "$(unit1)" "- - -"
bare; old_defaults > $L/defaults.env.ota_old; echo 'COIN_TIMEOUT="30"' > $G; echo 'INCOME_TOTAL="120"' > $D/income.env; ck "one that has sold with the preset slot keeps it" "$(unit1)" "10.0.0.2 aabbccddeeff old-test-key"; rm $L/defaults.env.ota_old; ck "also after the next update" "$(unit1)" "10.0.0.2 aabbccddeeff old-test-key"
bare; old_defaults > $L/defaults.env.ota_old; echo 'COIN_TIMEOUT="30"' > $G; echo 'INCOME_TOTAL="0"' > $D/income.env; ck "one that never sold: none" "$(unit1)" "- - -"
for x in "10.0.0.3 $MAC1 own" "- - -"; do bare; old_defaults > $L/defaults.env.ota_old; set -- ${x//-/}; printf 'NODEMCU_IP="%s"\nNODEMCU_MAC="%s"\nCOIN_PSK="%s"\n' "$1" "$2" "$3" > $G; echo 'INCOME_TOTAL="9"' > $D/income.env; ck "the owner's own setting is not touched ($x)" "$(unit1)" "$x"; done

sect "adding and changing"
new='title=Coin%20Slot&mac=11:22:33:44:55:66&psk=testkey123&enabled=1'
bare; open_shop; admin nodemcu_edit "id=1&$new"; ck "the first one gets an address" "$(f ok) $(slots)" "true 1:10.0.0.2:$MAC1:on"; ck "and has it after a restart" "$(unit1)" "10.0.0.2 $MAC1 testkey123"
bare; printf 'NODEMCU_MAC="%s"\nNODEMCU_IP=""\nNODEMCU_1_ENABLED="1"\nCOIN_PSK="testkey123"\n' $MAC1 > $G; echo '2|B|10.0.0.2|aabbccddee01|8080|k2|1' > $D/nodemcus_extra.txt; start_hotspot; ck "one without an address (an old mistake) is repaired at the start, with a free one" "$(slots)" "1:10.0.0.3:$MAC1:on 2:10.0.0.2:aabbccddee01:on"; kill -9 $(cat /tmp/hotspot_watchdog.pid)
new_shop; open_shop; admin nodemcu_add "title=Second&mac=aa:bb:cc:dd:ee:02&psk=key2&enabled=1"; admin nodemcu_add "title=Third&mac=aa:bb:cc:dd:ee:03&psk=key3&enabled=1"; ck "two more: different addresses" "$(slots | tr ' ' '\n' | cut -d: -f2 | sort -u | wc -l)" 3
admin nodemcu_add "title=X&mac=aa:bb:cc:dd:ee:03&psk=key3"; ck "the same one twice is refused" "$(f error) $(slots | wc -w)" "mac_in_use 3"; admin nodemcu_add 'title=X&mac=aa:bb:cc:dd:ee:04&psk=k%22%3Breboot%3B%22'; ck "a key with commands in it is refused" "$(f ok) $(slots | wc -w)" "false 3"
admin nodemcu_del id=3; ck "deleting one" "$(slots | tr ' ' '\n' | cut -d: -f1 | tr '\n' ' ')" "1 2 "; admin nodemcu_del id=1; ck "the first one too: the other one works on" "$(slots | grep -o aabbccddee02)" aabbccddee02; for k in 1 2; do admin nodemcu_del id=$k; done; ck "all: none, also after a restart" "$(slots) $(unit1 | cut -d' ' -f1,2)" "none - -"

sect "each coin slot has its own key and its own queue"
new_shop; open_shop; slot; ip addr add 10.0.0.3/32 dev lo; here 10.0.0.3 aa:bb:cc:dd:ee:02; echo '2|Second|10.0.0.3|aabbccddee02|9000|key2|1' > $D/nodemcus_extra.txt; s=00112233445566aa; echo "$A $(now) $(now) 2" > /tmp/coin_sessions/$s
b="sid=$s&amount=5&sig=$(md testkey:$s:5:end)"; post coin_result.sh "$b" 10.0.0.3; ck "the key of another slot is not accepted" "$(f error)" "Bad sig"; post coin_result.sh "sid=$s&amount=5&sig=$(md key2:$s:5:end)" 10.0.0.3; ck "its own is" "$(f minutes) $(online $A) $(income)" "90 90 5"
tap 10.0.0.12; portal 10.0.0.13 "start&nodemcu=01"; ck "slot 1 is busy, also for who writes its number differently" "$(f queued)" true; portal 10.0.0.13 "start&nodemcu=2"; ck "slot 2 has no queue" "$(f queued)" none
python3 -Ic "import sys;s=open('$D/nodemcus_extra.txt').read().replace('|1\n','|0\n');open('$D/nodemcus_extra.txt','w').write(s)"; portal 10.0.0.13 config; ck "one that is switched off is not offered" "$(js 'len(d["nodemcus"])')" 1

sect "the hotspot gets another address: the coin slots are told"
cat > $T/units.py <<'P'
import http.server, hashlib, json, sys, threading, time, urllib.parse as u
def unit(ip, key, portal, fw):
    st = {'p': portal, 'n': ''}
    class R(http.server.BaseHTTPRequestHandler):
        def log_message(s, *a): pass
        def do_GET(s):
            p = u.urlparse(s.path); a = dict(u.parse_qsl(p.query)); o = {}
            if p.path == '/version': o = {'fw': fw, 'portal': st['p']} if fw >= '1.4.1' else {'fw': fw}
            if p.path == '/nonce': st['n'] = 'n%d' % time.time_ns(); o = {'nonce': st['n']}
            if p.path == '/setportal':
                ok = a['token'] == hashlib.md5(('%s:%s:%s:%s:setportal' % (key, st['n'], a['ip'], a['port'])).encode()).hexdigest(); o = {'ok': ok}
                if ok: st['p'] = a['ip'] + ':' + a['port']
                open('/tmp/t/units.log', 'a').write('%s %s %s\n' % (ip, st['p'], ok))
            b = json.dumps(o, separators=(',', ':')).encode(); s.send_response(200); s.send_header('Content-Length', str(len(b))); s.end_headers(); s.wfile.write(b)
    threading.Thread(target=http.server.ThreadingHTTPServer((ip, 9001), R).serve_forever).start()
for x in sys.argv[1:]: unit(*x.split(','))
P
sed -i 's/^NODEMCU_PORT=.*/NODEMCU_PORT="9001"/' $G; echo '2|Second|10.0.0.3|aabbccddee02|9001|key2|1' > $D/nodemcus_extra.txt; shop_reload; F=/tmp/hotspot_nodemcu_portal; : > $T/units.log
python3 -I $T/units.py 10.0.0.2,testkey,10.0.0.1:80,1.4.1 & wait_for '(exec 3<>/dev/tcp/10.0.0.2/9001) 2>/dev/null' 15; shop_set PORTAL_IP 10.0.0.1 PORTAL_PORT 8088; shop_reload; : > $F.flag; sh $H/nodemcu_portal.sh run
ck "the one that is on is corrected" "$(cat $T/units.log)" "10.0.0.2 10.0.0.1:8088 True"; ck "the one that is off is remembered" "$(cut -d' ' -f1 $F.todo)" 2; python3 -I $T/units.py 10.0.0.3,key2,10.0.0.1:80,1.4.1 & wait_for '(exec 3<>/dev/tcp/10.0.0.3/9001) 2>/dev/null' 15; later 20; sh $H/nodemcu_portal.sh run; ck "and corrected when it is back" "$(tail -n 1 $T/units.log) $(ls $F.todo 2>/dev/null)" "10.0.0.3 10.0.0.1:8088 True "
: > $F.flag; sh $H/nodemcu_portal.sh run; ck "who has it already is left alone" "$(grep -c . $T/units.log)" 2
finish
