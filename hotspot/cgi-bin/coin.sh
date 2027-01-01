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

# Insert Coin CGI backend
# GET ?action=config           → returns enabled status & checks for resume
# GET ?action=start            → locks slot, queues user, or returns SID
# GET ?action=poll&sid=SID     → returns live amount or final result
# GET ?action=cancel&sid=SID   → tells NodeMCU to end session immediately or leaves queue

[ -f /tmp/coin_config.env ] && . /tmp/coin_config.env
[ -f /lmepisowifi/hotspot/macfix.sh ] && . /lmepisowifi/hotspot/macfix.sh
# mac_iface() - which bridge port a MAC is connected through (NODEMCU_AUTO_IFACE, see _node_list_json).
[ -f /lmepisowifi/hotspot/ifacelib.sh ] && . /lmepisowifi/hotspot/ifacelib.sh
# WiFi Rates expiry/validity bucket tracking - see ratevalidity.sh. Not
# used directly by this script (coin_result.sh does the actual grant), but
# sourced so mf_reconcile()'s MAC-migration below can also carry a
# customer's rate-validity bucket forward regardless of which CGI script a
# rotating MAC happens to hit first.
[ -f /lmepisowifi/hotspot/ratevalidity.sh ] && . /lmepisowifi/hotspot/ratevalidity.sh
# tpl_render + TPL_COINS_INSERTED — needed so the two bank-rescue paths
# below (RESUME_NODEMCU_OFFLINE and poll's LIVE_ACTIVE:false branch) can
# send the same customer-facing Telegram/Discord notification a normal
# below-tier top-up gets from coin_result.sh, instead of that sale going
# silently unreported just because it happened to bypass coin_result.sh.
[ -f /lmepisowifi/hotspot/notify_templates.sh ] && . /lmepisowifi/hotspot/notify_templates.sh

# ── Data-based rates (spec DATA_RATES_SPEC.md 8.2, 2.2; issue #24 T2) ────────────────────────────────────────
# ratevalidity.sh loads datalib.sh (grant_data, data_lock) when it is installed. With no data rate (DATA_ON=0) every reply below is the one this
# file always sent: each new key is added through a variable that is empty then, and no new command runs (A-17).
SESSION_FILE="${SESSION_FILE:-/tmp/active_sessions.txt}"
USERS_FILE="${USERS_FILE:-/lmepisowifi/hotspot_data/users.txt}"
AUTO_PAUSED_FILE="/lmepisowifi/hotspot_data/auto_paused.txt"
DATA_FILE="${DATA_FILE:-/lmepisowifi/hotspot_data/data_balances.txt}"
DATA_ACTIVE_FILE="${DATA_ACTIVE_FILE:-/tmp/data_active.txt}"
# Copied verbatim from coin_result.sh (each CGI keeps its own helpers); files/C/harness_t2_coin.sh checks that the copies are the same text.
_rates_on() {
    local _rt _rp
    for _rt in $1; do
        _rp=${_rt%%:*}
        case "$_rp" in ''|*[!0-9.]*) continue ;; esac
        case "$_rp" in *[1-9]*) return 0 ;; esac
    done
    return 1
}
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
# The first line of file $1 split into _R1 to _R4 (all empty when it cannot be read). The small state files of a coin session are one line each.
_rd() { _R1=""; _R2=""; _R3=""; _R4=""; { read -r _R1 _R2 _R3 _R4 _rx < "$1"; } 2>/dev/null; return 0; }
NL="
"
TIME_ON=0; DATA_ON=0
_rates_on "$COIN_RATES" && TIME_ON=1
_rates_on "$DATA_RATES" && DATA_ON=1
# "Ask before converting coins" (see coin_result.sh): also with only one type
ASK=0; [ "${ASK_CONVERT:-0}" = 1 ] && [ "$TIME_ON$DATA_ON" != 00 ] && ASK=1
XT=0; { [ "$DATA_ON" = 1 ] || [ "$ASK" = 1 ]; } && XT=1
DZ=""; DCFG=""; PSFX=""; RSFX=""
[ "$XT" = 1 ] && DZ=',"data_bytes":0'
# RSFX: the data part of a finished session's reply, from the .result marker "AMOUNT MINUTES BYTES MODE" ($1 = its path; an old two-field marker
# means 0 bytes, granted). No subshell, no fork.
_res_sfx() {
    RSFX=""; [ "$XT" = 1 ] || return 0
    local _ra _rm _rb _rmode _pm _pb
    { read -r _ra _rm _rb _rmode < "$1"; } 2>/dev/null
    case "$_rb" in ''|*[!0-9]*) _rb=0 ;; esac
    RSFX=",\"data_bytes\":${_rb}"
    if [ "$_rmode" = choose ]; then
        # Both types are on and nothing was granted: the page offers two buttons, and each shows what `convert` will grant for the banked total (the marker's
        # AMOUNT, which is also the reply's "amount"). The SAME _greedy as convert, on the same pesos (spec 2.2, D-42 (2)); 0 disables that button.
        case "$_ra" in ''|*[!0-9]*) _ra=0 ;; esac
        set -- $(_greedy time "$COIN_RATES" "$_ra"); _pm=${1:-0}
        set -- $(_greedy data "$DATA_RATES" "$_ra"); _pb=${1:-0}
        RSFX="${RSFX},\"choose\":true,\"preview_minutes\":${_pm},\"preview_data_bytes\":${_pb}"
    fi
}
# ── Debug Logging ─────────────────────────────────────────────────────────────
DEBUG_LOG="/tmp/coinsh.log"
# Several lines within one second of uptime share one time stamp: a poll writes three.
_LOG_TS=""; _LOG_UP=""
_log() {
    local _lu _lx
    read -r _lu _lx < /proc/uptime; _lu=${_lu%%.*}
    if [ -z "$_LOG_TS" ] || [ "$_lu" != "$_LOG_UP" ]; then
        _LOG_TS=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null) || _LOG_TS=$_lu
        _LOG_UP=$_lu
    fi
    printf '[%s] [PID:%s] %s\n' "$_LOG_TS" "$$" "$*" >> "$DEBUG_LOG"
}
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
    trap _unlock EXIT INT TERM
}

# --- Get client MAC from ARP — server-side, client cannot forge this ---
# The same awk gives the first time stamp of the log.
read -r _LOG_UP _rx < /proc/uptime; _LOG_UP=${_LOG_UP%%.*}
CLIENT_MAC=$(awk -v ip="$REMOTE_ADDR" -v br="$HOTSPOT_BR" \
    '$1==ip && $6==br {m = tolower($4); exit} END {print m "|" strftime("%Y-%m-%d %H:%M:%S")}' /proc/net/arp 2>/dev/null)
_LOG_TS=${CLIENT_MAC#*"|"}; CLIENT_MAC=${CLIENT_MAC%%"|"*}

# Verify/refresh this browser's fingerprint cookie and, if it was last seen
# on a different MAC (a randomized-MAC reconnect), migrate its banked
# below-minimum-tier coin balance (plus session/users rows) onto the
# current MAC before any CLIENT_MAC-keyed lookup below runs — same call
# macfix.sh's other callers (status.sh/login.sh/logout.sh) already make.
# _lock/_unlock just above exist to satisfy mf_reconcile()'s own locking;
# this file has no SESSION_FILE/USERS_FILE of its own to protect.
mf_reconcile

printf 'Content-Type: application/json\r\n'
printf 'Cache-Control: no-cache, no-store\r\n'
[ -n "$MF_COOKIE_HEADER" ] && printf '%s\r\n' "$MF_COOKIE_HEADER"
printf '\r\n'

_err() { _log "[-] ERROR: $1"; printf '{"error":"%s"}\n' "$1"; exit 0; }
_ok()  { _log "[+] OK: $1";    printf '%s\n' "$1";           exit 0; }
# md5 of $1 into _MD5
_md5() { _MD5=$(printf '%s' "$1" | md5sum); _MD5=${_MD5%%[ 	]*}; }

# ── Below-minimum-tier coin banking ───────────────────────────────────────────
# Same physical file as coin_result.sh's COIN_BANK_FILE — macfix.sh (sourced
# above) already defines its path once as MACFIX_BANK_FILE, so it's aliased
# here rather than re-hardcoded a third time. coin_result.sh remains the
# only writer for a NORMAL finalize; this CGI mostly only reads it, to fold
# a customer's already-banked balance into the amount/minutes it hands back
# for start/resume/poll — otherwise a returning customer who previously
# fell short of a rate tier sees the modal reset to ₱0/insert-coins-to-begin
# instead of showing what they already have sitting there. The one
# exception is the RESUME_NODEMCU_OFFLINE path below, which writes here to
# rescue a verified-but-now-orphaned amount instead of discarding it.
COIN_BANK_FILE="${MACFIX_BANK_FILE:-/lmepisowifi/hotspot_data/coin_bank.txt}"
# $1 (MAC)'s pesos into _BANK. BANKED is this customer's, read only by the actions that show it.
BANKED=""
_bank_get() {
    _BANK=""
    [ -f "$COIN_BANK_FILE" ] && _BANK=$($BB awk -v m="$1" '$1==m{print $2; exit}' "$COIN_BANK_FILE")
    case "$_BANK" in ''|*[!0-9]*) _BANK=0 ;; esac
}

# Adds (not replaces) $2 pesos to $1 (MAC)'s banked balance — same
# exclude-then-recommit idiom as coin_result.sh's own _bank_set, kept
# additive here rather than mirroring its "replace" signature since this
# caller is always folding an amount IN, never resetting a balance. Only
# used by the RESUME_NODEMCU_OFFLINE rescue below. Call inside _lock.
_bank_add() {
    _ba_mac="$1"; _ba_add="${2:-0}"
    case "$_ba_add" in ''|*[!0-9]*) _ba_add=0 ;; esac
    [ "$_ba_add" -gt 0 ] || return 0
    ! type _flash_room >/dev/null 2>&1 || _flash_room || return 1
    $BB mkdir -p /lmepisowifi/hotspot_data 2>/dev/null
    _bank_get "$_ba_mac"
    _ba_after=$(( _BANK + _ba_add ))
    $BB grep -v "^${_ba_mac} " "$COIN_BANK_FILE" > "${COIN_BANK_FILE}.tmp" 2>/dev/null
    printf '%s %s\n' "$_ba_mac" "$_ba_after" >> "${COIN_BANK_FILE}.tmp"
    $BB mv "${COIN_BANK_FILE}.tmp" "$COIN_BANK_FILE"
    # MAC-to-pesos, same sensitivity class as macfix.sh's own data files -
    # mv carries over the .tmp file's mode, not the old file's, so this
    # has to be re-applied on every write, not just once at creation.
    $BB chmod 600 "$COIN_BANK_FILE" 2>/dev/null
    # See coin_result.sh's _bank_set: rename alone doesn't guarantee this has
    # left the page cache, so force it to flash now.
    $BB sync
}

# ── Multi-NodeMCU node registry ──────────────────────────────────────────────
# Node #1 is always the primary (NODEMCU_IP/MAC/PORT/COIN_PSK, sourced above
# from coin_config.env). Units #2+ live in NODEMCU_EXTRA_FILE, one per line:
#   ID|TITLE|IP|MAC|PORT|PSK|ENABLED
# maintained by hotspot.cgi's nodemcu_add/nodemcu_edit/nodemcu_del handlers.
# Read directly from the persistent file (same approach as COIN_PENDING_DIR
# above) rather than through a /tmp cache — one extra flash *read* per request
# is negligible, and it means there's nothing here that can go stale.
NODEMCU_EXTRA_FILE="${NODEMCU_EXTRA_FILE:-/lmepisowifi/hotspot_data/nodemcus_extra.txt}"
NODEMCU_ORDER_FILE="${NODEMCU_ORDER_FILE:-/lmepisowifi/hotspot_data/nodemcus_order.txt}"

_esc_json() {
    case "$1" in
        *\\*|*\"*) printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' ;;
        *) printf '%s' "$1" ;;
    esac
}

# Every configured node id in display order, space-separated. Natural order is
# primary (#1) first - but only while it is still configured; a primary that
# was deleted from the admin has an empty IP and MAC, so it is skipped here too
# - then the extras file. That natural list is then reordered by the shared
# nodemcus_order.txt (written by hotspot.cgi's nodemcu_reorder), with any id not
# named in the order file kept in its natural position at the end.
_node_ids() {
    _nat=""
    [ -n "$NODEMCU_IP" ] || [ -n "$NODEMCU_MAC" ] && _nat="1"
    # Without more units there is nothing to put in order.
    [ -f "$NODEMCU_EXTRA_FILE" ] || { printf '%s\n' "$_nat"; return 0; }
    $BB awk -F'|' -v nat="$_nat" -v orderfile="$NODEMCU_ORDER_FILE" '
    BEGIN{ if(nat!=""){ have[nat]=1; natl[nn++]=nat; } }
    $1 ~ /^[0-9]+$/ { have[$1]=1; natl[nn++]=$1; }
    END{
        n=0;
        while((getline l < orderfile) > 0){ gsub(/[^0-9]/,"",l); if(l!="") ord[n++]=l; }
        close(orderfile);
        out=""; sep="";
        for(i=0;i<n;i++){ id=ord[i]; if(have[id] && !done[id]){ out=out sep id; sep=" "; done[id]=1; } }
        for(i=0;i<nn;i++){ id=natl[i]; if(!done[id]){ out=out sep id; sep=" "; done[id]=1; } }
        print out;
    }' "$NODEMCU_EXTRA_FILE"
}

# One field of a node's row. $1=node id, $2=column per the schema above
# (2=title 3=ip 4=mac 5=port 6=psk 7=enabled). Unknown id → empty string.
_node_field() {
    if [ "$1" = "1" ]; then
        case "$2" in
            2) printf '%s' "${NODEMCU_1_TITLE:-Coin Slot}" ;;
            3) printf '%s' "$NODEMCU_IP" ;;
            4) printf '%s' "$NODEMCU_MAC" ;;
            5) printf '%s' "$NODEMCU_PORT" ;;
            6) printf '%s' "$COIN_PSK" ;;
            7) printf '%s' "${NODEMCU_1_ENABLED:-1}" ;;
        esac
        return
    fi
    [ -f "$NODEMCU_EXTRA_FILE" ] || return 0
    $BB awk -F'|' -v id="$1" -v col="$2" '$1==id {print $col; exit}' "$NODEMCU_EXTRA_FILE"
}

# The address, port, key and enabled flag of a node into _N_IP _N_PORT _N_PSK _N_EN, all from one read of its row.
_node_load() {
    if [ "$1" = "1" ]; then
        _N_IP=$NODEMCU_IP; _N_PORT=$NODEMCU_PORT; _N_PSK=$COIN_PSK; _N_EN=${NODEMCU_1_ENABLED:-1}
        return 0
    fi
    _N_IP=""; _N_PORT=""; _N_PSK=""; _N_EN=""
    [ -f "$NODEMCU_EXTRA_FILE" ] || return 0
    _nl=$($BB awk -F'|' -v id="$1" '$1==id {printf "%s\n%s\n%s\n%s\n.", $3, $5, $6, $7; exit}' "$NODEMCU_EXTRA_FILE")
    [ -n "$_nl" ] || return 0
    _N_IP=${_nl%%"$NL"*};   _nl=${_nl#*"$NL"}
    _N_PORT=${_nl%%"$NL"*}; _nl=${_nl#*"$NL"}
    _N_PSK=${_nl%%"$NL"*};  _nl=${_nl#*"$NL"}
    _N_EN=${_nl%%"$NL"*}
}

# "<title> (<ip>)" for a node id — the *nodemcu* token in Telegram/Discord
# notification templates, so a multi-unit deployment shows which physical
# coin slot a sale/rescue came from instead of just a bare MAC/amount.
_node_label() {
    local _t _i
    _t=$(_node_field "$1" 2)
    _i=$(_node_field "$1" 3)
    printf '%s (%s)' "${_t:-Coin Slot}" "${_i:-unknown}"
}

# JSON array of {id,title} for every ENABLED node — what the portal needs to
# show a picker. IP/MAC/PSK are never exposed to this unauthenticated CGI's
# public callers.
_node_list_json() {
    # In-service units, in display order.
    _nlj_en=""
    for _nid in $(_node_ids); do
        [ "$(_node_field "$_nid" 7)" = "1" ] || continue
        _nlj_en="$_nlj_en $_nid"
    done
    # Pick-by-interface (NODEMCU_AUTO_IFACE, www2 > Hotspot > NodeMCUs): a
    # customer connected through the same interface as one or more units (or
    # one named in a unit's interface group) gets ONLY those units in the list. The portal already skips its picker for a
    # one-entry list, so a lone match becomes the usual one-tap flow, several
    # matches still get a (shorter) picker, and no match - or an interface that
    # can't be determined, or a missing ifacelib.sh - leaves the full list
    # exactly as before. Never needed with fewer than two units.
    _nlj_pick=""
    set -- $_nlj_en
    if [ "${NODEMCU_AUTO_IFACE:-0}" = "1" ] && [ $# -gt 1 ] && [ -n "$CLIENT_MAC" ] \
       && type mac_iface >/dev/null 2>&1; then
        _nlj_cif=$(mac_iface "$CLIENT_MAC")
        if [ -n "$_nlj_cif" ]; then
            for _nid in $_nlj_en; do
                _nlj_mac=$(_node_field "$_nid" 4)
                [ -n "$_nlj_mac" ] || continue
                # A unit serves the interface it is connected through plus its
                # admin-defined interface group (e.g. the 5GHz radio).
                if iface_in_group "$(nm_ifgroup "$_nlj_mac")" "$_nlj_cif" \
                   || [ "$(mac_iface "$_nlj_mac")" = "$_nlj_cif" ]; then
                    _nlj_pick="$_nlj_pick $_nid"
                fi
            done
        fi
    fi
    _nlj_out="["; _nlj_sep=""
    for _nid in $_nlj_en; do
        if [ -n "$_nlj_pick" ]; then
            case " $_nlj_pick " in *" $_nid "*) ;; *) continue ;; esac
        fi
        _nlj_out="${_nlj_out}${_nlj_sep}{\"id\":${_nid},\"title\":\"$(_esc_json "$(_node_field "$_nid" 2)")\"}"
        _nlj_sep=","
    done
    printf '%s]' "$_nlj_out"
}

# ── NON-VOLATILE COIN PERSISTENCE ────────────────────────────────────────────
# Crash-safe coin protection now lives HERE on the router, not on the NodeMCU.
# The NodeMCU used to mirror every coin to its own LittleFS flash, but that
# per-coin write churn fragmented the ESP8266 heap and eventually broke request
# signing (the reboot-proof 403). The router already receives and PSK-verifies
# the live coin total on every ~1s poll, so it is the natural place to persist.
# /tmp is tmpfs (RAM) and dies in a blackout, so we ALSO mirror the verified
# amount to /lmepisowifi/hotspot_data/ — the same non-volatile partition that
# income.env/users.txt already use to survive reboots. On boot, startup.sh
# replays any unfinished pending session so the paying customer still gets
# their time. Worst case we lose the single coin dropped in the ~1s instant of
# the power cut, instead of permanently destroying the coin slot over time.
COIN_PENDING_DIR="/lmepisowifi/hotspot_data/coin_pending"

# Persist the authoritative session snapshot to non-volatile flash. Written on
# every verified poll (so the amount is at most ~1s stale) and on session start.
# Format: "SID MAC AMOUNT CREATED_AT NODE_ID" — everything coin_result.sh needs
# to grant/extend the time on boot replay without any /tmp state. NODE_ID
# defaults to 1 when omitted, so a pending file written by pre-multi-NodeMCU
# code (only 4 fields) still replays correctly against the primary unit.
_persist_pending() {
    # $1=SID $2=MAC $3=AMOUNT $4=CREATED_AT $5=NODE_ID
    [ -d "$COIN_PENDING_DIR" ] || mkdir -p "$COIN_PENDING_DIR" 2>/dev/null
    printf '%s %s %s %s %s\n' "$1" "$2" "$3" "$4" "${5:-1}" \
        > "${COIN_PENDING_DIR}/${1}.tmp" 2>/dev/null \
        && mv "${COIN_PENDING_DIR}/${1}.tmp" "${COIN_PENDING_DIR}/${1}" 2>/dev/null
    $BB sync    # without it the kernel keeps the coin in RAM for up to half a minute (this runs once per coin, not per poll)
}

# _lock_holds SID TIME STATE - does this lock still hold the slot? Every coin starts the customer's time anew, so an open session gets much older
# than COIN_TIMEOUT. What counts is when its page last asked (the session file). A page that was closed: the NodeMCU waits 5 minutes for it to come
# back and takes nobody else until then, so its session (and the coins in it) must stay that long too.
_lock_holds() {
    local _lh_s="$_R1 $_R2 $_R3 $_R4" _lh_seen="$2" _lh_max=$(( COIN_TIMEOUT + 15 ))
    case "$2" in ''|*[!0-9]*|??????????*) return 1 ;; esac
    if [ "$3" = "CANCELLING" ]; then _lh_max=10
    elif [ "$3" = "ACTIVE" ] && [ -n "$1" ] && [ -f "/tmp/coin_sessions/$1" ] && [ ! -f "/tmp/coin_sessions/$1.result" ]; then
        _rd "/tmp/coin_sessions/$1"; _lh_seen=${_R3:-$2}
        case "$_lh_seen" in ''|*[!0-9]*|??????????*) _lh_seen=$2 ;; esac
        [ "$_lh_seen" -ge "$2" ] || _lh_seen=$2
        _lh_max=$(( COIN_TIMEOUT + 25 + ${COIN_RECONNECT_GRACE:-300} ))
    fi
    set -- $_lh_s; _R1=$1; _R2=$2; _R3=$3; _R4=$4
    [ $(( NOW - _lh_seen )) -lt "$_lh_max" ]
}
# _rescue_sid SID NODE - a session that nobody finished: its verified coins go to its customer's saved coins, once
_rescue_sid() {
    local _rs_a _rs_m
    _rd "/tmp/coin_sessions/$1.amt"; _rs_a=$_R1; _rd "/tmp/coin_sessions/$1"; _rs_m=$_R1
    case "$_rs_a" in ''|0|*[!0-9]*) return 0 ;; esac
    [ -n "$_rs_m" ] || return 0
    _lock
    if [ -f "/tmp/coin_sessions/$1.result" ]; then _unlock; return 0; fi
    # Not written (flash full): then it is not done either, and the coin slot's own report still counts
    _bank_add "$_rs_m" "$_rs_a" || { _unlock; return 1; }
    printf '%s 0\n' "$_rs_a" > "/tmp/coin_sessions/$1.result"; printf '%s\n' "$_rs_a" > "/tmp/coin_sessions/$1.got.result"
    _clear_pending "$1"
    _unlock
    /lmepisowifi/hotspot/income.sh add "$_rs_a" >/dev/null 2>&1
    _rs_m=$(tpl_render "$TPL_COINS_INSERTED" insertcoinamt "$_rs_a" mac "$_rs_m" nodemcu "$(_node_label "$2")")
    ( /lmepisowifi/hotspot/notify.sh "$_rs_m" "" coins_inserted >/dev/null 2>&1 </dev/null & )
}

# Drop the non-volatile mirror once a session is finished or abandoned.
_clear_pending() { rm -f "${COIN_PENDING_DIR}/${1}" "${COIN_PENDING_DIR}/${1}.tmp" 2>/dev/null; $BB sync; }

# ── NodeMCU error alerts → same Telegram/Discord as sale notifications ─────
# Routed through notify.sh (same transport, queueing, and config as every
# other alert here) instead of a separate/hardcoded webhook, so it uses
# whatever Telegram bot or Discord webhook the admin already set up on the
# TMWI > Telegram page. Muted independently via that page's "Which alerts
# to send" list (event key "coin_errors" → NOTIFY_EVT_COIN_ERRORS in
# notify.env) — leaving the master "Enable alerts" switch off silences
# this too, same as every other event. Dedup key is "label:mac" so a
# NodeMCU stuck offline doesn't re-alert every poll, but a different
# error type for the same device still gets through immediately.
_coin_alert() {
    local label="$1" detail="$2"
    local _now _mac _msg
    _now=$(awk '{print int($1)}' /proc/uptime 2>/dev/null)
    _mac=$(printf '%s' "${CLIENT_MAC:-unknown}" | awk '{print toupper($0)}')
    _msg=$(printf -- '-------CoinSlot Error-------\nType: %s\nMAC: %s\nInfo: %s\nUptime: %ss' \
        "$label" "$_mac" "$detail" "$_now")
    ( /lmepisowifi/hotspot/notify.sh "$_msg" "" coin_errors "${label}:${_mac}" >/dev/null 2>&1 </dev/null & )
}
# The first value of $1 in the query string into _QS (empty when it is not there).
get_qs() {
    _QS="&$QUERY_STRING"
    case "$_QS" in *"&$1="*) _QS=${_QS#*"&$1="}; _QS=${_QS%%&*} ;; *) _QS="" ;; esac
}
# A session id is 16 lower-case hex digits.
_sid_ok() {
    [ "${#1}" -eq 16 ] || return 1
    case "$1" in *[!abcdef0123456789]*) return 1 ;; esac
}
# From a coin slot's reply $1 into _RV: the number after "$2":, and (_reply_sig) the text of "sig". A reply with two of the same name is left to grep,
# which gives both: it must not pass for a signed one.
_reply_num() {
    _RV=""
    case "$1" in
        *"\"$2\":"*"\"$2\":"*) _RV=$(printf '%s' "$1" | grep -o "\"$2\":[0-9]*" | grep -o '[0-9]*$') ;;
        *"\"$2\":"*) _RV=${1#*"\"$2\":"}; _RV=${_RV%%[!0123456789]*} ;;
    esac
}
_reply_sig() {
    _RV=""
    case "$1" in
        *'"sig":"'*'"sig":"'*|*"$NL"*) _RV=$(printf '%s' "$1" | grep -o '"sig":"[^"]*"' | awk -F'"' '{print $4}') ;;
        *'"sig":"'*'"'*) _RV=${1#*'"sig":"'}; _RV=${_RV%%'"'*} ;;
    esac
}

get_qs "action"; ACTION=$_QS
_log ">>> REQ action='$ACTION' mac='$CLIENT_MAC' ip='$REMOTE_ADDR' qs='$QUERY_STRING'"

# Which NodeMCU this request targets. Only meaningful for "start" (poll/cancel
# resolve it themselves from the session file instead, since the client only
# ever hands those a sid). Defaults to the primary — old cached frontend JS,
# or anything hitting this CGI directly, always means node 1.
get_qs "nodemcu"; NODE_ID=$_QS
case "$NODE_ID" in ''|*[!0-9]*|0*) NODE_ID=1 ;; esac      # 0*: "02" would find unit 2 but take a lock of its own on it

# CLIENT_MAC was already resolved above (before headers, so mf_reconcile()
# could run and possibly emit a Set-Cookie) — not recomputed here.

# config action works regardless of enabled state so the JS can show/hide the button
if [ "$ACTION" = "config" ]; then
    RESUME_FLAG="false"
    PENDING_FLAG="false"
    RESUME_NODE=1

    # Expose to frontend if this user has an ongoing session that survived a
    # page reload. With multiple NodeMCUs the live session (if any) could
    # belong to any one of them, so every configured node's lock gets checked
    # — first match wins (a client can only ever hold one lock at a time).
    if [ -n "$CLIENT_MAC" ]; then
        for _nid in $(_node_ids); do
            _lf="/tmp/coin_lock_${_nid}"
            [ -f "$_lf" ] || continue
            _rd "$_lf"; LOCK_MAC=$_R3; LOCK_STATE=$_R4
            [ "$LOCK_MAC" = "$CLIENT_MAC" ] || continue
            if [ "$LOCK_STATE" = "ACTIVE" ]; then
                RESUME_FLAG="true"; RESUME_NODE="$_nid"; break
            elif [ "$LOCK_STATE" = "PENDING" ] || [ "$LOCK_STATE" = "CANCELLING" ]; then
                # PENDING: the original "start" request (the one talking to
                # the NodeMCU) is still in flight server-side — most likely
                # because the page got reloaded right after the button
                # was clicked, before that request could finish and
                # flip the lock to ACTIVE. Tell the frontend to retry
                # shortly instead of silently giving up here, which
                # used to require a manual second click/reload.
                # CANCELLING: a cancel/done was just issued and NodeMCU
                # hasn't confirmed the teardown yet — same "wait a beat
                # and retry" treatment, so a reload right after closing
                # the modal doesn't get offered a stale resume.
                PENDING_FLAG="true"; RESUME_NODE="$_nid"; break
            fi
        done
        # If not actively locked anywhere, see if they were mid-queue somewhere
        if [ "$RESUME_FLAG" = "false" ] && [ "$PENDING_FLAG" = "false" ]; then
            for _nid in $(_node_ids); do
                _qf="/tmp/coin_queue_${_nid}.txt"
                [ -f "$_qf" ] || continue
                if $BB grep -q "^$CLIENT_MAC " "$_qf" 2>/dev/null; then
                    RESUME_FLAG="true"; RESUME_NODE="$_nid"; break
                fi
            done
        fi
    fi

    # Same "don't disrupt an in-flight session" logic as the start action: only
    # report the coin feature as unavailable over a missing internet
    # connection when this client has no active/pending session of its own to
    # resume — otherwise the frontend's checkCoinEnabled() would treat a
    # real, already-paid session as nonexistent (enabled:false skips its
    # resume/pending handling entirely) during a brief outage.
    NO_INET_BLOCK="false"
    if [ "${COIN_REQUIRE_INTERNET:-0}" = "1" ] && [ ! -f "${INTERNET_UP_FILE:-/tmp/internet_up}" ] \
        && [ "$RESUME_FLAG" != "true" ] && [ "$PENDING_FLAG" != "true" ]; then
        NO_INET_BLOCK="true"
    fi

    # Voucher input master switch — surfaced here (rather than a separate
    # endpoint) since this is the config poll the portal already hits on
    # load and after every session-state change.
    VOUCHER_ON="true"; [ "${VOUCHER_ENABLED:-1}" = "0" ] && VOUCHER_ON="false"
    # Only with a data rate (A-17): the data list and which types are enabled, in BOTH replies below (the rates stay visible with the acceptor off).
    if [ "$DATA_ON" = 1 ]; then
        _TE=false; [ "$TIME_ON" = 1 ] && _TE=true
        DCFG=",\"data_rates\":\"${DATA_RATES}\",\"time_enabled\":${_TE},\"data_enabled\":true"
    fi

    [ "$ASK" = 1 ] && DCFG="$DCFG,\"ask_convert\":true"

    if [ -f /tmp/coin_enabled ] && [ "$NO_INET_BLOCK" != "true" ]; then
        SUSPENDED_FLAG="false"
        COOLDOWN_REMAINING=0
        if [ "${COIN_STRIKE_ENABLED:-1}" = "1" ] && [ -n "$CLIENT_MAC" ] && [ -f /tmp/coin_strikes.txt ]; then
            SUSP_DATA=$($BB grep "^$CLIENT_MAC " /tmp/coin_strikes.txt 2>/dev/null)
            if [ -n "$SUSP_DATA" ]; then
                SUSP_STRIKES=$(printf '%s' "$SUSP_DATA" | $BB awk '{print $2}')
                SUSP_LAST=$(printf '%s'   "$SUSP_DATA" | $BB awk '{print $3}')
                SUSP_NOW=$(awk '{print int($1)}' /proc/uptime)
                _ST=${COIN_STRIKE_THRESHOLD:-3}
                _CD=${COIN_COOLDOWN:-300}
                if [ "${SUSP_STRIKES:-0}" -ge "$_ST" ]; then
                    _SINCE=$(( SUSP_NOW - SUSP_LAST ))
                    if [ "$_SINCE" -lt "$_CD" ]; then
                        SUSPENDED_FLAG="true"
                        COOLDOWN_REMAINING=$(( _CD - _SINCE ))
                    fi
                fi
            fi
        fi
        _ok "{\"enabled\":true,\"timeout\":${COIN_TIMEOUT},\"rates\":\"${COIN_RATES}\",\"resume\":${RESUME_FLAG},\"resume_nodemcu\":${RESUME_NODE},\"pending\":${PENDING_FLAG},\"suspended\":${SUSPENDED_FLAG},\"cooldown_remaining\":${COOLDOWN_REMAINING},\"nodemcus\":$(_node_list_json),\"voucher_enabled\":${VOUCHER_ON}${DCFG}}"
    else
        # Coin acceptor toggled off. Still expose the configured rates so the
        # portal can keep showing the WiFi Rates button independently of the
        # coin toggle (nodemcus/resume/etc. are coin-only and stay omitted).
        _ok "{\"enabled\":false,\"rates\":\"${COIN_RATES}\",\"voucher_enabled\":${VOUCHER_ON}${DCFG}}"
    fi
fi

# ── convert (spec 2.2, 8.2 rule 5): banked pesos -> a time or data balance ───────────────────────────────────────
# GET ?action=convert&to=time|data[&amount=PESOS]. Without amount, or from an older page, all banked pesos are used; with it only that many, and the
# rest stays in the bank (bad_amount: not a whole number of 1 or more; not_enough: more than the bank has). Placed BEFORE the coin_enabled gate below: the pesos are the customer's already, so it works with the acceptor
# off (A-16). Errors: bad_type, type_disabled, no_coins, below_minimum, busy (a lock wait ran out), no_mac; try_again when nothing could be credited
# for another reason (not in the spec's list: its caller can simply tap again). Revenue is NOT recorded here, it was at insertion (8.3 rule 8).

# Same as _lock, but gives up after $1 polls of 0.1 s (a customer's tap must not queue behind a stuck holder). Same stale-holder rule, same trap.
_lock_bounded() {
    local i=0
    while ! mkdir /tmp/hotspot_session.lock 2>/dev/null; do
        [ "$i" -ge "$1" ] && return 1
        if [ "$((i % 10))" -eq 0 ] && [ "$i" -gt 0 ]; then
            _HPID=$(cat /tmp/hotspot_session.lock/pid 2>/dev/null)
            if [ -z "$_HPID" ] || ! kill -0 "$_HPID" 2>/dev/null; then
                rm -f /tmp/hotspot_session.lock/pid 2>/dev/null
                rmdir /tmp/hotspot_session.lock 2>/dev/null
            fi
        fi
        sleep 0.1 2>/dev/null || sleep 1
        i=$((i + 1))
    done
    echo $$ > /tmp/hotspot_session.lock/pid 2>/dev/null
    trap _unlock EXIT INT TERM
}

# REPLACES $1 (MAC)'s banked pesos with $2, dropping the row at 0 (coin_result.sh's _bank_set), with the exit-status guard that _bank_add lacks:
# a grep read error (rc > 1) refuses to overwrite the bank. Call inside _lock. Returns 1 when nothing was written.
_bank_set() {
    local mac="$1" amt="${2:-0}" rc=0
    ! type _flash_room >/dev/null 2>&1 || _flash_room || return 1
    case "$amt" in ''|*[!0-9]*) amt=0 ;; esac
    $BB mkdir -p /lmepisowifi/hotspot_data 2>/dev/null
    if [ -e "$COIN_BANK_FILE" ]; then
        $BB grep -v "^${mac} " "$COIN_BANK_FILE" > "${COIN_BANK_FILE}.tmp" 2>/dev/null || rc=$?
        if [ "$rc" -gt 1 ]; then $BB rm -f "${COIN_BANK_FILE}.tmp" 2>/dev/null; return 1; fi
    else
        : > "${COIN_BANK_FILE}.tmp"
    fi
    [ "$amt" -gt 0 ] && printf '%s %s\n' "$mac" "$amt" >> "${COIN_BANK_FILE}.tmp"
    $BB mv "${COIN_BANK_FILE}.tmp" "$COIN_BANK_FILE" || return 1
    $BB chmod 600 "$COIN_BANK_FILE" 2>/dev/null
    $BB sync
    # the rewrite succeeded (the mv above): a sync that returns non-zero is not a failed write, and a caller treats a non-zero status as "the bank was not changed"
    return 0
}

# Grants _CV_TOTAL minutes. $1 = EXTEND (the MAC runs time: add to the live session) | BALANCE_ONLY (add to the PAUSED row, or create one; no
# SESSION_FILE row, no rules, the bucket frozen) | RESUME (no usable balance in either mode: a new session, rules and all). The same three outcomes
# as coin_result.sh's inline grant, which this mirrors. Sets _CV_NREM for the alert. Call inside _lock.
_cv_grant_time() {
    local _gmode="$1" _secs _ex _oe _ot _pr=0 _pt=0 _ne _nt _rvm="" _pl
    _secs=$(( _CV_TOTAL * 60 ))
    _pl=$($BB grep "^$CLIENT_MAC paused " "$USERS_FILE" 2>/dev/null | $BB head -1)
    if [ -n "$_pl" ]; then
        _pr=$(printf '%s' "$_pl" | $BB awk '{print $3+0}'); _pt=$(printf '%s' "$_pl" | $BB awk '{print $4+0}')
        [ "$_pt" -ge "$_pr" ] || _pt=$_pr
        # Paused time whose "Valid" limit has passed is gone (login.sh does the same). rv_grant below drops its row.
        if [ "$_gmode" != EXTEND ] && type rv_peek_forfeit >/dev/null 2>&1; then
            rv_peek_forfeit "$CLIENT_MAC" "$_CV_NOW"
            _pr=$(( _pr - ${RV_FORFEITABLE:-0} )); [ "$_pr" -gt 0 ] || _pr=0
            _pt=$(( _pt - ${RV_FORFEITABLE:-0} )); [ "$_pt" -ge "$_pr" ] || _pt=$_pr
        fi
    fi
    case "$_gmode" in
    EXTEND)
        _ex=$($BB grep "^$CLIENT_MAC " "$SESSION_FILE" 2>/dev/null | $BB head -1)
        _oe=$(printf '%s' "$_ex" | $BB awk '{print $2}'); _ot=$(printf '%s' "$_ex" | $BB awk '{print $3}')
        [ -z "$_ot" ] && _ot=$(( _oe - _CV_NOW ))
        if [ "$_oe" -gt "$_CV_NOW" ]; then _ne=$(( _oe + _secs )); _nt=$(( _ot + _secs )); else _ne=$(( _CV_NOW + _secs )); _nt=$_secs; fi
        $BB grep -v "^$CLIENT_MAC " "$SESSION_FILE" > "${SESSION_FILE}.tmp" 2>/dev/null
        printf '%s %s %s\n' "$CLIENT_MAC" "$_ne" "$_nt" >> "${SESSION_FILE}.tmp"
        $BB mv "${SESSION_FILE}.tmp" "$SESSION_FILE"; $BB chmod 600 "$SESSION_FILE" 2>/dev/null
        ;;
    RESUME)
        _ne=$(( _CV_NOW + _secs + _pr )); _nt=$(( _pt + _secs ))
        printf '%s %s %s\n' "$CLIENT_MAC" "$_ne" "$_nt" >> "$SESSION_FILE"; $BB chmod 600 "$SESSION_FILE" 2>/dev/null
        iptables -t nat -I HOTSPOT 1 -m mac --mac-source "$CLIENT_MAC" -j RETURN 2>/dev/null
        iptables -t filter -I HOTSPOT_FWD 1 -m mac --mac-source "$CLIENT_MAC" -j ACCEPT 2>/dev/null
        ;;
    *)  # BALANCE_ONLY
        _CV_NREM=$(( _pr + _secs )); _nt=$(( _pt + _secs ))
        if _users_file_stage_excl "$CLIENT_MAC"; then
            printf '%s paused %s %s %s\n' "$CLIENT_MAC" "$_CV_NREM" "$_nt" "$(_fmt_secs "$_CV_NREM")" >> "${USERS_FILE}.tmp"
            _users_file_commit
        fi
        # Nothing else changes in this mode (no session row, no rules), so a paused row that is not there now means NOTHING was granted: the caller gives
        # the coins back. (_users_file_commit does not report a failed mv, so the row itself is checked.)
        $BB grep -q "^$CLIENT_MAC paused $_CV_NREM " "$USERS_FILE" 2>/dev/null || return 1
        type rv_grant >/dev/null 2>&1 && rv_grant "$CLIENT_MAC" "$(( _CV_EXP * 60 ))" "$(( _CV_VAL * 60 ))" "$_CV_NOW" frozen
        return 0 ;;
    esac
    _CV_NREM=$(( _ne - _CV_NOW ))
    if _users_file_stage_excl "$CLIENT_MAC"; then
        printf '%s active %s %s %s\n' "$CLIENT_MAC" "$_CV_NREM" "$_nt" "$(_fmt_secs "$_CV_NREM")" >> "${USERS_FILE}.tmp"
        _users_file_commit
    fi
    [ -f "$AUTO_PAUSED_FILE" ] && { $BB grep -vx "$CLIENT_MAC" "$AUTO_PAUSED_FILE" > /tmp/coin_ap.tmp 2>/dev/null; $BB mv /tmp/coin_ap.tmp "$AUTO_PAUSED_FILE"; }
    type rv_grant >/dev/null 2>&1 && rv_grant "$CLIENT_MAC" "$(( _CV_EXP * 60 ))" "$(( _CV_VAL * 60 ))" "$_CV_NOW"
    # EXTEND and RESUME have written the session by now: the grant happened whatever the line above returned (a missing ratevalidity.sh makes `type rv_grant`
    # fail), and the caller treats a non-zero status as "nothing granted, give the coins back". BALANCE_ONLY returns its own status above.
    return 0
}

# Only exists when a data rate does (A-17): a time-only install answers action=convert exactly as before ("Unknown action").
if [ "$ACTION" = "convert" ] && [ "$XT" = 1 ]; then
    [ -n "$CLIENT_MAC" ] || _err "no_mac"
    get_qs "to"; _CV_TO=$_QS
    case "$_CV_TO" in
        time) [ "$TIME_ON" = 1 ] || _err "type_disabled" ;;
        data) [ "$DATA_ON" = 1 ] || _err "type_disabled" ;;
        *)    _err "bad_type" ;;
    esac
    get_qs "amount"; _CV_AMT=$_QS
    case "$_CV_AMT" in
        '') case "&$QUERY_STRING&" in *"&amount="*) _err "bad_amount" ;; esac ;;
        *[!0-9]*|0*|???????*) _err "bad_amount" ;;
    esac
    _lock_bounded "${COIN_CONVERT_POLLS:-50}" || _err "busy"
    _bank_get "$CLIENT_MAC"; BANKED=$_BANK      # read inside the lock: two quick taps cannot spend the same coins twice
    [ "$BANKED" -gt 0 ] || _err "no_coins"
    _CV_AMT=${_CV_AMT:-$BANKED}
    [ "$_CV_AMT" -le "$BANKED" ] || _err "not_enough"
    if [ "$_CV_TO" = time ]; then _CV_RATES=$COIN_RATES; else _CV_RATES=$DATA_RATES; fi
    set -- $(_greedy "$_CV_TO" "$_CV_RATES" "$_CV_AMT")
    _CV_TOTAL=${1:-0}; _CV_LEFT=$(( BANKED - _CV_AMT + ${2:-$_CV_AMT} )); _CV_EXP=${3:-0}; _CV_VAL=${4:-0}
    case "$_CV_TOTAL" in 0|'') _err "below_minimum" ;; esac

    # What is the customer doing, and what do they hold? (GOAL.md 2, D-8)
    read -r _cvu _cvx < /proc/uptime; _CV_NOW=${_cvu%%.*}
    _CV_RT=0; _CV_RD=0; _CV_BT=0; _CV_BD=0
    $BB grep -q "^$CLIENT_MAC " "$SESSION_FILE" 2>/dev/null && _CV_RT=1
    [ "$_CV_RT" = 1 ] || ! type users_orphan_to_paused >/dev/null 2>&1 || users_orphan_to_paused "$CLIENT_MAC"
    [ -s "$DATA_ACTIVE_FILE" ] && $BB grep -q "^$CLIENT_MAC " "$DATA_ACTIVE_FILE" 2>/dev/null && _CV_RD=1
    _cvp=$($BB grep "^$CLIENT_MAC paused " "$USERS_FILE" 2>/dev/null | $BB head -1 | $BB awk '{print $3+0}')
    [ "${_cvp:-0}" = 0 ] || ! type rv_peek_forfeit >/dev/null 2>&1 || { rv_peek_forfeit "$CLIENT_MAC" "$_CV_NOW"; _cvp=$(( _cvp - ${RV_FORFEITABLE:-0} )); [ "$_cvp" -gt 0 ] || _cvp=0; }
    case "${_cvp:-0}" in 0) ;; *) _CV_BT=1 ;; esac
    [ -f "$DATA_FILE" ] && _cvd=$($BB awk -v m="$CLIENT_MAC" '$1==m{printf "%.0f",$2; exit}' "$DATA_FILE" 2>/dev/null)
    case "${_cvd:-0}" in 0|*[!0-9]*) ;; *) _CV_BD=1 ;; esac
    # Mode rule: running something, or holding a usable balance in either mode -> balance-only (the customer is never switched by a purchase).
    # Only a customer with NOTHING usable is also started. The one exception is time bought while running time: that extends the live session.
    _CV_GRANT=RESUME
    if [ "$_CV_TO" = time ] && [ "$_CV_RT" = 1 ]; then _CV_GRANT=EXTEND
    elif [ "$_CV_RT$_CV_RD$_CV_BT$_CV_BD" != 0000 ]; then _CV_GRANT=BALANCE_ONLY; fi

    # SPEND FIRST (A's review, item 1): a bank row that cannot be rewritten is then a clean failure BEFORE anything is granted, instead of granting and leaving
    # the coins in the bank to be converted a second time. coin_result.sh takes the same order. A grant that credits nothing puts the bank back (below).
    _cv_restore_bank() { _bank_set "$CLIENT_MAC" "$BANKED" || _log "[convert] WARNING: bank restore failed for $CLIENT_MAC (should be $BANKED)"; }
    _bank_set "$CLIENT_MAC" "$_CV_LEFT" || _err "try_again"

    _CV_REASON=""; _CV_RESUMED=false; _CV_NREM=0
    if [ "$_CV_TO" = time ]; then
        if ! _cv_grant_time "$_CV_GRANT"; then
            _cv_restore_bank
            _err "try_again"
        fi
        [ "$_CV_GRANT" = RESUME ] && _CV_RESUMED=true
    else
        # DATA_LOCK held around grant_data with a bounded wait (datalib's contract: the rvd_* calls inside then do not wait for it)
        _GOT=0; DATA_GRANT_REASON=""
        if type grant_data >/dev/null 2>&1 && type data_lock >/dev/null 2>&1; then
            if data_lock "${DATA_CGI_POLLS:-50}"; then
                grant_data "$CLIENT_MAC" "$_CV_TOTAL" "$_CV_EXP" "$_CV_VAL" "$_CV_GRANT" && _GOT=1
                data_unlock
            else
                DATA_GRANT_REASON=lock
            fi
        fi
        if [ "$_GOT" = 1 ]; then
            [ "$_CV_GRANT" = RESUME ] && _CV_RESUMED=true
        else
            case "${DATA_GRANT_REASON:-}" in
                no_class|whitelisted|rules) _CV_REASON="$DATA_GRANT_REASON" ;;    # credited and paused (spec 2.2 step 5)
                lock) _cv_restore_bank; _err "busy" ;;
                *)    _cv_restore_bank; _err "try_again" ;;                       # nothing credited: the coins go back
            esac
        fi
    fi
    # (the leftover pesos were written to the bank before the grant, above)
    # A conversion is a sale: the empty sessions before it are no longer held against this customer (coin_result.sh, _strike_clear)
    if $BB grep -q "^$CLIENT_MAC " /tmp/coin_strikes.txt 2>/dev/null; then
        $BB grep -v "^$CLIENT_MAC " /tmp/coin_strikes.txt > /tmp/cs.tmp 2>/dev/null
        $BB mv /tmp/cs.tmp /tmp/coin_strikes.txt
        $BB chmod 600 /tmp/coin_strikes.txt 2>/dev/null
    fi

    _CV_MODE=none; [ "$_CV_RD" = 1 ] && _CV_MODE=data; [ "$_CV_RT" = 1 ] && _CV_MODE=time
    [ "$_CV_RESUMED" = true ] && _CV_MODE=$_CV_TO
    if [ "$_CV_TO" = time ]; then _CV_MIN=$_CV_TOTAL; _CV_BYT=0; else _CV_MIN=0; _CV_BYT=$_CV_TOTAL; fi

    # Alert, once: TPL_NEW_SALE (time) or TPL_DATA_NEW_SALE (data). Revenue is not recorded again.
    _cva=$($BB grep -c '.' "$SESSION_FILE" 2>/dev/null); _cvb=$($BB grep -c '.' "$DATA_ACTIVE_FILE" 2>/dev/null)     # a missing file prints nothing: default each to 0
    _CV_ACTIVE=$(( ${_cva:-0} + ${_cvb:-0} ))
    _unlock
    if type tpl_render >/dev/null 2>&1; then
        _INCOME=$(/lmepisowifi/hotspot/income.sh get 2>/dev/null)
        _I_D=$(printf '%s' "$_INCOME" | awk -F'"daily":'   '{split($2,a,"[,}]"); print a[1]+0}')
        _I_M=$(printf '%s' "$_INCOME" | awk -F'"monthly":' '{split($2,a,"[,}]"); print a[1]+0}')
        _I_Y=$(printf '%s' "$_INCOME" | awk -F'"yearly":'  '{split($2,a,"[,}]"); print a[1]+0}')
        if [ "$_CV_TO" = time ] && [ -n "${TPL_NEW_SALE:-}" ]; then
            _fdhm() { awk -v s="$1" 'BEGIN{s=int(s); if(s<0)s=0; d=int(s/86400); s=s%86400; h=int(s/3600); s=s%3600; m=int(s/60); o=""; sep=""; if(d>0){o=o sep d "d"; sep=" "} if(h>0||d>0){o=o sep h "h"; sep=" "} o=o sep m "m"; print o}'; }
            _CV_MSG=$(tpl_render "$TPL_NEW_SALE" totaltime "$(_fdhm "$_CV_NREM")" addedtime "$(_fdhm $(( _CV_TOTAL * 60 )))" remainingtime "$(_fdhm "$_CV_NREM")" \
                insertcoinamt "$(( BANKED - _CV_LEFT ))" mac "$CLIENT_MAC" nodemcu "Portal (convert)" activeusrcount "$_CV_ACTIVE" \
                dailyamt "${_I_D:-0}" monthlyamt "${_I_M:-0}" yearlyamt "${_I_Y:-0}" date "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)")
            ( /lmepisowifi/hotspot/notify.sh "$_CV_MSG" "" new_sale >/dev/null 2>&1 </dev/null & )
        elif [ "$_CV_TO" = data ] && [ -n "${TPL_DATA_NEW_SALE:-}" ]; then
            _cvA="$DATA_ACTIVE_FILE"; [ -f "$_cvA" ] || _cvA=/dev/null     # a missing file would stop awk (BusyBox: fatal), and the number would read 0
            _cvF="$DATA_FILE"; [ -f "$_cvF" ] || _cvF=/dev/null
            _cvr=$($BB awk -v m="$CLIENT_MAC" 'FILENAME == ARGV[1] { if ($1 == m) { r = $5; f = 1 } next } !f && $1 == m { r = $2 } END { printf "%.0f", r + 0 }' "$_cvA" "$_cvF" 2>/dev/null)
            _cvt=$($BB awk -v m="$CLIENT_MAC" '$1 == m { printf "%.0f", $3; exit }' "$DATA_FILE" 2>/dev/null)
            _CV_MSG=$(tpl_render "$TPL_DATA_NEW_SALE" addeddata "$(_fmt_bytes "$_CV_TOTAL")" totaldata "$(_fmt_bytes "${_cvt:-0}")" remainingdata "$(_fmt_bytes "${_cvr:-0}")" \
                insertcoinamt "$(( BANKED - _CV_LEFT ))" mac "$CLIENT_MAC" nodemcu "Portal (convert)" activeusrcount "$_CV_ACTIVE" \
                dailyamt "${_I_D:-0}" monthlyamt "${_I_M:-0}" yearlyamt "${_I_Y:-0}" date "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)")
            ( /lmepisowifi/hotspot/notify.sh "$_CV_MSG" "" new_sale >/dev/null 2>&1 </dev/null & )
        fi
    fi
    _CV_RSN=""; [ -n "$_CV_REASON" ] && _CV_RSN=",\"reason\":\"$_CV_REASON\""
    _ok "{\"ok\":true,\"to\":\"$_CV_TO\",\"minutes\":$_CV_MIN,\"data_bytes\":$_CV_BYT,\"banked\":$_CV_LEFT,\"resumed\":$_CV_RESUMED,\"mode\":\"$_CV_MODE\"$_CV_RSN}"
fi

[ -f /tmp/coin_enabled ] || _err "Coin feature not available"
[ -n "$CLIENT_MAC" ] || _err "Cannot identify device"

# --- Greedy time calculator: largest-denomination first ---
# Minutes for $1 pesos into _MIN, and into PSFX, with a data rate, the data preview next to "minutes" (what the same coins would buy as data).
# One awk for both lists (the first line is time, the second data), with the rules of _greedy. No coins yet, which is most polls, needs none.
_preview() {
    _MIN=0; PSFX=""; [ "$DATA_ON" = 1 ] && PSFX=',"data_bytes":0'
    [ "$1" = 0 ] && return 0
    _pv="$COIN_RATES $1"
    [ "$DATA_ON" = 1 ] && _pv="$_pv$NL$DATA_RATES $1"
    _MIN=$(awk '
    {
        amt=$NF; n=NF-1
        for(i=1;i<=n;i++){split($i,a,":");pesos[i]=a[1]+0;mins[i]=a[2]+0}
        for(i=1;i<n;i++) for(j=i+1;j<=n;j++)
            if(pesos[j]>pesos[i]){
                tp=pesos[i];pesos[i]=pesos[j];pesos[j]=tp
                tm=mins[i]; mins[i]=mins[j]; mins[j]=tm
            }
        rem=amt+0; total=0
        for(i=1;i<=n;i++){
            b=(NR==1) ? 1 : int(mins[i]*1000000+0.5)
            if(pesos[i]>0 && b>0){
                c=int(rem/pesos[i]); total+=c*(NR==1 ? mins[i] : b); rem-=c*pesos[i]
            }
        }
        if(NR==1) print total; else printf "%.0f\n", total
    }' <<EOT
$_pv
EOT
)
    [ "$DATA_ON" = 1 ] && PSFX=",\"data_bytes\":${_MIN#*"$NL"}"
    _MIN=${_MIN%%"$NL"*}
}

case "$ACTION" in

# ----------------------------------------------------------------
start)
    read -r NOW _rx < /proc/uptime; NOW=${NOW%%.*}
    [ -e /tmp/coin_strikes.txt ] || touch /tmp/coin_strikes.txt

    # --- DoS PREVENTION 3: ANTI-GRIEFING STRIKE SYSTEM ---
    if [ "${COIN_STRIKE_ENABLED:-1}" = "1" ]; then
        STRIKE_DATA=""
        [ -s /tmp/coin_strikes.txt ] && STRIKE_DATA=$($BB grep "^$CLIENT_MAC " /tmp/coin_strikes.txt 2>/dev/null)
        if [ -n "$STRIKE_DATA" ]; then
            STRIKES=$(printf '%s' "$STRIKE_DATA" | $BB awk '{print $2}')
            LAST_STRIKE=$(printf '%s' "$STRIKE_DATA" | $BB awk '{print $3}')
            _ST=${COIN_STRIKE_THRESHOLD:-3}
            _CD=${COIN_COOLDOWN:-300}
            if [ "$STRIKES" -ge "$_ST" ]; then
                _SINCE=$(( NOW - LAST_STRIKE ))
                if [ "$_SINCE" -lt "$_CD" ]; then
                    _WAIT_MINS=$(( (_CD - _SINCE + 59) / 60 ))
                    _err "Temporarily suspended. Please wait ${_WAIT_MINS} more minute(s)."
                else
                    $BB grep -v "^$CLIENT_MAC " /tmp/coin_strikes.txt > /tmp/cs.tmp 2>/dev/null
                    $BB mv /tmp/cs.tmp /tmp/coin_strikes.txt
                    $BB chmod 600 /tmp/coin_strikes.txt 2>/dev/null
                fi
            fi
        fi
    fi

    # Resolve which physical unit this request targets, and refuse anything
    # that doesn't map to a real, in-service node — otherwise a stale/removed
    # id would fall through to empty IP/PORT/PSK and fail confusingly deep
    # inside the wget calls below instead of with a clear error right here.
    _node_load "$NODE_ID"
    { [ -n "$_N_IP" ] && [ "${_N_EN:-1}" = "1" ]; } || _err "Selected coin slot is unavailable"

    # One live coin session per client across ALL units. The lock check below
    # is per-node, so without this a client could open a session on slot 2
    # while still holding one on slot 1; the config/resume path assumes a
    # client holds at most one lock and would only ever resume the first. An
    # orphaned or expired lock (no session file, or older than the same
    # staleness window used below) is ignored so it can't block anyone.
    for _xn in $(_node_ids); do
        [ "$_xn" = "$NODE_ID" ] && continue
        _xlf="/tmp/coin_lock_${_xn}"
        [ -f "$_xlf" ] || continue
        _rd "$_xlf"
        [ "$_R3" = "$CLIENT_MAC" ] || continue
        [ -f "/tmp/coin_sessions/${_R1}" ] || continue
        _xl_time=$_R2
        case "$_xl_time" in ''|*[!0-9]*) continue ;; esac
        _lock_holds "$_R1" "$_xl_time" "$_R4" || continue
        _err "You already have a coin session open on another slot. Finish or cancel it first."
    done

    LOCK_FILE="/tmp/coin_lock_${NODE_ID}"
    QFILE="/tmp/coin_queue_${NODE_ID}.txt"

    # Somebody else's lock, and we may wait in line: step 3 then writes the queue anew, stale entries dropped, so step 1 would be work done twice.
    # This is the request that repeats every 3 s for each customer in the line.
    _HAS_LOCK=0; _Q_LATER=0
    if [ -f "$LOCK_FILE" ]; then
        _HAS_LOCK=1; _rd "$LOCK_FILE"
        LOCK_SID=$_R1; LOCK_TIME=$_R2; LOCK_MAC=$_R3; LOCK_STATE=$_R4
        case "$LOCK_TIME" in ''|*[!0-9]*|0?*|??????????*) ;; *)
            if [ "$LOCK_MAC" != "$CLIENT_MAC" ] && _lock_holds "$LOCK_SID" "$LOCK_TIME" "$LOCK_STATE" && [ "${COIN_QUEUE_ENABLED:-1}" != "0" ] \
               && { [ "${COIN_REQUIRE_INTERNET:-0}" != "1" ] || [ -f "${INTERNET_UP_FILE:-/tmp/internet_up}" ]; }; then _Q_LATER=1; fi ;;
        esac
    fi

    # 1. Clean stale queue entries (>10s old)
    if [ "$_Q_LATER" = 0 ] && [ -f "$QFILE" ]; then
        $BB awk -v now="$NOW" 'now - $2 < 10 {print $0}' "$QFILE" > "${QFILE}.tmp"
        $BB mv "${QFILE}.tmp" "$QFILE"
    fi

    # 2. Check Lock
    LOCKED=0
    if [ "$_HAS_LOCK" = 1 ]; then
        # A CANCELLING lock should clear itself quickly — NodeMCU normally
        # finalizes within about a second of a cancel/done. Don't make a
        # client who immediately re-clicks "Insert Coin" wait up to
        # COIN_TIMEOUT+15s just because the teardown POST hasn't landed yet
        # (or, if NodeMCU lost power mid-cancel, never will).
        # (_lock_holds has the limits.)
        if _lock_holds "$LOCK_SID" "$LOCK_TIME" "$LOCK_STATE"; then
            if [ "$LOCK_MAC" = "$CLIENT_MAC" ]; then
                if [ "$LOCK_STATE" = "PENDING" ]; then
                    _err "Connecting to coin slot, please wait a moment..."
                elif [ "$LOCK_STATE" = "CANCELLING" ]; then
                    _err "Finishing previous session, please wait a moment..."
                else
                    # It's me, returning my existing confirmed session — but
                    # only if NodeMCU actually still recognizes this sid as
                    # its live, active session. If NodeMCU lost power (or
                    # rebooted, or already tore the session down), it won't
                    # answer with a validly-signed reply, and we must not
                    # hand back a fabricated "resumed" countdown for a coin
                    # slot that isn't actually listening for coins anymore —
                    # drop the stale lock/session and fall through below to
                    # open a brand new one instead.
                    RESUME_AMOUNT=0
                    RESUME_REMAINING=$COIN_TIMEOUT
                    R_VERIFIED=0
                    _md5 "${_N_PSK}:${LOCK_SID}:poll"; R_POLL_SIG=$_MD5
                    _bank_get "$CLIENT_MAC"; BANKED=$_BANK
                    R_LIVE=$(wget -q -T 2 -O - \
                        "http://${_N_IP}:${_N_PORT}/status?sid=${LOCK_SID}&sig=${R_POLL_SIG}" \
                        2>/dev/null)
                    R_ACTIVE=1
                    if [ -n "$R_LIVE" ]; then
                        # NodeMCU now answers a sid it doesn't recognize with a
                        # signed "active":false 200 (see handle_coin_status in
                        # the firmware) instead of an unsigned 404 — a 404's
                        # body never reached us anyway (wget only reads a 2xx
                        # body), so this is what actually lets a session
                        # NodeMCU has ALREADY correctly finished be told apart
                        # from one it genuinely can't be reached for at all.
                        case "$R_LIVE" in *'"active":false'*) R_ACTIVE=0 ;; esac
                        _reply_num "$R_LIVE" amount; R_RAW_AMT=$_RV
                        _reply_sig "$R_LIVE"; R_RAW_SIG=$_RV
                        _md5 "${_N_PSK}:${LOCK_SID}:${R_RAW_AMT}:status"; R_EXP_SIG=$_MD5
                        if [ -n "$R_RAW_SIG" ] && [ "$R_RAW_SIG" = "$R_EXP_SIG" ]; then
                            R_VERIFIED=1
                            RESUME_AMOUNT=${R_RAW_AMT:-0}
                            _reply_num "$R_LIVE" remaining; R_RAW_REM=$_RV
                            [ -n "$R_RAW_REM" ] && RESUME_REMAINING=$R_RAW_REM
                        fi
                    fi

                    if [ "$R_VERIFIED" -eq 1 ] && [ "$R_ACTIVE" -eq 1 ]; then
                        # Fold in BANKED same as the fresh-start and poll
                        # responses do — RESUME_AMOUNT is only this live
                        # session's own coins, so without this a reload
                        # mid-session would show a lower total than the very
                        # next poll response a second later.
                        RESUME_TOTAL=$(( BANKED + RESUME_AMOUNT ))
                        _preview "$RESUME_TOTAL"; RESUME_MINUTES=$_MIN
                        _ok "{\"sid\":\"$LOCK_SID\",\"timeout\":$COIN_TIMEOUT,\"remaining\":$RESUME_REMAINING,\"amount\":$RESUME_TOTAL,\"minutes\":$RESUME_MINUTES,\"resumed\":true${PSFX}}"
                    fi

                    # Don't just drop this session's coins on the floor: the
                    # last poll that DID get a PSK-verified reply from
                    # NodeMCU (before it went quiet, or before it confirmed
                    # the session is over) already wrote its checked amount
                    # to .amt, so we know FOR A FACT — it's signed, not
                    # guessed — that this many pesos were really inserted
                    # for this SID. Fold that known-good amount into the
                    # customer's coin bank so it survives as spendable
                    # balance instead of vanishing, whichever of the three
                    # ways below we ended up here.
                    #
                    # Also stamp a .result marker for this SID so that IF
                    # NodeMCU turns out not to be truly dead and later
                    # replays this exact session — either a normal
                    # end-of-session POST or a flash-crash recovery replay
                    # — coin_result.sh's existing duplicate-SID guard
                    # (RESULT_PATH, checked before either grant path runs)
                    # recognizes it as already handled and reports
                    # "duplicate" instead of granting the same coins again
                    # on top of the bank credit we just gave. Skipped
                    # entirely when there's nothing banked (R_STALE_AMT=0)
                    # — a zero-amount replay is already a no-op downstream.
                    R_STALE_AMT=$(cat "/tmp/coin_sessions/${LOCK_SID}.amt" 2>/dev/null)
                    case "$R_STALE_AMT" in ''|*[!0-9]*) R_STALE_AMT=0 ;; esac
                    if [ "$R_STALE_AMT" -gt 0 ]; then
                        _lock
                        # This exact SID can also be rescued from the poll
                        # action's own LIVE_ACTIVE:false branch (NodeMCU
                        # coming back online after its reboot and reporting
                        # it doesn't know this sid), or genuinely finalized
                        # by NodeMCU's own delayed-but-real end-of-session
                        # POST landing right now. Both paths — and this one
                        # — write the SAME .result marker, but only AFTER
                        # doing their own _bank_add, so without this check
                        # two of them racing each other bank the same coins
                        # twice: whichever gets here first correctly banks
                        # R_STALE_AMT, and without re-checking, whichever
                        # gets here second would bank the identical amount
                        # again on top. Checking-and-claiming it here, inside
                        # the same _lock every one of those paths shares,
                        # makes this a single atomic "is it still mine to
                        # bank" test instead of a check then an act two
                        # requests can both pass through.
                        if [ -f "/tmp/coin_sessions/${LOCK_SID}.result" ]; then
                            _unlock
                        elif ! _bank_add "$CLIENT_MAC" "$R_STALE_AMT"; then
                            _unlock
                            _err "The router storage is full. Please tell the owner."       # flash full: the coins stay where they are, and the coin slot's own report still counts
                        else
                            printf '%s 0\n' "$R_STALE_AMT" > "/tmp/coin_sessions/${LOCK_SID}.result"
                            printf '%s\n' "$R_STALE_AMT" > "/tmp/coin_sessions/${LOCK_SID}.got.result"
                            _unlock
                            # This rescue bypasses coin_result.sh entirely, which is
                            # normally the only place a physically-inserted coin gets
                            # counted as income (at time of insertion, regardless of
                            # whether it crosses a rate tier) and reported to
                            # Telegram/Discord. Without this, a coin rescued here
                            # would still convert to time correctly once later spent
                            # from the bank, but would never show up in income.sh's
                            # daily/monthly/yearly totals or send a notification.
                            # Record and report it now, same event key coin_result.sh
                            # uses for an ordinary below-tier top-up, so it isn't lost
                            # and existing per-event mute settings still apply.
                            /lmepisowifi/hotspot/income.sh add "$R_STALE_AMT" >/dev/null 2>&1
                            _R_MSG=$(tpl_render "$TPL_COINS_INSERTED" insertcoinamt "$R_STALE_AMT" mac "$CLIENT_MAC" nodemcu "$(_node_label "$NODE_ID")")
                            ( /lmepisowifi/hotspot/notify.sh "$_R_MSG" "" coins_inserted >/dev/null 2>&1 </dev/null & )
                        fi
                    fi

                    if [ "$R_VERIFIED" -eq 1 ] && [ "$R_ACTIVE" -eq 0 ]; then
                        # NodeMCU AUTHORITATIVELY confirmed the session is
                        # over — not an error, just a page reload racing a
                        # session that finished normally. No alert.
                        :
                    elif [ -n "$R_LIVE" ]; then
                        _coin_alert "RESUME_SIG_MISMATCH" "SID=${LOCK_SID} response received but HMAC invalid — PSK mismatch or tampered reply"
                    else
                        _coin_alert "RESUME_NODEMCU_OFFLINE" "SID=${LOCK_SID} no response from NodeMCU (node ${NODE_ID}) at ${_N_IP}:${_N_PORT} during resume check — stale lock dropped, ₱${R_STALE_AMT} banked to ${CLIENT_MAC}"
                    fi
                    # This SID's coins are now either banked just above
                    # (_bank_add) or were zero to begin with — either way the
                    # non-volatile crash mirror for this SID is no longer
                    # needed. Without this, startup.sh's boot replay keeps
                    # rediscovering the same mirror on every future reboot and
                    # re-credits R_STALE_AMT into the bank again, even long
                    # after it's been spent.
                    _clear_pending "$LOCK_SID"
                    rm -f "$LOCK_FILE" "/tmp/coin_sessions/${LOCK_SID}" \
                        "/tmp/coin_sessions/${LOCK_SID}.miss" "/tmp/coin_sessions/${LOCK_SID}.amt" \
                        "/tmp/coin_sessions/${LOCK_SID}.rem"
                fi
            else
                LOCKED=1
            fi
        else
            # Lock aged out with no liveness check performed at all — by now
            # this SID's own poll-driven expiry has normally already run (and
            # already cleared its mirror), but drop it here too in case it's
            # somehow still sitting on flash, for the same reason as above.
            # Coins of a customer who closed the page and whose NodeMCU never reported go to their saved coins first.
            _rescue_sid "$LOCK_SID" "$NODE_ID" && _clear_pending "$LOCK_SID"
            rm -f "$LOCK_FILE" "/tmp/coin_sessions/${LOCK_SID}" \
                "/tmp/coin_sessions/${LOCK_SID}.miss" "/tmp/coin_sessions/${LOCK_SID}.amt" \
                "/tmp/coin_sessions/${LOCK_SID}.rem"
        fi
    fi

    # If we get here, this request isn't resuming/pending/cancelling an
    # existing lock of ours (those branches above all _ok/_err and exit
    # before reaching this point) — it's about to open a brand new session
    # or queue for one. Gate that specifically on internet connectivity so
    # an outage never interrupts coins someone already has in flight, only
    # blocks new ones from starting.
    if [ "${COIN_REQUIRE_INTERNET:-0}" = "1" ] && [ ! -f "${INTERNET_UP_FILE:-/tmp/internet_up}" ]; then
        _err "No internet connection. Coin insertion is temporarily unavailable."
    fi

    # 3. Check Queue & Determine Flow
    if [ "$LOCKED" -eq 0 ]; then
        # Check if anyone is waiting in line ahead of us
        _rd "$QFILE"; FIRST_MAC=$_R1
        if [ -n "$FIRST_MAC" ] && [ "$FIRST_MAC" != "$CLIENT_MAC" ]; then
            LOCKED=1 # Someone else is first in line
        fi
    fi

    if [ "$LOCKED" -eq 1 ]; then
        # Waiting-line feature master switch. When off, don't put this
        # client on hold at all — just turn them away so they can try the
        # slot again later themselves instead of sitting in an unattended
        # queue. Nothing is written to QFILE in this branch, so it simply
        # never accumulates entries while the switch is off.
        if [ "${COIN_QUEUE_ENABLED:-1}" = "0" ]; then
            _err "Coin slot is in use, try again later."
        fi

        # Enqueue user / Refresh their spot in line: everybody else who is not stale, then us, at the end. The number of lines is our position.
        _qf="$QFILE"; [ -f "$_qf" ] || _qf=/dev/null
        POS=$($BB awk -v mac="$CLIENT_MAC " -v now="$NOW" -v out="${QFILE}.tmp" '
            now - $2 < 10 && index($0, mac) != 1 { print > out; n++ }
            END { print mac now > out; print n + 1 }' "$_qf")
        $BB mv "${QFILE}.tmp" "$QFILE"

        _ok "{\"queued\":true,\"position\":$POS}"
    fi

    # If I am here, it's my turn. Remove me from queue if I was in it.
    if [ -f "$QFILE" ]; then
        $BB grep -v "^$CLIENT_MAC " "$QFILE" > "${QFILE}.tmp" 2>/dev/null
        $BB mv "${QFILE}.tmp" "$QFILE"
    fi

    # Generate SID: uptime + MAC + PID + random → md5 → first 16 hex chars
    SID=$(printf '%s%s%d%d' \
        "$(awk '{print $1$2}' /proc/uptime)" \
        "$CLIENT_MAC" "$$" "$RANDOM" \
        | md5sum | awk '{print substr($1,1,16)}')

    _md5 "${_N_PSK}:${SID}:start"; START_SIG=$_MD5
    _bank_get "$CLIENT_MAC"; BANKED=$_BANK      # read here: coins rescued above are in it

    # Bind this SID to the client's MAC + creation time + last-seen heartbeat
    # + which node it belongs to. last_seen starts equal to creation time and
    # gets refreshed on every poll that gets a verified live response from
    # NodeMCU — this is what lets a rolling (per-coin-reset) session run past
    # the original window without being treated as abandoned. The node id is
    # what lets poll/cancel (which only ever see the sid) find their way back
    # to the right unit's IP/PORT/PSK.
    printf '%s %s %s %s\n' "$CLIENT_MAC" "$NOW" "$NOW" "$NODE_ID" > "/tmp/coin_sessions/${SID}"

    # Write a PENDING lock. Prevents parallel requests, but ignores automatic UI page reloads.
    printf '%s %s %s %s\n' "$SID" "$NOW" "$CLIENT_MAC" "PENDING" > "$LOCK_FILE"

    # Contact NodeMCU — it verifies START_SIG before accepting coins. We also
    # hand it the client MAC so that, if power is cut mid-session, NodeMCU can
    # POST a signed recovery grant for this exact device on its next boot (see
    # recoverSessionFromFlash in the firmware + the recover branch in
    # coin_result.sh). The MAC is not part of START_SIG, but that's fine: a
    # forged MAC only ever credits time to some *other* real device's account
    # and can't manufacture coins, while coin_result.sh still verifies the PSK
    # signature before granting anything.
RESP=$(wget -q -T 5 -O - \
    "http://${_N_IP}:${_N_PORT}/start?sid=${SID}&sig=${START_SIG}&timeout=${COIN_TIMEOUT}&mac=${CLIENT_MAC}" \
    2>/dev/null)
_log "[start] NodeMCU raw reply: '$RESP'"

    if printf '%s' "$RESP" | grep -q '"ok"'; then
        OK_VAL=$(printf '%s' "$RESP" | grep -o '"ok":[a-z]*' | grep -o '[a-z]*$')

        [ "$OK_VAL" = "true" ] || {
            _coin_alert "NODEMCU_REJECTED_START" "SID=${SID} NodeMCU returned ok:${OK_VAL:-missing} — firmware rejected the session start"
            rm -f "/tmp/coin_sessions/${SID}" "$LOCK_FILE"
            _err "System rejected Insert Coin attempt."
        }        
        # Success! Upgrade lock to ACTIVE
        printf '%s %s %s %s\n' "$SID" "$NOW" "$CLIENT_MAC" "ACTIVE" > "$LOCK_FILE"
        
        # No coins have landed on this brand-new session yet, so the only
        # money in play right now is whatever's already banked (BANKED,
        # above) — report it so the modal opens showing the customer's real
        # available balance instead of resetting to ₱0.
        _preview "$BANKED"
        _ok "{\"sid\":\"$SID\",\"timeout\":$COIN_TIMEOUT,\"amount\":$BANKED,\"minutes\":${_MIN}${PSFX}}"
    else
        _coin_alert "NODEMCU_OFFLINE" "SID=${SID} no response from NodeMCU (node ${NODE_ID}) at ${_N_IP}:${_N_PORT}/start"
        # Perhaps only its answer got lost: then the coin slot is open for a session that nobody has, and refuses everybody for minutes
        _md5 "${_N_PSK}:${SID}:cancel"
        ( wget -q -T 5 -O /dev/null "http://${_N_IP}:${_N_PORT}/cancel?sid=${SID}&sig=${_MD5}" >/dev/null 2>&1 </dev/null & )
        rm -f "/tmp/coin_sessions/${SID}" "$LOCK_FILE"
        _err "Coinslot Offline, notify the vendo owner if this persists."
    fi
    ;;

# ----------------------------------------------------------------
# ----------------------------------------------------------------
poll)
    get_qs "sid"; SID=$_QS
    [ -n "$SID" ] || _err "Missing sid"
    _sid_ok "$SID" || _err "Invalid sid"

    SESSION_PATH="/tmp/coin_sessions/${SID}"
    RESULT_PATH="/tmp/coin_sessions/${SID}.result"
    read -r NOW _rx < /proc/uptime; NOW=${NOW%%.*}

    # before the test for a result: a finished session changes the bank first
    _bank_get "$CLIENT_MAC"; BANKED=$_BANK

    # NodeMCU already posted the result
    if [ -f "$RESULT_PATH" ]; then
        _rd "$RESULT_PATH"; AMOUNT=$_R1; MINUTES=$_R2
        _res_sfx "$RESULT_PATH"
        _ok "{\"status\":\"complete\",\"amount\":${AMOUNT},\"minutes\":${MINUTES}${RSFX}}"
    fi

    # Session file must exist and belong to this client
    [ -f "$SESSION_PATH" ] || _ok "{\"status\":\"expired\",\"amount\":0,\"minutes\":0${DZ}}"
    _rd "$SESSION_PATH"; SESSION_MAC=$_R1
    [ "$SESSION_MAC" = "$CLIENT_MAC" ] || _err "Session mismatch"

    CREATED_AT=$_R2; LAST_SEEN=${_R3:-$_R2}; SESSION_NODE=${_R4:-1}
    SINCE_SEEN=$(( NOW - LAST_SEEN ))

    _node_load "$SESSION_NODE"

    RECONNECT_GRACE=${COIN_RECONNECT_GRACE:-300}

    MISS_PATH="${SESSION_PATH}.miss"
    AMT_PATH="${SESSION_PATH}.amt"
    REM_PATH="${SESSION_PATH}.rem"
    GONE_PATH="${SESSION_PATH}.gone"

    LOCK_FILE_FOR_NODE="/tmp/coin_lock_${SESSION_NODE}"
    CANCEL_GIVEUP=0
    if [ -f "$LOCK_FILE_FOR_NODE" ]; then
        _rd "$LOCK_FILE_FOR_NODE"; _LF_SID=$_R1; _LF_TIME=$_R2; _LF_STATE=$_R4
        if [ "$_LF_SID" = "$SID" ] && [ "$_LF_STATE" = "CANCELLING" ]; then
            case "$_LF_TIME" in ''|*[!0-9]*) _LF_TIME=$NOW ;; esac
            CANCEL_SINCE=$(( NOW - _LF_TIME ))
            [ "$CANCEL_SINCE" -gt "${COIN_CANCEL_GIVEUP:-15}" ] && CANCEL_GIVEUP=1
        fi
    fi

    REMAINING=$(( COIN_TIMEOUT - (NOW - CREATED_AT) ))
    [ "$REMAINING" -lt 0 ] && REMAINING=0

    # Hard expiry / cancel give-up
    if [ "$CANCEL_GIVEUP" -eq 1 ] || [ "$SINCE_SEEN" -gt $(( COIN_TIMEOUT + 25 + RECONNECT_GRACE )) ]; then
        _log "[poll] SID=$SID TIMEOUT/CANCEL triggered: CANCEL_GIVEUP=$CANCEL_GIVEUP SINCE_SEEN=$SINCE_SEEN"
        if [ -f "$RESULT_PATH" ]; then
            _rd "$RESULT_PATH"; _R_AMOUNT=$_R1; _R_MINUTES=$_R2
            rm -f "$SESSION_PATH" "$MISS_PATH" "$AMT_PATH" "$REM_PATH" "$GONE_PATH" "$LOCK_FILE_FOR_NODE"
            _clear_pending "$SID"
            _res_sfx "$RESULT_PATH"
            _ok "{\"status\":\"complete\",\"amount\":${_R_AMOUNT:-0},\"minutes\":${_R_MINUTES:-0}${RSFX}}"
        fi
        _rd "$AMT_PATH"; GIVEUP_AMT=${_R1:-0}
        if [ "$GIVEUP_AMT" -gt 0 ]; then
            _lock
            if [ -f "$RESULT_PATH" ]; then
                _unlock
                _rd "$RESULT_PATH"; _R_AMOUNT=$_R1; _R_MINUTES=$_R2
                rm -f "$SESSION_PATH" "$MISS_PATH" "$AMT_PATH" "$REM_PATH" "$GONE_PATH" "$LOCK_FILE_FOR_NODE"
                _clear_pending "$SID"
                _res_sfx "$RESULT_PATH"
                _ok "{\"status\":\"complete\",\"amount\":${_R_AMOUNT:-0},\"minutes\":${_R_MINUTES:-0}${RSFX}}"
            else
                _bank_add "$SESSION_MAC" "$GIVEUP_AMT"
                printf '%s 0\n' "$GIVEUP_AMT" > "$RESULT_PATH"
                _unlock
                /lmepisowifi/hotspot/income.sh add "$GIVEUP_AMT" >/dev/null 2>&1
                _G_MSG=$(tpl_render "$TPL_COINS_INSERTED" insertcoinamt "$GIVEUP_AMT" mac "$SESSION_MAC" nodemcu "$(_node_label "$SESSION_NODE")")
                ( /lmepisowifi/hotspot/notify.sh "$_G_MSG" "" coins_inserted >/dev/null 2>&1 </dev/null & )
            fi
        fi
        rm -f "$SESSION_PATH" "$MISS_PATH" "$AMT_PATH" "$REM_PATH" "$GONE_PATH" "$LOCK_FILE_FOR_NODE"
        _clear_pending "$SID"
        # NOT "complete": this coin.sh instance never ran the real tier-purchase
        # grant (that's coin_result.sh's job, and RESULT_PATH's absence up top
        # is exactly what means it never got the chance to). GIVEUP_AMT above
        # only ever gets _bank_add'd — preserved for the NEXT top-up to combine
        # with, not turned into active session time right now. Sending
        # "complete" here with minutes:0 would be doubly wrong: it collapses
        # into the frontend's "not enough coins" message even when the amount
        # banked genuinely would clear a tier (misleading — it did, it's just
        # not granted yet), and skips exitCoinReconnecting()'s cleanup of the
        # reconnect banner/paused progress-bar if this session had been
        # flapping beforehand, leaving both stuck for the next customer.
        # "expired" is what the frontend's 'expired' branch (still present,
        # unchanged) is built for: an accurate "your money is safe" message
        # either way, and it correctly tears down that leftover UI state.
        _preview "$GIVEUP_AMT"
        _ok "{\"status\":\"expired\",\"amount\":${GIVEUP_AMT},\"minutes\":${_MIN}${PSFX}}"
    fi

    # Read cached amount BEFORE calling wget so a racing coin_result.sh
    # deleting AMT_PATH cannot wipe this to 0 mid-poll
    _rd "$AMT_PATH"; LIVE_AMOUNT=${_R1:-0}

    # Query NodeMCU for live coin count — verify its response signature
    _md5 "${_N_PSK}:${SID}:poll"; POLL_SIG=$_MD5
    LIVE=$(wget -q -T 2 -O - \
        "http://${_N_IP}:${_N_PORT}/status?sid=${SID}&sig=${POLL_SIG}" \
        2>/dev/null)
    _log "[poll] SID=$SID node=$SESSION_NODE raw_reply='$LIVE'"

    LIVE_OK=0
    LIVE_ACTIVE=1
    if [ -n "$LIVE" ]; then
        case "$LIVE" in *'"active":false'*) LIVE_ACTIVE=0 ;; esac
        _reply_num "$LIVE" amount; RAW_AMT=$_RV
        _reply_sig "$LIVE"; RAW_SIG=$_RV
        _md5 "${_N_PSK}:${SID}:${RAW_AMT}:status"; EXP_SIG=$_MD5

        # Only trust the amount if NodeMCU signed it with the PSK
        if [ -n "$RAW_SIG" ] && [ "$RAW_SIG" = "$EXP_SIG" ]; then
            LIVE_OK=1
            if [ "$LIVE_ACTIVE" -eq 0 ]; then
                # 1. Did coin_result.sh already finalize and write .result?
                # If so, return its authoritative tally immediately!
                if [ -f "$RESULT_PATH" ]; then
                    _rd "$RESULT_PATH"; _R_AMOUNT=$_R1; _R_MINUTES=$_R2
                    rm -f "$SESSION_PATH" "$MISS_PATH" "$AMT_PATH" "$REM_PATH" "$GONE_PATH" "/tmp/coin_lock_${SESSION_NODE}"
                    _clear_pending "$SID"
                    _res_sfx "$RESULT_PATH"
                    _ok "{\"status\":\"complete\",\"amount\":${_R_AMOUNT:-0},\"minutes\":${_R_MINUTES:-0}${RSFX}}"
                fi

                # 2. NodeMCU is done, but its POST hasn't arrived yet.
                # Tolerate up to COIN_RESULT_GRACE_POLLS before falling back to rescue.
                _rd "$GONE_PATH"; GONE=$(( ${_R1:-0} + 1 ))
                echo "$GONE" > "$GONE_PATH" 2>/dev/null
                _log "[poll] SID=$SID active=false grace_count=$GONE"
                if [ "$GONE" -le "${COIN_RESULT_GRACE_POLLS:-4}" ]; then
                    _preview "$(( BANKED + LIVE_AMOUNT ))"; PREVIEW=$_MIN
                    _ok "{\"status\":\"active\",\"amount\":$(( BANKED + LIVE_AMOUNT )),\"minutes\":${PREVIEW},\"remaining\":0${PSFX}}"
                fi
                rm -f "$GONE_PATH" 2>/dev/null

                # 3. Grace expired with no POST — rescue cached coins as fallback
                if [ "$LIVE_AMOUNT" -gt 0 ]; then
                    _lock
                    if [ -f "$RESULT_PATH" ]; then
                        _unlock
                        _rd "$RESULT_PATH"; _R_AMOUNT=$_R1; _R_MINUTES=$_R2
                        rm -f "$SESSION_PATH" "$MISS_PATH" "$AMT_PATH" "$REM_PATH" "$GONE_PATH" "/tmp/coin_lock_${SESSION_NODE}"
                        _clear_pending "$SID"
                        _res_sfx "$RESULT_PATH"
                        _ok "{\"status\":\"complete\",\"amount\":${_R_AMOUNT:-0},\"minutes\":${_R_MINUTES:-0}${RSFX}}"
                    fi
                    _bank_add "$SESSION_MAC" "$LIVE_AMOUNT"
                    printf '%s 0\n' "$LIVE_AMOUNT" > "$RESULT_PATH"
                    _unlock
                    /lmepisowifi/hotspot/income.sh add "$LIVE_AMOUNT" >/dev/null 2>&1
                    _L_MSG=$(tpl_render "$TPL_COINS_INSERTED" insertcoinamt "$LIVE_AMOUNT" mac "$SESSION_MAC" nodemcu "$(_node_label "$SESSION_NODE")")
                    ( /lmepisowifi/hotspot/notify.sh "$_L_MSG" "" coins_inserted >/dev/null 2>&1 </dev/null & )
                fi
                rm -f "$SESSION_PATH" "$MISS_PATH" "$AMT_PATH" "$REM_PATH" "$GONE_PATH" "/tmp/coin_lock_${SESSION_NODE}"
                _clear_pending "$SID"
                # See the matching comment on the hard-timeout rescue path
                # above - same reasoning applies here: LIVE_AMOUNT only ever
                # gets _bank_add'd in this branch, never actually granted as
                # session time, so this must stay "expired" (not "complete")
                # with a real _preview() minutes value.
                _preview "$LIVE_AMOUNT"
                _ok "{\"status\":\"expired\",\"amount\":${LIVE_AMOUNT},\"minutes\":${_MIN}${PSFX}}"
            fi

            PREV_AMOUNT=$LIVE_AMOUNT          # what we had before this poll
            LIVE_AMOUNT=${RAW_AMT:-0}
            echo "$LIVE_AMOUNT" > "$AMT_PATH" 2>/dev/null

            if [ "${LIVE_AMOUNT:-0}" -gt 0 ] && [ "${LIVE_AMOUNT:-0}" != "${PREV_AMOUNT:-0}" ]; then
                _persist_pending "$SID" "$SESSION_MAC" "$LIVE_AMOUNT" "$CREATED_AT" "$SESSION_NODE"
            fi

            printf '%s %s %s %s\n' "$SESSION_MAC" "$CREATED_AT" "$NOW" "$SESSION_NODE" \
                > "/tmp/coin_sessions/${SID}.tmp" 2>/dev/null \
                && mv "/tmp/coin_sessions/${SID}.tmp" "$SESSION_PATH"

            _reply_num "$LIVE" remaining; RAW_REM=$_RV
            if [ -n "$RAW_REM" ]; then
                REMAINING=$RAW_REM
                echo "$REMAINING" > "$REM_PATH" 2>/dev/null
            fi
        else
            _coin_alert "POLL_SIG_MISMATCH" "SID=${SID} poll response received but HMAC invalid (got=${RAW_SIG} want=${EXP_SIG}) — PSK mismatch or tampered reply"
        fi
    fi

    TOTAL_AMOUNT=$(( BANKED + LIVE_AMOUNT ))

    if [ "$LIVE_OK" -eq 1 ]; then
        [ ! -e "$MISS_PATH" ] || rm -f "$MISS_PATH"
    else
        _rd "$MISS_PATH"; MISSES=$(( ${_R1:-0} + 1 ))
        echo "$MISSES" > "$MISS_PATH" 2>/dev/null
        if [ "$MISSES" -ge 4 ]; then
            _rd "$REM_PATH"; FROZEN_REM=${_R1:-$REMAINING}
            _preview "$TOTAL_AMOUNT"; PREVIEW=$_MIN
            _ok "{\"status\":\"reconnecting\",\"amount\":${TOTAL_AMOUNT},\"minutes\":${PREVIEW},\"remaining\":${FROZEN_REM}${PSFX}}"
        fi
    fi

    _preview "$TOTAL_AMOUNT"; PREVIEW=$_MIN
    _ok "{\"status\":\"active\",\"amount\":${TOTAL_AMOUNT},\"minutes\":${PREVIEW},\"remaining\":${REMAINING}${PSFX}}"
    ;;

# ----------------------------------------------------------------
cancel)
    read -r NOW _rx < /proc/uptime; NOW=${NOW%%.*}

    # Always remove the user from every node's waiting queue first — at this
    # point (no sid parsed yet) we don't know, and don't need to know, which
    # one they might have been queued for.
    for _nid in $(_node_ids); do
        _qf="/tmp/coin_queue_${_nid}.txt"
        [ -f "$_qf" ] || continue
        $BB grep -v "^$CLIENT_MAC " "$_qf" > /tmp/cq.tmp 2>/dev/null
        $BB mv /tmp/cq.tmp "$_qf"
    done

    get_qs "sid"; SID=$_QS
    if [ -z "$SID" ]; then
        # Request just wanted to leave the queue. Nothing more to cancel.
        _ok '{"ok":true,"msg":"left_queue"}'
    fi

    _sid_ok "$SID" || _err "Invalid sid"
    SESSION_PATH="/tmp/coin_sessions/${SID}"

    # If session already ended (result posted or file gone), that's fine
    [ -f "$SESSION_PATH" ] || _ok '{"ok":true,"msg":"already_ended"}'

    # Only the client who started the session can cancel it
    _rd "$SESSION_PATH"; SESSION_MAC=$_R1
    [ "$SESSION_MAC" = "$CLIENT_MAC" ] || _err "Session mismatch"

    # Which unit this session belongs to (see poll's SESSION_NODE comment).
    SESSION_NODE=${_R4:-1}
    _node_load "$SESSION_NODE"

    # Signed cancel request — NodeMCU verifies md5(PSK:SID:cancel) before
    # ending the session. The NodeMCU finalizes asynchronously (its own
    # loop() picks this up, not this handler) and POSTs the result to
    # coin_result.sh a moment later — so we deliberately do NOT delete
    # SESSION_PATH/coin_lock here. coin_result.sh is the only place that
    # ever deletes them, on every path (zero-amount and success). Deleting
    # them here would race ahead of that POST and cause "Session not found".
    #
    # We DO flip the lock to CANCELLING right now, though — otherwise a
    # client that closes the modal and immediately hits "Insert Coin" again
    # lands back in the start-action's ACTIVE branch, and NodeMCU can still
    # answer /status validly for a session that's mid-teardown (it only
    # goes quiet once endSession() finishes settling trailing pulses),
    # producing a resumed session with a countdown for something that's
    # actually being cancelled. CANCELLING makes start-action tell the
    # client to wait a beat instead of resuming.
    LOCK_FILE="/tmp/coin_lock_${SESSION_NODE}"
    if [ -f "$LOCK_FILE" ]; then
        _rd "$LOCK_FILE"; L_SID=$_R1
        [ "$L_SID" = "$SID" ] && \
            printf '%s %s %s %s\n' "$SID" "$NOW" "$CLIENT_MAC" "CANCELLING" > "$LOCK_FILE"
    fi

    _md5 "${_N_PSK}:${SID}:cancel"; CANCEL_SIG=$_MD5
    CANCEL_RESP=$(wget -q -T 5 -O - \
        "http://${_N_IP}:${_N_PORT}/cancel?sid=${SID}&sig=${CANCEL_SIG}" \
        2>/dev/null)
    [ -z "$CANCEL_RESP" ] && \
        _coin_alert "CANCEL_NO_RESPONSE" "SID=${SID} NodeMCU (node ${SESSION_NODE}) did not respond to /cancel — may be offline or mid-reboot"

    _ok '{"ok":true}'    ;;

# ----------------------------------------------------------------
# NOTE: A "reset" action used to live here (fetch nonce, sign with
# COIN_PSK, tell NodeMCU to wipe its WiFi config and drop back into
# the open PisoWifi-Setup AP). It was removed: this CGI is reachable
# by every connected hotspot client with no session/ownership check
# of any kind, and nothing in the frontend ever called it — so it
# was a zero-benefit, unauthenticated "brick the coin acceptor"
# button sitting on the public captive portal. coin.sh knowing
# COIN_PSK makes it the trusted side of that relationship, not a
# gate — the PSK signs requests *to* NodeMCU, it doesn't verify
# *who's* asking coin.sh to send them. If a reset feature is needed,
# it belongs in the authenticated www2 admin panel (session-checked),
# not here.

*)
    _err "Unknown action"
    ;;
esac
