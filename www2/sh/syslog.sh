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

# syslog.sh - the one way for the scripts of this project to write to the router's own system log (the vendor's slogd, System > System Log).
# Source it, then:
#   log_request                  in a CGI, after the login check: one line for every change (POST) made from a page
#   log_to SOURCE LEVEL TEXT     one line; LEVEL is err, warning, notice, info or debug
#   logger ...                   the existing calls: this function takes the place of the command and asks the same question first
# $SYSLOG_CONF, written by the page: line 1 has the names of the sources that must NOT log (so anything new is in), line 2 the level (4 to 7), line 3
# whether the log is on (1) or off (0).
# A page is "page/<name of the html file>", a script is one of: login hotspot nodemcu telegram update modules quicksetup sounds wan wifi reboot
# tailscale kernel. Nothing here starts a process while the log is off or the source is left out. NEVER log what was typed into a form:
# it can be a password.
SYSLOG_CONF=/lmepisowifi/syslog.conf
SYSLOG_PID=/var/run/syslogd.pid

log_on() {   # SOURCE: 0 = the log runs and this source is in
    [ -e "$SYSLOG_PID" ] || return 1
    LOG_OFF=""; LOG_LEVEL=5
    [ -r "$SYSLOG_CONF" ] && { read -r LOG_OFF; read -r LOG_LEVEL; } < "$SYSLOG_CONF"
    case " $LOG_OFF " in *" $1 "*) return 1 ;; esac
    return 0
}

log_to() {
    log_on "$1" || return 0
    # slogd would throw these away itself, but only after a process was started for each of them
    case "$2" in debug) [ "${LOG_LEVEL:-5}" -ge 7 ] || return 0 ;; info) [ "${LOG_LEVEL:-5}" -ge 6 ] || return 0 ;; esac 2>/dev/null
    busybox logger -t "$1" -p "user.$2" "$3" </dev/null >/dev/null 2>&1
    return 0
}

logger() {
    local _lt=""
    case "$1" in -t) _lt=$2 ;; -p) [ "$3" = "-t" ] && _lt=$4 ;; esac
    case "$_lt" in
        lmehspt|datalib|datameter|autoswitch|macfix|lastmode|ratevalidity|coin_result|voucher) _lt=hotspot ;;
        nodemcu_portal) _lt=nodemcu ;;
        telegram_bot) _lt=telegram ;;
        module_ctl) _lt=modules ;;
        reboot_sched|data_flush_reboot) _lt=reboot ;;
    esac
    log_on "$_lt" || return 0
    busybox logger "$@" </dev/null
}

# The page is the one the browser names as the sender; without it, the name of the script. Only letters, digits, - and _ get through.
log_request() {
    [ "$REQUEST_METHOD" = "POST" ] && [ -e "$SYSLOG_PID" ] || return 0
    local _lp _la=""
    _lp=${HTTP_REFERER%%[?#]*}; _lp=${_lp##*/}; _lp=${_lp%.html}
    case "$_lp" in ''|*[!A-Za-z0-9_-]*) _lp=${SCRIPT_NAME##*/}; _lp=${_lp%.cgi} ;; esac
    case "$_lp" in ''|*[!A-Za-z0-9_-]*) _lp=unknown ;; esac
    case "&$QUERY_STRING" in *"&action="*) _la=${QUERY_STRING#*action=}; _la=${_la%%&*} ;; esac
    case "$_la" in ''|*[!A-Za-z0-9_-]*) _la=save ;; esac
    [ "${#_lp}" -le 40 ] && [ "${#_la}" -le 40 ] || return 0
    log_to "page/$_lp" notice "$_la from ${REMOTE_ADDR:-?}"
}
