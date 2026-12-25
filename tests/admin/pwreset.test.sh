# "Forgot password?": the router blinks a code with its lights, and only a browser in the home network that sends it back can set a new password.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/admin.sh"
router; own_dirs; two_networks; mkdir -p /tmp/hw/wlan0 /tmp/hw/wlan1; for x in 0 1; do echo 2 > /tmp/hw/wlan$x/led; done
sed -i 's#/proc/wlan#/tmp/hw/wlan#g; s#/sys/class/leds#/tmp/hw/leds#g' $L/www2/sh/ledcode.sh $L/www2/cgi-bin/pwreset.cgi; printf 'echo "$1" >> /tmp/alerts\n' > $L/www2/sh/notify.sh
# the camera: every pause of the blinking program is written down with the light at that moment, and takes only a moment
rm /tmp/b/busybox; stub busybox 'if [ "$1" = sleep ] && grep -qa ledcode /proc/$PPID/cmdline 2>/dev/null; then echo "$(cat /tmp/hw/wlan0/led)$(cat /tmp/hw/wlan1/led) $2" >> /tmp/seen; exec sleep .03; fi; exec -a busybox /run/bb/new "$@"'
# a long light is the start, then as many short ones as the number says, and a longer dark after each number
read_code() { awk '{ on = $1 == "11"; if (on && $2 > 2) { if (c != "") print c; c = ""; n = 0; go = 1 } else if (go && on) n++; else if (go && $2 > 1.2 && n) { c = c n; n = 0 } }' /tmp/seen | sort -u | tr '\n' ' '; }
sed -i 's/; echo "$1=$2";;/;;/; s/^set) printf %s "$2" >/set) v=${2:0:29}; [ ! -f \/tmp\/cuts ] || v=${v:0:3}; printf %s "$v" >/' /tmp/b/mib; busybox httpd -h $L/www2 -p 8080 -c $L/www2/httpd.conf 2>/dev/null
# q ACTION [BODY] from the home computer. FROM=cust another place, AT= the address that is asked, T= the type of the request, C= the session
q() { OUT=$(ip netns exec ${FROM:-home} curl -s -m 20 ${AS:+--interface $AS} -H "Content-Type: ${T-application/json}" ${C:+-b session=$C} ${2+--data-binary "$2"} "http://${AT:-192.168.1.1}:8080/cgi-bin/pwreset.cgi?action=$1"); }
wait_for 'q info; [ -n "$OUT" ]' 15 || ck "the web server starts" no yes
blinks() { pgrep -f 'sh .*ledcode' | wc -l; }; lights() { echo "$(cat /tmp/hw/wlan0/led)$(cat /tmp/hw/wlan1/led)"; }; pw() { mib_get SUSER_PASSWORD; }; code() { cut -d' ' -f1 /tmp/pwreset/blink 2>/dev/null; }; wrong() { [ "$1" = 11111 ] && echo 22222 || echo 11111; }
new() { rm -rf /tmp/pwreset /tmp/pwreset.* /tmp/alerts /tmp/calls; wait_for '[ $(blinks) = 0 ]' 10; : > /tmp/seen; mib_set SUSER_NAME boss; mib_set SUSER_PASSWORD forgotten; }; start() { q start ''; K=$(js 'd.get("token")'); }

sect "who may"
new; q info; ck "the home network" "$(js 'd["usable"]')" True; FROM=cust AT=10.0.0.1 q info; ck "a hotspot customer is not offered it" "$(js 'd["usable"]')" False; FROM=cust AT=10.0.0.1 q start ''; ck "and refused" "$(js 'd["ok"]')" False; FROM=cust q start ''; ck "also at the router's address in the home network" "$(js 'd["ok"]')" False
for t in text/plain application/x-www-form-urlencoded; do T=$t q start 'a=1'; ck "another website in the owner's browser can't start it ($t)" "$(js 'd["ok"]')" False; done; ck "nothing blinks after all these" "$(ls /tmp/pwreset 2>/dev/null) $(blinks)" " 0"

sect "the whole way"
mkdir -p /tmp/sessions_user; echo x > /tmp/sessions/aa; echo x > /tmp/sessions_user/bb; start; ck "started" "$(js 'd["ok"]')" True; hasnt "the code is not in the answer" "$OUT" "$(code)"
wait_for '[ $(grep -c "^11 3" /tmp/seen) -ge 3 ]' 40; X=$(read_code); X=${X% }; ck "the code can be read from the lights" "$X" "$(code)"; q check "token=$K&code=$X"; ck "the right code: the name is shown" "$(js 'd.get("user")')" boss; ck "the lights are normal again" "$(wait_for '[ $(blinks) = 0 ]' 10; lights)" 22
q set "token=$K&password=N%C3%A9w%26p%2Bw%25%22%27%24x1"; ck "the new password is stored as it was typed" "$(js 'd["ok"]') $(pw) $(grep -c 'mib commit' /tmp/calls)" "True Néw&p+w%\"'\$x1 1"
ck "everybody who was logged in is out" "$(ls /tmp/sessions /tmp/sessions_user | grep -c '^..$')" 0; ck "the owner gets alerts: asked, and done" "$(wait_for '[ "$(wc -l < /tmp/alerts)" = 2 ]' 10; wc -l < /tmp/alerts)" 2; q set "token=$K&password=again1"; ck "it works once" "$(js 'd.get("error")') $([ "$(pw)" != again1 ] && echo kept)" "expired kept"
printf 'username=boss&password=N%%C3%%A9w%%26p%%2Bw%%25%%22%%27%%24x1' > /tmp/body; ck "login with the new password" "$(REQUEST_METHOD=POST CONTENT_LENGTH=$(wc -c < /tmp/body) sh $L/www2/cgi-bin/auth.cgi < /tmp/body | tr -d '\r' | sed -n 's/^Location: //p')" /index.html

sect "wrong codes"
new; start; c=$(code); b=$(wrong $c); q check "token=$K&code=$b"; x=$(js 'd["tries"]'); q check "token=$K&code=$b"; ck "two wrong ones: 2, then 1 try left" "$x $(js 'd["tries"]')" "2 1"; q check "token=$K&code=$c"; ck "then the right one" "$(js 'd["ok"]')" True
new; start; c=$(code); b=$(wrong $c); P=; for i in $(seq 10); do (q check "token=$K&code=$b"; echo "$OUT" > /tmp/g.$i) & P="$P $!"; done; wait $P; ck "10 at the same moment: only 3 are compared" "$(cat /tmp/pwreset.fail | cut -d' ' -f1)" 3; q check "token=$K&code=$c"; ck "after 3 wrong ones the right one is too late" "$(js 'd["error"]') $(pw)" "expired forgotten"
for k in 1 2; do start; b=$(wrong $(code)); for i in 1 2 3; do q check "token=$K&code=$b"; done; done; start; ck "after 9 wrong ones no more codes that day" "$(js 'd["ok"]')" False
new; for i in 1 2 3 4 5; do start; done; ck "five codes in an hour: one blinks" "$(js 'd["ok"]') $(blinks)" "True 1"; start; ck "no sixth one" "$(js 'd["ok"]')" False

sect "order and time"
new; start; q set "token=$K&password=abcd1"; ck "no new password before the code" "$(js 'd["error"]') $(pw)" "expired forgotten"; for t in "" "token=&" "token=00&"; do q check "${t}code=$(code)"; ck "the right code from another browser does not help (${t:-no token})" "$(js 'd["error"]')" expired; done
ip -n home addr add 192.168.1.8/24 dev eth; AS=192.168.1.8 q start ''; ck "a second device at home has to wait" "$(js 'd["ok"]')" False; q cancel token=0; ck "it can't stop the first one" "$(code | wc -c)" 6; q cancel "token=$K"; ck "Cancel: the lights are normal" "$(wait_for '[ $(blinks) = 0 ]' 10; lights)" 22
start; c=$(code); now=$(cut -d. -f1 /proc/uptime); awk -v t=$((now - 1)) '{ $4 = t; print }' /tmp/pwreset/s > /tmp/s2; cp /tmp/s2 /tmp/pwreset/s; q check "token=$K&code=$c"; ck "after its time the right code is refused" "$(js 'd["error"]')" expired; echo "$c $now" > /tmp/pwreset/blink; ck "and the lights stop by themselves" "$(wait_for '[ $(blinks) = 0 ]' 10; lights)" 22

sect "the new password"
new; start; q check "token=$K&code=$(code)"; for p in abc 123456789012345678901234567890 'a%20bcd' 'ab%0Acd' ''; do q set "token=$K&password=$p"; ck "refused, the old one stays: '$p'" "$(js 'd["ok"]') $(pw)" "False forgotten"; done
touch /tmp/cuts; q set "token=$K&password=cutme"; rm /tmp/cuts; ck "one that the router does not store as typed: said so" "$(js 'd["ok"]')" False; q set "token=$K&password=good1"; ck "a good one after that" "$(js 'd["ok"]') $(pw)" "True good1"

sect "the switch in System > Accounts"
new; q cfg_set on=0; ck "it needs the admin" "$(js 'd["ok"]')" False; date +%s > /tmp/sessions/abcd; C=abcd q cfg_set on=0; q info; x=$(js 'd["usable"]'); q start ''; ck "off: not offered, and refused" "$x $(js 'd["ok"]')" "False False"; C=abcd q cfg_set on=1; q info; ck "on again" "$(js 'd["usable"]')" True
rm -r /tmp/hw/wlan0 /tmp/hw/wlan1; q info; ck "a router without a light that can blink: not offered" "$(js 'd["usable"]')" False
finish
