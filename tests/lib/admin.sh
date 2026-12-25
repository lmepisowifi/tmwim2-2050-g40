# admin.sh - for the tests in admin/, after env.sh: the admin pages behind a real web server, and a browser per person
#   web_up                          starts the web server on 127.0.0.1:8080 with the repository's httpd.conf (its two own lines are for its own httpd.c)
#   web WHO PATH [CURL OPTIONS]     a request of the browser WHO (any word; it keeps its cookies). OUT is the answer, CODE its number
#   web_login WHO NAME PASSWORD     logs in there: WENT is where the browser is sent to
#   web_id WHO                      the number of the session in that browser
# (the router's "mib set" says what it did, in front of the answer's header. Browsers read over it, curl stops there: so here it is silent)
W=http://127.0.0.1:8080
web_up() { sed -i 's/; echo "$1=$2";;/;;/' /tmp/b/mib; busybox httpd -h $L/www2 -p 127.0.0.1:8080 -c $L/www2/httpd.conf 2>/dev/null; wait_for 'curl -s -o /dev/null -m 2 $W/login.html' 10 || { echo "  FAIL the web server of the test does not start"; exit 1; }; }
web() { local who=$1 path=$2; shift 2; rm -f /tmp/web.$who; CODE=$(curl -s -m 40 -b /tmp/jar.$who -c /tmp/jar.$who -o /tmp/web.$who -w '%{http_code}' "$@" "$W$path"); OUT=$(cat /tmp/web.$who 2>/dev/null); }
web_login() { WENT=$(curl -s -m 40 -b /tmp/jar.$1 -c /tmp/jar.$1 -o /dev/null -w '%{redirect_url}' --data-urlencode "username=$2" --data-urlencode "password=$3" $W/cgi-bin/auth.cgi); WENT=${WENT#"$W"}; }
web_id() { awk '$6 == "session" { print $7 }' /tmp/jar.$1; }
# err: the reason in the last answer, or True when it says ok
err() { js 'd.get("error") or d["ok"]'; }
# own_dirs: also /run, /var/log, /etc and the kernel's settings are the test's own (the real ones are not changed)
own_dirs() { mkdir -p /tmp/keep; cp /run/bb/* /tmp/keep/; mount -t tmpfs t /run; mkdir /run/bb; cp /tmp/keep/* /run/bb/; rm -r /tmp/keep; mount -t tmpfs t /var/log
    mkdir -p $L/.etc; cp -a /etc/. $L/.etc/; mount --bind $L/.etc /etc; mount --bind /proc/sys /proc/sys; mount -o remount,ro,bind /proc/sys; }
# two_networks: br0 is the home network (192.168.1.1) with a computer (192.168.1.9), br1 the hotspot (10.0.0.1) with a customer (10.0.0.9).
# "ip netns exec home CMD" and "ip netns exec cust CMD" run a command on those two. Needs own_dirs before it.
two_networks() { mkdir -p /run/netns; mount -t sysfs s /sys; local x n b a; for x in home:br0:192.168.1 cust:br1:10.0.0; do IFS=: read -r n b a <<< "$x"; ip netns add $n; ip link add $b type bridge; ip link add v$n type veth peer name eth netns $n
    ip link set v$n master $b up; ip link set $b up; ip addr add $a.1/24 dev $b; ip -n $n addr add $a.9/24 dev eth; ip -n $n link set lo up; ip -n $n link set eth up; ip -n $n route add default via $a.1; done; }
# soon COMMAND SECONDS: says yes when it came true in that time (by the clock, also when the command itself is slow)
soon() { local end=$((SECONDS + ${2:-20})); while ! eval "$1"; do [ $SECONDS -lt $end ] || { echo no; return 1; }; sleep .1; done; echo yes; }
