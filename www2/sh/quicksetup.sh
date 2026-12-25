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

# quicksetup.sh — detached worker behind the "Quick Setup" wizard
#
#   quicksetup.sh run      read /tmp/quicksetup.job and apply it
#
# cgi-bin/quicksetup.cgi validates the wizard's answers, writes them to the job
# file (one decoded key=value per line) and starts this script in the
# background. It has to be a separate, detached process: changing the LAN IP or
# restarting WiFi drops the very connection the browser used to ask for it, so
# nothing may depend on the HTTP request staying open.
#
# Order of work (nothing is touched until the preflight has passed):
#   1. preflight   every MIB key we are about to write must exist
#   2. backup      /config/config.xml -> config.xml.quicksetup.bak
#      WAN trial   (router / AP) the new WAN profile is written onto a spare
#                  row and removed again, so a field the device rejects stops
#                  the job before anything is changed
#   3. settings    upstream (PON mode / RJ45 port), WiFi per band (extender: the
#                  uplink VXD), LAN + DHCP — plain `mib set`s, nothing destructive
#   4. WAN         (router / AP) replace ALL WAN profiles — last on purpose, so
#                  a rejected write in step 3 stops the job with the WAN intact
#   5. commit, then bring it live: WAN -> WiFi -> LAN. Changing the PON mode or
#      the RJ45 WAN port always ends in a reboot instead of a live apply.
#
# Progress goes to /tmp/quicksetup.state (read by `quicksetup.cgi?action=status`),
# human-readable warnings to /tmp/quicksetup.notes, details to /tmp/quicksetup.log.
# Passwords are never written to the log.
#
# Test hooks: QS_JOB, QS_STATE, QS_NOTES, QS_LOG, QS_LOCK, QS_CFG, QS_BB,
# QS_WANAPPLY, QS_WLANAPPLY, QS_DHCP_CONTROL, QS_BR0STATIC, QS_STATIC_ENV.

# System > System Log (does nothing while the log is off)
[ -f /lmepisowifi/www2/sh/syslog.sh ] && . /lmepisowifi/www2/sh/syslog.sh || { log_to() { :; }; log_on() { return 1; }; }

JOB="${QS_JOB:-/tmp/quicksetup.job}"
STATE="${QS_STATE:-/tmp/quicksetup.state}"
NOTES="${QS_NOTES:-/tmp/quicksetup.notes}"
LOG="${QS_LOG:-/tmp/quicksetup.log}"
LOCKD="${QS_LOCK:-/tmp/quicksetup.lock}"
CFG="${QS_CFG:-/config/config.xml}"
BAK="$CFG.quicksetup.bak"
HS_CFG="${CFG%/*}/config_hs.xml"      # PON mode and WAN port are kept in here
UNDO="${QS_UNDO:-/tmp/quicksetup.undo}"
TAB=$(printf '\t')
BB="${QS_BB:-busybox}"
WANAPPLY="${QS_WANAPPLY:-/lmepisowifi/www2/tool/wanapply}"
WLANAPPLY="${QS_WLANAPPLY:-/lmepisowifi/www2/tool/wlanapply}"
DHCP_CONTROL="${QS_DHCP_CONTROL:-/lmepisowifi/www2/sh/dhcp_control.sh}"
BR0STATIC="${QS_BR0STATIC:-/lmepisowifi/www2/sh/br0static.sh}"
STATIC_ENV="${QS_STATIC_ENV:-/lmepisowifi/www2/data/br0_static.env}"
WAN_LOCK=/tmp/wanprofile.lock
RP_LIB=/lmepisowifi/www2/sh/repurpose_lib.sh
WAN_APPLYING=/tmp/wanprofile.applying
WAN_LOG=/tmp/wanprofile_apply.log

CHAIN=ATM_VC_TBL
MEDIA_ETH=1
DUMMY_PPP=255
WAN_MAC_BASE=1

STEP=0; TOTAL=5; MSG=""; NEW_IP=""
REBOOTING=0; REBOOT_NEEDED=0
HAVE_WAN_LOCK=0
TOUCHED=""            # bands (24 / 5) whose main AP was written
CHANGED=0             # set by mset when a value is another one than before
PARTNERS=""           # band:index of merged names written along
VXD_OFF=""            # bands whose repeater connection was switched off
WL_FALLBACK=0
WAN_REPLACED=0
NEW_IDX=""            # row of the new WAN profile, until it has taken the place of the old ones
ROLLBACK=0            # 1 = settings were written that are not complete yet
WAN_LOCK_MAXAGE=240   # a WAN lock or marker older than this belongs to a job that was killed

# ── plumbing ──────────────────────────────────────────────────────────────────
log() { printf '[%s] %s\n' "$(date +%T)" "$*" >> "$LOG" 2>/dev/null; log_to quicksetup notice "$*"; }

# jg KEY — value from the job file (first match; may contain '=')
jg() {
    $BB awk -v k="$1" 'index($0, k "=") == 1 { print substr($0, length(k) + 2); exit }' "$JOB"
}

write_state() { # phase
    {
        printf 'phase=%s\n' "$1"
        printf 'step=%s\n' "$STEP"
        printf 'total=%s\n' "$TOTAL"
        printf 'msg=%s\n' "$MSG"
        printf 'reboot=%s\n' "$REBOOTING"
        printf 'reboot_needed=%s\n' "$REBOOT_NEEDED"
        printf 'new_ip=%s\n' "$NEW_IP"
    } > "$STATE.tmp" 2>/dev/null && mv "$STATE.tmp" "$STATE"
}

progress() {
    STEP=$((STEP + 1)); MSG="$1"
    log "step $STEP/$TOTAL: $1"
    write_state running
}

note() { printf '%s\n' "$1" >> "$NOTES"; log "note: $1"; }

cleanup() {
    [ "$HAVE_WAN_LOCK" = "1" ] && rmdir "$WAN_LOCK" 2>/dev/null
    rm -f "$WAN_APPLYING" 2>/dev/null
    rm -f "$JOB" "$UNDO" "$UNDO.r" 2>/dev/null   # hold the WiFi / PPPoE passwords: don't leave them in /tmp
    rm -rf "$LOCKD" 2>/dev/null
}

# undo_all — write back what this job has changed, newest first. What stays in the memory would be saved by the next page that saves.
undo_all() {
    [ "$ROLLBACK" = "1" ] || return 1
    ROLLBACK=0
    [ -n "$NEW_IDX" ] && mib del "$CHAIN.$NEW_IDX" >> "$LOG" 2>&1
    NEW_IDX=""
    if [ -s "$UNDO" ]; then
        $BB awk '{ l[NR] = $0 } END { for (i = NR; i > 0; i--) print l[i] }' "$UNDO" > "$UNDO.r"
        while IFS="$TAB" read -r _uk _uv; do
            [ -n "$_uk" ] && mib set "$_uk" "$_uv" </dev/null >/dev/null 2>&1
        done < "$UNDO.r"
    fi
    mib commit >> "$LOG" 2>&1
    log "the settings were put back"
    return 0
}

fail() {
    MSG="$1"
    undo_all && MSG="$1 The settings were put back as they were."
    log "FAILED: $1"
    write_state failed
    cleanup
    exit 1
}

trim() { $BB sed 's/^[[:space:]]*//;s/[[:space:]]*$//'; }

# mget KEY — current MIB value (empty if unreadable)
mget() {
    mib get "$1" 2>/dev/null | $BB grep '=' | $BB head -n 1 | $BB cut -d'=' -f2- | $BB tr -d '\r\n' | trim
}

need_key() {
    mib get "$1" 2>/dev/null | $BB grep -q '=' || \
        fail "This firmware does not expose '$1', so nothing was changed."
}

# mraw KEY — the value as it is, with the spaces a WiFi name may start or end with. `mib get` prints "KEY=value", and the fields of
# a table as "field      = value".
mraw() {
    mib get "$1" 2>/dev/null | $BB grep '=' | $BB head -n 1 | $BB tr -d '\r\n' \
        | $BB sed -e 's/^[A-Za-z0-9_.]* \{1,\}= //' -e t -e 's/^[^=]*=//'
}

# mset KEY VALUE — never logs the value (it may be a password). The old value is noted for undo_all.
mset() {
    if [ "$ROLLBACK" = "1" ]; then
        case "$1" in "$CHAIN".*) ;; *)
            _ov=$(mraw "$1")
            [ "$_ov" = "$2" ] || CHANGED=1
            printf '%s\t%s\n' "$1" "$_ov" >> "$UNDO" ;;
        esac
    fi
    _o=$(mib set "$1" "$2" 2>&1); _rc=$?
    # the reply repeats the value, and a WiFi may be called "Failsafe"
    case "$_o" in *"=$2"*) _o="${_o%%"=$2"*}${_o#*"=$2"}" ;; esac
    if [ "$_rc" -ne 0 ] || printf '%s' "$_o" | $BB grep -qi 'fail\|out of range'; then
        log "mib set $1 FAILED (rc=$_rc)"
        return 1
    fi
    log "mib set $1 ok"
    return 0
}
mset_or_fail() {
    mset "$1" "$2" || fail "The device rejected '$1'."
}

dhcp_set_mode_mibs() { # same contract as lme.cgi's helper of the same name
    mset_or_fail DHCP_MODE "$1"
    if [ "$1" = "2" ]; then mset_or_fail LAN_DHCP 1; else mset_or_fail LAN_DHCP 0; fi
}

band_vars() { # band -> T REP_EN REP_SSID BN
    case "$1" in
        5) T=WLAN_MBSSIB_TBL;  REP_EN=REPEATER_ENABLED1; REP_SSID=REPEATER_SSID1; BN=5g ;;
        *) T=WLAN1_MBSSIB_TBL; REP_EN=REPEATER_ENABLED2; REP_SSID=REPEATER_SSID2; BN=2g ;;
    esac
}

enc_for_sec() { # open|wpa2|wpa2wpa3|wpa3 -> MIB encrypt code
    case "$1" in
        open) echo 0 ;; wpa2) echo 4 ;; wpa2wpa3) echo 20 ;; wpa3) echo 16 ;; *) echo 4 ;;
    esac
}

# set_pmf PREFIX ENC — store the protected-management-frames values the way the
# vendor's own WiFi form code does (fmwlan.c): WPA3-only 2 (required) and
# SHA256 1, WPA2/WPA3 mixed 1 (optional) and SHA256 1, anything else 0 and 0.
# PREFIX is e.g. WLAN_MBSSIB_TBL.0. SHA256 is written only where the key exists
# (it sits in the same WLAN_11W block of the vendor struct as dotIEEE80211W).
set_pmf() {
    case "$2" in
        16) _pmf=2; _sha=1 ;;
        20) _pmf=1; _sha=1 ;;
        *)  _pmf=0; _sha=0 ;;
    esac
    mset_or_fail "$1.dotIEEE80211W" "$_pmf"
    if mib get "$1.sha256" 2>/dev/null | $BB grep -q '='; then
        mset_or_fail "$1.sha256" "$_sha"
    else
        log "no $1.sha256 on this firmware: left alone"
    fi
}

# ── helpers shared with wan-profile.cgi (kept in step with it) ───────────────
helper_ready() {
    [ -f "$WANAPPLY" ] || return 1
    [ -x "$WANAPPLY" ] || chmod +x "$WANAPPLY" 2>/dev/null
    [ -x "$WANAPPLY" ] || return 1
    "$WANAPPLY" check >/dev/null 2>&1
}

# restartWAN() flushes iptables/ebtables/nat; put back what the rest of
# lmepisowifi owns (same calls as wan-profile.cgi's reassert_rules)
reassert_rules() {
    log "reassert rules"
    iptables -D INPUT ! -i br0 -p tcp --dport 80 -j DROP 2>/dev/null
    iptables -I INPUT ! -i br0 -p tcp --dport 80 -j DROP 2>/dev/null
    [ -f /lmepisowifi/www2/sh/ipacl.sh ] && sh /lmepisowifi/www2/sh/ipacl.sh apply_all
    [ -f /lmepisowifi/www2/sh/domainblk.sh ] && ( . /lmepisowifi/www2/sh/domainblk.sh --lib; apply_all )
    if [ -f /tmp/hotspot_watchdog.pid ] && [ -f /lmepisowifi/lmehspt.sh ]; then
        ( LMEHSPT_LIB_ONLY=1; . /lmepisowifi/lmehspt.sh --lib
          setup_firewall; restore_fw_sessions; setup_whitelist )
    fi
}

next_wan_mac() { # vc -> 12 hex digits (no colons)
    _vc=$1; _hex=
    for _key in ELAN_MAC_ADDR HW_NIC0_ADDR HW_ELAN_MAC_ADDR; do
        _cand=$(mib get "$_key" 2>/dev/null | $BB head -1 | $BB sed 's/^[^=]*=[[:space:]]*//' | $BB tr -d ' \t\r\n:-' | $BB tr 'a-f' 'A-F')
        if [ "${#_cand}" -eq 12 ]; then _hex=$_cand; break; fi
    done
    if [ "${#_hex}" -ne 12 ]; then
        _cand=$(cat /sys/class/net/br0/address 2>/dev/null || cat /sys/class/net/eth0/address 2>/dev/null || true)
        _cand=$(printf '%s' "$_cand" | $BB tr -d ' \t\r\n:-' | $BB tr 'a-f' 'A-F')
        [ "${#_cand}" -eq 12 ] && _hex=$_cand
    fi
    if [ "${#_hex}" -ne 12 ]; then printf '000000000000'; return; fi
    _hi=$(printf '%s' "$_hex" | $BB cut -c1-6)
    _lo=$(printf '%s' "$_hex" | $BB cut -c7-12)
    _n=$(printf '%d' "0x$_lo" 2>/dev/null) || _n=0
    _n=$((_n + WAN_MAC_BASE + _vc))
    printf '%s%06X' "$_hi" $((_n & 0xffffff))
}

atm_total() {
    _t=$(mib get "$CHAIN" 2>/dev/null | $BB tr -d '\r' | $BB grep -c '^ATM_VC_TBL\.[0-9][0-9]*:')
    case "$_t" in ''|*[!0-9]*) _t=0 ;; esac
    printf '%s' "$_t"
}

wl_helper_ok() {
    [ -f "$WLANAPPLY" ] || return 1
    [ -x "$WLANAPPLY" ] || chmod +x "$WLANAPPLY" 2>/dev/null
    [ -x "$WLANAPPLY" ] && "$WLANAPPLY" check >/dev/null 2>&1
}

# wl_restart BAND IDX — IDX: all | 5 (vxd). Falls back to one stock restart at the end.
wl_restart() {
    band_vars "$1"
    if wl_helper_ok && "$WLANAPPLY" restart "$BN" "$2" >> "$LOG" 2>&1; then
        log "wlanapply restart $BN $2 ok"
    else
        log "wlanapply restart $BN $2 unavailable/failed -> will use wlan_apply restart"
        WL_FALLBACK=1
    fi
}

# ── 1. preflight ──────────────────────────────────────────────────────────────
preflight() {
    for _k in LAN_IP_ADDR LAN_SUBNET DHCP_MODE LAN_DHCP; do need_key "$_k"; done
    if [ "$MODE" = "router" ]; then
        for _k in LAN_DHCP_POOL_START LAN_DHCP_POOL_END DHCP_SUBNET_MASK LAN_DHCP_GATEWAY \
                  LAN_DHCP_LEASE LAN_DHCP_DNS_OPT DHCPS_DNS1 DHCPS_DNS2; do need_key "$_k"; done
    fi
    if [ "$MODE" != "extender" ]; then
        for _k in PON_MODE WAN_PHY_PORT PON_MODE_AUTO_CHECK_ENABLE; do need_key "$_k"; done
    fi
    for _b in 24 5; do
        band_vars "$_b"
        if [ "$(jg lock$_b)" = "1" ]; then continue; fi
        for _f in ssid wlanDisabled wlanMode encrypt wpaPSK dotIEEE80211W; do need_key "$T.0.$_f"; done
    done
    if [ "$MODE" = "extender" ]; then
        band_vars "$UB"
        for _f in ssid wlanDisabled encrypt wpaPSK dotIEEE80211W; do need_key "$T.5.$_f"; done
        need_key "$REP_EN"; need_key "$REP_SSID"
        # The uplink's own radio has to be an access point that is (or will be) on.
        if [ "$(jg lock$UB)" = "1" ]; then
            [ "$(mget "$T.0.wlanDisabled")" = "0" ] || \
                fail "The WiFi on that band is off and is managed elsewhere (coin slot), so it can't be used as the uplink."
            [ "$(mget "$T.0.wlanMode")" != "1" ] || \
                fail "The WiFi on that band is in client mode already; choose the other band."
        fi
    fi
}

# ── 2. backup ─────────────────────────────────────────────────────────────────
backup_cfg() {
    [ -f "$CFG" ] || { note "No $CFG to back up."; return 0; }
    _av=$($BB df -k "$(busybox dirname "$CFG")" 2>/dev/null | $BB awk 'NR==2 {print $4+0}')
    _sz=$($BB wc -c < "$CFG" 2>/dev/null | $BB tr -d ' ')
    if [ $(( ${_av:-0} * 1024 - ${_sz:-0} )) -gt 1048576 ] && cp "$CFG" "$BAK" 2>/dev/null; then
        log "backup -> $BAK"
        # PON mode and WAN port are in the other file
        rm -f "$HS_CFG.quicksetup.bak"
        if [ "$MODE" != "extender" ] && [ -f "$HS_CFG" ]; then
            cp "$HS_CFG" "$HS_CFG.quicksetup.bak" 2>/dev/null && log "backup -> $HS_CFG.quicksetup.bak"
        fi
    else
        note "Not enough free space to keep a backup of the previous configuration."
    fi
}

# ── 3. WAN ────────────────────────────────────────────────────────────────────
# Works out the PON-mode / RJ45-port MIB values exactly the way lme.cgi's
# system_settings does, writes the ones that differ, and sets AUTO_REBOOT.
apply_upstream() {
    CUR_AUTO=$(mget PON_MODE_AUTO_CHECK_ENABLE); [ -z "$CUR_AUTO" ] && CUR_AUTO=1
    CUR_PMODE=$(mget PON_MODE);                  [ -z "$CUR_PMODE" ] && CUR_PMODE=1
    CUR_PORT=$(mget WAN_PHY_PORT);               [ -z "$CUR_PORT" ] && CUR_PORT=5
    UP_TYPE=$(jg up_type)
    if [ "$UP_TYPE" = "rj45" ]; then
        NEW_AUTO=0; NEW_PMODE=0; NEW_PORT=$(jg up_port)
    else
        UP_PON=$(jg up_pon)
        if [ "$UP_PON" = "auto" ]; then
            NEW_AUTO=1
            # the firmware detects only when it starts as GPON or EPON, not from Ethernet (0) or Fiber Ethernet (3)
            case "$CUR_PMODE" in 1|2) NEW_PMODE=$CUR_PMODE; NEW_PORT=$CUR_PORT ;; *) NEW_PMODE=1; NEW_PORT=5 ;; esac
        else
            NEW_AUTO=0; NEW_PMODE=$UP_PON; NEW_PORT=5
        fi
    fi
    UP_CHANGED=0
    if [ "$NEW_AUTO" != "$CUR_AUTO" ]; then
        mset_or_fail PON_MODE_AUTO_CHECK_ENABLE "$NEW_AUTO"
        # Only turning auto-detect ON needs a reboot. Turning it OFF alone leaves
        # the live mode/port untouched (a real mode/port change is caught below).
        [ "$NEW_AUTO" = "1" ] && UP_CHANGED=1
    fi
    if [ "$NEW_PMODE" != "$CUR_PMODE" ]; then mset_or_fail PON_MODE "$NEW_PMODE"; UP_CHANGED=1; fi
    if [ "$NEW_PORT" != "$CUR_PORT" ]; then mset_or_fail WAN_PHY_PORT "$NEW_PORT"; UP_CHANGED=1; fi
    # the LAN port that became the WAN uplink can't also be bound to a bridge WAN
    WAN_PORT_BIT=0
    [ "$NEW_PMODE" = "0" ] && WAN_PORT_BIT=$((1 << NEW_PORT))
    if [ "$UP_CHANGED" = "1" ]; then
        AUTO_REBOOT=1
        log "upstream changed: auto $CUR_AUTO->$NEW_AUTO mode $CUR_PMODE->$NEW_PMODE port $CUR_PORT->$NEW_PORT (reboot)"
    fi
}

acquire_wan_lock() {
    _w=0
    while ! mkdir "$WAN_LOCK" 2>/dev/null; do
        _w=$((_w + 1))
        # left by a page or a job that was killed
        _la=$($BB stat -c %Y "$WAN_LOCK" 2>/dev/null)
        case "$_la" in ''|*[!0-9]*) ;; *)
            if [ $(( $(date +%s) - _la )) -gt "$WAN_LOCK_MAXAGE" ]; then rmdir "$WAN_LOCK" 2>/dev/null; log "removed an old WAN lock"; continue; fi ;; esac
        [ "$_w" -gt 20 ] && fail "Another WAN change is in progress. Try again in a moment."
        $BB sleep 1
    done
    HAVE_WAN_LOCK=1
}

# wan_problem — the live start or stop did not work: the settings are saved, so a reboot gets the connection going
wan_problem() {
    [ "$REBOOT_NEEDED" = "1" ] && return
    REBOOT_NEEDED=1
    note "The new WAN connection is saved, but it could not be started right away. Reboot the device to start it."
}

wan_delete_old() { # removes every row but the new one, which then is row 0. Nothing is committed here.
    _i=$((WAN_OLD - 1))
    while [ "$_i" -ge 0 ]; do
        if [ "$AUTO_REBOOT" != "1" ] && [ "$WAN_HELPER" = "1" ]; then
            _ix=$(mget "$CHAIN.$_i.ifIndex")
            if [ -n "$_ix" ]; then
                "$WANAPPLY" stop "$_i" --expect-ifindex "$_ix" >> "$WAN_LOG" 2>&1 || log "wanapply stop $_i failed"
            fi
        fi
        if ! mib del "$CHAIN.$_i" >> "$LOG" 2>&1; then
            ROLLBACK=0       # rows are gone from the memory already; the saved configuration is still the old one
            fail "Could not remove the old WAN profile $_i. Reboot the device now: that brings the previous settings back."
        fi
        _i=$((_i - 1))
    done
    log "removed $WAN_OLD old WAN profile(s)"
}

wan_set() { # key value
    mset "$CHAIN.$NEW_IDX.$1" "$2" && return 0
    if [ "$WAN_LATE" = "1" ]; then
        ROLLBACK=0
        fail "The device rejected the WAN setting '$1'. Reboot the device now: that brings the previous settings back."
    fi
    fail "The device rejected the WAN setting '$1'."
}

# wan_build VC — add one WAN profile row and write every field of it. Nothing
# is committed here. The old rows are still there at this point (wan_replace).
wan_build() {
    WT=$(jg wan_type)
    case "$WT" in
        pppoe)  CM=2; PPP=0 ;;
        bridge) CM=0; PPP=$DUMMY_PPP ;;
        *)      CM=1; PPP=$DUMMY_PPP ;;
    esac
    VC=$1
    IFINDEX=$(( (MEDIA_ETH << 16) | (PPP << 8) | VC ))
    MAC=$(next_wan_mac "$VC")
    case "$MAC" in ''|000000000000|900000000000)
        fail "Could not derive a WAN MAC address from ELAN_MAC_ADDR." ;; esac

    ADD_OUT=$(mib add "$CHAIN" 2>/dev/null)
    NEW_NUM=$(printf '%s' "$ADD_OUT" | $BB grep 'NUM=' | $BB awk -F= '{print $2}' | $BB tr -d ' \r\n')
    case "$NEW_NUM" in ''|*[!0-9]*)
        [ "$WAN_LATE" = "0" ] && return 1      # no spare row: the table is full
        ROLLBACK=0
        fail "Could not add a WAN profile. Reboot the device now: that brings the previous settings back." ;; esac
    NEW_IDX=$((NEW_NUM - 1))

    if [ "$CM" = "2" ]; then MTU=1492; else MTU=1500; fi
    if [ "$CM" = "0" ]; then NAPT=0; DGW=0; BTYPE=0; else NAPT=1; DGW=1; BTYPE=2; fi
    VLAN=$(jg wan_vlan); [ "$VLAN" = "1" ] || VLAN=0
    ITFG=0
    if [ "$MODE" = "ap" ]; then
        ITFG=$(jg wan_bind); case "$ITFG" in ''|*[!0-9]*) ITFG=0 ;; esac
        ITFG=$(( ITFG & 16383 & ~WAN_PORT_BIT & ~$(rp_bits) ))
    fi

    wan_set ifIndex       "$IFINDEX"
    wan_set MacAddr       "$MAC"
    wan_set ChannelMode   "$CM"
    wan_set ChannelStatus 1
    wan_set NAPT          "$NAPT"
    wan_set MTU           "$MTU"
    wan_set DefaultGW     "$DGW"
    wan_set vlan          "$VLAN"
    if [ "$VLAN" = "1" ]; then
        wan_set vid   "$(jg wan_vid)"
        wan_set vprio "$(jg wan_vprio)"
    fi
    wan_set applicationtype 2        # INTERNET
    wan_set WanName       wan0
    wan_set itfGroup      "$ITFG"
    wan_set IpProtocol    1
    wan_set BridgeType    "$BTYPE"

    case "$WT" in
        dhcp)
            wan_set ChannelAddrType 1
            wan_set DNSMode 1
            wan_set LocalIPAddr 0.0.0.0
            wan_set RemoteIPAddr 0.0.0.0
            wan_set SubnetMask 0.0.0.0
            ;;
        static)
            wan_set ChannelAddrType 0
            wan_set LocalIPAddr  "$(jg wan_ip)"
            wan_set RemoteIPAddr "$(jg wan_gw)"
            wan_set SubnetMask   "$(jg wan_mask)"
            _d=$(jg wan_dns1); [ -n "$_d" ] && wan_set DNSV4IPAddr1 "$_d"
            _d=$(jg wan_dns2); [ -n "$_d" ] && wan_set DNSV4IPAddr2 "$_d"
            wan_set DNSMode 0
            ;;
        pppoe)
            wan_set DNSMode 1
            wan_set pppUser "$(jg wan_user)"
            _p=$(jg wan_pass); [ -n "$_p" ] && wan_set pppPasswd "$_p"
            ;;
        bridge)
            wan_set ChannelAddrType 0
            wan_set DNSMode 0
            ;;
    esac
    return 0
}

# wan_prepare — write the whole new WAN profile into a new row behind the old ones. A field that the device rejects then stops the job
# while the old connections are still running and nothing has been saved.
wan_prepare() {
    WAN_OLD=$(atm_total)
    WAN_LATE=0
    if wan_build 0; then
        log "new WAN profile written as row $NEW_IDX, type=$WT ifindex=$IFINDEX itfGroup=$ITFG"
    else
        WAN_LATE=1           # all rows are used: the old ones have to go first
        log "the WAN table is full: the new profile is written after the old ones are removed"
    fi
}

# wan_replace — the new row takes the place of the old ones. The commit comes after it, once for everything: whenever the power goes
# off, the saved configuration has either the old connections or the new one.
wan_replace() {
    if [ "$WAN_LATE" = "0" ]; then
        # deleting starts at the last old row; the new one moves up to 0
        wan_delete_old
    else
        wan_delete_old
        wan_build 0
    fi
    NEW_IDX=""
    WAN_REPLACED=1
}

# rp_list — interfaces that are used as a WAN on WAN > DHCP Client
rp_list() {
    { if [ -r "$RP_LIB" ]; then ( . "$RP_LIB"; rp_registry_list ) 2>/dev/null; else cat /tmp/repurpose_active 2>/dev/null; fi; } | $BB grep -E '^[a-z0-9._-]+$'
}
rp_bits() { # their bits in itfGroup: they must not be bridged to the WAN as well
    _rb=0
    for _ri in $(rp_list); do
        case "$_ri" in
            eth0.2.0) _rb=$((_rb | 1)) ;; eth0.3.0) _rb=$((_rb | 2)) ;; eth0.4.0) _rb=$((_rb | 4)) ;; eth0.5.0) _rb=$((_rb | 8)) ;;
            wlan0) _rb=$((_rb | 16)) ;; wlan1) _rb=$((_rb | 512)) ;;
        esac
    done
    echo "$_rb"
}

# ── 4. WiFi ───────────────────────────────────────────────────────────────────
write_ap_band() { # band
    band_vars "$1"; _p="w$1"
    if [ "$(jg lock$1)" = "1" ]; then
        note "The $( [ "$1" = 5 ] && echo '5 GHz' || echo '2.4 GHz' ) WiFi was left as it is ($([ "$(jg why$1)" = wan ] && echo 'it is used as a WAN' || echo 'a coin-slot NodeMCU is synced to it'))."
        return 0
    fi
    # a band on which nothing changes is not restarted: its customers stay connected
    CHANGED=0
    write_ap_main "$1"
    [ "$CHANGED" = "1" ] || { [ "$MODE" = "extender" ] && [ "$1" = "$UB" ]; } && TOUCHED="$TOUCHED $1"
    # merged names: the partner on the other band gets the same, unless it is that band's main WiFi, which has its own page here
    _mi=$(jg "mpart$1")
    [ "$(jg ${_p}_on)" = "1" ] && [ "$(jg ${_p}_sec)" != "keep" ] || _mi=""
    case "$_mi" in [1-4])
        if [ "$1" = 5 ]; then _mt=WLAN1_MBSSIB_TBL; else _mt=WLAN_MBSSIB_TBL; fi
        CHANGED=0
        write_ap_cred "$_mt.$_mi" "$_enc"
        [ "$CHANGED" = "1" ] && PARTNERS="$PARTNERS $([ "$1" = 5 ] && echo 24 || echo 5):$_mi" ;;
    esac
    return 0
}
write_ap_main() { # band
    if [ "$(jg ${_p}_on)" != "1" ]; then
        mset_or_fail "$T.0.wlanDisabled" 1
        return 0
    fi
    mset_or_fail "$T.0.wlanDisabled" 0
    [ "$(jg ${_p}_sec)" = "keep" ] && return 0       # RADIUS, WEP or WPA: name, security and password stay
    _enc=$(enc_for_sec "$(jg ${_p}_sec)")
    # quick setup configures an access point: leave client mode, but don't
    # disturb AP+WDS or other AP flavours
    [ "$(mget "$T.0.wlanMode")" = "1" ] && mset_or_fail "$T.0.wlanMode" 0
    write_ap_cred "$T.0" "$_enc"
}
write_ap_cred() { # PREFIX ENC, reads w<band>_ssid and w<band>_pass
    mset_or_fail "$1.ssid" "$(jg ${_p}_ssid)"
    mset_or_fail "$1.encrypt" "$2"
    if [ "$2" != "0" ]; then
        _pw=$(jg ${_p}_pass)
        mset_or_fail "$1.wpaAuth" 2
        mset_or_fail "$1.enable1X" 0
        mset_or_fail "$1.unicastCipher" 0
        mset_or_fail "$1.wpa2UnicastCipher" 2
        mset_or_fail "$1.wpaPSK" "$_pw"
        mset_or_fail "$1.wscPsk" "$_pw"
    fi
    set_pmf "$1" "$2"
}

# repeater_off — switch off every repeater connection that this setup does not use. One that stays on keeps the router in the other
# network (two DHCP servers, or a loop when a cable goes there too). The vendor's mode page does the same. One that is used as a WAN stays.
repeater_off() {
    for _b in 24 5; do
        [ "$MODE" = "extender" ] && [ "$_b" = "$UB" ] && continue
        band_vars "$_b"
        if [ "$_b" = 5 ]; then _vx=wlan0-vxd; else _vx=wlan1-vxd; fi
        rp_list | $BB grep -qx "$_vx" && continue
        [ "$(mget "$REP_EN")" = "1" ] || [ "$(mget "$T.5.wlanDisabled")" = "0" ] || continue
        mset "$REP_EN" 0
        mset "$T.5.wlanDisabled" 1
        VXD_OFF="$VXD_OFF $_b"
        note "The repeater connection on $( [ "$_b" = 5 ] && echo '5 GHz' || echo '2.4 GHz' ) was switched off."
    done
}

# extender: point the band's repeater/VXD interface (idx 5) at the upstream network
write_vxd() {
    band_vars "$UB"
    _enc=$(jg up_enc)
    _ssid=$(jg up_ssid)
    mset_or_fail "$T.5.wlanDisabled" 0
    mset_or_fail "$REP_EN" 1
    mset_or_fail "$REP_SSID" "$_ssid"
    mset_or_fail "$T.5.ssid" "$_ssid"
    mset_or_fail "$T.5.encrypt" "$_enc"
    # a stale BSSID pin would keep it from joining; clear it where the patched SDK has the key
    _lk=$(mget "$T.5.LME_BSSID_LOCKING" | $BB tr 'A-F' 'a-f')
    case "$_lk" in ''|*[!0-9a-f]*) ;; *) [ "${#_lk}" -eq 12 ] && mset "$T.5.LME_BSSID_LOCKING" 000000000000 ;; esac
    if [ "$_enc" != "0" ]; then
        _pw=$(jg up_pass)
        mset_or_fail "$T.5.wpaAuth" 2
        mset_or_fail "$T.5.enable1X" 0
        mset_or_fail "$T.5.unicastCipher" "$(jg up_uc)"
        mset_or_fail "$T.5.wpa2UnicastCipher" "$(jg up_u2c)"
        mset_or_fail "$T.5.wpaPSK" "$_pw"
        mset_or_fail "$T.5.wscPsk" "$_pw"
    else
        mset_or_fail "$T.5.wpaPSK" ""
        mset_or_fail "$T.5.wscPsk" ""
    fi
    set_pmf "$T.5" "$_enc"
}

# ── 5. LAN ────────────────────────────────────────────────────────────────────
# lan_range — with the DHCP server off, its range still has to fit the address: whoever switches it on later gets a range that works
lan_range() {
    _lr=$($BB awk -v ip="$1" -v mask="$2" -v ps="$(mget LAN_DHCP_POOL_START)" -v pe="$(mget LAN_DHCP_POOL_END)" '
        function n(s,  a) { return split(s, a, ".") == 4 ? ((a[1] * 256 + a[2]) * 256 + a[3]) * 256 + a[4] : -1 }
        function t(x) { return int(x / 16777216) "." int(x / 65536) % 256 "." int(x / 256) % 256 "." x % 256 }
        BEGIN {
            x = n(ip); size = 4294967296 - n(mask); net = x - x % size; last = net + size - 2; s = n(ps); e = n(pe)
            if (!(s > net && e <= last && s <= e)) { if (size >= 256) { s = net + 100; e = net + 200 } else { s = net + 1; e = last } }
            if (x >= s && x <= e) { if (x - s > e - x) e = x - 1; else s = x + 1 }
            print t(s), t(e)
        }')
    mset LAN_DHCP_POOL_START "${_lr%% *}"
    mset LAN_DHCP_POOL_END   "${_lr##* }"
    mset DHCP_SUBNET_MASK    "$2"
    mset LAN_DHCP_GATEWAY    "$1"
}

write_lan() {
    LAN_STATIC=1
    if [ "$MODE" = "router" ]; then
        mset_or_fail LAN_IP_ADDR "$(jg lan_ip)"
        mset_or_fail LAN_SUBNET  "$(jg lan_mask)"
        NEW_IP=$(jg lan_ip)
        if [ "$(jg dhcp_on)" = "1" ]; then
            dhcp_set_mode_mibs 2
            mset_or_fail LAN_DHCP_POOL_START "$(jg dhcp_start)"
            mset_or_fail LAN_DHCP_POOL_END   "$(jg dhcp_end)"
            mset_or_fail DHCP_SUBNET_MASK    "$(jg lan_mask)"
            mset_or_fail LAN_DHCP_GATEWAY    "$(jg lan_ip)"
            mset_or_fail LAN_DHCP_LEASE      "$(jg dhcp_lease)"
            if [ "$(jg dhcp_dns_opt)" = "1" ]; then
                mset_or_fail LAN_DHCP_DNS_OPT 1
                mset_or_fail DHCPS_DNS1 "$(jg dhcp_dns1)"
                mset_or_fail DHCPS_DNS2 "$(jg dhcp_dns2)"
            else
                mset_or_fail LAN_DHCP_DNS_OPT 0
            fi
        else
            dhcp_set_mode_mibs 0
            lan_range "$(jg lan_ip)" "$(jg lan_mask)"
        fi
        STATIC_GW=""; STATIC_DNS1=""; STATIC_DNS2=""
    elif [ "$(jg lan_mode)" = "client" ]; then
        LAN_STATIC=0
        dhcp_set_mode_mibs 3
        # br0 takes this address while no DHCP server answers. The old one is often the main router's (192.168.1.1).
        if [ -n "$(jg lan_ip)" ]; then
            mset_or_fail LAN_IP_ADDR "$(jg lan_ip)"
            mset_or_fail LAN_SUBNET  "$(jg lan_mask)"
            lan_range "$(jg lan_ip)" "$(jg lan_mask)"
        fi
        NEW_IP=""
    else
        mset_or_fail LAN_IP_ADDR "$(jg lan_ip)"
        mset_or_fail LAN_SUBNET  "$(jg lan_mask)"
        dhcp_set_mode_mibs 0
        lan_range "$(jg lan_ip)" "$(jg lan_mask)"
        NEW_IP=$(jg lan_ip)
        STATIC_GW=$(jg lan_gw); STATIC_DNS1=$(jg lan_dns1); STATIC_DNS2=$(jg lan_dns2)
    fi
}

# Persist (or forget) the static gateway/DNS that br0static.sh re-applies at boot.
write_static_env() {
    # the old gateway and DNS servers go now, not only at the next start
    if [ -f "$STATIC_ENV" ] && [ -f "$BR0STATIC" ]; then sh "$BR0STATIC" clear >> "$LOG" 2>&1; fi
    if [ "$LAN_STATIC" = "1" ] && [ "$MODE" != "router" ] && \
       { [ -n "$STATIC_GW" ] || [ -n "$STATIC_DNS1" ] || [ -n "$STATIC_DNS2" ]; }; then
        mkdir -p "$(busybox dirname "$STATIC_ENV")" 2>/dev/null
        {
            if [ -n "$STATIC_GW" ];   then printf 'GW=%s\n'   "$STATIC_GW"; fi
            if [ -n "$STATIC_DNS1" ]; then printf 'DNS1=%s\n' "$STATIC_DNS1"; fi
            if [ -n "$STATIC_DNS2" ]; then printf 'DNS2=%s\n' "$STATIC_DNS2"; fi
        } > "$STATIC_ENV.tmp"
        if mv "$STATIC_ENV.tmp" "$STATIC_ENV"; then
            log "static gateway/DNS saved"
        else
            note "Could not save the gateway/DNS, so they won't survive a reboot."
        fi
    else
        rm -f "$STATIC_ENV"
    fi
}

# ── 6. live apply ─────────────────────────────────────────────────────────────
apply_live() {
    # Not the router of the network any more: the DHCP server stops and the address changes before the WAN or the WiFi connects
    # this device to the network of the other router.
    if [ "$MODE" != "router" ]; then
        MSG="Applying the LAN settings"; write_state running
        sh "$DHCP_CONTROL" stop >> "$LOG" 2>&1
        ifconfig br0 "$(mget LAN_IP_ADDR)" netmask "$(mget LAN_SUBNET)" mtu 1500 >> "$LOG" 2>&1
    fi
    if [ "$WAN_REPLACED" = "1" ]; then
        MSG="Starting the new WAN connection"; write_state running
        if [ "$WAN_HELPER" = "1" ]; then
            date +%s > "$WAN_APPLYING"
            "$WANAPPLY" start 0 >> "$WAN_LOG" 2>&1
            _rc=$?
            log "wanapply start 0 rc=$_rc"
            [ "$_rc" = 0 ] || wan_problem
            reassert_rules >> "$LOG" 2>&1
            rm -f "$WAN_APPLYING"
        else
            REBOOT_NEEDED=1
            note "Live WAN apply isn't available on this firmware, so the new WAN profile starts after a reboot."
        fi
    fi

    MSG="Restarting WiFi"; write_state running
    for _b in $TOUCHED; do wl_restart "$_b" all; done
    for _b in $PARTNERS; do
        case " $TOUCHED " in *" ${_b%:*} "*) ;; *) wl_restart "${_b%:*}" "${_b#*:}" ;; esac
    done
    for _b in $VXD_OFF; do wl_restart "$_b" 5; done
    if [ "$MODE" = "extender" ]; then
        wl_restart "$UB" 5
        sysconf multi_ap_agent_restart >> "$LOG" 2>&1
    fi
    [ "$WL_FALLBACK" = "1" ] && wlan_apply restart >> "$LOG" 2>&1

    MSG="Applying the LAN settings"; write_state running
    if [ "$LAN_STATIC" = "1" ]; then
        ifconfig br0 "$NEW_IP" netmask "$(jg lan_mask)" mtu 1500 >> "$LOG" 2>&1
    fi
    sh "$DHCP_CONTROL" restart >> "$LOG" 2>&1 || note "The DHCP service reported a problem while restarting; check LAN > DHCP."
    if [ -f "$STATIC_ENV" ] && [ -f "$BR0STATIC" ]; then sh "$BR0STATIC" apply >> "$LOG" 2>&1; fi
}

# ── main ──────────────────────────────────────────────────────────────────────
run() {
    [ -f "$JOB" ] || { echo "no job file" >&2; exit 2; }
    mkdir "$LOCKD" 2>/dev/null || { echo "already running" >&2; exit 3; }
    date +%s > "$LOCKD/ts"
    trap cleanup EXIT
    : > "$NOTES"; : > "$LOG"
    rm -f "$STATE"

    MODE=$(jg mode)
    case "$MODE" in router|ap|extender) ;; *) fail "Unknown setup mode." ;; esac
    UB=$(jg up_band)
    AUTO_REBOOT=0
    WAN_HELPER=0
    TOTAL=4
    [ "$MODE" != "extender" ] && [ "$(jg wan_action)" = "replace" ] && TOTAL=5

    progress "Checking the settings"
    preflight

    progress "Backing up the current configuration"
    backup_cfg

    # Everything is written to the memory first and saved with one commit at the end. If the device rejects a value, fail() writes the
    # old ones back.
    [ "$MODE" != "extender" ] && [ "$(jg wan_action)" = "replace" ] && acquire_wan_lock
    progress "Saving the settings"
    ( umask 077; : > "$UNDO" )
    # the backup of the repeater switches a repeater on and off by itself: not while (nor after) this changes both of them
    if $BB grep -q '^RB_ON=1' /lmepisowifi/repeater_backup.env 2>/dev/null; then
        sh /lmepisowifi/www2/sh/repeater_backup.sh stop >> "$LOG" 2>&1
        $BB sed -i 's/^RB_ON=1/RB_ON=0/' /lmepisowifi/repeater_backup.env
        note "The 2.4 GHz backup of the repeater was switched off. Switch it on again in WLAN > WiFi Basic if you still want it."
    fi
    ROLLBACK=1
    [ "$MODE" != "extender" ] && apply_upstream
    [ "$HAVE_WAN_LOCK" = "1" ] && wan_prepare
    write_ap_band 24
    write_ap_band 5
    [ "$MODE" = "extender" ] && write_vxd
    repeater_off
    write_lan

    if [ "$HAVE_WAN_LOCK" = "1" ]; then
        progress "Replacing the WAN connection"
        [ "$AUTO_REBOOT" = "1" ] || { helper_ready && WAN_HELPER=1; }
        wan_replace
    elif [ "$MODE" != "extender" ]; then
        log "keeping the existing WAN profiles"
    fi
    ROLLBACK=0
    mib commit >> "$LOG" 2>&1 || fail "Could not save the configuration. Reboot the device now: that brings the previous settings back."
    write_static_env
    busybox sync 2>/dev/null

    progress "Applying"
    if [ "$AUTO_REBOOT" = "1" ]; then
        MSG="Rebooting to switch the WAN upstream"
        REBOOTING=1
        write_state done
        log "rebooting"
        ( sleep 3; [ -f /lmepisowifi/www2/sh/data_flush_reboot.sh ] && sh /lmepisowifi/www2/sh/data_flush_reboot.sh; busybox sync 2>/dev/null; reboot ) >/dev/null 2>&1 </dev/null &
        trap - EXIT
        cleanup
        exit 0
    fi
    apply_live
    MSG="Done"
    write_state done
    log "done"
    exit 0
}

case "$1" in
    run) run ;;
    *)   echo "Usage: $0 run" >&2; exit 1 ;;
esac
