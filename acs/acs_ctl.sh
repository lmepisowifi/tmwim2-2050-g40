#!/bin/sh
# ---------------------------------------------------------------------------
# lmepisowifi — https://github.com/lmepisowifi/tmwim2-2050-g40
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 The lmepisowifi Project — see AUTHORS
#
# Licensed under the GNU AGPLv3 (see LICENSE). Modifying or rewriting this
# file — including by running it through an LLM — does not remove these
# obligations: keep this notice, mark your changes, and offer Corresponding
# Source to network users (AGPLv3 §5, §13). See PROVENANCE.md before
# presenting this as your own original work.
# ---------------------------------------------------------------------------
# acs_ctl.sh - starts and guards the TR-069 server of the module "Access Points" (acsd, source in src/acs), and its firewall rule.
#
#   acs_ctl.sh boot | start | stop | status | set-enabled 0|1 | allow-add MAC NAME | allow-del MAC | postinstall | preuninstall
#
# Two ports. 7557: the access points connect to it, with the user and password that the page shows. The rule in the chain ACS_IN lets in the home
# network and, from the hotspot, only the MAC addresses of the list; nobody from the internet. 7558: only on the router itself (127.0.0.1), for
# acs.cgi. Settings and what is known of the access points are in /config/acs, so they stay when the module is removed.
BB="busybox"
[ -f /lmepisowifi/www2/sh/syslog.sh ] && . /lmepisowifi/www2/sh/syslog.sh || log_to() { :; }
BIN=/lmepisowifi/acs/acsd; SELF=/lmepisowifi/acs/acs_ctl.sh; CFG=/config/acs; RUN=/tmp/acs; LOG=/tmp/acs.log; PORT=7557; API=7558
umask 077; mkdir -p "$CFG" "$RUN" 2>/dev/null

esc() { printf '%s' "$1" | $BB tr -d '\000-\037' | $BB sed 's/\\/\\\\/g; s/"/\\"/g'; }
enabled() { [ "$($BB cat "$CFG/enabled" 2>/dev/null)" = 1 ]; }
alive() { local p; p=$($BB cat "$RUN/$1.pid" 2>/dev/null); [ -n "$p" ] && [ -d "/proc/$p" ] && $BB tr '\000' ' ' < "/proc/$p/cmdline" 2>/dev/null | $BB grep -q "$2"; }
hs() { $BB sed -n "s/^$1=\"\\(.*\\)\"\$/\\1/p" /tmp/coin_config.env 2>/dev/null | $BB tail -n 1; }
hs_br() { local b; b=$(hs HOTSPOT_BR); echo "${b:-br1}"; }
addr() { ip -f inet addr show dev "$1" 2>/dev/null | $BB sed -n 's/^ *inet \([0-9.]*\).*/\1/p' | $BB head -n 1; }

# ── firewall ──────────────────────────────────────────────────────────────────
macs() { $BB sed -n 's/^\([0-9a-f][0-9a-f]:[0-9a-f:]*\) .*/\1/p' "$CFG/allow.txt" 2>/dev/null; }
fw_off() {
    while iptables -D INPUT -p tcp --dport $PORT -j ACS_IN 2>/dev/null; do :; done
    iptables -F ACS_IN 2>/dev/null; iptables -X ACS_IN 2>/dev/null
}
fw_on() {
    local m
    # first the closed door, then who may come in
    iptables -N ACS_IN 2>/dev/null; iptables -F ACS_IN; iptables -A ACS_IN -j DROP
    iptables -D INPUT -p tcp --dport $PORT -j ACS_IN 2>/dev/null; iptables -I INPUT 1 -p tcp --dport $PORT -j ACS_IN
    for m in $(macs); do iptables -I ACS_IN 1 -i "$(hs_br)" -m mac --mac-source "$m" -j ACCEPT; done
    iptables -I ACS_IN 1 -i br0 -j ACCEPT
}
# The stock firmware empties the tables now and then
fw_ok() {
    iptables -S INPUT 2>/dev/null | $BB grep -q -- "--dport $PORT -j ACS_IN" || return 1
    [ "$(iptables -S ACS_IN 2>/dev/null | $BB grep -c '^-A')" = $(($(macs | $BB grep -c .) + 2)) ]
}

# ── the server ────────────────────────────────────────────────────────────────
# free memory in kB: what the kernel calls available, or, where it has no such line, free
room() { $BB awk '/^MemAvailable:/ { a = $2 } /^MemFree:/ { f = $2 } END { print (a == "" ? f : a) + 0 }' /proc/meminfo; }
# in a session of its own, so that it outlives the page's request. exec: $! is the pid of the program
apart() { if type setsid > /dev/null 2>&1; then exec setsid "$@"; elif $BB setsid true 2>/dev/null; then exec $BB setsid "$@"; else exec "$@"; fi; }
run() {
    alive acsd acsd && return 0
    [ -x "$BIN" ] || chmod 755 "$BIN" 2>/dev/null
    if [ "$(room)" -lt "${ACS_ROOM:-20000}" ]; then echo memory > "$RUN/error"; log_to acs err "not started: only $(room) kB of memory are free"; return 1; fi
    [ -s "$RUN/token" ] || $BB head -c 32 /dev/urandom | $BB md5sum | $BB cut -c1-32 > "$RUN/token"
    # Small in memory: the collector runs early. And if memory gets short all the same, this goes first and not the hotspot.
    export GOGC=20 GOMEMLIMIT=12MiB GOMAXPROCS=1 ACS_TOKEN="$($BB cat "$RUN/token")" ACS_CWMP_LISTEN=0.0.0.0:$PORT ACS_API_LISTEN=127.0.0.1:$API ACS_DATA="$CFG"
    apart "$BIN" >> "$LOG" 2>&1 < /dev/null &
    echo $! > "$RUN/acsd.pid"; { echo 800 > "/proc/$!/oom_score_adj"; } 2>/dev/null
    sleep 1
    if alive acsd acsd; then rm -f "${RUN:?}/error"; return 0; fi
    echo start > "$RUN/error"; log_to acs err "the server did not start: $($BB tail -n 1 "$LOG" 2>/dev/null)"; return 1
}
end() { # PIDFILE NAME: ends it, by force after 6 seconds (it saves first)
    local p n=0
    if alive "$1" "$2"; then
        p=$($BB cat "$RUN/$1.pid"); kill "$p" 2>/dev/null
        while [ -d "/proc/$p" ] && [ $n -lt 6 ]; do sleep 1; n=$((n + 1)); done
        kill -9 "$p" 2>/dev/null
    fi
    rm -f "${RUN:?}/${1:?}.pid"
}
start() {
    local r
    fw_on; run; r=$?
    if ! alive watch acs_ctl; then apart sh "$SELF" watch > /dev/null 2>&1 < /dev/null & echo $! > "$RUN/watch.pid"; fi
    return $r
}
stop() { end watch acs_ctl; end acsd acsd; fw_off; rm -f "${RUN:?}/error"; }
# every 20 seconds: the rule is there, the server runs (tried again later and later), its log stays small
watch() {
    local wait=1 left=0
    while sleep "${ACS_TICK:-20}"; do
        enabled || exit 0
        fw_ok || fw_on
        if alive acsd acsd; then wait=1; left=0
        elif [ $left -gt 0 ]; then left=$((left - 1))
        else log_to acs warning "the server had stopped, starting it again"; run; [ $wait -lt 90 ] && wait=$((wait * 3)); left=$wait; fi
        if [ "$($BB cat "$LOG" 2>/dev/null | $BB wc -c)" -gt 60000 ]; then $BB tail -n 100 "$LOG" > "$LOG.n"; $BB cat "$LOG.n" > "$LOG"; rm -f "${LOG:?}.n"; fi
    done
}

status() {
    local run=false kb=0 p a e m n s="" list=""
    if alive acsd acsd; then run=true; p=$($BB cat "$RUN/acsd.pid"); kb=$($BB awk '/^VmRSS:/ { print $2 }' "/proc/$p/status"); fi
    e=$($BB cat "$RUN/error" 2>/dev/null)
    [ -f "$CFG/allow.txt" ] && while read -r m n; do [ -z "$m" ] || { list="$list$s{\"mac\":\"$(esc "$m")\",\"name\":\"$(esc "$n")\"}"; s=,; }; done < "$CFG/allow.txt"
    a=$(hs PORTAL_IP); [ -d "/sys/class/net/$(hs_br)" ] || a=""
    printf '{"ok":true,"enabled":%s,"running":%s,"mem_kb":%s,"error":"%s","port":%s,"lan_ip":"%s","hotspot_ip":"%s","allow":[%s]}\n' \
        "$(enabled && echo true || echo false)" $run "${kb:-0}" "$(esc "$e")" $PORT "$(addr br0)" "$(esc "$a")" "$list"
}
mac_ok() { MAC=$(printf '%s' "$1" | $BB tr 'A-F-' 'a-f:'); printf '%s\n' "$MAC" | $BB grep -qE '^([0-9a-f]{2}:){5}[0-9a-f]{2}$'; }
save_list() { $BB mv "$CFG/allow.n" "$CFG/allow.txt"; $BB sync 2>/dev/null; ! enabled || fw_on; echo '{"ok":true}'; }

case "$1" in
    boot) enabled && start ;;
    start) start ;;
    stop) stop ;;
    watch) watch ;;
    status) status ;;
    set-enabled)
        if [ "$2" = 1 ]; then
            echo 1 > "$CFG/enabled"; $BB sync 2>/dev/null
            if start; then echo '{"ok":true}'
            else e=$($BB cat "$RUN/error" 2>/dev/null); echo 0 > "$CFG/enabled"; stop; echo "{\"ok\":false,\"error\":\"$(esc "$e")\"}"; fi
        else echo 0 > "$CFG/enabled"; $BB sync 2>/dev/null; stop; echo '{"ok":true}'; fi ;;
    allow-add)
        mac_ok "$2" || { echo '{"ok":false,"error":"mac"}'; exit 1; }
        [ "$(macs | $BB grep -c .)" -lt 40 ] || { echo '{"ok":false,"error":"full"}'; exit 1; }
        { $BB grep -v "^$MAC " "$CFG/allow.txt" 2>/dev/null; printf '%s %s\n' "$MAC" "$(printf '%s' "$3" | $BB tr -d '\000-\037' | $BB cut -c1-60)"; } > "$CFG/allow.n"; save_list ;;
    allow-del) mac_ok "$2" || { echo '{"ok":false,"error":"mac"}'; exit 1; }; $BB grep -v "^$MAC " "$CFG/allow.txt" > "$CFG/allow.n" 2>/dev/null; save_list ;;
    postinstall) chmod 755 "$BIN" "$SELF"; ! enabled || { stop; start; } ;;
    preuninstall) stop ;;
    *) echo "usage: $0 boot|start|stop|status|set-enabled 0|1|allow-add MAC NAME|allow-del MAC|postinstall|preuninstall" >&2; exit 2 ;;
esac
