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


BB="busybox"
SESSION_FILE="/tmp/active_sessions.txt"
USERS_FILE="/lmepisowifi/hotspot_data/users.txt"
COIN_BANK_FILE="/lmepisowifi/hotspot_data/coin_bank.txt"
# See lmehspt.sh's AUTO_PAUSED_FILE comment — read-only here, used below to
# scope auto_resume to sessions the system itself paused.
AUTO_PAUSED_FILE="/lmepisowifi/hotspot_data/auto_paused.txt"
HOTSPOT_BR="br1"

# Live-updatable toggles (MAC_RANDOMIZATION_FIX among them) written by
# lmehspt.sh / hotspot.cgi — same cache coin.sh/coin_result.sh already use.
[ -f /tmp/coin_config.env ] && . /tmp/coin_config.env
# MAC-randomization session-continuity fix (cookie-based device fingerprint)
[ -f /lmepisowifi/hotspot/macfix.sh ] && . /lmepisowifi/hotspot/macfix.sh
# WiFi Rates expiry/validity bucket tracking - see ratevalidity.sh.
[ -f /lmepisowifi/hotspot/ratevalidity.sh ] && . /lmepisowifi/hotspot/ratevalidity.sh
# Free WiFi claim eligibility - see freewifi.sh.
[ -f /lmepisowifi/hotspot/freewifi.sh ] && . /lmepisowifi/hotspot/freewifi.sh

# ---- Data-based rates (spec DATA_RATES_SPEC.md 2.0, 2.1, 8.6; issue #24 T2) --------------------------------
# Gating (2.0 rule 2): with no data rate AND no row for this MAC in DATA_FILE or DATA_ACTIVE_FILE, DATA_JSON stays empty and every reply is
# byte-identical to the time-only one. In that case the code below forks nothing: shell builtins and two [ -f ] tests (A-17, poll cost).
# Read-only, no DATA_LOCK (2.0 rule 6): both files are replaced by tmp-and-mv, and every mode transition holds _lock, which is held here.
# Never reads iptables or tc (A-31): data_remaining is the meter's last stored value, at most one meter interval old.
DATA_FILE="${DATA_FILE:-/lmepisowifi/hotspot_data/data_balances.txt}"
DATA_ACTIVE_FILE="${DATA_ACTIVE_FILE:-/tmp/data_active.txt}"

# Same test as lmehspt.sh's _rates_have_peso: a rate list is "enabled" when at least one token has pesos > 0 (GOAL.md 2).
_st_rates_on() {
    local _rt _rp
    for _rt in $1; do
        _rp=${_rt%%:*}
        case "$_rp" in ''|*[!0-9.]*) continue ;; esac
        case "$_rp" in *[1-9]*) return 0 ;; esac
    done
    return 1
}

# Sets DATA_ON, TIME_ON, DATA_ANY and this MAC's rows DACT_ROW (DATA_ACTIVE_FILE: MAC CID UL DL REMAIN EXP DEADLINE START) and DROW
# (DATA_FILE: MAC REMAIN TOTAL LASTMODE). Call it with _lock held.
_st_data_prep() {
    DATA_ON=0; TIME_ON=0; DATA_ANY=0; DACT_ROW=""; DROW=""; _D_PEEKED=0
    D_REMAIN=0; D_TOTAL=0; D_USED=0; D_EXP=0; D_DL=0; D_LM=time
    DATA_JSON=""
    _st_rates_on "$DATA_RATES" && DATA_ON=1
    [ -f "$DATA_ACTIVE_FILE" ] && DACT_ROW=$($BB grep "^$CLIENT_MAC " "$DATA_ACTIVE_FILE" 2>/dev/null)
    [ -f "$DATA_FILE" ] && DROW=$($BB grep "^$CLIENT_MAC " "$DATA_FILE" 2>/dev/null)
    if [ "$DATA_ON" = 1 ] || [ -n "$DACT_ROW" ] || [ -n "$DROW" ]; then
        DATA_ANY=1
        _st_rates_on "$COIN_RATES" && TIME_ON=1
    fi
}

# This MAC's data numbers (bytes, integers, awk %.0f: 2.0 rule 3) into D_REMAIN D_TOTAL D_USED D_EXP D_DL D_LM. Running: REMAIN from the active
# row (A-31), TOTAL from DATA_FILE. Paused: both from DATA_FILE, net of the chunk that would forfeit now (rvd_peek, which writes nothing).
# Only called when the MAC has a data row. Idempotent.
_st_data_peek() {
    [ "$_D_PEEKED" = 1 ] && return 0
    _D_PEEKED=1
    local _r=0 _t=0 _f=0 _x _lm=time _up
    read -r _up _x < /proc/uptime; _up=${_up%%.*}
    RVD_EXP=0; RVD_DEADLINE_REL=0; RVD_FORFEITABLE=0
    type rvd_peek >/dev/null 2>&1 && rvd_peek "$CLIENT_MAC" "$_up"
    if [ -n "$DACT_ROW" ]; then
        read -r _x _x _x _x _r _x <<EOT
$DACT_ROW
EOT
        if [ -n "$DROW" ]; then
            read -r _x _x _t _lm <<EOT
$DROW
EOT
        else
            _t=$_r
        fi
    else
        read -r _x _r _t _lm <<EOT
$DROW
EOT
        _f="${RVD_FORFEITABLE:-0}"
    fi
    case "$_r" in ''|*[!0-9]*) _r=0 ;; esac
    case "$_t" in ''|*[!0-9]*) _t=$_r ;; esac
    case "$_f" in ''|*[!0-9]*) _f=0 ;; esac
    case "$_lm" in data|time) ;; *) _lm=time ;; esac
    D_LM=$_lm
    set -- $($BB awk -v r="$_r" -v t="$_t" -v f="$_f" -v e="${RVD_EXP:-0}" -v d="${RVD_DEADLINE_REL:-0}" 'BEGIN {
        r += 0; t += 0; f += 0; e += 0; d += 0
        r -= f; if (r < 0) r = 0
        t -= f; if (t < 0) t = 0; if (t < r) t = r
        if (e > r) e = r
        if (e < 0) e = 0
        if (d < 0) d = 0
        u = t - r; if (u < 0) u = 0
        printf "%.0f %.0f %.0f %.0f %.0f", r, t, u, e, d }')
    D_REMAIN=${1:-0}; D_TOTAL=${2:-0}; D_USED=${3:-0}; D_EXP=${4:-0}; D_DL=${5:-0}
}

# Usable data: the net remaining is > 0 (spec 2.1 definitions).
_st_data_usable() { case "$D_REMAIN" in ''|0) return 1 ;; esac; return 0; }

# Builds DATA_JSON, the one variable every reply appends just before its closing brace (8.6 rule 8). $1 = the reply shape:
#   time (a time session is live) | data (a data session is live) | paused | none (nothing running and nothing to resume).
# For paused, _T_USABLE (1 = the netted paused time balance is > 0) must be set by the caller. Empty when DATA_ANY is 0.
_st_data_json() {
    DATA_JSON=""
    [ "$DATA_ANY" = 1 ] || return 0
    local _tb=false _db=false _rm
    [ "$TIME_ON" = 1 ] && _tb=true
    [ "$DATA_ON" = 1 ] && _db=true
    DATA_JSON=",\"time_enabled\":$_tb,\"data_enabled\":$_db"
    [ -n "$DACT_ROW$DROW" ] && _st_data_peek
    case "$1" in
        time) DATA_JSON="$DATA_JSON,\"mode\":\"time\"" ;;
        data) DATA_JSON="$DATA_JSON,\"mode\":\"data\"" ;;
        paused)
            # Part 1, 1.2 rule 6: LASTMODE if usable, else the other mode if usable. A MAC without a data row resumes in time.
            _rm=$D_LM
            if [ "$_rm" = data ] && _st_data_usable; then :
            elif [ "$_rm" = time ] && [ "${_T_USABLE:-0}" = 1 ]; then :
            elif [ "${_T_USABLE:-0}" = 1 ]; then _rm=time
            elif _st_data_usable; then _rm=data
            fi
            DATA_JSON="$DATA_JSON,\"resume_mode\":\"$_rm\"" ;;
        *) return 0 ;;
    esac
    [ -n "$DACT_ROW$DROW" ] || return 0
    DATA_JSON="$DATA_JSON,\"data_remaining\":$D_REMAIN,\"data_total\":$D_TOTAL,\"data_used\":$D_USED,\"data_expiring_remaining\":$D_EXP,\"data_expiring_deadline_secs\":$D_DL"
}

# Admin-configured (see hotspot.cgi's config_set / RELOAD_AFTER_TIME_ADDED_ENABLED).
# Surfaced on every status poll, logged-in or not, so index.html has it
# cached before the coin-complete/resume codepaths that actually act on it.
RELOAD_BOOL="false"; [ "${RELOAD_AFTER_TIME_ADDED_ENABLED:-0}" = "1" ] && RELOAD_BOOL="true"

_unlock() { rm -f /tmp/hotspot_session.lock/pid 2>/dev/null; rmdir /tmp/hotspot_session.lock 2>/dev/null; }
_lock() {
    local i=0
    while ! mkdir /tmp/hotspot_session.lock 2>/dev/null; do
        # Only steal the lock once its holder is provably dead (see
        # lmehspt.sh's _lock for the full explanation) - a flat 5s wait was
        # force-breaking a live holder's lock under normal polling load and
        # letting two writers stomp the same USERS_FILE.tmp at once.
        if [ "$((i % 10))" -eq 0 ] && [ "$i" -gt 0 ]; then
            if [ "$i" -ge 300 ]; then
                $BB rm -f /tmp/hotspot_session.lock/pid 2>/dev/null
                rmdir /tmp/hotspot_session.lock 2>/dev/null
            else
                _HPID=$($BB cat /tmp/hotspot_session.lock/pid 2>/dev/null)
                if [ -z "$_HPID" ] || ! kill -0 "$_HPID" 2>/dev/null; then
                    $BB rm -f /tmp/hotspot_session.lock/pid 2>/dev/null
                    rmdir /tmp/hotspot_session.lock 2>/dev/null
                fi
            fi
        fi
        $BB sleep 0.1 2>/dev/null || sleep 0.1
        i=$((i + 1))
    done
    $BB echo $$ > /tmp/hotspot_session.lock/pid 2>/dev/null
    trap _unlock EXIT INT TERM
}

CLIENT_IP="$REMOTE_ADDR"
CLIENT_MAC=$(
    $BB cat /proc/net/arp \
    | $BB grep "^$CLIENT_IP " \
    | $BB awk '{print $4}' \
    | $BB head -1
)
# Verify/refresh this browser's fingerprint cookie and, if it was last seen
# on a different MAC (a randomized-MAC reconnect), migrate its live
# session/firewall rule onto the current one before the lookups below run.
mf_reconcile

$BB echo "Content-type: application/json"
$BB echo "Cache-Control: no-store"
[ -n "$MF_COOKIE_HEADER" ] && $BB echo "$MF_COOKIE_HEADER"
$BB echo ""

if [ -z "$CLIENT_MAC" ] || [ "$CLIENT_MAC" = "00:00:00:00:00:00" ]; then
    $BB echo '{"logged_in":false,"error":"no_mac"}'
    exit 0
fi

# Pesos banked from a below-minimum-tier coin top-up (see coin_result.sh's
# COIN_BANK_FILE) that haven't converted to time yet — already reconciled
# onto this MAC by mf_reconcile() above if it changed since the balance was
# banked. Surfaced only when nonzero so the portal's "Available coins"
# banner stays hidden for everyone else.
AVAIL_COINS=0
[ -f "$COIN_BANK_FILE" ] && AVAIL_COINS=$($BB awk -v m="$CLIENT_MAC" '$1==m{print $2; exit}' "$COIN_BANK_FILE")
case "$AVAIL_COINS" in ''|*[!0-9]*) AVAIL_COINS=0 ;; esac
AVAIL_JSON=""
[ "$AVAIL_COINS" -gt 0 ] && AVAIL_JSON=",\"available_coins\":$AVAIL_COINS"

# Free WiFi (see freewifi.sh / login.sh's free=1 branch). Only emitted while
# the admin has it switched on, and only ever read by the portal's
# disconnected/paused views - a device with a live session doesn't need it.
# free_wait: 0 = the button is available, >0 = seconds until this device can
# claim again, -1 = it already used its one claim (cooldown set to "once").
FREE_JSON=""
if [ "${FREE_WIFI_ENABLED:-0}" = "1" ] && command -v fw_wait >/dev/null 2>&1; then
    fw_wait "$CLIENT_MAC"
    _FMIN=$(_fw_num "${FREE_WIFI_MINUTES:-10}" 10)
    [ "$_FMIN" -ge 1 ] || _FMIN=10
    _FVALID=$(fw_validity_mins)
    FREE_JSON=",\"free_minutes\":$_FMIN,\"free_wait\":${FW_WAIT:-0},\"free_valid\":${_FVALID:-0}"
    # before the clock is set, a wait is the full cooldown and not what is left: the portal must not show it as a time
    [ "${FW_WAIT:-0}" -le 0 ] || fw_clock_ok || FREE_JSON="$FREE_JSON,\"free_clock\":false"
fi

# -- CONNECTION DETECTION (Run for everyone regardless of session) --
WLAN_IFACE=""
WLAN_BAND=""
WLAN_RSSI=""
WLAN_SNR=""
MAC_NC=$($BB echo "$CLIENT_MAC" | $BB tr -d ':' | $BB tr 'A-Z' 'a-z')

for ifpath in /sys/class/net/wlan*; do
    [ -e "$ifpath" ] || continue
    iface=$(basename "$ifpath")
    link=$(readlink -f "/sys/class/net/$iface/brport/bridge" 2>/dev/null)
    [ -n "$link" ] && [ "$(basename "$link")" = "$HOTSPOT_BR" ] || continue
    [ -r "/proc/$iface/sta_info" ] || continue

    sta=$($BB awk -v want="$MAC_NC" '
        function flush() { if (ismatch) { print rssi; print snr; found=1 } }
        /^ *[0-9]+: *stat_info/ { flush(); if (found) exit; ismatch=0; rssi=""; snr=""; next }
        /hwaddr:/ { if (index($0, want) > 0) ismatch=1 }
        /rssi:/   { rssi=$2 }
        /snr:/    { snr=$2 }
        END { flush() }
    ' "/proc/$iface/sta_info")

    if [ -n "$sta" ]; then
        WLAN_IFACE="$iface"
        WLAN_RSSI=$($BB echo "$sta" | $BB head -1)
        WLAN_SNR=$($BB echo "$sta" | $BB tail -1)
        case "$iface" in wlan1*) WLAN_BAND="2.4GHz" ;; wlan0*) WLAN_BAND="5GHz" ;; esac
        break
    fi
done

if [ -n "$WLAN_IFACE" ]; then
    CONN_JSON="\"connection\":\"WLAN\",\"wlan_iface\":\"$WLAN_IFACE\",\"band\":\"$WLAN_BAND\",\"rssi\":${WLAN_RSSI:-0},\"snr\":${WLAN_SNR:-0}"
else
    CONN_JSON="\"connection\":\"LAN\""
fi
# -----------------------------------------------------------------

_lock
_st_data_prep
SESSION=$($BB grep "^$CLIENT_MAC " "$SESSION_FILE" 2>/dev/null | $BB head -1)

if [ -n "$SESSION" ]; then
    EXPIRY=$($BB echo "$SESSION" | $BB awk '{print $2}')
    TOTAL=$($BB echo "$SESSION" | $BB awk '{print $3}')
    NOW=$($BB awk '{print int($1)}' /proc/uptime)
    REMAINING=$(( EXPIRY - NOW ))

    if [ "$REMAINING" -gt 0 ]; then
        # Handle cases where coin_result.sh hasn't appended the total yet
        [ -z "$TOTAL" ] && TOTAL=$REMAINING
        USED=$(( TOTAL - REMAINING ))
        [ "$USED" -lt 0 ] && USED=0

        # Read-only peek at this MAC's expiring (rate-validity) bucket, if
        # it has one, so the portal can show "Xh Ym expires in Xh Ym" above
        # the countdown — see ratevalidity.sh. RV_DEADLINE is an internal
        # uptime value with no meaning to the browser, so convert it to a
        # relative "seconds until deadline" figure here before it goes out
        # as JSON. 0/0 for a purely no-expiry balance (the common case).
        rv_peek "$CLIENT_MAC" "$NOW"
        RV_DEADLINE_SECS=0
        if [ "${RV_DEADLINE:-0}" -gt 0 ]; then
            RV_DEADLINE_SECS=$(( RV_DEADLINE - NOW ))
            [ "$RV_DEADLINE_SECS" -lt 0 ] && RV_DEADLINE_SECS=0
        fi

        _st_data_json time
        $BB echo "{\"logged_in\":true,\"mac\":\"$CLIENT_MAC\",\"ip\":\"$CLIENT_IP\",\"remaining\":$REMAINING,\"total\":$TOTAL,\"used\":$USED,\"reload_after_time_added\":$RELOAD_BOOL,\"expiring_remaining\":${RV_REMAIN:-0},\"expiring_deadline_secs\":${RV_DEADLINE_SECS:-0},${CONN_JSON}${AVAIL_JSON}${DATA_JSON}}"
        _unlock
        exit 0
    fi
fi

# Find paused entry in the unified users.txt master file
# One grep for both kinds: "active" without a session is a paused row that the 5-minute sync has not seen yet (users_orphan_to_paused)
PAUSED=$($BB grep -E "^$CLIENT_MAC (paused|active) " "$USERS_FILE" 2>/dev/null | $BB head -1)
case "$PAUSED" in
    *" active "*)
        if [ -z "$SESSION" ] && command -v users_orphan_to_paused >/dev/null 2>&1 && users_orphan_to_paused "$CLIENT_MAC"; then
            PAUSED=$($BB grep "^$CLIENT_MAC paused " "$USERS_FILE" 2>/dev/null | $BB head -1)
        else
            PAUSED=""
        fi ;;
esac
if [ -n "$PAUSED" ]; then
    # Format: MAC STATUS REMAINING TOTAL FMT
    REMAINING=$($BB echo "$PAUSED" | $BB awk '{print $3}')
    TOTAL=$($BB echo "$PAUSED" | $BB awk '{print $4}')
    [ -z "$TOTAL" ] && TOTAL=$REMAINING

    # Read-only peek: if part of REMAINING belongs to a rate whose
    # validity window has already elapsed, or that got rebooted through,
    # while paused, report it as already gone rather than a stale number
    # the next actual Resume would just reject anyway. The real
    # forfeiture is only committed at Resume (see login.sh /
    # ratevalidity.sh) — this never writes anything.
    _RV_NOW=$($BB awk '{print int($1)}' /proc/uptime)
    rv_peek_forfeit "$CLIENT_MAC" "$_RV_NOW"
    if [ "${RV_FORFEITABLE:-0}" -gt 0 ]; then
        REMAINING=$(( REMAINING - RV_FORFEITABLE )); [ "$REMAINING" -lt 0 ] && REMAINING=0
        TOTAL=$(( TOTAL - RV_FORFEITABLE ));         [ "$TOTAL" -lt 0 ]     && TOTAL=0
        RV_REMAIN=0; RV_DEADLINE=0
    fi
    RV_DEADLINE_SECS=0
    if [ "${RV_DEADLINE:-0}" -gt 0 ]; then
        RV_DEADLINE_SECS=$(( RV_DEADLINE - _RV_NOW ))
        [ "$RV_DEADLINE_SECS" -lt 0 ] && RV_DEADLINE_SECS=0
    fi
else
    # No paused time row: the time keys are 0 (data-only shapes, spec 2.1).
    REMAINING=0; TOTAL=0; RV_REMAIN=0; RV_DEADLINE=0; RV_DEADLINE_SECS=0
fi

# Usable time = the paused balance after netting the forfeitable chunk is > 0 (spec 2.1). Only the data shapes below read this.
_T_USABLE=0
case "$REMAINING" in ''|0|*[!0-9]*) ;; *) _T_USABLE=1 ;; esac

# A data session is live (spec 2.1 shape 2): the time numbers are the FROZEN time balance, not a countdown (A-32); the portal reads `mode`
# and picks remaining or data_remaining. Only reachable when DATA_ACTIVE_FILE has this MAC's row, so a time-only install never gets here.
if [ -n "$DACT_ROW" ]; then
    USED=$(( TOTAL - REMAINING )); [ "$USED" -lt 0 ] && USED=0
    _st_data_json data
    $BB echo "{\"logged_in\":true,\"mac\":\"$CLIENT_MAC\",\"ip\":\"$CLIENT_IP\",\"remaining\":$REMAINING,\"total\":$TOTAL,\"used\":$USED,\"reload_after_time_added\":$RELOAD_BOOL,\"expiring_remaining\":${RV_REMAIN:-0},\"expiring_deadline_secs\":${RV_DEADLINE_SECS:-0},${CONN_JSON}${AVAIL_JSON}${DATA_JSON}}"
    _unlock
    exit 0
fi

# Paused: a paused time row (as today), or a usable paused data balance (spec 2.1 shape 3; has_paused is true if either type is usable).
_DP=0
if [ "$DATA_ANY" = 1 ] && [ -n "$DROW" ]; then
    _st_data_peek
    _st_data_usable && _DP=1
fi
if [ -n "$PAUSED" ] || [ "$_DP" = 1 ]; then
    # AUTO_RESUME_ENABLED comes from coin_config.env (sourced above). When
    # on, index.html fires the same resume=1 request the "Resume Time"
    # button sends, on this same status poll — no tap needed. login.sh
    # still does the actual resume, so this flag never bypasses its
    # locking/atomic-write path, just who clicks the button.
    #
    # Gated three ways so this can only ever fire for a session the SYSTEM
    # itself paused (lmehspt.sh's inactivity watchdog) — never one the
    # customer paused with their own Pause Time tap, or an admin paused
    # with Kick: (1) the admin's Auto-Resume toggle, (2) Auto-Resume is
    # tied to Auto-Pause being on too — Auto-Resume only ever makes sense
    # for pauses Auto-Pause itself causes, and www2/hotspot.html hides the
    # toggle whenever Auto-Pause is off to match, (3) this exact MAC is
    # listed in AUTO_PAUSED_FILE, written only by lmehspt.sh's
    # pause_session() and cleared by every manual-pause/resume/removal
    # code path — see that file's AUTO_PAUSED_FILE comment.
    AR_BOOL="false"
    if [ "${AUTO_RESUME_ENABLED:-0}" = "1" ] && [ "${AUTO_PAUSE_ENABLED:-1}" = "1" ] && [ -n "$PAUSED" ]; then
        [ -f "$AUTO_PAUSED_FILE" ] && $BB grep -qx "$CLIENT_MAC" "$AUTO_PAUSED_FILE" 2>/dev/null && AR_BOOL="true"
    fi
    _st_data_json paused
    $BB echo "{\"logged_in\":false,\"mac\":\"$CLIENT_MAC\",\"ip\":\"$CLIENT_IP\",\"has_paused\":true,\"remaining\":$REMAINING,\"total\":$TOTAL,\"auto_resume\":$AR_BOOL,\"reload_after_time_added\":$RELOAD_BOOL,\"expiring_remaining\":${RV_REMAIN:-0},\"expiring_deadline_secs\":${RV_DEADLINE_SECS:-0},${CONN_JSON}${AVAIL_JSON}${FREE_JSON}${DATA_JSON}}"
else
    # Nothing running, nothing usable to resume: today's reply plus the two enabled flags (spec 2.1 shape 4).
    _st_data_json none
    $BB echo "{\"logged_in\":false,\"mac\":\"$CLIENT_MAC\",\"ip\":\"$CLIENT_IP\",\"reload_after_time_added\":$RELOAD_BOOL,${CONN_JSON}${AVAIL_JSON}${FREE_JSON}${DATA_JSON}}"
fi
_unlock
