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

# syslog_ctl.sh start|stop|restart|boot|clear|kernel - the vendor's log daemon with the vendor's own settings, as its boa does it (startLog and stopLog):
# MIB SYSLOG (on/off), MAXLOGLEN (bytes), SYSLOG_LOG_LEVEL, SYSLOG_MODE (1 local, 2 to a server, 3 both), SYSLOG_LOOP_FILES. So both web interfaces
# show the same, and the vendor's start-up starts it at boot. slogd writes /var/log/messages and, when that has reached the size, moves it to
# messages.old: twice the size at most, in RAM. With -w it also keeps the last 500 lines in /var/run/syslogd.txt, which the vendor page shows
# and which comes back after a normal restart.
. /lmepisowifi/www2/sh/syslog.sh
BB=busybox

mibv() { mib get "$1" 2>/dev/null | $BB sed -n "s/^$1[[:space:]]*=[[:space:]]*//p" | $BB head -n 1 | $BB tr -d '\r\n '; }
num() { case "$1" in ''|*[!0-9]*) echo "$2" ;; *) echo "$1" ;; esac; }
pid_of() {   # NAME: the process with that name (the pid file can be left over from a crash)
    local d n
    for d in /proc/[0-9]*; do
        n=""; read -r n 2>/dev/null < "$d/comm"
        # one that has ended but is still listed (a zombie) has no command line
        [ "$n" = "$1" ] && $BB grep -q . "$d/cmdline" 2>/dev/null && { echo "${d#/proc/}"; return 0; }
    done
    # klogd is busybox under another name; an old kernel has no comm
    for d in /proc/[0-9]*; do
        n=$($BB tr '\000' ' ' 2>/dev/null < "$d/cmdline"); n=${n%% *}
        [ "${n##*/}" = "$1" ] && { echo "${d#/proc/}"; return 0; }
    done
    return 1
}
end() {   # NAME: ask it to stop, wait for it, then insist
    local p i=0
    p=$(pid_of "$1") || return 0
    kill "$p" 2>/dev/null
    while [ -d "/proc/$p" ] && [ "$i" -lt 20 ]; do $BB sleep 0.1 2>/dev/null || sleep 1; i=$((i + 1)); done
    [ ! -d "/proc/$p" ] || kill -9 "$p" 2>/dev/null
}
# Messages of the kernel (link up/down, WiFi driver): the vendor does not collect them; klogd does, when the admin left "kernel" in
kernel() {
    if [ "$(mibv SYSLOG)" = 1 ] && log_on kernel; then
        pid_of klogd >/dev/null || ( klogd >/dev/null 2>&1 </dev/null & )
    else
        end klogd
    fi
}
start() {
    [ "$(mibv SYSLOG)" = 1 ] || return 0
    local mode ip port files i=0
    $BB mkdir -p /var/log
    mode=$(num "$(mibv SYSLOG_MODE)" 1); files=$(num "$(mibv SYSLOG_LOOP_FILES)" 0)
    set -- -s "$(num "$(mibv MAXLOGLEN)" 16384)" -l "$(num "$(mibv SYSLOG_LOG_LEVEL)" 5)" -w
    [ $((mode & 2)) = 0 ] || [ $((mode & 1)) != 0 ] && set -- "$@" -L
    if [ $((mode & 2)) != 0 ]; then
        ip=$(mibv SYSLOG_SERVER_IP); port=$(num "$(mibv SYSLOG_SERVER_PORT)" 514)
        case "$ip" in ''|0.0.0.0|*[!0-9.]*) ;; *) set -- "$@" -R "$ip:$port" ;; esac
    fi
    [ "$files" = 0 ] || set -- "$@" -f "$files"
    /bin/slogd "$@" >/dev/null 2>&1 </dev/null
    while [ ! -e "$SYSLOG_PID" ] && [ "$i" -lt 20 ]; do $BB sleep 0.1 2>/dev/null || sleep 1; i=$((i + 1)); done
    kernel
    [ -e "$SYSLOG_PID" ]
}
stop() { end klogd; end slogd; rm -f "$SYSLOG_PID"; }
# The PROLiNK version of the vendor's start-up program sets SYSLOG to 1 and both levels to 4 at every boot, whatever was saved (startup.c,
# CONFIG_CMNT_PROLINK_PROJECT; not in the builds seen so far, 2023-03 and 2024-01). Found exactly like that, the choice of our page is put back.
undo_vendor() {
    local off lvl on
    [ -r "$SYSLOG_CONF" ] || return 1
    { read -r off; read -r lvl; read -r on; } < "$SYSLOG_CONF"
    case "$on$lvl" in [01][3-7]) ;; *) return 1 ;; esac
    [ "$(mibv SYSLOG)$(mibv SYSLOG_LOG_LEVEL)$(mibv SYSLOG_DISPLAY_LEVEL)" = 144 ] && [ "$on$lvl" != 14 ] || return 1
    mib set SYSLOG_LOG_LEVEL "$lvl" >/dev/null 2>&1; mib set SYSLOG_DISPLAY_LEVEL "$lvl" >/dev/null 2>&1; mib set SYSLOG "$on" >/dev/null 2>&1
    return 0
}

case "$1" in
    start)   pid_of slogd >/dev/null || start ;;
    stop)    stop ;;
    restart) stop; start ;;
    kernel)  kernel ;;
    boot)    # the vendor has started slogd by now; if not, start it, and klogd if it is wanted
             if undo_vendor; then stop; start
             elif pid_of slogd >/dev/null; then kernel; else rm -f "$SYSLOG_PID"; start; fi ;;
    clear)   # the files the vendor page removes
             rm -f /var/log/messages /var/log/messages.old /var/run/syslogd.txt /var/config/syslogd.txt ;;
    *)       echo "usage: syslog_ctl.sh start|stop|restart|boot|clear|kernel" >&2; exit 1 ;;
esac
