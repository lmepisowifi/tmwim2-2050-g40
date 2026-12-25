#!/bin/bash
# The module Access Points (TR-069): its own Go tests (both data models), and the server on a "router" with real packets: the home network and the
# access points of the list reach it, customers and the internet do not. Settings go through the page's program to simulated access points.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/admin.sh"
type go > /dev/null 2>&1 || { echo "  FAIL the Go compiler is not there"; exit 1; }
export GOCACHE=${GOCACHE:-$HOME/.cache/go-build} GOTOOLCHAIN=local GOFLAGS=-buildvcs=false
sect "the program"
(cd "$REPO/src/acs" && go vet ./... && go test -count=1 ./...) > /tmp/go.log 2>&1; ck "go test" "$?" 0; grep -E '^ *--- FAIL|_test.go:' /tmp/go.log | head -n 10
ck "it can be built for the router" "$(cd "$REPO/src/acs" && GOOS=linux GOARCH=mips GOMIPS=softfloat CGO_ENABLED=0 go build -trimpath -ldflags='-s -w' -o /tmp/acsd.mips . 2>&1; [ "$(wc -c < /tmp/acsd.mips)" -lt 9500000 ] && echo yes)" yes
router; own_dirs; two_networks; A=$L/acs; (cd "$REPO/src/acs" && CGO_ENABLED=0 go build -o $A/acsd . && go build -o /tmp/cpesim ./cmd/cpesim) || { echo "  FAIL build"; exit 1; }
iptables -P INPUT ACCEPT; export ACS_TICK=1; C="sh $A/acs_ctl.sh"; printf 'HOTSPOT_BR="br1"\nPORTAL_IP="10.0.0.1"\n' > /tmp/coin_config.env
ip -n cust link set eth address 02:00:00:00:00:99; ip netns add isp; ip link add wan type veth peer name eth netns isp; ip addr add 198.51.100.1/24 dev wan; ip link set wan up; ip -n isp addr add 198.51.100.9/24 dev eth; ip -n isp link set eth up
door() { ip netns exec $1 curl -s -m 1 http://$2:7557/ 2>/dev/null || echo closed; }; api() { cgi acs.cgi "api&m=$1&p=$2${4:+&q=$4}" ${3+"$3"}; }; pid() { cat /tmp/acs/acsd.pid 2>/dev/null; }

sect "off, and on"
cgi acs.cgi status; ck "off as installed" "$(js 'd["enabled"], d["running"], d["allow"]') $(door home 192.168.1.1)" "False False [] closed"
$C boot; ck "a restart of the router does not start it" "$(pid)" ""; api GET devices; ck "the page is told" "$(js 'd["error"]')" not_running
ACS_ROOM=999999999 cgi acs.cgi set_enabled enabled=1; ck "too little memory: not started, and it stays off" "$(js 'd["ok"], d["error"]') $(cat /config/acs/enabled) $(iptables -S | grep -c ACS_IN)" "False memory 0 0"
HTTP_COOKIE=session=$SID REQUEST_METHOD=GET QUERY_STRING=action=set_enabled sh $L/www2/cgi-bin/acs.cgi > /tmp/o; ck "a link cannot switch it on" "$(tail -n 1 /tmp/o)" '{"ok":false,"error":"post_only"}'
cgi acs.cgi set_enabled enabled=1; ck "on" "$(js 'd["ok"]')" True; cgi acs.cgi status; ck "it runs, and says where" "$(js 'd["enabled"], d["running"], d["port"], d["lan_ip"], d["hotspot_ip"]')" "True True 7557 192.168.1.1 10.0.0.1"
ck "it uses less than 20 MB of memory" "$(js '0 < d["mem_kb"] < 20000')" True; ck "when memory gets short it goes first" "$(cat /proc/$(pid)/oom_score_adj)" 800

sect "who can reach it"
ck "the home network" "$(door home 192.168.1.1)" "TR-069 ACS"; ck "a customer of the hotspot" "$(door cust 10.0.0.1)" closed; ck "a customer at the address of the home network" "$(door cust 192.168.1.1)" closed; ck "the internet" "$(door isp 198.51.100.1)" closed
ck "the page's own port, from outside" "$(ip netns exec home curl -s -m 1 http://192.168.1.1:7558/healthz || echo closed)" closed; ck "and on the router without its token" "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:7558/api/config)" 403
cgi acs.cgi allow_add "mac=02%3A00%3A00%3A00%3A00%3A99&name=Terrace%20%22A%22%20%26%20bar"; cgi acs.cgi status; ck "an access point is allowed on the hotspot" "$(js 'd["allow"]')" "[{'mac': '02:00:00:00:00:99', 'name': 'Terrace \"A\" & bar'}]"; ck "it gets in" "$(door cust 10.0.0.1)" "TR-069 ACS"
for x in "02:00:00:00:00" "02:00:00:00:00:99;reboot" "" "zz:00:00:00:00:99"; do cgi acs.cgi allow_add "mac=$x&name=x"; ck "no MAC address: '$x'" "$(js 'd["error"]')" mac; done
iptables -F; iptables -X; ck "the stock firmware empties the firewall: the internet is shut out again within seconds" "$(soon '[ "$(door isp 198.51.100.1)" = closed ] && [ "$(door cust 10.0.0.1)" = "TR-069 ACS" ]' 15)" yes
cgi acs.cgi allow_del "mac=02%3A00%3A00%3A00%3A00%3A99"; ck "taken off the list" "$(door cust 10.0.0.1)" closed; cgi acs.cgi allow_add "mac=02-00-00-00-00-99&name=Terrace"; ck "also written with -" "$(door cust 10.0.0.1)" "TR-069 ACS"

sect "access points"
api GET config; P=$(js 'd["cpePass"]'); ck "the login for the access points is made by itself" "$(js 'd["cpeUser"], len(d["cpePass"])')" "acs 16"
sim() { ip netns exec $1 /tmp/cpesim -acs http://$2:7557/acs -pass "$3" -serial $4 -cr-listen $5:7547 -interval 300s $6 > /tmp/sim.$4 2>&1 & }
sim home 192.168.1.1 "$P" S098 192.168.1.9; sim cust 10.0.0.1 "$P" S181 10.0.0.9 -tr181; sim home 192.168.1.1 wrong SBAD 192.168.1.9:1
known() { api GET devices; js 'sorted((x["serial"], x["ip"], x["mac"][:5], x["discovered"], x["crPassSet"], x["pending"] + x["running"]) for x in d)'; }
ck "both kinds connect and are set up, one with a wrong password does not" "$(soon '[ "$(known | grep -o "True, True, 0" | wc -l)" = 2 ]' 25) $(known | grep -c SBAD)" "yes 0"
D1=00E04C-AP-1-S098; D2=00E04C-AP-1-S181; api GET devices/$D2; ck "the MAC of the one on the hotspot, for its name" "$(js 'd["mac"]')" 02:00:00:00:00:99
ids() { js '[f["name"] for i in d["instances"] for f in i["fields"] if f.get("role") == "'$1'"]['${2:-0}']'; }; vals() { api GET devices/$1/view/$2; js '[f["value"] for i in d["instances"] for f in i["fields"] if f.get("role") == "'$3'"]'; }
for d in $D1 $D2; do api GET devices/$d/view/wifi; n=$(ids ssid 1); api POST devices/$d/set "{\"params\":{\"$n\":\"Aling Nena's <WiFi> & 100% \\\"ok\\\"\"},\"connect\":true}"; ck "$d is called at once" "$(js 'd["connect"]')" sent
    ck "$d: the name arrives as typed" "$(soon "vals $d wifi ssid | grep -q 'Nena'" 10) $(api GET devices/$d/tasks; js 'd[0]["state"]') $(api GET devices/$d/view/wifi; js '[f["value"] for f in d["instances"][1]["fields"] if f.get("role") == "ssid"][0]')" "yes done Aling Nena's <WiFi> & 100% \"ok\""; done
api GET devices/$D1/params "" ssid; ck "search" "$(js 'len(d["params"]) > 3 and all("ssid" in (p["name"] + p["value"]).lower() for p in d["params"])')" True
for x in "../../healthz" "devices/x y" "" "a&m=GET"; do cgi acs.cgi "api&m=GET&p=$x"; ck "path '$x'" "$(js 'd["error"]' | cut -c1-20)" "$([ "$x" = "a&m=GET" ] && echo 'no such endpoint' || echo bad_request)"; done
printf 'x' | HTTP_COOKIE=session=0000 QUERY_STRING='action=api&m=GET&p=config' sh $L/www2/cgi-bin/acs.cgi > /tmp/o 2>&1; ck "without a login: nothing" "$(grep -c 302 /tmp/o) $(grep -c cpePass /tmp/o)" "1 0"

sect "it stays there"
sleep 6; m=$(find /config/acs/devices -type f | xargs cat | md5sum); touch -d @1 /config/acs/devices/*; kill -9 $(pid); ck "when it dies it is started again" "$(soon 'p=$(pid); [ -n "$p" ] && [ -d /proc/$p ] && [ "$(door home 192.168.1.1)" = "TR-069 ACS" ]' 15)" yes
api GET devices; ck "it still knows both" "$(js 'sorted((x["serial"], x["ago"], x["crPassSet"]) for x in d)')" "[('S098', -1, True), ('S181', -1, True)]"; ck "no name of a WiFi and no report is written to the flash" "$(cat /config/acs/devices/* | grep -c 'Nena\|"lastInform":[1-9]') $(find /config/acs/devices -type f -newermt @2 | wc -l)" "0 0"
$C postinstall; ck "after an update of the module it runs" "$(door home 192.168.1.1)" "TR-069 ACS"; $C stop; ck "stop: no program, no rule" "$(pgrep -f $A/acs | wc -l) $(iptables -S | grep -c 'ACS_IN\|7557')" "0 0"; $C boot; ck "a restart of the router starts it" "$(door home 192.168.1.1)" "TR-069 ACS"
mkdir -p $L/modules; echo installed > $L/modules/acs.state; ck "the module manager" "$(sh $L/module_ctl.sh status acs local | grep -c '"id":"acs","name":"Access Points (TR-069)","installed":true')" 1
sh $L/module_ctl.sh uninstall acs > /tmp/o; ck "removed: files, program and rule are gone, the logins of the access points stay" "$(cat /tmp/o) $(ls -d $A $L/www2/acs.html $L/www2/cgi-bin/acs.cgi 2>/dev/null) $(iptables -S | grep -c ACS_IN) $(ls /config/acs/devices | wc -l) $(pgrep -f acsd | wc -l)" '{"ok":true}  0 2 0'
pkill cpesim; finish
