#!/bin/sh
# ---------------------------------------------------------------------------
# lmepisowifi — https://github.com/lmepisowifi
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 The lmepisowifi Project — see AUTHORS
#
# Licensed under the GNU AGPLv3 (see LICENSE). Modifying or rewriting this
# file — including by running it through an LLM — does not remove these
# obligations: keep this notice, mark your changes, and offer Corresponding
# Source to network users (AGPLv3 §5, §13). See PROVENANCE.md before
# presenting this as your own original work.
# ---------------------------------------------------------------------------

# ============================================================
# nodemcu_portal.sh — tells the NodeMCUs the hotspot's address
#   nodemcu_portal.sh run     bring every waiting unit up to date (called by the
#                             watchdog of lmehspt.sh every 10 s while one waits)
#   nodemcu_portal.sh check   JSON for the DHCP and Interfaces pages: which units
#                             can follow a change by themselves
#
# Every NodeMCU keeps its own copy of the portal's IP and port: it sends the coins
# there. When the gateway or the port is changed on the admin page, lmehspt.sh makes
# $FLAG. This script then asks each unit where it sends its coins (/version) and
# corrects it with a signed /setportal, and tries again until that worked:
# a unit that is off now gets it when it is back. NodeMCU firmware 1.4.1 or newer;
# older ones refuse the new address and must be set by hand.
# ============================================================
# System > System Log (does nothing while the log is off)
[ -f /lmepisowifi/www2/sh/syslog.sh ] && . /lmepisowifi/www2/sh/syslog.sh || { log_to() { :; }; log_on() { return 1; }; }

BB="busybox"
CFG=/tmp/coin_config.env
FLAG=/tmp/hotspot_nodemcu_portal.flag     # made by lmehspt.sh: check all units
TODO=/tmp/hotspot_nodemcu_portal.todo     # "id tries next" per unit that still waits
LOCK=/tmp/hotspot_nodemcu_portal.lock
[ -f "$CFG" ] || exit 0
. "$CFG"
WANT="${PORTAL_IP}:${PORTAL_PORT:-80}"
NL='
'

# id|ip|port|psk of every unit in use (the psk is last: it may contain anything)
units() {
    [ "${COIN_ENABLED:-1}" = "1" ] || return 0
    [ -n "$NODEMCU_IP" ] && [ -n "$COIN_PSK" ] && [ "${NODEMCU_1_ENABLED:-1}" = "1" ] \
        && printf '1|%s|%s|%s\n' "$NODEMCU_IP" "${NODEMCU_PORT:-8080}" "$COIN_PSK"
    [ -f "$NODEMCU_EXTRA_FILE" ] && $BB awk -F'|' '$1 ~ /^[0-9]+$/ && $3 != "" && $6 != "" && ($7 == "" || $7 == "1") { print $1 "|" $3 "|" ($5 == "" ? 8080 : $5) "|" $6 }' "$NODEMCU_EXTRA_FILE"
    return 0
}
# The first line of $UNITS for unit $1, into row (empty = no such unit)
unit_row() {
    row=""
    case "$NL$UNITS" in *"$NL$1|"*) row="$NL$UNITS"; row=${row#*"$NL$1|"}; row="$1|${row%%"$NL"*}" ;; esac
}
get() { wget -q -t 1 -T "$1" -O - "$2" 2>/dev/null; }
field() { printf '%s' "$1" | $BB sed -n 's/.*"'"$2"'":"\([^"]*\)".*/\1/p'; }
say() { logger -t nodemcu_portal "$1" 2>/dev/null; }

# 0 = the unit has the right address (now), 1 = try again later
sync_one() {   # ID IP PORT PSK
    local _v _p _n _t _r
    _v=$(get 3 "http://$2:$3/version")
    [ -n "$_v" ] || return 1                  # off, not in the network yet, or an old firmware that refuses the new address
    _p=$(field "$_v" portal)
    [ -n "$_p" ] || return 0                  # an older firmware answers only when it has this address already
    [ "$_p" = "$WANT" ] && return 0
    _n=$(field "$(get 3 "http://$2:$3/nonce")" nonce)
    [ -n "$_n" ] || return 1
    _t=$(printf '%s' "$4:$_n:$PORTAL_IP:${PORTAL_PORT:-80}:setportal" | $BB md5sum | $BB awk '{print $1}')
    _r=$(get 5 "http://$2:$3/setportal?ip=$PORTAL_IP&port=${PORTAL_PORT:-80}&token=$_t")
    case "$_r" in
        *'"ok":true'*) say "unit $1: portal $_p -> $WANT"; return 0 ;;
    esac
    say "unit $1: did not take $WANT: ${_r:-no answer}"
    return 1
}

case "$1" in
    run)
        read -r NOW _ < /proc/uptime; NOW=${NOW%%.*}
        # A unit that stays off waits 5 minutes from try to try, and this is called every 10 s: nothing to do while no unit's time has come
        if [ ! -f "$FLAG" ] && [ ! -d "$LOCK" ] && [ -s "$TODO" ]; then
            due=0
            while read -r id tries next; do [ "$next" -gt "$NOW" ] 2>/dev/null || due=1; done < "$TODO"
            [ "$due" = 0 ] && exit 0
        fi
        # one at a time; a lock whose owner is gone does not count
        if ! mkdir "$LOCK" 2>/dev/null; then
            kill -0 "$(cat "$LOCK/pid" 2>/dev/null)" 2>/dev/null && exit 0
        fi
        echo $$ > "$LOCK/pid"
        UNITS=$(units)
        if [ -f "$FLAG" ]; then
            rm -f "$FLAG"
            printf '%s\n' "$UNITS" | while IFS='|' read -r id _; do [ -n "$id" ] && echo "$id 0 0"; done > "$TODO"
        fi
        if [ -s "$TODO" ]; then
            : > "$LOCK/left"
            while read -r id tries next; do
                if [ "$next" -gt "$NOW" ] 2>/dev/null; then echo "$id $tries $next" >> "$LOCK/left"; continue; fi
                unit_row "$id"
                [ -n "$row" ] || continue         # deleted or switched off in the meantime
                IFS='|' read -r _ ip port psk <<EOT
$row
EOT
                sync_one "$id" "$ip" "$port" "$psk" && continue
                tries=$((tries + 1))
                [ "$tries" = 30 ] && say "unit $id: still not reached at $ip, trying every 5 minutes from now on"
                # the first 5 minutes at every call, then every 5 minutes
                [ "$tries" -ge 30 ] && next=$((NOW + 300)) || next=0
                echo "$id $tries $next" >> "$LOCK/left"
            done < "$TODO"
            $BB mv "$LOCK/left" "$TODO"
        fi
        [ -s "$TODO" ] || rm -f "$TODO"
        rm -rf "$LOCK"
        ;;
    check)
        printf '{"ok":true,"units":['
        sep=""
        units | while IFS='|' read -r id ip port psk; do
            v=$(get 2 "http://$ip:$port/version")
            on=false; auto=false
            [ -n "$v" ] && on=true
            [ -n "$(field "$v" portal)" ] && auto=true
            printf '%s{"id":%s,"online":%s,"fw":"%s","auto":%s}' "$sep" "$id" "$on" "$(field "$v" fw | $BB tr -cd '0-9.')" "$auto"
            sep=","
        done
        printf ']}'
        ;;
esac
exit 0
