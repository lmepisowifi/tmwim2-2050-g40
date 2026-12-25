# env.sh - for the *.test.sh files. First line of a test:   . "$(dirname "$0")/../lib/env.sh" || exit 1
# It starts the test again in its own mount, network and process space, so nothing on the machine changes: /tmp, /lmepisowifi and /config are empty
# folders there, /bin/sh is the routers' old busybox shell, "busybox" is the newer one. Last line of a test:   finish
#   REPO    the repository under test        MODEL  pgn or m2        PORTS  4 or 2      NAME  tmwipgn6401v or tmwim2-2050-g40
#   L=/lmepisowifi  D=$L/hotspot_data       OLD    the release before (a tag, empty when there is none)
REPO=$(cd "${REPO:-$(dirname "$0")/../..}" && pwd); export REPO LME_BB=${LME_BB:-$HOME/.cache/lme-tests}
[ -x "$LME_BB/old/busybox" ] && [ -x "$LME_BB/new/busybox" ] || { echo "Run tests/lib/busybox.sh first"; exit 2; }
if [ "$IN_TEST" != 1 ]; then
    [ "$(id -u)" = 0 ] || { echo "Tests need root (they only work in their own space): sudo tests/run.sh"; exit 2; }
    IN_TEST=1 exec unshare -mnpf --mount-proc --kill-child --propagation private bash "$(readlink -f "$0")" "$@"
fi
HERE=$(cd "$(dirname "$0")" && pwd); LIB=$(cd "$HERE/../lib" && pwd); L=/lmepisowifi; D=$L/hotspot_data; pass=0; bad=0
NAME=$(sed -n 's/^OTA_REPO="lmepisowifi\/\([^"]*\)".*/\1/p' "$REPO/defaults.ota.env"); case $NAME in tmwipgn6401v) MODEL=pgn; PORTS=4 ;; *) MODEL=m2; PORTS=2 ;; esac
OLD=${OLD-$(git -C "$REPO" describe --tags --abbrev=0 --match 'v[0-9]*' --exclude "${GITHUB_REF_NAME:-none}" HEAD 2>/dev/null)}
mkdir -p /run/bb /lmepisowifi /config; mount -t tmpfs t /run/bb; cp "$LME_BB/old/busybox" /run/bb/old; cp "$LME_BB/new/busybox" /run/bb/new
mount -t tmpfs t /tmp; mount -t tmpfs t $L; mount -t tmpfs t /config; ip link set lo up
cp /run/bb/old /run/bb/sh; mount --bind /run/bb/sh "$(readlink -f /bin/sh)"
mkdir -p /tmp/b /tmp/sessions; ln -s /run/bb/new /tmp/b/busybox; export PATH=/tmp/b:$PATH; unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY
# stub NAME 'commands' - a stand-in for a program of the router
stub() { printf '#!/bin/bash\n%s\n' "$2" > /tmp/b/$1; chmod 755 /tmp/b/$1; }
# the routers have no command "sync" (only "busybox sync"): a script that calls it gets what it gets there
stub sync 'exit 127'
for x in logger sysconf iwpriv iwconfig diag nv flash dropbear crond boa insmod reboot wlan_apply ebtables; do stub $x "echo \"$x \$*\" >> /tmp/calls; exit 0"; done
# mib: a file per value in /tmp/mib. mib_set KEY VALUE and mib_get KEY from a test. Tables answer in the vendor's two-line form.
stub mib 'mkdir -p /tmp/mib; c=$1; shift; case $c in
get) f=/tmp/mib/$1; if [ -f "$f" ]; then case $1 in *_TBL.*) printf "%s:\n%-18s = %s\n\n" "${1%.*}" "${1##*.}" "$(cat "$f")";; *) echo "$1=$(cat "$f")";; esac; else exit 1; fi;;
set) printf %s "$2" > "/tmp/mib/$1"; echo "mib set $1 $2" >> /tmp/calls; echo "$1=$2";; commit) echo "mib commit" >> /tmp/calls;; esac; exit 0'
mib_set() { mkdir -p /tmp/mib; printf %s "$2" > "/tmp/mib/$1"; }; mib_get() { cat "/tmp/mib/$1" 2>/dev/null; }
ck() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else bad=$((bad+1)); printf '  FAIL %s\n       got  %s\n       want %s\n' "$1" "$2" "$3"; fi; }          # name, got, want
has() { case "$2" in *"$3"*) pass=$((pass+1)) ;; *) bad=$((bad+1)); printf '  FAIL %s\n       no "%s" in: %.600s\n' "$1" "$3" "$2" ;; esac; }               # name, text, part
hasnt() { case "$2" in *"$3"*) bad=$((bad+1)); printf '  FAIL %s\n       "%s" in: %.600s\n' "$1" "$3" "$2" ;; *) pass=$((pass+1)) ;; esac; }
sect() { echo "- $*"; }
finish() { echo "RESULT $pass ok, $bad failed"; [ $bad = 0 ] && [ $pass -gt 0 ]; exit $?; }
# router [REF] - puts the code on the "router": the repository as it is, or a tag of it. Settings are the shipped ones.
router() { rm -rf "${L:?}"/* "$L"/.[a-z]* 2>/dev/null; if [ -n "$1" ]; then git -C "$REPO" archive "$1" | tar -x -C $L; else (cd "$REPO" && tar -cf - --exclude=./.git --exclude=./tests --exclude=./dist .) | tar -xf - -C $L; fi
    chmod +x $L/www2/tool/* $L/*.sh $L/www2/sh/*.sh $L/hotspot/*.sh $L/hotspot/cgi-bin/* $L/www2/cgi-bin/* 2>/dev/null; cp $L/defaults.env $L/globals.env; mkdir -p $D $L/www2/data; }
# login - an admin session. cgi FILE ACTION [BODY] - asks a page's program as the admin: OUT is the answer, HEAD its header. With a BODY it is a POST.
SID=abcdef0123456789; login() { mkdir -p /tmp/sessions; date +%s > /tmp/sessions/$SID; }
cgi() { login; local m=GET; [ $# -lt 3 ] || m=POST; printf '%s' "$3" | HTTP_COOKIE="session=$SID" REMOTE_ADDR=192.168.1.2 QUERY_STRING="action=$2" REQUEST_METHOD=$m CONTENT_LENGTH=$(printf '%s' "$3" | wc -c) \
    sh $L/www2/cgi-bin/$1 > /tmp/answer 2>/tmp/stderr; HEAD=$(tr -d '\r' < /tmp/answer | sed '/^$/q'); OUT=$(tr -d '\r' < /tmp/answer | sed '1,/^$/d'); }
js() { printf '%s' "$OUT" | python3 -Ic "import sys,json;d=json.load(sys.stdin);print($1)" 2>&1 | tail -n 1; }      # js 'd["ok"]' - a value of the last answer
wait_for() { local i; for i in $(seq $((${2:-10} * 10))); do eval "$1" && return 0; sleep .1; done; return 1; }        # condition, seconds
