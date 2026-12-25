#!/bin/bash
# The portal over real HTTP: the page and what it asks, "Your Own Page" (upload, on and off, after an update), and that customers can reach nothing else.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/hotspot.sh"
new_shop; shop_set PORTAL_PORT 80; start_hotspot; login; U=http://10.0.0.1; W=http://127.0.0.1:8080/cgi-bin/hotspot.cgi; 
pages() { (exec 3<>/dev/tcp/127.0.0.1/8080) 2>/dev/null || { (cd /; busybox httpd -f -p 127.0.0.1:8080 -h $L/www2 > /dev/null 2>&1 &); wait_for '(exec 3<>/dev/tcp/127.0.0.1/8080) 2>/dev/null' 15; }; }; pages
 get() { curl -s --max-time 20 "$U/$1"; }; a() { local q=$1; shift; curl -s --max-time 30 -b session=$SID "$@" "$W?action=$q"; }; same() { cmp -s "$1" "$2" && echo same; }
to() { curl -s -o /dev/null -w '%{http_code} %{redirect_url}' $U/cgi-bin/redirect.sh | sed 's/?.*//; s/:80\//\//'; }; put() { a "own_put&name=$1" -H 'Content-Type: application/octet-stream' --data-binary "@$2"; }; P=$D/custom_portal

sect "the built-in page"
get index.html > $T/o; ck "the page" "$(same $T/o $H/index.html)" same; ck "anything else leads to it" "$(to)" "302 $U/index.html"; OUT=$(get cgi-bin/portal_config.sh); ck "its settings" "$(js 'd["currency"], d.get("custom")')" "₱ None"; OUT=$(get "cgi-bin/coin.sh?action=config"); ck "the rates" "$(f enabled) $(f rates)" "true 5:90:0 10:210:0"
OUT=$(get "cgi-bin/coin.sh?action=config"); hasnt "the key of the coin slot is not given to customers" "$OUT" $KEY; for x in ../hotspot_data/users.txt ../globals.env %2e%2e/globals.env hotspot_data/users.txt custom/../../globals.env; do ck "'$x' cannot be read" "$(curl -s --path-as-is $U/$x | grep -c 'COIN_\|paused')" 0; done

sect "Your Own Page"
ck "nothing uploaded: cannot be switched on" "$(a own_set\&on=1 -X POST -d '')" '{"ok":false,"error":"no_page"}'
head -c 300000 /dev/urandom > $T/r.png; { cat $H/index.html; echo "<!-- mine -->"; } > $T/my.html; put index.html $T/my.html > /dev/null; put logo-1.png $T/r.png > /dev/null; ck "a page and a picture arrive as they were" "$(same $T/my.html $P/index.html) $(same $T/r.png $P/logo-1.png)" "same same"
OUT=$(a own_info); ck "listed" "$(js '" ".join(sorted(x["name"] for x in d["files"])), d["on"]')" "index.html logo-1.png False"; ck "not on yet: customers get the built-in page" "$(to)" "302 $U/index.html"
a own_set\&on=1 -X POST -d '' > /dev/null; ck "on" "$(to)" "302 $U/custom/index.html"; get custom/index.html > $T/o; get custom/logo-1.png > $T/o2; ck "customers get both files" "$(same $T/o $T/my.html) $(same $T/o2 $T/r.png)" "same same"; OUT=$(get cgi-bin/portal_config.sh); ck "the built-in page knows" "$(f custom)" true
rm $H/custom; ck "an update replaced the hotspot's files: the built-in page, no endless loop" "$(to)" "302 $U/index.html"; lib cleanup_old_hotspot; wait_for '! pgrep -f "httpd -p 10.0.0.1:80 "' 5; start_hotspot; pages; ck "the next start of the hotspot brings the own page back" "$(to)" "302 $U/custom/index.html"
printf 'POST /cgi-bin/hotspot.cgi?action=own_put&name=index.html HTTP/1.0\r\nCookie: session=%s\r\nContent-Length: 5000\r\n\r\nabc' $SID > $T/cut; timeout 10 python3 -Ic "import socket;s=socket.create_connection(('127.0.0.1',8080));s.sendall(open('$T/cut','rb').read());s.shutdown(1);s.recv(9999)"; wait_for '! ls -A $P | grep -q "^\.up"' 10; ck "an upload that was cut off changes nothing" "$(same $T/my.html $P/index.html) $(ls -A $P | wc -l)" "same 2"

sect "refused"
echo x > $T/x; for n in ../x.html .htaccess a%2fb.png x/y.png '' x.sh x.cgi; do OUT=$(put "$n" $T/x); ck "the name '$n'" "$(f ok) $(ls -A $P | wc -l)" "false 2"; done; head -c 4194305 /dev/zero > $T/big; OUT=$(put big.mp3 $T/big); ck "more than 4 MB" "$(f error) $(ls $P | wc -l)" "too_large 2"
curl -s -d x "$W?action=own_put&name=z.html" > /dev/null; ck "without a login" "$(ls $P | wc -l)" 2; a own_set\&on=0 > /dev/null; a own_del\&name=index.html > /dev/null; ck "a link cannot switch it off or delete it" "$(to)" "302 $U/custom/index.html"; OUT=$(a own_get\&name=..%2fusers.txt); ck "other files cannot be downloaded" "$(f ok)" false
a own_del\&name=index.html -X POST -d '' > /dev/null; ck "the page is deleted: the built-in one again" "$(to)" "302 $U/index.html"
finish
