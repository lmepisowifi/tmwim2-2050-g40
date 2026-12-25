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


SESSION_TIMEOUT=600

# 1. Extract session ID from cookie
BROWSER_SESSION=$(echo "$HTTP_COOKIE" | busybox sed -n 's/.*session=\([^;]*\).*/\1/p' | busybox tr -d '\r\n')
# Sanitize: session IDs are sha256 hex. Strip anything else to block
# path traversal (e.g. Cookie: session=../../config/foo) into rm/mv/cat.
BROWSER_SESSION=$(printf '%s' "$BROWSER_SESSION" | busybox tr -cd 'a-fA-F0-9')
SESSION_FILE="/tmp/sessions/$BROWSER_SESSION"
GATE_CGI=lme; [ -f "$SESSION_FILE" ] || [ ! -f /lmepisowifi/www2/sh/user_gate.sh ] || . /lmepisowifi/www2/sh/user_gate.sh      # the regular user: only what user_perms.txt allows

# 2. Security gate — validate session and timestamp
if [ -z "$BROWSER_SESSION" ] || [ ! -f "$SESSION_FILE" ]; then
    printf "Status: 302 Found\r\n"
    printf "Location: /login.html\r\n\r\n"
    exit 0
fi

LAST=$(cat "$SESSION_FILE" 2>/dev/null | busybox tr -d '\r\n')
NOW=$(date +%s)

# Guard: empty file means a concurrent request is mid-write — treat as still valid
# rather than logging the user out (same logic as check_auth.cgi).
if [ -z "$LAST" ]; then
    LAST=$NOW
fi

[ "${LAST:-0}" -lt 1000000000 ] 2>/dev/null && [ -f /lmepisowifi/www2/sh/session_clock.sh ] && . /lmepisowifi/www2/sh/session_clock.sh
if [ $((NOW - LAST)) -gt $SESSION_TIMEOUT ]; then
    rm -f "$SESSION_FILE"
    printf "Status: 302 Found\r\n"
    printf "Location: /login.html\r\n\r\n"
    exit 0
fi

# 3. Refresh session timestamp — atomic write (mktemp + mv = single rename() syscall)
#    so concurrent requests never see an empty/truncated file.
_SESS_TMP=$(mktemp /tmp/sessions/.tmp.XXXXXX)
echo "$NOW" > "$_SESS_TMP"
busybox mv "$_SESS_TMP" "$SESSION_FILE"
[ -f /lmepisowifi/www2/sh/syslog.sh ] && . /lmepisowifi/www2/sh/syslog.sh && log_request

# ---- Fork-free helpers (this CGI runs on a small MIPS CPU; every fork/exec counts) ----
# qs_has: does the query string contain $1?  The ~35 dispatch tests below used to be
# `echo "$QUERY_STRING" | busybox grep -q "action=..."` -- a subshell plus a grep exec each,
# and the actions the dashboard polls every few seconds sit 15-21 tests deep, so the
# dispatch alone cost more processes than the handler.  Same substring semantics, zero forks.
mib_num() { mib get "$1" 2>/dev/null | busybox sed -n 's/^[^=]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' | busybox head -n 1; }
post_num() { case "&$POST_DATA&" in *"&$1="*) _pn="&$POST_DATA&"; _pn=${_pn#*"&$1="}; _pn=${_pn%%&*}; case "$_pn" in ''|*[!0-9]*|???????*) ;; *) printf '%s' "$_pn" | busybox sed 's/^0*\([0-9]\)/\1/' ;; esac ;; esac; }
lan_tool() { [ -x /lmepisowifi/www2/tool/lanapply ] || chmod 755 /lmepisowifi/www2/tool/lanapply 2>/dev/null; /lmepisowifi/www2/tool/lanapply "$@"; }
qs_has() {
    case "$QUERY_STRING" in
        *"$1"*) return 0 ;;
    esac
    return 1
}
# _trim: strip leading/trailing spaces from $1 into $_T (replaces `sed 's/^ *//;s/ *$//'`).
_trim() { _T=${1#"${1%%[! ]*}"}; _T=${_T%"${_T##*[! ]}"}; }
# kthread_d_count [PROCDIR]: how many kernel threads are in the D state (uninterruptible sleep) right now,
# into $KT_D. A task in D counts towards the load average although it uses no CPU, and on the M2 about
# eight kernel threads sleep in D for good, so an idle router showed a load of about 8 in red. A kernel
# thread is told by PF_KTHREAD (0x00200000) in the "flags" field (7th field after the state) of /proc/PID/stat.
# The state is read after the LAST ") " of the line, because the command name in front may hold spaces
# and brackets. One grep process finds the lines in D, the shell reads only those; PROCDIR is /proc unless a test passes another folder.
kthread_d_count() {
    _kr=${1:-/proc}; KT_D=0
    # one grep over all the stat files (a pass in shell reads every process; this reads only the few lines in D)
    _kd=$(busybox grep -h ') D ' "$_kr"/[0-9]*/stat 2>/dev/null)
    [ -n "$_kd" ] || return 0
    while read -r _kl; do
        _kl=${_kl##*) }
        set -- $_kl
        [ "$1" = D ] || continue
        case "$7" in ''|*[!0-9]*) continue ;; esac
        [ $(($7 & 2097152)) -ne 0 ] && KT_D=$((KT_D + 1))
    done <<EOF_KD
$_kd
EOF_KD
    return 0
}
# load_minus LOAD N: LOAD (a figure like "8.12" from uptime) minus N whole units, not below 0, in two
# decimals, into $LM. A figure that is not digits.digits is passed through unchanged. Leading zeros are
# removed before the arithmetic ("08" is not a number to the shell's arithmetic).
load_minus() {
    LM=$1
    case "$1" in ''|*[!0-9.]*|*.*.*|.*) return 0 ;; esac
    _lw=${1%%.*}; _lf=00
    case "$1" in *.*) _lf=${1#*.}00; _lf=${_lf%"${_lf#??}"} ;; esac
    [ -n "$_lw" ] || return 0
    while [ "${_lw#0}" != "$_lw" ] && [ "${#_lw}" -gt 1 ]; do _lw=${_lw#0}; done
    [ "${_lf#0}" != "$_lf" ] && _lf=${_lf#0}
    _lt=$((_lw * 100 + _lf - $2 * 100))
    [ "$_lt" -lt 0 ] && _lt=0
    _lc=$((_lt % 100)); [ "$_lc" -lt 10 ] && _lc=0$_lc
    LM=$((_lt / 100)).$_lc
}

# ---- LAN helper ----
LAN_SH=/lmepisowifi/www2/sh/lan.sh

# ---- LAN revert state files ----
LAN_REVERT_PENDING=/tmp/lan_revert_pending
LAN_REVERT_PORT=/tmp/lan_revert_port
LAN_REVERT_POWER=/tmp/lan_revert_power
LAN_REVERT_SPEED=/tmp/lan_revert_speed
LAN_REVERT_START=/tmp/lan_revert_start
LAN_REVERT_TIMEOUT=90

# ---- startup.sh speed persistence ----
STARTUP_SH=/lmepisowifi/www2/sh/startup.sh

# ---- shared data directory (layout, etc.) ----
DATA_DIR=/lmepisowifi/www2/data
LAYOUT_FILE="$DATA_DIR/dashboard_layout.json"

# update_startup_speed <port> <speed_abilities>
#   port           : 1 or 2 (user-facing, matches lan.sh convention)
#   speed_abilities: space-separated ability tokens already in canonical order
#                    (e.g. "100f", "10h 10f 100h 100f 1000f"), OR empty to
#                    remove the entry for that port (used when reverting to auto).
#
# Interface mapping: LAN1 = port 1 = eth0.2 = diag index 0
#                    LAN2 = port 2 = eth0.3 = diag index 1
#
# Each managed entry in startup.sh is a single line of the form:
#   ( wait_for_iface <iface> && diag port set auto-nego port <idx> ability <speeds> ) &
# The function rewrites the BEGIN_LAN_SPEEDS … END_LAN_SPEEDS section in-place.
update_startup_speed() {
    _UPD_PORT="$1"
    _UPD_SPEED="$2"

    [ ! -f "$STARTUP_SH" ] && return

    if [ "$_UPD_PORT" = "1" ]; then
        _UPD_IFACE="eth0.2"
        _UPD_IDX="0"
    else
        _UPD_IFACE="eth0.3"
        _UPD_IDX="1"
    fi

    _UPD_REMOVE=0
    [ -z "$_UPD_SPEED" ] && _UPD_REMOVE=1

    _UPD_TMP="$STARTUP_SH.$$"      # beside it: a move from /tmp is a copy, and a power cut in it left half a start file

    busybox awk \
        -v iface="$_UPD_IFACE" \
        -v idx="$_UPD_IDX" \
        -v speed="$_UPD_SPEED" \
        -v remove_only="$_UPD_REMOVE" \
        'BEGIN { in_sec=0 }
         /^# --- BEGIN_LAN_SPEEDS ---/ { print; in_sec=1; next }
         /^# --- END_LAN_SPEEDS ---/ {
             if (!remove_only && speed != "") {
                 print "( wait_for_iface " iface " && diag port set auto-nego port " idx " ability " speed " ) &"
             }
             in_sec=0; print; next
         }
         in_sec && index($0, "wait_for_iface " iface) > 0 { next }
         { print }' \
        "$STARTUP_SH" > "$_UPD_TMP" \
    && [ -s "$_UPD_TMP" ] && busybox chmod 755 "$_UPD_TMP" && { busybox sync 2>/dev/null; true; } && busybox mv "$_UPD_TMP" "$STARTUP_SH"
    rm -f "$_UPD_TMP"
}

# ---- WLAN revert state files ----
REVERT_PENDING=/tmp/ssid_revert_pending
REVERT_ROLLBACK=/tmp/ssid_rollback
REVERT_ROLLBACK_CH=/tmp/channel_rollback
REVERT_ROLLBACK_BAND=/tmp/wlanband_rollback
REVERT_ROLLBACK_DIS=/tmp/disabled_rollback
REVERT_ROLLBACK_CW=/tmp/channelwidth_rollback
REVERT_ROLLBACK_CB=/tmp/controlband_rollback
REVERT_ROLLBACK_TP=/tmp/txpower_rollback
REVERT_START=/tmp/ssid_revert_start
REVERT_TIMEOUT=90

# ---- DHCP server revert state files ----
DHCP_REVERT_PENDING=/tmp/dhcp_revert_pending
DHCP_REVERT_MODE=/tmp/dhcp_revert_mode
DHCP_REVERT_START=/tmp/dhcp_revert_start
DHCP_REVERT_RELAY=/tmp/dhcp_revert_relay
DHCP_REVERT_TIMEOUT=90
DHCP_CONTROL=/lmepisowifi/www2/sh/dhcp_control.sh

# ---- DHCP mode helpers (server / relay / br0 client) ----
# DHCP_MODE uses the stock boa values: 0 off, 1 relay, 2 server, 3 br0 client.
# LAN_DHCP is the legacy "server enabled" flag; this UI keeps it 1 only for
# server mode, as dhcp_enable always did.
dhcp_set_mode_mibs() {
    mib set DHCP_MODE "$1"
    if [ "$1" = "2" ]; then
        mib set LAN_DHCP 1
    else
        mib set LAN_DHCP 0
    fi
}

dhcp_valid_ipv4() {
    [ "$(printf '%s' "$1" | busybox awk -F. '
        NF==4 { ok=1; for(i=1;i<=4;i++) if($i!~/^[0-9]+$/||$i+0>255) ok=0; print ok; exit }
        { print 0 }')" = "1" ]
}

# ---- WLAN helper functions ----
get_ssid() {
    mib get WLAN1_MBSSIB_TBL.0.ssid \
        | busybox grep "=" \
        | busybox cut -d'=' -f2- \
        | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

get_channel() {
    mib get WLAN1_CHANNEL \
        | busybox grep "=" \
        | busybox cut -d'=' -f2- \
        | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

get_channelwidth() {
    mib get WLAN1_CHANNELWIDTH \
        | busybox grep "=" \
        | busybox cut -d'=' -f2- \
        | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

get_disabled() {
    mib get WLAN1_MBSSIB_TBL.0.wlanDisabled \
        | busybox grep "=" \
        | busybox cut -d'=' -f2- \
        | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

get_wlanband() {
    mib get WLAN1_MBSSIB_TBL.0.wlanBand \
        | busybox grep "=" \
        | busybox cut -d'=' -f2- \
        | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

get_controlband() {
    mib get WLAN1_CONTROLBAND \
        | busybox grep "=" \
        | busybox cut -d'=' -f2- \
        | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

get_txpower() {
    mib get WLAN1_RFPOWER_SCALE \
        | busybox grep "=" \
        | busybox cut -d'=' -f2- \
        | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

get_channel_list() {
    IFACE="${1:-wlan1}"
    AVAIL=$(busybox grep 'AVAIL_CH' /proc/${IFACE}/mib_dfs 2>/dev/null \
        | busybox sed 's/.*AVAIL_CH:[[:space:]]*//' \
        | busybox tr '\n' ' ' \
        | busybox tr -s ' ' \
        | busybox sed 's/^ *//;s/ *$//' \
        | busybox sed 's/ /,/g')
    if [ -z "$AVAIL" ]; then
        case "$IFACE" in
            wlan0) printf '36,40,44,48,52,56,60,64,100,104,108,112,116,120,124,128,132,136,140,144,149,153,157,161,165' ;;
            *)     printf '1,2,3,4,5,6,7,8,9,10,11' ;;
        esac
    else
        printf '%s' "$AVAIL"
    fi
}

# ---- Site survey helpers (shared by sitesurvey_load / sitesurvey_scan) ----

# ss_mib KEY -> value of `mib get KEY`
ss_mib() {
    mib get "$1" 2>/dev/null \
        | busybox grep "=" \
        | busybox cut -d'=' -f2- \
        | busybox tr -d '\r\n' \
        | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

# ss_proc FILE LABEL -> value after "LABEL:" on the first matching line
ss_proc() {
    [ -f "$1" ] || return
    busybox grep -m1 "^[[:space:]]*$2:" "$1" 2>/dev/null \
        | busybox sed "s/^[[:space:]]*$2:[[:space:]]*//" \
        | busybox tr -d '\r\n'
}

# ss_host_json IFACE -> JSON for OUR OWN radio as it is running right now:
# SSID (main AP, idx 0), operating channel, bandwidth and 40 MHz side-band.
# The channel/bandwidth come from the driver, not the MIB, so this is correct
# in auto-channel mode too (the MIB channel is 0 there):
#   /proc/<if>/mib_rf   "dot11channel"  - channel ACS settled on
#   /proc/<if>/mib_11n  "currBW(op)"    - operating width (20M/40M/80M/160M)
#   /proc/<if>/mib_11n  "2ndchoffset"   - above | below | dontcare
# A site survey never lists our own BSS, hence this separate block.
ss_host_json() {
    _h_if="$1"
    case "$_h_if" in
        wlan0) _h_tbl="WLAN_MBSSIB_TBL";  _h_ack="AUTO_CHANNEL" ;;
        *)     _h_tbl="WLAN1_MBSSIB_TBL"; _h_ack="WLAN1_AUTO_CHANNEL" ;;
    esac
    _h_auto=$(ss_mib "$_h_ack"); [ "$_h_auto" = "1" ] && _h_auto=true || _h_auto=false
    _h_ssid=$(ss_mib "${_h_tbl}.0.ssid" \
        | busybox tr -d '\001-\037\177' \
        | busybox sed 's/\\/\\\\/g; s/"/\\"/g')
    _h_dis=$(ss_mib "${_h_tbl}.0.wlanDisabled"); [ -z "$_h_dis" ] && _h_dis=1
    _h_ch=$(ss_proc "/proc/${_h_if}/mib_rf" "dot11channel")
    case "$_h_ch" in ''|*[!0-9]*) _h_ch=0 ;; esac
    _h_bw=$(ss_proc "/proc/${_h_if}/mib_11n" "currBW(op)")
    _h_bw=${_h_bw%%[!0-9]*}                 # "40M" -> 40, "80+80M" -> 80
    case "$_h_bw" in ''|*[!0-9]*|0) _h_bw=20 ;; esac
    _h_2nd=$(ss_proc "/proc/${_h_if}/mib_11n" "2ndchoffset")
    case "$_h_2nd" in above|below) ;; *) _h_2nd="" ;; esac
    _h_en=false
    [ "$_h_dis" = "0" ] && [ -d "/proc/${_h_if}" ] && _h_en=true
    printf '{"enabled":%s,"auto":%s,"ssid":"%s","channel":%s,"bandwidth":%s,"offset":"%s"}' \
        "$_h_en" "$_h_auto" "$_h_ssid" "$_h_ch" "$_h_bw" "$_h_2nd"
}

# ss_wait IFACE -> RAW = the scan result, waiting up to 20 s for a scan that runs. The driver prints "waitting" as the first word then
# (first word only: a network name can have any text in it). 1 = the scan did not end in time, RAW is empty.
ss_wait() {
    _w_n=0
    while :; do
        RAW=$(cat "/proc/$1/SS_Result" 2>/dev/null)
        case "$RAW" in waitting*) ;; *) return 0 ;; esac
        [ "$_w_n" -ge 20 ] && { RAW=""; return 1; }
        busybox sleep 1; _w_n=$((_w_n + 1))
    done
}

# ss_parse IFACE RAW -> {"iface":..,"aps":[..],"channels":[..]} from SS_Result text
ss_parse() {
    printf '%s\n' "$2" | busybox awk -v iface="$1" '
BEGIN {
    in_ap = 0; ap_str = ""; ch_str = ""
    hwaddr = ""; ap_ch = 0; ssid = ""; rssi = 0; enc = ""; net = ""; bw = ""
}
function clean(s) {
    gsub(/[\r\n]+$/, "", s); gsub(/^[ \t]+/, "", s); gsub(/[ \t]+$/, "", s)
    return s
}
function escape_json(s,   out, i, c) {
    # SSID text comes from OTHER access routers (not ours): any byte is
    # possible. Raw control characters (tab, 0x01..0x1f, DEL) are illegal inside
    # a JSON string and made JSON.parse fail, blanking the survey for the admin
    # -- turn them into spaces first.
    gsub(/[\001-\037\177]/, " ", s)
    # Escape char-by-char. gsub(/\\/, "\\\\") is NOT portable: awks differ in how
    # they read backslashes in a gsub replacement, and some turn "\\\\" into a
    # single "\", leaving a lone backslash in the JSON and breaking JSON.parse
    # for the whole survey when a neighbour SSID contains one.
    out = ""
    for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if      (c == "\\") out = out "\\\\"
        else if (c == "\"") out = out "\\\""
        else                out = out c
    }
    return out
}
# Lines are matched the way the driver prints them, four blanks and the exact label: a network name with "channel utilization" or ==== in it
# must not end an entry. The name itself is kept with its outer blanks, they are part of it.
function flush_ap() {
    if (hwaddr == "") return
    if (ap_str != "") ap_str = ap_str ","
    ap_str = ap_str sprintf("{\"mac\":\"%s\",\"channel\":%d,\"ssid\":\"%s\",\"rssi\":%d,\"encryption\":\"%s\",\"network\":\"%s\",\"bandwidth\":\"%s\"}",
        clean(hwaddr), ap_ch, escape_json(ssid), rssi,
        escape_json(clean(enc)), escape_json(clean(net)), escape_json(clean(bw)))
    hwaddr = ""; ap_ch = 0; ssid = ""; rssi = 0; enc = ""; net = ""; bw = ""
}
/^    ====================$/ {
    flush_ap(); in_ap = 1; next
}
/^    channel utilization\(0~100%\)/ {
    flush_ap(); in_ap = 0; next
}
in_ap && hwaddr == "" && /^    HwAddr: / { sub(/^[ \t]*HwAddr:[ \t]*/,     ""); hwaddr = $0 }
in_ap && /^[ \t]*Channel:/    { sub(/^[ \t]*Channel:[ \t]*/,    ""); ap_ch  = $0 + 0 }
in_ap && /^    SSID: /        { ssid = substr($0, 11); next }
in_ap && /^[ \t]*RSSI:/       { sub(/^[ \t]*RSSI:[ \t]*/,       ""); rssi   = $0 + 0 }
in_ap && /^[ \t]*Encryption:/ { sub(/^[ \t]*Encryption:[ \t]*/, ""); enc    = $0 }
in_ap && /^[ \t]*Network:/    { sub(/^[ \t]*Network:[ \t]*/,    ""); net    = $0 }
in_ap && /^[ \t]*Bandwidth:/  { sub(/^[ \t]*Bandwidth:[ \t]*/,  ""); bw     = $0 }
!in_ap && /Channel:[ \t]*[0-9]+/ && /ch_load/ {
    gsub(/[ \t]+/, "", $0)
    split($0, arr, ",")
    c=0; l=0; f=0; i=0; n=0
    for (idx in arr) {
        split(arr[idx], kv, ":")
        if (kv[1] == "Channel")        c = kv[2] + 0
        if (kv[1] == "ch_load")        l = kv[2] + 0
        if (kv[1] == "free_time")      f = kv[2] + 0
        if (kv[1] == "interence_time") i = kv[2] + 0
        if (kv[1] == "noise_level")    n = kv[2] + 0
    }
    if (c > 0) {
        if (ch_str != "") ch_str = ch_str ","
        ch_str = ch_str sprintf("{\"ch\":%d,\"load\":%d,\"free\":%d,\"inter\":%d,\"noise\":%d}", c, l, f, i, n)
    }
}
END {
    flush_ap()
    printf "{\"iface\":\"%s\",\"aps\":[%s],\"channels\":[%s]}", iface, ap_str, ch_str
}
'
}

# ss_finish IFACE RESULT [SCAN] -> RESULT (or an empty one) with the live "host" block spliced in, and "scan" (ok, refused, timeout)
ss_finish() {
    _f_res="$2"
    [ -z "$_f_res" ] && _f_res="{\"iface\":\"$1\",\"aps\":[],\"channels\":[]}"
    _f_cb='}'
    printf '%s,"host":%s,"scan":"%s"}' "${_f_res%$_f_cb}" "$(ss_host_json "$1")" "$3"
}

# ==========================================
# GET MODE
# ==========================================
if [ "$REQUEST_METHOD" = "GET" ]; then

    # --- action=confirm: client acknowledged, cancel the WLAN revert ---
    if qs_has "action=confirm"; then
        rm -f "$REVERT_PENDING" "$REVERT_ROLLBACK" "$REVERT_ROLLBACK_CH" "$REVERT_ROLLBACK_BAND" "$REVERT_ROLLBACK_DIS" "$REVERT_ROLLBACK_CW" "$REVERT_ROLLBACK_CB" "$REVERT_ROLLBACK_TP" "$REVERT_START"
        printf "Status: 200 OK\r\n"
        printf "Content-Type: text/plain\r\n\r\n"
        printf "confirmed"
        exit 0
    fi

    # --- action=status: return WLAN status as JSON ---
    if qs_has "action=status"; then
        CURRENT_SSID=$(get_ssid)
        CURRENT_CHANNEL=$(get_channel)
        CURRENT_DISABLED=$(get_disabled)
        CURRENT_BAND=$(get_wlanband)
        CURRENT_CW=$(get_channelwidth)
        CURRENT_CB=$(get_controlband)
        CURRENT_TP=$(get_txpower)
        [ -z "$CURRENT_TP" ] && CURRENT_TP=0
        CHANNEL_LIST=$(get_channel_list)
        ESCAPED=$(printf '%s' "$CURRENT_SSID" | busybox tr -d '\001-\037\177' \
            | busybox sed 's/\\/\\\\/g; s/"/\\"/g')
        if [ -f "$REVERT_PENDING" ] && [ -f "$REVERT_START" ]; then
            START=$(cat "$REVERT_START")
            NOW2=$(date +%s)
            ELAPSED=$((NOW2 - START))
            REMAINING=$((REVERT_TIMEOUT - ELAPSED))
            [ "$REMAINING" -lt 0 ] && REMAINING=0
            printf "Status: 200 OK\r\n"
            printf "Content-Type: application/json\r\n\r\n"
            printf '{"ssid":"%s","channel":%s,"channels":[%s],"disabled":%s,"wlanband":%s,"channelwidth":%s,"controlband":%s,"txpower":%s,"pending":true,"remaining":%d}' \
                "$ESCAPED" "$CURRENT_CHANNEL" "$CHANNEL_LIST" "$CURRENT_DISABLED" "$CURRENT_BAND" "$CURRENT_CW" "$CURRENT_CB" "$CURRENT_TP" "$REMAINING"
        else
            printf "Status: 200 OK\r\n"
            printf "Content-Type: application/json\r\n\r\n"
            printf '{"ssid":"%s","channel":%s,"channels":[%s],"disabled":%s,"wlanband":%s,"channelwidth":%s,"controlband":%s,"txpower":%s,"pending":false,"remaining":0}' \
                "$ESCAPED" "$CURRENT_CHANNEL" "$CHANNEL_LIST" "$CURRENT_DISABLED" "$CURRENT_BAND" "$CURRENT_CW" "$CURRENT_CB" "$CURRENT_TP"
        fi
        exit 0
    fi

    # --- action=lan_confirm: client acknowledged, cancel the LAN revert ---
    if qs_has "action=lan_confirm"; then
        rm -f "$LAN_REVERT_PENDING" "$LAN_REVERT_PORT" "$LAN_REVERT_POWER" "$LAN_REVERT_SPEED" "$LAN_REVERT_START"
        printf "Status: 200 OK\r\n"
        printf "Content-Type: text/plain\r\n\r\n"
        printf "confirmed"
        exit 0
    fi

    # --- action=lan_status: return LAN port status as JSON ---
    if qs_has "action=lan_status"; then
        RAW=$(sh "$LAN_SH" status 2>&1)

        P1_PWR=$(echo "$RAW" | busybox sed -n 's/.*PORT1_PWR="\([^"]*\)".*/\1/p')
        P1_SPD=$(echo "$RAW" | busybox sed -n 's/.*PORT1_SPEED="\([^"]*\)".*/\1/p')
        P2_PWR=$(echo "$RAW" | busybox sed -n 's/.*PORT2_PWR="\([^"]*\)".*/\1/p')
        P2_SPD=$(echo "$RAW" | busybox sed -n 's/.*PORT2_SPEED="\([^"]*\)".*/\1/p')

        if ! echo "$RAW" | busybox grep -q 'STATUS="SUCCESS"'; then
            printf "Status: 500 Internal Server Error\r\n"
            printf "Content-Type: application/json\r\n\r\n"
            ERR=$(echo "$RAW" | busybox sed -n 's/.*ERROR="\([^"]*\)".*/\1/p')
            [ -z "$ERR" ] && ERR="lan.sh returned unexpected output"
            printf '{"error":"%s"}' "$ERR"
            exit 0
        fi

        LAN_PENDING=false
        LAN_REMAINING=0
        if [ -f "$LAN_REVERT_PENDING" ] && [ -f "$LAN_REVERT_START" ]; then
            LAN_START=$(cat "$LAN_REVERT_START")
            LAN_NOW=$(date +%s)
            LAN_ELAPSED=$((LAN_NOW - LAN_START))
            LAN_REMAINING=$((LAN_REVERT_TIMEOUT - LAN_ELAPSED))
            [ "$LAN_REMAINING" -lt 0 ] && LAN_REMAINING=0
            LAN_PENDING=true
        fi

        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        printf '{"port1_pwr":"%s","port1_speed":"%s","port2_pwr":"%s","port2_speed":"%s","pending":%s,"remaining":%d}' \
            "$P1_PWR" "$P1_SPD" "$P2_PWR" "$P2_SPD" "$LAN_PENDING" "$LAN_REMAINING"
        exit 0
    fi

    # --- action=devicelimit: return current max STA as JSON ---
    if echo "$QUERY_STRING" | busybox grep -q "action=devicelimit"; then
        MAX_STA=$(mib get WLAN_TOTAL_MAX_STA \
            | busybox grep "=" \
            | busybox cut -d'=' -f2- \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        printf '{"maxsta":%s}' "${MAX_STA:-0}"
        exit 0
    fi

    # --- action=system_status: return HW serial, MAC, PON mode and auto flag ---
    if qs_has "action=system_status"; then
        HW_SERIAL=$(mib get HW_SERIAL_NO 2>/dev/null \
            | busybox grep "=" \
            | busybox cut -d'=' -f2- \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        MAC_RAW=$(mib get ELAN_MAC_ADDR 2>/dev/null \
            | busybox grep "=" \
            | busybox cut -d'=' -f2 \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        PON_MODE=$(mib get PON_MODE 2>/dev/null \
            | busybox grep "=" \
            | busybox cut -d'=' -f2 \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        PON_AUTO=$(mib get PON_MODE_AUTO_CHECK_ENABLE 2>/dev/null \
            | busybox grep "=" \
            | busybox cut -d'=' -f2 \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        WAN_PHY_PORT=$(mib get WAN_PHY_PORT 2>/dev/null \
            | busybox grep "=" \
            | busybox cut -d'=' -f2 \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        DEVICE_NAME=$(mib get DEVICE_NAME 2>/dev/null \
            | busybox grep "^DEVICE_NAME[[:space:]]*=" \
            | busybox cut -d'=' -f2- \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        ESC_DEVICE_NAME=$(printf '%s' "$DEVICE_NAME" | busybox sed 's/\\/\\\\/g; s/"/\\"/g')
        ESC_HW_SERIAL=$(printf '%s' "$HW_SERIAL" | busybox sed 's/\\/\\\\/g; s/"/\\"/g')
        MAC=$(echo "$MAC_RAW" \
            | busybox sed 's/\(..\)\(..\)\(..\)\(..\)\(..\)\(..\)/\1:\2:\3:\4:\5:\6/' \
            | busybox tr 'a-z' 'A-Z')
        [ -z "$PON_MODE" ] && PON_MODE=1
        [ -z "$PON_AUTO" ] && PON_AUTO=1
        [ -z "$WAN_PHY_PORT" ] && WAN_PHY_PORT=5
        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        printf '{"hw_serial_no":"%s","mac":"%s","pon_mode":%s,"pon_auto":%s,"wan_phy_port":%s,"device_name":"%s"}' \
            "$ESC_HW_SERIAL" "$MAC" "$PON_MODE" "$PON_AUTO" "$WAN_PHY_PORT" "$ESC_DEVICE_NAME"
        exit 0
    fi

    # --- action=account_status: return current admin (superuser) username, plus
    #     whether the admin password is still the factory default ---
    if qs_has "action=account_status"; then
        SUSER=$(mib get SUSER_NAME 2>/dev/null \
            | busybox grep "^SUSER_NAME[[:space:]]*=" \
            | busybox cut -d'=' -f2- \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        ESC_SUSER=$(printf '%s' "$SUSER" | busybox sed 's/\\/\\\\/g; s/"/\\"/g')

        # Is the login password still the factory default? Compare the live
        # SUSER_PASSWORD against the SDK's DEFAULT_SUSER_PASSWORD. Only a boolean
        # ever leaves this script -- never either password. Fails safe: if either
        # value is empty/unreadable (e.g. a build without the DEFAULT_ key), report
        # false rather than nagging on a false positive.
        _mib_val() {
            mib get "$1" 2>/dev/null \
                | busybox sed -n "s/^[[:space:]]*$1[[:space:]]*=//p" \
                | busybox tr -d '\r\n' \
                | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
        }
        CUR_PW=$(_mib_val SUSER_PASSWORD)
        DEF_PW=$(_mib_val DEFAULT_SUSER_PASSWORD)
        if [ -n "$CUR_PW" ] && [ "$CUR_PW" = "$DEF_PW" ]; then
            IS_DEFAULT_PW=true
        else
            IS_DEFAULT_PW=false
        fi

        # --- BEGIN default_coin_psk ---
        # Is the coin-slot shared secret (COIN_PSK) still one of the values that
        # ships in this project's PUBLIC source (defaults.env / lmehspt.sh /
        # the NodeMCU setup-page placeholder)? Anyone can read those, so a box
        # still using one has no secret protecting coin credits beyond the
        # IP/MAC check. Only a boolean leaves this script -- never the PSK.
        # Reads globals.env only: if COIN_PSK is absent there the box has no
        # primary NodeMCU configured (see seed_globals in lmehspt.sh), and
        # lmehspt.sh's own copy is rewritten in place when an admin changes the
        # PSK, so comparing against it would false-positive. Fails safe to false.
        _is_public_psk() {
            case "$1" in
                "2Au6410y1O15YV9610wHmr52"|"lmepisowifi"|"ReplaceWithSomethingLongAndRandom!") return 0 ;;
            esac
            return 1
        }
        IS_DEFAULT_PSK=false
        _GENV="${LME_GLOBALS_ENV:-/lmepisowifi/globals.env}"
        _XTRA="${LME_NODEMCU_EXTRA:-/lmepisowifi/hotspot_data/nodemcus_extra.txt}"
        CUR_PSK=$(busybox grep -m1 '^COIN_PSK=' "$_GENV" 2>/dev/null \
            | busybox sed 's/^COIN_PSK=//; s/\r$//; s/^"\(.*\)"$/\1/; s/^'"'"'\(.*\)'"'"'$/\1/')
        if [ -n "$CUR_PSK" ] && _is_public_psk "$CUR_PSK"; then
            IS_DEFAULT_PSK=true
        elif [ -f "$_XTRA" ]; then
            # extra units: ID|TITLE|IP|MAC|PORT|PSK|ENABLED -- only enabled ones matter
            for _xp in $(busybox awk -F'|' '$7!="0" && $6!="" {print $6}' "$_XTRA" 2>/dev/null | busybox tr -d '\r' | busybox tr ' ' '\001'); do
                _xp=$(printf '%s' "$_xp" | busybox tr '\001' ' ')
                _is_public_psk "$_xp" && { IS_DEFAULT_PSK=true; break; }
            done
        fi
        # --- END default_coin_psk ---

        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        printf '{"suser_name":"%s","default_password":%s,"default_coin_psk":%s}' "$ESC_SUSER" "$IS_DEFAULT_PW" "$IS_DEFAULT_PSK"
        exit 0
    fi

    # --- action=lan_ip_status: return current LAN IP and subnet mask ---
    if qs_has "action=lan_ip_status"; then
        LAN_IP=$(mib get LAN_IP_ADDR 2>/dev/null \
            | busybox grep "=" \
            | busybox cut -d'=' -f2- \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        LAN_SN=$(mib get LAN_SUBNET 2>/dev/null \
            | busybox grep "=" \
            | busybox cut -d'=' -f2- \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        [ -z "$LAN_IP" ] && LAN_IP="192.168.1.1"
        [ -z "$LAN_SN" ] && LAN_SN="255.255.255.0"
        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        printf '{"ip":"%s","subnet":"%s"}' "$LAN_IP" "$LAN_SN"
        exit 0
    fi

    # --- action=dhcp_status: return current DHCP server settings as JSON ---
    if qs_has "action=dhcp_status"; then
        DHCP_MODE_VAL=$(mib get DHCP_MODE 2>/dev/null \
            | busybox grep "=" | busybox cut -d'=' -f2- | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        DHCP_POOL_START=$(mib get LAN_DHCP_POOL_START 2>/dev/null \
            | busybox grep "=" | busybox cut -d'=' -f2- | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        DHCP_POOL_END=$(mib get LAN_DHCP_POOL_END 2>/dev/null \
            | busybox grep "=" | busybox cut -d'=' -f2- | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        DHCP_MASK=$(mib get DHCP_SUBNET_MASK 2>/dev/null \
            | busybox grep "=" | busybox cut -d'=' -f2- | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        DHCP_GW=$(mib get LAN_DHCP_GATEWAY 2>/dev/null \
            | busybox grep "=" | busybox cut -d'=' -f2- | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        DHCP_LEASE=$(mib get LAN_DHCP_LEASE 2>/dev/null \
            | busybox grep "=" | busybox cut -d'=' -f2- | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        DHCP_DOMAIN=$(mib get LAN_DHCP_DOMAIN 2>/dev/null \
            | busybox grep "=" | busybox cut -d'=' -f2- | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        DHCP_DNS_OPT=$(mib get LAN_DHCP_DNS_OPT 2>/dev/null \
            | busybox grep "=" | busybox cut -d'=' -f2- | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        DHCP_DNS1=$(mib get DHCPS_DNS1 2>/dev/null \
            | busybox grep "=" | busybox cut -d'=' -f2- | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        DHCP_DNS2=$(mib get DHCPS_DNS2 2>/dev/null \
            | busybox grep "=" | busybox cut -d'=' -f2- | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        DHCP_DNS3=$(mib get DHCPS_DNS3 2>/dev/null \
            | busybox grep "=" | busybox cut -d'=' -f2- | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')

        # "enabled" now means the DHCP *server* is the active mode; relay and
        # br0-client mode have their own values below. Unset/unknown = server,
        # matching dhcp_control.sh.
        case "$DHCP_MODE_VAL" in
            0|1|3) DHCP_MODE_NUM="$DHCP_MODE_VAL" ;;
            *)     DHCP_MODE_NUM=2 ;;
        esac
        DHCP_ENABLED=false
        [ "$DHCP_MODE_NUM" = "2" ] && DHCP_ENABLED=true

        DHCP_RELAY_SRV=$(mib get DHCPS 2>/dev/null \
            | busybox grep "=" | busybox cut -d'=' -f2- | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        [ "$DHCP_RELAY_SRV" = "0.0.0.0" ] && DHCP_RELAY_SRV=""

        # What br0 actually has right now (in client mode this is the lease).
        BR0_TXT=$(/bin/ifconfig br0 2>/dev/null)
        BR0_IP=$(printf '%s' "$BR0_TXT" | busybox grep -o 'inet \(addr:\)\?[0-9.]*' | busybox grep -o '[0-9.]*' | busybox head -n 1)
        BR0_MASK=$(printf '%s' "$BR0_TXT" | busybox grep -o '\(Mask:\|netmask \)[0-9.]*' | busybox grep -o '[0-9.]*' | busybox head -n 1)

        [ -z "$DHCP_LEASE" ]  && DHCP_LEASE="86400"
        [ -z "$DHCP_MASK" ]   && DHCP_MASK="255.255.255.0"
        [ -z "$DHCP_DOMAIN" ] && DHCP_DOMAIN="bbrouter"

        ESC_DOMAIN=$(printf '%s' "$DHCP_DOMAIN" | busybox sed 's/\\/\\\\/g; s/"/\\"/g')

        # Surface any pending dhcp_enable revert the same way lan_status/status do,
        # so the UI can reflect it if/when it's wired up to show a countdown.
        DHCP_PENDING=false
        DHCP_REMAINING=0
        if [ -f "$DHCP_REVERT_PENDING" ] && [ -f "$DHCP_REVERT_START" ]; then
            D_START=$(cat "$DHCP_REVERT_START")
            D_NOW=$(date +%s)
            D_ELAPSED=$((D_NOW - D_START))
            DHCP_REMAINING=$((DHCP_REVERT_TIMEOUT - D_ELAPSED))
            [ "$DHCP_REMAINING" -lt 0 ] && DHCP_REMAINING=0
            DHCP_PENDING=true
        fi

        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        printf '{"enabled":%s,"pool_start":"%s","pool_end":"%s","mask":"%s","gateway":"%s","lease":%s,"domain":"%s","dns_opt":%s,"dns1":"%s","dns2":"%s","dns3":"%s","pending":%s,"remaining":%d,"mode":%d,"relay_server":"%s","br0_ip":"%s","br0_mask":"%s"}' \
            "$DHCP_ENABLED" "$DHCP_POOL_START" "$DHCP_POOL_END" "$DHCP_MASK" "$DHCP_GW" \
            "$DHCP_LEASE" "$ESC_DOMAIN" "${DHCP_DNS_OPT:-0}" "$DHCP_DNS1" "$DHCP_DNS2" "$DHCP_DNS3" \
            "$DHCP_PENDING" "$DHCP_REMAINING" \
            "$DHCP_MODE_NUM" "$DHCP_RELAY_SRV" "$BR0_IP" "$BR0_MASK"
        exit 0
    fi

    # --- action=wlan_card: what the dashboard's WLAN card shows, both bands in one answer ---
    # The card used wlanbasic.cgi?action=status (every setting of every WiFi name, one `mib get` with four helpers each): over 900
    # programs every 10 s, the large CPU spikes while the dashboard was open. Here one mib and one awk do it.
    # `mib get` takes many names. The PGN6401V prints "TABLE.N:" above each value, the M2-2050-G40 only "ssid=...", so the record
    # number is told by the order: ssid is asked first for every record, and a WLAN1_ name comes before the 2.4 GHz table.
    if qs_has "action=wlan_card"; then
        WC_Q=""
        for WC_B in "" 1; do
            WC_Q="$WC_Q ${WC_B:+WLAN${WC_B}_}CHANNEL ${WC_B:+WLAN${WC_B}_}AUTO_CHANNEL"
            for WC_I in 0 1 2 3 4 5; do
                WC_T="WLAN${WC_B}_MBSSIB_TBL.$WC_I"
                WC_Q="$WC_Q $WC_T.ssid $WC_T.wlanDisabled $WC_T.encrypt $WC_T.wpaAuth"
            done
        done
        # live values of the driver; a file that is not there is left out (awk would stop at it)
        set --; WC_HAVE=" "
        for WC_B in 0 1; do
            for WC_F in mib_rf mib_11n; do
                [ -r "/proc/wlan$WC_B/$WC_F" ] && set -- "$@" "/proc/wlan$WC_B/$WC_F"
            done
            for WC_F in mib_bssdesc mib_auth; do
                [ -r "/proc/wlan$WC_B-vxd/$WC_F" ] && set -- "$@" "/proc/wlan$WC_B-vxd/$WC_F"
            done
            for WC_I in "" -vap0 -vap1 -vap2 -vap3; do
                WC_F="wlan$WC_B$WC_I"
                [ -r "/proc/$WC_F/sta_info" ] && { set -- "$@" "/proc/$WC_F/sta_info"; WC_HAVE="$WC_HAVE$WC_F "; }
            done
        done
        printf "Status: 200 OK\r\nContent-Type: application/json\r\nCache-Control: no-store\r\n\r\n"
        mib get $WC_Q 2>/dev/null | busybox awk -v have="$WC_HAVE" '
            function esc(s,   i, c, o) {
                for (i = 1; i <= length(s); i++) {
                    c = substr(s, i, 1)
                    if (c == "\\" || c == "\"") o = o "\\" c
                    else o = o (c < " " ? " " : c)
                }
                return o
            }
            function int0(v, d) { return v ~ /^-?[0-9]+$/ ? v + 0 : d }
            BEGIN { b = 0; k[0] = k[1] = -1 }
            { sub(/\r$/, "") }
            FILENAME == "-" || FILENAME == "" {
                if ($0 ~ /^WLAN1_/) b = 1
                p = index($0, "="); if (!p) next
                key = substr($0, 1, p - 1); val = substr($0, p + 1)
                sub(/[ \t]+$/, "", key); sub(/^[ \t]+/, "", val); sub(/[ \t]+$/, "", val)
                if (key == "ssid") k[b]++
                sub(/^WLAN1_/, "", key); m[b, k[b], key] = val
                if (key == "CHANNEL" || key == "AUTO_CHANNEL") m[b, "r", key] = val
                next
            }
            {
                split(FILENAME, f, "/"); w = f[3]
                if (f[4] == "sta_info") {
                    if ($0 ~ /^[ \t]*hwaddr:/) { v = $0; sub(/^[^:]*:[ \t]*/, "", v); gsub(/[^0-9a-fA-F]/, "", v); if (length(v) == 12) sta[w]++ }
                    next
                }
                p = index($0, ":"); if (!p) next
                key = substr($0, 1, p - 1); sub(/^[ \t]+/, "", key)
                if ((w, f[4], key) in l) next           # the first one counts
                val = substr($0, p + 1); sub(/^[ \t]+/, "", val); l[w, f[4], key] = val
            }
            END {
                printf "{\"ok\":true"
                for (b = 0; b < 2; b++) {
                    if (k[b] < 0) continue              # no answer for this band: the card shows that
                    w = "wlan" b; x = w "-vxd"
                    bw = l[w, "mib_11n", "currBW(op)"]; sub(/[^0-9].*/, "", bw)
                    printf ",\"%s\":{\"channel\":%d,\"autoChannel\":%d,\"curChannel\":%d,\"curBw\":%d,\"stas\":[", (b ? "24" : "5"), \
                        int0(m[b, "r", "CHANNEL"], 6), int0(m[b, "r", "AUTO_CHANNEL"], 0), int0(l[w, "mib_rf", "dot11channel"], 0), int0(bw, 0)
                    for (i = 0; i < 5; i++) {
                        v = w (i ? "-vap" (i - 1) : "")
                        printf "%s%d", (i ? "," : ""), (index(have, " " v " ") ? sta[v] + 0 : -1)
                    }
                    printf "],\"ifaces\":["
                    for (i = 0; i < 6; i++) {
                        dis[i] = int0(m[b, i, "wlanDisabled"], 1)
                        printf "%s{\"idx\":%d,\"ssid\":\"%s\",\"disabled\":%d,\"encrypt\":%d%s}", (i ? "," : ""), i, esc(m[b, i, "ssid"]), dis[i], int0(m[b, i, "encrypt"], 0), \
                            (m[b, i, "wpaAuth"] == 1 && m[b, i, "encrypt"] ~ /^[246]$/ ? ",\"radius\":1" : "")
                    }
                    printf "]"
                    if (dis[5] == 0) {
                        v = l[x, "mib_bssdesc", "bssid"]; a = l[x, "mib_auth", "4-way status"]; sub(/[ \t]+$/, "", a)
                        t = a == "" ? "Unknown" : a == "0" ? "OK" : a == "14" ? "Wrong password (MIC failure)" : \
                            a == "15" ? "Handshake timeout (no reply from AP)" : "Failed (reason " a ")"
                        printf ",\"rep\":{\"connected\":%s,\"ssid\":\"%s\",\"channel\":%d,\"rssi\":%d,\"authStatus\":%d,\"authFinished\":%d,\"authText\":\"%s\"}", \
                            (v == "" || v ~ /^0+$/ ? "false" : "true"), esc(l[x, "mib_bssdesc", "ssid"]), l[x, "mib_bssdesc", "channel"] + 0, \
                            l[x, "mib_bssdesc", "rssi"] + 0, int0(a, -1), l[x, "mib_auth", "4-way finished"] + 0, esc(t)
                    }
                    printf "}"
                }
                printf "}"
            }' - "$@"
        exit 0
    fi

    # --- action=lan_leases: the addresses that the vendor's DHCP server (/bin/udhcpd) has given out, read-only ---
    # The server keeps its leases in memory and writes the file only when it gets SIGUSR1, which is also how the
    # stock web page does it. One record: MAC (16 bytes), IP (4), seconds left (4; 0 = expired, all ones = no end),
    # interface (4; 1 = Wi-Fi), device name (64), then fields that differ per build: 96 bytes in total on the
    # PGN6401V, 100 on the M2-2050-G40. The size is told by the first number of the IP, which must be the same in
    # every record; a layout that does not fit gives supported:false instead of wrong rows.
    if qs_has "action=lan_leases"; then
        LL_FILE=/var/udhcpd/udhcpd.leases
        LL_MODE=$(mib get DHCP_MODE 2>/dev/null | busybox sed -n 's/^[^=]*=[[:space:]]*\([0-9]*\).*/\1/p')
        case "$LL_MODE" in 0|1|3) ;; *) LL_MODE=2 ;; esac
        LL_RUN=false; LL_OUT='"supported":true,"leases":[]'
        if [ "$LL_MODE" = 2 ]; then
            LL_PID=$(busybox tr -cd '0-9' < /var/run/udhcpd.pid 2>/dev/null)
            # the signal would end any other program that has got this number since
            if [ -n "$LL_PID" ] && busybox grep -q udhcpd "/proc/$LL_PID/cmdline" 2>/dev/null; then
                LL_RUN=true
                kill -USR1 "$LL_PID" 2>/dev/null
                LL_I=0; LL_OLD=-1
                while [ "$LL_I" -lt 6 ]; do
                    busybox usleep 100000 2>/dev/null || sleep 1
                    LL_SZ=$(busybox wc -c < "$LL_FILE" 2>/dev/null)
                    [ "${LL_SZ:-0}" -gt 0 ] && [ "$LL_SZ" = "$LL_OLD" ] && break
                    LL_OLD=$LL_SZ; LL_I=$((LL_I + 1))
                done
                LL_OUT=$(busybox od -A n -v -t u1 "$LL_FILE" 2>/dev/null | busybox awk -v size="${LL_SZ:-0}" '
                    { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
                    function fits(s,   r) {
                        if (n % s || b[16] < 1 || b[16] > 223) return 0
                        for (r = s; r < n; r += s) if (b[r + 16] != b[16]) return 0
                        return 1
                    }
                    END {
                        if (n && fits(96)) s = 96
                        else if (n && fits(100)) s = 100
                        else if (n) for (t = 104; t <= 320 && !s; t += 4) if (fits(t)) s = t
                        if ((n && !s) || (!n && size > 0)) { printf "\"supported\":false,\"leases\":[]"; exit }
                        printf "\"supported\":true,\"leases\":["
                        for (r = 0; r < n; r += s) {
                            mac = ""; z = 0
                            for (i = 0; i < 6; i++) { mac = mac (i ? ":" : "") sprintf("%02x", b[r + i]); z += b[r + i] }
                            if (!z) continue        # an address the server found in use by another device
                            left = b[r+20] * 16777216 + b[r+21] * 65536 + b[r+22] * 256 + b[r+23]
                            if (left >= 4294967295) left = -1
                            name = ""
                            for (i = 28; i < 91 && b[r + i]; i++) {
                                c = b[r + i]
                                if (c == 34 || c == 92) name = name "\\" sprintf("%c", c)
                                else name = name (c > 31 && c < 127 ? sprintf("%c", c) : "?")
                            }
                            printf "%s{\"mac\":\"%s\",\"ip\":\"%d.%d.%d.%d\",\"name\":\"%s\",\"remaining\":%.0f,\"wifi\":%s}", \
                                sep, mac, b[r+16], b[r+17], b[r+18], b[r+19], name, left, (b[r+27] == 1 ? "true" : "false")
                            sep = ","
                        }
                        printf "]"
                    }')
                [ -n "$LL_OUT" ] || LL_OUT='"supported":false,"leases":[]'
            fi
        fi
        printf "Status: 200 OK\r\nContent-Type: application/json\r\nCache-Control: no-store\r\n\r\n"
        printf '{"ok":true,"mode":%s,"running":%s,%s}' "$LL_MODE" "$LL_RUN" "$LL_OUT"
        exit 0
    fi

    # --- action=syslog_get / syslog_lines: System > System Log (www2/sh/syslog_ctl.sh has the details) ---
    if qs_has "action=syslog_get"; then
        printf "Status: 200 OK\r\nContent-Type: application/json\r\nCache-Control: no-store\r\n\r\n"
        SL_V=$(for _k in SYSLOG MAXLOGLEN SYSLOG_LOG_LEVEL SYSLOG_MODE; do mib get "$_k" 2>/dev/null; done | busybox tr -d '\r ' | busybox awk -F= '
            $2 ~ /^[0-9]+$/ { v[$1] = $2 } END { if (!("SYSLOG" in v) || !("MAXLOGLEN" in v)) exit 1
            printf "\"on\":%s,\"size_kb\":%d,\"level\":%d,\"mode\":%d", v["SYSLOG"] == 1 ? "true" : "false", (v["MAXLOGLEN"] + 512) / 1024, v["SYSLOG_LOG_LEVEL"], v["SYSLOG_MODE"] }')
        if [ -z "$SL_V" ] || [ ! -x /bin/slogd ]; then printf '{"ok":false,"error":"This firmware has no log daemon"}'; exit 0; fi
        SL_OFF=""; [ -r /lmepisowifi/syslog.conf ] && read -r SL_OFF < /lmepisowifi/syslog.conf
        SL_OFF=$(printf '%s' "$SL_OFF" | busybox tr -cd 'A-Za-z0-9_/ -')
        SL_RUN=false; [ -e /var/run/syslogd.pid ] && read -r SL_P < /var/run/syslogd.pid && [ -d "/proc/$SL_P" ] && SL_RUN=true
        printf '{"ok":true,%s,"running":%s,"off":"%s"}' "$SL_V" "$SL_RUN" "$SL_OFF"
        exit 0
    fi
    if qs_has "action=syslog_lines"; then   # the lines as slogd wrote them, oldest first
        printf "Status: 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\n\r\n"
        cat /var/log/messages.old /var/log/messages 2>/dev/null
        exit 0
    fi

    # --- action=lan_opts: IGMP snooping and Ethernet to Wireless blocking, as on the stock LAN page (null: not in this firmware) ---
    if qs_has "action=lan_opts"; then
        LO_MP=$(mib get MP_MODE 2>/dev/null | busybox sed -n 's/^[^=]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p')
        LO_BL=$(mib get WLAN_BLOCK_ETH2WIR 2>/dev/null | busybox sed -n 's/^[^=]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p')
        LO_I=null; LO_B=null
        if [ -n "$LO_MP" ]; then LO_I=false; [ $((LO_MP & 4)) -ne 0 ] && LO_I=true; fi
        if [ -n "$LO_BL" ]; then LO_B=false; [ "$LO_BL" != 0 ] && LO_B=true; fi
        printf "Status: 200 OK\r\nContent-Type: application/json\r\nCache-Control: no-store\r\n\r\n"
        printf '{"ok":true,"igmp":%s,"block":%s}' "$LO_I" "$LO_B"
        exit 0
    fi

    # --- action=bridge_get: MAC ageing time and spanning tree of the LAN bridge: saved, and as it runs now ---
    if qs_has "action=bridge_get"; then
        BR_A=$(mib_num BR_AGEING_TIME); BR_S=$(mib_num BR_STP_ENABLED); BR_LA=0; BR_LS=0
        [ -r /sys/class/net/br0/bridge/ageing_time ] && read -r BR_LA < /sys/class/net/br0/bridge/ageing_time
        [ -r /sys/class/net/br0/bridge/stp_state ] && read -r BR_LS < /sys/class/net/br0/bridge/stp_state
        printf 'Status: 200 OK\r\nContent-Type: application/json\r\nCache-Control: no-store\r\n\r\n{"ok":true,"age":%s,"stp":%s,"live_age":%s,"live_stp":%s}' \
            "${BR_A:-null}" "${BR_S:-null}" "$((BR_LA / 100))" "$([ "$BR_LS" = 0 ] && echo 0 || echo 1)"
        exit 0
    fi
    # --- action=bridge_macs: which device is behind which port, on the LAN's and the hotspot's bridge ---
    if qs_has "action=bridge_macs"; then
        printf 'Status: 200 OK\r\nContent-Type: application/json\r\nCache-Control: no-store\r\n\r\n'
        for _b in br0 br1; do
            [ -d /sys/class/net/$_b/brif ] || continue
            for _p in /sys/class/net/$_b/brif/*; do [ -r "$_p/port_no" ] && read -r _n < "$_p/port_no" && echo "P $_b $((_n)) ${_p##*/}"; done
            echo "B $_b"; /bin/brctl showmacs $_b 2>/dev/null
        done | busybox awk '
            BEGIN { printf "{\"ok\":true,\"entries\":[" }
            $1 == "P" { p[$2 " " $3] = $4; next }
            $1 == "B" { b = $2; next }
            $2 ~ /^[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F:]+$/ && length($2) == 17 {
                n = p[b " " ($1 + 0)]; if (n == "") n = "port " ($1 + 0); gsub(/[^A-Za-z0-9._ -]/, "", n)
                printf "%s{\"mac\":\"%s\",\"port\":\"%s\",\"br\":\"%s\",\"local\":%s,\"age\":%d}", s, tolower($2), n, b, ($3 == "yes" ? "true" : "false"), $4 + 0
                s = ","
            }
            END { printf "]}" }'
        exit 0
    fi
    # --- action=loop_get: the vendor's loop detection (/bin/loopback) on the LAN ports ---
    if qs_has "action=loop_get"; then
        printf 'Status: 200 OK\r\nContent-Type: application/json\r\nCache-Control: no-store\r\n\r\n'
        LD_ON=$(mib_num LBD_ENABLE)
        if [ -z "$LD_ON" ] || [ ! -x /bin/loopback ]; then printf '{"ok":false,"error":"This firmware has no loop detection"}'; exit 0; fi
        LD_N=$(mib get LBD_VLAN_TBL.NUM 2>/dev/null | busybox sed -n 's/.*NUM=\([0-9]*\).*/\1/p'); LD_V=""; LD_I=0
        while [ $LD_I -lt "${LD_N:-0}" ]; do LD_V="$LD_V${LD_V:+,}$(mib_num LBD_VLAN_TBL.$LD_I.vid)"; LD_I=$((LD_I + 1)); done
        LD_RUN=false
        if [ "$(mib_num PON_MODE)" = 2 ]; then      # EPON: the OAM daemon does it, and answers in a file
            [ "$LD_ON" = 1 ] && LD_RUN=true
            oamcli get ctc loopdetect >/dev/null 2>&1; LD_P=$(busybox awk '$1 ~ /^[0-9]$/ { printf "%s%d", s, ($5 > 0); s = "," }' /tmp/loopdetect 2>/dev/null)
        else
            [ -r /var/run/loopback.pid ] && read -r LD_PID < /var/run/loopback.pid && [ -d "/proc/$LD_PID" ] && LD_RUN=true
            LD_P=$(mib get LBD_PORT_STATUS 2>/dev/null | busybox sed -n 's/^[^=]*=//p' | busybox awk '{ n = split($0, a, /[ ,]+/); for (i = 1; i <= n; i++) if (a[i] ~ /^[0-9]+$/) { printf "%s%d", s, a[i]; s = "," } }')
        fi
        LD_T=$(mib_num LBD_ETHER_TYPE)
        printf '{"ok":true,"on":%s,"every":%s,"retry":%s,"type":"%04X","vlans":"%s","running":%s,"ports":[%s]}' "$LD_ON" "$(mib_num LBD_EXIST_PERIOD)" \
            "$(mib_num LBD_CANCEL_PERIOD)" "${LD_T:-65530}" "$LD_V" "$LD_RUN" "$LD_P"
        exit 0
    fi

    # --- action=arp_table: the router's IPv4 neighbours, read-only ---
    # /proc/net/arp has the list; `ip neigh` adds how recently the device answered (REACHABLE, STALE, ...).
    if qs_has "action=arp_table"; then
        printf "Status: 200 OK\r\nContent-Type: application/json\r\nCache-Control: no-store\r\n\r\n"
        { ip -4 neigh show 2>/dev/null; echo "=="; cat /proc/net/arp 2>/dev/null; } | busybox awk '
            BEGIN { printf "{\"ok\":true,\"entries\":[" }
            $1 == "==" { list = 1; next }
            !list { if ($2 == "dev" && $NF ~ /^[A-Z]+$/) st[$1 " " $3] = $NF; next }
            $1 !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ { next }
            {
                dev = $NF; gsub(/[^A-Za-z0-9._:@-]/, "", dev); mac = tolower($4); s = st[$1 " " $NF]
                if (mac !~ /^[0-9a-f:]+$/) mac = ""
                if (s == "") s = ($3 == "0x0" ? "INCOMPLETE" : ($3 == "0x6" ? "PERMANENT" : ""))
                if ($3 == "0x0" || mac == "00:00:00:00:00:00") mac = ""
                printf "%s{\"ip\":\"%s\",\"mac\":\"%s\",\"dev\":\"%s\",\"state\":\"%s\"}", sep, $1, mac, dev, s
                sep = ","
            }
            END { printf "]}" }'
        exit 0
    fi

    # --- action=dhcp_confirm: client acknowledged, cancel the DHCP enable/disable revert ---
    if qs_has "action=dhcp_confirm"; then
        rm -f "$DHCP_REVERT_PENDING" "$DHCP_REVERT_MODE" "$DHCP_REVERT_START" "$DHCP_REVERT_RELAY"
        printf "Status: 200 OK\r\n"
        printf "Content-Type: text/plain\r\n\r\n"
        printf "confirmed"
        exit 0
    fi

    # --- action=gpon_status: return GPON SN, LOID, LOID password, PLOAM password ---
    if qs_has "action=gpon_status"; then
        G_SN=$(mib get GPON_SN 2>/dev/null \
            | busybox grep "=" \
            | busybox cut -d'=' -f2- \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        G_LOID=$(mib get LOID 2>/dev/null \
            | busybox grep "=" \
            | busybox cut -d'=' -f2- \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        G_LOID_PW=$(mib get LOID_PASSWD 2>/dev/null \
            | busybox grep "=" \
            | busybox cut -d'=' -f2- \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        G_PLOAM=$(mib get GPON_PLOAM_PASSWD 2>/dev/null \
            | busybox grep "=" \
            | busybox cut -d'=' -f2- \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        G_PON_MODE=$(mib get PON_MODE 2>/dev/null \
            | busybox grep "=" \
            | busybox cut -d'=' -f2 \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        G_PON_AUTO=$(mib get PON_MODE_AUTO_CHECK_ENABLE 2>/dev/null \
            | busybox grep "=" \
            | busybox cut -d'=' -f2 \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        [ -z "$G_PON_MODE" ] && G_PON_MODE=1
        [ -z "$G_PON_AUTO" ] && G_PON_AUTO=1
        ESC_SN=$(printf '%s' "$G_SN"     | busybox sed 's/\\/\\\\/g; s/"/\\"/g')
        ESC_LOID=$(printf '%s' "$G_LOID" | busybox sed 's/\\/\\\\/g; s/"/\\"/g')
        ESC_LPWD=$(printf '%s' "$G_LOID_PW" | busybox sed 's/\\/\\\\/g; s/"/\\"/g')
        ESC_PLOAM=$(printf '%s' "$G_PLOAM"  | busybox sed 's/\\/\\\\/g; s/"/\\"/g')
        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        printf '{"gpon_sn":"%s","loid":"%s","loid_passwd":"%s","ploam_passwd":"%s","pon_mode":%s,"pon_auto":%s}' \
            "$ESC_SN" "$ESC_LOID" "$ESC_LPWD" "$ESC_PLOAM" "$G_PON_MODE" "$G_PON_AUTO"
        exit 0
    fi

    # --- action=omci_cfg_get: current values of the editable OMCI MIB settings ---
    if qs_has "action=omci_cfg_get"; then
        _omci_mib() {
            mib get "$1" 2>/dev/null \
                | busybox grep "=" \
                | busybox cut -d'=' -f2- \
                | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
        }
        _omci_jstr() {
            busybox head -c 6144 \
                | busybox tr -d '\000-\010\013-\037' \
                | busybox tr '\t' ' ' \
                | busybox sed 's/\\/\\\\/g; s/"/\\"/g' \
                | busybox sed ':a;N;$!ba;s/\n/\\n/g'
        }
        # name key -> "name":{"ok":<key exists on this build>,"v":"<value>"}
        _omci_fld() {
            _R=$(mib get "$2" 2>/dev/null | busybox grep "=" | busybox head -n1)
            if [ -n "$_R" ]; then
                _V=$(printf '%s' "$_R" | busybox cut -d'=' -f2- | busybox tr -d '\r\n' \
                    | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | _omci_jstr)
                printf '"%s":{"ok":true,"v":"%s"}' "$1" "$_V"
            else
                printf '"%s":{"ok":false,"v":""}' "$1"
            fi
        }

        OMCI_RUNNING=false
        busybox pidof omci_app >/dev/null 2>&1 && OMCI_RUNNING=true
        G_PON_MODE=$(_omci_mib PON_MODE)
        G_PON_AUTO=$(_omci_mib PON_MODE_AUTO_CHECK_ENABLE)
        [ -z "$G_PON_MODE" ] && G_PON_MODE=1
        [ -z "$G_PON_AUTO" ] && G_PON_AUTO=1

        OC_FIELDS=""
        OC_SEP=""
        while read -r _N _K; do
            OC_FIELDS="${OC_FIELDS}${OC_SEP}$(_omci_fld "$_N" "$_K")"
            OC_SEP=","
        done <<'EOF_OMCI_FIELDS'
dbg_level OMCI_DBGLVL
logfile OMCI_LOGFILE
logfile_mask OMCI_LOGFILE_MASK
dual_mgmt DUAL_MGMT_MODE
veip_slot OMCI_VEIP_SLOT_ID
sw_ver1 OMCI_SW_VER1
sw_ver2 OMCI_SW_VER2
vpc OMCI_VENDOR_PRODUCT_CODE
tm_opt OMCI_TM_OPT
custom_bdp OMCI_CUSTOM_BDP
custom_rdp OMCI_CUSTOM_RDP
custom_mcast OMCI_CUSTOM_MCAST
custom_me OMCI_CUSTOM_ME
vlan_cfg_type VLAN_CFG_TYPE
vlan_manu_mode VLAN_MANU_MODE
vlan_manu_vid VLAN_MANU_TAG_VID
vlan_manu_pri VLAN_MANU_TAG_PRI
EOF_OMCI_FIELDS

        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        printf '{"pon_mode":%s,"pon_auto":%s,"omci_running":%s,%s}' \
            "$G_PON_MODE" "$G_PON_AUTO" "$OMCI_RUNNING" "$OC_FIELDS"
        exit 0
    fi

    # --- action=omci_info: read-only OMCI information (omci_app state, ONU state,
    #     OLT-G / ONT-G / ONT2-G / software-image MEs, OMCI launch config) ---
    if qs_has "action=omci_info"; then
        # Same trimmed "mib get" parse used everywhere else in this file
        _omci_mib() {
            mib get "$1" 2>/dev/null \
                | busybox grep "=" \
                | busybox cut -d'=' -f2- \
                | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
        }
        # stdin -> JSON-safe string body (no surrounding quotes): drops control
        # chars, folds tabs, escapes \ and ", joins lines with a literal \n
        _omci_jstr() {
            busybox head -c 6144 \
                | busybox tr -d '\000-\010\013-\037' \
                | busybox tr '\t' ' ' \
                | busybox sed 's/\\/\\\\/g; s/"/\\"/g' \
                | busybox sed ':a;N;$!ba;s/\n/\\n/g'
        }

        # omcicli talks to omci_app over a local socket, so only call it while
        # omci_app is alive, and bound each call when busybox has `timeout`.
        OMCI_RUNNING=false
        busybox pidof omci_app >/dev/null 2>&1 && OMCI_RUNNING=true
        OMCI_CLI_OK=false
        type omcicli >/dev/null 2>&1 && OMCI_CLI_OK=true

        OMCI_TMO=""
        if busybox timeout 1 true 2>/dev/null; then
            OMCI_TMO="busybox timeout 3"
        fi

        _omci_cli() {
            if [ "$OMCI_RUNNING" = "true" ] && [ "$OMCI_CLI_OK" = "true" ]; then
                $OMCI_TMO omcicli "$@" 2>&1
            fi
        }

        # ONU state (O1..O7) from the GPON driver
        OMCI_ONU_RAW=$(diag gpon get onu-state 2>/dev/null | busybox tr -d '\r')
        OMCI_ONU=$(printf '%s' "$OMCI_ONU_RAW" | busybox sed -n 's/.*\(O[1-7][0-9]*\).*/\1/p' | busybox head -n1)

        # OMCI launch configuration (same keys/decoding as /etc/runomci.sh)
        OC_DEVTYPE=$(_omci_mib DEVICE_TYPE)
        case "$OC_DEVTYPE" in
            0) OC_DEVTYPE_TXT="bridge" ;;
            1) OC_DEVTYPE_TXT="router" ;;
            2) OC_DEVTYPE_TXT="hybrid" ;;
            *) OC_DEVTYPE_TXT="" ;;
        esac
        OC_DUAL=$(_omci_mib DUAL_MGMT_MODE)
        case "$OC_DUAL" in
            0) OC_DUAL_TXT="disable" ;;
            1) OC_DUAL_TXT="enable_wq" ;;
            2) OC_DUAL_TXT="enable_bc_mc" ;;
            3) OC_DUAL_TXT="enable_wq_bc_mc" ;;
            *) OC_DUAL_TXT="" ;;
        esac
        OC_VEIP=$(_omci_mib OMCI_VEIP_SLOT_ID)
        OC_DBG=$(_omci_mib OMCI_DBGLVL)

        # omcicli "get" series
        OC_LOIDAUTH=$(_omci_cli get loidauth | _omci_jstr)
        OC_AUTHUP=$(_omci_cli get authuptime | _omci_jstr)

        # ME dumps: OLT-G 131, ONT-G 256, ONT2-G 257, Software image 7
        OC_OLTG=$(_omci_cli mib get 131 | _omci_jstr)
        OC_ONTG=$(_omci_cli mib get 256 | _omci_jstr)
        OC_ONT2G=$(_omci_cli mib get 257 | _omci_jstr)
        OC_SWIMG=$(_omci_cli mib get 7 | _omci_jstr)

        ESC_ONU_RAW=$(printf '%s' "$OMCI_ONU_RAW" | _omci_jstr)
        ESC_OC_VEIP=$(printf '%s' "$OC_VEIP" | _omci_jstr)
        ESC_OC_DBG=$(printf '%s' "$OC_DBG" | _omci_jstr)

        G_PON_MODE=$(_omci_mib PON_MODE)
        G_PON_AUTO=$(_omci_mib PON_MODE_AUTO_CHECK_ENABLE)
        [ -z "$G_PON_MODE" ] && G_PON_MODE=1
        [ -z "$G_PON_AUTO" ] && G_PON_AUTO=1

        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        printf '{"pon_mode":%s,"pon_auto":%s,"omci_running":%s,"omcicli":%s,"onu_state":"%s","onu_state_raw":"%s","device_type":"%s","dual_mgmt":"%s","veip_slot":"%s","dbg_level":"%s","loid_auth":"%s","auth_uptime":"%s","olt_g":"%s","ont_g":"%s","ont2_g":"%s","sw_image":"%s"}' \
            "$G_PON_MODE" "$G_PON_AUTO" "$OMCI_RUNNING" "$OMCI_CLI_OK" "$OMCI_ONU" "$ESC_ONU_RAW" \
            "$OC_DEVTYPE_TXT" "$OC_DUAL_TXT" "$ESC_OC_VEIP" "$ESC_OC_DBG" \
            "$OC_LOIDAUTH" "$OC_AUTHUP" "$OC_OLTG" "$OC_ONTG" "$OC_ONT2G" "$OC_SWIMG"
        exit 0
    fi

    # --- action=epon_status: return EPON LOID, LOID password and the LLID/MAC table ---
    if qs_has "action=epon_status"; then
        E_LOID=$(mib get LOID 2>/dev/null \
            | busybox grep "=" \
            | busybox cut -d'=' -f2- \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        E_LOID_PW=$(mib get LOID_PASSWD 2>/dev/null \
            | busybox grep "=" \
            | busybox cut -d'=' -f2- \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        E_PON_MODE=$(mib get PON_MODE 2>/dev/null \
            | busybox grep "=" \
            | busybox cut -d'=' -f2 \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        E_PON_AUTO=$(mib get PON_MODE_AUTO_CHECK_ENABLE 2>/dev/null \
            | busybox grep "=" \
            | busybox cut -d'=' -f2 \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        [ -z "$E_PON_MODE" ] && E_PON_MODE=1
        [ -z "$E_PON_AUTO" ] && E_PON_AUTO=1
        ESC_ELOID=$(printf '%s' "$E_LOID"    | busybox sed 's/\\/\\\\/g; s/"/\\"/g')
        ESC_ELPWD=$(printf '%s' "$E_LOID_PW" | busybox sed 's/\\/\\\\/g; s/"/\\"/g')

        # LLID table: configured MAC comes from the EPON_LLID_TBL mib chain
        # (created at first boot, one record per LLID the chip supports);
        # live LLID value + registration state come from the switch driver.
        E_NUM=$(mib get EPON_LLID_TBL.NUM 2>/dev/null \
            | busybox grep "=" | busybox cut -d'=' -f2 | busybox tr -cd '0-9')
        [ -z "$E_NUM" ] && E_NUM=0
        [ "$E_NUM" -gt 8 ] && E_NUM=8
        E_DIAG=$(diag epon get llid-table 2>/dev/null)
        E_ENTRIES=""
        E_SEP=""
        E_I=0
        while [ "$E_I" -lt "$E_NUM" ]; do
            E_LINE=$(printf '%s\n' "$E_DIAG" | busybox grep "idx:$E_I " | busybox head -n1)
            E_LLID=$(printf '%s' "$E_LINE" | busybox sed -n 's/.*LLID:[[:space:]]*\([0-9]*\).*/\1/p')
            E_VALID=$(printf '%s' "$E_LINE" | busybox sed -n 's/.*valid:\([0-9]*\).*/\1/p')
            [ -z "$E_LLID" ] && E_LLID=0
            [ -z "$E_VALID" ] && E_VALID=0
            # BYTE6 mib members print as 12 plain hex digits -> aa:bb:cc:dd:ee:ff
            E_MAC=$(mib get "EPON_LLID_TBL.$E_I.macAddr" 2>/dev/null \
                | busybox grep "=" | busybox cut -d'=' -f2- \
                | busybox tr -cd '0-9a-fA-F' | busybox tr 'A-F' 'a-f')
            if [ "${#E_MAC}" = "12" ]; then
                E_MAC=$(printf '%s' "$E_MAC" | busybox sed 's/\(..\)\(..\)\(..\)\(..\)\(..\)\(..\)/\1:\2:\3:\4:\5:\6/')
            else
                # mib unreadable -> fall back to what the driver reports
                E_MAC=$(printf '%s' "$E_LINE" | busybox sed -n 's/.*mac-address:\([0-9A-Fa-f:]*\).*/\1/p' | busybox tr 'A-F' 'a-f')
                [ "${#E_MAC}" = "17" ] || E_MAC=""
            fi
            E_ENTRIES="${E_ENTRIES}${E_SEP}{\"idx\":$E_I,\"llid\":$E_LLID,\"valid\":$E_VALID,\"mac\":\"$E_MAC\"}"
            E_SEP=","
            E_I=$((E_I + 1))
        done

        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        printf '{"loid":"%s","loid_passwd":"%s","llids":[%s],"pon_mode":%s,"pon_auto":%s}' \
            "$ESC_ELOID" "$ESC_ELPWD" "$E_ENTRIES" "$E_PON_MODE" "$E_PON_AUTO"
        exit 0
    fi

    # --- action=static: static system info (hostname, firmware, kernel, GPON, MAC, HW S/N) ---
    if qs_has "action=static"; then
        SW_ACTIVE=$(nv getenv sw_active 2>/dev/null \
            | busybox cut -d'=' -f2 \
            | busybox tr -d '\r\n')
        SW_VERSION=$(nv getenv "sw_version${SW_ACTIVE}" 2>/dev/null \
            | busybox cut -d'=' -f2 \
            | busybox tr -d '\r\n')
        KERNEL=$(busybox uname -r 2>/dev/null | busybox tr -d '\r\n')
        ARCH=$(busybox uname -m 2>/dev/null   | busybox tr -d '\r\n')
        HOSTNAME=$(busybox hostname 2>/dev/null | busybox tr -d '\r\n')
        GPON_SN=$(mib get GPON_SN 2>/dev/null \
            | busybox grep "=" \
            | busybox cut -d'=' -f2 \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        MAC_RAW=$(mib get ELAN_MAC_ADDR 2>/dev/null \
            | busybox grep "=" \
            | busybox cut -d'=' -f2 \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        MAC=$(echo "$MAC_RAW" \
            | busybox sed 's/\(..\)\(..\)\(..\)\(..\)\(..\)\(..\)/\1:\2:\3:\4:\5:\6/' \
            | busybox tr 'a-z' 'A-Z')
        [ "$LME_ROLE" != user ] || GPON_SN=""      # with it another device can take over the line, so it stays with the GPON page
        HW_SN=$(mib get HW_SERIAL_NO 2>/dev/null \
            | busybox grep "=" \
            | busybox cut -d'=' -f2- \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        ESC_HW_SN=$(printf '%s' "$HW_SN" | busybox sed 's/\\/\\\\/g; s/"/\\"/g')
        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        printf '{"hostname":"%s","sw_version":"%s","kernel":"%s","arch":"%s","gpon_sn":"%s","mac":"%s","hw_serial_no":"%s"}' \
            "$HOSTNAME" "$SW_VERSION" "$KERNEL" "$ARCH" "$GPON_SN" "$MAC" "$ESC_HW_SN"
        exit 0
    fi

    # --- action=sysinfo: what the router is made of (System > System Information) ---
    if qs_has "action=sysinfo"; then
        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        busybox sh /lmepisowifi/www2/sh/sysinfo.sh 2>/dev/null
        exit 0
    fi

    # --- action=dynamic: live system stats (date, uptime, load, RAM) ---
    if qs_has "action=dynamic"; then
        # Polled every 5s by the dashboard, so only date, uptime, free and df are executed;
        # everything else is parsed with shell builtins (this used to spawn ~25 processes).
        DATE_STR=$(busybox date 2>/dev/null)
        UPTIME_RAW=$(busybox uptime 2>/dev/null)
        # Uptime as "Xd Yh Zm" (leading zero units dropped: "3h 12m", "7m").
        # Built from /proc/uptime instead of parsing `uptime`'s output, which
        # prints "1:06" for under a day and "3 days, 4:12" after that.
        # (/proc/uptime is read with `read`, no awk: this runs every 5 s.)
        UP_SECS=
        [ -r /proc/uptime ] && read -r UP_SECS _up_rest < /proc/uptime
        UP_SECS=${UP_SECS%%.*}
        case "$UP_SECS" in ''|*[!0-9]*) UP_SECS="" ;; esac
        if [ -n "$UP_SECS" ]; then
            UP_D=$((UP_SECS / 86400))
            UP_H=$(((UP_SECS % 86400) / 3600))
            UP_M=$(((UP_SECS % 3600) / 60))
            if [ "$UP_D" -gt 0 ]; then
                UPTIME_STR="${UP_D}d ${UP_H}h ${UP_M}m"
            elif [ "$UP_H" -gt 0 ]; then
                UPTIME_STR="${UP_H}h ${UP_M}m"
            else
                UPTIME_STR="${UP_M}m"
            fi
        else
            case "$UPTIME_RAW" in
                *"up "*) _u=${UPTIME_RAW##*up }; _u=${_u%%,*} ;;
                *)       _u=$UPTIME_RAW ;;
            esac
            _trim "$_u"; UPTIME_STR=$_T
        fi
        LOAD_STR=${UPTIME_RAW##*load average: }
        _trim "${LOAD_STR%%,*}"; LOAD1=$_T
        _r=${LOAD_STR#*,}; _trim "${_r%%,*}"; LOAD5=$_T
        _r=${_r#*,};       _trim "${_r%%,*}"; LOAD15=$_T
        # Kernel threads that always sleep in D are not load: take them off (the raw figures go to the
        # page as load_raw, for its tooltip). Nothing changes on a router that has none.
        LOAD_RAW="$LOAD1 $LOAD5 $LOAD15"
        kthread_d_count
        if [ "$KT_D" -gt 0 ]; then
            load_minus "$LOAD1" "$KT_D";  LOAD1=$LM
            load_minus "$LOAD5" "$KT_D";  LOAD5=$LM
            load_minus "$LOAD15" "$KT_D"; LOAD15=$LM
        fi
        FREE_OUT=$(busybox free 2>/dev/null)
        MEM_TOTAL_KB=; MEM_USED_KB=
        while read -r _l _t _u _f _sh _bc _av _rest; do
            if [ "$_l" = "Mem:" ]; then
                case "$_t" in ''|*[!0-9]*) break ;; esac
                case "$_av" in ''|*[!0-9]*) _av=0 ;; esac
                MEM_TOTAL_KB=$_t
                MEM_USED_KB=$((_t - _av))
                break
            fi
        done <<EOF
$FREE_OUT
EOF
        [ -z "$MEM_TOTAL_KB" ] && MEM_TOTAL_KB=1
        [ -z "$MEM_USED_KB"  ] && MEM_USED_KB=0
        MEM_TOTAL_MB=$((MEM_TOTAL_KB / 1024))
        MEM_USED_MB=$((MEM_USED_KB  / 1024))
        MEM_PCT=$((MEM_USED_KB * 100 / MEM_TOTAL_KB))
        # cat, not `read`: a shell's `read` takes one byte per call, and a sysctl file answers a read at
        # offset 1 with end-of-file, so `read` returned only the first digit ("262144" came back as "2").
        CT_COUNT=$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null)
        CT_MAX=$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null)
        case "$CT_COUNT" in *[!0-9]*) CT_COUNT= ;; esac
        case "$CT_MAX" in *[!0-9]*|0) CT_MAX= ;; esac
        [ -z "$CT_COUNT" ] && CT_COUNT=0
        [ -z "$CT_MAX"   ] && CT_MAX=1
        CT_PCT=$((CT_COUNT * 100 / CT_MAX))
        # --- CPU usage % (delta against the PREVIOUS action=dynamic poll) ---
        # This used to sample /proc/stat, `sleep 1`, then sample again —
        # blocking the request (and holding this CGI process, plus every
        # busybox applet it forks, open) for a full second on every single
        # call. index.html's dashboard polls action=dynamic every 5s for as
        # long as it's the open tab, so that 1-in-5-seconds of guaranteed
        # blocked CPU time was a real, page-specific load spike — it stopped
        # the instant you navigated to a page that doesn't poll this action.
        # /proc/stat's counters are cumulative since boot, so there's no need
        # to bracket them with a manufactured 1s window at all: diffing
        # against the previous poll's snapshot (already ~5s old, i.e. a
        # *longer*, less noisy window than the old 1s one) gives the same
        # kind of average with zero added latency. First call after a reboot
        # or a long-idle dashboard has no previous sample yet, so it reports
        # 0% for that one call and is accurate again from the next poll.
        CPU_PCT=0
        _CPU_PREV="/tmp/lme_cpu_prev"
        read -r _c U2 N2 S2 I2 W2 IR2 SI2 ST2 _rest2 < /proc/stat 2>/dev/null
        if [ -f "$_CPU_PREV" ]; then
            read -r U1 N1 S1 I1 W1 IR1 SI1 ST1 < "$_CPU_PREV" 2>/dev/null
            for v in U1 N1 S1 I1 W1 IR1 SI1 ST1 U2 N2 S2 I2 W2 IR2 SI2 ST2; do
                eval "[ -z \"\$$v\" ] && $v=0"
            done
            BUSY1=$((U1 + N1 + S1 + IR1 + SI1 + ST1))
            BUSY2=$((U2 + N2 + S2 + IR2 + SI2 + ST2))
            TOTAL1=$((BUSY1 + I1 + W1))
            TOTAL2=$((BUSY2 + I2 + W2))
            DTOTAL=$((TOTAL2 - TOTAL1))
            DBUSY=$((BUSY2 - BUSY1))
            [ "$DTOTAL" -gt 0 ] && CPU_PCT=$((DBUSY * 100 / DTOTAL))
            [ "$CPU_PCT" -lt 0 ]   && CPU_PCT=0
            [ "$CPU_PCT" -gt 100 ] && CPU_PCT=100
        fi
        printf '%s %s %s %s %s %s %s %s\n' "$U2" "$N2" "$S2" "$I2" "$W2" "$IR2" "$SI2" "$ST2" > "$_CPU_PREV" 2>/dev/null
        # --- Storage usage for the /lmepisowifi mount ---
        DISK_TOTAL_KB=; DISK_USED_KB=; DISK_AVAIL_KB=
        DISK_OUT=$(busybox df -k /lmepisowifi 2>/dev/null)
        {
            read -r _dh
            read -r _dfs DISK_TOTAL_KB DISK_USED_KB DISK_AVAIL_KB _dr
        } <<EOF
$DISK_OUT
EOF
        case "$DISK_TOTAL_KB" in *[!0-9]*) DISK_TOTAL_KB= ;; esac
        case "$DISK_USED_KB"  in *[!0-9]*) DISK_USED_KB=  ;; esac
        case "$DISK_AVAIL_KB" in *[!0-9]*) DISK_AVAIL_KB= ;; esac
        [ -z "$DISK_TOTAL_KB" ] && DISK_TOTAL_KB=1
        [ -z "$DISK_USED_KB"  ] && DISK_USED_KB=0
        [ -z "$DISK_AVAIL_KB" ] && DISK_AVAIL_KB=0
        DISK_TOTAL_MB=$((DISK_TOTAL_KB / 1024))
        DISK_USED_MB=$((DISK_USED_KB / 1024))
        DISK_AVAIL_MB=$((DISK_AVAIL_KB / 1024))
        DISK_PCT=$((DISK_USED_KB * 100 / DISK_TOTAL_KB))
        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        printf '{"date":"%s","uptime":"%s","load1":"%s","load5":"%s","load15":"%s","cpu_pct":%d,"mem_used_mb":%d,"mem_total_mb":%d,"mem_pct":%d,"disk_used_mb":%d,"disk_avail_mb":%d,"disk_total_mb":%d,"disk_pct":%d,"ct_count":%d,"ct_max":%d,"ct_pct":%d,"load_ignored":%d,"load_raw":"%s"}' \
            "$DATE_STR" "$UPTIME_STR" "$LOAD1" "$LOAD5" "$LOAD15" "$CPU_PCT" \
            "$MEM_USED_MB" "$MEM_TOTAL_MB" "$MEM_PCT" \
            "$DISK_USED_MB" "$DISK_AVAIL_MB" "$DISK_TOTAL_MB" "$DISK_PCT" \
            "$CT_COUNT" "$CT_MAX" "$CT_PCT" "$KT_D" "$LOAD_RAW"
        exit 0
    fi

    # --- action=sitesurvey_load: read existing /proc SS_Result, no scan trigger ---
    if qs_has "action=sitesurvey_load"; then
        IFACE=$(echo "$QUERY_STRING" | busybox sed -n 's/.*iface=\([^&]*\).*/\1/p' | busybox tr -d '\r\n')
        case "$IFACE" in
            wlan0|wlan1) ;;
            *) IFACE="wlan1" ;;
        esac
        # If a scan is already in progress, wait for it (up to 20s) before reading
        ss_wait "$IFACE"
        RESULT=$(ss_parse "$IFACE" "$RAW")
        RESULT=$(ss_finish "$IFACE" "$RESULT")
        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        printf '%s' "$RESULT"
        exit 0
    fi

    # --- action=sitesurvey_scan: trigger querysitesurvey, poll until ready, parse ---
    if qs_has "action=sitesurvey_scan"; then
        IFACE=$(echo "$QUERY_STRING" | busybox sed -n 's/.*iface=\([^&]*\).*/\1/p' | busybox tr -d '\r\n')
        case "$IFACE" in
            wlan0|wlan1) ;;
            *) IFACE="wlan1" ;;
        esac
        # The driver ignores at_ss without an error while the interface is down, while it chooses a channel, and after it joined a network
        # in client mode. SS_Result then still has the scan before: say so, do not pass it off as a new one.
        SCAN=refused; TRIES=0
        while [ $TRIES -lt 3 ]; do
            iwpriv "$IFACE" at_ss >/dev/null 2>&1
            RAW=$(cat "/proc/${IFACE}/SS_Result" 2>/dev/null)
            case "$RAW" in waitting*) SCAN=ok; break ;; esac
            TRIES=$((TRIES + 1)); [ $TRIES -lt 3 ] && busybox sleep 1
        done
        ss_wait "$IFACE" || SCAN=timeout
        RESULT=$(ss_parse "$IFACE" "$RAW")
        RESULT=$(ss_finish "$IFACE" "$RESULT" "$SCAN")
        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        printf '%s' "$RESULT"
        exit 0
    fi

    # --- action=pon_transceiver: return PON transceiver diagnostics as JSON ---
    if qs_has "action=pon_transceiver"; then
        BIAS=$(diag pon get transceiver bias-current 2>/dev/null \
            | busybox grep "Bias Current:" \
            | busybox sed 's/.*Bias Current:[[:space:]]*//' \
            | busybox tr -d '\r\n')
        RX=$(diag pon get transceiver rx-power 2>/dev/null \
            | busybox grep "Rx Power:" \
            | busybox sed 's/.*Rx Power:[[:space:]]*//' \
            | busybox sed 's/[[:space:]]*$//' \
            | busybox tr -d '\r\n')
        TX=$(diag pon get transceiver tx-power 2>/dev/null \
            | busybox grep "Tx Power:" \
            | busybox sed 's/.*Tx Power:[[:space:]]*//' \
            | busybox sed 's/[[:space:]]*$//' \
            | busybox tr -d '\r\n')
        TEMP=$(diag pon get transceiver temperature 2>/dev/null \
            | busybox grep "Temperature:" \
            | busybox sed 's/.*Temperature:[[:space:]]*//' \
            | busybox tr -d '\r\n')
        VOLT=$(diag pon get transceiver voltage 2>/dev/null \
            | busybox grep "Voltage:" \
            | busybox sed 's/.*Voltage:[[:space:]]*//' \
            | busybox tr -d '\r\n')
        [ -z "$BIAS" ] && BIAS="-"
        [ -z "$RX"   ] && RX="-"
        [ -z "$TX"   ] && TX="-"
        [ -z "$TEMP" ] && TEMP="-"
        [ -z "$VOLT" ] && VOLT="-"
        ESC_BIAS=$(printf '%s' "$BIAS" | busybox sed 's/\\/\\\\/g; s/"/\\"/g')
        ESC_RX=$(printf '%s' "$RX"    | busybox sed 's/\\/\\\\/g; s/"/\\"/g')
        ESC_TX=$(printf '%s' "$TX"    | busybox sed 's/\\/\\\\/g; s/"/\\"/g')
        ESC_TEMP=$(printf '%s' "$TEMP"| busybox sed 's/\\/\\\\/g; s/"/\\"/g')
        ESC_VOLT=$(printf '%s' "$VOLT"| busybox sed 's/\\/\\\\/g; s/"/\\"/g')
        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        printf '{"bias_current":"%s","rx_power":"%s","tx_power":"%s","temperature":"%s","voltage":"%s"}' \
            "$ESC_BIAS" "$ESC_RX" "$ESC_TX" "$ESC_TEMP" "$ESC_VOLT"
        exit 0
    fi

    # --- action=lan_link_status: physical link state from diag port get status ---
    # Returns speed/duplex/status for both LAN ports as reported by the switch.
    # Port 0 = LAN 1 (eth0.2), Port 1 = LAN 2 (eth0.3).
    if qs_has "action=lan_link_status"; then
        # Polled every 5s.  Each `diag` reply is now parsed with shell builtins (it used to take
        # 3 awk + 3 tr per port, plus 5 more awk for the byte counters); only the 2 diag calls remain.
        _CR=$(printf '\r')
        # Data line of a `diag port get status port N` reply: "N  status  speed  duplex ...".
        # $1 = port index, $2 = raw reply; sets _S _SP _DU.
        lan_port_parse() {
            _S=; _SP=; _DU=
            while read -r _pa _pb _pc _pd _prest; do
                if [ "$_pa" = "$1" ]; then
                    _S=${_pb%"$_CR"}; _SP=${_pc%"$_CR"}; _DU=${_pd%"$_CR"}
                    break
                fi
            done <<EOF
$2
EOF
        }
        lan_port_parse 0 "$(diag port get status port 0 2>/dev/null)"; P0_STATUS=$_S; P0_SPEED=$_SP; P0_DUPLEX=$_DU
        lan_port_parse 1 "$(diag port get status port 1 2>/dev/null)"; P1_STATUS=$_S; P1_SPEED=$_SP; P1_DUPLEX=$_DU

        # Per-port extras for the dashboard's click-to-expand detail: cumulative rx/tx byte
        # counters (the page diffs successive polls to get a rate).
        # Seen from the client: rx = what the device uploads, tx = what it downloads.
        # One pass over /proc/net/dev with builtins: eth0.2..3 -> L0..L1 (rx = 1st, tx = 9th field).
        L0_RX=0; L0_TX=0; L1_RX=0; L1_TX=0
        lan_counters() {
            while IFS= read -r _nl; do
                case "$_nl" in *:*) ;; *) continue ;; esac
                _trim "${_nl%%:*}"
                case "$_T" in
                    eth0.2) _k=0 ;; eth0.3) _k=1 ;;
                    *) continue ;;
                esac
                set -- ${_nl#*:}
                case "$1" in ''|*[!0-9]*) _rx=0 ;; *) _rx=$1 ;; esac
                case "$9" in ''|*[!0-9]*) _tx=0 ;; *) _tx=$9 ;; esac
                eval "L${_k}_RX=$_rx; L${_k}_TX=$_tx"
            done
        }
        [ -r /proc/net/dev ] && lan_counters < /proc/net/dev

        [ -z "$P0_STATUS" ] && P0_STATUS="Unknown"
        [ -z "$P0_SPEED"  ] && P0_SPEED="-"
        [ -z "$P0_DUPLEX" ] && P0_DUPLEX="-"
        [ -z "$P1_STATUS" ] && P1_STATUS="Unknown"
        [ -z "$P1_SPEED"  ] && P1_SPEED="-"
        [ -z "$P1_DUPLEX" ] && P1_DUPLEX="-"

        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        printf '{"port0":{"status":"%s","speed":"%s","duplex":"%s","iface":"eth0.2","rx":%s,"tx":%s},"port1":{"status":"%s","speed":"%s","duplex":"%s","iface":"eth0.3","rx":%s,"tx":%s}}' \
            "$P0_STATUS" "$P0_SPEED" "$P0_DUPLEX" "$L0_RX" "$L0_TX" \
            "$P1_STATUS" "$P1_SPEED" "$P1_DUPLEX" "$L1_RX" "$L1_TX"
        exit 0
    fi

    # --- action=reboot_sched_get: return current auto-reboot schedule as JSON ---
    if qs_has "action=reboot_sched_get"; then
        SCHED_FILE=/lmepisowifi/reboot_sched.conf
        if [ ! -f "$SCHED_FILE" ]; then
            printf "Status: 200 OK\r\n"
            printf "Content-Type: application/json\r\n\r\n"
            printf '{"mode":"none"}'
            exit 0
        fi
        R_MODE=$(grep '^mode='        "$SCHED_FILE" | cut -d'=' -f2- | busybox tr -d '\r\n')
        R_UPSECS=$(grep '^uptime_secs=' "$SCHED_FILE" | cut -d'=' -f2- | busybox tr -d '\r\n')
        R_TOD=$(grep '^tod_time='    "$SCHED_FILE" | cut -d'=' -f2- | busybox tr -d '\r\n')
        R_DAYS=$(grep '^days='        "$SCHED_FILE" | cut -d'=' -f2- | busybox tr -d '\r\n')
        [ -z "$R_MODE" ] && R_MODE="none"
        R_UPSECS=$(printf '%s' "$R_UPSECS" | busybox sed 's/[^0-9]//g;s/^0*\([0-9]\)/\1/')
        [ -z "$R_UPSECS" ] && R_UPSECS=0

        # Build days JSON array
        DAYS_JSON="["
        FIRST_D=1
        IFS=','
        for D in $R_DAYS; do
            [ -z "$D" ] && continue
            case "$D" in
                0|1|2|3|4|5|6) ;;
                *) continue ;;
            esac
            [ "$FIRST_D" = "1" ] && FIRST_D=0 || DAYS_JSON="${DAYS_JSON},"
            DAYS_JSON="${DAYS_JSON}${D}"
        done
        unset IFS
        DAYS_JSON="${DAYS_JSON}]"

        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        printf '{"mode":"%s","uptime_secs":%s,"tod_time":"%s","days":%s}' \
            "$R_MODE" "$R_UPSECS" "$R_TOD" "$DAYS_JSON"
        exit 0
    fi

    # --- action=wan_profile_status: return nas* interface status as JSON array ---
    # Implements the same logic as the wan profile status shell script:
    #   find all nas* interfaces via ip -o link show, then for each:
    #   status from ip addr state field, IP/CIDR from inet line,
    #   subnet mask converted from CIDR, RX/TX bytes from ip -s link.
    if qs_has "action=wan_profile_status"; then
        WAN_IFACES=$(ip -o link show 2>/dev/null \
            | busybox awk -F': ' '$2 ~ /^nas/ {print $2}')
        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        if [ -z "$WAN_IFACES" ]; then
            printf '[]'
            exit 0
        fi
        printf '['
        WAN_FIRST=1
        for WAN_IFACE in $WAN_IFACES; do
            [ "$WAN_IFACE" = "nas0" ] && continue
            WAN_IP_DATA=$(ip addr show dev "$WAN_IFACE" 2>/dev/null)
            WAN_STATS=$(ip -s link show dev "$WAN_IFACE" 2>/dev/null)

            # 1. Status: extract "state UP/DOWN/..." from first line of ip addr output
            WAN_STATUS=$(printf '%s\n' "$WAN_IP_DATA" \
                | busybox awk -F'state ' '/state / {split($2, a, " "); print tolower(a[1]); exit}')
            [ -z "$WAN_STATUS" ] && WAN_STATUS="down"

            # 2. Extract IP and CIDR prefix from "inet x.x.x.x/N" line
            WAN_INET=$(printf '%s\n' "$WAN_IP_DATA" \
                | busybox awk '/inet / {print $2; exit}')
            WAN_IP=$( printf '%s' "$WAN_INET" | busybox cut -d'/' -f1)
            WAN_CIDR=$(printf '%s' "$WAN_INET" | busybox cut -d'/' -f2)
            [ -z "$WAN_IP" ] && WAN_IP="N/A"

            # 3. Convert CIDR prefix to dotted-decimal subnet mask
            WAN_MASK="N/A"
            if [ -n "$WAN_CIDR" ]; then
                WAN_MASK=$(busybox awk -v cidr="$WAN_CIDR" 'BEGIN {
                    split("0 128 192 224 240 248 252 254 255", bits, " ");
                    mask="";
                    for (i=0; i<4; i++) {
                        if (cidr >= 8) { mask = mask "255"; cidr -= 8; }
                        else if (cidr > 0) { mask = mask bits[cidr + 1]; cidr = 0; }
                        else { mask = mask "0"; }
                        if (i < 3) mask = mask ".";
                    }
                    print mask;
                }')
                [ -z "$WAN_MASK" ] && WAN_MASK="N/A"
            fi

            # 4. Extract raw RX and TX bytes from ip -s link output
            #    Format: header line "RX: bytes packets ...", then data line with counts
            WAN_RX_B=$(printf '%s\n' "$WAN_STATS" \
                | busybox awk '/RX:/ {getline; print $1; exit}')
            WAN_TX_B=$(printf '%s\n' "$WAN_STATS" \
                | busybox awk '/TX:/ {getline; print $1; exit}')

            # 5. Convert bytes to MiB with 2 decimal places
            WAN_RX_MB=$(busybox awk -v b="${WAN_RX_B:-0}" 'BEGIN {printf "%.2f", b/1048576}')
            WAN_TX_MB=$(busybox awk -v b="${WAN_TX_B:-0}" 'BEGIN {printf "%.2f", b/1048576}')

            # JSON-escape all string fields
            ESC_IFACE=$( printf '%s' "$WAN_IFACE"  | busybox sed 's/\\/\\\\/g; s/"/\\"/g')
            ESC_STATUS=$(printf '%s' "$WAN_STATUS" | busybox sed 's/\\/\\\\/g; s/"/\\"/g')
            ESC_IP=$(    printf '%s' "$WAN_IP"     | busybox sed 's/\\/\\\\/g; s/"/\\"/g')
            ESC_MASK=$(  printf '%s' "$WAN_MASK"   | busybox sed 's/\\/\\\\/g; s/"/\\"/g')

            [ "$WAN_FIRST" = "1" ] && WAN_FIRST=0 || printf ','
            printf '{"ifname":"%s","status":"%s","ipaddr":"%s","subnetmask":"%s","rx_mb":"%s","tx_mb":"%s"}' \
                "$ESC_IFACE" "$ESC_STATUS" "$ESC_IP" "$ESC_MASK" "$WAN_RX_MB" "$WAN_TX_MB"
        done
        printf ']'
        exit 0
    fi

    # --- action=get_layout: return stored dashboard card layout as JSON ---
    if qs_has "action=get_layout"; then
        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        if [ -f "$LAYOUT_FILE" ]; then
            cat "$LAYOUT_FILE"
        else
            printf 'null'
        fi
        exit 0
    fi

    # --- Default GET: return current SSID as plain text ---
    CURRENT_SSID=$(get_ssid)
    printf "Status: 200 OK\r\n"
    printf "Content-Type: text/plain\r\n\r\n"
    printf "%s" "$CURRENT_SSID"
    exit 0
fi

# ==========================================
# POST MODE
# ==========================================
if [ "$REQUEST_METHOD" = "POST" ]; then

    # Clamp body size: reject non-numeric and cap to 64KB to stop a
    # malicious Content-Length from forcing a huge/slow byte-by-byte read (DoS).
    __CL="${CONTENT_LENGTH:-0}"; case "$__CL" in *[!0-9]*|"") __CL=0 ;; esac
    [ "$__CL" -gt 65536 ] && __CL=65536
    POST_DATA=$(busybox dd bs=1 count="$__CL" 2>/dev/null)
    [ "$LME_ROLE" != user ] || { user_still; user_fields "$POST_DATA"; }

    # --- action=save_layout: persist dashboard card layout to data dir ---
    if qs_has "action=save_layout"; then
        # Body must be a JSON array (client sends raw JSON, not form-encoded)
        _LY=$(printf '%s' "$POST_DATA" | busybox tr -d '\r\n ')
        _LY_FIRST=$(printf '%s' "$_LY" | busybox cut -c1)
        _LY_LAST=$(printf '%s' "$_LY"  | busybox awk '{print substr($0,length($0),1)}')
        if [ "$_LY_FIRST" != "[" ] || [ "$_LY_LAST" != "]" ]; then
            printf "Status: 400 Bad Request\r\nContent-Type: text/plain\r\n\r\n"
            printf "Invalid layout"
            exit 0
        fi
        mkdir -p "$DATA_DIR"
        _LY_TMP="${LAYOUT_FILE}.tmp.$$"
        printf '%s' "$_LY" > "$_LY_TMP"
        busybox mv "$_LY_TMP" "$LAYOUT_FILE"
        printf "Status: 200 OK\r\nContent-Type: text/plain\r\n\r\n"
        printf "OK"
        exit 0
    fi

    # --- action=system_settings: apply HW S/N, MAC, PON mode, hostname ---
    if qs_has "action=system_settings"; then
        FORM_HW_SERIAL=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
            | busybox grep '^hw_serial=' | busybox cut -d'=' -f2-)
        FORM_HW_SERIAL=$(busybox httpd -d "$FORM_HW_SERIAL" \
            | busybox tr -d '\r\n' \
            | busybox tr 'a-z' 'A-Z')
        FORM_MAC=$(echo "$POST_DATA" \
            | busybox sed -n 's/.*mac=\([^&]*\).*/\1/p' \
            | busybox tr -d '\r\n' \
            | busybox tr 'A-Z' 'a-z')
        FORM_PON_MODE=$(echo "$POST_DATA" \
            | busybox sed -n 's/.*pon_mode=\([^&]*\).*/\1/p' \
            | busybox tr -d '\r\n')
        FORM_PON_AUTO=$(echo "$POST_DATA" \
            | busybox sed -n 's/.*pon_auto=\([^&]*\).*/\1/p' \
            | busybox tr -d '\r\n')
        FORM_WAN_PHY_PORT=$(echo "$POST_DATA" \
            | busybox sed -n 's/.*wan_phy_port=\([^&]*\).*/\1/p' \
            | busybox tr -d '\r\n')
        # Hostname (MIB DEVICE_NAME). Optional: only touched when the field is
        # present in the POST, so older clients that don't send it are unaffected.
        FORM_DEVICE_NAME_SET=0
        FORM_DEVICE_NAME=""
        if echo "$POST_DATA" | busybox sed 's/&/\n/g' | busybox grep -q '^device_name='; then
            FORM_DEVICE_NAME_SET=1
            FORM_DEVICE_NAME=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
                | busybox grep '^device_name=' | busybox cut -d'=' -f2-)
            FORM_DEVICE_NAME=$(busybox httpd -d "$FORM_DEVICE_NAME" | busybox tr -d '\r\n')
        fi

        # Validate hostname: letters/digits/hyphens (RFC 952), 1-30 chars, no
        # leading/trailing hyphen. Also keeps shell metacharacters out of the
        # value passed to `mib set` / `hostname` below.
        if [ "$FORM_DEVICE_NAME_SET" = "1" ] \
           && ! echo "$FORM_DEVICE_NAME" | busybox grep -qE '^[A-Za-z0-9]([A-Za-z0-9-]{0,28}[A-Za-z0-9])?$'; then
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Invalid hostname: 1-30 letters, digits or hyphens, cannot start or end with a hyphen"
            exit 0
        fi

        # Validate HW Serial: 4-32 uppercase alphanumeric chars (hyphens allowed)
        HW_SN_LEN=$(echo -n "$FORM_HW_SERIAL" | busybox wc -c | busybox tr -d ' ')
        if [ -n "$FORM_HW_SERIAL" ]; then
            if [ "$HW_SN_LEN" -lt 4 ] || [ "$HW_SN_LEN" -gt 32 ]; then
                printf "Status: 400 Bad Request\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "Invalid hardware serial: must be 4-32 characters"
                exit 0
            fi
            if ! echo "$FORM_HW_SERIAL" | busybox grep -qE '^[A-Z0-9][A-Z0-9-]{2,30}[A-Z0-9]$'; then
                printf "Status: 400 Bad Request\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "Invalid hardware serial: alphanumeric and hyphens only"
                exit 0
            fi
        fi

        # Validate MAC: exactly 12 hex chars (no colons, sent pre-stripped by JS)
        MAC_LEN=$(echo -n "$FORM_MAC" | busybox wc -c | busybox tr -d ' ')
        if [ "$MAC_LEN" != "12" ] || ! echo "$FORM_MAC" | busybox grep -qE '^[0-9a-f]{12}$'; then
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Invalid MAC address"
            exit 0
        fi
        if [ "$FORM_MAC" = "000000000000" ] || [ "$FORM_MAC" = "ffffffffffff" ]; then
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Invalid MAC address"
            exit 0
        fi

        # Validate PON mode: 0 = RJ45 Ethernet, 1 = GPON, 2 = EPON, 3 = Fiber Ethernet
        case "$FORM_PON_MODE" in
            0|1|2|3) ;;
            *) FORM_PON_MODE=1 ;;
        esac

        # Validate Ethernet WAN port (RJ45 mode only): 0, 1 = ge1..ge2
        case "$FORM_WAN_PHY_PORT" in
            0|1) ;;
            *) FORM_WAN_PHY_PORT=0 ;;
        esac

        # Validate PON auto: 0 or 1
        case "$FORM_PON_AUTO" in
            0|1) ;;
            *) FORM_PON_AUTO=1 ;;
        esac

        # Read current PON settings BEFORE applying so we can detect changes
        CUR_PON_AUTO=$(mib get PON_MODE_AUTO_CHECK_ENABLE 2>/dev/null \
            | busybox grep "=" | busybox cut -d'=' -f2 \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        CUR_PON_MODE=$(mib get PON_MODE 2>/dev/null \
            | busybox grep "=" | busybox cut -d'=' -f2 \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        CUR_WAN_PHY_PORT=$(mib get WAN_PHY_PORT 2>/dev/null \
            | busybox grep "=" | busybox cut -d'=' -f2 \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        [ -z "$CUR_PON_AUTO" ] && CUR_PON_AUTO=1
        [ -z "$CUR_PON_MODE" ] && CUR_PON_MODE=1
        [ -z "$CUR_WAN_PHY_PORT" ] && CUR_WAN_PHY_PORT=5

        # Target WAN PHY port:
        #   manual RJ45 Ethernet   -> selected ge port (0..3)
        #   manual GPON/EPON/Fiber -> 5 (PON port)
        #   auto-detect            -> 5 if leaving RJ45 mode, else leave untouched
        if [ "$FORM_PON_AUTO" = "0" ]; then
            if [ "$FORM_PON_MODE" = "0" ]; then
                NEW_WAN_PHY_PORT="$FORM_WAN_PHY_PORT"
            else
                NEW_WAN_PHY_PORT=5
            fi
        elif [ "$CUR_PON_MODE" = "0" ] || [ "$CUR_PON_MODE" = "3" ]; then
            NEW_WAN_PHY_PORT=5
        else
            NEW_WAN_PHY_PORT="$CUR_WAN_PHY_PORT"
        fi

        [ -n "$FORM_HW_SERIAL" ] && mib set HW_SERIAL_NO "$FORM_HW_SERIAL"
        mib set ELAN_MAC_ADDR "$FORM_MAC"
        mib set PON_MODE_AUTO_CHECK_ENABLE "$FORM_PON_AUTO"
        if [ "$FORM_PON_AUTO" = "0" ]; then
            mib set PON_MODE "$FORM_PON_MODE"
        elif [ "$CUR_PON_MODE" = "0" ] || [ "$CUR_PON_MODE" = "3" ]; then
            # Auto-detect on, but stored mode is RJ45 or Fiber Ethernet: fall back to GPON. The firmware detects only when it starts
            # as GPON or EPON.
            mib set PON_MODE 1
        fi
        [ "$NEW_WAN_PHY_PORT" != "$CUR_WAN_PHY_PORT" ] && mib set WAN_PHY_PORT "$NEW_WAN_PHY_PORT"
        [ "$FORM_DEVICE_NAME_SET" = "1" ] && mib set DEVICE_NAME "$FORM_DEVICE_NAME"
        mib commit

        # Hostname: read DEVICE_NAME back (the MIB can truncate/reject a value)
        # and, only if it really stored, apply it to the running system now so
        # no reboot is needed. `hostname` sets the kernel's nodename, which is
        # what `busybox hostname` / the dashboard read.
        HOST_ERR=0
        if [ "$FORM_DEVICE_NAME_SET" = "1" ]; then
            SAVED_DEVICE_NAME=$(mib get DEVICE_NAME 2>/dev/null \
                | busybox grep "^DEVICE_NAME[[:space:]]*=" \
                | busybox cut -d'=' -f2- \
                | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
            if [ "$SAVED_DEVICE_NAME" = "$FORM_DEVICE_NAME" ]; then
                busybox hostname "$FORM_DEVICE_NAME" 2>/dev/null
                [ -w /etc/hostname ] && printf '%s\n' "$FORM_DEVICE_NAME" > /etc/hostname 2>/dev/null
            else
                HOST_ERR=1
            fi
        fi

        # Determine whether a reboot is needed.
        # Only reboot when the effective PON mode or WAN port actually changes,
        # or when auto-detect is being switched ON (detection only starts at boot).
        # Switching auto-detect OFF while keeping the same manual mode and port
        # changes nothing at runtime, so it must not reboot the device.
        PON_CHANGED=0
        if [ "$FORM_PON_AUTO" = "1" ] && [ "$CUR_PON_AUTO" != "1" ]; then
            PON_CHANGED=1
        elif [ "$FORM_PON_AUTO" = "0" ] && [ "$FORM_PON_MODE" != "$CUR_PON_MODE" ]; then
            PON_CHANGED=1
        elif [ "$FORM_PON_AUTO" = "1" ] && { [ "$CUR_PON_MODE" = "0" ] || [ "$CUR_PON_MODE" = "3" ]; }; then
            PON_CHANGED=1
        elif [ "$NEW_WAN_PHY_PORT" != "$CUR_WAN_PHY_PORT" ]; then
            PON_CHANGED=1
        fi

        if [ "$PON_CHANGED" = "1" ]; then
            printf "Status: 200 OK\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "REBOOT"
            ( sleep 3; [ -f /lmepisowifi/www2/sh/data_flush_reboot.sh ] && sh /lmepisowifi/www2/sh/data_flush_reboot.sh; busybox sync 2>/dev/null; reboot ) &
            exit 0
        fi

        if [ "$HOST_ERR" = "1" ]; then
            printf "Status: 500 Internal Server Error\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Other settings saved, but the hostname was not stored (DEVICE_NAME rejected or truncated)"
            exit 0
        fi

        printf "Status: 200 OK\r\n"
        printf "Content-Type: text/plain\r\n\r\n"
        printf "OK"
        exit 0
    fi

    # --- action=account_settings: change admin (superuser) name / password ---
    if qs_has "action=account_settings"; then
        # Require the current password to authorise the change
        FORM_CURPASS=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
            | busybox grep '^cur_passwd=' | busybox cut -d'=' -f2-)
        FORM_CURPASS=$(busybox httpd -d "$FORM_CURPASS" | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')

        FORM_SUSER=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
            | busybox grep '^suser_name=' | busybox cut -d'=' -f2-)
        FORM_SUSER=$(busybox httpd -d "$FORM_SUSER" | busybox tr -d '\r\n')

        FORM_SPASS=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
            | busybox grep '^suser_passwd=' | busybox cut -d'=' -f2-)
        FORM_SPASS=$(busybox httpd -d "$FORM_SPASS" | busybox tr -d '\r\n')

        # Verify current password matches what is stored
        REAL_PASS=$(mib get SUSER_PASSWORD 2>/dev/null \
            | busybox grep "^SUSER_PASSWORD[[:space:]]*=" \
            | busybox cut -d'=' -f2- \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        if [ -z "$REAL_PASS" ] || [ "$FORM_CURPASS" != "$REAL_PASS" ]; then      # empty: the settings did not answer
            printf "Status: 403 Forbidden\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Current password is incorrect"
            exit 0
        fi

        # Validate new username: 1-29 chars (the router keeps 30 bytes with the end mark, a longer one was cut), letters/digits/._- only
        SUSER_LEN=$(echo -n "$FORM_SUSER" | busybox wc -c | busybox tr -d ' ')
        if [ -z "$FORM_SUSER" ] || [ "$SUSER_LEN" -gt 29 ]; then
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Invalid username: must be 1-29 characters"
            exit 0
        fi
        if ! echo "$FORM_SUSER" | busybox grep -qE '^[A-Za-z0-9._-]+$'; then
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Invalid username: letters, digits, dot, underscore, hyphen only"
            exit 0
        fi

        # A new name must not be one that another login has. The regular user: the admin's name is compared first, that person could not log in any
        # more. The vendor's second account: port 80 compares its name first, and its password is random (sh/vendor_user.sh).
        _acc() { mib get "$1" 2>/dev/null | busybox grep "^$1[[:space:]]*=" | busybox cut -d'=' -f2- | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//'; }
        if [ "$FORM_SUSER" != "$(_acc SUSER_NAME)" ]; then
            _taken=""
            if [ -f /lmepisowifi/www2/sh/webuser_lib.sh ]; then
                . /lmepisowifi/www2/sh/webuser_lib.sh; wu_read
                [ "$WU_ON" = 1 ] && wu_same "$FORM_SUSER" "$WU_NAME" && _taken="This is the regular user's name. Choose another one."
            fi
            # (an account without a name answers "USER_NAME=", no answer is nothing at all)
            mib get USER_NAME 2>/dev/null | busybox grep -q '^USER_NAME[[:space:]]*=' || _taken="The router's settings do not answer. Nothing was changed. Try again."
            [ "$FORM_SUSER" = "$(_acc USER_NAME)" ] && _taken="The router uses this name itself. Choose another one."
            if [ -n "$_taken" ]; then
                printf "Status: 400 Bad Request\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf '%s' "$_taken"
                exit 0
            fi
        fi

        # Validate new password: 4-29 chars, no spaces (only if a new one is given)
        if [ -n "$FORM_SPASS" ]; then
            SPASS_LEN=$(echo -n "$FORM_SPASS" | busybox wc -c | busybox tr -d ' ')
            if [ "$SPASS_LEN" -lt 4 ] || [ "$SPASS_LEN" -gt 29 ]; then
                printf "Status: 400 Bad Request\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "Invalid password: must be 4-29 characters"
                exit 0
            fi
            case "$FORM_SPASS" in
                *" "*)
                    printf "Status: 400 Bad Request\r\n"
                    printf "Content-Type: text/plain\r\n\r\n"
                    printf "Invalid password: spaces not allowed"
                    exit 0
                    ;;
            esac
        fi

        # Apply changes, then read them back: what the router stored is what the next login is compared with
        REAL_SUSER=$(_acc SUSER_NAME)
        mib set SUSER_NAME "$FORM_SUSER"
        [ -n "$FORM_SPASS" ] && mib set SUSER_PASSWORD "$FORM_SPASS"
        if [ "$(_acc SUSER_NAME)" != "$FORM_SUSER" ] || { [ -n "$FORM_SPASS" ] && [ "$(_acc SUSER_PASSWORD)" != "$FORM_SPASS" ]; }; then
            mib set SUSER_NAME "$REAL_SUSER"; mib set SUSER_PASSWORD "$REAL_PASS"
            printf "Status: 500 Internal Server Error\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "The router did not store this name or password. Nothing was changed; try other characters."
            exit 0
        fi
        mib commit
        # Whoever is logged in with the old password has to log in again, except this browser. A regular user stays: that login has its own
        # password, and saving the regular user ends it.
        for _sf in /tmp/sessions/*; do [ "$_sf" = "$SESSION_FILE" ] || rm -f "$_sf"; done

        printf "Status: 200 OK\r\n"
        printf "Content-Type: text/plain\r\n\r\n"
        printf "OK"
        exit 0
    fi

    # mib_val KEY  → the value, without the spaces some builds print around it
    mib_val() {
        mib get "$1" 2>/dev/null | busybox grep "=" | busybox head -n 1 | busybox cut -d'=' -f2- \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
    }
    # lan_plan IP MASK OLDIP OLDMASK POOL_START POOL_END GATEWAY HOTSPOT_IP HOTSPOT_BITS
    #   → "ok START END GATEWAY" for the new LAN, or the reason why the address can't be used. All arithmetic in awk (addresses don't fit
    #     the shell's 32 bits). The range and a foreign gateway keep their position in the network; the router as gateway stays the router.
    lan_plan() {
        busybox awk -v ip="$1" -v mask="$2" -v oip="$3" -v omask="$4" -v ps="$5" -v pe="$6" -v gw="$7" -v hip="$8" -v hbits="$9" '
        function n(s,  a, k) {
            if (split(s, a, ".") != 4) return -1
            for (k = 1; k <= 4; k++) if (a[k] !~ /^[0-9]+$/ || a[k] + 0 > 255) return -1
            return ((a[1] * 256 + a[2]) * 256 + a[3]) * 256 + a[4]
        }
        function t(x) { return int(x / 16777216) "." int(x / 65536) % 256 "." int(x / 256) % 256 "." x % 256 }
        function bad(m) { print m; stop = 1; exit }
        BEGIN {
            x = n(ip); m = n(mask); if (x < 0 || m < 0) bad("Invalid address or subnet mask.")
            size = 4294967296 - m; p = 1; while (p < size) p *= 2
            if (p != size || size < 8 || size > 16777216) bad("The subnet mask must be between 255.0.0.0 and 255.255.255.248.")
            net = x - x % size; last = net + size - 2; a1 = int(x / 16777216)
            if (a1 == 0 || a1 == 127 || a1 >= 224) bad("That address cannot be used for a LAN. Use a private range such as 192.168.x.x or 10.x.x.x.")
            if (x == net || x > last) bad("That address is the network or broadcast address of its subnet.")
            h = n(hip)
            if (h > 0) {
                hs = 4294967296; for (k = 0; k < hbits + 0; k++) hs /= 2      # no 2 ^ n: not every BusyBox awk has it
                hn = h - h % hs
                if (!(hn + hs - 1 < net || hn > net + size - 1))
                    bad("That network overlaps the hotspot network (" t(hn) "/" hbits "). Choose another address, or change the hotspot first under Hotspot > DHCP Settings.")
            }
            o = n(oip); om = n(omask); os = (o >= 0 && om >= 0) ? 4294967296 - om : 0; on = os > 0 ? o - o % os : -1
            s = n(ps); e = n(pe); g = n(gw)
            # The range stays if it is in the new network already, else it moves there with its position. One that was in neither is replaced by the whole new one.
            if (!(s > net && e <= last && s <= e)) {
                if (on >= 0 && s > on && s < on + size - 1 && e < on + os && s <= e) { s = net + (s - on); e = net + (e - on) } else { s = net + 1; e = last }
            }
            if (e > last) e = last
            if (s > e) { s = net + 1; e = last }
            # the router itself may not be in the range: keep the bigger side
            if (x >= s && x <= e) { if (x - s > e - x) e = x - 1; else s = x + 1 }
            if (g == o || g <= 0) g = x
            else if (!(g > net && g <= last) && on >= 0 && g > on && g < on + os - 1) g = net + (g - on)
            if (g <= net || g > last) g = x
            print "ok", t(s), t(e), t(g)
        }'
    }

    # lan_snoop_apply 0|1: switch IGMP/MLD snooping now, with the same steps as the vendor's rtk_multicast_snooping() (libmib.so).
    # At every start the vendor does this itself from MP_MODE.
    lan_snoop_apply() {
        for LS_F in /proc/br_igmpsnoop /proc/br_igmpquery /proc/br_mldsnoop /proc/br_mldquery; do
            [ -e "$LS_F" ] && echo "$1" > "$LS_F" 2>/dev/null
        done
        for LS_F in /sys/devices/virtual/net/br0/brif/*; do
            [ -d "$LS_F" ] || continue
            echo "$1" > "$LS_F/multicast_fast_leave" 2>/dev/null
            LS_R=1
            case "${LS_F##*/}" in eth0.*|wlan*) ;; *) [ "$1" = 1 ] && LS_R=2 ;; esac
            echo "$LS_R" > "$LS_F/multicast_router" 2>/dev/null
        done
        echo "$1" > /sys/devices/virtual/net/br0/bridge/multicast_snooping 2>/dev/null || return 1
        # Realtek's snooping module has its own switch per LAN port: igmpConfig for IPv4, igmp6Config for IPv6. It drops the last
        # character of the line, so the line must end with a newline.
        for LS_P in eth0.2.0 eth0.3.0 eth0.4.0 eth0.5.0; do
            [ -d "/sys/class/net/$LS_P" ] || continue
            for LS_F in /proc/igmp/ctrl/igmpConfig /proc/igmp/ctrl/igmp6Config; do
                [ -e "$LS_F" ] && echo "DEVIFNAME $LS_P SNOOPING_DISABLE $((1 - $1))" > "$LS_F" 2>/dev/null
            done
        done
        # While snooping is on, membership reports of one LAN device are not passed to the others (block_br_lan_igmp_mld_rules()).
        LS_6="-p IPv6 --ip6-proto ipv6-icmp --ip6-icmp-type"
        for LS_R in "-p IPv4 --ip-proto igmp" "$LS_6 143:143/0:255" "$LS_6 130:132/0:255"; do
            ebtables -D br_lan_forward $LS_R -j BR_IGMP_MLD_DROP 2>/dev/null
        done
        ebtables -F BR_IGMP_MLD_DROP 2>/dev/null; ebtables -X BR_IGMP_MLD_DROP 2>/dev/null
        if [ "$1" = 1 ]; then
            ebtables -N BR_IGMP_MLD_DROP 2>/dev/null; ebtables -P BR_IGMP_MLD_DROP RETURN 2>/dev/null
            for LS_R in "-i eth+ -o eth+" "-i eth+ -o wlan+" "-i wlan+ -o eth+" "-i wlan+ -o wlan+"; do
                ebtables -A BR_IGMP_MLD_DROP $LS_R -j DROP 2>/dev/null
            done
            for LS_R in "-p IPv4 --ip-proto igmp" "$LS_6 143:143/0:255" "$LS_6 130:132/0:255"; do
                ebtables -A br_lan_forward $LS_R -j BR_IGMP_MLD_DROP 2>/dev/null
            done
        fi
        return 0
    }
    # lan_block_apply 0|1: Ethernet to Wireless blocking now. The vendor (setup_wlan_block()) empties the chain and fills it again. It
    # can also hold the rules that keep WiFi names apart, so here only the two rules of this setting are touched.
    lan_block_apply() {
        for LB_R in "-i wlan+ -o eth0.+" "-i eth0.+ -o wlan+"; do
            LB_I=0
            while [ "$LB_I" -lt 8 ] && ebtables -D wlan_block $LB_R -j DROP 2>/dev/null; do LB_I=$((LB_I + 1)); done
        done
        if [ "$1" = 1 ]; then
            if ! ebtables -L wlan_block >/dev/null 2>&1; then
                ebtables -N wlan_block -P RETURN 2>/dev/null
                ebtables -A FORWARD -j wlan_block 2>/dev/null
            fi
            ebtables -A wlan_block -i wlan+ -o eth0.+ -j DROP 2>/dev/null || return 1
            ebtables -A wlan_block -i eth0.+ -o wlan+ -j DROP 2>/dev/null || return 1
        fi
        [ -e /proc/fastbridge ] && echo 2 > /proc/fastbridge 2>/dev/null    # forget the connections that bypass the rules
        return 0
    }

    # --- action=syslog_save: enabled=0|1&size_kb=16..1024&level=3..7&off=<sources that must not log> ---
    if qs_has "action=syslog_save"; then
        printf "Status: 200 OK\r\nContent-Type: application/json\r\n\r\n"
        SL_EN=""; SL_KB=""; SL_LV=""; SL_OFF=""
        _ifs=$IFS; IFS='&'
        for _f in $POST_DATA; do
            case "$_f" in enabled=*) SL_EN=${_f#*=} ;; size_kb=*) SL_KB=${_f#*=} ;; level=*) SL_LV=${_f#*=} ;; off=*) SL_OFF=${_f#*=} ;; esac
        done
        IFS=$_ifs
        case "$SL_EN" in 0|1) ;; *) printf '{"ok":false,"error":"Bad request"}'; exit 0 ;; esac
        case "$SL_LV" in [3-7]) ;; *) printf '{"ok":false,"error":"Bad level"}'; exit 0 ;; esac
        case "$SL_KB" in ''|*[!0-9]*|?????*|0*) SL_KB=0 ;; esac
        if [ "$SL_KB" -lt 16 ] || [ "$SL_KB" -gt 1024 ]; then printf '{"ok":false,"error":"The size must be 16 to 1024 KB"}'; exit 0; fi
        SL_OFF=$(busybox httpd -d "$SL_OFF" | busybox tr -cd 'A-Za-z0-9_/ -' | busybox head -c 4000)
        SL_OLD=""; SL_OLV=""; SL_OON=""; [ -r /lmepisowifi/syslog.conf ] && { read -r SL_OLD; read -r SL_OLV; read -r SL_OON; } < /lmepisowifi/syslog.conf
        if [ "$SL_OFF|$SL_LV|$SL_EN" != "$SL_OLD|$SL_OLV|$SL_OON" ]; then
            { printf '%s\n' "$SL_OFF" "$SL_LV" "$SL_EN" > /lmepisowifi/syslog.conf.tmp && busybox mv /lmepisowifi/syslog.conf.tmp /lmepisowifi/syslog.conf; } 2>/dev/null \
                || { rm -f /lmepisowifi/syslog.conf.tmp; printf '{"ok":false,"error":"The choice could not be saved (storage full?)"}'; exit 0; }
        fi
        SL_CH=0; SL_BAD=""
        sl_set() {   # MIB VALUE: only when it is another one
            [ "$(mib_val "$1")" = "$2" ] && return 0
            mib set "$1" "$2" >/dev/null 2>&1; SL_CH=1
            [ "$(mib_val "$1")" = "$2" ] || SL_BAD=$1
        }
        # the vendor's "mode": bit 0 = keep the log on the router. Bit 1, a log server set on the vendor's page, stays as it is.
        SL_MO=$(mib_val SYSLOG_MODE); case "$SL_MO" in ''|*[!0-9]*) SL_MO=0 ;; esac
        sl_set SYSLOG_LOG_LEVEL "$SL_LV"; sl_set SYSLOG_DISPLAY_LEVEL "$SL_LV"; sl_set MAXLOGLEN "$((SL_KB * 1024))"; sl_set SYSLOG_MODE "$((SL_MO | 1))"; sl_set SYSLOG "$SL_EN"
        [ "$SL_CH" = 1 ] && mib commit >/dev/null 2>&1
        if [ -n "$SL_BAD" ]; then printf '{"ok":false,"error":"%s could not be saved"}' "$SL_BAD"; exit 0; fi
        SL_C=/lmepisowifi/www2/sh/syslog_ctl.sh; SL_RUN=false
        [ -e /var/run/syslogd.pid ] && SL_RUN=true
        if [ "$SL_CH" = 1 ] || [ "$SL_RUN" = false ]; then sh "$SL_C" restart >/dev/null 2>&1; else sh "$SL_C" kernel >/dev/null 2>&1; fi
        SL_RUN=false; [ -e /var/run/syslogd.pid ] && SL_RUN=true
        printf '{"ok":true,"running":%s}' "$SL_RUN"
        exit 0
    fi
    if qs_has "action=syslog_clear"; then
        sh /lmepisowifi/www2/sh/syslog_ctl.sh clear
        printf 'Status: 200 OK\r\nContent-Type: application/json\r\n\r\n{"ok":true}'
        exit 0
    fi

    # --- action=bridge_save: age=10..65535 stp=0|1, as the stock Bridging page ---
    if qs_has "action=bridge_save"; then
        printf 'Status: 200 OK\r\nContent-Type: application/json\r\n\r\n'
        BR_A=$(post_num age); BR_S=$(post_num stp)
        [ -n "$BR_A" ] && [ "$BR_A" -ge 10 ] && [ "$BR_A" -le 65535 ] || { printf '{"ok":false,"error":"The ageing time must be 10 to 65535 seconds"}'; exit 0; }
        case "$BR_S" in 0|1) ;; *) printf '{"ok":false,"error":"Nothing to save"}'; exit 0 ;; esac
        if [ "$BR_S" = 1 ] && busybox grep -q '^eth0\.' /tmp/repurpose_active 2>/dev/null; then
            printf '{"ok":false,"error":"A LAN port is used as a WAN (Interfaces > DHCP Client). Spanning Tree would switch it off."}'; exit 0
        fi
        mib set BR_AGEING_TIME "$BR_A" >/dev/null 2>&1; mib set BR_STP_ENABLED "$BR_S" >/dev/null 2>&1
        [ "$(mib_num BR_AGEING_TIME)" = "$BR_A" ] && [ "$(mib_num BR_STP_ENABLED)" = "$BR_S" ] || { printf '{"ok":false,"error":"Could not save the settings"}'; exit 0; }
        mib commit >/dev/null 2>&1
        BR_L=true; /bin/brctl setageing br0 "$BR_A" >/dev/null 2>&1 || BR_L=false
        BR_LS=0; [ -r /sys/class/net/br0/bridge/stp_state ] && read -r BR_LS < /sys/class/net/br0/bridge/stp_state; [ "$BR_LS" = 0 ] || BR_LS=1
        if [ "$BR_LS" != "$BR_S" ]; then
            # the switch chip must hand the spanning tree frames of the LAN ports to the kernel, or the bridge hears nothing there
            if [ "$BR_S" = 1 ]; then
                if lan_tool stp on </dev/null >/dev/null 2>&1; then /bin/brctl setfd br0 20 >/dev/null 2>&1; /bin/brctl stp br0 on >/dev/null 2>&1 || BR_L=false; else BR_L=false; fi
            else
                /bin/brctl stp br0 off >/dev/null 2>&1 || BR_L=false; /bin/brctl setfd br0 1 >/dev/null 2>&1; lan_tool stp off </dev/null >/dev/null 2>&1
            fi
        fi
        printf '{"ok":true,"live":%s}' "$BR_L"
        exit 0
    fi
    # --- action=loop_save: on=0|1 every=1..60 retry=10..1800 type=HEX vlans=0,45,46, as the stock Loop Detection page ---
    if qs_has "action=loop_save"; then
        printf 'Status: 200 OK\r\nContent-Type: application/json\r\n\r\n'
        ld_no() { printf '{"ok":false,"error":"%s"}' "$1"; exit 0; }
        [ -n "$(mib_num LBD_ENABLE)" ] && [ -x /bin/loopback ] || ld_no "This firmware has no loop detection"
        LD_ON=$(post_num on); case "$LD_ON" in 0|1) ;; *) ld_no "Nothing to save" ;; esac
        if [ "$LD_ON" = 1 ]; then
            LD_E=$(post_num every); LD_R=$(post_num retry)
            LD_T=$(printf '%s' "&$POST_DATA" | busybox sed -n 's/.*&type=\([0-9A-Fa-f]\{4\}\)\(&.*\)*$/\1/p')
            LD_V=$(printf '%s' "&$POST_DATA" | busybox sed -n 's/.*&vlans=\([^&]*\).*/\1/p' | busybox sed 's/%2[Cc]/,/g; s/%20/,/g; s/+/,/g')
            [ -n "$LD_E" ] && [ "$LD_E" -ge 1 ] && [ "$LD_E" -le 60 ] || ld_no "The detection interval must be 1 to 60 seconds"
            [ -n "$LD_R" ] && [ "$LD_R" -ge 10 ] && [ "$LD_R" -le 1800 ] || ld_no "The recovery interval must be 10 to 1800 seconds"
            [ -n "$LD_T" ] || ld_no "The EtherType must be 4 hex digits"
            LD_T=$((0x$LD_T))
            # below 0x0600 it is a length, not a type; the others are real traffic, which would be taken for a loop
            [ $LD_T -ge 1536 ] || ld_no "The EtherType must be 0600 or higher"
            case $LD_T in 2048|2054|33024|34525|34915|34916|34958|34984|35020) ld_no "This EtherType is used by normal traffic" ;; esac
            LD_L=$(printf '%s\n' "$LD_V" | busybox awk -F, '{ for (i = 1; i <= NF; i++) if ($i != "") { if ($i !~ /^[0-9]+$/ || length($i) > 4 || $i + 0 > 4094) { print "bad"; exit } v = $i + 0; if (!(v in h)) { h[v] = 1; o = o " " v; n++ } } print (n > 16 ? "many" : o) }')
            case "$LD_L" in bad) ld_no "VLAN IDs are numbers from 0 to 4094, with a comma between them" ;; many) ld_no "Up to 16 VLAN IDs are possible" ;; "") ld_no "Enter at least one VLAN ID (0 = untagged)" ;; esac
            mib set LBD_EXIST_PERIOD "$LD_E" >/dev/null 2>&1; mib set LBD_CANCEL_PERIOD "$LD_R" >/dev/null 2>&1; mib set LBD_ETHER_TYPE "$LD_T" >/dev/null 2>&1
            LD_N=$(mib get LBD_VLAN_TBL.NUM 2>/dev/null | busybox sed -n 's/.*NUM=\([0-9]*\).*/\1/p'); LD_I=$((${LD_N:-0} - 1))
            while [ $LD_I -ge 0 ]; do mib del LBD_VLAN_TBL.$LD_I >/dev/null 2>&1; LD_I=$((LD_I - 1)); done
            LD_I=0
            for LD_X in $LD_L; do mib add LBD_VLAN_TBL >/dev/null 2>&1; mib set LBD_VLAN_TBL.$LD_I.vid "$LD_X" >/dev/null 2>&1; LD_I=$((LD_I + 1)); done
            LD_I=$((LD_I - 1)); [ "$(mib_num LBD_VLAN_TBL.$LD_I.vid)" = "${LD_L##* }" ] && [ "$(mib_num LBD_EXIST_PERIOD)" = "$LD_E" ] || ld_no "Could not save the settings"
        fi
        mib set LBD_ENABLE "$LD_ON" >/dev/null 2>&1; [ "$(mib_num LBD_ENABLE)" = "$LD_ON" ] || ld_no "Could not save the settings"
        mib commit >/dev/null 2>&1
        if lan_tool loop </dev/null >/dev/null 2>&1; then printf '{"ok":true,"live":true}'; else printf '{"ok":true,"live":false}'; fi
        exit 0
    fi

    # --- action=lan_opts_save: igmp=0|1 and/or block=0|1 ---
    if qs_has "action=lan_opts_save"; then
        printf "Status: 200 OK\r\nContent-Type: application/json\r\n\r\n"
        LO_BAD=""; LO_SET=0; LO_I=""; LO_B=""
        case "&$POST_DATA&" in *"&igmp=0&"*) LO_I=0 ;; *"&igmp=1&"*) LO_I=1 ;; esac
        case "&$POST_DATA&" in *"&block=0&"*) LO_B=0 ;; *"&block=1&"*) LO_B=1 ;; esac
        if [ -z "$LO_I$LO_B" ]; then printf '{"ok":false,"error":"Nothing to save"}'; exit 0; fi
        if [ -n "$LO_I" ]; then
            LO_MP=$(mib_val MP_MODE)
            case "$LO_MP" in ''|*[!0-9]*) printf '{"ok":false,"error":"This firmware has no IGMP Snooping setting"}'; exit 0 ;; esac
            # bit 2 = IGMP, bit 3 = MLD (the same for IPv6). The stock page sets both. The other bits belong to other features.
            if [ "$LO_I" = 1 ]; then LO_NEW=$((LO_MP | 12)); else LO_NEW=$((LO_MP & ~12)); fi
            if [ "$LO_NEW" != "$LO_MP" ]; then
                mib set MP_MODE "$LO_NEW" >/dev/null 2>&1; LO_SET=1
                [ "$(mib_val MP_MODE)" = "$LO_NEW" ] || { printf '{"ok":false,"error":"IGMP Snooping could not be saved"}'; exit 0; }
            fi
        fi
        if [ -n "$LO_B" ]; then
            LO_BL=$(mib_val WLAN_BLOCK_ETH2WIR)
            case "$LO_BL" in
                ''|*[!0-9]*) LO_BAD='{"ok":false,"error":"This firmware has no Ethernet to Wireless Blocking setting"}'; LO_B="" ;;
                "$LO_B") ;;
                *)  mib set WLAN_BLOCK_ETH2WIR "$LO_B" >/dev/null 2>&1; LO_SET=1
                    [ "$(mib_val WLAN_BLOCK_ETH2WIR)" = "$LO_B" ] || { LO_BAD='{"ok":false,"error":"Ethernet to Wireless Blocking could not be saved"}'; LO_B=""; } ;;
            esac
        fi
        [ "$LO_SET" = 1 ] && mib commit >/dev/null 2>&1
        LO_LIVE=true
        if [ -n "$LO_I" ]; then lan_snoop_apply "$LO_I" || LO_LIVE=false; fi
        if [ -n "$LO_B" ]; then lan_block_apply "$LO_B" || LO_LIVE=false; fi
        if [ -n "$LO_BAD" ]; then printf '%s' "$LO_BAD"; else printf '{"ok":true,"live":%s}' "$LO_LIVE"; fi
        exit 0
    fi

    # --- action=lan_ip_save: apply LAN IP address and subnet mask ---
    if qs_has "action=lan_ip_save"; then
        # br0 client mode: the address comes from the upstream DHCP server, so a
        # static one must not be applied (stock boa hides this form in that mode).
        CUR_DHCP_MODE=$(mib get DHCP_MODE 2>/dev/null | busybox cut -d'=' -f2- | busybox tr -d '\r\n ')
        if [ "$CUR_DHCP_MODE" = "3" ]; then
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "LAN IP is assigned by DHCP while DHCP mode is Client"
            exit 0
        fi
        FORM_IP=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
            | busybox grep '^ip=' | busybox cut -d'=' -f2-)
        FORM_IP=$(busybox httpd -d "$FORM_IP" | busybox tr -d '\r\n')
        FORM_SN=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
            | busybox grep '^subnet=' | busybox cut -d'=' -f2-)
        FORM_SN=$(busybox httpd -d "$FORM_SN" | busybox tr -d '\r\n')

        # Validate: four dot-separated octets 0-255
        VALID_IP=$(echo "$FORM_IP" | busybox awk -F. '
            NF==4 { ok=1; for(i=1;i<=4;i++) if($i!~/^[0-9]+$/||$i+0>255) ok=0; print ok; exit }
            { print 0 }')
        if [ "$VALID_IP" != "1" ]; then
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Invalid IP address"
            exit 0
        fi
        VALID_SN=$(echo "$FORM_SN" | busybox awk -F. '
            NF==4 { ok=1; for(i=1;i<=4;i++) if($i!~/^[0-9]+$/||$i+0>255) ok=0; print ok; exit }
            { print 0 }')
        if [ "$VALID_SN" != "1" ]; then
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Invalid subnet mask"
            exit 0
        fi

        CUR_IP=$(mib get LAN_IP_ADDR 2>/dev/null \
            | busybox grep "=" | busybox cut -d'=' -f2- \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        CUR_SN=$(mib get LAN_SUBNET 2>/dev/null \
            | busybox grep "=" | busybox cut -d'=' -f2- \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')

        # Not onto the hotspot's network, or the router no longer knows where to send what. Read as text: globals.env holds more than this.
        _HS_IP=""; _HS_BITS=""
        if [ -f /lmepisowifi/lmehspt.sh ]; then
            _HS_IP=$(busybox sed -n 's/^PORTAL_IP="\{0,1\}\([0-9.]*\).*/\1/p' /lmepisowifi/globals.env 2>/dev/null | busybox tail -n 1)
            _HS_BITS=$(busybox sed -n 's/^PORTAL_BITS="\{0,1\}\([0-9]*\).*/\1/p' /lmepisowifi/globals.env 2>/dev/null | busybox tail -n 1)
        fi
        POOL_S=$(mib_val LAN_DHCP_POOL_START); POOL_E=$(mib_val LAN_DHCP_POOL_END); POOL_GW=$(mib_val LAN_DHCP_GATEWAY)
        PLAN=$(lan_plan "$FORM_IP" "$FORM_SN" "$CUR_IP" "$CUR_SN" "$POOL_S" "$POOL_E" "$POOL_GW" "$_HS_IP" "${_HS_BITS:-24}")
        case "$PLAN" in
            "ok "*) ;;
            *)
                printf "Status: 400 Bad Request\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf '%s' "${PLAN:-The address could not be checked. Nothing was changed.}"
                exit 0 ;;
        esac

        mib set LAN_IP_ADDR "$FORM_IP"
        mib set LAN_SUBNET "$FORM_SN"
        LAN_MOVED=0
        if [ "$FORM_IP" != "$CUR_IP" ] || [ "$FORM_SN" != "$CUR_SN" ]; then
            LAN_MOVED=1
            # The DHCP range and gateway follow: same positions in the new network (lan_plan)
            if [ -n "$POOL_S" ] && [ -n "$POOL_E" ]; then
                read -r _ POOL_S POOL_E POOL_GW <<PLAN_EOT
$PLAN
PLAN_EOT
                mib set LAN_DHCP_POOL_START "$POOL_S"
                mib set LAN_DHCP_POOL_END "$POOL_E"
                mib set LAN_DHCP_GATEWAY "$POOL_GW"
                mib set DHCP_SUBNET_MASK "$FORM_SN"
            fi
        fi
        mib commit

        # Answer first: once the address is changed, the browser's connection is gone.
        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        printf '{"ip":"%s","moved":%s,"pool_start":"%s","pool_end":"%s","gateway":"%s"}' "$FORM_IP" "$LAN_MOVED" "$POOL_S" "$POOL_E" "$POOL_GW"
        (
            sleep 1
            [ "$LAN_MOVED" = "1" ] && /bin/ifconfig br0 "$FORM_IP" netmask "$FORM_SN" mtu 1500
            # udhcpd.conf holds the address, the range and the gateway: rebuild it and restart the server.
            sh /lmepisowifi/www2/sh/dhcp_control.sh restart
            # ifconfig took the default route away; Access Point and Extender setups have a fixed one
            [ ! -f /lmepisowifi/www2/data/br0_static.env ] || sh /lmepisowifi/www2/sh/br0static.sh apply >/dev/null 2>&1
        ) >/dev/null 2>&1 </dev/null &
        exit 0
    fi

    # --- action=dhcp_save: apply DHCP server pool/lease/DNS settings ---
    if qs_has "action=dhcp_save"; then
        FORM_POOL_START=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
            | busybox grep '^pool_start=' | busybox cut -d'=' -f2-)
        FORM_POOL_START=$(busybox httpd -d "$FORM_POOL_START" | busybox tr -d '\r\n')
        FORM_POOL_END=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
            | busybox grep '^pool_end=' | busybox cut -d'=' -f2-)
        FORM_POOL_END=$(busybox httpd -d "$FORM_POOL_END" | busybox tr -d '\r\n')
        FORM_MASK=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
            | busybox grep '^mask=' | busybox cut -d'=' -f2-)
        FORM_MASK=$(busybox httpd -d "$FORM_MASK" | busybox tr -d '\r\n')
        FORM_GATEWAY=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
            | busybox grep '^gateway=' | busybox cut -d'=' -f2-)
        FORM_GATEWAY=$(busybox httpd -d "$FORM_GATEWAY" | busybox tr -d '\r\n')
        FORM_LEASE=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
            | busybox grep '^lease=' | busybox cut -d'=' -f2-)
        FORM_LEASE=$(busybox httpd -d "$FORM_LEASE" | busybox tr -d '\r\n')
        FORM_DOMAIN=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
            | busybox grep '^domain=' | busybox cut -d'=' -f2-)
        FORM_DOMAIN=$(busybox httpd -d "$FORM_DOMAIN" | busybox tr -d '\r\n')
        FORM_DNS_OPT=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
            | busybox grep '^dns_opt=' | busybox cut -d'=' -f2-)
        FORM_DNS_OPT=$(busybox httpd -d "$FORM_DNS_OPT" | busybox tr -d '\r\n')
        FORM_DNS1=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
            | busybox grep '^dns1=' | busybox cut -d'=' -f2-)
        FORM_DNS1=$(busybox httpd -d "$FORM_DNS1" | busybox tr -d '\r\n')
        FORM_DNS2=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
            | busybox grep '^dns2=' | busybox cut -d'=' -f2-)
        FORM_DNS2=$(busybox httpd -d "$FORM_DNS2" | busybox tr -d '\r\n')
        FORM_DNS3=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
            | busybox grep '^dns3=' | busybox cut -d'=' -f2-)
        FORM_DNS3=$(busybox httpd -d "$FORM_DNS3" | busybox tr -d '\r\n')

        # Validate pool start/end, mask, gateway: four dot-separated octets 0-255
        # (same validator as lan_ip_save, reused rather than rewritten)
        VALID_START=$(echo "$FORM_POOL_START" | busybox awk -F. '
            NF==4 { ok=1; for(i=1;i<=4;i++) if($i!~/^[0-9]+$/||$i+0>255) ok=0; print ok; exit }
            { print 0 }')
        if [ "$VALID_START" != "1" ]; then
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Invalid pool start address"
            exit 0
        fi
        VALID_END=$(echo "$FORM_POOL_END" | busybox awk -F. '
            NF==4 { ok=1; for(i=1;i<=4;i++) if($i!~/^[0-9]+$/||$i+0>255) ok=0; print ok; exit }
            { print 0 }')
        if [ "$VALID_END" != "1" ]; then
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Invalid pool end address"
            exit 0
        fi
        VALID_MASK=$(echo "$FORM_MASK" | busybox awk -F. '
            NF==4 { ok=1; for(i=1;i<=4;i++) if($i!~/^[0-9]+$/||$i+0>255) ok=0; print ok; exit }
            { print 0 }')
        if [ "$VALID_MASK" != "1" ]; then
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Invalid subnet mask"
            exit 0
        fi
        VALID_GW=$(echo "$FORM_GATEWAY" | busybox awk -F. '
            NF==4 { ok=1; for(i=1;i<=4;i++) if($i!~/^[0-9]+$/||$i+0>255) ok=0; print ok; exit }
            { print 0 }')
        if [ "$VALID_GW" != "1" ]; then
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Invalid gateway address"
            exit 0
        fi

        # Lease: positive integer
        case "$FORM_LEASE" in
            ''|*[!0-9]*)
                printf "Status: 400 Bad Request\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "Invalid lease time"
                exit 0
                ;;
        esac
        if [ "$FORM_LEASE" -le 0 ]; then
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Lease time must be positive"
            exit 0
        fi

        # Domain: non-empty
        if [ -z "$FORM_DOMAIN" ]; then
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Domain must not be empty"
            exit 0
        fi
        # programs of the firmware get this text too, and what they do with odd characters is not known
        if [ "$LME_ROLE" = user ]; then
            case "$FORM_DOMAIN" in *[!A-Za-z0-9._-]*)
                printf "Status: 400 Bad Request\r\nContent-Type: text/plain\r\n\r\nThe domain can have letters, digits, dots, dashes and underscores"
                exit 0 ;;
            esac
        fi

        # DNS opt: 0/1 only
        case "$FORM_DNS_OPT" in
            0|1) ;;
            *) FORM_DNS_OPT=0 ;;
        esac

        # DNS servers are optional (dhcp_control.sh falls back to this router's
        # IP when dns_opt=0 or all three are blank) -- validate only if set.
        for _DNS_VAL in "$FORM_DNS1" "$FORM_DNS2" "$FORM_DNS3"; do
            if [ -n "$_DNS_VAL" ]; then
                _DNS_OK=$(echo "$_DNS_VAL" | busybox awk -F. '
                    NF==4 { ok=1; for(i=1;i<=4;i++) if($i!~/^[0-9]+$/||$i+0>255) ok=0; print ok; exit }
                    { print 0 }')
                if [ "$_DNS_OK" != "1" ]; then
                    printf "Status: 400 Bad Request\r\n"
                    printf "Content-Type: text/plain\r\n\r\n"
                    printf "Invalid DNS server address"
                    exit 0
                fi
            fi
        done

        mib set LAN_DHCP_POOL_START "$FORM_POOL_START"
        mib set LAN_DHCP_POOL_END "$FORM_POOL_END"
        mib set DHCP_SUBNET_MASK "$FORM_MASK"
        mib set LAN_DHCP_GATEWAY "$FORM_GATEWAY"
        mib set LAN_DHCP_LEASE "$FORM_LEASE"
        mib set LAN_DHCP_DOMAIN "$FORM_DOMAIN"
        mib set LAN_DHCP_DNS_OPT "$FORM_DNS_OPT"
        mib set DHCPS_DNS1 "$FORM_DNS1"
        mib set DHCPS_DNS2 "$FORM_DNS2"
        mib set DHCPS_DNS3 "$FORM_DNS3"
        mib commit

        sh /lmepisowifi/www2/sh/dhcp_control.sh restart

        printf "Status: 200 OK\r\n"
        printf "Content-Type: text/plain\r\n\r\n"
        printf "OK"
        exit 0
    fi

    # --- action=dhcp_enable: enable/disable DHCP server, rolled back by a revert timer unless confirmed ---
    if qs_has "action=dhcp_enable"; then
        FORM_MODE=$(echo "$POST_DATA" \
            | busybox sed -n 's/.*mode=\([^&]*\).*/\1/p' \
            | busybox tr -d '\r\n')
        case "$FORM_MODE" in
            0|1) ;;
            *)
                printf "Status: 400 Bad Request\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "Invalid mode value"
                exit 0
                ;;
        esac

        OLD_MODE=$(mib get DHCP_MODE 2>/dev/null \
            | busybox grep "=" | busybox cut -d'=' -f2- | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        [ -z "$OLD_MODE" ] && OLD_MODE=0

        # Save rollback state
        rm -f "$DHCP_REVERT_PENDING" "$DHCP_REVERT_MODE" "$DHCP_REVERT_START"
        echo "$OLD_MODE" > "$DHCP_REVERT_MODE"
        echo $$ > "$DHCP_REVERT_PENDING"
        date +%s > "$DHCP_REVERT_START"

        # The server toggle means "server" (2) or "off" (0). dhcp_control.sh
        # restart applies whatever DHCP_MODE now says — including stopping a
        # relay / br0 client left over from a mode set elsewhere.
        if [ "$FORM_MODE" = "0" ]; then
            dhcp_set_mode_mibs 0
        else
            dhcp_set_mode_mibs 2
        fi
        mib commit
        sh "$DHCP_CONTROL" restart >/dev/null 2>&1

        # Background revert timer
        (
            sleep $DHCP_REVERT_TIMEOUT
            if [ "$(cat "$DHCP_REVERT_PENDING" 2>/dev/null)" = "$$" ]; then   # of this save, not of a later one
                RB_MODE=$(cat "$DHCP_REVERT_MODE")
                dhcp_set_mode_mibs "$RB_MODE"
                mib commit
                sh "$DHCP_CONTROL" restart
                rm -f "$DHCP_REVERT_PENDING" "$DHCP_REVERT_MODE" "$DHCP_REVERT_START" "$DHCP_REVERT_RELAY"
            fi
        ) >/dev/null 2>&1 </dev/null &

        printf "Status: 200 OK\r\n"
        printf "Content-Type: text/plain\r\n\r\n"
        printf "OK"
        exit 0
    fi

    # --- action=dhcp_mode_save: choose off / server / relay / br0 client, like stock boa's "DHCP Mode" page ---
    #   mode=0|1|2|3  (stock DHCP_TYPE_T: 0 off, 1 relay, 2 server, 3 client)
    #   relay_server=<ipv4>   required for mode=1 (stored in the DHCPS MIB, the same one stock uses)
    # Same safety net as dhcp_enable: the previous mode is restored after
    # DHCP_REVERT_TIMEOUT unless the page confirms it can still be reached.
    if qs_has "action=dhcp_mode_save"; then
        FORM_MODE=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
            | busybox grep '^mode=' | busybox cut -d'=' -f2-)
        FORM_MODE=$(busybox httpd -d "$FORM_MODE" | busybox tr -d '\r\n')
        FORM_RELAY=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
            | busybox grep '^relay_server=' | busybox cut -d'=' -f2-)
        FORM_RELAY=$(busybox httpd -d "$FORM_RELAY" | busybox tr -d '\r\n')

        case "$FORM_MODE" in
            0|1|2|3) ;;
            *)
                printf "Status: 400 Bad Request\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "Invalid DHCP mode"
                exit 0
                ;;
        esac

        LAN_IP_NOW=$(mib get LAN_IP_ADDR 2>/dev/null \
            | busybox grep "=" | busybox cut -d'=' -f2- | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')

        if [ "$FORM_MODE" = "1" ]; then
            if ! dhcp_valid_ipv4 "$FORM_RELAY" || [ "$FORM_RELAY" = "0.0.0.0" ] || [ "$FORM_RELAY" = "255.255.255.255" ]; then
                printf "Status: 400 Bad Request\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "Invalid relay server address"
                exit 0
            fi
            if [ "$FORM_RELAY" = "$LAN_IP_NOW" ]; then
                printf "Status: 400 Bad Request\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "Relay server cannot be this router's own LAN IP"
                exit 0
            fi
        fi

        OLD_MODE=$(mib get DHCP_MODE 2>/dev/null \
            | busybox grep "=" | busybox cut -d'=' -f2- | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        case "$OLD_MODE" in 0|1|3) ;; *) OLD_MODE=2 ;; esac
        OLD_RELAY=$(mib get DHCPS 2>/dev/null \
            | busybox grep "=" | busybox cut -d'=' -f2- | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')

        # Save rollback state (mode, plus the relay server if this request changes it)
        rm -f "$DHCP_REVERT_PENDING" "$DHCP_REVERT_MODE" "$DHCP_REVERT_START" "$DHCP_REVERT_RELAY"
        echo "$OLD_MODE" > "$DHCP_REVERT_MODE"
        [ "$FORM_MODE" = "1" ] && [ -n "$OLD_RELAY" ] && echo "$OLD_RELAY" > "$DHCP_REVERT_RELAY"
        echo $$ > "$DHCP_REVERT_PENDING"
        date +%s > "$DHCP_REVERT_START"

        [ "$FORM_MODE" = "1" ] && mib set DHCPS "$FORM_RELAY"
        dhcp_set_mode_mibs "$FORM_MODE"
        mib commit

        if [ "$OLD_MODE" = "3" ] || [ "$FORM_MODE" = "3" ]; then
            # br0's address changes, so the connection serving this very request
            # is about to go away. Answer first, apply a moment later; the revert
            # timer below is what protects against ending up unreachable.
            ASYNC=true
            ( sleep 2; sh "$DHCP_CONTROL" restart ) >/dev/null 2>&1 </dev/null &
        else
            ASYNC=false
            if ! sh "$DHCP_CONTROL" restart >/dev/null 2>&1; then
                # Relay/server would not start: put everything back right now
                # instead of leaving a dead mode behind for the revert timer.
                [ -f "$DHCP_REVERT_RELAY" ] && mib set DHCPS "$OLD_RELAY"
                dhcp_set_mode_mibs "$OLD_MODE"
                mib commit
                sh "$DHCP_CONTROL" restart >/dev/null 2>&1
                rm -f "$DHCP_REVERT_PENDING" "$DHCP_REVERT_MODE" "$DHCP_REVERT_START" "$DHCP_REVERT_RELAY"
                printf "Status: 500 Internal Server Error\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "Could not start the new DHCP mode; the previous mode was restored"
                exit 0
            fi
        fi

        # Background revert timer (same shape as dhcp_enable's)
        (
            sleep $DHCP_REVERT_TIMEOUT
            if [ "$(cat "$DHCP_REVERT_PENDING" 2>/dev/null)" = "$$" ]; then   # of this save, not of a later one
                RB_MODE=$(cat "$DHCP_REVERT_MODE")
                [ -f "$DHCP_REVERT_RELAY" ] && mib set DHCPS "$(cat "$DHCP_REVERT_RELAY")"
                dhcp_set_mode_mibs "$RB_MODE"
                mib commit
                sh "$DHCP_CONTROL" restart
                rm -f "$DHCP_REVERT_PENDING" "$DHCP_REVERT_MODE" "$DHCP_REVERT_START" "$DHCP_REVERT_RELAY"
            fi
        ) >/dev/null 2>&1 </dev/null &

        # lan_ip is where this device will be reachable if it ends up on its
        # configured static address (i.e. any mode except client).
        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        printf '{"async":%s,"lan_ip":"%s"}' "$ASYNC" "$LAN_IP_NOW"
        exit 0
    fi

    # --- action=gpon_settings: apply GPON SN, LOID, LOID password, PLOAM password ---
    if qs_has "action=gpon_settings"; then
        FORM_SN=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
            | busybox grep '^gpon_sn=' | busybox cut -d'=' -f2-)
        FORM_SN=$(busybox httpd -d "$FORM_SN" | busybox tr -d '\r\n' \
            | busybox tr 'a-z' 'A-Z')
        FORM_LOID=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
            | busybox grep '^loid=' | busybox cut -d'=' -f2-)
        FORM_LOID=$(busybox httpd -d "$FORM_LOID" | busybox tr -d '\r\n')
        FORM_LOID_PW=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
            | busybox grep '^loid_passwd=' | busybox cut -d'=' -f2-)
        FORM_LOID_PW=$(busybox httpd -d "$FORM_LOID_PW" | busybox tr -d '\r\n')
        FORM_PLOAM=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
            | busybox grep '^ploam_passwd=' | busybox cut -d'=' -f2-)
        FORM_PLOAM=$(busybox httpd -d "$FORM_PLOAM" | busybox tr -d '\r\n')

        # Validate GPON SN: exactly 12 chars, first 4 letters, last 8 hex
        SN_LEN=$(echo -n "$FORM_SN" | busybox wc -c | busybox tr -d ' ')
        SN_VENDOR=$(echo "$FORM_SN" | busybox cut -c1-4)
        SN_HEX=$(echo "$FORM_SN" | busybox cut -c5-12)
        if [ "$SN_LEN" != "12" ]; then
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Invalid GPON SN: must be 12 characters"
            exit 0
        fi
        if ! echo "$SN_VENDOR" | busybox grep -qiE '^[A-Za-z]{4}$'; then
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Invalid GPON SN: first 4 chars must be letters"
            exit 0
        fi
        if ! echo "$SN_HEX" | busybox grep -qiE '^[0-9A-Fa-f]{8}$'; then
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Invalid GPON SN: last 8 chars must be hex digits"
            exit 0
        fi

        # Get current SN to detect change
        CUR_GPON_SN=$(mib get GPON_SN 2>/dev/null \
            | busybox grep "=" | busybox cut -d'=' -f2- \
            | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')

        SN_CHANGED=0
        [ "$FORM_SN" != "$CUR_GPON_SN" ] && SN_CHANGED=1

        # Apply all MIB settings synchronously before responding
        [ "$SN_CHANGED" = "1" ] && mib set GPON_SN "$FORM_SN"
        mib set LOID "$FORM_LOID"
        mib set LOID_PASSWD "$FORM_LOID_PW"
        mib set GPON_PLOAM_PASSWD "$FORM_PLOAM"
        mib commit

        # Check igmpd state now (before forking) so the subshell inherits the flag
        if busybox pidof igmpd >/dev/null; then
            NEED_IGMP_RESTART=1
        else
            NEED_IGMP_RESTART=0
        fi

        # Respond immediately — before omci_app restart can disrupt the connection
        printf "Status: 200 OK\r\n"
        printf "Content-Type: text/plain\r\n\r\n"
        printf "OK"

        # Restart omci_app (and optionally igmpd) in the background so the
        # HTTP response is already delivered before any network disruption occurs
        (
            # If SN changed, cycle the GPON link layer first
            if [ "$SN_CHANGED" = "1" ]; then
                diag gpon deactivate
                diag gpon set serialnumber "$FORM_SN"
                sleep 1
                gpon activate init-state o1
            fi

            # Stop igmpd if it was running
            if [ "$NEED_IGMP_RESTART" = "1" ]; then
                busybox killall igmpd 2>/dev/null
                sleep 1
                busybox killall -9 igmpd 2>/dev/null
            fi

            # Restart omci_app
            busybox killall omci_app 2>/dev/null
            sleep 1
            /etc/runomci.sh 2>/dev/null

            # Restart igmpd if it was originally running and runomci.sh didn't revive it
            if [ "$NEED_IGMP_RESTART" = "1" ]; then
                sleep 2
                if ! busybox pidof igmpd >/dev/null; then
                    /etc/runigmp.sh 2>/dev/null
                fi
            fi
        ) &

        exit 0
    fi


    # --- action=omci_cfg_set: apply editable OMCI MIB settings ---
    # Only fields present in the POST body are touched. Everything is validated
    # first (nothing is written if any field is bad), only changed values are
    # written, then omci_app is restarted the same way gpon_settings does. A
    # change to nothing but the debug level is applied live with omcicli.
    if qs_has "action=omci_cfg_set"; then
        _omci_mib() {
            mib get "$1" 2>/dev/null \
                | busybox grep "=" \
                | busybox cut -d'=' -f2- \
                | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
        }
        _omci_has() { mib get "$1" 2>/dev/null | busybox grep -q "="; }
        _omci_chk_int() {
            case "$1" in ''|*[!0-9]*) return 1 ;; esac
            [ "${#1}" -le 10 ] && [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]
        }
        _omci_valid() {   # name value
            case "$1" in
                dbg_level)      _omci_chk_int "$2" 0 4 ;;
                logfile)        case "$2" in 0|1|2|3|7|8) return 0 ;; *) return 1 ;; esac ;;
                logfile_mask)   _omci_chk_int "$2" 0 4294967295 ;;
                dual_mgmt)      _omci_chk_int "$2" 0 3 ;;
                veip_slot)      _omci_chk_int "$2" 0 255 ;;
                sw_ver1|sw_ver2)
                    [ -n "$2" ] && [ "${#2}" -le 14 ] \
                        && ! printf '%s' "$2" | busybox grep -q '[^A-Za-z0-9._+/ -]' ;;
                vpc)            _omci_chk_int "$2" 0 65535 ;;
                tm_opt)         _omci_chk_int "$2" 0 2 ;;
                custom_bdp|custom_rdp|custom_mcast|custom_me)
                                _omci_chk_int "$2" 0 4294967295 ;;
                vlan_cfg_type)  _omci_chk_int "$2" 0 1 ;;
                vlan_manu_mode) _omci_chk_int "$2" 0 3 ;;
                vlan_manu_vid)  _omci_chk_int "$2" 0 4094 || [ "$2" = "65535" ] ;;
                vlan_manu_pri)  _omci_chk_int "$2" 0 7 || [ "$2" = "255" ] ;;
                *)              return 1 ;;
            esac
        }
        _omci_lvl_word() {   # same mapping as /etc/runomci.sh get_omci_dbg_level
            case "$1" in 0|1) echo err ;; 2) echo warn ;; 3) echo info ;; 4) echo dbg ;; *) echo off ;; esac
        }

        OC_MAP="dbg_level:OMCI_DBGLVL logfile:OMCI_LOGFILE logfile_mask:OMCI_LOGFILE_MASK dual_mgmt:DUAL_MGMT_MODE veip_slot:OMCI_VEIP_SLOT_ID sw_ver1:OMCI_SW_VER1 sw_ver2:OMCI_SW_VER2 vpc:OMCI_VENDOR_PRODUCT_CODE tm_opt:OMCI_TM_OPT custom_bdp:OMCI_CUSTOM_BDP custom_rdp:OMCI_CUSTOM_RDP custom_mcast:OMCI_CUSTOM_MCAST custom_me:OMCI_CUSTOM_ME vlan_cfg_type:VLAN_CFG_TYPE vlan_manu_mode:VLAN_MANU_MODE vlan_manu_vid:VLAN_MANU_TAG_VID vlan_manu_pri:VLAN_MANU_TAG_PRI"

        # Phase 1: parse + validate every submitted field, remember the changed ones
        OC_CHANGES=""      # "KEY=value" lines, one per change
        OC_CHANGED_N=0
        OC_ONLY_DBG=1
        OC_NEW_DBG=""
        for _P in $OC_MAP; do
            _N="${_P%%:*}"
            _K="${_P#*:}"
            echo "$POST_DATA" | busybox sed 's/&/\n/g' | busybox grep -q "^${_N}=" || continue
            _VAL=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' | busybox grep "^${_N}=" \
                | busybox head -n1 | busybox cut -d'=' -f2-)
            _VAL=$(busybox httpd -d "$_VAL" | busybox tr -d '\r\n')
            case "$_N" in
                sw_ver1|sw_ver2) ;;
                *) # numeric: drop leading zeros so it compares/stores canonically
                   case "$_VAL" in *[!0-9]*) ;; *)
                       _VAL=$(printf '%s' "$_VAL" | busybox sed 's/^0*//')
                       [ -z "$_VAL" ] && _VAL=0 ;;
                   esac ;;
            esac
            if ! _omci_valid "$_N" "$_VAL"; then
                printf "Status: 400 Bad Request\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "Invalid value for %s" "$_N"
                exit 0
            fi
            # Skip settings this firmware build doesn't have
            _omci_has "$_K" || continue
            _CUR=$(_omci_mib "$_K")
            [ "$_VAL" = "$_CUR" ] && continue
            OC_CHANGES="${OC_CHANGES}${_K}=${_VAL}
"
            OC_CHANGED_N=$((OC_CHANGED_N + 1))
            if [ "$_N" = "dbg_level" ]; then
                OC_NEW_DBG="$_VAL"
            else
                OC_ONLY_DBG=0
            fi
        done

        if [ "$OC_CHANGED_N" -eq 0 ]; then
            printf "Status: 200 OK\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "OK:nochange"
            exit 0
        fi

        # Phase 2: write + commit
        printf '%s' "$OC_CHANGES" | while IFS='=' read -r _K _V; do
            [ -n "$_K" ] && mib set "$_K" "$_V"
        done
        mib commit

        OMCI_WAS_RUNNING=0
        busybox pidof omci_app >/dev/null 2>&1 && OMCI_WAS_RUNNING=1

        if [ "$OMCI_WAS_RUNNING" = "0" ]; then
            # omci_app isn't up: values are saved and picked up by the next start
            printf "Status: 200 OK\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "OK:saved"
            exit 0
        fi

        if [ "$OC_ONLY_DBG" = "1" ] && type omcicli >/dev/null 2>&1; then
            # Debug level only: apply live, no omci_app restart
            _W=$(_omci_lvl_word "$OC_NEW_DBG")
            printf "Status: 200 OK\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "OK:live"
            ( omcicli set log "$_W" "$_W" >/dev/null 2>&1 ) &
            exit 0
        fi

        if busybox pidof igmpd >/dev/null; then
            NEED_IGMP_RESTART=1
        else
            NEED_IGMP_RESTART=0
        fi

        # Respond first, then restart omci_app (same sequence as gpon_settings)
        printf "Status: 200 OK\r\n"
        printf "Content-Type: text/plain\r\n\r\n"
        printf "OK:restart"
        (
            if [ "$NEED_IGMP_RESTART" = "1" ]; then
                busybox killall igmpd 2>/dev/null
                sleep 1
                busybox killall -9 igmpd 2>/dev/null
            fi
            busybox killall omci_app 2>/dev/null
            sleep 1
            /etc/runomci.sh 2>/dev/null
            if [ "$NEED_IGMP_RESTART" = "1" ]; then
                sleep 2
                if ! busybox pidof igmpd >/dev/null; then
                    /etc/runigmp.sh 2>/dev/null
                fi
            fi
        ) &
        exit 0
    fi

    # --- action=epon_settings: apply EPON LOID, LOID password and LLID/MAC mapping ---
    if qs_has "action=epon_settings"; then
        FORM_LOID=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
            | busybox grep '^loid=' | busybox cut -d'=' -f2-)
        FORM_LOID=$(busybox httpd -d "$FORM_LOID" | busybox tr -d '\r\n')
        FORM_LOID_PW=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
            | busybox grep '^loid_passwd=' | busybox cut -d'=' -f2-)
        FORM_LOID_PW=$(busybox httpd -d "$FORM_LOID_PW" | busybox tr -d '\r\n')

        # Validate LOID (1-24 chars) and LOID password (0-12 chars), same limits
        # as the vendor EPON page. Restricted charset: these values are later
        # handed to oamcli as arguments.
        if [ -z "$FORM_LOID" ] || [ "${#FORM_LOID}" -gt 24 ]; then
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Invalid LOID: must be 1-24 characters"
            exit 0
        fi
        if ! printf '%s' "$FORM_LOID" | busybox grep -qE '^[A-Za-z0-9._@:#+~=!*^%,/?-]+$'; then
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Invalid LOID: contains unsupported characters"
            exit 0
        fi
        if [ "${#FORM_LOID_PW}" -gt 12 ]; then
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Invalid LOID password: must be at most 12 characters"
            exit 0
        fi
        if [ -n "$FORM_LOID_PW" ] && ! printf '%s' "$FORM_LOID_PW" | busybox grep -qE '^[A-Za-z0-9._@:#+~=!*^%,/?-]+$'; then
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Invalid LOID password: contains unsupported characters"
            exit 0
        fi

        # Validate every submitted LLID MAC (mac0=..&mac1=..) BEFORE writing anything
        E_NUM=$(mib get EPON_LLID_TBL.NUM 2>/dev/null \
            | busybox grep "=" | busybox cut -d'=' -f2 | busybox tr -cd '0-9')
        [ -z "$E_NUM" ] && E_NUM=0
        [ "$E_NUM" -gt 8 ] && E_NUM=8
        MAC_LIST=""     # "idx=aa:bb:cc:dd:ee:ff" entries, space separated
        E_I=0
        while [ "$E_I" -lt "$E_NUM" ]; do
            E_FMAC=$(echo "$POST_DATA" | busybox sed 's/&/\n/g' \
                | busybox grep "^mac${E_I}=" | busybox cut -d'=' -f2-)
            E_FMAC=$(busybox httpd -d "$E_FMAC" | busybox tr -d '\r\n' | busybox tr 'A-F' 'a-f')
            if [ -n "$E_FMAC" ]; then
                if ! printf '%s' "$E_FMAC" | busybox grep -qE '^([0-9a-f]{2}:){5}[0-9a-f]{2}$'; then
                    printf "Status: 400 Bad Request\r\n"
                    printf "Content-Type: text/plain\r\n\r\n"
                    printf "Invalid MAC for LLID index %s: must be xx:xx:xx:xx:xx:xx" "$E_I"
                    exit 0
                fi
                E_FIRST=$(printf '%s' "$E_FMAC" | busybox cut -c1-2)
                if [ "$E_FMAC" = "00:00:00:00:00:00" ] || [ $(( 0x$E_FIRST & 1 )) -eq 1 ]; then
                    printf "Status: 400 Bad Request\r\n"
                    printf "Content-Type: text/plain\r\n\r\n"
                    printf "Invalid MAC for LLID index %s: must be a non-zero unicast address" "$E_I"
                    exit 0
                fi
                MAC_LIST="$MAC_LIST $E_I=$E_FMAC"
            fi
            E_I=$((E_I + 1))
        done

        # Apply all MIB settings synchronously before responding.
        # *_OLD copies are kept in step, as the vendor EPON page does.
        MIB_ERR=0
        mib set LOID "$FORM_LOID"
        mib set LOID_OLD "$FORM_LOID"
        mib set LOID_PASSWD "$FORM_LOID_PW"
        mib set LOID_PASSWD_OLD "$FORM_LOID_PW"
        for ENT in $MAC_LIST; do
            E_IDX=${ENT%%=*}
            E_VAL=${ENT#*=}
            E_HEX=$(printf '%s' "$E_VAL" | busybox tr -d ':')
            SET_OUT=$(mib set "EPON_LLID_TBL.$E_IDX.macAddr" "$E_HEX" 2>&1)
            if printf '%s' "$SET_OUT" | busybox grep -qi "fail"; then
                MIB_ERR=1
            fi
        done
        mib commit

        if [ "$MIB_ERR" = "1" ]; then
            printf "Status: 500 Internal Server Error\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Failed to save one or more LLID MAC entries"
            exit 0
        fi

        # Respond immediately, then push the new values into the running EPON
        # OAM daemon (same oamcli calls the vendor page makes). Detached with
        # its output discarded so the HTTP connection closes right away.
        printf "Status: 200 OK\r\n"
        printf "Content-Type: text/plain\r\n\r\n"
        printf "OK"

        (
            if [ -x /bin/oamcli ]; then
                E_J=0
                while [ "$E_J" -lt "$E_NUM" ]; do
                    /bin/oamcli set ctc loid "$E_J" "$FORM_LOID" "$FORM_LOID_PW"
                    E_J=$((E_J + 1))
                done
                for ENT in $MAC_LIST; do
                    /bin/oamcli set config mac "${ENT%%=*}" "${ENT#*=}"
                done
            fi
        ) >/dev/null 2>&1 &

        exit 0
    fi

    # --- action=devicelimit: set WLAN_TOTAL_MAX_STA ---
    if echo "$QUERY_STRING" | busybox grep -q "action=devicelimit"; then
        FORM_MAXSTA=$(echo "$POST_DATA" \
            | busybox sed -n 's/.*maxsta=\([^&]*\).*/\1/p' \
            | busybox tr -d '\r\n')
        case "$FORM_MAXSTA" in
            ''|*[!0-9]*) FORM_MAXSTA="" ;;
        esac
        if [ -n "$FORM_MAXSTA" ] && [ "$FORM_MAXSTA" -le 64 ]; then
            mib set WLAN_TOTAL_MAX_STA "$FORM_MAXSTA"
            mib commit
            printf "Status: 200 OK\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "OK"
            ( wlan_apply restart ) &
        else
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Invalid value"
        fi
        exit 0
    fi

    # --- LAN port set: a POST without an action that has 'port=' in its body ---
    # Only without one: the actions further down would otherwise become a port change when their body has "port=" in it, and a
    # regular user who may only restart the router could switch a LAN port off.
    if ! qs_has "action=" && echo "$POST_DATA" | busybox grep -q "port="; then
        PORT=$(echo "$POST_DATA" | busybox sed -n 's/.*port=\([^&]*\).*/\1/p' | busybox tr -d '\r\n')
        POWER=$(echo "$POST_DATA" | busybox sed -n 's/.*power=\([^&]*\).*/\1/p' | busybox tr -d '\r\n')
        SPEED_RAW=$(echo "$POST_DATA" | busybox sed -n 's/.*speed=\([^&]*\).*/\1/p' | busybox tr -d '\r\n')
        SPEED_RAW=$(echo "$SPEED_RAW" | busybox sed 's/+/ /g')
        SPEED=$(busybox httpd -d "$SPEED_RAW" | busybox tr -d '\r\n')

        # Validate port
        case "$PORT" in
            1|2) ;;
            *)
                printf "Status: 400 Bad Request\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "Invalid port: '%s'" "$PORT"
                exit 0
                ;;
        esac

        # Validate power
        case "$POWER" in
            enable|disable|"") ;;
            *)
                printf "Status: 400 Bad Request\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "Invalid power value: '%s'" "$POWER"
                exit 0
                ;;
        esac

        # Read current port state for rollback
        STATUS_RAW=$(sh "$LAN_SH" status 2>&1)
        if [ "$PORT" = "1" ]; then
            OLD_PWR_VAL=$(echo "$STATUS_RAW" | busybox sed -n 's/.*PORT1_PWR="\([^"]*\)".*/\1/p')
            OLD_SPD=$(echo "$STATUS_RAW" | busybox sed -n 's/.*PORT1_SPEED="\([^"]*\)".*/\1/p')
        else
            OLD_PWR_VAL=$(echo "$STATUS_RAW" | busybox sed -n 's/.*PORT2_PWR="\([^"]*\)".*/\1/p')
            OLD_SPD=$(echo "$STATUS_RAW" | busybox sed -n 's/.*PORT2_SPEED="\([^"]*\)".*/\1/p')
        fi
        case "$OLD_PWR_VAL" in
            enabled)  OLD_POWER=enable  ;;
            disabled) OLD_POWER=disable ;;
            *)        OLD_POWER=""      ;;
        esac

        # Build argument list for lan.sh
        ARGS="$PORT"
        case "$POWER" in
            enable)  ARGS="$ARGS --enable"  ;;
            disable) ARGS="$ARGS --disable" ;;
        esac
        if [ -n "$SPEED" ]; then
            ARGS="$ARGS --speed $SPEED"
        fi

        OUT=$(sh "$LAN_SH" $ARGS 2>&1)

        if echo "$OUT" | busybox grep -q 'STATUS="SUCCESS"'; then
            # Save rollback state and start background revert timer
            rm -f "$LAN_REVERT_PENDING" "$LAN_REVERT_PORT" "$LAN_REVERT_POWER" "$LAN_REVERT_SPEED" "$LAN_REVERT_START"
            echo "$PORT"      > "$LAN_REVERT_PORT"
            echo "$OLD_POWER" > "$LAN_REVERT_POWER"
            echo "$OLD_SPD"   > "$LAN_REVERT_SPEED"
            echo $$ > "$LAN_REVERT_PENDING"
            date +%s > "$LAN_REVERT_START"

            # Persist the new speed to startup.sh so it survives reboots.
            # Expand the user-supplied SPEED into canonical ordered abilities
            # (same ordering lan.sh uses: 10h 10f 100h 100f 1000f).
            # "auto" means all speeds enabled = the default after reboot, so
            # remove any existing entry for this port rather than adding one.
            if [ -n "$SPEED" ]; then
                if echo "$SPEED" | busybox grep -qi "auto"; then
                    PERSIST_SPEED=""
                else
                    _SPDC=$(busybox echo "$SPEED" | busybox tr '[:upper:]' '[:lower:]')
                    PERSIST_SPEED=""
                    for _SP in 10h 10f 100h 100f 1000f; do
                        case " $_SPDC " in
                            *" $_SP "*) PERSIST_SPEED="$PERSIST_SPEED $_SP" ;;
                        esac
                    done
                    PERSIST_SPEED="${PERSIST_SPEED# }"
                fi
                update_startup_speed "$PORT" "$PERSIST_SPEED"
            fi

            (
                sleep $LAN_REVERT_TIMEOUT
                if [ "$(cat "$LAN_REVERT_PENDING" 2>/dev/null)" = "$$" ]; then   # of this save, not of a later one
                    RB_PORT=$(cat "$LAN_REVERT_PORT")
                    RB_PWR=$(cat "$LAN_REVERT_POWER")
                    RB_SPD=$(busybox tr ',' ' ' < "$LAN_REVERT_SPEED")
                    RB_ARGS="$RB_PORT"
                    case "$RB_PWR" in
                        enable)  RB_ARGS="$RB_ARGS --enable"  ;;
                        disable) RB_ARGS="$RB_ARGS --disable" ;;
                    esac
                    [ -n "$RB_SPD" ] && RB_ARGS="$RB_ARGS --speed $RB_SPD"
                    sh "$LAN_SH" $RB_ARGS 2>&1
                    rm -f "$LAN_REVERT_PENDING" "$LAN_REVERT_PORT" "$LAN_REVERT_POWER" "$LAN_REVERT_SPEED" "$LAN_REVERT_START"
                    # Also revert startup.sh back to the pre-change speed so
                    # the next reboot does not re-apply the discarded setting.
                    if echo "$RB_SPD" | busybox grep -qi "auto" || [ -z "$RB_SPD" ]; then
                        RB_PERSIST=""
                    else
                        _RBDC=$(busybox echo "$RB_SPD" | busybox tr '[:upper:]' '[:lower:]')
                        RB_PERSIST=""
                        for _RBSP in 10h 10f 100h 100f 1000f; do
                            case " $_RBDC " in
                                *" $_RBSP "*) RB_PERSIST="$RB_PERSIST $_RBSP" ;;
                            esac
                        done
                        RB_PERSIST="${RB_PERSIST# }"
                    fi
                    update_startup_speed "$RB_PORT" "$RB_PERSIST"
                fi
            ) &

            printf "Status: 200 OK\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "OK"
        else
            ERR=$(echo "$OUT" | busybox sed -n 's/.*ERROR="\([^"]*\)".*/\1/p')
            [ -z "$ERR" ] && ERR="$OUT"
            printf "Status: 500 Internal Server Error\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "%s" "$ERR"
        fi
        exit 0
    fi

    # --- action=reboot: immediate device reboot ---
    # Exact match only. This used to be a bare substring test, which also caught
    # action=reboot_sched_set (tested later in this file): saving an auto-reboot
    # schedule was answered with "Missing confirmation" and never stored, and a
    # schedule POST that did carry confirm=1 would have rebooted the router.
    if echo "$QUERY_STRING" | busybox grep -qE '(^|&)action=reboot(&|$)'; then
        FORM_CONFIRM=$(echo "$POST_DATA" \
            | busybox sed -n 's/.*confirm=\([^&]*\).*/\1/p' \
            | busybox tr -d '\r\n')
        if [ "$FORM_CONFIRM" != "1" ]; then
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Missing confirmation"
            exit 0
        fi
        printf "Status: 200 OK\r\n"
        printf "Content-Type: text/plain\r\n\r\n"
        printf "OK"
        ( sleep 1; [ -f /lmepisowifi/www2/sh/data_flush_reboot.sh ] && sh /lmepisowifi/www2/sh/data_flush_reboot.sh; busybox sync 2>/dev/null; reboot ) &
        exit 0
    fi

    # --- action=reboot_sched_set: write schedule config and (re)start background daemon ---
    # No crond required.  reboot_sched.sh runs as a persistent background process
    # started by startup.sh.  lme.cgi kills the old instance and starts a new one
    # so config changes take effect immediately without a reboot.
    if qs_has "action=reboot_sched_set"; then
        SCHED_FILE=/lmepisowifi/reboot_sched.conf
        SCHED_DAEMON=/lmepisowifi/www2/sh/reboot_sched.sh
        SCHED_PID=/tmp/reboot_sched.pid

        FORM_MODE=$(echo "$POST_DATA" \
            | busybox sed -n 's/.*mode=\([^&]*\).*/\1/p' \
            | busybox tr -d '\r\n')
        case "$FORM_MODE" in
            none|uptime|time) ;;
            *)
                printf "Status: 400 Bad Request\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "Invalid mode"
                exit 0
                ;;
        esac

        # ── Helper: kill the running daemon instance (if any) ────────────────
        _kill_sched_daemon() {
            if [ -f "$SCHED_PID" ]; then
                OLD_PID=$(cat "$SCHED_PID" | busybox tr -d '\r\n')
                if [ -n "$OLD_PID" ]; then
                    kill "$OLD_PID" 2>/dev/null
                    busybox sleep 1
                    kill -0 "$OLD_PID" 2>/dev/null && kill -9 "$OLD_PID" 2>/dev/null
                fi
                rm -f "$SCHED_PID"
            fi
            busybox pkill -f "$SCHED_DAEMON" 2>/dev/null || true
            rm -f /tmp/reboot_sched_fired
        }

        # ── Helper: update startup.sh BEGIN_REBOOT_SCHED section ────────────
        _update_startup_sched() {
            _UPD_ENABLE="$1"
            [ ! -f "$STARTUP_SH" ] && return
            _UPD_TMP="$STARTUP_SH.$$"
            busybox awk \
                -v enable="$_UPD_ENABLE" \
                -v daemon="$SCHED_DAEMON" \
                'BEGIN { in_sec=0 }
                 /^# --- BEGIN_REBOOT_SCHED ---/ { print; in_sec=1; next }
                 /^# --- END_REBOOT_SCHED ---/   {
                     if (enable == "1") { print daemon " &" }
                     in_sec=0; print; next
                 }
                 in_sec { next }
                 { print }' \
                "$STARTUP_SH" > "$_UPD_TMP" \
            && [ -s "$_UPD_TMP" ] && busybox chmod 755 "$_UPD_TMP" && { busybox sync 2>/dev/null; true; } && busybox mv "$_UPD_TMP" "$STARTUP_SH"
            rm -f "$_UPD_TMP"
        }

        # ── mode=none ─────────────────────────────────────────────────────────
        if [ "$FORM_MODE" = "none" ]; then
            _kill_sched_daemon
            rm -f "$SCHED_FILE"
            _update_startup_sched 0
            printf "Status: 200 OK\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "OK"
            exit 0
        fi

        # ── mode=uptime ───────────────────────────────────────────────────────
        if [ "$FORM_MODE" = "uptime" ]; then
            FORM_UPSECS=$(echo "$POST_DATA" \
                | busybox sed -n 's/.*uptime_secs=\([^&]*\).*/\1/p' \
                | busybox tr -d '\r\n')
            case "$FORM_UPSECS" in
                ''|*[!0-9]*)
                    printf "Status: 400 Bad Request\r\n"
                    printf "Content-Type: text/plain\r\n\r\n"
                    printf "Invalid uptime_secs"
                    exit 0
                    ;;
            esac
            FORM_UPSECS=$(printf '%s' "$FORM_UPSECS" | busybox sed 's/^0*\([0-9]\)/\1/')      # 0003600 is not a number in JSON
            # An hour at least: this goes on at every start, and shorter ones left no time to switch it off again
            if [ "${#FORM_UPSECS}" -gt 9 ] || [ "$FORM_UPSECS" -lt 3600 ]; then
                printf "Status: 400 Bad Request\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "The uptime must be at least 1 hour"
                exit 0
            fi

            _kill_sched_daemon
            printf 'mode=uptime\nuptime_secs=%s\n' "$FORM_UPSECS" > "$SCHED_FILE"
            _update_startup_sched 1
            ( "$SCHED_DAEMON" ) >/dev/null 2>&1 </dev/null &

            printf "Status: 200 OK\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "OK"
            exit 0
        fi

        # ── mode=time ─────────────────────────────────────────────────────────
        if [ "$FORM_MODE" = "time" ]; then
            FORM_TOD=$(echo "$POST_DATA" \
                | busybox sed -n 's/.*tod_time=\([^&]*\).*/\1/p' \
                | busybox tr -d '\r\n')
            FORM_TOD=$(busybox httpd -d "$FORM_TOD" | busybox tr -d '\r\n')
            FORM_DAYS=$(echo "$POST_DATA" \
                | busybox sed -n 's/.*days=\([^&]*\).*/\1/p' \
                | busybox tr -d '\r\n')
            FORM_DAYS=$(busybox httpd -d "$FORM_DAYS" | busybox tr -d '\r\n')

            TOD_HOUR=$(echo "$FORM_TOD" | busybox cut -d':' -f1)
            TOD_MIN=$(echo  "$FORM_TOD" | busybox cut -d':' -f2)
            case "$TOD_HOUR" in ''|*[!0-9]*) TOD_HOUR=4 ;; esac
            case "$TOD_MIN"  in ''|*[!0-9]*) TOD_MIN=0  ;; esac
            # Read both as DECIMAL. printf %d below (and in reboot_sched.sh)
            # treats a leading 0 as octal, so "08"/"09" -- exactly what
            # <input type=time> sends for 08:xx and xx:09 -- errored and were
            # saved as 0 (08:30 became 0:30, 04:08 became 4:00). Strip leading
            # zeros; an over-long digit run is clamped by the range checks.
            TOD_HOUR=$(printf '%s' "$TOD_HOUR" | busybox sed 's/^0*\([0-9]\)/\1/')
            TOD_MIN=$(printf '%s' "$TOD_MIN" | busybox sed 's/^0*\([0-9]\)/\1/')
            [ "${#TOD_HOUR}" -gt 2 ] && TOD_HOUR=23
            [ "${#TOD_MIN}" -gt 2 ] && TOD_MIN=59
            [ "$TOD_HOUR" -gt 23 ] && TOD_HOUR=23
            [ "$TOD_MIN"  -gt 59 ] && TOD_MIN=59

            SAFE_DAYS=""
            IFS=','
            for D in $FORM_DAYS; do
                case "$D" in
                    0|1|2|3|4|5|6)
                        [ -z "$SAFE_DAYS" ] && SAFE_DAYS="$D" \
                            || SAFE_DAYS="${SAFE_DAYS},${D}"
                        ;;
                esac
            done
            unset IFS

            _kill_sched_daemon
            printf 'mode=time\ntod_time=%d:%02d\ndays=%s\n' \
                "$TOD_HOUR" "$TOD_MIN" "$SAFE_DAYS" > "$SCHED_FILE"
            _update_startup_sched 1
            ( "$SCHED_DAEMON" ) >/dev/null 2>&1 </dev/null &

            printf "Status: 200 OK\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "OK"
            exit 0
        fi
    fi

    # --- Main WLAN save ---
    # A POST without an action is a LAN port (above) or, here, the old WiFi form. A regular user gets only the first one.
    [ "$LME_ROLE" != user ] || user_no
    FORM_SSID=$(echo "$POST_DATA" \
        | busybox sed -n 's/.*ssid=\([^&]*\).*/\1/p')
    FORM_SSID=$(busybox httpd -d "$FORM_SSID" \
        | busybox tr -d '\r\n')

    FORM_CHANNEL=$(echo "$POST_DATA" \
        | busybox sed -n 's/.*channel=\([^&]*\).*/\1/p' \
        | busybox tr -d '\r\n')
    case "$FORM_CHANNEL" in
        ''|*[!0-9]*) FORM_CHANNEL="" ;;
    esac

    FORM_BAND=$(echo "$POST_DATA" \
        | busybox sed -n 's/.*wlanband=\([^&]*\).*/\1/p' \
        | busybox tr -d '\r\n')
    case "$FORM_BAND" in
        ''|*[!0-9]*) FORM_BAND="" ;;
    esac

    FORM_DISABLED=$(echo "$POST_DATA" \
        | busybox sed -n 's/.*disabled=\([^&]*\).*/\1/p' \
        | busybox tr -d '\r\n')
    case "$FORM_DISABLED" in
        0|1) ;;
        *) FORM_DISABLED="" ;;
    esac

    FORM_CW=$(echo "$POST_DATA" \
        | busybox sed -n 's/.*channelwidth=\([^&]*\).*/\1/p' \
        | busybox tr -d '\r\n')
    case "$FORM_CW" in
        0|1) ;;
        *) FORM_CW="" ;;
    esac

    FORM_CB=$(echo "$POST_DATA" \
        | busybox sed -n 's/.*controlband=\([^&]*\).*/\1/p' \
        | busybox tr -d '\r\n')
    case "$FORM_CB" in
        0|1) ;;
        *) FORM_CB="" ;;
    esac

    FORM_TXPOWER=$(echo "$POST_DATA" \
        | busybox sed -n 's/.*txpower=\([^&]*\).*/\1/p' \
        | busybox tr -d '\r\n')
    case "$FORM_TXPOWER" in
        0|1|2|3|4) ;;
        *) FORM_TXPOWER="" ;;
    esac

    if [ -n "$FORM_SSID" ]; then
        rm -f "$REVERT_PENDING" "$REVERT_ROLLBACK" "$REVERT_ROLLBACK_CH" "$REVERT_ROLLBACK_BAND" "$REVERT_ROLLBACK_DIS" "$REVERT_ROLLBACK_CW" "$REVERT_ROLLBACK_CB" "$REVERT_ROLLBACK_TP" "$REVERT_START"

        # Read current disabled state BEFORE applying changes so we know
        # whether the disabled flag is actually transitioning.
        CURRENT_DIS=$(get_disabled)

        mib set WLAN1_MBSSIB_TBL.0.ssid "$FORM_SSID"
        [ -n "$FORM_BAND" ]     && mib set WLAN1_MBSSIB_TBL.0.wlanBand "$FORM_BAND"
        [ -n "$FORM_DISABLED" ] && mib set WLAN1_MBSSIB_TBL.0.wlanDisabled "$FORM_DISABLED"
        [ -n "$FORM_CHANNEL" ]  && mib set WLAN1_CHANNEL "$FORM_CHANNEL"
        [ -n "$FORM_CW" ]       && mib set WLAN1_CHANNELWIDTH "$FORM_CW"
        [ -n "$FORM_CB" ]       && mib set WLAN1_CONTROLBAND "$FORM_CB"
        [ -n "$FORM_TXPOWER" ]  && mib set WLAN1_RFPOWER_SCALE "$FORM_TXPOWER"

        mib commit

        # Skip revert only when WLAN was already off and is staying off.
        # Any transition (enabled->disabled or disabled->enabled) needs the
        # full revert flow -- especially enabled->disabled which can lock the user out.
        if [ "$FORM_DISABLED" = "1" ] && [ "$CURRENT_DIS" = "1" ]; then
            printf "Status: 200 OK\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "OK"
            exit 0
        fi

        # WLAN state is changing, or WLAN is on -- save rollback, arm revert timer, restart
        get_ssid         > "$REVERT_ROLLBACK"
        get_channel      > "$REVERT_ROLLBACK_CH"
        get_wlanband     > "$REVERT_ROLLBACK_BAND"
        get_disabled     > "$REVERT_ROLLBACK_DIS"
        get_channelwidth > "$REVERT_ROLLBACK_CW"
        get_controlband  > "$REVERT_ROLLBACK_CB"
        get_txpower      > "$REVERT_ROLLBACK_TP"

        echo $$ > "$REVERT_PENDING"
        date +%s > "$REVERT_START"

        (
            sleep $REVERT_TIMEOUT
            if [ "$(cat "$REVERT_PENDING" 2>/dev/null)" = "$$" ]; then   # of this save, not of a later one
                ORIG_DIS=$(cat "$REVERT_ROLLBACK_DIS")
                mib set WLAN1_MBSSIB_TBL.0.ssid "$(cat $REVERT_ROLLBACK)"
                mib set WLAN1_MBSSIB_TBL.0.wlanBand "$(cat $REVERT_ROLLBACK_BAND)"
                mib set WLAN1_MBSSIB_TBL.0.wlanDisabled "$ORIG_DIS"
                mib set WLAN1_CHANNEL "$(cat $REVERT_ROLLBACK_CH)"
                mib set WLAN1_CHANNELWIDTH "$(cat $REVERT_ROLLBACK_CW)"
                mib set WLAN1_CONTROLBAND "$(cat $REVERT_ROLLBACK_CB)"
                mib set WLAN1_RFPOWER_SCALE "$(cat $REVERT_ROLLBACK_TP)"
                mib commit
                wlan_apply restart
                rm -f "$REVERT_PENDING" "$REVERT_ROLLBACK" "$REVERT_ROLLBACK_CH" "$REVERT_ROLLBACK_BAND" "$REVERT_ROLLBACK_DIS" "$REVERT_ROLLBACK_CW" "$REVERT_ROLLBACK_CB" "$REVERT_ROLLBACK_TP" "$REVERT_START"
            fi
        ) &

        wlan_apply restart

        printf "Status: 200 OK\r\n"
        printf "Content-Type: text/plain\r\n\r\n"
        printf "OK"
        exit 0
    fi
fi

# Fallback
printf "Status: 302 Found\r\n"
printf "Location: /wlan24.html\r\n\r\n"

