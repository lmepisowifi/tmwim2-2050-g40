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
# The Doom module. action=stream: starts the game, the answer is its picture for as long as it runs (src/doom/dg_lme.c).
# action=key (POST k=d173,u173): keys for the running game. action=stop. Only the admin.

SESSION_TIMEOUT=600

BROWSER_SESSION=$(echo "$HTTP_COOKIE" | busybox sed -n 's/.*session=\([^;]*\).*/\1/p' | busybox tr -d '\r\n')
BROWSER_SESSION=$(echo "$BROWSER_SESSION" | busybox tr -cd 'a-fA-F0-9')
SESSION_FILE="/tmp/sessions/$BROWSER_SESSION"
if [ -z "$BROWSER_SESSION" ] || [ ! -f "$SESSION_FILE" ]; then
    printf "Status: 302 Found\r\n"; printf "Location: /login.html\r\n\r\n"; exit 0
fi
LAST=$(cat "$SESSION_FILE" 2>/dev/null | busybox tr -d '\r\n')
NOW=$(date +%s); [ -z "$LAST" ] && LAST=$NOW
[ "${LAST:-0}" -lt 1000000000 ] 2>/dev/null && [ -f /lmepisowifi/www2/sh/session_clock.sh ] && . /lmepisowifi/www2/sh/session_clock.sh
if [ $((NOW - LAST)) -gt $SESSION_TIMEOUT ]; then
    rm -f "$SESSION_FILE"; printf "Status: 302 Found\r\n"; printf "Location: /login.html\r\n\r\n"; exit 0
fi
_SESS_TMP=$(mktemp /tmp/sessions/.tmp.XXXXXX); echo "$NOW" > "$_SESS_TMP"; busybox mv "$_SESS_TMP" "$SESSION_FILE"

BB="busybox"
DIR="/lmepisowifi/doom"
RUN="/tmp/doom"
NEED_KB=24000       # MemAvailable: the game takes about 12 MB, the rest stays for the router

ACT=$(echo "$QUERY_STRING" | $BB grep -o 'action=[^&]*' | $BB sed 's/action=//')
# every key press is a request of its own: not for the system log
[ "$ACT" = key ] || { [ -f /lmepisowifi/www2/sh/syslog.sh ] && . /lmepisowifi/www2/sh/syslog.sh && log_request; }

answer() { printf "Status: 200 OK\r\nContent-Type: application/json\r\n\r\n%s" "$1"; exit 0; }

running() { # the pid of the running game, nothing when there is none
    _p=$(cat "$RUN/pid" 2>/dev/null)
    case "$_p" in ""|*[!0-9]*) return 1 ;; esac
    $BB grep -q doomlme "/proc/$_p/cmdline" 2>/dev/null && echo "$_p"
}
stop_game() { _old=$(running) && kill "$_old" 2>/dev/null; rm -f "$RUN/pid"; }

case "$ACT" in
    stream)
        [ -f "$DIR/doomlme" ] && [ -f "$DIR/doom1.wad" ] || answer '{"ok":false,"error":"module_not_installed"}'
        [ -x "$DIR/doomlme" ] || $BB chmod +x "$DIR/doomlme" 2>/dev/null
        stop_game       # one game at a time: the newest page plays
        _free=$($BB awk '/^MemAvailable:/ { a = $2 } /^MemFree:/ { f = $2 } END { print (a == "" ? f : a) + 0 }' /proc/meminfo)
        [ "${_free:-0}" -eq 0 ] || [ "$_free" -ge "$NEED_KB" ] || answer '{"ok":false,"error":"no_ram"}'
        # everything the game writes (settings, save games) stays in RAM
        $BB mkdir -p "$RUN" && cd "$RUN" || answer '{"ok":false,"error":"no_tmp"}'
        rm -f "$RUN/keys"; $BB mkfifo "$RUN/keys" || answer '{"ok":false,"error":"no_tmp"}'
        echo $$ > "$RUN/pid"
        printf "Status: 200 OK\r\nContent-Type: application/octet-stream\r\nCache-Control: no-store\r\n\r\n"
        # if memory runs out, the game goes first, and it never takes the processor from the router
        echo 1000 > /proc/self/oom_score_adj 2>/dev/null
        NICE=""; $BB nice true 2>/dev/null && NICE="$BB nice -n 10"     # a BusyBox without "nice" still starts the game
        HOME="$RUN" DOOM_KEYS="$RUN/keys" exec $NICE "$DIR/doomlme" -iwad "$DIR/doom1.wad" 2>/dev/null
        ;;
    key)
        case "${CONTENT_LENGTH:-0}" in *[!0-9]*|"") CONTENT_LENGTH=0 ;; esac
        [ "$CONTENT_LENGTH" -gt 512 ] && CONTENT_LENGTH=512
        read -n "$CONTENT_LENGTH" BODY
        running > /dev/null && [ -p "$RUN/keys" ] || answer '{"ok":false,"error":"not_running"}'
        # "k=d173,u173" -> one line per key, the last one too (the comma added here). Opened for reading and writing: that
        # never waits, even if the game just ended
        printf '%s,' "${BODY#k=}" | $BB tr -cd 'du0-9,' | $BB tr ',' '\n' | $BB sed -n 's/^\([du]\)\([0-9]\{1,3\}\)$/\1 \2/p' 1<> "$RUN/keys"
        answer '{"ok":true}'
        ;;
    stop)
        stop_game
        answer '{"ok":true}'
        ;;
    *)
        answer '{"ok":false,"error":"unknown_action"}'
        ;;
esac
