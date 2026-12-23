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
NL="
"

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
# byte-identical to the time-only one. The rows come from _st_read, the one awk that reads all files of this request (A-17, poll cost).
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

# One value per line from the text in _ST_OUT into _V.
_st_next() { _V=${_ST_OUT%%"$NL"*}; _ST_OUT=${_ST_OUT#*"$NL"}; }

# Everything this request needs to know, in one awk: a process for each file and each field was most of its cost. Call it with _lock held.
# A row is the first line that starts with "MAC ". Files that are not there are no rows (getline: a missing argument would stop BusyBox awk).
# Sets NOW, DACT_ROW (DATA_ACTIVE_FILE: MAC CID UL DL REMAIN EXP DEADLINE START), DROW (DATA_FILE: MAC REMAIN TOTAL LASTMODE), SESSION with its
# EXPIRY and TOTAL, PAUSED (the users.txt row, paused or active), IS_AUTO, AVAIL_COINS, FREE_ROW, the rows for rv_peek and rvd_peek, WLAN_*, and
# D_ROW_*: this MAC's data numbers when nothing of them forfeits. With a live time session the files that only a paused customer needs are not read.
# $1 = the radios to look at, as interface names.
_st_read() {
    _ST_OUT=$($BB awk -v m="$CLIENT_MAC" -v ifs="$1" -v f_act="$DATA_ACTIVE_FILE" -v f_dat="$DATA_FILE" -v f_ses="$SESSION_FILE" \
        -v f_usr="$USERS_FILE" -v f_auto="$AUTO_PAUSED_FILE" -v f_bank="$COIN_BANK_FILE" -v f_free="${FREE_CLAIM_FILE:-}" \
        -v f_rl="${RV_LIVE_FILE:-}" -v f_rf="${RV_FROZEN_FILE:-}" -v f_rdf="${RVD_FROZEN_FILE:-}" '
        function row(f, a, b,   l, r) {
            r = ""; if (f == "") return r
            while ((getline l < f) > 0) if (index(l, a) == 1 || (b != "" && index(l, b) == 1)) { r = l; break }
            close(f); return r
        }
        function num(s, d) { return s ~ /^[0-9]+$/ ? s : d }
        # one station table: the last rssi and snr of the block with our address
        function station(f,   l, a, hit, done) {
            rssi = ""; snr = ""; hit = 0; done = 0
            while (!done && (getline l < f) > 0) {
                if (l ~ /^ *[0-9]+: *stat_info/) { if (hit) done = 1; else { rssi = ""; snr = "" }; continue }
                if (l ~ /hwaddr:/ && index(l, mac) > 0) hit = 1
                if (l ~ /rssi:/) { split(l, a); rssi = a[2] }
                if (l ~ /snr:/) { split(l, a); snr = a[2] }
            }
            close(f)
            if (snr == "") snr = rssi
            return hit && rssi snr != ""
        }
        BEGIN {
            getline l < "/proc/uptime"; split(l, a); now = int(a[1]); k = m " "
            act = row(f_act, k); dat = row(f_dat, k); ses = row(f_ses, k)
            xp = tot = ""; if (ses != "") { split(ses, a); xp = a[2]; tot = a[3] }
            live = xp ~ /^[1-9][0-9]*$/ && length(xp) < 10 && xp - now > 0
            usr = fr = ""; auto = 0
            if (!live) {
                usr = row(f_usr, m " paused ", m " active "); fr = row(f_free, k)
                if (usr != "") { while ((getline l < f_auto) > 0) if (l == m) { auto = 1; break } }
            }
            rl = row(f_rl, k); rf = rl == "" ? row(f_rf, k) : ""
            rdf = act dat != "" ? row(f_rdf, k) : ""
            bank = ""; if (f_bank != "") while ((getline l < f_bank) > 0) if (index(l, m)) { split(l, a); if (a[1] == m) { bank = a[2]; break } }
            r = 0; if (act != "") { split(act, a); r = num(a[5], 0); t = r; if (dat != "") { split(dat, a); t = num(a[3], r) } }
            else if (dat != "") { split(dat, a); r = num(a[2], 0); t = num(a[3], r) }
            r += 0; t += 0; if (t < r) t = r
            mac = tolower(m); gsub(/:/, "", mac); wl = ""
            n = split(ifs, W, " "); for (i = 1; i <= n; i++) if (station("/proc/" W[i] "/sta_info")) { wl = W[i]; break }
            if (wl == "") rssi = snr = ""
            printf "%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n", now, act, dat, ses, xp, tot, usr, auto, bank
            printf "%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%.0f\n%.0f\n%.0f\n.", fr, systime(), rl, rf, rdf, wl, rssi, snr, r, t, t - r
        }' 2>/dev/null)
    _st_next; NOW=$_V
    _st_next; DACT_ROW=$_V
    _st_next; DROW=$_V
    _st_next; SESSION=$_V
    _st_next; EXPIRY=$_V
    _st_next; TOTAL=$_V
    _st_next; PAUSED=$_V
    _st_next; IS_AUTO=$_V
    _st_next; AVAIL_COINS=$_V
    _st_next; FREE_ROW=$_V
    _st_next; FW_NOW=$_V
    _st_next; RV_ROW_LIVE=$_V
    _st_next; RV_ROW_FROZEN=$_V
    _st_next; RVD_ROW_FROZEN=$_V
    _st_next; WLAN_IFACE=$_V
    _st_next; WLAN_RSSI=$_V
    _st_next; WLAN_SNR=$_V
    _st_next; D_ROW_REMAIN=$_V
    _st_next; D_ROW_TOTAL=$_V
    _st_next; D_ROW_USED=$_V
    RVD_ROW_ACTIVE=$DACT_ROW; RVD_ROW_DATA=$DROW; RV_ROWS_OF=$CLIENT_MAC
}

# Sets DATA_ON, TIME_ON and DATA_ANY from the rates and the rows of _st_read.
_st_data_prep() {
    DATA_ON=0; TIME_ON=0; DATA_ANY=0; _D_PEEKED=0
    D_REMAIN=0; D_TOTAL=0; D_USED=0; D_EXP=0; D_DL=0; D_LM=time
    DATA_JSON=""
    _st_rates_on "$DATA_RATES" && DATA_ON=1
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
    # Nothing forfeits (nearly always): _st_read has the numbers, and rvd_peek has already limited the expiring part to the balance.
    if [ "$_f" = 0 ]; then
        D_REMAIN=$D_ROW_REMAIN; D_TOTAL=$D_ROW_TOTAL; D_USED=$D_ROW_USED; D_EXP=${RVD_EXP:-0}; D_DL=${RVD_DEADLINE_REL:-0}
        return 0
    fi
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

# The EXIT trap goes first: it would run this a second time when the script ends, and by then the lock can belong to somebody else.
_unlock() { trap - EXIT; trap : INT TERM; rm -rf /tmp/hotspot_session.lock 2>/dev/null; }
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
    echo $$ > /tmp/hotspot_session.lock/pid 2>/dev/null
    trap _unlock EXIT INT TERM
}

CLIENT_IP="$REMOTE_ADDR"
CLIENT_MAC=$($BB awk -v ip="$CLIENT_IP " 'index($0, ip) == 1 { print $4; exit }' /proc/net/arp)
# Verify/refresh this browser's fingerprint cookie and, if it was last seen
# on a different MAC (a randomized-MAC reconnect), migrate its live
# session/firewall rule onto the current one before the lookups below run.
mf_reconcile

printf 'Content-type: application/json\nCache-Control: no-store\n'
[ -n "$MF_COOKIE_HEADER" ] && printf '%s\n' "$MF_COOKIE_HEADER"
printf '\n'

if [ -z "$CLIENT_MAC" ] || [ "$CLIENT_MAC" = "00:00:00:00:00:00" ]; then
    echo '{"logged_in":false,"error":"no_mac"}'
    exit 0
fi

# Free WiFi (see freewifi.sh / login.sh's free=1 branch). Only emitted while
# the admin has it switched on, and only ever read by the portal's
# disconnected/paused views - a device with a live session doesn't need it.
# free_wait: 0 = the button is available, >0 = seconds until this device can
# claim again, -1 = it already used its one claim (cooldown set to "once").
# Called only for those two replies.
_st_free_json() {
    FREE_JSON=""
    if [ "${FREE_WIFI_ENABLED:-0}" = "1" ] && type fw_wait >/dev/null 2>&1; then
        fw_wait "$CLIENT_MAC" "$FREE_ROW"
        _FMIN=$(_fw_num "${FREE_WIFI_MINUTES:-10}" 10)
        [ "$_FMIN" -ge 1 ] || _FMIN=10
        _FVALID=$(fw_validity_mins)
        FREE_JSON=",\"free_minutes\":$_FMIN,\"free_wait\":${FW_WAIT:-0},\"free_valid\":${_FVALID:-0}"
        # before the clock is set, a wait is the full cooldown and not what is left: the portal must not show it as a time
        [ "${FW_WAIT:-0}" -le 0 ] || fw_clock_ok || FREE_JSON="$FREE_JSON,\"free_clock\":false"
    fi
}

# -- CONNECTION DETECTION (Run for everyone regardless of session) --
# The radios in the hotspot's bridge that have a station table; _st_read looks this device up in them.
_RADIOS=""
for ifpath in /sys/class/net/wlan*; do
    iface=${ifpath##*/}
    [ -n "$HOTSPOT_BR" ] && [ -e "/sys/class/net/$HOTSPOT_BR/brif/$iface" ] && [ -r "/proc/$iface/sta_info" ] && _RADIOS="$_RADIOS $iface"
done

_lock
_st_read "$_RADIOS"
_st_data_prep

# Pesos banked from a below-minimum-tier coin top-up (see coin_result.sh's
# COIN_BANK_FILE) that haven't converted to time yet — already reconciled
# onto this MAC by mf_reconcile() above if it changed since the balance was
# banked. Surfaced only when nonzero so the portal's "Available coins"
# banner stays hidden for everyone else.
case "$AVAIL_COINS" in ''|*[!0-9]*) AVAIL_COINS=0 ;; esac
AVAIL_JSON=""
[ "$AVAIL_COINS" -gt 0 ] && AVAIL_JSON=",\"available_coins\":$AVAIL_COINS"

WLAN_BAND=""
case "$WLAN_IFACE" in wlan1*) WLAN_BAND="2.4GHz" ;; wlan0*) WLAN_BAND="5GHz" ;; esac
if [ -n "$WLAN_IFACE" ]; then
    CONN_JSON="\"connection\":\"WLAN\",\"wlan_iface\":\"$WLAN_IFACE\",\"band\":\"$WLAN_BAND\",\"rssi\":${WLAN_RSSI:-0},\"snr\":${WLAN_SNR:-0}"
else
    CONN_JSON="\"connection\":\"LAN\""
fi
# -----------------------------------------------------------------

if [ -n "$SESSION" ]; then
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
        printf '%s\n' "{\"logged_in\":true,\"mac\":\"$CLIENT_MAC\",\"ip\":\"$CLIENT_IP\",\"remaining\":$REMAINING,\"total\":$TOTAL,\"used\":$USED,\"reload_after_time_added\":$RELOAD_BOOL,\"expiring_remaining\":${RV_REMAIN:-0},\"expiring_deadline_secs\":${RV_DEADLINE_SECS:-0},${CONN_JSON}${AVAIL_JSON}${DATA_JSON}}"
        _unlock
        exit 0
    fi
fi

# Find paused entry in the unified users.txt master file
# _st_read takes the first row of either kind: "active" without a session is a paused row that the 5-minute sync has not seen yet (users_orphan_to_paused)
case "$PAUSED" in
    *" active "*)
        if [ -z "$SESSION" ] && type users_orphan_to_paused >/dev/null 2>&1 && users_orphan_to_paused "$CLIENT_MAC"; then
            PAUSED=$($BB grep "^$CLIENT_MAC paused " "$USERS_FILE" 2>/dev/null | $BB head -1)
        else
            PAUSED=""
        fi ;;
esac
if [ -n "$PAUSED" ]; then
    # Format: MAC STATUS REMAINING TOTAL FMT
    read -r _x _x REMAINING TOTAL _x <<EOT
$PAUSED
EOT
    [ -z "$TOTAL" ] && TOTAL=$REMAINING

    # Read-only peek: if part of REMAINING belongs to a rate whose
    # validity window has already elapsed, or that got rebooted through,
    # while paused, report it as already gone rather than a stale number
    # the next actual Resume would just reject anyway. The real
    # forfeiture is only committed at Resume (see login.sh /
    # ratevalidity.sh) — this never writes anything.
    read -r _RV_NOW _x < /proc/uptime; _RV_NOW=${_RV_NOW%%.*}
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
    printf '%s\n' "{\"logged_in\":true,\"mac\":\"$CLIENT_MAC\",\"ip\":\"$CLIENT_IP\",\"remaining\":$REMAINING,\"total\":$TOTAL,\"used\":$USED,\"reload_after_time_added\":$RELOAD_BOOL,\"expiring_remaining\":${RV_REMAIN:-0},\"expiring_deadline_secs\":${RV_DEADLINE_SECS:-0},${CONN_JSON}${AVAIL_JSON}${DATA_JSON}}"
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
        [ "$IS_AUTO" = 1 ] && AR_BOOL="true"
    fi
    _st_data_json paused
    _st_free_json
    printf '%s\n' "{\"logged_in\":false,\"mac\":\"$CLIENT_MAC\",\"ip\":\"$CLIENT_IP\",\"has_paused\":true,\"remaining\":$REMAINING,\"total\":$TOTAL,\"auto_resume\":$AR_BOOL,\"reload_after_time_added\":$RELOAD_BOOL,\"expiring_remaining\":${RV_REMAIN:-0},\"expiring_deadline_secs\":${RV_DEADLINE_SECS:-0},${CONN_JSON}${AVAIL_JSON}${FREE_JSON}${DATA_JSON}}"
else
    # Nothing running, nothing usable to resume: today's reply plus the two enabled flags (spec 2.1 shape 4).
    _st_data_json none
    _st_free_json
    printf '%s\n' "{\"logged_in\":false,\"mac\":\"$CLIENT_MAC\",\"ip\":\"$CLIENT_IP\",\"reload_after_time_added\":$RELOAD_BOOL,${CONN_JSON}${AVAIL_JSON}${FREE_JSON}${DATA_JSON}}"
fi
_unlock
