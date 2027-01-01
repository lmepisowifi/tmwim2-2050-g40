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

# Called by NodeMCU via HTTP POST when a coin session ends (normal timeout or cancel).
# Verifies PSK signature + MAC, calculates time, grants or extends session.

# --- 1. Load configuration so environment variables are populated ---
[ -f /tmp/coin_config.env ] && . /tmp/coin_config.env

# --- 2. Fallback definitions in case they are missing from env ---
SESSION_FILE="${SESSION_FILE:-/tmp/active_sessions.txt}"
USERS_FILE="${USERS_FILE:-/lmepisowifi/hotspot_data/users.txt}"

# --- 2b. Customizable Telegram/Discord message templates ---
[ -f /lmepisowifi/hotspot/notify_templates.sh ] && . /lmepisowifi/hotspot/notify_templates.sh

# --- 2c. WiFi Rates expiry/validity bucket tracking (see ratevalidity.sh) ---
[ -f /lmepisowifi/hotspot/ratevalidity.sh ] && . /lmepisowifi/hotspot/ratevalidity.sh

# --- 2d. Data-based rates (spec DATA_RATES_SPEC.md 8.3; issue #24 T2) ---
# ratevalidity.sh loads datalib.sh (grant_data, _fmt_bytes) when it is installed. With no data rate none of the code below runs a new command.
DATA_FILE="${DATA_FILE:-/lmepisowifi/hotspot_data/data_balances.txt}"
DATA_ACTIVE_FILE="${DATA_ACTIVE_FILE:-/tmp/data_active.txt}"
# Same test as lmehspt.sh's _rates_have_peso: a rate list is "enabled" when at least one token has pesos > 0 (GOAL.md 2). Shell only, no fork.
_rates_on() {
    local _rt _rp
    for _rt in $1; do
        _rp=${_rt%%:*}
        case "$_rp" in ''|*[!0-9.]*) continue ;; esac
        case "$_rp" in *[1-9]*) return 0 ;; esac
    done
    return 1
}
# The greedy calculation, largest denomination first (spec 5.1.3). _greedy KIND RATES PESOS prints "TOTAL LEFTOVER EXP VALID":
#   time: minutes, pesos, expiring minutes, summed validity minutes   (this is the awk this file has always had, kept as it was)
#   data: BYTES, pesos, expiring BYTES, summed validity SECONDS       (MB -> bytes as int(mb*1000000+0.5) per tier, all in awk: D-7, S1-9)
# coin.sh carries an identical copy (each CGI keeps its own helpers); files/C/harness_t2_coin_result.sh checks that the two are the same text.
_greedy() {
    printf '%s %s\n' "$2" "$3" | $BB awk -v kind="$1" '
    {
        amt=$NF; n=NF-1
        for(i=1;i<=n;i++){split($i,a,":");pesos[i]=a[1]+0;mins[i]=a[2]+0;vals[i]=a[3]+0}
        for(i=1;i<n;i++) for(j=i+1;j<=n;j++)
            if(pesos[j]>pesos[i]){
                tp=pesos[i];pesos[i]=pesos[j];pesos[j]=tp
                tm=mins[i]; mins[i]=mins[j]; mins[j]=tm
                tv=vals[i]; vals[i]=vals[j]; vals[j]=tv
            }
        rem=amt+0; total=0; expmins=0; totval=0
        if(kind=="data"){
            for(i=1;i<=n;i++){
                b=int(mins[i]*1000000+0.5)
                if(pesos[i]>0 && b>0){
                    c=int(rem/pesos[i])
                    if(c>0){
                        total+=c*b; rem-=c*pesos[i]
                        if(vals[i]>0){ expmins+=c*b; totval+=c*vals[i] }
                    }
                }
            }
            printf "%.0f %.0f %.0f %.0f\n", total, rem, expmins, totval*60
            exit
        }
        for(i=1;i<=n;i++) if(pesos[i]>0){
            c=int(rem/pesos[i])
            if(c>0){
                total+=c*mins[i]; rem-=c*pesos[i]
                if(vals[i]>0){
                    expmins+=c*mins[i]
                    totval+=c*vals[i]
                }
            }
        }
        print total, rem, expmins, totval
    }'
}
DATA_ON=0; TIME_ON=0
_rates_on "$DATA_RATES" && DATA_ON=1
[ "$DATA_ON" = 1 ] && _rates_on "$COIN_RATES" && TIME_ON=1
# Reply suffix of the early replies below; empty unless a data rate exists (A-17: a time-only install answers byte for byte as before).
# ASK: "Ask before converting coins" with at least one rate. The coins are then saved and the customer converts them, as with both types.
ASK=0; [ "${ASK_CONVERT:-0}" = 1 ] && { [ "$DATA_ON" = 1 ] || _rates_on "$COIN_RATES"; } && ASK=1
# XT: the replies and the result marker carry the data and "choose" fields
XT=0; { [ "$DATA_ON" = 1 ] || [ "$ASK" = 1 ]; } && XT=1
_DSUF=""; [ "$XT" = 1 ] && _DSUF=',"data_bytes":0'

# --- 3. Define response and processing helpers ---
_err() { printf '{"error":"%s"}\n' "$1"; exit 0; }
_ok()  { printf '%s\n' "$1";           exit 0; }
_md5() { printf '%s' "$1" | md5sum | awk '{print $1}'; }

# ── Multi-NodeMCU node registry (see coin.sh for the full explanation) ──────
NODEMCU_EXTRA_FILE="${NODEMCU_EXTRA_FILE:-/lmepisowifi/hotspot_data/nodemcus_extra.txt}"
_node_ids() {
    printf '1'
    [ -f "$NODEMCU_EXTRA_FILE" ] && $BB awk -F'|' '$1 ~ /^[0-9]+$/ {printf " %s", $1}' "$NODEMCU_EXTRA_FILE"
    printf '\n'
}
# $1=node id, $2=column (2=title 3=ip 4=mac 5=port 6=psk 7=enabled)
_node_field() {
    if [ "$1" = "1" ]; then
        case "$2" in
            2) printf '%s' "${NODEMCU_1_TITLE:-Coin Slot}" ;;
            3) printf '%s' "$NODEMCU_IP" ;;
            4) printf '%s' "$NODEMCU_MAC" ;;
            6) printf '%s' "$COIN_PSK" ;;
        esac
        return
    fi
    [ -f "$NODEMCU_EXTRA_FILE" ] || return 0
    $BB awk -F'|' -v id="$1" -v col="$2" '$1==id {print $col; exit}' "$NODEMCU_EXTRA_FILE"
}

# "<title> (<ip>)" for a node id — same convention as coin.sh's _node_label(),
# duplicated here since this CGI keeps its own copy of the node-registry
# helpers rather than sourcing coin.sh.
_node_label() {
    local _t _i
    _t=$(_node_field "$1" 2)
    _i=$(_node_field "$1" 3)
    printf '%s (%s)' "${_t:-Coin Slot}" "${_i:-unknown}"
}

# Non-volatile pending-session mirror written by coin.sh's poll handler. Once a
# session is granted/finalized here, drop its mirror so startup.sh won't replay
# (and double-grant) it on the next boot.
COIN_PENDING_DIR="/lmepisowifi/hotspot_data/coin_pending"
_clear_pending() { rm -f "${COIN_PENDING_DIR}/${1}" "${COIN_PENDING_DIR}/${1}.tmp" 2>/dev/null; busybox sync 2>/dev/null; }

# ── Below-minimum-tier coin banking ──────────────────────────────────────────
# When a coin session's total (see the greedy calculator below) doesn't reach
# even the cheapest configured rate tier, none of it converts to time — that
# money used to just be gone from the customer's perspective (still recorded
# as income, just with nothing to show for it). This file carries that
# leftover forward per-MAC so the next coin top-up picks up where the last
# one left off instead of losing it. Reconciled across MAC-randomization
# reconnects by macfix.sh's mf_reconcile() (MACFIX_BANK_FILE — same physical
# file, path duplicated there the same way USERS_FILE's path already is).
COIN_BANK_FILE="/lmepisowifi/hotspot_data/coin_bank.txt"
# See lmehspt.sh's AUTO_PAUSED_FILE comment — cleared below whenever a
# top-up stacks coin time onto a paused session, since that session is no
# longer paused (whatever originally paused it no longer applies).
AUTO_PAUSED_FILE="/lmepisowifi/hotspot_data/auto_paused.txt"

# Currently banked pesos for $1 (a MAC) — empty if none. Call inside _lock.
_bank_get() {
    [ -f "$COIN_BANK_FILE" ] || return 0
    $BB awk -v m="$1" '$1==m{print $2; exit}' "$COIN_BANK_FILE"
}

# Replaces $1 (MAC)'s banked amount with $2 pesos, dropping the row
# entirely once it reaches 0 rather than leaving a stale "MAC 0" line
# around forever. Same exclude-then-recommit idiom as
# _users_file_stage_excl elsewhere in this file. Call inside _lock.
_bank_set() {
    local mac="$1" amt="${2:-0}"
    ! type _flash_room >/dev/null 2>&1 || _flash_room || return 1
    case "$amt" in ''|*[!0-9]*) amt=0 ;; esac
    mkdir -p /lmepisowifi/hotspot_data 2>/dev/null
    $BB grep -v "^${mac} " "$COIN_BANK_FILE" > "${COIN_BANK_FILE}.tmp" 2>/dev/null
    [ "$amt" -gt 0 ] && printf '%s %s\n' "$mac" "$amt" >> "${COIN_BANK_FILE}.tmp"
    mv "${COIN_BANK_FILE}.tmp" "$COIN_BANK_FILE"
    # MAC-to-pesos, same sensitivity class as macfix.sh's own data files -
    # mv carries over the .tmp file's mode, not the old file's, so this
    # has to be re-applied on every write, not just once at creation.
    chmod 600 "$COIN_BANK_FILE" 2>/dev/null
    # Rename is atomic/crash-consistent on ubifs, but that says nothing about
    # whether this write has actually reached NAND yet vs. still sitting dirty
    # in the page cache. Force it out now so a power-cut/crash right after a
    # customer's banked balance is spent can't roll COIN_BANK_FILE back to the
    # pre-spend amount on the next boot (same reasoning as _users_file_commit).
    busybox sync 2>/dev/null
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
                rm -f /tmp/hotspot_session.lock/pid 2>/dev/null
                rmdir /tmp/hotspot_session.lock 2>/dev/null
            else
                _HPID=$(cat /tmp/hotspot_session.lock/pid 2>/dev/null)
                if [ -z "$_HPID" ] || ! kill -0 "$_HPID" 2>/dev/null; then
                    rm -f /tmp/hotspot_session.lock/pid 2>/dev/null
                    rmdir /tmp/hotspot_session.lock 2>/dev/null
                fi
            fi
        fi
        sleep 0.1 2>/dev/null || sleep 1
        i=$((i + 1))
    done
    echo $$ > /tmp/hotspot_session.lock/pid 2>/dev/null
    _LK=1
    trap _unlock EXIT INT TERM
}

# Stages "${USERS_FILE}.tmp" with every line except the one starting "$1 ",
# WITHOUT committing it - the caller appends its replacement line (grant/
# extend/pause) directly into that same tmp file, then calls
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
    grep -v "^${mac} " "$USERS_FILE" > "${USERS_FILE}.tmp" 2>/dev/null || rc=$?
    if [ "$existed" -eq 1 ] && [ "$rc" -gt 1 ]; then
        rm -f "${USERS_FILE}.tmp" 2>/dev/null
        logger -t lmehspt "users.txt: refused overwrite after read error (rc=$rc) - kept existing file" 2>/dev/null
        return 1
    fi
    return 0
}
# Commits a staged "${USERS_FILE}.tmp" via a single atomic mv, so the
# empty-expected marker is evaluated exactly once against the file's true
# final content for this operation (exclusion + replacement together) -
# never against a transient mid-operation state that a separate later
# append could still change out from under it.
_users_file_commit() {
    mv "${USERS_FILE}.tmp" "$USERS_FILE"
    # Same reasoning as macfix.sh's MACFIX_MAP_FILE/MACFIX_LOG_FILE: this
    # file links a real customer MAC to a balance/status, so it shouldn't
    # be left world-readable by whatever the process umask happens to be.
    # mv doesn't inherit the destination's old mode - it carries over
    # whatever mode the just-written .tmp file had - so this has to be
    # re-applied after every commit, not just once at creation.
    chmod 600 "$USERS_FILE" 2>/dev/null
    # Rename is atomic/crash-consistent on ubifs, but that only guarantees
    # you never see a half-written file - it says nothing about whether
    # this specific write has actually reached the NAND yet vs. still
    # sitting dirty in the page cache. Force it out now so a power-cut
    # moments after a coin grant can't silently roll this request back.
    busybox sync 2>/dev/null
    if [ -s "$USERS_FILE" ]; then rm -f /lmepisowifi/hotspot_data/.users_empty 2>/dev/null; else : > /lmepisowifi/hotspot_data/.users_empty 2>/dev/null; busybox sync 2>/dev/null; fi
}

_fmt_secs() {
    # Guard against blank or empty variables
    local s="${1:-0}"
    
    # Strip negative signs if present
    s="${s#-}"
    
    # Force to 0 if containing non-numeric characters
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

# --- 4. Send Correct HTTP Headers ---
printf 'Content-Type: application/json\r\n'
printf 'Cache-Control: no-cache, no-store\r\n'
printf '\r\n'

# ── LOCAL BOOT-REPLAY MODE ───────────────────────────────────────────────────
# startup.sh replays power-outage sessions from non-volatile flash on boot by
# execing THIS script directly (not over HTTP) so it can reuse the exact same
# grant/extend logic below with zero duplication. A direct CLI/exec invocation
# has an EMPTY $REMOTE_ADDR (boa always sets it for a real network request), so
# LOCAL_REPLAY can only ever be true for something already running as root on
# the box — a network attacker can neither set COIN_BOOT_REPLAY nor blank out
# REMOTE_ADDR. In this mode the params come from the environment and the
# network guards below are skipped, but the PSK signature is STILL verified
# (defense in depth) exactly as in the normal recover path.
LOCAL_REPLAY=0
if [ "$COIN_BOOT_REPLAY" = "1" ] && [ -z "$REMOTE_ADDR" ]; then
    LOCAL_REPLAY=1
fi

if [ "$LOCAL_REPLAY" != "1" ]; then
    # --- Guard 1: Only requests from a configured NodeMCU's IP are processed ---
    # Identify WHICH unit is calling by matching its source IP against the
    # registry — the same "who is this" signal the single-node version used,
    # generalized from one hardcoded address to every configured node.
    CALL_NODE=""
    for _nid in $(_node_ids); do
        [ "$(_node_field "$_nid" 3)" = "$REMOTE_ADDR" ] && { CALL_NODE="$_nid"; break; }
    done
    [ -n "$CALL_NODE" ] || _err "Forbidden"
    N_MAC=$(_node_field "$CALL_NODE" 4)

    # --- Guard 2: Verify NodeMCU MAC via ARP (fail closed) ---
    EXPECTED_MAC=$(printf '%s' "$N_MAC" | tr -d ':' | tr 'A-F' 'a-f' | \
        sed 's/\(..\)\(..\)\(..\)\(..\)\(..\)\(..\)/\1:\2:\3:\4:\5:\6/')
    CALLER_MAC=$(awk -v ip="$REMOTE_ADDR" '$1==ip {print tolower($4); exit}' /proc/net/arp 2>/dev/null)
    if [ -z "$CALLER_MAC" ]; then
        # Cache miss (e.g. stale/expired ARP entry) — force a resolution
        # attempt before deciding anything. Silently falling through to
        # Guard 1's source-IP-only check here would make this endpoint
        # spoofable by anyone on the shared LAN segment; a missing ARP
        # entry must be treated the same as a mismatched one, not skipped.
        ping -c 1 -W 1 "$REMOTE_ADDR" >/dev/null 2>&1
        CALLER_MAC=$(awk -v ip="$REMOTE_ADDR" '$1==ip {print tolower($4); exit}' /proc/net/arp 2>/dev/null)
    fi
    [ -n "$CALLER_MAC" ] && [ "$CALLER_MAC" = "$EXPECTED_MAC" ] || _err "MAC mismatch"

    [ "$REQUEST_METHOD" = "POST" ] || _err "POST required"

    BODY=""
    [ -n "$CONTENT_LENGTH" ] && [ "$CONTENT_LENGTH" -gt 0 ] 2>/dev/null && \
        BODY=$(head -c "$CONTENT_LENGTH")
    [ -n "$BODY" ] || _err "Empty body"
fi

_post() {
    printf '%s' "$BODY" | tr '&' '\n' | grep "^${1}=" | sed 's/^[^=]*=//' | head -1
}

if [ "$LOCAL_REPLAY" = "1" ]; then
    # Params supplied by startup.sh via the environment; always a recovery grant.
    SID="$SID"
    AMOUNT="$AMOUNT"
    SIG="$SIG"
    RECOVER=1
    RECOVER_MAC="$RECOVER_MAC"
    CALL_NODE="${NODE_ID:-1}"
else
    SID=$(_post "sid")
    AMOUNT=$(_post "amount")
    SIG=$(_post "sig")
    RECOVER=$(_post "recover")   # "1" when NodeMCU is replaying a power-outage session on boot
    RECOVER_MAC=$(_post "mac")   # paying client's MAC, only trusted in recovery mode
fi
N_PSK=$(_node_field "$CALL_NODE" 6)

[ -n "$SID" ] && [ -n "$AMOUNT" ] && [ -n "$SIG" ] || _err "Missing params"
printf '%s' "$SID"    | grep -qE '^[0-9a-f]{16}$' || _err "Invalid sid"
printf '%s' "$AMOUNT" | grep -qE '^[0-9]+$'        || _err "Invalid amount"

SESSION_PATH="/tmp/coin_sessions/${SID}"
RESULT_PATH="/tmp/coin_sessions/${SID}.result"
GOT_PATH="/tmp/coin_sessions/${SID}.got.result"      # how many pesos of this session were credited (the .result has what was spent, with saved coins)
# More coins in the signed recovery report than were credited: the router restarted while the customer was inserting.
_more_coins() {
    _GOT=$(cat "$GOT_PATH" 2>/dev/null); case "$_GOT" in ''|*[!0-9]*) return 1 ;; esac
    [ "$RECOVER" = 1 ] && [ "$AMOUNT" -gt "$_GOT" ]
}
NOW=$(awk '{print int($1)}' /proc/uptime)

if [ "$RECOVER" = "1" ]; then
    # ── POWER-OUTAGE RECOVERY PATH ──────────────────────────────────────
    # A blackout wiped both the NodeMCU RAM total AND the portal's /tmp
    # bookkeeping, but the NodeMCU mirrored the session to its flash and is
    # now replaying it on boot. There is therefore NO session file to read
    # the MAC from, so the MAC is carried in the POST and folded into the
    # signature: sig = md5(PSK:SID:AMOUNT:MAC:recover). Because the PSK is
    # secret, only the real NodeMCU can produce this — a LAN attacker can't
    # forge a grant. We validate the MAC shape, then jump straight to the
    # grant/extend logic below.
    printf '%s' "$RECOVER_MAC" | grep -qE '^[0-9a-f:]{17}$' || _err "Invalid mac"
    R_EXP_SIG=$(_md5 "${N_PSK}:${SID}:${AMOUNT}:${RECOVER_MAC}:recover")
    [ "$SIG" = "$R_EXP_SIG" ] || _err "Bad sig"

    # Idempotency: if this exact recovery SID was already credited (NodeMCU
    # retried on a later boot before clearing its flash), don't double-grant.
    if [ -f "$RESULT_PATH" ] && ! _more_coins; then
        PREV_MIN=$(awk '{print $2}' "$RESULT_PATH")
        _clear_pending "$SID"   # already credited → mirror no longer needed
        _PB=""; [ "$XT" = 1 ] && _PB=",\"data_bytes\":$(awk '{print $3+0}' "$RESULT_PATH")"
        _ok "{\"ok\":true,\"minutes\":${PREV_MIN},\"duplicate\":true,\"recovered\":true${_PB}}"
    fi

    CLIENT_MAC="$RECOVER_MAC"
    # The NodeMCU knows the address the session began with. When the phone changed it since, the session file has the new one (macfix.sh).
    if [ -f "$SESSION_PATH" ]; then
        _SM=$(awk '{print $1; exit}' "$SESSION_PATH")
        printf '%s' "$_SM" | grep -qE '^[0-9a-f:]{17}$' && CLIENT_MAC=$_SM
    fi
    # A recovery with no coins is meaningless — nothing to restore.
    [ "${AMOUNT:-0}" -gt 0 ] || { _clear_pending "$SID"; _ok "{\"ok\":true,\"amount\":0,\"minutes\":0,\"recovered\":true${_DSUF}}"; }
else
    # ── NORMAL END-OF-SESSION PATH ──────────────────────────────────────
    # --- Guard 3: Verify PSK-based signature ---
    EXP_SIG=$(_md5 "${N_PSK}:${SID}:${AMOUNT}:end")
    [ "$SIG" = "$EXP_SIG" ] || _err "Bad sig"

    [ -f "$SESSION_PATH" ] || _err "Session not found"

    if [ -f "$RESULT_PATH" ]; then
        PREV_MIN=$(awk '{print $2}' "$RESULT_PATH")
        _clear_pending "$SID"
        _PB=""; [ "$XT" = 1 ] && _PB=",\"data_bytes\":$(awk '{print $3+0}' "$RESULT_PATH")"
        _ok "{\"ok\":true,\"minutes\":${PREV_MIN},\"duplicate\":true${_PB}}"
    fi

    # --- Guard 4: Reject stale replays ---
    # When the customer closed the page, the NodeMCU waits 5 minutes for it to come back before it reports. Refused, such a session never counted
    # as a strike, and a NodeMCU without the recovery report lost its coins.
    LAST_SEEN=$(awk '{print ($3==""?$2:$3)}' "$SESSION_PATH")
    SESSION_AGE=$(( NOW - LAST_SEEN ))
    [ "$SESSION_AGE" -le $(( COIN_TIMEOUT + 60 + ${COIN_RECONNECT_GRACE:-300} )) ] || _err "Session expired"

    CLIENT_MAC=$(awk '{print $1}' "$SESSION_PATH")
fi

# Anti-troll: a session that got no coin and gave nothing counts as a strike; coin.sh refuses a new session after COIN_STRIKE_THRESHOLD of them, for
# COIN_COOLDOWN seconds. A coin, a grant or a conversion clears them.
_strike_clear() {
    $BB grep -q "^$CLIENT_MAC " /tmp/coin_strikes.txt 2>/dev/null || return 0
    $BB grep -v "^$CLIENT_MAC " /tmp/coin_strikes.txt > /tmp/cs.tmp 2>/dev/null
    $BB mv /tmp/cs.tmp /tmp/coin_strikes.txt
    $BB chmod 600 /tmp/coin_strikes.txt 2>/dev/null
}
_strike_add() {
    [ "${COIN_STRIKE_ENABLED:-1}" = "1" ] || return 0
    STRIKES=$($BB grep "^$CLIENT_MAC " /tmp/coin_strikes.txt 2>/dev/null | $BB awk '{print $2}')
    STRIKES=$(( ${STRIKES:-0} + 1 ))
    $BB grep -v "^$CLIENT_MAC " /tmp/coin_strikes.txt > /tmp/cs.tmp 2>/dev/null
    printf '%s %s %s\n' "$CLIENT_MAC" "$STRIKES" "$NOW" >> /tmp/cs.tmp
    $BB mv /tmp/cs.tmp /tmp/coin_strikes.txt
    $BB chmod 600 /tmp/coin_strikes.txt 2>/dev/null

    # Notify once when suspension is first triggered (strikes exactly == threshold)
    _ST=${COIN_STRIKE_THRESHOLD:-3}
    _CD=${COIN_COOLDOWN:-300}
    if [ "$STRIKES" -eq "$_ST" ]; then
        _CD_MINS=$(( _CD / 60 ))
        _SUSP_MSG=$(tpl_render "$TPL_ANTI_TROLL" \
            mac "$CLIENT_MAC" strikes "$STRIKES" strikemax "$_ST" cooldownmins "$_CD_MINS")
        ( /lmepisowifi/hotspot/notify.sh "$_SUSP_MSG" "" anti_troll >/dev/null 2>&1 </dev/null & )
    fi
}

if [ "${AMOUNT:-0}" -eq 0 ]; then
    # A session ending with literally zero coins THIS time is only a true
    # no-op when the customer
    # also has nothing sitting in the coin bank. Otherwise this is just a
    # customer cashing in a pre-existing banked balance (e.g. rescued by
    # coin.sh's RESUME_NODEMCU_OFFLINE/stale-lock paths, which bank coins
    # directly without ever routing through here) by pressing Done on a
    # fresh session they didn't feed any new coins into. Bouncing that with
    # "0 minutes" here denies time they already paid for. (Whether it is a
    # strike is decided below, once we know what the banked coins bought.) Peek at the bank now (outside _lock — this is
    # only a branch decision; the authoritative, lock-protected read still
    # happens below where it's actually spent) and fall through to the
    # normal fold/grant logic whenever it's nonzero.
    _PEEK_BANKED=$(_bank_get "$CLIENT_MAC")
    case "$_PEEK_BANKED" in ''|*[!0-9]*) _PEEK_BANKED=0 ;; esac

    if [ "$_PEEK_BANKED" -eq 0 ]; then
        _strike_add

        if [ "$XT" = 1 ]; then printf '0 0 0 grant\n' > "$RESULT_PATH"; else printf '0 0\n' > "$RESULT_PATH"; fi
        rm -f "$SESSION_PATH" "${SESSION_PATH}.miss" "${SESSION_PATH}.amt" "${SESSION_PATH}.rem" "/tmp/coin_lock_${CALL_NODE}"
        _clear_pending "$SID"
        _ok "{\"ok\":true,\"amount\":0,\"minutes\":0${_DSUF}}"
    fi
    # else: fall through — the banked balance gets folded and evaluated
    # against the rate tiers below, same as any other top-up.
fi

# Fold in whatever's already banked for this MAC (see COIN_BANK_FILE above)
# before converting to time, so a customer topping up in small increments
# gets credited once the RUNNING TOTAL crosses a tier — instead of every
# top-up being evaluated, and lost, in isolation. Wrapped in the same lock
# used below for the session/users grant so a below-tier top-up racing
# against another request for the same MAC can't read a stale balance.
_lock
# Again, now that nobody else can write it: a NodeMCU that got no answer in time sends the report a second time, and the page's rescue may run at the
# same moment. Both passed the test above, and the coins were credited twice.
_REPORTED=$AMOUNT
if [ -f "$RESULT_PATH" ] && _more_coins; then
    AMOUNT=$(( AMOUNT - _GOT ))
elif [ -f "$RESULT_PATH" ]; then
    _unlock
    PREV_MIN=$(awk '{print $2+0}' "$RESULT_PATH")
    _PB=""; [ "$XT" = 1 ] && _PB=",\"data_bytes\":$(awk '{print $3+0}' "$RESULT_PATH")"
    _ok "{\"ok\":true,\"minutes\":${PREV_MIN:-0},\"duplicate\":true${_PB}}"
fi
BANKED=$(_bank_get "$CLIENT_MAC")
case "$BANKED" in ''|*[!0-9]*) BANKED=0 ;; esac
TOTAL_FOR_TIME=$(( BANKED + AMOUNT ))

_MB=$(printf '%s %s\n' "$COIN_RATES" "$TOTAL_FOR_TIME" | awk '
{
    amt=$NF; n=NF-1
    for(i=1;i<=n;i++){split($i,a,":");pesos[i]=a[1]+0;mins[i]=a[2]+0;vals[i]=a[3]+0}
    for(i=1;i<n;i++) for(j=i+1;j<=n;j++)
        if(pesos[j]>pesos[i]){
            tp=pesos[i];pesos[i]=pesos[j];pesos[j]=tp
            tm=mins[i]; mins[i]=mins[j]; mins[j]=tm
            tv=vals[i]; vals[i]=vals[j]; vals[j]=tv
        }
rem=amt+0; total=0; expmins=0; totval=0
    for(i=1;i<=n;i++) if(pesos[i]>0){
        c=int(rem/pesos[i])
        if(c>0){
            total+=c*mins[i]; rem-=c*pesos[i]
            if(vals[i]>0){
                expmins+=c*mins[i]
                totval+=c*vals[i]
            }
        }
    }
    print total, rem, expmins, totval
}')
MINUTES=$(printf '%s' "$_MB" | awk '{print $1}')
BANK_AFTER=$(printf '%s' "$_MB" | awk '{print $2}')
EXP_MINUTES=$(printf '%s' "$_MB" | awk '{print $3}')
VALID_MINUTES=$(printf '%s' "$_MB" | awk '{print $4}')

# ---- Which rate types exist decides what this session buys (spec 8.3, A-17 to A-20) ----
#   time only (or neither): the path above, unchanged.
#   data only:  the same fold over DATA_RATES; the grant is grant_data (datalib.sh) below.
#   both:       grant NOTHING. The whole total stays banked, the .result marker says "choose", and the customer picks time or data
#               through coin.sh's convert, which runs the greedy once on the full amount (A-20).
MODE=grant; DBYTES=0; DEXP=0; DVALID=0; DATA_GRANTED=0; DATA_NOTE=""
if [ "$ASK" = 1 ]; then
    MODE=choose; MINUTES=0; EXP_MINUTES=0; VALID_MINUTES=0; BANK_AFTER=$TOTAL_FOR_TIME
elif [ "$DATA_ON" = 1 ]; then
    if [ "$TIME_ON" = 1 ]; then
        MODE=choose; MINUTES=0; EXP_MINUTES=0; VALID_MINUTES=0; BANK_AFTER=$TOTAL_FOR_TIME
    else
        set -- $(_greedy data "$DATA_RATES" "$TOTAL_FOR_TIME")
        DBYTES=${1:-0}; BANK_AFTER=${2:-$TOTAL_FOR_TIME}; DEXP=${3:-0}; DVALID=${4:-0}
        MINUTES=0; EXP_MINUTES=0; VALID_MINUTES=0
    fi
fi

# No coin, and the banked ones bought nothing: a strike, as without banked coins. One banked peso used to be enough to open the slot again and again,
# without end. "choose" counts too, because the portal offers the conversion without the coin slot.
if [ "${AMOUNT:-0}" -gt 0 ]; then _strike_clear
elif [ "${MINUTES:-0}" -eq 0 ] && [ "${DBYTES:-0}" = 0 ]; then _strike_add; fi

# Whatever's left over (0 once TOTAL_FOR_TIME exactly covers whole tiers)
# REPLACES the pre-top-up balance rather than adding to it — BANKED was
# already folded into TOTAL_FOR_TIME above, so re-adding it here would
# double-count it.
if ! _bank_set "$CLIENT_MAC" "$BANK_AFTER" && [ "$BANK_AFTER" != "$BANKED" ]; then
    # Nothing is credited yet: the NodeMCU keeps the coins and asks again
    _unlock
    _err "try_again"
fi

# Total pesos that actually earned THIS grant — the pre-existing banked
# balance plus whatever landed this session, minus whatever still didn't
# reach a tier and rolled forward again (BANK_AFTER). Used for reporting
# (the Telegram new-sale message + the amount handed back through poll's
# "complete" status) instead of $AMOUNT alone, which is only the fraction
# that happened to be inserted in THIS particular session — a customer
# topping up an earlier below-minimum balance would otherwise see e.g.
# "₱1" reported for a sale that actually took ₱2 (₱1 banked + ₱1 just
# inserted) to reach the rate.
CONSUMED=$(( TOTAL_FOR_TIME - BANK_AFTER ))
[ "$MODE" = choose ] && CONSUMED=$TOTAL_FOR_TIME   # A-18: in choose mode the marker's first field is the banked total

# --- Grant or extend session (3-COLUMN AWARE) ---
if [ "${MINUTES:-0}" -gt 0 ]; then
    _strike_clear

    SECS=$(( MINUTES * 60 ))
    EXISTING=$(grep "^$CLIENT_MAC " "$SESSION_FILE" 2>/dev/null | head -1)
    [ -n "$EXISTING" ] || ! type users_orphan_to_paused >/dev/null 2>&1 || users_orphan_to_paused "$CLIENT_MAC"
    PAUSED=$(grep "^$CLIENT_MAC paused " "$USERS_FILE" 2>/dev/null | head -1)
    # Paused time whose "Valid" limit has passed is gone, as with a voucher or a Resume (login.sh). rv_grant below drops its row.
    if [ -n "$PAUSED" ] && [ -z "$EXISTING" ] && type rv_peek_forfeit >/dev/null 2>&1; then
        rv_peek_forfeit "$CLIENT_MAC" "$NOW"
        [ "${RV_FORFEITABLE:-0}" -gt 0 ] && PAUSED=$(printf '%s' "$PAUSED" | awk -v f="$RV_FORFEITABLE" '{ r = $3 - f; t = ($4 == "" ? $3 : $4) - f; if (r > 0) printf "%s paused %d %d", $1, r, (t < r ? r : t) }')
    fi
    # A customer who is running DATA keeps running data: a time purchase is balance-only (A-19, D-8). Only reachable when a data session exists.
    BALANCE_ONLY=0
    [ -s "$DATA_ACTIVE_FILE" ] && [ -z "$EXISTING" ] && $BB grep -q "^$CLIENT_MAC " "$DATA_ACTIVE_FILE" 2>/dev/null && BALANCE_ONLY=1

    if [ -n "$EXISTING" ]; then
        OLD_EXP=$(printf '%s' "$EXISTING" | awk '{print $2}')
        OLD_TOTAL=$(printf '%s' "$EXISTING" | awk '{print $3}')
        [ -z "$OLD_TOTAL" ] && OLD_TOTAL=$(( OLD_EXP - NOW ))

        if [ "$OLD_EXP" -gt "$NOW" ]; then
            NEW_EXP=$(( OLD_EXP + SECS ))
            NEW_TOTAL=$(( OLD_TOTAL + SECS ))
        else
            NEW_EXP=$(( NOW + SECS ))
            NEW_TOTAL=$SECS
        fi
        grep -v "^$CLIENT_MAC " "$SESSION_FILE" > "${SESSION_FILE}.tmp" 2>/dev/null
        printf '%s %s %s\n' "$CLIENT_MAC" "$NEW_EXP" "$NEW_TOTAL" >> "${SESSION_FILE}.tmp"
        mv "${SESSION_FILE}.tmp" "$SESSION_FILE"
        chmod 600 "$SESSION_FILE" 2>/dev/null
    elif [ "$BALANCE_ONLY" = 1 ]; then
        # No SESSION_FILE row, no firewall rule: the time goes onto the PAUSED row (or creates one) and stays frozen (spec 8.3 rule 3).
        PAUSED_REM=0; PAUSED_TOT=0
        if [ -n "$PAUSED" ]; then
            PAUSED_REM=$(printf '%s' "$PAUSED" | awk '{print $3+0}')
            PAUSED_TOT=$(printf '%s' "$PAUSED" | awk '{print $4+0}')
            [ "$PAUSED_TOT" -ge "$PAUSED_REM" ] || PAUSED_TOT=$PAUSED_REM
        fi
        SECS=$(( SECS + PAUSED_REM ))
        NEW_TOTAL=$(( PAUSED_TOT + (MINUTES * 60) ))
        NEW_EXP=$(( NOW + SECS ))
        if _users_file_stage_excl "$CLIENT_MAC"; then
            printf '%s paused %s %s %s\n' "$CLIENT_MAC" "$SECS" "$NEW_TOTAL" "$(_fmt_secs "$SECS")" >> "${USERS_FILE}.tmp"
            _users_file_commit
        fi
    else
        # Correctly stack coin time onto paused sessions
        if [ -n "$PAUSED" ]; then
            PAUSED_REM=$(printf '%s' "$PAUSED" | awk '{print $3}')
            PAUSED_TOT=$(printf '%s' "$PAUSED" | awk '{print $4}')
            [ -z "$PAUSED_TOT" ] && PAUSED_TOT=$PAUSED_REM

            SECS=$(( SECS + PAUSED_REM ))
            NEW_TOTAL=$(( PAUSED_TOT + (MINUTES * 60) ))
        else
            NEW_TOTAL=$SECS
        fi

        NEW_EXP=$(( NOW + SECS ))
        printf '%s %s %s\n' "$CLIENT_MAC" "$NEW_EXP" "$NEW_TOTAL" >> "$SESSION_FILE"
        chmod 600 "$SESSION_FILE" 2>/dev/null
        iptables -t nat -I HOTSPOT 1 -m mac --mac-source "$CLIENT_MAC" -j RETURN 2>/dev/null
        iptables -t filter -I HOTSPOT_FWD 1 -m mac --mac-source "$CLIENT_MAC" -j ACCEPT 2>/dev/null
    fi

    # Immediately write state to persistent Flash database as 'active'
    N_REMAIN=$(( NEW_EXP - NOW ))
    if [ "$BALANCE_ONLY" != 1 ] && _users_file_stage_excl "$CLIENT_MAC"; then
        printf '%s active %s %s %s\n' "$CLIENT_MAC" "$N_REMAIN" "$NEW_TOTAL" "$(_fmt_secs "$N_REMAIN")" >> "${USERS_FILE}.tmp"
        _users_file_commit
    fi
    # No longer paused if it was — see AUTO_PAUSED_FILE's declaration above.
    [ -f "$AUTO_PAUSED_FILE" ] && { grep -vx "$CLIENT_MAC" "$AUTO_PAUSED_FILE" > /tmp/coin_ap.tmp 2>/dev/null; mv /tmp/coin_ap.tmp "$AUTO_PAUSED_FILE"; }

    # Merge this grant's expiring portion (if the rate tier(s) it came from
    # carry a validity window) into the customer's rate-validity bucket —
    # see ratevalidity.sh. A purchase with no validity at all (the common
    # case for existing/legacy rates) leaves the bucket untouched beyond
    # resolving whatever was already there.
    _RV_MODE=""; [ "$BALANCE_ONLY" = 1 ] && _RV_MODE=frozen
    rv_grant "$CLIENT_MAC" "$(( ${EXP_MINUTES:-0} * 60 ))" "$(( ${VALID_MINUTES:-0} * 60 ))" "$NOW" $_RV_MODE
fi

# LASTMODE=time (spec 1.2 rule 6, 6.4.4 path A step 5, S6-8): a TIME session starts while this MAC holds a DATA_FILE row, so the customer now runs time and
# a later Resume must pick time first. Field 4 of that one row only; REMAIN and TOTAL are written back as read. Best effort: a short DATA_LOCK wait (1 s), the
# guarded stage and commit of datalib.sh, and any failure is logged and NEVER blocks the grant. No row, no file, no library: it returns at once, no fork.
_cr_lastmode_time() {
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
# A time purchase that starts or extends a LIVE session while the customer holds a data row (a data rate removed later, or a leftover balance): time is now the
# mode it runs (spec 1.2 rule 6). A balance-only purchase (the customer runs data) leaves LASTMODE alone.
[ "${MINUTES:-0}" -gt 0 ] && [ "${BALANCE_ONLY:-0}" != 1 ] && _cr_lastmode_time

# --- Data grant (spec 8.3 rules 4 and 5; A-19). Only when a data rate exists and the greedy reached a tier. ---
# grant_data (datalib.sh) credits, merges the expiring bucket (rvd_grant) and, for RESUME, starts the session. RESUME unless the customer is
# running TIME: then the purchase is balance-only and the running mode is never changed under them (A-19, D-8).
case "$DBYTES" in 0|'') ;; *)
    _strike_clear
    _GM=RESUME
    $BB grep -q "^$CLIENT_MAC " "$SESSION_FILE" 2>/dev/null && _GM=BALANCE_ONLY
    # Hold DATA_LOCK around the grant with a BOUNDED wait (5 s). datalib's contract: a caller that holds it keeps it throughout and the rvd_* calls
    # inside grant_data then do not wait for it. Without this, rvd_resolve's own unbounded data_lock could keep this CGI, and the session _lock it
    # holds, waiting up to the 30 s failsafe. Lock order: _lock, then DATA_LOCK (spec 8.3 rule 4).
    _GOT=0; DATA_GRANT_REASON=""
    if type grant_data >/dev/null 2>&1 && type data_lock >/dev/null 2>&1; then
        if data_lock "${DATA_CGI_POLLS:-50}"; then
            grant_data "$CLIENT_MAC" "$DBYTES" "$DEXP" "$DVALID" "$_GM" && _GOT=1
            data_unlock
        else
            DATA_GRANT_REASON=lock
        fi
    fi
    if [ "$_GOT" = 1 ]; then
        DATA_GRANTED=1
        [ "$_GM" = BALANCE_ONLY ] && DATA_NOTE=balance_only
    else
        case "${DATA_GRANT_REASON:-}" in
            no_class|whitelisted|rules)
                # credited and PAUSED: the coins are spent on a real balance the customer can resume from the portal (spec 6.4.4 path D)
                DATA_GRANTED=1; DATA_NOTE="${DATA_GRANT_REASON}" ;;
            *)
                # NOTHING was credited: give the coins back and let the NodeMCU retry. Its session file and non-volatile mirror are untouched,
                # so a retry starts from the same state (the sketch keeps the result queued and retries it: every 5 s for its first
                # attempts, then every 20 s, for up to 10 minutes; "try_again" is not a final refusal, so it does not drop the result).
                _bank_set "$CLIENT_MAC" "$BANKED"
                logger -t coin_result "grant_data failed (${DATA_GRANT_REASON:-no_lib}): coins returned, NodeMCU will retry" 2>/dev/null
                _unlock
                _err "try_again" ;;
        esac
    fi ;;
esac
# Credited. The marker and the end of the flash mirror belong into the same lock: until they are written, a second report or a power cut (boot replay)
# would credit these coins again.
# AMOUNT MINUTES BYTES MODE (A-18). A time-only install keeps the two-field marker exactly as before; coin.sh reads a missing field as 0 / grant.
if [ "$XT" = 1 ]; then printf '%s %s %s %s\n' "$CONSUMED" "$MINUTES" "$DBYTES" "$MODE" > "$RESULT_PATH"; else printf '%s %s\n' "$CONSUMED" "$MINUTES" > "$RESULT_PATH"; fi
printf '%s\n' "$_REPORTED" > "$GOT_PATH"
_clear_pending "$SID"
_unlock

# --- Income tracking + coin-sale notification ----------------------------
if [ "${AMOUNT:-0}" -gt 0 ]; then
    # Record revenue first so income.sh get returns updated totals
    /lmepisowifi/hotspot/income.sh add "$AMOUNT" >/dev/null 2>&1

    # Format seconds as Xd Xh Xm (omit leading zero components)
    _fmt_dhm() {
        awk -v s="$1" 'BEGIN{
            s=int(s); if(s<0)s=0
            d=int(s/86400); s=s%86400
            h=int(s/3600);  s=s%3600
            m=int(s/60)
            out=""; sep=""
            if(d>0){out=out sep d"d"; sep=" "}
            if(h>0||d>0){out=out sep h"h"; sep=" "}
            out=out sep m"m"
            print out
        }'
    }

    if [ "${MINUTES:-0}" -gt 0 ]; then
        # Fetch updated income totals
        _INCOME=$(/lmepisowifi/hotspot/income.sh get 2>/dev/null)
        _I_D=$(printf '%s' "$_INCOME" | awk -F'"daily":'   '{split($2,a,"[,}]"); print a[1]+0}')
        _I_M=$(printf '%s' "$_INCOME" | awk -F'"monthly":' '{split($2,a,"[,}]"); print a[1]+0}')
        _I_Y=$(printf '%s' "$_INCOME" | awk -F'"yearly":'  '{split($2,a,"[,}]"); print a[1]+0}')

        # Active sessions count (includes this session, already written)
        _ACTIVE=$($BB grep -c '.' "$SESSION_FILE" 2>/dev/null)
        [ -n "$_ACTIVE" ] || _ACTIVE=0
        # running data sessions are active users too (spec 8.1 #15, 8.3 rule 8); no data session, no extra fork
        if [ -s "$DATA_ACTIVE_FILE" ]; then _DA=$($BB grep -c '.' "$DATA_ACTIVE_FILE" 2>/dev/null); case "$_DA" in ''|*[!0-9]*) ;; *) _ACTIVE=$(( _ACTIVE + _DA )) ;; esac; fi

        # NTP-synced system time
        _DT=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)

        N_REMAIN=$(( NEW_EXP - NOW ))
        N_MSG=$(tpl_render "$TPL_NEW_SALE" \
            totaltime "$(_fmt_dhm ${NEW_TOTAL:-0})" \
            addedtime "$(_fmt_dhm $(( MINUTES * 60 )))" \
            remainingtime "$(_fmt_dhm ${N_REMAIN:-0})" \
            insertcoinamt "$CONSUMED" \
            mac "$CLIENT_MAC" \
            nodemcu "$(_node_label "$CALL_NODE")" \
            activeusrcount "${_ACTIVE:-0}" \
            dailyamt "${_I_D:-0}" \
            monthlyamt "${_I_M:-0}" \
            yearlyamt "${_I_Y:-0}" \
            date "$_DT")
        N_EVT="new_sale"
    elif [ "$DATA_GRANTED" = 1 ] && [ -n "${TPL_DATA_NEW_SALE:-}" ]; then
        # Data sale: its own text (TPL_DATA_NEW_SALE, notify_templates.sh). Revenue is recorded once, above, at insertion (8.3 rule 8).
        _INCOME=$(/lmepisowifi/hotspot/income.sh get 2>/dev/null)
        _I_D=$(printf '%s' "$_INCOME" | awk -F'"daily":'   '{split($2,a,"[,}]"); print a[1]+0}')
        _I_M=$(printf '%s' "$_INCOME" | awk -F'"monthly":' '{split($2,a,"[,}]"); print a[1]+0}')
        _I_Y=$(printf '%s' "$_INCOME" | awk -F'"yearly":'  '{split($2,a,"[,}]"); print a[1]+0}')
        _DAa=$($BB grep -c '.' "$SESSION_FILE" 2>/dev/null); _DAb=$($BB grep -c '.' "$DATA_ACTIVE_FILE" 2>/dev/null)   # a missing file prints nothing: default each to 0
        _ACTIVE=$(( ${_DAa:-0} + ${_DAb:-0} ))
        _DAF="$DATA_ACTIVE_FILE"; [ -f "$_DAF" ] || _DAF=/dev/null     # a missing file would stop awk (BusyBox: fatal), and the number would read 0
        _DFF="$DATA_FILE"; [ -f "$_DFF" ] || _DFF=/dev/null
        _DRM=$($BB awk -v m="$CLIENT_MAC" 'FILENAME == ARGV[1] { if ($1 == m) { r = $5; f = 1 } next } !f && $1 == m { r = $2 } END { printf "%.0f", r + 0 }' "$_DAF" "$_DFF" 2>/dev/null)
        _DTT=$($BB awk -v m="$CLIENT_MAC" '$1 == m { printf "%.0f", $3; exit }' "$DATA_FILE" 2>/dev/null)
        N_MSG=$(tpl_render "$TPL_DATA_NEW_SALE" \
            addeddata "$(_fmt_bytes "$DBYTES")" \
            totaldata "$(_fmt_bytes "${_DTT:-0}")" \
            remainingdata "$(_fmt_bytes "${_DRM:-0}")" \
            insertcoinamt "$CONSUMED" \
            mac "$CLIENT_MAC" \
            nodemcu "$(_node_label "$CALL_NODE")" \
            activeusrcount "${_ACTIVE:-0}" \
            dailyamt "${_I_D:-0}" \
            monthlyamt "${_I_M:-0}" \
            yearlyamt "${_I_Y:-0}" \
            date "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)")
        N_EVT="new_sale"
    else
        N_MSG=$(tpl_render "$TPL_COINS_INSERTED" insertcoinamt "$AMOUNT" mac "$CLIENT_MAC" nodemcu "$(_node_label "$CALL_NODE")")
        N_EVT="coins_inserted"
    fi
    ( /lmepisowifi/hotspot/notify.sh "$N_MSG" "" "$N_EVT" >/dev/null 2>&1 </dev/null & )
fi
# -------------------------------------------------------------------------

rm -f "$SESSION_PATH" "${SESSION_PATH}.miss" "${SESSION_PATH}.amt" "${SESSION_PATH}.rem" "/tmp/coin_lock_${CALL_NODE}"

# Only with a data rate: the bytes granted, and "choose" when both types exist and nothing was granted (spec 2.3). "ok":true stays (A-22).
_DREPLY=""
if [ "$XT" = 1 ]; then
    _DREPLY=",\"data_bytes\":${DBYTES:-0}"
    [ "$MODE" = choose ] && _DREPLY="${_DREPLY},\"choose\":true"
fi
if [ "$RECOVER" = "1" ]; then
    _ok "{\"ok\":true,\"amount\":${AMOUNT},\"minutes\":${MINUTES},\"banked\":${BANK_AFTER:-0},\"recovered\":true${_DREPLY}}"
fi
_ok "{\"ok\":true,\"amount\":${AMOUNT},\"minutes\":${MINUTES},\"banked\":${BANK_AFTER:-0}${_DREPLY}}"
