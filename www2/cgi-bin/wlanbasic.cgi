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

# wlanbasic.cgi — WiFi Basic Settings
# Manages 6 interfaces per radio: main AP (idx 0), VAPs (idx 1-4), VXD/repeater (idx 5)
# Band 24 → WLAN1_* / wlan1    Band 5 → WLAN_* / wlan0

SESSION_TIMEOUT=600

# ── Debug logging ──────────────────────────────────────────────────────────────
DBG_LOG="/tmp/wlanbasic_debug.log"
[ "$(busybox wc -c < "$DBG_LOG" 2>/dev/null || echo 0)" -lt 40000 ] 2>/dev/null || { busybox tail -c 10000 "$DBG_LOG" > "$DBG_LOG.$$" && busybox mv "$DBG_LOG.$$" "$DBG_LOG"; } 2>/dev/null      # it is in RAM
dbg() {
    printf '[%s] wlanbasic.cgi: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" \
        >> "$DBG_LOG" 2>/dev/null
    type log_to >/dev/null 2>&1 && log_to wifi debug "$*"
    return 0
}

# ── Auth ──────────────────────────────────────────────────────────────────────
BROWSER_SESSION=$(echo "$HTTP_COOKIE" \
    | busybox sed -n 's/.*session=\([^;]*\).*/\1/p' \
    | busybox tr -d '\r\n')
# Sanitize: session IDs are sha256 hex. Strip anything else to block
# path traversal (e.g. Cookie: session=../../config/foo) into rm/mv/cat.
BROWSER_SESSION=$(printf '%s' "$BROWSER_SESSION" | busybox tr -cd 'a-fA-F0-9')
SESSION_FILE="/tmp/sessions/$BROWSER_SESSION"
GATE_CGI=wlanbasic; [ -f "$SESSION_FILE" ] || [ ! -f /lmepisowifi/www2/sh/user_gate.sh ] || . /lmepisowifi/www2/sh/user_gate.sh      # the regular user: only what user_perms.txt allows

if [ -z "$BROWSER_SESSION" ] || [ ! -f "$SESSION_FILE" ]; then
    printf "Status: 302 Found\r\n"
    printf "Location: /login.html\r\n\r\n"
    exit 0
fi

LAST=$(cat "$SESSION_FILE" 2>/dev/null | busybox tr -d '\r\n')
NOW=$(date +%s)
# empty: another request is writing the file right now
[ -z "$LAST" ] && LAST=$NOW
[ "${LAST:-0}" -lt 1000000000 ] 2>/dev/null && [ -f /lmepisowifi/www2/sh/session_clock.sh ] && . /lmepisowifi/www2/sh/session_clock.sh
if [ $((NOW - LAST)) -gt $SESSION_TIMEOUT ]; then
    rm -f "$SESSION_FILE"
    printf "Status: 302 Found\r\n"
    printf "Location: /login.html\r\n\r\n"
    exit 0
fi
# in one step (mv): "> file" empties it first, and a login check that read it at that moment ended the session
_STMP=$(mktemp /tmp/sessions/.tmp.XXXXXX) && echo "$NOW" > "$_STMP" && busybox mv "$_STMP" "$SESSION_FILE"
[ -f /lmepisowifi/www2/sh/syslog.sh ] && . /lmepisowifi/www2/sh/syslog.sh && log_request

REVERT_TIMEOUT=90

# ── Band-specific key setup ───────────────────────────────────────────────────
band_keys() {
    case "$1" in
        5)
            TBL_PFX="WLAN_MBSSIB_TBL"
            CH_KEY="CHANNEL"
            CW_KEY="WLAN_CHANNELWIDTH"
            CB_KEY="WLAN_CONTROLBAND"
            COEX_KEY="WLAN_11NCOEXIST"
            AUTO_COEX=0     # 5 GHz: width 3 ("Auto") is stored exactly as before
            TP_KEY="WLAN_RFPOWER_SCALE"
            AC_KEY="AUTO_CHANNEL"
            WLAN_IF="wlan0"
            VXD_IF="wlan0-vxd"
            RV_PFX="/tmp/wbasic5"
            SEC_PFX="/tmp/wsec5"
            REPEATER_EN_KEY="REPEATER_ENABLED1"
            REPEATER_SSID_KEY="REPEATER_SSID1"
            ;;
        *)
            TBL_PFX="WLAN1_MBSSIB_TBL"
            CH_KEY="WLAN1_CHANNEL"
            CW_KEY="WLAN1_CHANNELWIDTH"
            CB_KEY="WLAN1_CONTROLBAND"
            COEX_KEY="WLAN1_11NCOEXIST"
            AUTO_COEX=1     # 2.4 GHz: "Auto" = 40 MHz + 20/40 coexistence
            TP_KEY="WLAN1_RFPOWER_SCALE"
            AC_KEY="WLAN1_AUTO_CHANNEL"
            WLAN_IF="wlan1"
            VXD_IF="wlan1-vxd"
            RV_PFX="/tmp/wbasic24"
            SEC_PFX="/tmp/wsec24"
            REPEATER_EN_KEY="REPEATER_ENABLED2"
            REPEATER_SSID_KEY="REPEATER_SSID2"
            ;;
    esac
}

# ── Helpers ───────────────────────────────────────────────────────────────────
mib_field() {
    mib get "$1" 2>/dev/null \
        | busybox grep "=" \
        | busybox cut -d'=' -f2- \
        | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

# set_pmf PREFIX.IDX ENCRYPT - store the protected-management-frames values the
# way the vendor's own WiFi form code does (fmwlan.c): WPA3-only (16) PMF 2
# and SHA256 1, WPA2/WPA3 (20) 1 and 1, anything else 0 and 0. sha256 sits in
# the same WLAN_11W block of the vendor struct as dotIEEE80211W, but it is
# only written where this firmware answers for the key (same test as
# cw_coex_ok uses for 11NCOEXIST). The vendor driver setup applies fixed
# values for the two WPA3 modes whatever is stored; this keeps the stored
# values the same as the vendor pages, wlanadvanced.cgi and Quick Setup show.
set_pmf() {
    case "$2" in
        16) _pmf=2; _sha=1 ;;
        20) _pmf=1; _sha=1 ;;
        *)  _pmf=0; _sha=0 ;;
    esac
    mib set "$1.dotIEEE80211W" "$_pmf"
    [ -n "$(mib_field "$1.sha256")" ] && mib set "$1.sha256" "$_sha"
    return 0
}

# ── RADIUS sign-in (WPA/WPA2-Enterprise) ─────────────────────────────────────
# The vendor's firmware does the work: with wpaAuth=1 on a WPA or WPA2 network, its WiFi start-up code writes
# /var/config/<interface>.conf from the fields below and starts /bin/auth, the program that talks to the RADIUS server
# (also after a reboot). wpaAuth=2 is the ordinary password. enable1X is for 802.1X without WPA and stays 0.
RS_FIELDS="wpaAuth enable1X rsIpAddr rsPort rsPassword rs2IpAddr rs2Port rs2Password"

# rs_get PFX.IDX → "field=value" for each of RS_FIELDS that this firmware has, one `mib` for all of them
rs_get() {
    _rg=""; for _rf in $RS_FIELDS; do _rg="$_rg $1.$_rf"; done
    mib get $_rg 2>/dev/null | busybox tr -d '\r' \
        | busybox sed -n 's/^\([A-Za-z0-9_]*\)[[:space:]]*=[[:space:]]*\(.*\)$/\1=\2/p' | busybox sed 's/[[:space:]]*$//'
}

# rs_put PFX.IDX  < "field=value" lines, as rs_get prints them
rs_put() {
    while IFS= read -r _rl; do
        case "$_rl" in [a-z]*=*) mib set "$1.${_rl%%=*}" "${_rl#*=}" </dev/null >/dev/null ;; esac
    done
}

# rs_on PFX.IDX  → 0 if this network signs in against a RADIUS server
rs_on() {
    case "$(mib_field "$1.encrypt")" in 2|4|6) [ "$(mib_field "$1.wpaAuth")" = "1" ] ;; *) return 1 ;; esac
}

# rs_band_on PFX  → 0 if one of the band's networks that are on does so
rs_band_on() {
    for _ri in 0 1 2 3 4; do
        rs_on "$1.$_ri" && [ "$(mib_field "$1.$_ri.wlanDisabled")" = "0" ] && return 0
    done
    return 1
}

# rs_ip_ok TEXT  → 0 for the address of one host
rs_ip_ok() {
    printf '%s' "$1" | busybox awk -F. '{ if (NF != 4) exit 1
        for (i = 1; i <= 4; i++) if ($i !~ /^[0-9]+$/ || length($i) > 3 || $i > 255) exit 1
        if ($1 == 0 || $1 == 127 || $1 > 223) exit 1; ok = 1 } END { exit !ok }'
}

# rs_key_ok TEXT  → 0 for 1 to 63 printable characters. " would end the value in the file that /bin/auth reads.
rs_key_ok() {
    [ -n "$1" ] && [ "${#1}" -le 63 ] || return 1
    case "$1" in *[!\ -~]*|*\"*|*\\*|" "*|*" ") return 1 ;; esac
    return 0
}

# rs_json PFX.IDX INTERFACE ENCRYPT DISABLED  → the fields of action=status for one network, with a comma in front.
# rsRun: does the vendor's program run for it (1/0; -1 where it does not apply)
rs_json() {
    _rr=-1
    if [ "$4" = "0" ]; then
        _rr=0; _rp=$(busybox tr -cd '0-9' < "/var/run/auth-$2.pid" 2>/dev/null)
        [ -n "$_rp" ] && busybox grep -q auth "/proc/$_rp/cmdline" 2>/dev/null && _rr=1
    fi
    rs_get "$1" | busybox awk -v enc="$3" -v run="$_rr" -v hide="${RS_HIDE:-0}" '
        function esc(s,   i, c, o) { for (i = 1; i <= length(s); i++) { c = substr(s, i, 1); o = o (c == "\\" || c == "\"" ? "\\" c : c < " " ? " " : c) } return o }
        function port(v) { return v ~ /^[0-9]+$/ && v > 0 && v < 65536 ? v + 0 : 1812 }
        function ip(v) { return v ~ /^[0-9.]+$/ && v != "0.0.0.0" ? v : "" }
        { p = index($0, "="); v[substr($0, 1, p - 1)] = substr($0, p + 1) }
        END {
            on = v["wpaAuth"] == 1 && (enc == 2 || enc == 4 || enc == 6)
            if (hide == 1) v["rsPassword"] = v["rs2Password"] = ""
            printf ",\"radius\":%d,\"rsRun\":%d,\"rsOk\":%d,\"rs2Ok\":%d", on, (on ? run : -1), ("rsIpAddr" in v), ("rs2IpAddr" in v)
            printf ",\"rsIp\":\"%s\",\"rsPort\":%d,\"rsKey\":\"%s\"", ip(v["rsIpAddr"]), port(v["rsPort"]), esc(v["rsPassword"])
            printf ",\"rs2Ip\":\"%s\",\"rs2Port\":%d,\"rs2Key\":\"%s\"", ip(v["rs2IpAddr"]), port(v["rs2Port"]), esc(v["rs2Password"])
        }'
}

# rs_refuse STATUS TEXT  → plain answer, ends the request
rs_refuse() { printf "Status: %s\r\nContent-Type: text/plain\r\n\r\n%s" "$1" "$2"; exit 0; }

# ── Channel width: page/API value <-> MIB ─────────────────────────────────────
# The page and the API use 0=20 MHz, 1=40 MHz, 2=80 MHz, 3=Auto. The vendor
# stack has no width 3: its own form handler (fmwlan.c) stores the 2.4 GHz
# "20/40MHz" choice as CHANNELWIDTH=1 plus 11NCOEXIST=1, and setupWLan() hands
# any width other than 0/1 to the driver as use40M=2 (80 MHz), which the
# 2.4 GHz rtl8192cd then drops back to 40 MHz WITHOUT ever enabling
# coexistence - i.e. a raw 3 was just a fixed 40 MHz. So on 2.4 GHz Auto is
# stored the vendor way (1 + coexist 1) and every other width clears coexist.
# 5 GHz is untouched. If this firmware has no 11NCOEXIST key at all, 2.4 GHz
# falls back to storing the raw value, as before.

# cw_coex_ok -> 0 when this band maps Auto onto width 1 + 11NCOEXIST
cw_coex_ok() {
    [ "$AUTO_COEX" = "1" ] && [ -n "$(mib_field "$COEX_KEY")" ]
}

# cw_ui_from_mib MIB_WIDTH MIB_COEXIST -> page width (3 = 2.4 GHz Auto)
cw_ui_from_mib() {
    if [ "$AUTO_COEX" = "1" ] && [ -n "$2" ]; then
        # raw 3 = what older builds of this page stored for Auto
        if [ "$1" = "3" ] || { [ "$1" = "1" ] && [ "$2" = "1" ]; }; then
            printf '3'
            return 0
        fi
    fi
    printf '%s' "$1"
}

# cw_mib_set PAGE_WIDTH -> mib set width (+ coexist); the caller commits
cw_mib_set() {
    [ -n "$1" ] || return 0
    if cw_coex_ok; then
        if [ "$1" = "3" ]; then
            mib set "$CW_KEY" 1
            mib set "$COEX_KEY" 1
        else
            mib set "$CW_KEY" "$1"
            mib set "$COEX_KEY" 0
        fi
    else
        mib set "$CW_KEY" "$1"
    fi
}

json_esc() {
    case "$1" in *[[:cntrl:]]*) set -- "$(printf '%s' "$1" | busybox tr -d '\001-\037\177')" ;; esac      # JSON.parse stops at them
    printf '%s' "$1" \
        | busybox sed 's/\\/\\\\/g; s/"/\\"/g'
}

# ── LME BSSID locking (custom MIB key) ───────────────────────────────────────
# The SDK patch lme-bssid-locking.patch appends a LME_BSSID_LOCKING member
# (BYTE6_T: 12 hex chars, all-zero = not locked) to every MBSSIB record and
# makes setupWLan() + the driver honour it for the client-mode root (idx 0)
# and the repeater/vxd (idx 5). Firmware built without that patch has no such
# key, so the feature is detected by reading the key back: only a clean
# 12-hex-digit value counts as "available". Every code path below (status
# JSON, save_bssid_lock, sta_connect) goes through lme_lock_supported, so on
# stock firmware the lock is hidden in the UI *and* inert in the backend.
LME_BSSID_KEY="LME_BSSID_LOCKING"
LME_LOCK_SUPPORTED=""          # "" = not probed yet, 1 = available, 0 = missing

# lme_lock_get TBL_PFX IDX  → the stored lock as 12 lowercase hex chars, or
# nothing at all when the key can't be read (missing / unparseable)
lme_lock_get() {
    _lv=$(mib_field "${1}.${2}.${LME_BSSID_KEY}" | busybox tr 'A-F' 'a-f')
    case "$_lv" in
        ""|*[!0-9a-f]*) return 0 ;;
    esac
    [ ${#_lv} -eq 12 ] && printf '%s' "$_lv"
    return 0
}

# lme_lock_supported  → true when this firmware has LME_BSSID_LOCKING.
# Probes once per request (idx 5 always exists: the table has 6 records).
lme_lock_supported() {
    if [ -z "$LME_LOCK_SUPPORTED" ]; then
        if [ -n "$(lme_lock_get "$TBL_PFX" 5)" ]; then
            LME_LOCK_SUPPORTED=1
        else
            LME_LOCK_SUPPORTED=0
        fi
        dbg "lme_lock_supported: ${TBL_PFX}.5.${LME_BSSID_KEY} -> $LME_LOCK_SUPPORTED"
    fi
    [ "$LME_LOCK_SUPPORTED" = "1" ]
}

get_ch_list() {
    AVAIL=$(busybox grep 'AVAIL_CH' /proc/${1}/mib_dfs 2>/dev/null \
        | busybox sed 's/.*AVAIL_CH:[[:space:]]*//' \
        | busybox tr '\n' ' ' | busybox tr -s ' ' \
        | busybox sed 's/^ *//;s/ *$//' \
        | busybox sed 's/ /,/g')
    if [ -z "$AVAIL" ]; then
        case "$1" in
            wlan0) printf '36,40,44,48,52,56,60,64,100,104,108,112,116,120,124,128,132,136,140,144,149,153,157,161,165' ;;
            *)     printf '1,2,3,4,5,6,7,8,9,10,11' ;;
        esac
    else
        printf '%s' "$AVAIL"
    fi
}

# ── VXD (idx 5) live connection + auth status ────────────────────────────────
# proc_field FILE LABEL  → value after "LABEL:" on the matching line, trimmed
proc_field() {
    [ -f "$1" ] || return
    busybox grep -m1 "^[[:space:]]*$2:" "$1" 2>/dev/null \
        | busybox sed "s/^[[:space:]]*$2:[[:space:]]*//" \
        | busybox tr -d '\r\n'
}

# auth_text CODE  → human-readable 4-way handshake status
auth_text() {
    case "$1" in
        0)  printf 'OK' ;;
        14) printf 'Wrong password (MIC failure)' ;;
        15) printf 'Handshake timeout (no reply from AP)' ;;
        '') printf 'Unknown' ;;
        *)  printf 'Failed (reason %s)' "$1" ;;
    esac
}

# emit_vxd_status_json VXD_IF TBL_PFX  → JSON connection/auth snapshot
emit_vxd_status_json() {
    _vif="$1"; _pfx="$2"
    _bssdesc="/proc/${_vif}/mib_bssdesc"
    _authf="/proc/${_vif}/mib_auth"

    # Lock comes from the custom LME_BSSID_LOCKING key; no readable key means
    # the firmware lacks the feature, which the UI uses to hide the lock field.
    _lock=$(lme_lock_get "$_pfx" 5)
    if [ -n "$_lock" ]; then
        _lsup=true
    else
        _lsup=false
        _lock="000000000000"
    fi

    _bssid=$(proc_field "$_bssdesc" "bssid")
    [ -z "$_bssid" ] && _bssid="000000000000"
    if [ "$_bssid" = "000000000000" ]; then
        _connected=false
    else
        _connected=true
    fi

    _ssid=$(proc_field "$_bssdesc" "ssid")
    _chan=$(proc_field "$_bssdesc" "channel");  [ -z "$_chan" ] && _chan=0
    _rssi=$(proc_field "$_bssdesc" "rssi");     [ -z "$_rssi" ] && _rssi=0
    _sq=$(proc_field   "$_bssdesc" "sq");       [ -z "$_sq"   ] && _sq=0

    _authst=$(proc_field "$_authf" "4-way status")
    _authfin=$(proc_field "$_authf" "4-way finished"); [ -z "$_authfin" ] && _authfin=0
    _authtxt=$(auth_text "$_authst")
    [ -z "$_authst" ] && _authst=-1

    printf '{"vxdIf":"%s","lockSupported":%s,"lockedBssid":"%s","connected":%s,"bssid":"%s","ssid":"%s","channel":%s,"rssi":%s,"sq":%s,"authStatus":%s,"authFinished":%s,"authText":"%s"}' \
        "$(json_esc "$_vif")" "$_lsup" "$_lock" "$_connected" "$_bssid" "$(json_esc "$_ssid")" \
        "$_chan" "$_rssi" "$_sq" "$_authst" "$_authfin" "$(json_esc "$_authtxt")"
}

# ── Live radio state (what the driver is running RIGHT NOW) ─────────────────
# The MIB channel is 0 in auto-channel mode, so the real operating channel has
# to come from the driver: /proc/<if>/mib_rf "dot11channel" (ACS writes the
# chosen channel back into it) and /proc/<if>/mib_11n "currBW(op)" (the
# operating bandwidth: 20M / 40M / 80M / 160M / 80+80M).
# live_radio_json WLAN_IF  → fragment: "curChannel":N,"curBw":N
live_radio_json() {
    _lr_if="$1"
    _lr_ch=$(proc_field "/proc/${_lr_if}/mib_rf" "dot11channel")
    case "$_lr_ch" in ''|*[!0-9]*) _lr_ch=0 ;; esac
    _lr_bw=$(proc_field "/proc/${_lr_if}/mib_11n" "currBW(op)")
    _lr_bw=${_lr_bw%%[!0-9]*}          # "40M" -> 40, "80+80M" -> 80
    case "$_lr_bw" in ''|*[!0-9]*) _lr_bw=0 ;; esac
    printf '"curChannel":%s,"curBw":%s' "$_lr_ch" "$_lr_bw"
}

# ── Connected stations per interface ────────────────────────────────────────
# Each netdev has its own /proc/<if>/sta_info (the same file the Active Clients
# page and the MAC-filter kick read); every associated station is one block with
# a "hwaddr:" line. Counted the way acl_kick_band counts them: a hwaddr line
# that holds 12 hex digits.
# sta_count NETDEV → the number of stations, or -1 when its sta_info is missing
# (the interface does not exist or the driver is not loaded).
sta_count() {
    _sc_f="/proc/$1/sta_info"
    if [ ! -r "$_sc_f" ]; then printf '%s' "-1"; return; fi
    _sc_n=$(busybox awk '/^[ \t]*hwaddr:/ {
        v = $0; sub(/^[^:]*:[ \t]*/, "", v); gsub(/[^0-9a-fA-F]/, "", v)
        if (length(v) == 12) n++
    } END { print n + 0 }' "$_sc_f" 2>/dev/null)
    case "$_sc_n" in ''|*[!0-9]*) _sc_n=-1 ;; esac    # awk failed: unknown, never an empty JSON element
    printf '%s' "$_sc_n"
}

# live_stas_json WLAN_IF → fragment: "stas":[AP,VAP1,VAP2,VAP3,VAP4]
# The list is in the order of the ifaces list (idx 0-4); the repeater (idx 5) is
# the router's own client link, so it has no stations of its own.
live_stas_json() {
    _ls_if="$1"
    _ls_out="$(sta_count "$_ls_if")"
    for _ls_v in 0 1 2 3; do
        _ls_out="${_ls_out},$(sta_count "${_ls_if}-vap${_ls_v}")"
    done
    printf '"stas":[%s]' "$_ls_out"
}

# POST field helpers ─────────────────────────────────────────────────────────
# Both helpers anchor on "&name=" (with a synthetic leading "&" prepended so
# the very first field matches too) rather than a bare "name=" substring
# search. Without that anchor, a field whose name is a substring of another
# field's name later in the same body — e.g. "ssid" inside "bssid" — makes
# the greedy sed pattern latch onto the LAST "ssid=" it finds, which is the
# one buried inside "bssid=", silently returning the bssid value (or empty)
# instead of the real ssid. This bit action=sta_connect for real: "Connect
# Manually" posts both ssid and bssid in the same body, so pd_str ssid was
# reading bssid's value the whole time — reported as SSID being rejected as
# empty even when typed in, and would have silently mis-set the SSID to the
# BSSID's hex string on any request where a BSSID pin was also filled in.
pd_str() {
    # URL-decode a string field from POST_DATA; $1 = field name
    RAW=$(echo "&$POST_DATA" \
        | busybox sed -n "s/.*&${1}=\\([^&]*\\).*/\\1/p" \
        | busybox tr -d '\r\n')
    busybox httpd -d "$RAW" 2>/dev/null \
        | busybox tr -d '\r\n'
}

pd_int() {
    # Extract an integer field; $1 = field name, $2 = default value
    V=$(echo "&$POST_DATA" \
        | busybox sed -n "s/.*&${1}=\\([^&]*\\).*/\\1/p" \
        | busybox tr -d '\r\n')
    case "$V" in ''|*[!0-9]*) V="${2:-0}" ;; esac
    printf '%s' "$V"
}

# ── Live apply: iwpriv first, then a single-radio / single-SSID restart ──────
# `mib set` + `mib commit` only persist a change. To make it take effect without
# `wlan_apply restart` (which stops and starts BOTH radios and every SSID):
#   1. iwpriv <if> set_mib key=value on the running driver - no restart at all.
#      set_mib is a raw write into the driver's per-interface mib struct, so it
#      is only used for what the driver re-reads at runtime (SSID, beamforming,
#      mc2u, short GI) or when the interface is re-opened (channel, width,
#      sideband - see wl_bounce).
#   2. wlanapply (src/wlanapply) - the vendor config_WLAN(ACT_RESTART_xG, idx):
#      restarts ONE radio, or ONE SSID, for everything iwpriv can't take
#      (radio on/off, AP/client mode, TX power, Auto width, security, PMF ...).
#   3. the stock `wlan_apply restart`, only if that helper is missing or fails.
WLANAPPLY=/lmepisowifi/www2/tool/wlanapply
WL_HELPER_OK=""

# wl_set IF KEY VALUE -> iwpriv IF set_mib KEY=VALUE (skipped if IF is absent)
wl_set() {
    if [ ! -d "${WL_NETSYS:-/sys/class/net}/$1" ]; then
        dbg "wl_set: $1 not present, skipped $2=$3"
        return 1
    fi
    iwpriv "$1" set_mib "$2=$3" >/dev/null 2>&1
    _wl_rc=$?
    dbg "wl_set: iwpriv $1 set_mib $2=$3 -> rc=$_wl_rc"
    return $_wl_rc
}

# wl_helper_ok -> 0 when wlanapply is usable (same preflight as wan-profile.cgi)
wl_helper_ok() {
    if [ -z "$WL_HELPER_OK" ]; then
        WL_HELPER_OK=1
        if [ -f "$WLANAPPLY" ]; then
            [ -x "$WLANAPPLY" ] || chmod +x "$WLANAPPLY" 2>/dev/null
            if [ -x "$WLANAPPLY" ] && "$WLANAPPLY" check >/dev/null 2>&1; then
                WL_HELPER_OK=0
            fi
        fi
    fi
    return "$WL_HELPER_OK"
}

# wl_restart_scoped BAND IDX -> restart one radio (IDX 0 = whole band: the VAPs
# hang off the root, so a root/radio change restarts that band's SSIDs, as the
# vendor does) or a single SSID (IDX 1-4 = vap0-3, 5 = vxd). BAND: 5 | 24.
wl_restart_scoped() {
    if [ "$1" = "5" ]; then _wl_bn=5g; else _wl_bn=2g; fi
    _wl_ix="$2"; [ "$_wl_ix" = "0" ] && _wl_ix=all
    if wl_helper_ok; then
        "$WLANAPPLY" restart "$_wl_bn" "$_wl_ix" >> "$DBG_LOG" 2>&1
        _wl_rc=$?
        if [ "$_wl_rc" = "0" ]; then
            dbg "wl_restart_scoped: wlanapply restart $_wl_bn $_wl_ix ok"
            return 0
        fi
        dbg "wl_restart_scoped: wlanapply restart $_wl_bn $_wl_ix failed (rc=$_wl_rc), falling back to wlan_apply restart"
    else
        dbg "wl_restart_scoped: wlanapply unavailable, falling back to wlan_apply restart"
    fi
    wlan_apply restart
}

# wl_ssid_if BAND IDX -> netdev name (BAND 5 = wlan0, otherwise wlan1)
wl_ssid_if() {
    case "$1" in 5) _wl_b="wlan0" ;; *) _wl_b="wlan1" ;; esac
    case "$2" in
        0) printf '%s' "$_wl_b" ;;
        5) printf '%s-vxd' "$_wl_b" ;;
        *) printf '%s-vap%s' "$_wl_b" "$(($2 - 1))" ;;
    esac
}

# wl_2ndch WIDTH CTRLBAND CHANNEL -> driver 2ndchoffset, derived exactly as the
# vendor does (subr_wlan.c): 20 MHz -> 0; otherwise upper = 1 / lower = 2, except
# on a fixed 5 GHz channel where 36/44/52/60 always take 2 and the rest take 1.
wl_2ndch() {
    if [ "$1" = "0" ]; then printf '0'; return; fi
    if [ "$3" -gt 14 ] 2>/dev/null; then
        case "$3" in 36|44|52|60) printf '2' ;; *) printf '1' ;; esac
        return
    fi
    if [ "$2" = "0" ]; then printf '1'; else printf '2'; fi
}

# wl_mode_set IF WBD -> push an 802.11 mode into the driver exactly as the
# vendor's setupWLan() does (subr_wlan.c): the MIB wlanBand code is NOT what the
# driver gets.  The driver's `band` (net_work_type) keeps the legacy bits and
# `deny_legacy` (legacySTADeny) is what turns them off for the "pure" modes:
#   n only      5G: band 12 deny 4      2.4G: band 11 deny 3
#   g only      band 3  deny 1
#   g/n         band 11 deny 1
#   ac only     band 76 deny 12
#   n/ac        band 76 deny 4
#   anything else (b, b/g, b/g/n, a, a/n, a/ac, a/n/ac): band = code, deny 0
# wlan0 is the 5 GHz radio, wlan1 the 2.4 GHz one.
wl_mode_set() {
    case "$2" in
        8)  if [ "$1" = "wlan0" ]; then _wm_b=12; _wm_d=4; else _wm_b=11; _wm_d=3; fi ;;
        2)  _wm_b=3;  _wm_d=1  ;;
        10) _wm_b=11; _wm_d=1  ;;
        64) _wm_b=76; _wm_d=12 ;;
        72) _wm_b=76; _wm_d=4  ;;
        *)  _wm_b="$2"; _wm_d=0 ;;
    esac
    wl_set "$1" band "$_wm_b"
    wl_set "$1" deny_legacy "$_wm_d"
}

# wl_bounce IF -> re-open a root interface so the driver re-reads its mib
# (channel / width / sideband). VAP/VXD netdevs that were up are re-upped.
wl_bounce() {
    _wl_ups=""
    for _wl_n in "$1-vap0" "$1-vap1" "$1-vap2" "$1-vap3" "$1-vxd"; do
        [ -d "${WL_NETSYS:-/sys/class/net}/$_wl_n" ] || continue
        ifconfig "$_wl_n" 2>/dev/null | busybox grep -q "UP " && _wl_ups="$_wl_ups $_wl_n"
    done
    ifconfig "$1" down
    ifconfig "$1" up
    for _wl_n in $_wl_ups; do ifconfig "$_wl_n" up; done
    dbg "wl_bounce: $1 re-opened (re-upped:${_wl_ups:- none})"
}

# live_apply_ap SSID AUTO CHANNEL WIDTH CTRLBAND WBD PARTNER_SSID
# iwpriv-only apply of the fields the caller flagged (LV_SSID / LV_CH / LV_CW /
# LV_WBD = 1; LV_OWN = 0 when this radio is off; LV_PART_IF = merged partner's
# netdev, or empty). Also used to roll a live change back (old values, same
# flags). Order: mode and radio values first, ONE re-open if channel/width
# changed, SSID last (after the re-open) - the order the old single-field fast
# paths already used.
live_apply_ap() {
    _la_s="$1"; _la_a="$2"; _la_c="$3"; _la_w="$4"; _la_b="$5"; _la_m="$6"; _la_ps="$7"
    if [ "$LV_OWN" = "1" ]; then
        if [ "$LV_WBD" = "1" ] && [ -n "$_la_m" ]; then
            wl_mode_set "$WLAN_IF" "$_la_m"
        fi
        if [ "$LV_CW" = "1" ] || { [ "$LV_CH" = "1" ] && [ "$_la_a" != "1" ]; }; then
            # width/sideband change or a manual channel move: write, re-open once
            if [ "$_la_a" = "1" ]; then _la_ch=0; else _la_ch="$_la_c"; fi
            [ -n "$_la_ch" ] && wl_set "$WLAN_IF" channel "$_la_ch"
            if [ -n "$_la_w" ] && [ -n "$_la_ch" ]; then
                # The page's width 3 ("Auto") is not a driver value (use40M 3
                # is 160 MHz). Mirror what setupWLan() does for the stored form:
                # 2.4 GHz Auto = use40M 1 + coexist 1, any other 2.4 GHz width
                # = coexist 0, 5 GHz Auto = use40M 2 (80 MHz, the vendor's
                # "anything else" case).
                _la_u40="$_la_w"; _la_coex=""
                if [ "$_la_w" = "3" ]; then
                    if cw_coex_ok; then _la_u40=1; _la_coex=1; else _la_u40=2; fi
                elif cw_coex_ok; then
                    _la_coex=0
                fi
                wl_set "$WLAN_IF" use40M "$_la_u40"
                [ -n "$_la_coex" ] && wl_set "$WLAN_IF" coexist "$_la_coex"
                wl_set "$WLAN_IF" 2ndchoffset "$(wl_2ndch "$_la_u40" "$_la_b" "$_la_ch")"
            fi
            wl_bounce "$WLAN_IF"
        elif [ "$LV_CH" = "1" ]; then
            # switching to auto channel: the proven no-re-open path
            wl_set "$WLAN_IF" channel 0
            iwpriv "$WLAN_IF" autoch >/dev/null 2>&1
        fi
        [ "$LV_SSID" = "1" ] && wl_set "$WLAN_IF" ssid "$_la_s"
    fi
    [ -n "$LV_PART_IF" ] && wl_set "$LV_PART_IF" ssid "$_la_ps"
    return 0
}

# ── Merged SSID (band-steering) helpers ──────────────────────────────
# Config persisted as flat-integer JSON: {"enabled":0,"iface24":0,"iface5":0}
MERGE_FILE="/lmepisowifi/www2/data/merged_ssid.json"

# ── The 2.4 GHz repeater as the backup of the 5 GHz one (sh/repeater_backup.sh) ──
RB_CONF=/lmepisowifi/repeater_backup.env
RB_SH=/lmepisowifi/www2/sh/repeater_backup.sh
rb_on() { busybox grep -q '^RB_ON=1' "$RB_CONF" 2>/dev/null; }
rb_val() { busybox grep -q "^$1=1" "$RB_CONF" 2>/dev/null && printf 1 || printf 0; }
rep_is_wan() { busybox grep -qx "$1" /tmp/repurpose_active 2>/dev/null; }
http_err() { printf 'Status: %s\r\nContent-Type: text/plain\r\n\r\n%s' "$1" "$2"; exit 0; }

# tbl_pfx_for BAND  → prints the MBSSIB table prefix for that band
tbl_pfx_for() {
    case "$1" in 5) printf 'WLAN_MBSSIB_TBL' ;; *) printf 'WLAN1_MBSSIB_TBL' ;; esac
}

# merge_get KEY DEFAULT  → read an integer value from MERGE_FILE
merge_get() {
    if [ ! -f "$MERGE_FILE" ]; then printf '%s' "$2"; return; fi
    _mv=$(busybox sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\\(-\\{0,1\\}[0-9]\\{1,\\}\\).*/\\1/p" \
            "$MERGE_FILE" 2>/dev/null | busybox head -n1 | busybox tr -d '\r\n')
    [ -z "$_mv" ] && _mv="$2"
    printf '%s' "$_mv"
}

# resolve_partner BAND IDX
# If merge is enabled and (BAND,IDX) is one of the paired interfaces, sets:
#   PART_BAND PART_IDX PART_PFX PART_DIS   (otherwise all left empty)
resolve_partner() {
    PART_BAND=""; PART_IDX=""; PART_PFX=""; PART_DIS=""
    [ "$(merge_get enabled 0)" = "1" ] || return 0
    _i24=$(merge_get iface24 -1)
    _i5=$(merge_get iface5 -1)
    if [ "$1" = "24" ] && [ "$2" = "$_i24" ]; then
        PART_BAND=5;  PART_IDX="$_i5"
    elif [ "$1" = "5" ] && [ "$2" = "$_i5" ]; then
        PART_BAND=24; PART_IDX="$_i24"
    else
        return 0
    fi
    PART_PFX=$(tbl_pfx_for "$PART_BAND")
    PART_DIS=$(mib_field "${PART_PFX}.${PART_IDX}.wlanDisabled"); [ -z "$PART_DIS" ] && PART_DIS=1
}

# emit_ifaces_json TBL_PFX  → JSON array of {idx,type,ssid,disabled} for idx 0-5
emit_ifaces_json() {
    _pfx="$1"; _out="["; _sep=""; _j=0
    while [ "$_j" -le 5 ]; do
        _ss=$(mib_field "${_pfx}.${_j}.ssid")
        _di=$(mib_field "${_pfx}.${_j}.wlanDisabled"); [ -z "$_di" ] && _di=1
        if   [ "$_j" = "0" ]; then _ty="ap"
        elif [ "$_j" = "5" ]; then _ty="vxd"
        else                        _ty="vap"
        fi
        _se=$(json_esc "$_ss")
        _out="${_out}${_sep}{\"idx\":${_j},\"type\":\"${_ty}\",\"ssid\":\"${_se}\",\"disabled\":${_di}}"
        _sep=","
        _j=$((_j + 1))
    done
    printf '%s]' "$_out"
}

# ── Coin-slot NodeMCU Wi-Fi sync (multi-unit) ────────────────────────
# Every ESP8266 coin controller rides on one of our WLAN SSIDs as a station.
# If we rename/re-key that SSID without warning it, it is stranded offline.
# So before retuning an interface we hand every NodeMCU bound to it the new
# credentials over the still-live old link and wait for each one's ACK (see
# /setwifi in the firmware). Multiple units can share one interface (e.g.
# unit 1 and unit 2 both on wlan1) or ride different ones (e.g. unit 1 on
# wlan1, unit 2 on wlan1-vap0) — each unit's binding is its own row here.
#
# Registry: unit #1's connection details (IP/MAC/PORT/PSK/title/enabled)
# live in /tmp/coin_config.env, written by lmehspt.sh. Units #2+ live in
# NODEMCU_EXTRA_FILE (ID|TITLE|IP|MAC|PORT|PSK|ENABLED), maintained by
# hotspot.cgi's nodemcu_add/edit/del — read directly here, same as coin.sh
# does, so there's nothing that can go stale.
#
# Per-unit interface binding (which band+iface *this* unit rides, and
# whether sync is turned on for it) is separate from the registry above and
# lives in NODEMCU_IFACES_FILE, one row per unit: ID|ENABLED|BAND|IFACE.
# A unit with no row here just has sync off (default) for it.
NODEMCU_IFACES_FILE="/lmepisowifi/www2/data/nodemcu_ifaces.txt"
# Pre-multi-unit format (single implicit "unit #1" binding). Read once below
# to migrate an already-configured box's binding forward; never written to
# again after that.
NODEMCU_BIND_FILE_LEGACY="/lmepisowifi/www2/data/nodemcu_iface.json"
[ -f /tmp/coin_config.env ] && . /tmp/coin_config.env 2>/dev/null
NODEMCU_EXTRA_FILE="${NODEMCU_EXTRA_FILE:-/lmepisowifi/hotspot_data/nodemcus_extra.txt}"

# nm_migrate_legacy_bind  → one-time upgrade of the old single-NodeMCU
# binding into unit #1's row in NODEMCU_IFACES_FILE, so a box that already
# picked an interface via the old "Coin Slot (NodeMCU)" card keeps that
# setting. No-op once NODEMCU_IFACES_FILE exists (never re-migrates).
#
# REPAIR CASE: ota.sh's PRESERVE list didn't cover nodemcu_iface.json until
# the fix that added this comment, so every box that already made the
# single-switch -> multi-unit jump had it wiped by that OTA's wholesale www2
# swap before this function ever got to read it -- migration silently no-op'd
# and unit #1 came up with sync OFF regardless of what the admin had it set
# to. That on/off bit is gone for good (no on-box copy of it survived the
# swap), so it can't be recovered -- it can only be repaired. Per explicit
# instruction, every already-affected box is assumed to have had it ON, so
# if a NodeMCU is clearly configured (NODEMCU_IP set) but neither file
# exists, seed unit #1 as enabled=1 instead of leaving it unmigrated forever.
# NOTE: this can't distinguish that box from a brand-new multi-unit-only
# install that registered a NodeMCU but never touched the sync toggle -- such
# a box would also get defaulted to ON here. Not a concern for an existing
# fleet that's already past that point; worth revisiting before any public
# release where fresh installs are the common case.
nm_migrate_legacy_bind() {
    [ -f "$NODEMCU_IFACES_FILE" ] && return
    if [ -f "$NODEMCU_BIND_FILE_LEGACY" ]; then
        _le=$(busybox sed -n 's/.*"enabled"[[:space:]]*:[[:space:]]*\(-\{0,1\}[0-9]\{1,\}\).*/\1/p' \
                "$NODEMCU_BIND_FILE_LEGACY" 2>/dev/null | busybox head -n1)
        _lb=$(busybox sed -n 's/.*"band"[[:space:]]*:[[:space:]]*\(-\{0,1\}[0-9]\{1,\}\).*/\1/p' \
                "$NODEMCU_BIND_FILE_LEGACY" 2>/dev/null | busybox head -n1)
        _li=$(busybox sed -n 's/.*"iface"[[:space:]]*:[[:space:]]*\(-\{0,1\}[0-9]\{1,\}\).*/\1/p' \
                "$NODEMCU_BIND_FILE_LEGACY" 2>/dev/null | busybox head -n1)
        [ -z "$_le" ] && _le=0; [ -z "$_lb" ] && _lb=24; [ -z "$_li" ] && _li=0
        dbg "nm_migrate_legacy_bind: migrated legacy binding -> unit #1 enabled=$_le band=$_lb iface=$_li"
    elif [ -n "${NODEMCU_IP:-}" ]; then
        _le=1; _lb=24; _li=0
        dbg "nm_migrate_legacy_bind: legacy bind file already lost (pre-fix OTA) -- repairing unit #1 to enabled=$_le band=$_lb iface=$_li"
    else
        return
    fi
    mkdir -p /lmepisowifi/www2/data
    printf '1|%s|%s|%s\n' "$_le" "$_lb" "$_li" > "$NODEMCU_IFACES_FILE"
}
# It can switch on that the WiFi password goes to a coin slot: not because somebody who may not decide that looks at the page
[ "$LME_ROLE" = user ] && ! user_changes wlansecurity || nm_migrate_legacy_bind

# nm_unit_ids  → every configured NodeMCU unit id, space-separated: #1
# first (only if it has ever been set up), then every row in the extras file.
nm_unit_ids() {
    _uids=""
    [ -n "${NODEMCU_IP:-}" ] || [ -n "${NODEMCU_MAC:-}" ] && _uids="1"
    if [ -f "$NODEMCU_EXTRA_FILE" ]; then
        _uids="$_uids $(busybox awk -F'|' '$1 ~ /^[0-9]+$/ {printf "%s ", $1}' "$NODEMCU_EXTRA_FILE" 2>/dev/null)"
    fi
    printf '%s' "$_uids"
}

# nm_unit_conn ID  → sets NMC_IP/NMC_PORT/NMC_PSK/NMC_TITLE/NMC_REG_EN from
# the unit's registry entry (coin_config.env for #1, NODEMCU_EXTRA_FILE for
# #2+). NMC_REG_EN is the unit's own overall enabled state (separate from
# the sync-specific toggle in NODEMCU_IFACES_FILE).
nm_unit_conn() {
    if [ "$1" = "1" ]; then
        NMC_IP="${NODEMCU_IP:-}"; NMC_PORT="${NODEMCU_PORT:-8080}"; NMC_PSK="${COIN_PSK:-}"
        NMC_TITLE="${NODEMCU_1_TITLE:-Coin Slot}"; NMC_REG_EN="${NODEMCU_1_ENABLED:-1}"
        return
    fi
    NMC_IP=""; NMC_PORT="8080"; NMC_PSK=""; NMC_TITLE=""; NMC_REG_EN="0"
    [ -f "$NODEMCU_EXTRA_FILE" ] || return
    _row=$(busybox awk -F'|' -v id="$1" '$1==id{print;exit}' "$NODEMCU_EXTRA_FILE" 2>/dev/null)
    [ -z "$_row" ] && return
    NMC_TITLE=$(printf '%s' "$_row" | busybox awk -F'|' '{print $2}')
    NMC_IP=$(printf '%s' "$_row"    | busybox awk -F'|' '{print $3}')
    NMC_PORT=$(printf '%s' "$_row"  | busybox awk -F'|' '{print $5}')
    NMC_PSK=$(printf '%s' "$_row"   | busybox awk -F'|' '{print $6}')
    NMC_REG_EN=$(printf '%s' "$_row" | busybox awk -F'|' '{print $7}')
    [ -z "$NMC_PORT" ] && NMC_PORT=8080
    [ -z "$NMC_REG_EN" ] && NMC_REG_EN=1
}

# nm_unit_bind ID  → sets NMB_EN/NMB_BAND/NMB_IFACE, this unit's WiFi-sync
# interface binding. NMB_EN=0 (no row, or explicitly off) means "don't sync
# this unit on any interface".
nm_unit_bind() {
    NMB_EN=0; NMB_BAND=24; NMB_IFACE=0
    [ -f "$NODEMCU_IFACES_FILE" ] || return
    _row=$(busybox awk -F'|' -v id="$1" '$1==id{print;exit}' "$NODEMCU_IFACES_FILE" 2>/dev/null)
    [ -z "$_row" ] && return
    NMB_EN=$(printf '%s' "$_row"    | busybox awk -F'|' '{print $2}')
    NMB_BAND=$(printf '%s' "$_row"  | busybox awk -F'|' '{print $3}')
    NMB_IFACE=$(printf '%s' "$_row" | busybox awk -F'|' '{print $4}')
    [ -z "$NMB_EN" ] && NMB_EN=0
    [ -z "$NMB_BAND" ] && NMB_BAND=24
    [ -z "$NMB_IFACE" ] && NMB_IFACE=0
}

# nm_unit_active_here ID BAND IDX  → 0(true) if unit ID's sync is enabled,
# it's bound to BAND/IDX, and it currently has an IP to talk to
nm_unit_active_here() {
    nm_unit_bind "$1"
    [ "$NMB_EN" = "1" ] || return 1
    [ "$NMB_BAND" = "$2" ] && [ "$NMB_IFACE" = "$3" ] || return 1
    nm_unit_conn "$1"
    [ -n "$NMC_IP" ]
}

# urlenc STR  → percent-encode a query value (ASCII; NodeMCU .arg() decodes it)
urlenc() {
    _us="$1"; _uo=""; _ui=0; _ulen=${#_us}
    while [ "$_ui" -lt "$_ulen" ]; do
        _uc=$(printf '%s' "$_us" | busybox cut -c$((_ui + 1)))
        case "$_uc" in
            [a-zA-Z0-9.~_-]) _uo="${_uo}${_uc}" ;;
            *)               _uo="${_uo}$(printf '%%%02X' "'$_uc")" ;;
        esac
        _ui=$((_ui + 1))
    done
    printf '%s' "$_uo"
}

# ascii_to_hex STR  → lowercase 2-digit-hex-per-character MIB encoding
# (WEP ASCII key convention, e.g. "wep12" -> 7765703132). Used when
# wepKeyType=0 (ASCII key format) so the raw passphrase is stored the
# same way the vendor GUI/MIB expects, mirroring urlenc's char-by-char
# ordinal trick above.
ascii_to_hex() {
    _as="$1"; _ao=""; _ai=0; _alen=${#_as}
    while [ "$_ai" -lt "$_alen" ]; do
        _ac=$(printf '%s' "$_as" | busybox cut -c$((_ai + 1)))
        _ao="${_ao}$(printf '%02x' "'$_ac")"
        _ai=$((_ai + 1))
    done
    printf '%s' "$_ao"
}

# nm_push_unit ID NEW_SSID NEW_PASS  → 0 on that unit's NodeMCU ACK, 1 on
# any failure. Two-step signed handshake (matches the firmware's /reset
# flow), using unit ID's own IP/port/PSK from nm_unit_conn:
#   1. GET /nonce                              → fresh single-use nonce
#   2. GET /setwifi?ssid&pass&token            → token=md5(PSK:nonce:ssid:pass:setwifi)
nm_push_unit() {
    _pid="$1"; _ps="$2"; _pp="$3"
    nm_unit_conn "$_pid"
    _base="http://${NMC_IP}:${NMC_PORT}"
    # NOTE: use GNU wget (the applet busybox on this ONT does NOT ship), exactly
    # like coin.sh. `busybox wget` here failed instantly with an empty response
    # (applet-not-found -> stderr, swallowed by 2>/dev/null), which surfaced as
    # the misleading "NodeMCU did not acknowledge" abort even though it was online.
    _nresp=$(wget -q -T 5 -O - "${_base}/nonce" 2>/dev/null)
    _nonce=$(printf '%s' "$_nresp" | busybox grep -o '"nonce":"[^"]*"' \
                | busybox awk -F'"' '{print $4}' | busybox head -n1)
    if [ -z "$_nonce" ]; then
        dbg "nm_push_unit #$_pid: no nonce from NodeMCU at $_base (resp=$_nresp)"
        return 1
    fi
    _tok=$(printf '%s' "${NMC_PSK}:${_nonce}:${_ps}:${_pp}:setwifi" \
                | busybox md5sum | busybox awk '{print $1}')
    _q="ssid=$(urlenc "$_ps")&pass=$(urlenc "$_pp")&token=${_tok}"
    _resp=$(wget -q -T 8 -O - "${_base}/setwifi?${_q}" 2>/dev/null)
    if printf '%s' "$_resp" | busybox grep -q '"ok":true'; then
        dbg "nm_push_unit #$_pid: NodeMCU ACK (ssid=$_ps)"
        return 0
    fi
    dbg "nm_push_unit #$_pid: NodeMCU did NOT ACK (resp=$_resp)"
    return 1
}

# nm_effective_pass TBL_PFX IDX  → the Wi-Fi password the station needs
# (empty for an open network, else the interface's WPA-PSK)
# NOTE: encrypt=1 is WEP, which has no wpaPSK — this returns empty for it,
# same as open. The coin-slot NodeMCU knows no WEP (nm_push_unit only ever
# carries a WPA passphrase), so save_security and save_merge refuse WEP on an
# SSID that a unit rides on (nm_any_here).
nm_effective_pass() {
    _ee=$(mib_field "${1}.${2}.encrypt"); [ -z "$_ee" ] && _ee=0
    case "$_ee" in 0|1) printf '' ;; *) mib_field "${1}.${2}.wpaPSK" ;; esac
}

# nm_any_here BAND IDX  → 0(true) if at least one coin slot is synced with this SSID
nm_any_here() {
    for _nah in $(nm_unit_ids); do nm_unit_active_here "$_nah" "$1" "$2" && return 0; done
    return 1
}

# nm_user_check BAND IDX PASS: a regular user without the Security page cannot have the password of this WiFi sent anywhere
nm_user_check() {
    [ "$LME_ROLE" = user ] && [ -n "$3" ] && ! user_changes wlansecurity && nm_any_here "$1" "$2" || return 0
    http_err "403 Forbidden" "A coin slot uses this WiFi, and the new name would be sent to it with the password. Your login needs Change on the Security page for that. Nothing was changed."
}

# in_hotspot BAND IDX: is this WiFi one of the hotspot's right now? Only while the hotspot really runs: when it is off, still starting or has
# crashed, its WiFis are part of the home network. Read from the files, because the timers below ask minutes after this program was started.
in_hotspot() {
    busybox grep -Eq '^HOTSPOT_ENABLED="?0"?[[:space:]]*$' /lmepisowifi/globals.env 2>/dev/null && return 1
    _ih_p=""; { read -r _ih_p < /tmp/hotspot_watchdog.pid; } 2>/dev/null
    if [ -z "$_ih_p" ] || ! kill -0 "$_ih_p" 2>/dev/null; then
        # The way back (IH_WAIT=1): a hotspot that is starting right now counts too, or its WiFi would stay off for good
        _ih_p=""; [ "$IH_WAIT" = 1 ] && { read -r _ih_p < /tmp/lmehspt.starting/pid; } 2>/dev/null
        [ -n "$_ih_p" ] && kill -0 "$_ih_p" 2>/dev/null || return 1
    fi
    _ih_l=$(busybox sed -n 's/^HOTSPOT_INTERFACES="\([^"]*\)".*/\1/p' /lmepisowifi/globals.env /lmepisowifi/lmehspt.sh 2>/dev/null | busybox head -n 1)
    case " $_ih_l " in *" $(wl_ssid_if "$1" "$2") "*) return 0 ;; esac
    return 1
}

# open_home BAND IDX: would this WiFi, when it is on, be one without a password in the home network? No answer from the mib counts as yes.
open_home() {
    case "$(mib_field "$(tbl_pfx_for "$1").$2.encrypt")" in 0|'') ;; *) return 1 ;; esac
    ! in_hotspot "$1" "$2"
}

# open_home_list BAND: the numbers of all such WiFis that come on with this radio: the main one, and the extra ones that are not switched off
open_home_list() {
    for _ol in 0 1 2 3 4; do
        [ "$_ol" = 0 ] || [ "$(mib_field "$(tbl_pfx_for "$1").$_ol.wlanDisabled")" != 1 ] || continue
        open_home "$1" "$_ol" && printf '%s ' "$_ol"
    done
}

# open_wifi_check BAND IDX: a regular user without the Security page cannot switch on a WiFi that has no password and leads into the home
# network. One of the hotspot's is fine, it is open on purpose. (idx 5 is the repeater: it connects to a WiFi and does not offer one.)
open_wifi_check() {
    [ "$LME_ROLE" = user ] && [ "$2" != 5 ] && ! user_changes wlansecurity || return 0
    [ "$(mib_field "$(tbl_pfx_for "$1").$2.wlanDisabled")" != 0 ] || return 0
    if [ "$2" = 0 ]; then [ -n "$(open_home_list "$1")" ] || return 0; else open_home "$1" "$2" || return 0; fi
    http_err "403 Forbidden" "This would switch on a WiFi without a password in the home network. Your login needs Change on the Security page for that. Nothing was changed."
}

# open_wifi_again BAND IDX: the same question once more, after "on" was written. The hotspot can have been stopped or its list changed between the
# check and the write. Whoever writes looks again afterwards, here and in hotspot.cgi, so one of two requests always sees the other.
open_wifi_again() {
    [ "$LME_ROLE" = user ] && [ "$2" != 5 ] && ! user_changes wlansecurity || return 1
    if [ "$2" = 0 ]; then [ -n "$(open_home_list "$1")" ]; else open_home "$1" "$2"; fi
}
# open_wifi_undo BAND IDX OLD_SSID NEW_SSID: it was one: off again, a coin slot gets the old name back, and the page is told
open_wifi_undo() {
    mib set "$(tbl_pfx_for "$1").$2.wlanDisabled" 1; mib commit
    if [ -n "$4" ] && [ "$3" != "$4" ]; then
        nm_sync_iface "$1" "$2" "$3" "$(nm_effective_pass "$(tbl_pfx_for "$1")" "$2")"
        resolve_partner "$1" "$2"; [ -z "$PART_PFX" ] || nm_sync_iface "$PART_BAND" "$PART_IDX" "$3" "$(nm_effective_pass "$PART_PFX" "$PART_IDX")"
    fi
    http_err "409 Conflict" "The hotspot was changed at the same moment. This WiFi has no password and would be part of the home network now, so it stays off. Nothing was changed."
}

# What sta_connect writes into a radio in client mode besides the name of the network. It goes back together with the mode (save_ap)
AP_SEC="encrypt wpaAuth enable1X unicastCipher wpa2UnicastCipher wpaPSK wscPsk dotIEEE80211W sha256 wep wepKeyType wepDefaultKey authType wep64Key1 wep64Key2 wep64Key3 wep64Key4 wep128Key1 wep128Key2 wep128Key3 wep128Key4"

# nm_sync_iface BAND IDX NEW_SSID NEW_PASS
#   → 0 if no unit is bound here (nothing to do) OR every unit bound here ACKed
#   → 1 if at least one unit bound here failed to acknowledge (caller must abort)
# Sets NM_FAILED_UNITS to a space-separated list of ids that failed, for the
# error message. Every unit bound to this (band, idx) — there can be more
# than one — is notified independently with its own IP/PSK.
nm_sync_iface() {
    _sb="$1"; _si="$2"; _sssid="$3"; _spass="$4"
    # The password travels in clear text. The callers have said no already (nm_user_check); this also covers the way back after 60 s
    if [ "$LME_ROLE" = user ] && [ -n "$_spass" ] && ! user_changes wlansecurity && nm_any_here "$_sb" "$_si"; then NM_FAILED_UNITS=""; return 1; fi
    NM_FAILED_UNITS=""
    _sfail=0
    for _suid in $(nm_unit_ids); do
        if nm_unit_active_here "$_suid" "$_sb" "$_si"; then
            dbg "nm_sync_iface: band=$_sb idx=$_si -> notifying NodeMCU #$_suid (ssid=$_sssid)"
            nm_push_unit "$_suid" "$_sssid" "$_spass" || { _sfail=1; NM_FAILED_UNITS="$NM_FAILED_UNITS $_suid"; }
        fi
    done
    [ "$_sfail" = "0" ]
}

# ═══════════════════════════════════════════════════════════════════════════════
# GET
# ═══════════════════════════════════════════════════════════════════════════════
if [ "$REQUEST_METHOD" = "GET" ]; then

    BAND=$(echo "$QUERY_STRING" \
        | busybox sed -n 's/.*band=\([^&]*\).*/\1/p' \
        | busybox tr -d '\r\n')
    case "$BAND" in 5) ;; *) BAND=24 ;; esac
    band_keys "$BAND"

    # ── action=confirm: cancel the revert timer ──────────────────────────────
    if echo "$QUERY_STRING" | busybox grep -q "action=confirm"; then
        # each page keeps its own change; a regular user only that of a page that is open for changes
        if [ "$LME_ROLE" != user ] || user_changes wlanbasic; then rm -f "${RV_PFX}_"*; fi
        if [ "$LME_ROLE" != user ] || user_changes wlansecurity; then rm -f "${SEC_PFX}_"*; fi
        printf "Status: 200 OK\r\n"
        printf "Content-Type: text/plain\r\n\r\n"
        printf "confirmed"
        exit 0
    fi

    # ── action=merge_status: merged-SSID config + both bands' interfaces ──
    if echo "$QUERY_STRING" | busybox grep -q "action=merge_status"; then
        ME=$(merge_get  enabled 0)
        MI24=$(merge_get iface24 0)
        MI5=$(merge_get  iface5  0)
        IF24=$(emit_ifaces_json WLAN1_MBSSIB_TBL)
        IF5=$(emit_ifaces_json  WLAN_MBSSIB_TBL)
        dbg "GET merge_status: enabled=$ME iface24=$MI24 iface5=$MI5"
        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        printf '{"enabled":%s,"iface24":%s,"iface5":%s,"ifaces24":%s,"ifaces5":%s}' \
            "$ME" "$MI24" "$MI5" "$IF24" "$IF5"
        exit 0
    fi

    # ── action=nodemcu_status: every configured NodeMCU unit's Wi-Fi-sync
    #    binding (one entry per unit — multiple units can be listed) ──────
    if echo "$QUERY_STRING" | busybox grep -q "action=nodemcu_status"; then
        _out="["; _sep=""
        for _uid in $(nm_unit_ids); do
            nm_unit_conn "$_uid"
            nm_unit_bind "$_uid"
            _out="${_out}${_sep}{\"id\":${_uid},\"title\":\"$(json_esc "$NMC_TITLE")\",\"regEnabled\":${NMC_REG_EN:-0},\"enabled\":${NMB_EN},\"band\":${NMB_BAND},\"iface\":${NMB_IFACE},\"nodemcuIp\":\"$(json_esc "$NMC_IP")\"}"
            _sep=","
        done
        _out="${_out}]"
        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        printf '{"coinEnabled":%s,"units":%s}' "${COIN_ENABLED:-0}" "$_out"
        exit 0
    fi

    # ── action=rb_get: the 2.4 GHz backup of the 5 GHz repeater ──
    if [ "$QUERY_STRING" = "action=rb_get" ]; then
        _rb_sup=false; wl_helper_ok && ebtables --version >/dev/null 2>&1 && _rb_sup=true
        _rb_s=$(sh "$RB_SH" status 2>/dev/null); _rb_t=${_rb_s#* }; case "$_rb_t" in ''|*[!0-9]*) _rb_t=0 ;; esac
        _rb_on=$(rb_val RB_ON); _rb_n=$(rb_val RB_SSID); _rb_name=""
        [ "$_rb_n" = 1 ] && _rb_name=$(mib_field WLAN1_MBSSIB_TBL.5.ssid)
        _rb_5=$(mib_field WLAN_MBSSIB_TBL.5.wlanDisabled)
        printf 'Status: 200 OK\r\nContent-Type: application/json\r\n\r\n'
        printf '{"ok":true,"supported":%s,"on":%s,"ssid":"%s","ownPass":%s,"rep5":%s,"ssid5":"%s","state":"%s","since":%s,"wan":%s}' "$_rb_sup" "$_rb_on" \
            "$(json_esc "$_rb_name")" "$(rb_val RB_PSK)" "$([ "$_rb_5" = 0 ] && echo true || echo false)" "$(json_esc "$(mib_field WLAN_MBSSIB_TBL.5.ssid)")" \
            "${_rb_s%% *}" "$_rb_t" "$(rep_is_wan wlan0-vxd && echo true || echo false)"
        exit 0
    fi

    # ── action=vxd_status: VXD (idx 5) BSSID lock + live connection/auth ──
    if echo "$QUERY_STRING" | busybox grep -q "action=vxd_status"; then
        dbg "GET vxd_status: band=$BAND vxd_if=$VXD_IF"
        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        emit_vxd_status_json "$VXD_IF" "$TBL_PFX"
        exit 0
    fi

    # ── action=status: return full per-band JSON ─────────────────────────────
    if echo "$QUERY_STRING" | busybox grep -q "action=status"; then

        dbg "GET status start: band=$BAND wlan_if=$WLAN_IF tbl=$TBL_PFX"

        CH=$(mib_field "$CH_KEY")
        if [ -z "$CH" ]; then
            CH=6
            dbg "WARN: $CH_KEY empty, defaulting to $CH"
        fi

        CW=$(mib_field "$CW_KEY")
        if [ -z "$CW" ]; then
            CW=0
            dbg "WARN: $CW_KEY empty, defaulting to $CW"
        fi
        CW=$(cw_ui_from_mib "$CW" "$(mib_field "$COEX_KEY")")

        CB=$(mib_field "$CB_KEY")
        if [ -z "$CB" ]; then
            CB=0
            dbg "WARN: $CB_KEY empty, defaulting to $CB"
        fi

        TP=$(mib_field "$TP_KEY")
        if [ -z "$TP" ]; then
            TP=0
            dbg "WARN: $TP_KEY empty, defaulting to $TP"
        fi

        AC=$(mib_field "$AC_KEY")
        if [ -z "$AC" ]; then
            AC=0
            dbg "WARN: $AC_KEY empty, defaulting to $AC"
        fi

        CHLIST=$(get_ch_list "$WLAN_IF")
        if [ -z "$CHLIST" ]; then
            dbg "ERROR: get_ch_list returned empty for $WLAN_IF — channel list unavailable"
            CHLIST="1,6,11"
        else
            dbg "channel list for $WLAN_IF: $CHLIST"
        fi

        # Build ifaces JSON array (idx 0-5)
        IFACES_J="["
        ISEP=""
        I=0
        while [ "$I" -le 5 ]; do
            SSID=$(mib_field "${TBL_PFX}.${I}.ssid")
            DIS=$(mib_field  "${TBL_PFX}.${I}.wlanDisabled"); [ -z "$DIS"   ] && DIS=1
            WMOD=$(mib_field "${TBL_PFX}.${I}.wlanMode");    [ -z "$WMOD"  ] && WMOD=0
            WBD=$(mib_field  "${TBL_PFX}.${I}.wlanBand");    [ -z "$WBD"   ] && WBD=0
            ENC=$(mib_field  "${TBL_PFX}.${I}.encrypt");     [ -z "$ENC"   ] && ENC=0
            UC=$(mib_field   "${TBL_PFX}.${I}.unicastCipher");     [ -z "$UC"  ] && UC=0
            U2C=$(mib_field  "${TBL_PFX}.${I}.wpa2UnicastCipher"); [ -z "$U2C" ] && U2C=2
            PSK=$(mib_field  "${TBL_PFX}.${I}.wpaPSK")
            WEP=$(mib_field  "${TBL_PFX}.${I}.wep");          [ -z "$WEP"   ] && WEP=1
            WKT=$(mib_field  "${TBL_PFX}.${I}.wepKeyType");   [ -z "$WKT"   ] && WKT=0
            WDK=$(mib_field  "${TBL_PFX}.${I}.wepDefaultKey"); [ -z "$WDK"  ] && WDK=0
            AUTHTYPE=$(mib_field "${TBL_PFX}.${I}.authType"); [ -z "$AUTHTYPE" ] && AUTHTYPE=0

            # wep = key length (1=64-bit, 2=128-bit) selects which slot table
            # to read from; wepKeyType is key *format* (ASCII/Hex) and has no
            # bearing on which slot the key lives in.
            if [ "$WEP" = "2" ]; then
                WEPKEY=$(mib_field "${TBL_PFX}.${I}.wep128Key$((WDK + 1))")
            else
                WEPKEY=$(mib_field "${TBL_PFX}.${I}.wep64Key$((WDK + 1))")
            fi
            # WiFi Basic, Security and Site Survey all read this answer; only somebody who can change the passwords needs them
            RS_HIDE=0; [ "$LME_ROLE" != user ] || user_changes wlansecurity || { PSK=""; WEPKEY=""; RS_HIDE=1; }

            if [ -z "$SSID" ] && [ "$I" = "0" ]; then
                dbg "WARN: ${TBL_PFX}.0.ssid is empty (main AP has no SSID set)"
            fi

            SE=$(json_esc "$SSID")
            PE=$(json_esc "$PSK")
            # LME_BSSID_LOCKING is only consumed for the root (idx 0, client mode)
            # and the repeater VXD (idx 5); empty when the key can't be read.
            LKB=""
            if [ "$I" = "0" ] || [ "$I" = "5" ]; then
                LKB=$(lme_lock_get "$TBL_PFX" "$I")
            fi
            RS_IF="$WLAN_IF"; [ "$I" != "0" ] && RS_IF="$WLAN_IF-vap$((I - 1))"
            if   [ "$I" = "0" ]; then TY="ap"
            elif [ "$I" = "5" ]; then TY="vxd"
            else                       TY="vap"
            fi
            IFACES_J="${IFACES_J}${ISEP}{\"idx\":${I},\"type\":\"${TY}\",\"ssid\":\"${SE}\",\"disabled\":${DIS},\"wlanMode\":${WMOD},\"wlanBand\":${WBD},\"encrypt\":${ENC},\"unicastCipher\":${UC},\"wpa2UnicastCipher\":${U2C},\"psk\":\"${PE}\",\"wep\":${WEP},\"wepKeyType\":${WKT},\"wepDefaultKey\":${WDK},\"wepKey\":\"${WEPKEY}\",\"authType\":${AUTHTYPE},\"lockedBssid\":\"${LKB}\"$(rs_json "${TBL_PFX}.${I}" "$RS_IF" "$ENC" "$DIS")}"
            ISEP=","
            I=$((I + 1))
        done
        IFACES_J="${IFACES_J}]"

        # Pending revert state
        PENDING=false
        REMAINING=0
        
        # 1. Check main AP basic settings revert timer
        if [ -f "${RV_PFX}_pending" ] && [ -f "${RV_PFX}_start" ]; then
            RVS=$(cat "${RV_PFX}_start" 2>/dev/null)
            if [ -n "$RVS" ]; then
                REMAINING=$(( REVERT_TIMEOUT - ($(date +%s) - RVS) ))
                [ "$REMAINING" -lt 0 ] && REMAINING=0
                PENDING=true
            fi
        fi

        # 2. Check security revert timers using exact file paths (fixes BusyBox wildcard bugs)
        i=0
        while [ "$i" -le 5 ]; do
            if [ -f "${SEC_PFX}_${i}_pending" ] && [ -f "${SEC_PFX}_${i}_start" ]; then
                PENDING=true
                RVS=$(cat "${SEC_PFX}_${i}_start" 2>/dev/null)
                if [ -n "$RVS" ]; then
                    REM=$(( REVERT_TIMEOUT - ($(date +%s) - RVS) ))
                    [ "$REM" -lt 0 ] && REM=0
                    [ "$REM" -gt "$REMAINING" ] && REMAINING=$REM
                fi
            fi
            i=$((i + 1))
        done

        if lme_lock_supported; then LOCKSUP=true; else LOCKSUP=false; fi

        dbg "GET status OK: band=$BAND ch=$CH cw=$CW pending=$PENDING bssidLock=$LOCKSUP"

        printf "Status: 200 OK\r\n"
        printf "Content-Type: application/json\r\n\r\n"
        LIVE_J="$(live_radio_json "$WLAN_IF"),$(live_stas_json "$WLAN_IF")"
        printf '{"band":"%s","channel":%s,"autoChannel":%s,"channels":[%s],"channelwidth":%s,"controlband":%s,"txpower":%s,%s,"ifaces":%s,"pending":%s,"remaining":%d,"bssidLockSupported":%s}' \
            "$BAND" "$CH" "$AC" "$CHLIST" "$CW" "$CB" "$TP" "$LIVE_J" "$IFACES_J" "$PENDING" "$REMAINING" "$LOCKSUP"
        exit 0
    fi

    printf "Status: 200 OK\r\n"
    printf "Content-Type: text/plain\r\n\r\n"
    printf "wlanbasic"
    exit 0
fi

# ═══════════════════════════════════════════════════════════════════════════════
# POST
# ═══════════════════════════════════════════════════════════════════════════════
if [ "$REQUEST_METHOD" = "POST" ]; then

    # Clamp body size: reject non-numeric and cap to 64KB to stop a
    # malicious Content-Length from forcing a huge/slow byte-by-byte read (DoS).
    __CL="${CONTENT_LENGTH:-0}"; case "$__CL" in *[!0-9]*|"") __CL=0 ;; esac
    [ "$__CL" -gt 65536 ] && __CL=65536
    POST_DATA=$(busybox dd bs=1 count="$__CL" 2>/dev/null)
    [ "$LME_ROLE" != user ] || user_still
    ACTION=$(echo "$QUERY_STRING" \
        | busybox sed -n 's/.*action=\([^&]*\).*/\1/p' \
        | busybox tr -d '\r\n')
    BAND=$(echo "$QUERY_STRING" \
        | busybox sed -n 's/.*band=\([^&]*\).*/\1/p' \
        | busybox tr -d '\r\n')
    case "$BAND" in 5) ;; *) BAND=24 ;; esac
    band_keys "$BAND"

    dbg "POST action=$ACTION band=$BAND"

    # ── action=rb_set: on=0|1  ssid= (empty: as 5 GHz)  psk= (empty: as 5 GHz)  keep=1 (its own password stays) ──
    if [ "$ACTION" = "rb_set" ]; then
        R_ON=$(pd_int on 0); R_SSID=$(pd_str ssid); R_PSK=$(pd_str psk); R_KEEP=$(pd_int keep 0)
        R_WAS=$(rb_val RB_PSK)
        if [ "$R_ON" != 1 ]; then
            if rb_on; then
                busybox sed -i 's/^RB_ON=1/RB_ON=0/' "$RB_CONF" || http_err "500 Internal Server Error" "Could not save the setting."
                sh "$RB_SH" stop >/dev/null 2>&1
            fi
            printf 'Status: 200 OK\r\nContent-Type: text/plain\r\n\r\nOK'; exit 0
        fi
        wl_helper_ok && ebtables --version >/dev/null 2>&1 || http_err "501 Not Implemented" "This firmware cannot do this."
        [ "$(mib_field WLAN_MBSSIB_TBL.5.wlanDisabled)" = 0 ] || http_err "409 Conflict" "Turn on the 5 GHz repeater and connect it first."
        [ "$(mib_field WLAN_MBSSIB_TBL.0.wlanMode)" != 1 ] || http_err "409 Conflict" "The 5 GHz WiFi is in client mode, so its repeater is not used. The backup needs the 5 GHz repeater."
        [ "$(mib_field WLAN_MBSSIB_TBL.5.encrypt)" != 1 ] || http_err "409 Conflict" "The 5 GHz repeater uses WEP. The backup does not work with WEP."
        [ "$(mib_field WLAN1_MBSSIB_TBL.0.wlanDisabled)" = 0 ] || http_err "409 Conflict" "The 2.4 GHz WiFi is off. The backup needs it."
        [ "$(mib_field WLAN1_MBSSIB_TBL.0.wlanMode)" != 1 ] || http_err "409 Conflict" "The 2.4 GHz WiFi is in client mode. The backup needs it as an access point."
        if ! rb_on && rep_is_wan wlan1-vxd; then http_err "409 Conflict" "The 2.4 GHz repeater is a WAN of its own. Remove it in Interfaces > DHCP Client first."; fi
        [ "$(printf '%s' "$R_SSID" | busybox wc -c)" -le 32 ] || http_err "400 Bad Request" "The network name is longer than 32 characters."
        R_OWNP=0
        if [ -n "$R_PSK" ]; then
            R_LEN=$(printf '%s' "$R_PSK" | busybox wc -c); [ "$R_LEN" -ge 8 ] && [ "$R_LEN" -le 63 ] || http_err "400 Bad Request" "The password must be 8 to 63 characters."
            R_OWNP=1
        elif [ "$R_KEEP" = 1 ] && [ "$R_WAS" = 1 ]; then R_OWNP=1; fi
        sh "$RB_SH" stop >/dev/null 2>&1
        R_OFF=$(mib_field WLAN1_MBSSIB_TBL.5.wlanDisabled)
        mib set WLAN1_MBSSIB_TBL.5.wlanDisabled 1; mib set REPEATER_ENABLED2 0
        if [ -n "$R_SSID" ]; then mib set WLAN1_MBSSIB_TBL.5.ssid "$R_SSID"; mib set REPEATER_SSID2 "$R_SSID"; fi
        if [ -n "$R_PSK" ]; then
            R_ENC=$(mib_field WLAN_MBSSIB_TBL.5.encrypt); case "$R_ENC" in 2|4|6|16|20) ;; *) R_ENC=4 ;; esac
            R_UC=$(mib_field WLAN_MBSSIB_TBL.5.unicastCipher); R_U2=$(mib_field WLAN_MBSSIB_TBL.5.wpa2UnicastCipher)
            [ "$R_ENC" = 4 ] && R_U2=2
            mib set WLAN1_MBSSIB_TBL.5.encrypt "$R_ENC"; mib set WLAN1_MBSSIB_TBL.5.wpaAuth 2; mib set WLAN1_MBSSIB_TBL.5.enable1X 0
            mib set WLAN1_MBSSIB_TBL.5.unicastCipher "${R_UC:-0}"; mib set WLAN1_MBSSIB_TBL.5.wpa2UnicastCipher "${R_U2:-2}"
            mib set WLAN1_MBSSIB_TBL.5.wpaPSK "$R_PSK"; mib set WLAN1_MBSSIB_TBL.5.wscPsk "$R_PSK"
            set_pmf WLAN1_MBSSIB_TBL.5 "$R_ENC"
        fi >/dev/null 2>&1
        mib commit >/dev/null 2>&1
        printf 'RB_ON=1\nRB_SSID=%s\nRB_PSK=%s\n' "$([ -n "$R_SSID" ] && echo 1 || echo 0)" "$R_OWNP" > "$RB_CONF.tmp" && busybox mv "$RB_CONF.tmp" "$RB_CONF" \
            || http_err "500 Internal Server Error" "Could not save the setting."
        [ "$R_OFF" = 0 ] && wl_restart_scoped 24 5
        sh "$RB_SH" start >/dev/null 2>&1
        printf 'Status: 200 OK\r\nContent-Type: text/plain\r\n\r\nOK'
        exit 0
    fi

    # ── action=save_merge: enable/disable merged SSID + choose the pair ──
    # Body: enabled=0|1  iface24=0-5  iface5=0-5
    # When enabling, the 2.4 GHz interface is the master: its SSID +
    # security/encryption are copied onto the chosen 5 GHz interface so the
    # two networks start out identical. From then on save_ap / save_iface /
    # save_security mirror any change across the pair automatically.
    if [ "$ACTION" = "save_merge" ]; then
        M_EN=$(pd_int  enabled 0)
        M_I24=$(pd_int iface24 0)
        M_I5=$(pd_int  iface5  0)
        case "$M_EN"  in 0|1)         ;; *) M_EN=0  ;; esac
        case "$M_I24" in 0|1|2|3|4|5) ;; *) M_I24=0 ;; esac
        case "$M_I5"  in 0|1|2|3|4|5) ;; *) M_I5=0  ;; esac
        # It also copies the encryption and the password, which belong to the Security page
        if [ "$M_EN" = 1 ] && [ "$LME_ROLE" = user ] && ! user_changes wlansecurity; then
            http_err "403 Forbidden" "Merging also copies the WiFi password to 5 GHz. Your login needs Change on the Security page for that."
        fi

        if [ "$M_EN" = "1" ]; then
            # Both selected interfaces must currently be enabled
            D24=$(mib_field "WLAN1_MBSSIB_TBL.${M_I24}.wlanDisabled"); [ -z "$D24" ] && D24=1
            D5=$(mib_field  "WLAN_MBSSIB_TBL.${M_I5}.wlanDisabled");   [ -z "$D5"  ] && D5=1
            if [ "$D24" != "0" ] || [ "$D5" != "0" ]; then
                dbg "WARN save_merge: selected ifaces not both enabled (d24=$D24 d5=$D5)"
                printf "Status: 400 Bad Request\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "Both the selected 2.4 GHz and 5 GHz interfaces must be enabled"
                exit 0
            fi
        fi

        if [ "$M_EN" = "1" ]; then
            # Compute the credentials the 5 GHz partner will inherit from 2.4
            S_SSID=$(mib_field "WLAN1_MBSSIB_TBL.${M_I24}.ssid")
            S_ENC=$(mib_field  "WLAN1_MBSSIB_TBL.${M_I24}.encrypt");            [ -z "$S_ENC" ] && S_ENC=0
            S_UC=$(mib_field   "WLAN1_MBSSIB_TBL.${M_I24}.unicastCipher");      [ -z "$S_UC" ]  && S_UC=0
            S_U2C=$(mib_field  "WLAN1_MBSSIB_TBL.${M_I24}.wpa2UnicastCipher");  [ -z "$S_U2C" ] && S_U2C=2
            S_PSK=$(mib_field  "WLAN1_MBSSIB_TBL.${M_I24}.wpaPSK")
            S_PMF=$(mib_field  "WLAN1_MBSSIB_TBL.${M_I24}.dotIEEE80211W");      [ -z "$S_PMF" ] && S_PMF=0
            S_SHA=$(mib_field  "WLAN1_MBSSIB_TBL.${M_I24}.sha256")

            # Coin-slot NodeMCU: enabling overwrites the 5 GHz interface's
            # name + security. If the NodeMCU rides on it, hand over the new
            # credentials and wait for ACK before persisting/applying. Abort
            # the whole merge if it doesn't answer.
            case "$S_ENC" in 0|1) NM_MPASS="" ;; *) NM_MPASS="$S_PSK" ;; esac
            if [ "$S_ENC" = "1" ] && nm_any_here 5 "$M_I5"; then
                printf "Status: 409 Conflict\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "The 2.4 GHz WiFi uses WEP, and a coin slot (NodeMCU) on the 5 GHz name cannot connect with WEP. Nothing was changed."
                exit 0
            fi
            if rs_on "WLAN1_MBSSIB_TBL.${M_I24}"; then
                nm_any_here 5 "$M_I5" && rs_refuse "409 Conflict" "The 2.4 GHz WiFi uses RADIUS, and a coin slot (NodeMCU) on the 5 GHz name cannot sign in there. Nothing was changed."
            fi
            C5_SSID=$(mib_field "WLAN_MBSSIB_TBL.${M_I5}.ssid")
            C5_PASS=$(nm_effective_pass "WLAN_MBSSIB_TBL" "$M_I5")
            if [ "$S_SSID" != "$C5_SSID" ] || [ "$NM_MPASS" != "$C5_PASS" ]; then
                if ! nm_sync_iface 5 "$M_I5" "$S_SSID" "$NM_MPASS"; then
                    dbg "save_merge: NodeMCU did not ACK — aborting merge enable"
                    printf "Status: 502 Bad Gateway\r\n"
                    printf "Content-Type: text/plain\r\n\r\n"
                    printf "Coin-slot NodeMCU did not acknowledge the new WiFi credentials. Merge aborted so the coin slot is not stranded. Make sure the NodeMCU is online and try again."
                    exit 0
                fi
            fi
        fi

        # Persist merge config atomically
        mkdir -p /lmepisowifi/www2/data
        MF_TMP="${MERGE_FILE}.tmp.$$"
        printf '{"enabled":%s,"iface24":%s,"iface5":%s}\n' "$M_EN" "$M_I24" "$M_I5" > "$MF_TMP"
        busybox mv "$MF_TMP" "$MERGE_FILE"
        dbg "save_merge: saved enabled=$M_EN iface24=$M_I24 iface5=$M_I5"

        if [ "$M_EN" = "1" ]; then
            # Copy 2.4 GHz (master) SSID + security onto the 5 GHz partner
            mib set "WLAN_MBSSIB_TBL.${M_I5}.ssid"    "$S_SSID"
            mib set "WLAN_MBSSIB_TBL.${M_I5}.encrypt" "$S_ENC"
            if [ "$S_ENC" = "1" ]; then
                # WEP: the key and its settings, whichever slot and length are in use
                for _wf in wep wepKeyType wepDefaultKey authType wep64Key1 wep64Key2 wep64Key3 wep64Key4 wep128Key1 wep128Key2 wep128Key3 wep128Key4; do
                    _wv=$(mib_field "WLAN1_MBSSIB_TBL.${M_I24}.$_wf")
                    [ -n "$_wv" ] && mib set "WLAN_MBSSIB_TBL.${M_I5}.$_wf" "$_wv"
                done
            elif [ "$S_ENC" != "0" ]; then
                if rs_on "WLAN1_MBSSIB_TBL.${M_I24}"; then
                    rs_get "WLAN1_MBSSIB_TBL.${M_I24}" | rs_put "WLAN_MBSSIB_TBL.${M_I5}"
                else
                    mib set "WLAN_MBSSIB_TBL.${M_I5}.wpaAuth"       2
                    mib set "WLAN_MBSSIB_TBL.${M_I5}.enable1X"      0
                fi
                mib set "WLAN_MBSSIB_TBL.${M_I5}.unicastCipher"     "$S_UC"
                mib set "WLAN_MBSSIB_TBL.${M_I5}.wpa2UnicastCipher" "$S_U2C"
                mib set "WLAN_MBSSIB_TBL.${M_I5}.wpaPSK"            "$S_PSK"
                mib set "WLAN_MBSSIB_TBL.${M_I5}.wscPsk"            "$S_PSK"
                mib set "WLAN_MBSSIB_TBL.${M_I5}.dotIEEE80211W"     "$S_PMF"
                [ -n "$S_SHA" ] && [ -n "$(mib_field "WLAN_MBSSIB_TBL.${M_I5}.sha256")" ] && \
                    mib set "WLAN_MBSSIB_TBL.${M_I5}.sha256" "$S_SHA"
            fi
            mib commit
            dbg "save_merge: mirrored 2.4 idx $M_I24 -> 5 idx $M_I5 (ssid=$S_SSID enc=$S_ENC)"
            wlan_apply restart
        fi

        printf "Status: 200 OK\r\n"
        printf "Content-Type: text/plain\r\n\r\n"
        printf "OK"
        exit 0
    fi

    # ── action=save_nodemcu_bind: which band+iface a given NodeMCU unit
    #    rides (id selects the unit; #1 is primary, #2+ are extras) ──────
    if [ "$ACTION" = "save_nodemcu_bind" ]; then
        NB_ID=$(pd_int    id      0)
        NB_EN=$(pd_int    enabled 0)
        NB_BAND=$(pd_int  band  24)
        NB_IFACE=$(pd_int iface 0)
        case "$NB_EN"    in 0|1)         ;; *) NB_EN=0     ;; esac
        case "$NB_BAND"  in 5)           ;; *) NB_BAND=24  ;; esac
        case "$NB_IFACE" in 0|1|2|3|4|5) ;; *) NB_IFACE=0  ;; esac
        if [ "$NB_ID" -lt 1 ] 2>/dev/null; then
            dbg "WARN save_nodemcu_bind: invalid/missing unit id"
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Invalid NodeMCU unit id"
            exit 0
        fi
        if [ "$NB_EN" = "1" ] && rs_on "$(tbl_pfx_for "$NB_BAND").$NB_IFACE"; then
            rs_refuse "409 Conflict" "This WiFi uses a RADIUS server, and a NodeMCU cannot sign in there. Choose another one."
        fi
        # Switching it on, or to another WiFi, hands that WiFi's password to the unit at the next change
        if [ "$NB_EN" = 1 ] && [ "$LME_ROLE" = user ] && ! user_changes wlansecurity \
            && ! busybox grep -qxF "$NB_ID|$NB_EN|$NB_BAND|$NB_IFACE" "$NODEMCU_IFACES_FILE" 2>/dev/null; then
            http_err "403 Forbidden" "With this the coin slot gets the password of the WiFi. Your login needs Change on the Security page for that."
        fi
        mkdir -p /lmepisowifi/www2/data
        touch "$NODEMCU_IFACES_FILE"
        NB_TMP="${NODEMCU_IFACES_FILE}.tmp.$$"
        busybox grep -v "^${NB_ID}|" "$NODEMCU_IFACES_FILE" > "$NB_TMP" 2>/dev/null
        printf '%s|%s|%s|%s\n' "$NB_ID" "$NB_EN" "$NB_BAND" "$NB_IFACE" >> "$NB_TMP"
        busybox mv "$NB_TMP" "$NODEMCU_IFACES_FILE"
        dbg "save_nodemcu_bind: id=$NB_ID enabled=$NB_EN band=$NB_BAND iface=$NB_IFACE"
        printf "Status: 200 OK\r\n"
        printf "Content-Type: text/plain\r\n\r\n"
        printf "OK"
        exit 0
    fi

    # ── action=save_ap: save main AP settings (idx 0) ───────────────────────
    if [ "$ACTION" = "save_ap" ]; then
        FORM_SSID=$(pd_str ssid)
        FORM_DIS=$(pd_int  disabled    0)
        FORM_MODE=$(pd_int wlanMode    0)
        FORM_WBD=$(pd_int  wlanBand    0)
        FORM_CH=$(pd_int   channel      0)
        FORM_AUTO_CH=$(pd_int autoChannel 0)
        FORM_CW=$(pd_int   channelwidth 0)
        FORM_CB=$(pd_int   controlband  0)
        FORM_TP=$(pd_int   txpower      0)
        FORM_LIVE=$(pd_int live         0)
        case "$FORM_LIVE" in 1) ;; *) FORM_LIVE=0 ;; esac

        # Validate numeric ranges
        case "$FORM_DIS"     in 0|1)       ;; *) FORM_DIS=0     ;; esac
        case "$FORM_MODE"    in 0|1)       ;; *) FORM_MODE=0    ;; esac
        case "$FORM_AUTO_CH" in 0|1)       ;; *) FORM_AUTO_CH=0 ;; esac
        case "$FORM_CW"      in 0|1|2|3)   ;; *) FORM_CW=0      ;; esac
        case "$FORM_CB"      in 0|1)       ;; *) FORM_CB=0      ;; esac
        case "$FORM_TP"      in 0|1|2|3|4) ;; *) FORM_TP=0      ;; esac

        if [ -z "$FORM_SSID" ]; then
            dbg "WARN save_ap: SSID is empty"
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "SSID is required"
            exit 0
        fi

        CUR_DIS=$(mib_field "${TBL_PFX}.0.wlanDisabled")

        # As a client it holds the password of the other network (Site Survey writes it), and keeps that one when it becomes an access point
        # again: a way to set the password of this WiFi, or to leave it without one
        if [ "$LME_ROLE" = user ] && ! user_changes wlansecurity; then
            CUR_MODE=$(mib_field "${TBL_PFX}.0.wlanMode")
            [ -n "$CUR_MODE" ] || http_err "503 Service Unavailable" "The router is busy. Try again."
            [ "$FORM_MODE" = "$CUR_MODE" ] || http_err "403 Forbidden" "Changing between access point and client needs Change on the Security page. Nothing was changed."
        fi

        # (a merged partner only gets the new name here, it is not switched on)
        if [ "$FORM_DIS" = 0 ]; then open_wifi_check "$BAND" 0; fi

        # Capture rollback values BEFORE applying changes
        RV_SSID=$(mib_field  "${TBL_PFX}.0.ssid")
        RV_DIS="$CUR_DIS"
        RV_MODE=$(mib_field  "${TBL_PFX}.0.wlanMode")
        RV_WBD=$(mib_field   "${TBL_PFX}.0.wlanBand")
        RV_CH=$(mib_field    "$CH_KEY")
        RV_AC=$(mib_field    "$AC_KEY")
        RV_CW_RAW=$(mib_field "$CW_KEY")
        RV_CW=$(cw_ui_from_mib "$RV_CW_RAW" "$(mib_field "$COEX_KEY")")
        RV_CB=$(mib_field    "$CB_KEY")
        RV_TP=$(mib_field    "$TP_KEY")

# Detect a "live-updatable-only" change: every field except SSID/
        # channel/autoChannel is identical to the current value. In that
        # case we can skip the full wlan_apply restart (which drops all
        # client associations) and poke the driver directly via iwpriv
        # instead.
        # Older builds of this page stored the raw value 3 for 2.4 GHz Auto.
        # Re-saving rewrites it as width 1 + coexist 1, which the driver only
        # reads when the radio restarts, so count it as a change (one time).
        CW_LEGACY=0
        if [ "$RV_CW_RAW" = "3" ] && cw_coex_ok; then CW_LEGACY=1; fi

        CORE_FIELDS_UNCHANGED=0
        if [ "$FORM_DIS" = "$RV_DIS" ] \
            && [ "$CW_LEGACY" = "0" ] \
            && [ "$FORM_MODE" = "$RV_MODE" ] \
            && [ "$FORM_CW" = "$RV_CW" ] \
            && [ "$FORM_CB" = "$RV_CB" ] \
            && [ "$FORM_TP" = "$RV_TP" ]; then
            CORE_FIELDS_UNCHANGED=1
        fi

        # wlanBand doubles as the 802.11 mode/standard selector (numeric
        # target codes for b/g/n/ac/etc). 0 means "leave as-is" per the
        # mib-set guard below, so it's only a real change when non-zero
        # and different from the stored value.
        WBD_CHANGED=0
        if [ "$FORM_WBD" != "0" ] && [ "$FORM_WBD" != "$RV_WBD" ]; then
            WBD_CHANGED=1
        fi

        ONLY_CHANNEL_CHANGED=0
        ONLY_SSID_CHANGED=0
        CHANNEL_AND_SSID_CHANGED=0
        ONLY_AUTO_CHANGED=0
        AUTO_AND_SSID_CHANGED=0
        ONLY_WBD_CHANGED=0
        WBD_AND_SSID_CHANGED=0
        if [ "$CORE_FIELDS_UNCHANGED" = "1" ] && [ "$WBD_CHANGED" = "0" ]; then
            if [ "$FORM_AUTO_CH" = "1" ] && [ "$RV_AC" != "1" ]; then
                # Switching manual -> auto channel
                if [ "$FORM_SSID" = "$RV_SSID" ]; then
                    ONLY_AUTO_CHANGED=1
                else
                    AUTO_AND_SSID_CHANGED=1
                fi
            elif [ "$FORM_AUTO_CH" = "0" ] && [ "$RV_AC" = "0" ]; then
                # Manual channel both before and after
                if [ "$FORM_CH" != "$RV_CH" ] && [ "$FORM_SSID" != "$RV_SSID" ]; then
                    CHANNEL_AND_SSID_CHANGED=1
                elif [ "$FORM_CH" != "$RV_CH" ] && [ "$FORM_SSID" = "$RV_SSID" ]; then
                    ONLY_CHANNEL_CHANGED=1
                elif [ "$FORM_CH" = "$RV_CH" ] && [ "$FORM_SSID" != "$RV_SSID" ]; then
                    ONLY_SSID_CHANGED=1
                fi
            elif [ "$FORM_AUTO_CH" = "$RV_AC" ] && [ "$FORM_SSID" != "$RV_SSID" ]; then
                # Auto-channel state unchanged (still on or still off-with-
                # same-channel-irrelevant-here), only SSID differs
                ONLY_SSID_CHANGED=1
            fi
        elif [ "$CORE_FIELDS_UNCHANGED" = "1" ] && [ "$WBD_CHANGED" = "1" ] \
            && [ "$FORM_AUTO_CH" = "$RV_AC" ] && [ "$FORM_CH" = "$RV_CH" ]; then
            # 802.11 mode changed; channel/auto-channel state untouched.
            # If channel changed at the same time, fall through to a full
            # wlan_apply restart instead — that combo isn't fast-pathed.
            if [ "$FORM_SSID" = "$RV_SSID" ]; then
                ONLY_WBD_CHANGED=1
            else
                WBD_AND_SSID_CHANGED=1
            fi
        fi
        # A network with RADIUS sign-in gets its keys from a program that sets them when the radio starts, so the short ways that
        # take the radio down and up, or change it while it runs, would leave it without them: restart WiFi the full way.
        RS_BAND=0
        if rs_band_on "$TBL_PFX"; then
            RS_BAND=1
            ONLY_CHANNEL_CHANGED=0; ONLY_SSID_CHANGED=0; CHANNEL_AND_SSID_CHANGED=0; ONLY_AUTO_CHANGED=0
            AUTO_AND_SSID_CHANGED=0; ONLY_WBD_CHANGED=0; WBD_AND_SSID_CHANGED=0
        fi
        # ── Coin-slot NodeMCU: if the SSID of the interface the coin
        #    acceptor rides on is changing, hand it the new credentials and
        #    wait for its ACK *before* we retune the radio. If it does not
        #    acknowledge, abort now (nothing written yet) so we never strand
        #    the coin slot on a vanished SSID.
        if [ "$FORM_SSID" != "$RV_SSID" ]; then
            NM_PASS=$(nm_effective_pass "$TBL_PFX" 0)
            NM_FAIL=0
            resolve_partner "$BAND" 0
            nm_user_check "$BAND" 0 "$NM_PASS"
            [ -z "$PART_PFX" ] || nm_user_check "$PART_BAND" "$PART_IDX" "$(nm_effective_pass "$PART_PFX" "$PART_IDX")"
            nm_sync_iface "$BAND" 0 "$FORM_SSID" "$NM_PASS" || NM_FAIL=1
            # Cover the merged partner too — the mirror will rename it as well
            if [ -n "$PART_PFX" ]; then
                NM_PPASS=$(nm_effective_pass "$PART_PFX" "$PART_IDX")
                nm_sync_iface "$PART_BAND" "$PART_IDX" "$FORM_SSID" "$NM_PPASS" || NM_FAIL=1
            fi
            if [ "$NM_FAIL" = "1" ]; then
                dbg "save_ap: NodeMCU did not ACK — aborting SSID change"
                printf "Status: 502 Bad Gateway\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "Coin-slot NodeMCU did not acknowledge the new WiFi credentials. SSID change aborted so the coin slot is not stranded. Make sure the NodeMCU is online and try again."
                exit 0
            fi
        fi

        # The password and encryption of the access point: as soon as the radio is a client, Site Survey writes those of another network there
        RV_SEC=""
        if [ "$FORM_MODE" != "$RV_MODE" ]; then
            RV_SEC=$(for _sf in $AP_SEC; do _sv=$(mib_field "${TBL_PFX}.0.$_sf"); [ -z "$_sv" ] || printf '%s=%s\n' "$_sf" "$_sv"; done)
        fi

        # Apply new settings
        mib set "${TBL_PFX}.0.wlanDisabled" "$FORM_DIS"
        if [ "$FORM_DIS" = 0 ] && [ "$CUR_DIS" != 0 ] && open_wifi_again "$BAND" 0; then open_wifi_undo "$BAND" 0 "$RV_SSID" "$FORM_SSID"; fi
        mib set "${TBL_PFX}.0.ssid"         "$FORM_SSID"
        mib set "${TBL_PFX}.0.wlanMode"     "$FORM_MODE"
        [ "$FORM_WBD" != "0" ] && mib set "${TBL_PFX}.0.wlanBand" "$FORM_WBD"
        mib set "$AC_KEY" "$FORM_AUTO_CH"
        # Store channel as 0 (auto) when auto-channel is enabled, otherwise
        # write the manually selected channel
        if [ "$FORM_AUTO_CH" = "1" ]; then
            mib set "$CH_KEY" 0
        elif [ "$FORM_CH" != "0" ]; then
            mib set "$CH_KEY" "$FORM_CH"
        fi
        cw_mib_set "$FORM_CW"
        mib set "$CB_KEY" "$FORM_CB"
        mib set "$TP_KEY" "$FORM_TP"
        mib commit

        # ── Merged SSID: mirror the SSID onto the paired interface on the
        #    other band (band-specific settings like channel/mode are NOT
        #    mirrored). Forces a full wlan_apply restart so both radios
        #    reload with the new name.
        FORCE_RESTART=0
        RV_P_SSID=""; RV_P_PFX=""; RV_P_IDX=""
        resolve_partner "$BAND" 0
        if [ -n "$PART_PFX" ]; then
            RV_P_SSID=$(mib_field "${PART_PFX}.${PART_IDX}.ssid")
            RV_P_PFX="$PART_PFX"; RV_P_IDX="$PART_IDX"
            mib set "${PART_PFX}.${PART_IDX}.ssid" "$FORM_SSID"
            mib commit
            [ "$FORM_DIS" = "0" ] || [ "$PART_DIS" = "0" ] && FORCE_RESTART=1
            dbg "save_ap: merged mirror ssid -> band $PART_BAND idx $PART_IDX (force_restart=$FORCE_RESTART)"
        fi

        dbg "save_ap: applied ssid=$FORM_SSID dis=$FORM_DIS ch=$FORM_CH autoCh=$FORM_AUTO_CH cw=$FORM_CW"

        # ── Live apply ("Apply live" button, live=1): choose how to apply ──
        #    iwpriv  - SSID / 802.11 mode / channel / width / sideband only:
        #              pushed straight into the running driver, no restart.
        #    restart - anything else that changed (radio on/off, AP/client
        #              mode, TX power, Auto width): restart THIS radio only,
        #              via wlanapply - never both radios like wlan_apply restart.
        LV_MODE=""; LV_SSID=0; LV_CH=0; LV_CW=0; LV_WBD=0; LV_OWN=1; LV_PART_IF=""
        if [ "$FORM_LIVE" = "1" ]; then
            FORCE_RESTART=0   # the paired SSID is renamed live below, not by a both-radio restart
            [ "$FORM_DIS" = "1" ] && [ "${RV_DIS:-1}" = "1" ] && LV_OWN=0
            [ "$FORM_SSID" != "$RV_SSID" ] && LV_SSID=1
            [ "$WBD_CHANGED" = "1" ] && LV_WBD=1
            if [ "$FORM_AUTO_CH" != "$RV_AC" ] \
                || { [ "$FORM_AUTO_CH" = "0" ] && [ "$FORM_CH" != "0" ] && [ "$FORM_CH" != "$RV_CH" ]; }; then
                LV_CH=1
            fi
            if [ "$FORM_CW" != "$RV_CW" ] \
                || { [ "$FORM_CW" != "0" ] && [ "$FORM_CB" != "$RV_CB" ]; }; then
                LV_CW=1
            fi
            if [ "$LV_SSID" = "1" ] && [ -n "$RV_P_PFX" ] && [ "${PART_DIS:-1}" = "0" ]; then
                LV_PART_IF=$(wl_ssid_if "$PART_BAND" "$PART_IDX")
            fi
            LV_RESTART=0
            [ "$FORM_DIS"  != "$RV_DIS"  ] && LV_RESTART=1
            [ "$FORM_MODE" != "$RV_MODE" ] && LV_RESTART=1
            [ "$FORM_TP"   != "$RV_TP"   ] && LV_RESTART=1
            if [ "$FORM_CW" != "$RV_CW" ] && { [ "$FORM_CW" = "3" ] || [ "$RV_CW" = "3" ]; }; then
                LV_RESTART=1   # Auto width is resolved by the vendor's full setup, not a raw set_mib
            fi
            [ "$CW_LEGACY" = "1" ] && LV_RESTART=1   # see CW_LEGACY above
            [ "$RS_BAND" = "1" ] && [ "$LV_SSID$LV_CH$LV_CW$LV_WBD" != "0000" ] && LV_RESTART=1   # see RS_BAND above
            if [ "$LV_OWN" = "1" ] && [ "$LV_RESTART" = "1" ]; then
                LV_MODE=restart
            elif { [ "$LV_OWN" = "1" ] && [ "$LV_SSID$LV_CH$LV_CW$LV_WBD" != "0000" ]; } \
                || [ -n "$LV_PART_IF" ]; then
                LV_MODE=iwpriv
            else
                LV_MODE=none
            fi
            dbg "save_ap: live apply mode=$LV_MODE (ssid=$LV_SSID ch=$LV_CH cw=$LV_CW wbd=$LV_WBD own=$LV_OWN partner_if=${LV_PART_IF:-none})"
            if [ "$LV_MODE" = "none" ]; then
                printf "Status: 200 OK\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "OK"
                exit 0
            fi
        fi

        # Skip wlan_apply if WLAN was off and stays off (unless a merged
        # partner on the other band is live and needs the mirrored change)
        if [ "$FORM_DIS" = "1" ] && [ "${CUR_DIS:-1}" = "1" ] && [ "$FORCE_RESTART" != "1" ] \
            && [ "$LV_MODE" != "iwpriv" ]; then
            dbg "save_ap: both disabled, skipping wlan_apply"
            printf "Status: 200 OK\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "OK"
            exit 0
        fi

        # Write revert files. IH_WAIT: a WiFi of a hotspot that is starting right now is the hotspot's, not one of the home network
        IH_WAIT=1
        rm -f "${RV_PFX}_sec"; [ -z "$RV_SEC" ] || ( umask 077; printf '%s\n' "$RV_SEC" > "${RV_PFX}_sec" )
        printf '%s' "$RV_SSID"  > "${RV_PFX}_ssid"
        printf '%s' "$RV_DIS"   > "${RV_PFX}_dis"
        # which WiFis without a password were in the home network already: see the way back
        open_home_list "$BAND" > "${RV_PFX}_open"
        printf '%s' "$RV_MODE"  > "${RV_PFX}_mode"
        printf '%s' "$RV_WBD"   > "${RV_PFX}_wband"
        printf '%s' "$RV_CH"    > "${RV_PFX}_ch"
        printf '%s' "$RV_AC"    > "${RV_PFX}_ac"
        printf '%s' "$RV_CW"    > "${RV_PFX}_cw"
        printf '%s' "$RV_CB"    > "${RV_PFX}_cb"
        printf '%s' "$RV_TP"    > "${RV_PFX}_tp"
        [ "$FORM_LIVE" = "1" ] && printf '%s' "$LV_MODE" > "${RV_PFX}_live"
        # Merged partner rollback (only present when a mirror happened)
        if [ -n "$RV_P_PFX" ]; then
            printf '%s' "$RV_P_SSID" > "${RV_PFX}_p_ssid"
            printf '%s' "$RV_P_PFX"  > "${RV_PFX}_p_pfx"
            printf '%s' "$RV_P_IDX"  > "${RV_PFX}_p_idx"
        fi
        echo $$ > "${RV_PFX}_pending"
        date +%s > "${RV_PFX}_start"

        # Background revert timer
        (
            sleep "$REVERT_TIMEOUT"; IH_WAIT=1
            if [ "$(cat "${RV_PFX}_pending" 2>/dev/null)" = "$$" ]; then   # of this save, not of a later one
                dbg "save_ap: revert timeout reached, rolling back"
                _RB_SSID=$(cat "${RV_PFX}_ssid")
                # ── Coin-slot NodeMCU(s): the forward path already handed
                #    every unit bound here $FORM_SSID and they may have
                #    reassociated. Hand each of them (this interface, and
                #    the merged partner we mirrored onto) the pre-change
                #    credentials back *before* we revert the radio, so none
                #    are left associated to an SSID that's about to stop
                #    existing. Best-effort: an unreachable unit must not
                #    block the safety rollback.
                [ ! -f "${RV_PFX}_sec" ] || rs_put "${TBL_PFX}.0" < "${RV_PFX}_sec"
                _RB_PASS=$(nm_effective_pass "$TBL_PFX" 0)
                nm_sync_iface "$BAND" 0 "$_RB_SSID" "$_RB_PASS" \
                    || dbg "save_ap: revert - NodeMCU(s)${NM_FAILED_UNITS} did not ACK rollback SSID (continuing anyway)"
                mib set "${TBL_PFX}.0.ssid"         "$_RB_SSID"
                # Meanwhile the hotspot can have been stopped, or this WiFi taken out of it, which was fine while the radio was off.
                # A WiFi without a password that was the hotspot's does not come back into the home network: the radio stays off.
                _RB_DIS=$(cat "${RV_PFX}_dis")
                if [ "$_RB_DIS" != 1 ] && [ "$(mib_field "${TBL_PFX}.0.wlanDisabled")" != 0 ]; then
                    for _rb_i in $(open_home_list "$BAND"); do
                        case " $(cat "${RV_PFX}_open" 2>/dev/null)" in *" $_rb_i "*) ;; *) _RB_DIS=1; dbg "save_ap: revert - WiFi $_rb_i has no password and is not in the hotspot any more, the radio stays off" ;; esac
                    done
                fi
                mib set "${TBL_PFX}.0.wlanDisabled" "$_RB_DIS"
                mib set "${TBL_PFX}.0.wlanMode"     "$(cat ${RV_PFX}_mode)"
                mib set "${TBL_PFX}.0.wlanBand"     "$(cat ${RV_PFX}_wband)"
                mib set "$CH_KEY"                    "$(cat ${RV_PFX}_ch)"
                mib set "$AC_KEY"                    "$(cat ${RV_PFX}_ac)"
                cw_mib_set "$(cat ${RV_PFX}_cw)"
                mib set "$CB_KEY"                    "$(cat ${RV_PFX}_cb)"
                mib set "$TP_KEY"                    "$(cat ${RV_PFX}_tp)"
                # Roll back the mirrored SSID on the merged partner too
                if [ -f "${RV_PFX}_p_pfx" ]; then
                    _RB_P_PFX=$(cat "${RV_PFX}_p_pfx"); _RB_P_IDX=$(cat "${RV_PFX}_p_idx")
                    _RB_P_SSID=$(cat "${RV_PFX}_p_ssid")
                    _RB_P_BAND=$([ "$_RB_P_PFX" = "WLAN_MBSSIB_TBL" ] && echo 5 || echo 24)
                    _RB_P_PASS=$(nm_effective_pass "$_RB_P_PFX" "$_RB_P_IDX")
                    nm_sync_iface "$_RB_P_BAND" "$_RB_P_IDX" "$_RB_P_SSID" "$_RB_P_PASS" \
                        || dbg "save_ap: revert - NodeMCU(s)${NM_FAILED_UNITS} (partner iface) did not ACK rollback SSID (continuing anyway)"
                    mib set "${_RB_P_PFX}.${_RB_P_IDX}.ssid" "$_RB_P_SSID"
                fi
                mib commit
                case "$(cat "${RV_PFX}_live" 2>/dev/null)" in
                    restart)
                        wl_restart_scoped "$BAND" 0
                        [ -n "$LV_PART_IF" ] && wl_set "$LV_PART_IF" ssid "$RV_P_SSID"
                        ;;
                    iwpriv)
                        live_apply_ap "$RV_SSID" "$RV_AC" "$RV_CH" "$RV_CW" "$RV_CB" "$RV_WBD" "$RV_P_SSID"
                        ;;
                    *)
                        wlan_apply restart
                        ;;
                esac
                rm -f "${RV_PFX}_"*
            fi
        ) &

        if [ "$LV_MODE" = "restart" ]; then
            dbg "save_ap: live apply - restarting only this radio ($BAND) via wlanapply"
            wl_restart_scoped "$BAND" 0
            if [ -n "$LV_PART_IF" ]; then
                if rs_on "$PART_PFX.$PART_IDX"; then wl_restart_scoped "$PART_BAND" "$PART_IDX"   # see RS_BAND above
                else wl_set "$LV_PART_IF" ssid "$FORM_SSID"; fi
            fi
        elif [ "$LV_MODE" = "iwpriv" ]; then
            dbg "save_ap: live apply - iwpriv only, no restart"
            live_apply_ap "$FORM_SSID" "$FORM_AUTO_CH" "$FORM_CH" "$FORM_CW" "$FORM_CB" "$FORM_WBD" "$FORM_SSID"
        elif [ "$FORCE_RESTART" = "1" ]; then
            # Merged SSID mirror touched the other radio — the targeted
            # iwpriv fast-paths only poke a single interface, so fall back
            # to a full wlan_apply restart to reload both bands.
            dbg "save_ap: merged mirror -> full wlan_apply restart"
            wlan_apply restart
        elif [ "$AUTO_AND_SSID_CHANGED" = "1" ]; then
            dbg "save_ap: auto-channel enabled + SSID change ($RV_SSID -> $FORM_SSID), using iwpriv set_mib instead of wlan_apply restart"
            iwpriv "$WLAN_IF" set_mib "channel=0"
            iwpriv "$WLAN_IF" autoch
            iwpriv "$WLAN_IF" set_mib "ssid=$FORM_SSID"
        elif [ "$ONLY_AUTO_CHANGED" = "1" ]; then
            dbg "save_ap: auto-channel enabled, using iwpriv set_mib instead of wlan_apply restart"
            iwpriv "$WLAN_IF" set_mib "channel=0"
            iwpriv "$WLAN_IF" autoch
        elif [ "$CHANNEL_AND_SSID_CHANGED" = "1" ]; then
            dbg "save_ap: channel+SSID change ($RV_CH -> $FORM_CH, $RV_SSID -> $FORM_SSID), using iwpriv set_mib + if bounce instead of wlan_apply restart"
            iwpriv "$WLAN_IF" set_mib "channel=$FORM_CH"
            ifconfig "$WLAN_IF" down
            ifconfig "$WLAN_IF" up
            iwpriv "$WLAN_IF" set_mib "ssid=$FORM_SSID"
        elif [ "$ONLY_CHANNEL_CHANGED" = "1" ]; then
            dbg "save_ap: channel-only change ($RV_CH -> $FORM_CH), using iwpriv set_mib + if bounce instead of wlan_apply restart"
            iwpriv "$WLAN_IF" set_mib "channel=$FORM_CH"
            ifconfig "$WLAN_IF" down
            ifconfig "$WLAN_IF" up
        elif [ "$WBD_AND_SSID_CHANGED" = "1" ]; then
            dbg "save_ap: 802.11 mode+SSID change ($RV_WBD -> $FORM_WBD, $RV_SSID -> $FORM_SSID), using iwpriv set_mib instead of wlan_apply restart"
            wl_mode_set "$WLAN_IF" "$FORM_WBD"
            iwpriv "$WLAN_IF" set_mib "ssid=$FORM_SSID"
        elif [ "$ONLY_WBD_CHANGED" = "1" ]; then
            dbg "save_ap: 802.11 mode-only change ($RV_WBD -> $FORM_WBD), using iwpriv set_mib instead of wlan_apply restart"
            wl_mode_set "$WLAN_IF" "$FORM_WBD"
        elif [ "$ONLY_SSID_CHANGED" = "1" ]; then
            dbg "save_ap: SSID-only change ($RV_SSID -> $FORM_SSID), using iwpriv set_mib instead of wlan_apply restart"
            iwpriv "$WLAN_IF" set_mib "ssid=$FORM_SSID"
        else
            dbg "save_ap: launching wlan_apply restart"
            wlan_apply restart
            if [ "$IDX" = "5" ]; then
                dbg "save_iface idx=5: also restarting multi-ap agent service"
                sysconf multi_ap_agent_restart
            fi
        fi
        printf "Status: 200 OK\r\n"
        printf "Content-Type: text/plain\r\n\r\n"
        printf "OK"
        exit 0
    fi

    # ── action=save_iface: save VAP (idx 1-4) or VXD (idx 5) ────────────────
    if [ "$ACTION" = "save_iface" ]; then
        IDX=$(echo "$QUERY_STRING" \
            | busybox sed -n 's/.*idx=\([^&]*\).*/\1/p' \
            | busybox tr -d '\r\n')
        case "$IDX" in
            1|2|3|4|5) ;;
            *)
                dbg "WARN save_iface: invalid index '$IDX'"
                printf "Status: 400 Bad Request\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "Invalid interface index"
                exit 0
                ;;
        esac

        FORM_SSID=$(pd_str ssid)
        FORM_DIS=$(pd_int  disabled 1)
        FORM_LIVE=$(pd_int live     0)
        case "$FORM_LIVE" in 1) ;; *) FORM_LIVE=0 ;; esac

        case "$FORM_DIS" in 0|1) ;; *) FORM_DIS=1 ;; esac

        # Safety: force disabled when main AP is in client/WDS mode
        MAIN_MODE=$(mib_field "${TBL_PFX}.0.wlanMode")
        if [ "${MAIN_MODE:-0}" = "1" ] && [ "$FORM_DIS" = "0" ]; then
            FORM_DIS=1
            dbg "save_iface idx=$IDX: forced disabled (main AP in client mode)"
        fi

        CUR_DIS=$(mib_field "${TBL_PFX}.${IDX}.wlanDisabled")
        CUR_SSID=$(mib_field "${TBL_PFX}.${IDX}.ssid")
        if [ "$FORM_DIS" = 0 ]; then
            open_wifi_check "$BAND" "$IDX"; resolve_partner "$BAND" "$IDX"; [ -z "$PART_PFX" ] || open_wifi_check "$PART_BAND" "$PART_IDX"
        fi

        # Both repeaters in the LAN, both connected to the same network: every broadcast goes round for ever.
        if [ "$IDX" = "5" ]; then
            [ "$BAND" = 24 ] && rb_on && http_err "409 Conflict" "The 2.4 GHz repeater is the backup of the 5 GHz one and is switched on by itself. Turn that off first (2.4 GHz Backup, at the end of this page)."
            if [ "$FORM_DIS" = 0 ] && ! rep_is_wan wlan0-vxd && ! rep_is_wan wlan1-vxd; then
                if [ "$BAND" = 5 ]; then _rb_o=WLAN1_MBSSIB_TBL; _rb_ob="2.4 GHz"; else _rb_o=WLAN_MBSSIB_TBL; _rb_ob="5 GHz"; fi
                [ "$(mib_field $_rb_o.5.wlanDisabled)" = 0 ] && ! rb_on && http_err "409 Conflict" "The $_rb_ob repeater is on already. Two repeaters in the same LAN make a loop. Turn that one off first, or use 2.4 GHz Backup at the end of this page."
            fi
        fi

        # ── Coin-slot NodeMCU: notify before renaming the SSID it rides on
        if [ -n "$FORM_SSID" ] && [ "$FORM_SSID" != "$CUR_SSID" ]; then
            NM_PASS=$(nm_effective_pass "$TBL_PFX" "$IDX")
            NM_FAIL=0
            resolve_partner "$BAND" "$IDX"
            nm_user_check "$BAND" "$IDX" "$NM_PASS"
            [ -z "$PART_PFX" ] || nm_user_check "$PART_BAND" "$PART_IDX" "$(nm_effective_pass "$PART_PFX" "$PART_IDX")"
            nm_sync_iface "$BAND" "$IDX" "$FORM_SSID" "$NM_PASS" || NM_FAIL=1
            if [ -n "$PART_PFX" ]; then
                NM_PPASS=$(nm_effective_pass "$PART_PFX" "$PART_IDX")
                nm_sync_iface "$PART_BAND" "$PART_IDX" "$FORM_SSID" "$NM_PPASS" || NM_FAIL=1
            fi
            if [ "$NM_FAIL" = "1" ]; then
                dbg "save_iface idx=$IDX: NodeMCU did not ACK — aborting SSID change"
                printf "Status: 502 Bad Gateway\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "Coin-slot NodeMCU did not acknowledge the new WiFi credentials. SSID change aborted so the coin slot is not stranded. Make sure the NodeMCU is online and try again."
                exit 0
            fi
        fi

        mib set "${TBL_PFX}.${IDX}.wlanDisabled" "$FORM_DIS"
        if [ "$FORM_DIS" = 0 ] && [ "$CUR_DIS" != 0 ] && open_wifi_again "$BAND" "$IDX"; then open_wifi_undo "$BAND" "$IDX" "$CUR_SSID" "$FORM_SSID"; fi
        [ -n "$FORM_SSID" ] && mib set "${TBL_PFX}.${IDX}.ssid"         "$FORM_SSID"
        mib commit

        # ── Repeater MIB sync (VXD/idx=5 only): REPEATER_ENABLED1/SSID1 is
        #    the 5GHz repeater, REPEATER_ENABLED2/SSID2 is 2.4GHz. Enabled is
        #    the inverse of wlanDisabled; SSID mirrors only when changed.
        if [ "$IDX" = "5" ]; then
            REPEATER_EN=$((1 - FORM_DIS))
            mib set "$REPEATER_EN_KEY" "$REPEATER_EN"
            [ -n "$FORM_SSID" ] && mib set "$REPEATER_SSID_KEY" "$FORM_SSID"
            mib commit
            # It is a WAN (Interfaces > DHCP Client) and was off: its watchdog has ended meanwhile, start it again
            if [ "$FORM_DIS" = 0 ] && [ -r /lmepisowifi/www2/sh/repurpose_lib.sh ]; then
                . /lmepisowifi/www2/sh/repurpose_lib.sh
                if rp_has_own_launch_line "$VXD_IF" && ! rp_watchdog_alive "$VXD_IF"; then
                    _vw=$(busybox sed -n "s/^( sh [^ ]*repurposeaswan\.sh $VXD_IF \([01]\) ) &.*/\1/p" "$RP_STARTUP_SH" | busybox head -n 1)
                    rp_registry_add "$VXD_IF"
                    sh "$RP_REPURPOSE_SH" "$VXD_IF" "${_vw:-1}" </dev/null >/dev/null 2>&1 &
                fi
            fi
            dbg "save_iface idx=5: set $REPEATER_EN_KEY=$REPEATER_EN ssid=${FORM_SSID:-(unchanged)} ($REPEATER_SSID_KEY)"
        fi

        # ── Merged SSID: mirror SSID + enable state onto the paired
        #    interface on the other band.
        FORCE_RESTART=0
        resolve_partner "$BAND" "$IDX"
        if [ -n "$PART_PFX" ]; then
            [ -n "$FORM_SSID" ] && mib set "${PART_PFX}.${PART_IDX}.ssid" "$FORM_SSID"
            mib set "${PART_PFX}.${PART_IDX}.wlanDisabled" "$FORM_DIS"
            if [ "$FORM_DIS" = 0 ] && [ "$PART_DIS" != 0 ] && open_wifi_again "$PART_BAND" "$PART_IDX"; then mib set "${PART_PFX}.${PART_IDX}.wlanDisabled" 1; fi
            mib commit
            [ "$FORM_DIS" = "0" ] || [ "$PART_DIS" = "0" ] && FORCE_RESTART=1
            dbg "save_iface idx=$IDX: merged mirror -> band $PART_BAND idx $PART_IDX dis=$FORM_DIS (force_restart=$FORCE_RESTART)"
        fi

        dbg "save_iface idx=$IDX: applied dis=$FORM_DIS ssid=${FORM_SSID:-(unchanged)}"

        # Skip wlan_apply if interface was off and stays off (unless a merged
        # partner on the other band is live and needs the mirrored change)
        if [ "$FORM_DIS" = "1" ] && [ "${CUR_DIS:-1}" = "1" ] && [ "$FORCE_RESTART" != "1" ]; then
            dbg "save_iface idx=$IDX: both disabled, skipping wlan_apply"
            printf "Status: 200 OK\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "OK"
            exit 0
        fi

        # ── Live apply: rename an enabled SSID with iwpriv; anything else
        #    (enable/disable, VXD) restarts only this one SSID, and the merged
        #    partner on the other band gets the same treatment - never a
        #    both-radio restart.
        if [ "$FORM_LIVE" = "1" ]; then
            if [ "$FORM_DIS" = "1" ] && [ "${CUR_DIS:-1}" = "1" ]; then
                :   # this SSID stays off; only the merged partner can need work
            elif [ "$IDX" = "5" ] || [ "$FORM_DIS" != "${CUR_DIS:-1}" ]; then
                dbg "save_iface idx=$IDX: live apply - restarting only this SSID via wlanapply"
                wl_restart_scoped "$BAND" "$IDX"
                [ "$IDX" = "5" ] && sysconf multi_ap_agent_restart
            elif [ -n "$FORM_SSID" ] && [ "$FORM_SSID" != "$CUR_SSID" ] && rs_on "$TBL_PFX.$IDX"; then
                wl_restart_scoped "$BAND" "$IDX"   # RADIUS sign-in: see RS_BAND in save_ap
            elif [ -n "$FORM_SSID" ] && [ "$FORM_SSID" != "$CUR_SSID" ]; then
                dbg "save_iface idx=$IDX: live apply - SSID rename via iwpriv, no restart"
                wl_set "$(wl_ssid_if "$BAND" "$IDX")" ssid "$FORM_SSID"
            fi
            if [ -n "$PART_PFX" ]; then
                if [ "$FORM_DIS" != "${PART_DIS:-1}" ] || { [ "$FORM_DIS" = "0" ] && rs_on "$PART_PFX.$PART_IDX"; }; then
                    wl_restart_scoped "$PART_BAND" "$PART_IDX"
                elif [ "$FORM_DIS" = "0" ] && [ -n "$FORM_SSID" ] && [ "$FORM_SSID" != "$CUR_SSID" ]; then
                    wl_set "$(wl_ssid_if "$PART_BAND" "$PART_IDX")" ssid "$FORM_SSID"
                fi
            fi
            printf "Status: 200 OK\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "OK"
            exit 0
        fi

        dbg "save_iface idx=$IDX: launching wlan_apply restart"
        wlan_apply restart
        if [ "$IDX" = "5" ]; then
            dbg "save_iface idx=5: also restarting multi-ap agent service"
            sysconf multi_ap_agent_restart
        fi
        printf "Status: 200 OK\r\n"
        printf "Content-Type: text/plain\r\n\r\n"
        printf "OK"
        exit 0
    fi

    # ── action=save_bssid_lock: pin/unpin the uplink client to one specific AP ──
    # Query: idx=0 (the root, while it is in Client / WDS mode) or idx=5 (the
    #        repeater VXD, the default when idx is absent)
    # Body:  bssid=<12 hex chars>  (empty or all-zero clears the lock)
    # Writes the custom LME_BSSID_LOCKING key (WLAN[1]_MBSSIB_TBL.<idx>.*), which
    # the patched setupWLan() feeds to the driver as dot11DesiredBssid
    # (bssid2join); all-zero is "not locked" and is also what removes a lock
    # applied by an earlier setupWLan(). The key is ignored for idx 0 outside
    # Client mode and for idx 5 while the root is the client.
    # Only available on firmware that has the key (lme-bssid-locking.patch):
    # anywhere else this answers 501 and writes nothing.
    if [ "$ACTION" = "save_bssid_lock" ]; then
        if ! lme_lock_supported; then
            dbg "save_bssid_lock: ${LME_BSSID_KEY} not available on this firmware"
            printf "Status: 501 Not Implemented\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "BSSID locking is not supported by this firmware"
            exit 0
        fi

        LK_IDX=$(echo "$QUERY_STRING" \
            | busybox sed -n 's/.*idx=\([^&]*\).*/\1/p' \
            | busybox tr -d '\r\n')
        case "$LK_IDX" in
            "") LK_IDX=5 ;;
            0|5) ;;
            *)
                dbg "WARN save_bssid_lock: invalid index '$LK_IDX'"
                printf "Status: 400 Bad Request\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "BSSID lock only applies to the client (0) or VXD (5) interface"
                exit 0
                ;;
        esac

        RAW_BSSID=$(pd_str bssid)
        BSSID=$(printf '%s' "$RAW_BSSID" | busybox tr 'A-Z' 'a-z' | busybox sed 's/[^0-9a-f]//g')

        if [ -z "$BSSID" ]; then
            BSSID="000000000000"
        elif [ ${#BSSID} -ne 12 ]; then
            dbg "WARN save_bssid_lock: invalid bssid '$RAW_BSSID' (len ${#BSSID})"
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "BSSID must be 12 hex characters (or empty to unlock)"
            exit 0
        fi

        mib set "${TBL_PFX}.${LK_IDX}.${LME_BSSID_KEY}" "$BSSID"
        mib commit
        dbg "save_bssid_lock: band=$BAND ${TBL_PFX}.${LK_IDX}.${LME_BSSID_KEY}=$BSSID"

        # Restart only what consumes the key (same as sta_connect): the VXD on
        # its own, or the whole band when the root itself is the client.
        wl_restart_scoped "$BAND" "$LK_IDX"
        if [ "$LK_IDX" = "5" ]; then
            dbg "save_bssid_lock idx=5: also restarting multi-ap agent service"
            sysconf multi_ap_agent_restart
        fi

        printf "Status: 200 OK\r\n"
        printf "Content-Type: text/plain\r\n\r\n"
        printf "OK"
        exit 0
    fi

    # ── action=save_security: save security settings for any interface ───────
    if [ "$ACTION" = "save_security" ]; then
        IDX=$(echo "$QUERY_STRING" \
            | busybox sed -n 's/.*idx=\([^&]*\).*/\1/p' \
            | busybox tr -d '\r\n')
        case "$IDX" in
            0|1|2|3|4|5) ;;
            *)
                dbg "WARN save_security: invalid index '$IDX'"
                printf "Status: 400 Bad Request\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "Invalid interface index"
                exit 0
                ;;
        esac

        FORM_ENC=$(pd_int  encrypt           0)
        FORM_UC=$(pd_int   unicastCipher     0)
        FORM_U2C=$(pd_int  wpa2UnicastCipher 2)
        FORM_PSK=$(pd_str  psk)
        # WEP fields — mapping per vendor MIB spec:
        #   encrypt=1        WEP State (this IS the WEP toggle, not a forced-0 value)
        #   wep=1|2          Key Length: 1=64-bit, 2=128-bit
        #   wepKeyType=0|1   Key Format: 0=ASCII, 1=Hex
        #   wepDefaultKey    0-indexed default key slot (0=Key1 ... 3=Key4)
        #   authType=0|1|2   Authentication: 0=Open System, 1=Shared Key, 2=Auto
        FORM_WEP=$(pd_int  wep               1)
        FORM_WKT=$(pd_int  wepKeyType        0)
        FORM_WDK=$(pd_int  wepKeyIdx         0)
        FORM_AUTHTYPE=$(pd_int authType      0)
        FORM_WKEY_RAW=$(pd_str wepKey)

        # A page from before this fix (still open in a browser) sends a WEP key together with encrypt=0, which is an OPEN network: refuse it.
        if [ "$FORM_ENC" = "0" ] && [ -n "$FORM_WKEY_RAW" ]; then
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "This page is out of date. Reload it and try again."
            exit 0
        fi

        # Validate
        case "$FORM_ENC" in 0|1|2|4|6|16|20) ;; *) FORM_ENC=0 ;; esac
        case "$FORM_UC"  in 0|1|2|3)         ;; *) FORM_UC=0  ;; esac
        case "$FORM_U2C" in 0|1|2|3)         ;; *) FORM_U2C=2 ;; esac
        case "$FORM_WEP" in 1|2)             ;; *) FORM_WEP=1 ;; esac
        case "$FORM_WKT" in 0|1)             ;; *) FORM_WKT=0 ;; esac
        case "$FORM_WDK" in 0|1|2|3)         ;; *) FORM_WDK=0 ;; esac
        case "$FORM_AUTHTYPE" in 0|1|2)      ;; *) FORM_AUTHTYPE=0 ;; esac

        # WPA3 (enc 16 or 20): WPA cipher must be disabled, WPA2/WPA3 cipher must be AES
        case "$FORM_ENC" in
            16|20) FORM_UC=0; FORM_U2C=2 ;;
        esac

        # WEP (encrypt=1): key length comes from `wep` (1=64-bit/2=128-bit),
        # key format from `wepKeyType` (0=ASCII/1=Hex). ASCII input must be
        # the exact byte length for the chosen key size (5 or 13 chars) and
        # gets hex-encoded (2 hex digits per ASCII byte) before storage; Hex
        # input is parsed directly (lowercased, non-hex chars stripped) and
        # must already be the exact hex-digit length (10 or 26).
        if [ "$FORM_ENC" = "1" ]; then
            if [ "$FORM_WEP" = "2" ]; then ASCII_LEN=13; HEX_LEN=26; else ASCII_LEN=5; HEX_LEN=10; fi

            if [ "$FORM_WKT" = "1" ]; then
                FORM_WKEY=$(printf '%s' "$FORM_WKEY_RAW" | busybox tr 'A-Z' 'a-z' | busybox sed 's/[^0-9a-f]//g')
                if [ ${#FORM_WKEY} -ne "$HEX_LEN" ]; then
                    dbg "WARN save_security idx=$IDX: WEP hex key length ${#FORM_WKEY} != $HEX_LEN (wep=$FORM_WEP)"
                    printf "Status: 400 Bad Request\r\n"
                    printf "Content-Type: text/plain\r\n\r\n"
                    if [ "$FORM_WEP" = "2" ]; then
                        printf "128-bit WEP hex key must be 26 hex characters (13 bytes)"
                    else
                        printf "64-bit WEP hex key must be 10 hex characters (5 bytes)"
                    fi
                    exit 0
                fi
            else
                if [ ${#FORM_WKEY_RAW} -ne "$ASCII_LEN" ]; then
                    dbg "WARN save_security idx=$IDX: WEP ascii key length ${#FORM_WKEY_RAW} != $ASCII_LEN (wep=$FORM_WEP)"
                    printf "Status: 400 Bad Request\r\n"
                    printf "Content-Type: text/plain\r\n\r\n"
                    if [ "$FORM_WEP" = "2" ]; then
                        printf "128-bit WEP ASCII key must be 13 characters"
                    else
                        printf "64-bit WEP ASCII key must be 5 characters"
                    fi
                    exit 0
                fi
                FORM_WKEY=$(ascii_to_hex "$FORM_WKEY_RAW")
            fi
        fi

        # ── RADIUS sign-in (auth=radius): the server, and an optional second one ──
        FORM_RS=0; RS_SET=""
        if [ "$(pd_str auth)" = "radius" ]; then
            FORM_RS=1
            case "$FORM_ENC" in 2|4|6) ;; *) rs_refuse "400 Bad Request" "RADIUS sign-in works with WPA2 or WPA, not with WPA3, WEP or an open network. Nothing was changed." ;; esac
            [ "$IDX" = "5" ] && rs_refuse "400 Bad Request" "The repeater connection cannot use RADIUS. Nothing was changed."
            [ -n "$(mib_field "${TBL_PFX}.${IDX}.rsPort")" ] || rs_refuse "400 Bad Request" "This firmware has no RADIUS settings."
            FORM_RSIP=$(pd_str rsIp);   FORM_RSPORT=$(pd_int rsPort 1812);   FORM_RSKEY=$(pd_str rsKey)
            FORM_RS2IP=$(pd_str rs2Ip); FORM_RS2PORT=$(pd_int rs2Port 1812); FORM_RS2KEY=$(pd_str rs2Key)
            rs_ip_ok "$FORM_RSIP" || rs_refuse "400 Bad Request" "Type the IP address of the RADIUS server, for example 192.168.1.10."
            [ "$FORM_RSPORT" -ge 1 ] 2>/dev/null && [ "$FORM_RSPORT" -le 65535 ] || rs_refuse "400 Bad Request" "The port must be 1 to 65535."
            rs_key_ok "$FORM_RSKEY" || rs_refuse "400 Bad Request" "The shared key must be 1 to 63 characters, without quotation marks, backslashes or accents."
            RS_SET="wpaAuth=1
enable1X=0
rsIpAddr=$FORM_RSIP
rsPort=$FORM_RSPORT
rsPassword=$FORM_RSKEY"
            if [ -n "$(mib_field "${TBL_PFX}.${IDX}.rs2Port")" ]; then
                if [ -n "$FORM_RS2IP" ]; then
                    rs_ip_ok "$FORM_RS2IP" || rs_refuse "400 Bad Request" "The IP address of the backup server is not valid."
                    [ "$FORM_RS2PORT" -ge 1 ] 2>/dev/null && [ "$FORM_RS2PORT" -le 65535 ] || rs_refuse "400 Bad Request" "The port of the backup server must be 1 to 65535."
                    rs_key_ok "$FORM_RS2KEY" || rs_refuse "400 Bad Request" "The shared key of the backup server must be 1 to 63 characters, without quotation marks, backslashes or accents."
                else
                    FORM_RS2IP=0.0.0.0; FORM_RS2PORT=1812; FORM_RS2KEY=""
                fi
                RS_SET="$RS_SET
rs2IpAddr=$FORM_RS2IP
rs2Port=$FORM_RS2PORT
rs2Password=$FORM_RS2KEY"
            fi
            # the password of the network stays stored as it is, for a change back
            FORM_PSK=$(mib_field "${TBL_PFX}.${IDX}.wpaPSK")
        fi

        # PSK required for all non-open, non-WEP modes
        if [ "$FORM_ENC" != "0" ] && [ "$FORM_ENC" != "1" ] && [ "$FORM_RS" = "0" ]; then
            PSK_LEN=$(printf '%s' "$FORM_PSK" \
                | busybox wc -c | busybox tr -d ' ')
            if [ "$PSK_LEN" -lt 8 ] || [ "$PSK_LEN" -gt 63 ]; then
                dbg "WARN save_security idx=$IDX: PSK length $PSK_LEN invalid (8-63 required)"
                printf "Status: 400 Bad Request\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "Password must be 8-63 characters"
                exit 0
            fi
        fi

        CUR_DIS=$(mib_field "${TBL_PFX}.${IDX}.wlanDisabled")
        SP="${SEC_PFX}_${IDX}"  # per-interface security rollback prefix

        # Capture rollback values
        SV_ENC=$(mib_field "${TBL_PFX}.${IDX}.encrypt")
        SV_UC=$(mib_field  "${TBL_PFX}.${IDX}.unicastCipher")
        SV_U2C=$(mib_field "${TBL_PFX}.${IDX}.wpa2UnicastCipher")
        SV_PSK=$(mib_field "${TBL_PFX}.${IDX}.wpaPSK")
        SV_PMF=$(mib_field "${TBL_PFX}.${IDX}.dotIEEE80211W")
        SV_SHA=$(mib_field "${TBL_PFX}.${IDX}.sha256")
        SV_WEP=$(mib_field "${TBL_PFX}.${IDX}.wep");           [ -z "$SV_WEP" ] && SV_WEP=1
        SV_WKT=$(mib_field "${TBL_PFX}.${IDX}.wepKeyType");    [ -z "$SV_WKT" ] && SV_WKT=0
        SV_WDK=$(mib_field "${TBL_PFX}.${IDX}.wepDefaultKey"); [ -z "$SV_WDK" ] && SV_WDK=0
        SV_AUTHTYPE=$(mib_field "${TBL_PFX}.${IDX}.authType"); [ -z "$SV_AUTHTYPE" ] && SV_AUTHTYPE=0
        SV_RS=$(rs_get "${TBL_PFX}.${IDX}"); SVP_RS=""
        # Only the exact slot this save is about to (possibly) overwrite needs
        # a snapshot — other WEP key slots are never touched by this action.
        # Slot is chosen by key LENGTH (wep), not key format (wepKeyType).
        if [ "$FORM_WEP" = "2" ]; then SV_WKEY_FIELD="wep128Key$((FORM_WDK + 1))"
        else                           SV_WKEY_FIELD="wep64Key$((FORM_WDK + 1))"
        fi
        SV_WKEY_VAL=$(mib_field "${TBL_PFX}.${IDX}.${SV_WKEY_FIELD}")

        # ── Coin-slot NodeMCU: if the passphrase/encryption of the SSID it
        #    rides on is changing, push the new credentials and wait for ACK
        #    *before* applying (nothing written yet, so we can abort cleanly).
        case "${SV_ENC:-0}" in 0|1) NM_OLD_PASS="" ;; *) NM_OLD_PASS="$SV_PSK" ;; esac
        case "$FORM_ENC" in 0|1) NM_NEW_PASS="" ;; *) NM_NEW_PASS="$FORM_PSK" ;; esac
        if [ "$FORM_ENC" = "1" ]; then
            resolve_partner "$BAND" "$IDX"
            if nm_any_here "$BAND" "$IDX" || { [ -n "$PART_PFX" ] && nm_any_here "$PART_BAND" "$PART_IDX"; }; then
                dbg "save_security idx=$IDX: WEP refused, a NodeMCU uses this SSID"
                printf "Status: 409 Conflict\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "A coin slot (NodeMCU) uses this WiFi and it cannot connect with WEP. Nothing was changed. Choose WPA2."
                exit 0
            fi
        fi
        if [ "$FORM_RS" = "1" ]; then
            resolve_partner "$BAND" "$IDX"
            if nm_any_here "$BAND" "$IDX" || { [ -n "$PART_PFX" ] && nm_any_here "$PART_BAND" "$PART_IDX"; }; then
                rs_refuse "409 Conflict" "A coin slot (NodeMCU) uses this WiFi and it cannot sign in against a RADIUS server. Nothing was changed. Use another WiFi name for RADIUS."
            fi
            NM_NEW_PASS="$NM_OLD_PASS"
        fi
        if [ "$NM_NEW_PASS" != "$NM_OLD_PASS" ]; then
            NM_CUR_SSID=$(mib_field "${TBL_PFX}.${IDX}.ssid")
            NM_FAIL=0
            nm_sync_iface "$BAND" "$IDX" "$NM_CUR_SSID" "$NM_NEW_PASS" || NM_FAIL=1
            resolve_partner "$BAND" "$IDX"
            if [ -n "$PART_PFX" ]; then
                NM_PP_SSID=$(mib_field "${PART_PFX}.${PART_IDX}.ssid")
                nm_sync_iface "$PART_BAND" "$PART_IDX" "$NM_PP_SSID" "$NM_NEW_PASS" || NM_FAIL=1
            fi
            if [ "$NM_FAIL" = "1" ]; then
                dbg "save_security idx=$IDX: NodeMCU did not ACK — aborting"
                printf "Status: 502 Bad Gateway\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "Coin-slot NodeMCU did not acknowledge the new WiFi password. Security change aborted so the coin slot is not stranded. Make sure the NodeMCU is online and try again."
                exit 0
            fi
        fi

        # Apply security settings
        mib set "${TBL_PFX}.${IDX}.encrypt" "$FORM_ENC"
        if [ "$FORM_ENC" = "1" ]; then
            # WEP
            mib set "${TBL_PFX}.${IDX}.wep"           "$FORM_WEP"
            mib set "${TBL_PFX}.${IDX}.wepKeyType"    "$FORM_WKT"
            mib set "${TBL_PFX}.${IDX}.wepDefaultKey" "$FORM_WDK"
            mib set "${TBL_PFX}.${IDX}.authType"      "$FORM_AUTHTYPE"
            if [ "$FORM_WEP" = "2" ]; then
                mib set "${TBL_PFX}.${IDX}.wep128Key$((FORM_WDK + 1))" "$FORM_WKEY"
            else
                mib set "${TBL_PFX}.${IDX}.wep64Key$((FORM_WDK + 1))" "$FORM_WKEY"
            fi
        elif [ "$FORM_ENC" != "0" ]; then
            # WPA family
            if [ "$FORM_RS" = "1" ]; then
                printf '%s\n' "$RS_SET" | rs_put "${TBL_PFX}.${IDX}"
            else
                mib set "${TBL_PFX}.${IDX}.wpaAuth"      2
                mib set "${TBL_PFX}.${IDX}.enable1X"     0
                mib set "${TBL_PFX}.${IDX}.wpaPSK"       "$FORM_PSK"
                mib set "${TBL_PFX}.${IDX}.wscPsk"       "$FORM_PSK"
            fi
            mib set "${TBL_PFX}.${IDX}.unicastCipher"    "$FORM_UC"
            mib set "${TBL_PFX}.${IDX}.wpa2UnicastCipher" "$FORM_U2C"
            # PMF + SHA256 as the vendor stores them: WPA3 2+1, WPA2/WPA3 1+1, else 0+0
            set_pmf "${TBL_PFX}.${IDX}" "$FORM_ENC"
        fi
        mib commit

        # ── Merged SSID: mirror the security/encryption settings onto the
        #    paired interface on the other band. Capture the partner's
        #    previous values first so the revert timer can restore them.
        FORCE_RESTART=0
        SVP_ENC=""; SVP_UC=""; SVP_U2C=""; SVP_PSK=""; SVP_PMF=""; SVP_SHA=""; SVP_PFX=""; SVP_IDX=""
        SVP_WEP=""; SVP_WKT=""; SVP_WDK=""; SVP_WKEY_FIELD=""; SVP_WKEY_VAL=""
        resolve_partner "$BAND" "$IDX"
        if [ -n "$PART_PFX" ]; then
            SVP_ENC=$(mib_field "${PART_PFX}.${PART_IDX}.encrypt")
            SVP_UC=$(mib_field  "${PART_PFX}.${PART_IDX}.unicastCipher")
            SVP_U2C=$(mib_field "${PART_PFX}.${PART_IDX}.wpa2UnicastCipher")
            SVP_PSK=$(mib_field "${PART_PFX}.${PART_IDX}.wpaPSK")
            SVP_PMF=$(mib_field "${PART_PFX}.${PART_IDX}.dotIEEE80211W")
            SVP_SHA=$(mib_field "${PART_PFX}.${PART_IDX}.sha256")
            SVP_WEP=$(mib_field "${PART_PFX}.${PART_IDX}.wep");           [ -z "$SVP_WEP" ] && SVP_WEP=1
            SVP_WKT=$(mib_field "${PART_PFX}.${PART_IDX}.wepKeyType");    [ -z "$SVP_WKT" ] && SVP_WKT=0
            SVP_WDK=$(mib_field "${PART_PFX}.${PART_IDX}.wepDefaultKey"); [ -z "$SVP_WDK" ] && SVP_WDK=0
            SVP_AUTHTYPE=$(mib_field "${PART_PFX}.${PART_IDX}.authType"); [ -z "$SVP_AUTHTYPE" ] && SVP_AUTHTYPE=0
            if [ "$FORM_WEP" = "2" ]; then SVP_WKEY_FIELD="wep128Key$((FORM_WDK + 1))"
            else                           SVP_WKEY_FIELD="wep64Key$((FORM_WDK + 1))"
            fi
            SVP_WKEY_VAL=$(mib_field "${PART_PFX}.${PART_IDX}.${SVP_WKEY_FIELD}")
            SVP_PFX="$PART_PFX"; SVP_IDX="$PART_IDX"; SVP_RS=$(rs_get "${PART_PFX}.${PART_IDX}")

            mib set "${PART_PFX}.${PART_IDX}.encrypt" "$FORM_ENC"
            if [ "$FORM_ENC" = "1" ]; then
                mib set "${PART_PFX}.${PART_IDX}.wep"           "$FORM_WEP"
                mib set "${PART_PFX}.${PART_IDX}.wepKeyType"    "$FORM_WKT"
                mib set "${PART_PFX}.${PART_IDX}.wepDefaultKey" "$FORM_WDK"
                mib set "${PART_PFX}.${PART_IDX}.authType"      "$FORM_AUTHTYPE"
                if [ "$FORM_WEP" = "2" ]; then
                    mib set "${PART_PFX}.${PART_IDX}.wep128Key$((FORM_WDK + 1))" "$FORM_WKEY"
                else
                    mib set "${PART_PFX}.${PART_IDX}.wep64Key$((FORM_WDK + 1))" "$FORM_WKEY"
                fi
            elif [ "$FORM_ENC" != "0" ]; then
                if [ "$FORM_RS" = "1" ]; then
                    printf '%s\n' "$RS_SET" | rs_put "${PART_PFX}.${PART_IDX}"
                else
                    mib set "${PART_PFX}.${PART_IDX}.wpaAuth"       2
                    mib set "${PART_PFX}.${PART_IDX}.enable1X"      0
                    mib set "${PART_PFX}.${PART_IDX}.wpaPSK"        "$FORM_PSK"
                    mib set "${PART_PFX}.${PART_IDX}.wscPsk"        "$FORM_PSK"
                fi
                mib set "${PART_PFX}.${PART_IDX}.unicastCipher"     "$FORM_UC"
                mib set "${PART_PFX}.${PART_IDX}.wpa2UnicastCipher" "$FORM_U2C"
                set_pmf "${PART_PFX}.${PART_IDX}" "$FORM_ENC"
            fi
            mib commit
            [ "$PART_DIS" = "0" ] && FORCE_RESTART=1
            dbg "save_security idx=$IDX: merged mirror -> band $PART_BAND idx $PART_IDX (force_restart=$FORCE_RESTART)"
        fi

        dbg "save_security idx=$IDX: applied enc=$FORM_ENC uc=$FORM_UC u2c=$FORM_U2C wep=$FORM_WEP wkt=$FORM_WKT authType=$FORM_AUTHTYPE cur_dis=$CUR_DIS"

        # If interface is disabled no restart needed (unless a merged partner
        # on the other band is live and needs the mirrored change)
        if [ "${CUR_DIS:-1}" = "1" ] && [ "$FORCE_RESTART" != "1" ]; then
            dbg "save_security idx=$IDX: interface disabled, skipping wlan_apply"
            printf "Status: 200 OK\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "OK"
            exit 0
        fi

        # Write per-interface rollback files (IH_WAIT: see save_ap)
        IH_WAIT=1
        printf '%s' "$SV_ENC" > "${SP}_enc"
        printf '%s' "$SV_UC"  > "${SP}_uc"
        printf '%s' "$SV_U2C" > "${SP}_u2c"
        printf '%s' "$SV_PSK" > "${SP}_psk"
        printf '%s' "$SV_PMF" > "${SP}_pmf"
        printf '%s' "$SV_SHA" > "${SP}_sha"
        printf '%s' "$SV_WEP" > "${SP}_wep"
        printf '%s' "$SV_WKT" > "${SP}_wkt"
        printf '%s' "$SV_WDK" > "${SP}_wdk"
        printf '%s' "$SV_AUTHTYPE" > "${SP}_authtype"
        printf '%s' "$SV_WKEY_FIELD" > "${SP}_wkey_field"
        printf '%s' "$SV_WKEY_VAL"   > "${SP}_wkey_val"
        printf '%s\n' "$SV_RS" > "${SP}_radius"
        in_hotspot "$BAND" "$IDX" && echo 1 > "${SP}_hs"
        # Merged partner security rollback (only present when a mirror happened)
        if [ -n "$SVP_PFX" ]; then
            printf '%s' "$SVP_ENC" > "${SP}_p_enc"
            printf '%s' "$SVP_UC"  > "${SP}_p_uc"
            printf '%s' "$SVP_U2C" > "${SP}_p_u2c"
            printf '%s' "$SVP_PSK" > "${SP}_p_psk"
            printf '%s' "$SVP_PMF" > "${SP}_p_pmf"
            printf '%s' "$SVP_SHA" > "${SP}_p_sha"
            printf '%s' "$SVP_PFX" > "${SP}_p_pfx"
            printf '%s' "$SVP_IDX" > "${SP}_p_idx"
            printf '%s' "$SVP_WEP" > "${SP}_p_wep"
            printf '%s' "$SVP_WKT" > "${SP}_p_wkt"
            printf '%s' "$SVP_WDK" > "${SP}_p_wdk"
            printf '%s' "$SVP_AUTHTYPE" > "${SP}_p_authtype"
            printf '%s' "$SVP_WKEY_FIELD" > "${SP}_p_wkey_field"
            printf '%s' "$SVP_WKEY_VAL"   > "${SP}_p_wkey_val"
            printf '%s\n' "$SVP_RS" > "${SP}_p_radius"
            in_hotspot "$PART_BAND" "$PART_IDX" && echo 1 > "${SP}_p_hs"
        fi
        echo $$ > "${SP}_pending"
        date +%s > "${SP}_start"

        # Background revert timer
        (
            sleep "$REVERT_TIMEOUT"; IH_WAIT=1
            if [ "$(cat "${SP}_pending" 2>/dev/null)" = "$$" ]; then   # of this save, not of a later one
                dbg "save_security idx=$IDX: revert timeout reached, rolling back"
                # ── Coin-slot NodeMCU(s): may have been handed the new
                #    passphrase on the forward path. Hand every unit bound
                #    here the pre-change passphrase back *before* the radio
                #    reverts, so none are left holding credentials the AP no
                #    longer accepts. Best-effort: an unreachable unit must
                #    not block the safety rollback. Reconstruct what
                #    nm_effective_pass would have returned for the rollback
                #    state directly from the saved fields rather than
                #    mib_field, since the mib hasn't been reverted yet.
                _RB_ENC=$(cat "${SP}_enc")
                case "$_RB_ENC" in 0|1) _RB_PASS="" ;; *) _RB_PASS=$(cat "${SP}_psk") ;; esac
                _RB_SSID=$(mib_field "${TBL_PFX}.${IDX}.ssid")
                nm_sync_iface "$BAND" "$IDX" "$_RB_SSID" "$_RB_PASS" \
                    || dbg "save_security idx=$IDX: revert - NodeMCU(s)${NM_FAILED_UNITS} did not ACK rollback credentials (continuing anyway)"
                mib set "${TBL_PFX}.${IDX}.encrypt"          "$(cat ${SP}_enc)"
                mib set "${TBL_PFX}.${IDX}.unicastCipher"    "$(cat ${SP}_uc)"
                mib set "${TBL_PFX}.${IDX}.wpa2UnicastCipher" "$(cat ${SP}_u2c)"
                mib set "${TBL_PFX}.${IDX}.wpaPSK"           "$(cat ${SP}_psk)"
                mib set "${TBL_PFX}.${IDX}.wscPsk"           "$(cat ${SP}_psk)"
                mib set "${TBL_PFX}.${IDX}.dotIEEE80211W"    "$(cat ${SP}_pmf)"
                _RB_SHA=$(cat "${SP}_sha" 2>/dev/null)
                [ -n "$_RB_SHA" ] && mib set "${TBL_PFX}.${IDX}.sha256" "$_RB_SHA"
                mib set "${TBL_PFX}.${IDX}.wep"              "$(cat ${SP}_wep)"
                mib set "${TBL_PFX}.${IDX}.wepKeyType"       "$(cat ${SP}_wkt)"
                mib set "${TBL_PFX}.${IDX}.wepDefaultKey"    "$(cat ${SP}_wdk)"
                mib set "${TBL_PFX}.${IDX}.authType"         "$(cat ${SP}_authtype)"
                mib set "${TBL_PFX}.${IDX}.$(cat ${SP}_wkey_field)" "$(cat ${SP}_wkey_val)"
                rs_put "${TBL_PFX}.${IDX}" < "${SP}_radius"
                # Open again, but not in the hotspot any more as it was then: it would be a WiFi without a password in the home network
                if [ "$IDX" != 5 ] && [ -f "${SP}_hs" ] && open_home "$BAND" "$IDX"; then
                    mib set "${TBL_PFX}.${IDX}.wlanDisabled" 1; dbg "save_security idx=$IDX: revert - no password and not in the hotspot any more, switched off"
                fi
                # Roll back the mirrored security on the merged partner too
                if [ -f "${SP}_p_pfx" ]; then
                    _pp=$(cat ${SP}_p_pfx); _pi=$(cat ${SP}_p_idx)
                    _p_band=$([ "$_pp" = "WLAN_MBSSIB_TBL" ] && echo 5 || echo 24)
                    _RB_P_ENC=$(cat "${SP}_p_enc")
                    case "$_RB_P_ENC" in 0|1) _RB_P_PASS="" ;; *) _RB_P_PASS=$(cat "${SP}_p_psk") ;; esac
                    _RB_P_SSID=$(mib_field "${_pp}.${_pi}.ssid")
                    nm_sync_iface "$_p_band" "$_pi" "$_RB_P_SSID" "$_RB_P_PASS" \
                        || dbg "save_security idx=$IDX: revert - NodeMCU(s)${NM_FAILED_UNITS} (partner iface) did not ACK rollback credentials (continuing anyway)"
                    mib set "${_pp}.${_pi}.encrypt"          "$(cat ${SP}_p_enc)"
                    mib set "${_pp}.${_pi}.unicastCipher"    "$(cat ${SP}_p_uc)"
                    mib set "${_pp}.${_pi}.wpa2UnicastCipher" "$(cat ${SP}_p_u2c)"
                    mib set "${_pp}.${_pi}.wpaPSK"           "$(cat ${SP}_p_psk)"
                    mib set "${_pp}.${_pi}.wscPsk"           "$(cat ${SP}_p_psk)"
                    mib set "${_pp}.${_pi}.dotIEEE80211W"    "$(cat ${SP}_p_pmf)"
                    _RB_P_SHA=$(cat "${SP}_p_sha" 2>/dev/null)
                    [ -n "$_RB_P_SHA" ] && mib set "${_pp}.${_pi}.sha256" "$_RB_P_SHA"
                    mib set "${_pp}.${_pi}.wep"              "$(cat ${SP}_p_wep)"
                    mib set "${_pp}.${_pi}.wepKeyType"       "$(cat ${SP}_p_wkt)"
                    mib set "${_pp}.${_pi}.wepDefaultKey"    "$(cat ${SP}_p_wdk)"
                    mib set "${_pp}.${_pi}.authType"         "$(cat ${SP}_p_authtype)"
                    mib set "${_pp}.${_pi}.$(cat ${SP}_p_wkey_field)" "$(cat ${SP}_p_wkey_val)"
                    rs_put "${_pp}.${_pi}" < "${SP}_p_radius"
                    if [ "$_pi" != 5 ] && [ -f "${SP}_p_hs" ] && open_home "$_p_band" "$_pi"; then mib set "${_pp}.${_pi}.wlanDisabled" 1; fi
                fi
                mib commit
                wlan_apply restart
                rm -f "${SP}_"*
            fi
        ) &

        dbg "save_security idx=$IDX: launching wlan_apply restart"
        wlan_apply restart
        if [ "$IDX" = "5" ]; then
            dbg "save_iface idx=5: also restarting multi-ap agent service"
            sysconf multi_ap_agent_restart
        fi
        printf "Status: 200 OK\r\n"
        printf "Content-Type: text/plain\r\n\r\n"
        printf "OK"
        exit 0
    fi

    # ── action=sta_connect: point client / VXD interface at a network ────────
    # Used by both the Site Survey "Connect" button (scanned AP) and "Connect
    # Manually" (hand-typed SSID/security, no scan result required). Writes
    # the target network's SSID + security onto the band's client-capable
    # interface, optionally pins LME_BSSID_LOCKING (see save_bssid_lock; only
    # when the firmware has that key), then applies.
    if [ "$ACTION" = "sta_connect" ]; then
        [ "$BAND" = 24 ] && rb_on && http_err "409 Conflict" "The 2.4 GHz repeater is the backup of the 5 GHz one. Change its network in WLAN > WiFi Basic > 2.4 GHz Backup."
        FORM_SSID=$(pd_str ssid)
        FORM_ENC=$(pd_int  encrypt           0)
        FORM_UC=$(pd_int   unicastCipher     0)
        FORM_U2C=$(pd_int  wpa2UnicastCipher 2)
        FORM_PSK=$(pd_str  psk)
        FORM_BSSID_RAW=$(pd_str bssid)
        FORM_BSSID=$(printf '%s' "$FORM_BSSID_RAW" | busybox tr 'A-Z' 'a-z' | busybox sed 's/[^0-9a-f]//g')
        FORM_WEP=$(pd_int  wep               1)
        FORM_WKT=$(pd_int  wepKeyType        0)
        FORM_WDK=$(pd_int  wepKeyIdx         0)
        FORM_AUTHTYPE=$(pd_int authType      0)
        FORM_WKEY_RAW=$(pd_str wepKey)

        # A page from before this fix (still open in a browser) sends a WEP key together with encrypt=0, which is an OPEN network: refuse it.
        if [ "$FORM_ENC" = "0" ] && [ -n "$FORM_WKEY_RAW" ]; then
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "This page is out of date. Reload it and try again."
            exit 0
        fi

        # Validate encryption + cipher codes (same set as save_security)
        case "$FORM_ENC" in 0|1|2|4|6|16|20) ;; *) FORM_ENC=0 ;; esac
        case "$FORM_UC"  in 0|1|2|3)         ;; *) FORM_UC=0  ;; esac
        case "$FORM_U2C" in 0|1|2|3)         ;; *) FORM_U2C=2 ;; esac
        case "$FORM_WEP" in 1|2)             ;; *) FORM_WEP=1 ;; esac
        case "$FORM_WKT" in 0|1)             ;; *) FORM_WKT=0 ;; esac
        case "$FORM_WDK" in 0|1|2|3)         ;; *) FORM_WDK=0 ;; esac
        case "$FORM_AUTHTYPE" in 0|1|2)      ;; *) FORM_AUTHTYPE=0 ;; esac
        # WPA3 (16/20) forces AES-only cipher + PMF
        case "$FORM_ENC" in 16|20) FORM_UC=0; FORM_U2C=2 ;; esac

        if [ -z "$FORM_SSID" ]; then
            dbg "WARN sta_connect: SSID empty"
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "Target SSID is required"
            exit 0
        fi

        # Optional BSSID pin: empty / all-zero clears any existing lock, else
        # must be a full 12 hex-char MAC (same rule as action=save_bssid_lock).
        # A real pin on firmware without LME_BSSID_LOCKING is refused rather
        # than silently connecting unlocked.
        if [ -z "$FORM_BSSID" ] || [ "$FORM_BSSID" = "000000000000" ]; then
            FORM_BSSID="000000000000"
        elif [ ${#FORM_BSSID} -ne 12 ]; then
            dbg "WARN sta_connect: invalid bssid '$FORM_BSSID_RAW' (len ${#FORM_BSSID})"
            printf "Status: 400 Bad Request\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "BSSID must be 12 hex characters (or empty)"
            exit 0
        elif ! lme_lock_supported; then
            dbg "WARN sta_connect: bssid pin requested but ${LME_BSSID_KEY} not available"
            printf "Status: 501 Not Implemented\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "BSSID locking is not supported by this firmware"
            exit 0
        fi

        # WEP (encrypt=1): see save_security for full field provenance. Key
        # length from `wep`, key format from `wepKeyType`; ASCII input is
        # hex-encoded before storage, Hex input is parsed directly.
        if [ "$FORM_ENC" = "1" ]; then
            if [ "$FORM_WEP" = "2" ]; then ASCII_LEN=13; HEX_LEN=26; else ASCII_LEN=5; HEX_LEN=10; fi

            if [ "$FORM_WKT" = "1" ]; then
                FORM_WKEY=$(printf '%s' "$FORM_WKEY_RAW" | busybox tr 'A-Z' 'a-z' | busybox sed 's/[^0-9a-f]//g')
                if [ ${#FORM_WKEY} -ne "$HEX_LEN" ]; then
                    dbg "WARN sta_connect: WEP hex key length ${#FORM_WKEY} != $HEX_LEN (wep=$FORM_WEP)"
                    printf "Status: 400 Bad Request\r\n"
                    printf "Content-Type: text/plain\r\n\r\n"
                    if [ "$FORM_WEP" = "2" ]; then
                        printf "128-bit WEP hex key must be 26 hex characters (13 bytes)"
                    else
                        printf "64-bit WEP hex key must be 10 hex characters (5 bytes)"
                    fi
                    exit 0
                fi
            else
                if [ ${#FORM_WKEY_RAW} -ne "$ASCII_LEN" ]; then
                    dbg "WARN sta_connect: WEP ascii key length ${#FORM_WKEY_RAW} != $ASCII_LEN (wep=$FORM_WEP)"
                    printf "Status: 400 Bad Request\r\n"
                    printf "Content-Type: text/plain\r\n\r\n"
                    if [ "$FORM_WEP" = "2" ]; then
                        printf "128-bit WEP ASCII key must be 13 characters"
                    else
                        printf "64-bit WEP ASCII key must be 5 characters"
                    fi
                    exit 0
                fi
                FORM_WKEY=$(ascii_to_hex "$FORM_WKEY_RAW")
            fi
        fi

        # Secured (non-open, non-WEP) networks require a valid 8-63 char PSK
        if [ "$FORM_ENC" != "0" ] && [ "$FORM_ENC" != "1" ]; then
            PSK_LEN=$(printf '%s' "$FORM_PSK" | busybox wc -c | busybox tr -d ' ')
            if [ "$PSK_LEN" -lt 8 ] || [ "$PSK_LEN" -gt 63 ]; then
                dbg "WARN sta_connect: PSK length $PSK_LEN invalid (8-63 required)"
                printf "Status: 400 Bad Request\r\n"
                printf "Content-Type: text/plain\r\n\r\n"
                printf "Password must be 8-63 characters"
                exit 0
            fi
        fi

        # Pick the client-capable interface for this band:
        #   VXD (idx 5) when enabled, else the main AP (idx 0) if it is in
        #   client mode (wlanMode=1). VXD wins because it is the dedicated
        #   repeater/client interface.
        VXD_DIS=$(mib_field "${TBL_PFX}.5.wlanDisabled")
        AP_MODE=$(mib_field "${TBL_PFX}.0.wlanMode")
        AP_DIS=$(mib_field  "${TBL_PFX}.0.wlanDisabled")
        if [ "${VXD_DIS:-1}" != "1" ]; then
            IDX=5
        elif [ "${AP_MODE:-0}" = "1" ] && [ "${AP_DIS:-1}" != "1" ]; then
            IDX=0
        else
            dbg "sta_connect: no client-mode interface available on band $BAND"
            printf "Status: 409 Conflict\r\n"
            printf "Content-Type: text/plain\r\n\r\n"
            printf "No client or VXD interface is enabled on this band"
            exit 0
        fi

        dbg "sta_connect: band=$BAND idx=$IDX ssid=$FORM_SSID enc=$FORM_ENC wep=$FORM_WEP wkt=$FORM_WKT authType=$FORM_AUTHTYPE bssid=$FORM_BSSID"

        # Point the interface at the target network
        mib set "${TBL_PFX}.${IDX}.ssid"          "$FORM_SSID"
        mib set "${TBL_PFX}.${IDX}.encrypt"       "$FORM_ENC"
        # Always resent (the pin, or all-zero) so an unrelated connect can't
        # leave a stale lock behind. Valid for idx 5 and for idx 0 in client
        # mode, which is exactly what the patched setupWLan() consumes.
        if lme_lock_supported; then
            mib set "${TBL_PFX}.${IDX}.${LME_BSSID_KEY}" "$FORM_BSSID"
        fi
        if [ "$FORM_ENC" = "1" ]; then
            mib set "${TBL_PFX}.${IDX}.wep"           "$FORM_WEP"
            mib set "${TBL_PFX}.${IDX}.wepKeyType"    "$FORM_WKT"
            mib set "${TBL_PFX}.${IDX}.wepDefaultKey" "$FORM_WDK"
            mib set "${TBL_PFX}.${IDX}.authType"      "$FORM_AUTHTYPE"
            if [ "$FORM_WEP" = "2" ]; then
                mib set "${TBL_PFX}.${IDX}.wep128Key$((FORM_WDK + 1))" "$FORM_WKEY"
            else
                mib set "${TBL_PFX}.${IDX}.wep64Key$((FORM_WDK + 1))" "$FORM_WKEY"
            fi
            mib set "${TBL_PFX}.${IDX}.wpaPSK" ""
            mib set "${TBL_PFX}.${IDX}.wscPsk" ""
            set_pmf "${TBL_PFX}.${IDX}" "$FORM_ENC"
        elif [ "$FORM_ENC" != "0" ]; then
            mib set "${TBL_PFX}.${IDX}.wpaAuth"           2
            mib set "${TBL_PFX}.${IDX}.enable1X"          0
            mib set "${TBL_PFX}.${IDX}.unicastCipher"     "$FORM_UC"
            mib set "${TBL_PFX}.${IDX}.wpa2UnicastCipher" "$FORM_U2C"
            mib set "${TBL_PFX}.${IDX}.wpaPSK"            "$FORM_PSK"
            mib set "${TBL_PFX}.${IDX}.wscPsk"            "$FORM_PSK"
            set_pmf "${TBL_PFX}.${IDX}" "$FORM_ENC"
        else
            mib set "${TBL_PFX}.${IDX}.wpaPSK" ""
            mib set "${TBL_PFX}.${IDX}.wscPsk" ""
            set_pmf "${TBL_PFX}.${IDX}" "$FORM_ENC"
        fi
        mib commit

        # Apply. Joining a different network can't be done with iwpriv alone:
        # set_mib ssid= only stores the desired SSID (nothing re-scans or
        # re-joins), and the new key / cipher / PMF mode have to reach the
        # client's auth setup, which is built when the interface is started.
        # So restart only what changed - the VXD (idx 5) on its own, or the
        # whole band when the root itself is the client (idx 0) - through
        # wlanapply, instead of `wlan_apply restart` (both radios + every
        # SSID, which also drops the admin's own WiFi on the other band).
        # wl_restart_scoped falls back to the stock restart if wlanapply is
        # missing or fails. Always restarted, even when nothing differs: a
        # repeated Connect is how a failed join gets retried.
        dbg "sta_connect: applying band=$BAND idx=$IDX with a scoped restart"
        wl_restart_scoped "$BAND" "$IDX"
        if [ "$IDX" = "5" ]; then
            dbg "sta_connect idx=5: also restarting multi-ap agent service"
            sysconf multi_ap_agent_restart
        fi
        printf "Status: 200 OK\r\n"
        printf "Content-Type: text/plain\r\n\r\n"
        printf "OK"
        exit 0
    fi

fi

printf "Status: 302 Found\r\n"
printf "Location: /wlanbasic.html\r\n\r\n"