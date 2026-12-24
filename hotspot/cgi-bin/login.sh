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
VOUCHER_FILE="/lmepisowifi/hotspot_data/vouchers.txt"
# See lmehspt.sh's AUTO_PAUSED_FILE comment — cleared below once a paused
# session becomes active again (resume, or a voucher stacked onto one),
# since whatever it recorded no longer describes anything currently paused.
AUTO_PAUSED_FILE="/lmepisowifi/hotspot_data/auto_paused.txt"

# Customizable Telegram/Discord message templates
[ -f /lmepisowifi/hotspot/notify_templates.sh ] && . /lmepisowifi/hotspot/notify_templates.sh
# Live-updatable toggles (MAC_RANDOMIZATION_FIX among them) written by
# lmehspt.sh / hotspot.cgi — same cache coin.sh/coin_result.sh already use.
[ -f /tmp/coin_config.env ] && . /tmp/coin_config.env
# MAC-randomization session-continuity fix (cookie-based device fingerprint)
[ -f /lmepisowifi/hotspot/macfix.sh ] && . /lmepisowifi/hotspot/macfix.sh
# WiFi Rates expiry/validity bucket tracking - see ratevalidity.sh.
[ -f /lmepisowifi/hotspot/ratevalidity.sh ] && . /lmepisowifi/hotspot/ratevalidity.sh
# Free WiFi one-tap claim + per-device cooldown tracking - see freewifi.sh.
[ -f /lmepisowifi/hotspot/freewifi.sh ] && . /lmepisowifi/hotspot/freewifi.sh

# --- Data-based rates (spec DATA_RATES_SPEC.md 2.4, 6.4, 8.4; issue #24 T2, step 1: vouchers and the free-WiFi interlock) ---
# ratevalidity.sh loads datalib.sh (grant_data, data_lock, voucher_parse_stream, _fmt_bytes) when it is installed. Without a data rate and without a
# data row for the MAC none of the code below runs a new command, and a legacy voucher line takes today's path (A-17).
DATA_FILE="${DATA_FILE:-/lmepisowifi/hotspot_data/data_balances.txt}"
DATA_ACTIVE_FILE="${DATA_ACTIVE_FILE:-/tmp/data_active.txt}"
V_TYPE=time; V_BYTES=0; V_VMIN=0; V_DL=0; _LSFX=""; DACT_ROW=""; DROW=""; DATA_ANY=0
# Same test as lmehspt.sh's _rates_have_peso (a copy, as in coin.sh): at least one token with pesos > 0. Shell only.
_rates_on() {
    local _rt _rp
    for _rt in $1; do
        _rp=${_rt%%:*}
        case "$_rp" in ''|*[!0-9.]*) continue ;; esac
        case "$_rp" in *[1-9]*) return 0 ;; esac
    done
    return 1
}
# This MAC's data rows and whether the data side matters at all (a rate exists, or the MAC has a row). Call with _lock held.
_lg_data_prep() {
    DACT_ROW=""; DROW=""; DATA_ANY=0
    [ -f "$DATA_ACTIVE_FILE" ] && DACT_ROW=$($BB grep "^$CLIENT_MAC " "$DATA_ACTIVE_FILE" 2>/dev/null)
    [ -f "$DATA_FILE" ] && DROW=$($BB grep "^$CLIENT_MAC " "$DATA_FILE" 2>/dev/null)
    if [ -n "$DACT_ROW" ] || [ -n "$DROW" ] || _rates_on "$DATA_RATES"; then DATA_ANY=1; fi
}
# LASTMODE=time (spec 1.2 rule 6, 6.4.4 path A step 5, S6-8): a TIME session starts while this MAC holds a DATA_FILE row, so the customer now runs time and
# a later Resume must pick time first. Field 4 of that one row only; REMAIN and TOTAL are written back as read. Best effort: a short DATA_LOCK wait (1 s), the
# guarded stage and commit of datalib.sh, and any failure is logged and NEVER blocks the grant. No row, no file, no library: it returns at once, no fork.
_lg_lastmode_time() {
    [ -s "$DATA_FILE" ] || return 0
    $BB grep -q "^$CLIENT_MAC " "$DATA_FILE" 2>/dev/null || return 0
    type data_lock >/dev/null 2>&1 && type _data_file_stage_excl >/dev/null 2>&1 && type _data_file_commit >/dev/null 2>&1 || return 0
    local _lr
    if ! data_lock 10; then
        logger -t lastmode "DATA_LOCK busy: LASTMODE of $CLIENT_MAC left as it was" 2>/dev/null
        return 0
    fi
    _lr=$($BB grep "^$CLIENT_MAC " "$DATA_FILE" 2>/dev/null | $BB head -1)
    set -- $_lr
    if [ -n "$1" ] && [ "${4:-}" != time ]; then
        if _data_file_stage_excl "$CLIENT_MAC"; then
            printf '%s %s %s time\n' "$1" "${2:-0}" "${3:-0}" >> "${DATA_FILE}.tmp"
            _data_file_commit
        else
            logger -t lastmode "DATA_FILE could not be staged: LASTMODE of $CLIENT_MAC left as it was" 2>/dev/null
        fi
    fi
    data_unlock
    return 0
}
# DATA_LOCK taken for a data voucher BEFORE the burn is released first, then the session lock (reverse order, spec 6.4.3).
_lg_dl_release() { [ "$V_DL" = 1 ] && { V_DL=0; data_unlock; }; return 0; }
# A failed write after the burn (spec 6.4.5): put the code back through a guarded stage and commit, shaped like _voucher_file_replace_excl.
_lg_voucher_restore() {
    local rc=0
    if [ -e "$VOUCHER_FILE" ]; then
        $BB grep -v "^${VOUCHER} " "$VOUCHER_FILE" > "${VOUCHER_FILE}.tmp" 2>/dev/null || rc=$?
        [ "$rc" -le 1 ] || { $BB rm -f "${VOUCHER_FILE}.tmp" 2>/dev/null; logger -t voucher "voucher lost: balance and restore writes failed" 2>/dev/null; return 1; }
    else
        : > "${VOUCHER_FILE}.tmp"
    fi
    if printf '%s\n' "$VOUCHER_LINE" >> "${VOUCHER_FILE}.tmp" && $BB mv "${VOUCHER_FILE}.tmp" "$VOUCHER_FILE"; then
        $BB chmod 600 "$VOUCHER_FILE" 2>/dev/null; busybox sync 2>/dev/null; return 0
    fi
    $BB rm -f "${VOUCHER_FILE}.tmp" 2>/dev/null
    logger -t voucher "voucher lost: balance and restore writes failed" 2>/dev/null
    return 1
}
# Duration text of the alerts (the same awk as _fmt_dur at the end of this file, which is defined too late for the branches that exit early).
_lg_dur() {
    $BB awk -v s="$1" 'BEGIN{
        s=int(s); if(s<0)s=0
        d=int(s/86400); s=s%86400
        h=int(s/3600);  s=s%3600
        m=int(s/60)
        out=""
        if(d>0){ out=out d"d " }
        if(h>0||d>0){ out=out h"h " }
        out=out m"m"
        printf "%s", out
    }'
}
# Start data for this MAC: from nothing, or as the switch from running time (spec 2.4). Answers and exits. Called with _lock held and DACT_ROW empty.
# Everything that can fail is checked BEFORE the running time session is touched, so a refused switch changes nothing; if the start still fails after
# the time was frozen, the time session is put back (never neither mode).
_lg_to_data() {
    local _d _dr=0 _xe _oe _ot _rem _fb _ok=0
    # DATA_LOCK first, after _lock (order A-34), bounded and BEFORE anything is frozen: a busy lock refuses the switch with nothing changed instead of
    # leaving the customer without a mode while data_start_mac waits. data_start_mac keeps a lock its caller holds; the exit trap releases it first.
    if ! { type data_lock >/dev/null 2>&1 && data_lock "${DATA_CGI_POLLS:-50}"; }; then
        echo '{"ok":false,"error":"try_again"}'; exit 0
    fi
    V_DL=1
    trap '_lg_dl_release; _unlock' EXIT INT TERM
    if [ -n "$DROW" ]; then set -- $DROW; _dr=${2:-0}; fi
    case "$_dr" in ''|*[!0-9]*) _dr=0 ;; esac
    RVD_FORFEITABLE=0
    type rvd_peek >/dev/null 2>&1 && rvd_peek "$CLIENT_MAC" "$NOW"
    case "${RVD_FORFEITABLE:-0}" in ''|*[!0-9]*) RVD_FORFEITABLE=0 ;; esac
    if [ "$_dr" = 0 ] || [ "$(( _dr - RVD_FORFEITABLE ))" -le 0 ]; then
        echo '{"ok":false,"error":"no_data_balance"}'; exit 0
    fi
    if ! type data_start_mac >/dev/null 2>&1; then echo '{"ok":false,"error":"try_again"}'; exit 0; fi
    data_is_whitelisted "$CLIENT_MAC" && { echo '{"ok":false,"error":"whitelisted"}'; exit 0; }
    _d=$(_data_ip_to_cid "$CLIENT_MAC" 2>/dev/null)
    [ -n "$_d" ] || { echo '{"ok":false,"error":"no_class"}'; exit 0; }

    if [ "$_RT" = 1 ]; then
        # time -> data. Freeze the time: the paused users.txt row, the SESSION_FILE row dropped, the bucket frozen. The rules stay (data_start_mac
        # inserts only what is missing).
        _xe=$EXISTING
        _oe=$($BB echo "$_xe" | $BB awk '{print $2}'); _ot=$($BB echo "$_xe" | $BB awk '{print $3}')
        _rem=$(( _oe - NOW ))
        [ -n "$_ot" ] || _ot=$_rem
        if ! { _users_file_stage_excl "$CLIENT_MAC" && printf '%s paused %s %s %s\n' "$CLIENT_MAC" "$_rem" "$_ot" "$(_fmt_secs "$_rem")" >> "${USERS_FILE}.tmp" && _users_file_commit; }; then
            echo '{"ok":false,"error":"try_again"}'; exit 0
        fi
        $BB grep -v "^$CLIENT_MAC " "$SESSION_FILE" > "${SESSION_FILE}.tmp" 2>/dev/null
        $BB mv "${SESSION_FILE}.tmp" "$SESSION_FILE"
        type rv_freeze >/dev/null 2>&1 && rv_freeze "$CLIENT_MAC" "$NOW" "$_rem"
    fi

    if data_start_mac "$CLIENT_MAC"; then _ok=1; fi
    if [ "$_ok" != 1 ]; then
        if [ "$_RT" = 1 ]; then
            # the start failed after the time was frozen: bring the time back exactly as it was (same expiry, the old users.txt row)
            printf '%s %s %s\n' "$CLIENT_MAC" "$_oe" "$_ot" >> "$SESSION_FILE"
            $BB chmod 600 "$SESSION_FILE" 2>/dev/null
            if _users_file_stage_excl "$CLIENT_MAC"; then
                printf '%s active %s %s %s\n' "$CLIENT_MAC" "$(( _oe - NOW ))" "$_ot" "$(_fmt_secs "$(( _oe - NOW ))")" >> "${USERS_FILE}.tmp"
                _users_file_commit
            fi
            type rv_apply_resume >/dev/null 2>&1 && rv_apply_resume "$CLIENT_MAC" "$NOW"
        fi
        case "${DATA_GRANT_REASON:-}" in
            whitelisted|no_class) echo "{\"ok\":false,\"error\":\"${DATA_GRANT_REASON}\"}" ;;
            no_balance) echo '{"ok":false,"error":"no_data_balance"}' ;;
            *) echo '{"ok":false,"error":"try_again"}' ;;
        esac
        exit 0
    fi
    _lg_data_prep
    _lg_numbers
    echo "{\"ok\":true,\"stacked\":false,\"remaining\":${N_TREM},\"total\":${N_TTOT},\"duration\":0,\"mac\":\"$CLIENT_MAC\",\"mode\":\"data\",\"data_remaining\":${N_DREM},\"data_total\":${N_DTOT}}"
    if type tpl_render >/dev/null 2>&1 && [ -n "${TPL_DATA_SESSION_RESUMED:-}" ]; then
        _fa=$($BB grep -c '.' "$SESSION_FILE" 2>/dev/null); _fb=$($BB grep -c '.' "$DATA_ACTIVE_FILE" 2>/dev/null)
        N_MSG=$(tpl_render "$TPL_DATA_SESSION_RESUMED" remainingdata "$(_fmt_bytes "$N_DREM")" totaldata "$(_fmt_bytes "$N_DTOT")" \
            mac "$CLIENT_MAC" activeusrcount "$(( ${_fa:-0} + ${_fb:-0} ))")
        ( /lmepisowifi/hotspot/notify.sh "$N_MSG" "" session_resumed "$CLIENT_MAC" >/dev/null 2>&1 </dev/null & )
    fi
    exit 0
}
# Reply numbers of this MAC after a data redemption: data remaining and total (bytes), time remaining and total (seconds).
_lg_numbers() {
    local _dact="$DATA_ACTIVE_FILE" _dfile="$DATA_FILE" _o _xe _xt _pr _pt
    [ -f "$_dact" ] || _dact=/dev/null
    [ -f "$_dfile" ] || _dfile=/dev/null
    _o=$($BB awk -v m="$CLIENT_MAC" 'FILENAME == ARGV[1] { if ($1 == m) { r = $5; f = 1 } next } $1 == m { if (!f) r = $2; t = $3 } END { printf "%.0f %.0f", r + 0, (t > r ? t : r) + 0 }' "$_dact" "$_dfile" 2>/dev/null)
    set -- $_o; N_DREM=${1:-0}; N_DTOT=${2:-0}
    N_TREM=0; N_TTOT=0
    _xe=$($BB grep "^$CLIENT_MAC " "$SESSION_FILE" 2>/dev/null | $BB head -1)
    if [ -n "$_xe" ]; then
        set -- $_xe
        if [ "${2:-0}" -gt "$NOW" ] 2>/dev/null; then N_TREM=$(( $2 - NOW )); N_TTOT=${3:-$N_TREM}; fi
    else
        _pr=$($BB grep "^$CLIENT_MAC paused " "$USERS_FILE" 2>/dev/null | $BB head -1)
        if [ -n "$_pr" ]; then set -- $_pr; N_TREM=${3:-0}; N_TTOT=${4:-$N_TREM}; fi
    fi
}

# Only while we hold it (_LK): the exit trap runs this again, and by then the lock can belong to another request.
_LK=0
_unlock() { [ "$_LK" = 1 ] || return 0; _LK=0; rm -rf /tmp/hotspot_session.lock 2>/dev/null; }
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
    _LK=1
    trap _unlock EXIT INT TERM
}
_fmt_secs() {
    local s="${1:-0}"
    s="${s#-}"
    case "$s" in
        ""|*[!0-9]*) s=0 ;;
    esac
    local d=$(( s / 86400 ))
    local h=$(( (s % 86400) / 3600 ))
    local m=$(( (s % 3600) / 60 ))
    if [ "$d" -gt 0 ]; then printf '%dd %dh %dm' "$d" "$h" "$m"
    elif [ "$h" -gt 0 ]; then printf '%dh %dm' "$h" "$m"
    else printf '%dm' "$m"; fi
}

# Stages "${USERS_FILE}.tmp" with every line except the one starting "$1 ",
# WITHOUT committing it - the caller appends its replacement line (resume/
# stack/grant) directly into that same tmp file, then calls
# _users_file_commit once, so the exclusion and the new line land in a
# single atomic mv instead of two separate writes to the live file. Refuses
# (returns 1, tmp file removed) if grep couldn't actually read USERS_FILE in
# the first place. `grep -v` exit status: 0 = some lines kept, 1 = every
# line was a genuine match (also what a truly-empty file returns - normal
# when the last user is being removed), 2+ = read/access error. Without this
# check, a single transient flash read glitch produces an empty tmp file
# that then gets committed over USERS_FILE unconditionally, wiping every
# user's balance in one request - no concurrency needed at all. Call this
# INSIDE _lock.
_users_file_stage_excl() {
    local mac="$1" existed=0 rc=0
    ! type _flash_room >/dev/null 2>&1 || _flash_room || return 1
    [ -e "$USERS_FILE" ] && existed=1
    $BB grep -v "^${mac} " "$USERS_FILE" > "${USERS_FILE}.tmp" 2>/dev/null || rc=$?
    if [ "$existed" -eq 1 ] && [ "$rc" -gt 1 ]; then
        rm -f "${USERS_FILE}.tmp" 2>/dev/null
        logger -t lmehspt "users.txt: refused overwrite after read error (rc=$rc) - kept existing file" 2>/dev/null
        return 1
    fi
    return 0
}
# Commits a staged "${USERS_FILE}.tmp" via a single atomic mv, so the
# empty-expected marker is evaluated exactly once against the file's true
# final content for this operation - never against a transient
# mid-operation state that a separate later append could change out from
# under it.
_users_file_commit() {
    $BB mv "${USERS_FILE}.tmp" "$USERS_FILE"
    # Same reasoning as macfix.sh's MACFIX_MAP_FILE/MACFIX_LOG_FILE: this
    # file links a real customer MAC to a balance/status, so it shouldn't
    # be left world-readable by whatever the process umask happens to be.
    # mv doesn't inherit the destination's old mode - it carries over
    # whatever mode the just-written .tmp file had - so this has to be
    # re-applied after every commit, not just once at creation.
    $BB chmod 600 "$USERS_FILE" 2>/dev/null
    # Rename is atomic/crash-consistent on ubifs, but that only guarantees
    # you never see a half-written file - it says nothing about whether
    # this specific write has actually reached the NAND yet vs. still
    # sitting dirty in the page cache. Force it out now so a power-cut
    # moments after a resume/voucher/coin-stack grant can't silently roll
    # this request back.
    busybox sync 2>/dev/null
    if [ -s "$USERS_FILE" ]; then rm -f /lmepisowifi/hotspot_data/.users_empty 2>/dev/null; else : > /lmepisowifi/hotspot_data/.users_empty 2>/dev/null; busybox sync 2>/dev/null; fi
}

# Same guard as _users_file_stage_excl above, but for VOUCHER_FILE. A
# voucher redemption calls this to burn the code the customer just used -
# without the existed/rc check, a transient flash read glitch on
# VOUCHER_FILE would produce an empty tmp file that then gets moved over
# VOUCHER_FILE unconditionally, deleting every unredeemed voucher in one
# request. Returns 1 (VOUCHER_FILE left untouched) on a genuine read error;
# caller must not treat the redemption as successful in that case.
_voucher_file_replace_excl() {
    local code="$1" existed=0 rc=0
    ! type _flash_room >/dev/null 2>&1 || _flash_room || return 1
    [ -e "$VOUCHER_FILE" ] && existed=1
    $BB grep -v "^${code} " "$VOUCHER_FILE" > "${VOUCHER_FILE}.tmp" 2>/dev/null || rc=$?
    if [ "$existed" -eq 0 ] || [ "$rc" -le 1 ]; then
        $BB mv "${VOUCHER_FILE}.tmp" "$VOUCHER_FILE"
        # Same as USERS_FILE above - mv carries over the .tmp file's mode,
        # not the old VOUCHER_FILE's, so this has to be re-applied on
        # every commit.
        $BB chmod 600 "$VOUCHER_FILE" 2>/dev/null
        # Force the burned code out to flash now - without this, a
        # power-cut between this redemption and the users.txt grant
        # further down could roll vouchers.txt back to "unredeemed"
        # while the code has already been shown to the customer as used.
        busybox sync 2>/dev/null
        return 0
    fi
    rm -f "${VOUCHER_FILE}.tmp" 2>/dev/null
    logger -t lmehspt "vouchers.txt: refused overwrite after read error (rc=$rc) - kept existing file" 2>/dev/null
    return 1
}

# 1. Parse uptime instantly using zero-fork built-ins (Sets global $NOW)
if [ -f /proc/uptime ]; then
    read -r UP_RAW < /proc/uptime
    NOW=${UP_RAW%%.*}
else
    NOW=$(date +%s)
fi

# 1b. Resolve the client's MAC now — ahead of the rate-limiter/DOS checks
# below, which never look at it — purely so a device-fingerprint cookie can
# be verified/refreshed as part of this response's one-and-only header
# block. Same /proc/net/arp lookup this script always did, just done once,
# here, instead of a second time further down (see step 5, where it used to
# live — CLIENT_MAC is used as-is from here on).
CLIENT_IP="$REMOTE_ADDR"
CLIENT_MAC=$($BB awk -v ip="$CLIENT_IP " 'index($0, ip) == 1 { print $4; exit }' /proc/net/arp)
mf_reconcile

# 2. Output HTTP Headers EXACTLY ONCE
echo "Content-type: application/json"
echo "Cache-Control: no-store"
[ -n "$MF_COOKIE_HEADER" ] && echo "$MF_COOKIE_HEADER"
echo ""

# 3. Zero-Fork Rate Limiter Interceptor
if [ -n "$REMOTE_ADDR" ]; then
    RATE_FILE="/tmp/hs_rate_${REMOTE_ADDR}"
    if [ -f "$RATE_FILE" ]; then
        read -r LAST_ATTEMPT < "$RATE_FILE"
        if [ -n "$LAST_ATTEMPT" ] && [ "$NOW" -le "$LAST_ATTEMPT" ]; then
            # Headers are already printed; just output JSON and quit instantly
            echo '{"ok":false,"error":"cooldown"}'
            exit 0
        fi
    fi
    echo "$NOW" > "$RATE_FILE"
fi

# 4. DOS Protection: Reject overly large payloads early.
CLEN=$($BB echo "$CONTENT_LENGTH" | $BB tr -dc '0-9')
if [ -z "$CLEN" ] || [ "$CLEN" -gt 256 ]; then
    echo '{"ok":false,"error":"invalid"}'
    exit 0
fi

read -n "$CLEN" POST_DATA

# 5. Extract inputs securely
VOUCHER=$(
    $BB echo "$POST_DATA" \
    | $BB tr '&' '\n' \
    | $BB grep '^voucher=' \
    | $BB cut -d '=' -f 2- \
    | $BB sed 's/+/ /g; s/%20/ /g' \
    | $BB tr -dc 'a-zA-Z0-9\-_' \
    | $BB tr 'a-z' 'A-Z'
)

RESUME=$(
    $BB echo "$POST_DATA" \
    | $BB tr '&' '\n' \
    | $BB grep '^resume=' \
    | $BB cut -d '=' -f 2- \
    | $BB tr -dc '0-9'
)
# Only resume=1 is a resume. Any other value counts as "not sent": the code below tests RESUME for "1" in one place and for
# "empty" in another, and a resume=0 between the two got the firewall opened for a session that had no end.
[ "$RESUME" = "1" ] || RESUME=""

FREE=$(
    $BB echo "$POST_DATA" \
    | $BB tr '&' '\n' \
    | $BB grep '^free=' \
    | $BB cut -d '=' -f 2- \
    | $BB tr -dc '0-9'
)

if [ -z "$CLIENT_MAC" ] || [ "$CLIENT_MAC" = "00:00:00:00:00:00" ]; then
    echo '{"ok":false,"error":"no_mac"}'
    exit 0
fi

# --- Proceed with Core Logic ---
_lock
EXISTING=$($BB grep "^$CLIENT_MAC " "$SESSION_FILE" 2>/dev/null | $BB head -1)
[ -n "$EXISTING" ] || ! type users_orphan_to_paused >/dev/null 2>&1 || users_orphan_to_paused "$CLIENT_MAC"
PAUSED=$($BB grep "^$CLIENT_MAC paused " "$USERS_FILE" 2>/dev/null | $BB head -1)
_lg_data_prep

# New optional field mode=time|data (spec 2.4). Read only when the data side matters, in the shell (no fork); a time-only box ignores it, as before.
MODE_REQ=""
if [ "$DATA_ANY" = 1 ]; then
    _MP="&${POST_DATA}&"
    case "$_MP" in *"&mode="*) MODE_REQ=${_MP#*&mode=}; MODE_REQ=${MODE_REQ%%&*} ;; esac
    case "$MODE_REQ" in
        ''|time|data) ;;
        *) echo '{"ok":false,"error":"bad_mode"}'; exit 0 ;;
    esac
fi

DURATION=0
TOTAL=0

# Handle Resumes First
_SW_DATA=0
if [ -n "$RESUME" ] && [ "$RESUME" = "1" ]; then
    # ---- Data side (spec 2.4 matrix, 8.4 rules 3 and 4). R = the running mode, M = the requested one. Nothing here runs without DATA_ANY. ----
    if [ "$DATA_ANY" = 1 ]; then
        _RT=0; _RD=0
        if [ -n "$EXISTING" ]; then
            _RX=$($BB echo "$EXISTING" | $BB awk '{print $2}')
            [ "${_RX:-0}" -gt "$NOW" ] 2>/dev/null && _RT=1
        fi
        [ -n "$DACT_ROW" ] && _RD=1
        _LG_MODE=$MODE_REQ
        if [ -z "$_LG_MODE" ]; then
            if [ "$_RD" = 1 ]; then _LG_MODE=data
            elif [ "$_RT" = 1 ]; then _LG_MODE=time
            else
                # nothing runs: LASTMODE if usable, else the other mode if usable (part 1, 1.2 rule 6; the same rule as status.sh)
                _LM=time; _DR=0
                if [ -n "$DROW" ]; then set -- $DROW; _DR=${2:-0}; _LM=${4:-time}; fi
                case "$_DR" in ''|*[!0-9]*) _DR=0 ;; esac
                _TR=0; [ -n "$PAUSED" ] && _TR=$($BB echo "$PAUSED" | $BB awk '{print $3+0}')
                _DU=0; [ "$_DR" != 0 ] && _DU=1
                _TU=0; [ "${_TR:-0}" -gt 0 ] && _TU=1
                if [ "$_LM" = data ] && [ "$_DU" = 1 ]; then _LG_MODE=data
                elif [ "$_LM" = time ] && [ "$_TU" = 1 ]; then _LG_MODE=time
                elif [ "$_TU" = 1 ]; then _LG_MODE=time
                elif [ "$_DU" = 1 ]; then _LG_MODE=data
                else _LG_MODE=time; fi
            fi
        fi

        if [ "$_LG_MODE" = data ]; then
            # data -> data: an acknowledgement. none -> data and time -> data start data (the latter freezes the time first).
            if [ "$_RD" = 1 ]; then
                echo "{\"ok\":true,\"mac\":\"$CLIENT_MAC\",\"already\":true,\"mode\":\"data\"}"
                exit 0
            fi
            _lg_to_data
        elif [ "$_RD" = 1 ]; then
            # data -> time: the time balance must be usable BEFORE anything changes (net of a chunk that would forfeit now)
            _TR=0; [ -n "$PAUSED" ] && _TR=$($BB echo "$PAUSED" | $BB awk '{print $3+0}')
            RV_FORFEITABLE=0
            type rv_peek_forfeit >/dev/null 2>&1 && rv_peek_forfeit "$CLIENT_MAC" "$NOW"
            _TR=$(( _TR - ${RV_FORFEITABLE:-0} ))
            if [ "$_TR" -le 0 ]; then
                echo '{"ok":false,"error":"no_paused_session"}'
                exit 0
            fi
            # snapshot first (A-28), the row back to DATA_FILE, the bucket frozen, rules and active row removed: data_pause_mac does all of it
            DATA_LOCK_POLLS=50
            if ! { type data_pause_mac >/dev/null 2>&1 && data_pause_mac "$CLIENT_MAC"; }; then
                echo '{"ok":false,"error":"try_again"}'
                exit 0
            fi
            _SW_DATA=1
        fi
        # every time outcome of a resume on a data box names its mode
        _LSFX=',"mode":"time"'
    fi

    if [ -n "$PAUSED" ]; then
        DURATION=$($BB echo "$PAUSED" | $BB awk '{print $3}')
        TOTAL=$($BB echo "$PAUSED" | $BB awk '{print $4}')
        [ -z "$TOTAL" ] && TOTAL=$DURATION

        # Resolve this MAC's expiring (rate-validity) bucket now, before
        # granting anything back: a chunk of DURATION may belong to a rate
        # whose validity window already elapsed (or that was rebooted
        # through) while the session sat paused, in which case it's
        # forfeited rather than resumed — see ratevalidity.sh. No-op
        # (RV_FORFEITED stays 0) for a balance with no expiring bucket at
        # all.
        rv_apply_resume "$CLIENT_MAC" "$NOW"
        if [ "${RV_FORFEITED:-0}" -gt 0 ]; then
            DURATION=$(( DURATION - RV_FORFEITED ))
            TOTAL=$(( TOTAL - RV_FORFEITED ))
            [ "$DURATION" -lt 0 ] && DURATION=0
            [ "$TOTAL" -lt 0 ] && TOTAL=0
        fi
    elif [ -n "$EXISTING" ]; then
        # Stale "Resume Time" click landing after the session was already
        # activated some other way — most commonly: the user inserted coins
        # while the paused-state Resume button was still visible, and
        # coin_result.sh already merged the paused balance into a fresh
        # active session by the time this request arrives. Nothing is
        # actually being paused→resumed here, so acknowledge with the live
        # numbers but skip the rewrite below and the "Session Resumed"
        # Telegram/Discord notification, since no session was ever paused.
        OLD_EXPIRY=$($BB echo "$EXISTING" | $BB awk '{print $2}')
        OLD_TOTAL=$($BB echo "$EXISTING" | $BB awk '{print $3}')
        ALREADY_REMAINING=$(( OLD_EXPIRY - NOW ))
        if [ "$ALREADY_REMAINING" -gt 0 ]; then
            [ -z "$OLD_TOTAL" ] && OLD_TOTAL=$ALREADY_REMAINING
            echo "{\"ok\":true,\"stacked\":false,\"remaining\":$ALREADY_REMAINING,\"total\":$OLD_TOTAL,\"duration\":0,\"mac\":\"$CLIENT_MAC\"${_LSFX}}"
            exit 0
        fi
    fi
    
    if [ "$DURATION" -le 0 ]; then
        # A forfeiture above may have just emptied out what used to be a
        # genuine paused balance — drop the now-stale row from USERS_FILE
        # too, so status.sh / the admin session list / a repeat resume
        # attempt all see the truth (nothing left) instead of the
        # pre-forfeiture REMAIN/TOTAL that rate-validity no longer backs.
        if [ -n "$PAUSED" ] && _users_file_stage_excl "$CLIENT_MAC"; then
            _users_file_commit
        fi
        # a switch from data already paused the data session: it must not be left in neither mode
        [ "$_SW_DATA" = 1 ] && type data_start_mac >/dev/null 2>&1 && data_start_mac "$CLIENT_MAC" >/dev/null 2>&1
        echo '{"ok":false,"error":"no_paused_session"}'
        exit 0
    fi
    NEW_EXPIRY=$(( NOW + DURATION ))
    NEW_TOTAL=$TOTAL
elif [ "$FREE" = "1" ]; then
    # --- Free WiFi: one-tap claim of FREE_WIFI_MINUTES, once per cooldown ---
    # Master switch (off by default - this hands out internet for nothing,
    # so the admin opts in under www2 > Hotspot > Free WiFi). Also fails
    # closed if freewifi.sh didn't load, rather than granting time with no
    # cooldown tracking behind it.
    if [ "${FREE_WIFI_ENABLED:-0}" != "1" ] || ! type fw_record >/dev/null 2>&1; then
        echo '{"ok":false,"error":"free_disabled"}'
        exit 0
    fi

    # Someone already online (paid, voucher, or an earlier free claim) has
    # nothing to claim - refuse instead of silently stacking free time onto
    # a live session. A *paused* balance is fine: it falls through to the
    # shared stacking code below exactly like a voucher redeemed onto one.
    if [ -n "$EXISTING" ]; then
        _FEXP=$($BB echo "$EXISTING" | $BB awk '{print $2}')
        if [ "${_FEXP:-0}" -gt "$NOW" ] 2>/dev/null; then
            echo '{"ok":false,"error":"already_online"}'
            exit 0
        fi
    fi

    # A customer running DATA has nothing to claim either, and a granted free claim would start a live TIME row while data runs (both
    # modes at once, I-2). Refused here, before fw_record, so a refused claim does not burn the device's cooldown (spec 2.4, A-24).
    if [ -n "$DACT_ROW" ]; then
        echo '{"ok":false,"error":"already_online"}'
        exit 0
    fi

    # Don't burn a customer's claim (and start their cooldown) while the
    # router can't actually reach the internet. Same /tmp/internet_up flag
    # the coin/voucher gates use. On by default; FREE_WIFI_REQUIRE_INTERNET=0
    # for WANs where the watchdog's ICMP check can't pass but HTTP works.
    if [ "${FREE_WIFI_REQUIRE_INTERNET:-1}" = "1" ] && [ ! -f "${INTERNET_UP_FILE:-/tmp/internet_up}" ]; then
        echo '{"ok":false,"error":"no_internet"}'
        exit 0
    fi

    # The cooldown is wall-clock based (it has to survive a reboot), so
    # refuse until NTP has set the clock rather than stamp a 1970 time.
    if ! fw_clock_ok; then
        echo '{"ok":false,"error":"clock_not_ready"}'
        exit 0
    fi

    fw_wait "$CLIENT_MAC"
    if [ "${FW_WAIT:-0}" -ne 0 ]; then
        echo "{\"ok\":false,\"error\":\"free_wait\",\"wait\":${FW_WAIT}}"
        exit 0
    fi

    _FMIN=$(_fw_num "${FREE_WIFI_MINUTES:-10}" 10)
    [ "$_FMIN" -ge 1 ] || _FMIN=10

    # Stamp the claim BEFORE granting (same fail-closed order as burning a
    # voucher): if the record can't be written, no time is handed out.
    if ! fw_record "$CLIENT_MAC"; then
        echo '{"ok":false,"error":"try_again"}'
        exit 0
    fi
    DURATION=$(( _FMIN * 60 ))
    # Optional expiry on the free time (FREE_WIFI_EXPIRY_MODE, see
    # freewifi.sh). Remembered here and applied once the session below is
    # actually written - same ordering coin_result.sh uses for rv_grant.
    _FREE_GRANTED=1
    _FREE_SECS=$DURATION
    _FVAL=$(fw_validity_mins)
else
    # Master switch: voucher input entirely disabled by the admin. Checked
    # before anything else in this branch (strikes, internet gate, code
    # lookup) so a disabled device doesn't accumulate strikes or burn a
    # code lookup for a feature it can't use. Resuming an already-paused
    # session (the branch above) is untouched by this toggle, same as
    # COIN_ENABLED never blocks resuming an already-paid coin session.
    if [ "${VOUCHER_ENABLED:-1}" = "0" ]; then
        echo '{"ok":false,"error":"voucher_disabled"}'
        exit 0
    fi

    # Verify regular voucher inputs
    if [ -z "$VOUCHER" ]; then
        echo '{"ok":false,"error":"no_voucher"}'
        exit 0
    fi

    # --- Wrong-voucher anti-troll strike system (mirrors coin.sh's) ---
    # Tracks repeated incorrect voucher submissions per-device in
    # /tmp/voucher_strikes.txt ("MAC STRIKES LAST_STRIKE_UPTIME") and, once
    # VOUCHER_STRIKE_ENABLED is on, temporarily blocks further attempts from
    # that device after VOUCHER_STRIKE_THRESHOLD wrong codes in a row, for
    # VOUCHER_COOLDOWN seconds — same shape as coin.sh's /tmp/coin_strikes.txt
    # anti-griefing suspension. Off by default (opt-in) so existing installs
    # keep today's unlimited-attempts behavior until the admin turns it on.
    touch /tmp/voucher_strikes.txt
    if [ "${VOUCHER_STRIKE_ENABLED:-0}" = "1" ]; then
        VSTRIKE_DATA=$($BB grep "^$CLIENT_MAC " /tmp/voucher_strikes.txt 2>/dev/null)
        if [ -n "$VSTRIKE_DATA" ]; then
            VSTRIKES=$(printf '%s' "$VSTRIKE_DATA" | $BB awk '{print $2}')
            VLAST_STRIKE=$(printf '%s' "$VSTRIKE_DATA" | $BB awk '{print $3}')
            _VST=${VOUCHER_STRIKE_THRESHOLD:-3}
            _VCD=${VOUCHER_COOLDOWN:-60}
            if [ "${VSTRIKES:-0}" -ge "$_VST" ]; then
                _VSINCE=$(( NOW - VLAST_STRIKE ))
                if [ "$_VSINCE" -lt "$_VCD" ]; then
                    _VWAIT_MINS=$(( (_VCD - _VSINCE + 59) / 60 ))
                    echo "{\"ok\":false,\"error\":\"voucher_suspended\",\"wait_minutes\":${_VWAIT_MINS},\"cooldown_remaining\":$(( _VCD - _VSINCE ))}"
                    exit 0
                else
                    # Cooldown elapsed — clear the slate for this device.
                    $BB grep -v "^$CLIENT_MAC " /tmp/voucher_strikes.txt > /tmp/vs.tmp 2>/dev/null
                    $BB mv /tmp/vs.tmp /tmp/voucher_strikes.txt
                    $BB chmod 600 /tmp/voucher_strikes.txt 2>/dev/null
                fi
            fi
        fi
    fi

    # Refuse to convert (burn) a voucher code while the router has no
    # internet, if the operator has opted into that. Only gates a fresh
    # voucher redemption — resuming an already-paused session (the branch
    # above) never touches VOUCHER_FILE, so it's unaffected.
    if [ "${VOUCHER_REQUIRE_INTERNET:-0}" = "1" ] && [ ! -f "${INTERNET_UP_FILE:-/tmp/internet_up}" ]; then
        echo '{"ok":false,"error":"no_internet"}'
        exit 0
    fi

    VOUCHER_LINE=$(
        $BB grep -v "^#" "$VOUCHER_FILE" 2>/dev/null \
        | $BB grep "^$VOUCHER " \
        | $BB head -1
    )

    if [ -z "$VOUCHER_LINE" ]; then
        if [ "${VOUCHER_STRIKE_ENABLED:-0}" = "1" ]; then
            VSTRIKES=$($BB grep "^$CLIENT_MAC " /tmp/voucher_strikes.txt 2>/dev/null | $BB awk '{print $2}')
            VSTRIKES=$(( ${VSTRIKES:-0} + 1 ))
            $BB grep -v "^$CLIENT_MAC " /tmp/voucher_strikes.txt > /tmp/vs.tmp 2>/dev/null
            printf '%s %s %s\n' "$CLIENT_MAC" "$VSTRIKES" "$NOW" >> /tmp/vs.tmp
            $BB mv /tmp/vs.tmp /tmp/voucher_strikes.txt
            $BB chmod 600 /tmp/voucher_strikes.txt 2>/dev/null

            # Notify once when suspension is first triggered (strikes exactly == threshold)
            _VST=${VOUCHER_STRIKE_THRESHOLD:-3}
            if [ "$VSTRIKES" -eq "$_VST" ]; then
                _VCD=${VOUCHER_COOLDOWN:-60}
                _VCD_MINS=$(( _VCD / 60 ))
                _VSUSP_MSG=$(tpl_render "$TPL_VOUCHER_ANTI_TROLL" \
                    mac "$CLIENT_MAC" strikes "$VSTRIKES" strikemax "$_VST" cooldownmins "$_VCD_MINS")
                ( /lmepisowifi/hotspot/notify.sh "$_VSUSP_MSG" "" voucher_anti_troll >/dev/null 2>&1 </dev/null & )
            fi
        fi
        echo '{"ok":false,"error":"invalid"}'
        exit 0
    fi

    # Valid code entered — a legitimate customer, not a troll. Clear any
    # wrong-voucher strikes this device had accumulated.
    $BB grep -v "^$CLIENT_MAC " /tmp/voucher_strikes.txt > /tmp/vs.tmp 2>/dev/null
    $BB mv /tmp/vs.tmp /tmp/voucher_strikes.txt
    $BB chmod 600 /tmp/voucher_strikes.txt 2>/dev/null

    DURATION=$($BB echo "$VOUCHER_LINE" | $BB awk '{print $2}')
    VALID_UNTIL=$($BB echo "$VOUCHER_LINE" | $BB awk '{print $3}')
    # Remember the voucher's own duration before any stacking mutates DURATION
    VOUCHER_TIME=$DURATION
    # The typed line (CODE DURATION [EPOCH] [type=time|data] [amount_mb=N] [validity_min=N]) is read by the shared parser. A line it refuses is not a
    # voucher: nothing is burned. A legacy line parses to the same duration and epoch as above (a field 3 that is not an epoch is ignored).
    if type voucher_parse_stream >/dev/null 2>&1; then
        set -- $(printf '%s\n' "$VOUCHER_LINE" | voucher_parse_stream)
        if [ "$1" != 1 ]; then
            echo '{"ok":false,"error":"invalid"}'
            exit 0
        fi
        V_TYPE=$3; DURATION=$4; VOUCHER_TIME=$4; V_BYTES=$6; V_VMIN=$7
        case "$8" in ''|*[!0-9]*) VALID_UNTIL="" ;; *) VALID_UNTIL=$8 ;; esac
    else
        # No parser (datalib.sh not installed): a data voucher cannot be told from a time one, so it is refused, not burned
        case "$VOUCHER_LINE" in *type=data*) echo '{"ok":false,"error":"try_again"}'; exit 0 ;; esac
    fi

    if [ -n "$VALID_UNTIL" ] && [ "$VALID_UNTIL" != "" ]; then
        NOW_EPOCH=$(date +%s 2>/dev/null)
        # Before the clock is set (1970, after a power cut) every voucher looked valid, the expired ones too.
        case "$NOW_EPOCH" in ''|*[!0-9]*|?|??|???|????|?????|??????|???????|????????|?????????) echo '{"ok":false,"error":"clock_not_ready"}'; exit 0 ;; esac
        if [ -n "$NOW_EPOCH" ] && [ "$NOW_EPOCH" -gt "$VALID_UNTIL" ]; then
            echo '{"ok":false,"error":"expired"}'
            exit 0
        fi
    fi

    # A data voucher takes DATA_LOCK now, after _lock (order A-34), bounded, BEFORE the burn: whatever can fail without a side effect fails before it.
    # It is released with the session lock by the exit trap, which releases DATA_LOCK first. A time voucher takes no DATA_LOCK.
    if [ "$V_TYPE" = data ]; then
        if ! { type data_lock >/dev/null 2>&1 && data_lock "${DATA_CGI_POLLS:-50}"; }; then
            echo '{"ok":false,"error":"try_again"}'
            exit 0
        fi
        V_DL=1
        trap '_lg_dl_release; _unlock' EXIT INT TERM
    fi

    if ! _voucher_file_replace_excl "$VOUCHER"; then
        # VOUCHER_FILE couldn't be safely read/rewritten (transient flash
        # glitch) - fail closed. Granting time here without actually
        # burning the code would let the same voucher be redeemed
        # repeatedly until the file happens to read cleanly.
        echo '{"ok":false,"error":"try_again"}'
        exit 0
    fi
fi

# ---- Voucher outcomes that never touch the live time state (spec 6.4.4 paths B, C, D; 6.5): they answer and exit ----
if [ -n "$VOUCHER" ] && [ -z "$RESUME" ] && [ "$FREE" != "1" ]; then
    _RTIME=0
    if [ -n "$EXISTING" ]; then
        _XEXP=$($BB echo "$EXISTING" | $BB awk '{print $2}')
        [ "${_XEXP:-0}" -gt "$NOW" ] 2>/dev/null && _RTIME=1
    fi
    if [ "$V_TYPE" = data ]; then
        # Path C (running data, or nothing) and path D (running time: balance-only). The customer is never switched by a voucher (D-8).
        _GM=RESUME
        if [ "$_RTIME" = 1 ] || [ -n "$DACT_ROW" ]; then _GM=BALANCE_ONLY; fi
        _VEXP=0; _VVAL=0
        if [ "${V_VMIN:-0}" -gt 0 ]; then _VEXP=$V_BYTES; _VVAL=$(( V_VMIN * 60 )); fi
        _GOT=0; DATA_GRANT_REASON=""
        if type grant_data >/dev/null 2>&1; then
            grant_data "$CLIENT_MAC" "$V_BYTES" "$_VEXP" "$_VVAL" "$_GM" && _GOT=1
        fi
        _VREASON=""
        if [ "$_GOT" != 1 ]; then
            case "${DATA_GRANT_REASON:-}" in
                no_class|whitelisted|rules)
                    # credited and paused: the code stays burned and the reply is a success with online:false (S2-4)
                    _VREASON="$DATA_GRANT_REASON" ;;
                *)
                    # nothing credited (the DATA_FILE write failed, no datalib): restore the code and ask the client to retry (6.4.5)
                    _lg_voucher_restore
                    _lg_dl_release
                    echo '{"ok":false,"error":"try_again"}'
                    exit 0 ;;
            esac
        fi
        # Re-read this MAC's rows: the grant changed them.
        _lg_data_prep
        _lg_numbers
        _VMODE=none
        if [ "$_RTIME" = 1 ]; then _VMODE=time
        elif [ -n "$DACT_ROW" ]; then _VMODE=data; fi
        _VONLINE=true; [ "$_VMODE" = none ] && _VONLINE=false
        _VBAL=""; [ "$_RTIME" = 1 ] && _VBAL=',"balance_only":true'
        [ -n "$_VREASON" ] && _VBAL="${_VBAL},\"reason\":\"${_VREASON}\""
        _lg_dl_release
        echo "{\"ok\":true,\"stacked\":false,\"remaining\":${N_TREM},\"total\":${N_TTOT},\"duration\":0,\"mac\":\"$CLIENT_MAC\",\"type\":\"data\",\"mode\":\"${_VMODE}\",\"online\":${_VONLINE},\"data_added\":${V_BYTES},\"data_remaining\":${N_DREM},\"data_total\":${N_DTOT}${_VBAL}}"
        if type tpl_render >/dev/null 2>&1 && [ -n "${TPL_DATA_VOUCHER_REDEEMED:-}" ]; then
            N_MSG=$(tpl_render "$TPL_DATA_VOUCHER_REDEEMED" voucher "$VOUCHER" addeddata "$(_fmt_bytes "$V_BYTES")" \
                totaldata "$(_fmt_bytes "$N_DTOT")" remainingdata "$(_fmt_bytes "$N_DREM")" mac "$CLIENT_MAC")
            ( /lmepisowifi/hotspot/notify.sh "$N_MSG" "" voucher_redeemed >/dev/null 2>&1 </dev/null & )
        fi
        exit 0
    elif [ -n "$DACT_ROW" ]; then
        # Path B: a time voucher while DATA runs is balance-only: the paused time row grows (or is created), no live row, no rules,
        # no rv_apply_resume (it would activate the time bucket), the bucket stays frozen. G1 judges the frozen bucket first.
        _PR=0; _PT=0; _HAD=false
        if [ -n "$PAUSED" ]; then
            _PR=$($BB echo "$PAUSED" | $BB awk '{print $3+0}')
            _PT=$($BB echo "$PAUSED" | $BB awk '{print $4+0}')
            [ "$_PT" -ge "$_PR" ] || _PT=$_PR
            _HAD=true
        fi
        RV_FORFEITED=0
        type rv_resolve_frozen >/dev/null 2>&1 && rv_resolve_frozen "$CLIENT_MAC" "$NOW"
        if [ "${RV_FORFEITED:-0}" -gt 0 ]; then
            _PR=$(( _PR - RV_FORFEITED )); _PT=$(( _PT - RV_FORFEITED ))
            [ "$_PR" -lt 0 ] && _PR=0
            [ "$_PT" -lt 0 ] && _PT=0
        fi
        _NR=$(( _PR + DURATION )); _NT=$(( _PT + DURATION ))
        if _users_file_stage_excl "$CLIENT_MAC" && printf '%s paused %s %s %s\n' "$CLIENT_MAC" "$_NR" "$_NT" "$(_fmt_secs "$_NR")" >> "${USERS_FILE}.tmp" && _users_file_commit; then
            :
        else
            # nothing credited and no live row to fall back on (unlike the base): restore the code, ask to retry (6.4.5)
            _lg_voucher_restore
            echo '{"ok":false,"error":"try_again"}'
            exit 0
        fi
        if [ "${V_VMIN:-0}" -gt 0 ] && type rv_grant >/dev/null 2>&1; then
            rv_grant "$CLIENT_MAC" "$VOUCHER_TIME" "$(( V_VMIN * 60 ))" "$NOW" frozen
        fi
        echo "{\"ok\":true,\"stacked\":${_HAD},\"remaining\":${_NR},\"total\":${_NT},\"duration\":${_NR},\"mac\":\"$CLIENT_MAC\",\"type\":\"time\",\"mode\":\"data\",\"online\":true,\"balance_only\":true}"
        if type tpl_render >/dev/null 2>&1; then
            N_MSG=$(tpl_render "$TPL_VOUCHER_REDEEMED" \
                voucher "$VOUCHER" addedtime "$(_lg_dur ${VOUCHER_TIME:-0})" \
                totaltime "$(_lg_dur ${_NT:-0})" remainingtime "$(_lg_dur ${_NR:-0})" mac "$CLIENT_MAC")
            ( /lmepisowifi/hotspot/notify.sh "$N_MSG" "" voucher_redeemed >/dev/null 2>&1 </dev/null & )
        fi
        exit 0
    fi
fi

STACKED=false
NEED_FW_RULES=true

if [ -z "$RESUME" ]; then
    if [ -n "$EXISTING" ]; then
        OLD_EXPIRY=$($BB echo "$EXISTING" | $BB awk '{print $2}')
        OLD_TOTAL=$($BB echo "$EXISTING" | $BB awk '{print $3}')
        [ -z "$OLD_TOTAL" ] && OLD_TOTAL=$(( OLD_EXPIRY - NOW ))

        if [ "$OLD_EXPIRY" -gt "$NOW" ]; then
            NEW_EXPIRY=$(( OLD_EXPIRY + DURATION ))
            NEW_TOTAL=$(( OLD_TOTAL + DURATION ))
            STACKED=true
            NEED_FW_RULES=false
        else
            NEW_EXPIRY=$(( NOW + DURATION ))
            NEW_TOTAL=$DURATION
        fi
    else
        VOUCHER_DURATION=$DURATION
        if [ -n "$PAUSED" ]; then
            PAUSED_DURATION=$($BB echo "$PAUSED" | $BB awk '{print $3}')
            PAUSED_TOTAL=$($BB echo "$PAUSED" | $BB awk '{print $4}')
            [ -z "$PAUSED_TOTAL" ] && PAUSED_TOTAL=$PAUSED_DURATION

            # Same rate-validity resolution as the explicit Resume branch
            # above: a voucher redemption landing on a paused balance is
            # just as much a paused→active transition, so any expired or
            # rebooted-through expiring-bucket chunk forfeits here too
            # instead of being silently carried forward forever.
            rv_apply_resume "$CLIENT_MAC" "$NOW"
            if [ "${RV_FORFEITED:-0}" -gt 0 ]; then
                PAUSED_DURATION=$(( PAUSED_DURATION - RV_FORFEITED ))
                PAUSED_TOTAL=$(( PAUSED_TOTAL - RV_FORFEITED ))
                [ "$PAUSED_DURATION" -lt 0 ] && PAUSED_DURATION=0
                [ "$PAUSED_TOTAL" -lt 0 ] && PAUSED_TOTAL=0
            fi

            DURATION=$(( VOUCHER_DURATION + PAUSED_DURATION ))
            NEW_TOTAL=$(( PAUSED_TOTAL + VOUCHER_DURATION ))
            STACKED=true
        else
            NEW_TOTAL=$VOUCHER_DURATION
        fi
        NEW_EXPIRY=$(( NOW + DURATION ))
    fi
fi

# Never open the firewall for a session without an end: the watchdog could not close it again.
case "$NEW_EXPIRY" in ''|*[!0-9]*) echo '{"ok":false,"error":"try_again"}'; exit 0 ;; esac

$BB grep -v "^$CLIENT_MAC " "$SESSION_FILE" > "${SESSION_FILE}.tmp" 2>/dev/null
$BB mv "${SESSION_FILE}.tmp" "$SESSION_FILE"

# Format: MAC EXPIRY TOTAL
$BB echo "$CLIENT_MAC $NEW_EXPIRY $NEW_TOTAL" >> "$SESSION_FILE"
$BB chmod 600 "$SESSION_FILE" 2>/dev/null

# Immediately write state to persistent Flash database as 'active'
REMAINING_SECS=$(( NEW_EXPIRY - NOW ))
if _users_file_stage_excl "$CLIENT_MAC"; then
    $BB echo "$CLIENT_MAC active $REMAINING_SECS $NEW_TOTAL $(_fmt_secs "$REMAINING_SECS")" >> "${USERS_FILE}.tmp"
    _users_file_commit
fi
# No longer paused (resumed, or a voucher just stacked onto a paused
# balance) — drop the auto-pause marker so a later manual pause doesn't
# inherit a stale "system paused this" flag from before.
[ -f "$AUTO_PAUSED_FILE" ] && { $BB grep -vx "$CLIENT_MAC" "$AUTO_PAUSED_FILE" > /tmp/login_ap.tmp 2>/dev/null; $BB mv /tmp/login_ap.tmp "$AUTO_PAUSED_FILE"; }

# Free WiFi with an expiry set: merge this claim's time into the customer's
# rate-validity bucket (ratevalidity.sh) so it forfeits if left paused past
# the deadline, and stacks onto any still-valid bucket (the new window is
# added on top of the existing deadline) exactly like a rate with a "Valid:"
# does. Nothing to do for "no expiry" - the claim then behaves as before.
if [ "${_FREE_GRANTED:-0}" = "1" ] && [ "${_FVAL:-0}" -gt 0 ] && type rv_grant >/dev/null 2>&1; then
    rv_grant "$CLIENT_MAC" "$_FREE_SECS" "$(( _FVAL * 60 ))" "$NOW"
fi

# A time voucher with a validity window: its OWN seconds (VOUCHER_TIME, never the paused-stack DURATION) go into the expiring bucket. Only when a
# window exists (D-15): a windowless voucher never called rv_grant and still does not (spec 6.4.4 path A step 4).
if [ -n "$VOUCHER" ] && [ "${V_VMIN:-0}" -gt 0 ] && type rv_grant >/dev/null 2>&1; then
    rv_grant "$CLIENT_MAC" "$VOUCHER_TIME" "$(( V_VMIN * 60 ))" "$NOW"
fi

if [ "$NEED_FW_RULES" = "true" ]; then
    # iptables -I does not de-duplicate, and the end of a session removes one copy: check first. The rules can still be there when the old
    # session has ended but the watchdog has not removed it yet; a second pair would stay open after the new session ends.
    # A whitelisted device has the whitelist's own copy. The session needs one more, or its end takes the whitelist's; with an old
    # session row (EXISTING) that extra copy is there already.
    _wl=0
    [ -z "$EXISTING" ] && type data_is_whitelisted >/dev/null 2>&1 && data_is_whitelisted "$CLIENT_MAC" && _wl=1
    { [ "$_wl" = 0 ] && iptables -t nat -C HOTSPOT -m mac --mac-source "$CLIENT_MAC" -j RETURN 2>/dev/null; } || iptables -t nat -I HOTSPOT 1 -m mac --mac-source "$CLIENT_MAC" -j RETURN 2>/dev/null
    { [ "$_wl" = 0 ] && iptables -t filter -C HOTSPOT_FWD -m mac --mac-source "$CLIENT_MAC" -j ACCEPT 2>/dev/null; } || iptables -t filter -I HOTSPOT_FWD 1 -m mac --mac-source "$CLIENT_MAC" -j ACCEPT 2>/dev/null
fi

# A time session is running now (a voucher, a resume, a free claim): if the MAC also holds a data balance, time is the mode it last ran.
[ "$DATA_ANY" = 1 ] && [ -n "$DROW" ] && _lg_lastmode_time
REMAINING=$(( NEW_EXPIRY - NOW ))
[ "$DATA_ANY" = 1 ] && [ -n "$VOUCHER" ] && _LSFX=',"type":"time","mode":"time","online":true'
echo "{\"ok\":true,\"stacked\":$STACKED,\"remaining\":$REMAINING,\"total\":$NEW_TOTAL,\"duration\":$DURATION,\"mac\":\"$CLIENT_MAC\"${_LSFX}}"

# --- Notifications (resume / voucher conversion) ---------------------------
# Reached only on success (all failure paths exit earlier). Fire-and-forget.
_fmt_dur() {
    $BB awk -v s="$1" 'BEGIN{
        s=int(s); if(s<0)s=0
        d=int(s/86400); s=s%86400
        h=int(s/3600);  s=s%3600
        m=int(s/60)
        out=""
        if(d>0){ out=out d"d " }
        if(h>0||d>0){ out=out h"h " }
        out=out m"m"
        printf "%s", out
    }'
}
if [ "$RESUME" = "1" ]; then
    _ACTIVE=$($BB grep -c '.' "$SESSION_FILE" 2>/dev/null)
    [ -n "$_ACTIVE" ] || _ACTIVE=0
    N_MSG=$(tpl_render "$TPL_SESSION_RESUMED" \
        remainingtime "$(_fmt_dur ${REMAINING:-0})" totaltime "$(_fmt_dur ${NEW_TOTAL:-0})" \
        mac "$CLIENT_MAC" activeusrcount "${_ACTIVE:-0}")
    ( /lmepisowifi/hotspot/notify.sh "$N_MSG" "" session_resumed "$CLIENT_MAC" >/dev/null 2>&1 </dev/null & )
elif [ -n "$VOUCHER" ]; then
    N_MSG=$(tpl_render "$TPL_VOUCHER_REDEEMED" \
        voucher "$VOUCHER" addedtime "$(_fmt_dur ${VOUCHER_TIME:-0})" \
        totaltime "$(_fmt_dur ${NEW_TOTAL:-0})" remainingtime "$(_fmt_dur ${REMAINING:-0})" mac "$CLIENT_MAC")
    ( /lmepisowifi/hotspot/notify.sh "$N_MSG" "" voucher_redeemed >/dev/null 2>&1 </dev/null & )
fi
# ---------------------------------------------------------------------------
