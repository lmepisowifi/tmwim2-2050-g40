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

# /lmepisowifi/www2/sh/reboot_sched.sh
# Persistent background daemon — started by startup.sh at boot and by
# lme.cgi whenever the schedule is changed.  No crond required.
#
# Usage:  reboot_sched.sh [--once]
#   (no args)  Run as daemon: loop forever checking the schedule.
#   --once     One-shot check: used for testing; exits after one evaluation.
#
# Config file:  /lmepisowifi/reboot_sched.conf
#   mode=uptime|time|none
#   uptime_secs=N          (uptime mode)
#   tod_time=HH:MM         (time mode, 24-hour)
#   days=0,1,2,...         (time mode, 0=Sun…6=Sat; empty = every day)
#
# PID file:  /tmp/reboot_sched.pid
#   Written on start so lme.cgi can kill the old instance before
#   launching a new one.

# System > System Log (does nothing while the log is off)
[ -f /lmepisowifi/www2/sh/syslog.sh ] && . /lmepisowifi/www2/sh/syslog.sh || { log_to() { :; }; log_on() { return 1; }; }

SCHED_FILE=/lmepisowifi/reboot_sched.conf
PID_FILE=/tmp/reboot_sched.pid
LOCK_FILE=/tmp/reboot_sched_fired   # prevents double-fire within same minute
CHECK_INTERVAL=30    # seconds between checks (30s gives < 1 min reaction time)
ONE_SHOT=0

[ "$1" = "--once" ] && ONE_SHOT=1

# ── Write our PID so lme.cgi can kill us later ──────────────────────────────
echo $$ > "$PID_FILE"

# ── helpers ──────────────────────────────────────────────────────────────────
get_uptime_secs() {
    busybox awk '{print int($1)}' /proc/uptime 2>/dev/null
}

# day-of-week: 0=Sun … 6=Sat  (matches `date +%w`)
get_dow() {
    busybox date +%w 2>/dev/null
}

get_hhmm() {
    busybox date +%H:%M 2>/dev/null
}

# The time of day can be trusted: the clock was set since the start, and the start is a while ago.
# Without a battery the clock begins at 1970 on every start, which is 08:00 in UTC+8: a schedule at 08:00 (or the minutes after it) rebooted
# the router as soon as this script ran, again and again, before anything could set the clock. The 10 minutes also keep a router whose clock
# starts at any other fixed date out of such a loop, and stop a second reboot within the scheduled minute.
MIN_YEAR=2024
MIN_UPTIME=600
clock_ok() {
    _CY=$(busybox date +%Y 2>/dev/null); case "$_CY" in ''|*[!0-9]*) return 1 ;; esac
    _CU=$(get_uptime_secs); case "$_CU" in ''|*[!0-9]*) return 1 ;; esac
    [ "$_CY" -ge "$MIN_YEAR" ] && [ "$_CU" -ge "$MIN_UPTIME" ]
}

# Returns 0 if $1 (HH:MM string) matches $2 (HH:MM string)
time_match() {
    [ "$1" = "$2" ]
}

# Returns 0 if today's DOW is in comma-separated list $1, or if list is empty
dow_match() {
    _LIST="$1"
    _TODAY=$(get_dow)
    [ -z "$_LIST" ] && return 0   # empty = every day
    IFS=','
    for _D in $_LIST; do
        [ "$_D" = "$_TODAY" ] && unset IFS && return 0
    done
    unset IFS
    return 1
}

# Data-based rates (spec 3.7 reboot row, 7.4.2 R5): a data customer's balance is counted in RAM and flushed to flash only every few minutes,
# and a scheduled reboot is the one predictable moment to save it exactly. data_flush_all folds the live balances into
# hotspot_data/data_balances.txt (nobody is paused). Subshell, because datalib.sh and coin_config.env define many globals. Bounded (RS_DATA_WAIT
# seconds, default 8; the library's own wait for DATA_LOCK is about 5 s): the reboot goes on whatever happens here. Does nothing when no data
# session is running or the library is missing. The first scheduled reboot after an update still runs the old script without this (R5, S7-3).
data_flush_before_reboot() {
    [ -f /lmepisowifi/hotspot/datalib.sh ] || return 0
    [ -s "${DATA_ACTIVE_FILE:-/tmp/data_active.txt}" ] || return 0
    (
        [ -f /tmp/coin_config.env ] && . /tmp/coin_config.env
        . /lmepisowifi/hotspot/datalib.sh || exit 1
        type data_flush_all >/dev/null 2>&1 || exit 1
        _data_self_pid                          # a background subshell must name its own PID in DATA_LOCK
        DATA_LOCK_POLLS=50                      # tenth-seconds
        data_flush_all
    ) >/dev/null 2>&1 &
    _dfp=$!; _dfi=0
    while kill -0 "$_dfp" 2>/dev/null && [ "$_dfi" -lt "${RS_DATA_WAIT:-8}" ]; do busybox sleep 1; _dfi=$((_dfi + 1)); done
    if kill -0 "$_dfp" 2>/dev/null; then
        kill "$_dfp" 2>/dev/null
        logger -t reboot_sched "data flush still running after ${_dfi}s, rebooting anyway"
    fi
    return 0
}

do_reboot() {
    # not in the middle of an update: 6 and 12 o'clock are favourite times for both
    _ow=0; while [ -f /tmp/ota.lock ] && [ $_ow -lt 600 ]; do busybox sleep 5; _ow=$((_ow + 5)); done
    logger -t reboot_sched "$1 — rebooting"
    data_flush_before_reboot
    # Flush hotspot_data (users.txt, income.env, ...) to flash first — reboot
    # doesn't guarantee pending writes have left the page cache, and this
    # daemon can fire moments after a login/logout/coin write.
    busybox sync 2>/dev/null
    reboot
}

# ── main loop ────────────────────────────────────────────────────────────────
while true; do

    # Re-read config on every iteration so changes take effect without restart
    [ ! -f "$SCHED_FILE" ] && { [ "$ONE_SHOT" = "1" ] && exit 0; busybox sleep $CHECK_INTERVAL; continue; }

    MODE=$(busybox grep '^mode=' "$SCHED_FILE" \
           | busybox cut -d'=' -f2- | busybox tr -d '\r\n')

    case "$MODE" in

        uptime)
            THRESHOLD=$(busybox grep '^uptime_secs=' "$SCHED_FILE" \
                        | busybox cut -d'=' -f2- | busybox tr -d '\r\n')
            if [ -n "$THRESHOLD" ] && [ -n "$(get_uptime_secs)" ]; then
                CUR=$(get_uptime_secs)
                if [ "$CUR" -ge "$THRESHOLD" ] && [ "$CUR" -ge "$MIN_UPTIME" ]; then      # an old file can hold less than the 1 hour of today
                    do_reboot "Uptime ${CUR}s >= threshold ${THRESHOLD}s"
                    exit 0
                fi
            fi
            ;;

        time)
            TOD=$(busybox grep '^tod_time=' "$SCHED_FILE" \
                  | busybox cut -d'=' -f2- | busybox tr -d '\r\n')
            DAYS=$(busybox grep '^days=' "$SCHED_FILE" \
                   | busybox cut -d'=' -f2- | busybox tr -d '\r\n')
            NOW=$(get_hhmm)
            # Zero-pad the stored time so comparison works (e.g. "4:0" -> "04:00")
            # Strip leading zeros first: the stored minutes are zero-padded
            # ("9:09") and printf %d reads "08"/"09" as invalid octal, which
            # made the schedule silently never match at xx:08 / xx:09.
            TOD_H=$(busybox echo "$TOD" | busybox cut -d':' -f1 | busybox sed 's/^0*\([0-9]\)/\1/')
            TOD_M=$(busybox echo "$TOD" | busybox cut -d':' -f2 | busybox sed 's/^0*\([0-9]\)/\1/')
            case "$TOD_H$TOD_M" in ''|*[!0-9]*) TOD_H=4; TOD_M=0 ;; esac   # corrupt file: same default as the CGI
            TOD_NORM=$(printf '%02d:%02d' "$TOD_H" "$TOD_M")
            if time_match "$NOW" "$TOD_NORM" && dow_match "$DAYS" && clock_ok; then
                # Guard: only fire once per minute even if loop is fast
                FIRE_STAMP="${NOW}_$(busybox date +%Y%m%d)"
                if [ ! -f "$LOCK_FILE" ] || [ "$(cat $LOCK_FILE)" != "$FIRE_STAMP" ]; then
                    echo "$FIRE_STAMP" > "$LOCK_FILE"
                    do_reboot "Time-of-day match $TOD_NORM"
                    exit 0
                fi
            else
                # Outside the target minute — clear the lock so next occurrence fires
                rm -f "$LOCK_FILE"
            fi
            ;;

        none|*)
            # Schedule disabled — nothing to do, but stay alive so
            # a subsequent config change gets picked up on next poll.
            ;;
    esac

    [ "$ONE_SHOT" = "1" ] && exit 0
    busybox sleep $CHECK_INTERVAL

done
