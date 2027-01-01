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

# ---------------------------------------------------------------
# Auth gate — same pattern as lme.cgi
# ---------------------------------------------------------------
# Every request pays for the lines from here to the routing, so they start a program only where the shell cannot do it itself.
BROWSER_SESSION=""
case "$HTTP_COOKIE" in *session=*) BROWSER_SESSION=${HTTP_COOKIE##*session=}; BROWSER_SESSION=${BROWSER_SESSION%%;*} ;; esac
# Sanitize: session IDs are sha256 hex. Strip anything else to block
# path traversal (e.g. Cookie: session=../../config/foo) into rm/mv/cat.
case "$BROWSER_SESSION" in *[!a-fA-F0-9]*) BROWSER_SESSION=$(printf '%s' "$BROWSER_SESSION" | busybox tr -cd 'a-fA-F0-9') ;; esac
SESSION_FILE="/tmp/sessions/$BROWSER_SESSION"
GATE_CGI=hotspot; [ -f "$SESSION_FILE" ] || [ ! -f /lmepisowifi/www2/sh/user_gate.sh ] || . /lmepisowifi/www2/sh/user_gate.sh      # the regular user: only what user_perms.txt allows

if [ -z "$BROWSER_SESSION" ] || [ ! -f "$SESSION_FILE" ]; then
    printf "Status: 302 Found\r\n"
    printf "Location: /login.html\r\n\r\n"
    exit 0
fi

LAST=""; { read -r LAST < "$SESSION_FILE"; } 2>/dev/null
_LAST_LEN=${#LAST}
NOW=$(date +%s)
[ -z "$LAST" ] && LAST=$NOW

[ "${LAST:-0}" -lt 1000000000 ] 2>/dev/null && [ -f /lmepisowifi/www2/sh/session_clock.sh ] && . /lmepisowifi/www2/sh/session_clock.sh
if [ $((NOW - LAST)) -gt $SESSION_TIMEOUT ]; then
    rm -f "$SESSION_FILE"
    printf "Status: 302 Found\r\n"
    printf "Location: /login.html\r\n\r\n"
    exit 0
fi

# "<>" writes over the old time without emptying the file first: a login that sees an empty file at that moment deletes it, and the web
# terminal closes. A shorter time would leave the end of the old one behind, so that (the clock went back) goes through a new file.
if [ "${#NOW}" -ge "$_LAST_LEN" ]; then
    echo "$NOW" 1<> "$SESSION_FILE"
else
    _SESS_TMP=$(mktemp /tmp/sessions/.tmp.XXXXXX)
    echo "$NOW" > "$_SESS_TMP"
    busybox mv "$_SESS_TMP" "$SESSION_FILE"
fi
[ -f /lmepisowifi/www2/sh/syslog.sh ] && . /lmepisowifi/www2/sh/syslog.sh && log_request

# Clamp body size once for every action below: reject non-numeric and cap
# to 64KB so a malicious Content-Length can't force an oversized read (DoS).
case "${CONTENT_LENGTH:-0}" in *[!0-9]*|"") CONTENT_LENGTH=0 ;; esac
# The body into POST_DATA. It can come long after the check at the top: a regular user who was switched off meanwhile gets nothing done
read_body() { read -n "$CONTENT_LENGTH" POST_DATA; [ "$LME_ROLE" != user ] || user_still; }
# portal_upload and portal_audio_upload allow larger base64 payloads (up to ~15 MB)
_ACT_PRE=""
case "$QUERY_STRING" in *action=*)
    _ACT_PRE=${QUERY_STRING#*action=}
    # a second "action=" further on: none of the large uploads below
    case "${_ACT_PRE#"${_ACT_PRE%%&*}"}" in *action=*) _ACT_PRE="" ;; *) _ACT_PRE=${_ACT_PRE%%&*} ;; esac ;;
esac
if [ "$_ACT_PRE" = "portal_upload" ] || [ "$_ACT_PRE" = "portal_audio_upload" ]; then
    [ "$CONTENT_LENGTH" -gt 15728640 ] && CONTENT_LENGTH=15728640
elif [ "$_ACT_PRE" = "own_put" ]; then
    :      # goes straight to a file, and own_put refuses what is too large
elif [ "$_ACT_PRE" = "portal_css_save" ] || [ "$_ACT_PRE" = "portal_css_draft" ]; then
    # base64 of a <=24 KB stylesheet is ~33 KB (a bit more once +/= are
    # %-encoded). Anything cut short by this cap fails the css_len cross-check
    # in _pcss_read_post instead of being saved as a truncated stylesheet.
    [ "$CONTENT_LENGTH" -gt 61440   ] && CONTENT_LENGTH=61440
elif [ "$_ACT_PRE" = "users_import" ] || [ "$_ACT_PRE" = "data_import" ] || [ "$_ACT_PRE" = "coins_import" ]; then
    # A url-encoded users.txt (colons/spaces expand to %XX) needs more room
    # than the default cap for any deployment beyond a handful of users.
    [ "$CONTENT_LENGTH" -gt 1048576  ] && CONTENT_LENGTH=1048576
else
    [ "$CONTENT_LENGTH" -gt 65536   ] && CONTENT_LENGTH=65536
fi
# ---------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------
BB="busybox"
# The value of the url-encoded base64 field $1, from "name=value" lines. Only + / = come encoded. A picture is one line of
# millions of characters, and "sed s/%2B/+/g" on it takes minutes on the router: cut it at every "%" first.
b64_field() { $BB head -n 1 | $BB tr '%' '\n' | $BB sed "1s/^$1=//; 2,\$s/^2[Bb]/+/; 2,\$s/^2[Ff]/\//; 2,\$s/^3[Dd]/=/" | $BB tr -d '\n'; }
HDATA="/lmepisowifi/hotspot_data"
SESSION_DATA="/tmp/active_sessions.txt"
USERS_FILE="$HDATA/users.txt"
WHITELIST_FILE="$HDATA/whitelist.txt"
# One MAC per line: whoever's CURRENT paused USERS_FILE entry was paused by
# lmehspt.sh's inactivity watchdog (system/automatic) rather than an admin
# Kick or a customer's own Pause Time tap (both manual) — see
# pause_session()'s comment in lmehspt.sh for the full explanation. Kick and
# users_import below clear a MAC's line here since both are manual pauses.
AUTO_PAUSED_FILE="$HDATA/auto_paused.txt"
# Below-minimum-tier coin balances banked per-MAC by coin_result.sh — see
# that file's COIN_BANK_FILE comment for the full explanation.
COIN_BANK_FILE="$HDATA/coin_bank.txt"
# Free WiFi per-device claim/cooldown records - see hotspot/freewifi.sh.
FREE_CLAIM_FILE="$HDATA/free_claims.txt"
# WiFi Rates expiry/validity bucket tracking - see ratevalidity.sh.
[ -f /lmepisowifi/hotspot/ratevalidity.sh ] && . /lmepisowifi/hotspot/ratevalidity.sh
# mac_iface(): which bridge port a MAC is connected through (NodeMCUs page "Interface" column).
[ -f /lmepisowifi/hotspot/ifacelib.sh ] && . /lmepisowifi/hotspot/ifacelib.sh

# The trap of _lock goes with the lock: at the end of the request it would remove the lock a second time, and by then it can be
# somebody else's. INT and TERM stay ignored, as they are while the lock is held.
_unlock() { rm -rf /tmp/hotspot_session.lock 2>/dev/null; trap - EXIT; trap : INT TERM; }
_lock() {
    local i=0
    while ! mkdir /tmp/hotspot_session.lock 2>/dev/null; do
        # Only steal the lock once its holder is provably dead (see
        # lmehspt.sh's _lock for the full explanation) - a flat 5s wait was
        # force-breaking a live holder's lock under normal polling load and
        # letting two writers stomp the same USERS_FILE.tmp at once. This
        # must match the protocol used by coin_result.sh/login.sh/logout.sh/
        # status.sh/lmehspt.sh exactly (including writing our own pid below)
        # or THIS script's lock is the one that ends up looking "dead" to
        # them after just ~1s and gets stolen out from under it mid-write.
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
    { echo $$ > /tmp/hotspot_session.lock/pid; } 2>/dev/null
    trap _unlock EXIT INT TERM
}

# Stages "${USERS_FILE}.tmp" with every line except the one starting "$1 ",
# WITHOUT committing it - callers that need to append a replacement line
# first (kick/add_time/reset_time all do) can do so before calling
# _users_file_commit. Refuses (returns 1, tmp file removed) if grep
# couldn't actually read USERS_FILE in the first place. `grep -v` exit
# status: 0 = some lines kept, 1 = every line was a genuine match (also
# what a truly-empty file returns - normal for a fresh/just-touched file),
# 2+ = read/access error. Without this check, a single transient flash
# read glitch produces an empty tmp file that then gets committed over
# USERS_FILE unconditionally, wiping every user's balance in one request.
# Call this INSIDE _lock.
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
# Same guard as _users_file_stage_excl above, but for VOUCHER_FILE (admin
# voucher add/delete). Without the existed/rc check, a transient flash read
# glitch here would produce an empty tmp file that then gets moved over
# VOUCHER_FILE unconditionally, deleting every voucher in the database in
# one request. Returns 1 (VOUCHER_FILE left untouched) on a genuine read
# error; caller must not report success in that case.
_voucher_file_replace_excl() {
    local code="$1" existed=0 rc=0
    ! type _flash_room >/dev/null 2>&1 || _flash_room || return 1
    [ -e "$VOUCHER_FILE" ] && existed=1
    $BB grep -v "^${code} " "$VOUCHER_FILE" > "${VOUCHER_FILE}.tmp" 2>/dev/null || rc=$?
    if [ "$existed" -eq 0 ] || [ "$rc" -le 1 ]; then
        $BB mv "${VOUCHER_FILE}.tmp" "$VOUCHER_FILE"
        # Force this out to flash now rather than leaving it to the page
        # cache's own timing - see the matching comment in login.sh.
        busybox sync 2>/dev/null
        return 0
    fi
    rm -f "${VOUCHER_FILE}.tmp" 2>/dev/null
    logger -t lmehspt "vouchers.txt: refused overwrite after read error (rc=$rc) - kept existing file" 2>/dev/null
    return 1
}
# Same idea again, for NODEMCU_EXTRA_FILE (additional coin acceptor units).
# Rows are ID|TITLE|IP|MAC|PORT|PSK|ENABLED, so the match key is the leading
# "ID|" rather than a space-delimited code.
_nodemcu_file_replace_excl() {
    local id="$1" existed=0 rc=0
    ! type _flash_room >/dev/null 2>&1 || _flash_room || return 1
    [ -e "$NODEMCU_EXTRA_FILE" ] && existed=1
    $BB grep -v "^${id}|" "$NODEMCU_EXTRA_FILE" > "${NODEMCU_EXTRA_FILE}.tmp" 2>/dev/null || rc=$?
    if [ "$existed" -eq 0 ] || [ "$rc" -le 1 ]; then
        $BB mv "${NODEMCU_EXTRA_FILE}.tmp" "$NODEMCU_EXTRA_FILE"
        busybox sync 2>/dev/null
        return 0
    fi
    rm -f "${NODEMCU_EXTRA_FILE}.tmp" 2>/dev/null
    logger -t lmehspt "nodemcus_extra.txt: refused overwrite after read error (rc=$rc) - kept existing file" 2>/dev/null
    return 1
}
# True if $1 (an IP) already belongs to some OTHER configured node than $2
# (pass the id being edited, or "0" on add when there's nothing to exclude
# yet). Catches the admin accidentally pointing two units at the same
# address, which would otherwise silently break DHCP/ARP/firewall for
# whichever one loses the race.
_nodemcu_ip_in_use() {
    local ip="$1" exclude="$2" n1ip
    n1ip="${NODEMCU_IP:-$(read_lmehspt_var NODEMCU_IP)}"
    [ "$exclude" != "1" ] && [ "$ip" = "$n1ip" ] && return 0
    [ -f "$NODEMCU_EXTRA_FILE" ] || return 1
    $BB awk -F'|' -v ip="$ip" -v ex="$exclude" \
        '$1!=ex && $3==ip {f=1} END{exit !f}' "$NODEMCU_EXTRA_FILE"
}
# Same guard for MACs: true if $1 (12 hex, lowercase) already belongs to some
# OTHER configured node than $2 (pass "0" on add). Two units sharing a MAC would
# get two static_lease lines for one station and ambiguous ARP/PSK matching.
_nodemcu_mac_in_use() {
    local mac="$1" exclude="$2" n1mac
    n1mac=$(printf '%s' "${NODEMCU_MAC:-$(read_lmehspt_var NODEMCU_MAC)}" | $BB tr 'A-F' 'a-f' | $BB tr -cd '0-9a-f')
    [ "$exclude" != "1" ] && [ -n "$n1mac" ] && [ "$mac" = "$n1mac" ] && return 0
    [ -f "$NODEMCU_EXTRA_FILE" ] || return 1
    $BB awk -F'|' -v m="$mac" -v ex="$exclude" \
        '$1!=ex && tolower($4)==m {f=1} END{exit !f}' "$NODEMCU_EXTRA_FILE"
}
# Next unit id. Monotonic: remembers the highest id ever handed out so deleting
# the newest unit and adding another can no longer recycle its id (which let a
# leftover lock/queue/pending row of the dead unit attach to the new one).
# Call inside _lock.
_nodemcu_next_id() {
    local _seq _max
    _seq=$($BB cat "$NODEMCU_IDSEQ_FILE" 2>/dev/null | $BB tr -cd '0-9')
    _max=$($BB awk -F'|' '$1 ~ /^[0-9]+$/ && $1+0>m{m=$1+0} END{print m+0}' "$NODEMCU_EXTRA_FILE" 2>/dev/null)
    case "$_seq" in ''|*[!0-9]*) _seq=0 ;; esac
    case "$_max" in ''|*[!0-9]*) _max=0 ;; esac
    [ "$_max" -gt "$_seq" ] && _seq=$_max
    [ "$_seq" -lt 1 ] && _seq=1
    _seq=$(( _seq + 1 ))
    printf '%s\n' "$_seq" > "${NODEMCU_IDSEQ_FILE}.tmp" \
        && $BB mv "${NODEMCU_IDSEQ_FILE}.tmp" "$NODEMCU_IDSEQ_FILE"
    printf '%s' "$_seq"
}
# True while unit $1 still has a coin session in flight (a lock whose session
# file exists) or unreplayed coins in a flash "pending" mirror row. Deleting it
# then would orphan customer money: the boot replay resolves the PSK by node id.
_nodemcu_busy() {
    local _lf="/tmp/coin_lock_$1" _sid _f _pn
    if [ -f "$_lf" ]; then
        _sid=$($BB awk '{print $1; exit}' "$_lf")
        [ -n "$_sid" ] && [ -f "/tmp/coin_sessions/$_sid" ] && return 0
    fi
    for _f in "$COIN_PENDING_DIR"/*; do
        [ -f "$_f" ] || continue
        case "$_f" in *.tmp) continue ;; esac
        _pn=$($BB awk '{print ($5==""?1:$5); exit}' "$_f")
        [ "$_pn" = "$1" ] && return 0
    done
    return 1
}
# Remove the per-unit runtime state of a deleted unit (lock + queue); with
# force=1 also its pending mirror rows, which could never replay again.
_nodemcu_purge_state() {
    local _f _pn
    rm -f "/tmp/coin_lock_$1" "/tmp/coin_queue_$1.txt" 2>/dev/null
    [ "$2" = "1" ] || return 0
    for _f in "$COIN_PENDING_DIR"/*; do
        [ -f "$_f" ] || continue
        _pn=$($BB awk '{print ($5==""?1:$5); exit}' "$_f")
        [ "$_pn" = "$1" ] && rm -f "$_f"
    done
}
# _nodemcu_conn ID  → sets NIP/NPT/CPSK for the given unit id (primary via
# coin_config.env for #1, NODEMCU_EXTRA_FILE's id|title|ip|mac|port|psk|enabled
# rows for #2+). Same resolution nodemcus_get/coin_reset already do inline for
# the primary, just parameterized by id so a signed admin action (nodemcu_setfreq
# below) can target ANY configured unit, not only the primary.
_nodemcu_conn() {
    if [ "$1" = "1" ]; then
        load_coin_env
        NIP="${NODEMCU_IP:-$(read_lmehspt_var NODEMCU_IP)}"
        NPT="${NODEMCU_PORT:-$(read_lmehspt_var NODEMCU_PORT)}"
        CPSK="${COIN_PSK:-$(read_lmehspt_var COIN_PSK)}"
        [ -z "$NPT" ] && NPT=8080
        return
    fi
    NIP=""; NPT="8080"; CPSK=""
    [ -f "$NODEMCU_EXTRA_FILE" ] || return
    _row=$($BB awk -F'|' -v id="$1" '$1==id{print;exit}' "$NODEMCU_EXTRA_FILE" 2>/dev/null)
    [ -z "$_row" ] && return
    NIP=$(printf '%s' "$_row" | $BB awk -F'|' '{print $3}')
    NPT=$(printf '%s' "$_row" | $BB awk -F'|' '{print $5}')
    CPSK=$(printf '%s' "$_row" | $BB awk -F'|' '{print $6}')
    [ -z "$NPT" ] && NPT=8080
}
# Same idea, but for the paused-session update sites which filter with awk
# instead of grep (need to drop only the "$mac paused ..." line, keeping
# any active line for the same mac untouched - grep -v "^$mac " would wrongly
# drop both). Plain awk exits 0 whether or not any line matched, so unlike
# grep there's no "1 = legitimately nothing matched" case to allow through -
# any nonzero exit here reliably means awk couldn't process the file.
_users_file_stage_excl_paused() {
    local mac="$1" existed=0 rc=0
    ! type _flash_room >/dev/null 2>&1 || _flash_room || return 1
    [ -e "$USERS_FILE" ] && existed=1
    $BB awk -v m="$mac" '$1==m && $2=="paused"{next}{print}' "$USERS_FILE" > "${USERS_FILE}.tmp" 2>/dev/null || rc=$?
    if [ "$existed" -eq 1 ] && [ "$rc" -ne 0 ]; then
        rm -f "${USERS_FILE}.tmp" 2>/dev/null
        logger -t lmehspt "users.txt: refused overwrite after awk read error (rc=$rc) - kept existing file" 2>/dev/null
        return 1
    fi
    return 0
}
_users_file_commit() {
    $BB mv "${USERS_FILE}.tmp" "$USERS_FILE"
    # Rename is atomic/crash-consistent on ubifs, but that only guarantees
    # you never see a half-written file - it says nothing about whether
    # this specific write has actually reached the NAND yet vs. still
    # sitting dirty in the page cache. Force it out now so a power-cut
    # moments after an admin kick/add_time/remove_time/remove_user can't
    # silently roll this request back.
    busybox sync 2>/dev/null
    # See the matching comment on _users_file_replace_excl in lmehspt.sh:
    # this tells the runtime self-heal that an empty USERS_FILE right now
    # is expected (e.g. an admin just removed the last/only user), not a
    # sign of corruption to restore from backup.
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
VOUCHER_FILE="$HDATA/vouchers.txt"
NODEMCU_EXTRA_FILE="$HDATA/nodemcus_extra.txt"
NODEMCU_ORDER_FILE="$HDATA/nodemcus_order.txt"
NODEMCU_IDSEQ_FILE="$HDATA/nodemcus_idseq.txt"
COIN_PENDING_DIR="$HDATA/coin_pending"
# Drop a node id from the saved display-order file (best effort - the order
# file is advisory; nodemcus_get and coin.sh both re-filter it against the
# live set of ids, so a stale entry can never hide or duplicate a unit).
_order_remove_id() {
    [ -f "$NODEMCU_ORDER_FILE" ] || return 0
    $BB grep -vx "$1" "$NODEMCU_ORDER_FILE" > "${NODEMCU_ORDER_FILE}.tmp" 2>/dev/null \
        && $BB mv "${NODEMCU_ORDER_FILE}.tmp" "$NODEMCU_ORDER_FILE"
    rm -f "${NODEMCU_ORDER_FILE}.tmp" 2>/dev/null
}
# The extra unit (#2+) that takes over the primary (#1) slot when the primary is
# deleted: the first one in DISPLAY order (nodemcus_order.txt, then the extras
# file's own order) - i.e. the first non-primary row the admin sees in the list.
# Prints its id, or nothing when there is no extra unit.
_nodemcu_promote_candidate() {
    [ -f "$NODEMCU_EXTRA_FILE" ] || return 0
    $BB awk -F'|' -v orderfile="$NODEMCU_ORDER_FILE" '
        $1 ~ /^[0-9]+$/ && $1 + 0 != 1 { have[$1 + 0] = 1; if (first == "") first = $1 + 0 }
        END {
            found = 0
            while ((getline l < orderfile) > 0) {
                gsub(/[^0-9]/, "", l)
                if (l != "" && ((l + 0) in have)) { print l + 0; found = 1; break }
            }
            close(orderfile)
            if (!found && first != "") print first
        }' "$NODEMCU_EXTRA_FILE"
}
# Display-order bookkeeping for a promotion: the old primary's "1" line goes and
# the promoted unit's old id takes its place as "1", keeping its position in
# the list. Best effort, like _order_remove_id.
_order_promote_id() {
    [ -f "$NODEMCU_ORDER_FILE" ] || return 0
    $BB awk -v from="$1" '
        { gsub(/[^0-9]/, "") }
        $0 == "" { next }
        $0 == "1" { next }
        $0 == from { print "1"; next }
        { print }' "$NODEMCU_ORDER_FILE" > "${NODEMCU_ORDER_FILE}.tmp" 2>/dev/null \
        && $BB mv "${NODEMCU_ORDER_FILE}.tmp" "$NODEMCU_ORDER_FILE"
    rm -f "${NODEMCU_ORDER_FILE}.tmp" 2>/dev/null
}

# ── DHCP pool / NodeMCU IP helpers ──────────────────────────────────────────
# NodeMCU static IPs occupy the addresses BELOW the DHCP dynamic pool: from one
# past the gateway up to one before the pool start. e.g. gateway .1 + DHCP
# start .5  =>  usable NodeMCU IPs .2 .3 .4  (so at most 3 units).
_valid_ipv4() {
    printf '%s' "$1" | $BB awk -F. '
        NF!=4 { exit 1 }
        { for(i=1;i<=4;i++){ if($i!~/^[0-9]+$/ || $i+0>255) exit 1 } exit 0 }'
}
# The hotspot's network: PORTAL_IP plus PORTAL_BITS (24 = 254 addresses, 23 = 510, 22 = 1022). DHCP_START and DHCP_END are positions in
# it; in a /24 that is the last octet. Everything happens in the last two octets. See portal_geom in lmehspt.sh.
_dhcp_bits() {
    _v="${PORTAL_BITS:-$(read_lmehspt_var PORTAL_BITS)}"
    case "$_v" in 22|23) printf '%s' "$_v" ;; *) printf 24 ;; esac
}
_net_size() { case "$1" in 22) printf 1024 ;; 23) printf 512 ;; *) printf 256 ;; esac; }
# Position of an address in the network of GATEWAY/BITS; empty when it is not in there
_ip_pos() {   # IP GATEWAY BITS
    printf '%s' "$1" | $BB awk -F. -v g="$2" -v s="$(_net_size "$3")" '
        { split(g, a, "."); if ($1 == a[1] && $2 == a[2] && int(($3 * 256 + $4) / s) == int((a[3] * 256 + a[4]) / s)) print ($3 * 256 + $4) % s }'
}
# Addresses at the positions FROM..TO of that network, one per line
_pos_ips() {   # GATEWAY BITS FROM TO
    $BB awk -v g="$1" -v s="$(_net_size "$2")" -v f="$3" -v t="$4" 'BEGIN { split(g, a, "."); n = int((a[3] * 256 + a[4]) / s) * s
        for (i = f + 0; i <= t + 0; i++) print a[1] "." a[2] "." int((n + i) / 256) "." (n + i) % 256 }'
}
_dhcp_gw()       { printf '%s' "${PORTAL_IP:-$(read_lmehspt_var PORTAL_IP)}"; }
_dhcp_gw_pos()   { _g=$(_dhcp_gw); _p=$(_ip_pos "$_g" "$_g" "$(_dhcp_bits)"); printf '%s' "${_p:-1}"; }
_dhcp_start_pos() {
    _v="${DHCP_START:-$(read_lmehspt_var DHCP_START)}"
    case "$_v" in ''|*[!0-9]*) _v=5 ;; esac
    printf '%s' "$_v"
}
# Usable NodeMCU slot count = start - gateway - 1  (clamped at 0).
_nodemcu_pool_size() {
    _n=$(( $(_dhcp_start_pos) - $(_dhcp_gw_pos) - 1 )); [ "$_n" -lt 0 ] && _n=0
    printf '%s' "$_n"
}
# Usable NodeMCU IPs, ascending, one per line.
_nodemcu_pool_ips() { _pos_ips "$(_dhcp_gw)" "$(_dhcp_bits)" "$(( $(_dhcp_gw_pos) + 1 ))" "$(( $(_dhcp_start_pos) - 1 ))"; }
# IPs already taken by configured NodeMCUs (primary + extras), one per line.
_nodemcu_used_ips() {
    _pip="${NODEMCU_IP:-$(read_lmehspt_var NODEMCU_IP)}"
    [ -n "$_pip" ] && printf '%s\n' "$_pip"
    [ -f "$NODEMCU_EXTRA_FILE" ] && $BB awk -F'|' '$1 ~ /^[0-9]+$/ && $3!="" {print $3}' "$NODEMCU_EXTRA_FILE"
}
# Lowest usable pool IP not in use; empty when the pool is full.
_next_free_nodemcu_ip() {
    _used=$(_nodemcu_used_ips)
    for _ip in $(_nodemcu_pool_ips); do
        printf '%s\n' "$_used" | $BB grep -qx "$_ip" || { printf '%s' "$_ip"; return 0; }
    done
}
# Count of configured NodeMCUs (primary counts only when it has an IP).
_nodemcu_count() {
    _c=0
    _pip="${NODEMCU_IP:-$(read_lmehspt_var NODEMCU_IP)}"
    [ -n "$_pip" ] && _c=1
    [ -f "$NODEMCU_EXTRA_FILE" ] && _c=$(( _c + $($BB awk -F'|' '$1 ~ /^[0-9]+$/ {n++} END{print n+0}' "$NODEMCU_EXTRA_FILE") ))
    printf '%s' "$_c"
}
# Keep every NodeMCU inside the (possibly moved/shrunk) pool. A unit whose IP is
# still a valid, unclaimed pool address KEEPS it (stable IPs, as the changelog
# promises); only units that fell outside the pool - or collide - are given the
# lowest free pool address (primary first, then file order). The old version
# re-packed everyone on every DHCP save, so deleting a middle unit made the next
# DNS-only save silently re-IP the units after it. MACs of units that actually
# moved go to /tmp/hotspot_nodemcu_moved for lmehspt.sh's nodemcu_apply_moves
# (targeted kick). Caller must have confirmed count <= pool size and set the
# in-memory PORTAL_IP / PORTAL_BITS / DHCP_START to the NEW values.
_dhcp_renormalize_ips() {
    local _pool _pip _pmac _src _out="/tmp/nm_renorm.out" _npip
    _pool=$(_nodemcu_pool_ips | $BB tr '\n' ' ')
    _pip="${NODEMCU_IP:-$(read_lmehspt_var NODEMCU_IP)}"
    _pmac="${NODEMCU_MAC:-$(read_lmehspt_var NODEMCU_MAC)}"
    _src="$NODEMCU_EXTRA_FILE"; [ -f "$_src" ] || _src=/dev/null
    rm -f /tmp/hotspot_nodemcu_moved

    _lock
    $BB awk -F'|' -v OFS='|' -v pool="$_pool" -v pip="$_pip" -v pmac="$_pmac" '
        function nextfree() {
            while (c <= np && (P[c] in used)) c++
            if (c > np) return ""
            used[P[c]] = 1
            return P[c]
        }
        BEGIN { np = split(pool, P, " "); for (i = 1; i <= np; i++) inpool[P[i]] = 1; c = 1 }
        $1 ~ /^[0-9]+$/ { n++; id[n]=$1; ti[n]=$2; ip[n]=$3; mac[n]=$4; pt[n]=$5; ps[n]=$6; en[n]=$7 }
        END {
            # pass 1: keep any valid, unclaimed pool IP (primary first)
            if (pip != "" && (pip in inpool) && !(pip in used)) { used[pip] = 1; npip = pip }
            for (i = 1; i <= n; i++)
                if (ip[i] != "" && (ip[i] in inpool) && !(ip[i] in used)) { used[ip[i]] = 1; nip[i] = ip[i] }
            # pass 2: re-home the rest onto the lowest free pool addresses
            if (pip != "" && npip == "") { npip = nextfree(); if (npip == "") npip = pip }
            for (i = 1; i <= n; i++)
                if (nip[i] == "") { nip[i] = nextfree(); if (nip[i] == "") nip[i] = ip[i] }
            print "P", npip
            if (pip != "" && npip != pip && pmac != "") print "M", pmac
            for (i = 1; i <= n; i++) {
                if (nip[i] != ip[i]) { chg = 1; if (mac[i] != "") print "M", mac[i] }
                print "R", id[i], ti[i], nip[i], mac[i], pt[i], ps[i], en[i]
            }
            if (chg) print "X", 1
        }' "$_src" > "$_out" 2>/dev/null || { rm -f "$_out"; _unlock; return 1; }

    _npip=$($BB sed -n 's/^P|//p' "$_out")
    $BB sed -n 's/^M|//p' "$_out" > /tmp/hotspot_nodemcu_moved
    [ -s /tmp/hotspot_nodemcu_moved ] || rm -f /tmp/hotspot_nodemcu_moved
    # Only touch flash when something actually changed.
    if $BB grep -q '^X|1$' "$_out" && [ -f "$NODEMCU_EXTRA_FILE" ]; then
        $BB sed -n 's/^R|//p' "$_out" > "${NODEMCU_EXTRA_FILE}.tmp" \
            && $BB mv "${NODEMCU_EXTRA_FILE}.tmp" "$NODEMCU_EXTRA_FILE"
        busybox sync 2>/dev/null
    fi
    rm -f "$_out"
    _unlock

    if [ -n "$_npip" ] && [ "$_npip" != "$_pip" ]; then
        save_coin_env_var NODEMCU_IP "$_npip"; set_lmehspt_var NODEMCU_IP "$_npip"; set_globals_var NODEMCU_IP "$_npip"
    fi
}
# ── DHCP dynamic lease helpers (leases page: list/renew/delete) ────────────
# busybox udhcpd's lease file is a binary struct dump (see upstream
# networking/udhcp/dhcpd.h):
#   [8-byte big-endian "written_at" unix time]
#   then repeating 36-byte records: expires(4,BE) + lease_nip(4,BE) +
#   mac(6) + hostname(20) + pad(2)
# "expires" on disk is REMAINING seconds as of written_at, not absolute
# time (busybox rewrites it that way on every flush so a device with no
# RTC across reboots doesn't lose leases). We never trust this layout
# blind: every write below is cross-checked against `busybox dumpleases`
# (the same binary's own parser) before a byte is touched, and falls back
# to "unsupported"/"not_found" rather than risk corrupting the file.
LEASES_FILE="/tmp/udhcpd.leases"
LEASE_REC_SIZE=36

# Is $1 a compiled-in busybox applet? (bare `busybox` lists its applets.)
_BB_LIST=""
_bb_has() {
    [ -n "$_BB_LIST" ] || _BB_LIST=$($BB 2>&1)
    case " $_BB_LIST " in *[!A-Za-z0-9_]"$1"[!A-Za-z0-9_]*) return 0 ;; esac
    return 1
}

# Decimal value of the big-endian uint32 at byte offset $2 in file $1.
_read_be32() {
    $BB dd if="$1" bs=1 skip="$2" count=4 2>/dev/null \
        | $BB od -An -tu1 -v \
        | $BB awk '{print ($1*16777216)+($2*65536)+($3*256)+$4}'
}

# Overwrite the 4 bytes at byte offset $2 in file $1 with decimal value
# $3, big-endian, in place — every other byte in the file is untouched.
_write_be32() {
    _wf="$1"; _woff="$2"; _wval="$3"
    _wb0=$(( (_wval / 16777216) % 256 )); _wb1=$(( (_wval / 65536) % 256 ))
    _wb2=$(( (_wval / 256)      % 256 )); _wb3=$(( _wval           % 256 ))
    $BB printf "\\$(printf '%03o' "$_wb0")\\$(printf '%03o' "$_wb1")\\$(printf '%03o' "$_wb2")\\$(printf '%03o' "$_wb3")" \
        | $BB dd of="$_wf" bs=1 seek="$_woff" count=4 conv=notrunc 2>/dev/null
}

# Lowercase hex (no separators) of the 6 MAC bytes at byte offset $2 in
# file $1.
_read_mac_hex() {
    $BB dd if="$1" bs=1 skip="$2" count=6 2>/dev/null | $BB od -An -tx1 -v | $BB tr -d ' \n'
}

# Header size in bytes: 8 for every busybox in real-world use (the
# "written_at" format), 0 for the pre-written_at format some very old
# builds used. Empty = file size doesn't cleanly divide either way —
# treat as unreadable rather than guess.
_lease_header_size() {
    _lfsz=$($BB wc -c < "$LEASES_FILE" 2>/dev/null); _lfsz=${_lfsz:-0}
    [ "$_lfsz" -eq 0 ] && { printf ''; return; }
    if [ "$_lfsz" -ge 8 ] && [ $(( (_lfsz - 8) % LEASE_REC_SIZE )) -eq 0 ]; then
        printf '8'
    elif [ $(( _lfsz % LEASE_REC_SIZE )) -eq 0 ]; then
        printf '0'
    else
        printf ''
    fi
}

# Dedicated lock for lease-file edits — separate from the session _lock
# above (a different resource; sharing that one would serialize unrelated
# kicks/add_time calls behind a udhcpd restart for no reason).
_dhcp_lease_unlock() { rm -f /tmp/hotspot_dhcp_lease.lock/pid 2>/dev/null; rmdir /tmp/hotspot_dhcp_lease.lock 2>/dev/null; }
_dhcp_lease_lock() {
    _dli=0
    while ! mkdir /tmp/hotspot_dhcp_lease.lock 2>/dev/null; do
        if [ "$((_dli % 10))" -eq 0 ] && [ "$_dli" -gt 0 ]; then
            _DLPID=$($BB cat /tmp/hotspot_dhcp_lease.lock/pid 2>/dev/null)
            if [ -z "$_DLPID" ] || ! kill -0 "$_DLPID" 2>/dev/null || [ "$_dli" -ge 100 ]; then
                rm -f /tmp/hotspot_dhcp_lease.lock/pid 2>/dev/null
                rmdir /tmp/hotspot_dhcp_lease.lock 2>/dev/null
            fi
        fi
        $BB sleep 0.1 2>/dev/null || sleep 0.1
        _dli=$(( _dli + 1 ))
    done
    $BB echo $$ > /tmp/hotspot_dhcp_lease.lock/pid 2>/dev/null
}

# Kill + relaunch udhcpd WITHOUT wiping the lease file (unlike the
# hotspot_dhcp_reload path elsewhere, which intentionally wipes every
# lease because the pool itself moved). Caller must already have
# `load_coin_env`'d and sourced lmehspt.sh --lib so start_dhcp() is in
# scope.
_dhcp_restart_preserving_leases() {
    [ -f /tmp/hotspot_dhcp.pid ] && kill -9 "$(cat /tmp/hotspot_dhcp.pid)" 2>/dev/null
    for _rpid in $($BB ps ww | $BB grep "hotspot_dhcp.conf" | $BB grep -v grep | $BB awk '{print $1}'); do
        kill -9 "$_rpid" 2>/dev/null
    done
    start_dhcp
}

LMEHSPT="/lmepisowifi/lmehspt.sh"
COIN_CONFIG="/tmp/coin_config.env"
GLOBALS_ENV="/lmepisowifi/globals.env"

ok_json()  { printf "Status: 200 OK\r\nContent-Type: application/json\r\n\r\n%s" "$1"; exit 0; }
err_json() { printf "Status: 200 OK\r\nContent-Type: application/json\r\n\r\n{\"ok\":false,\"error\":\"%s\"}" "$1"; exit 0; }

# Read a var, preferring globals.env (persistent, PRESERVED across OTA) over
# lmehspt.sh's top-of-file hardcoded default (a COMPONENT wholesale-replaced
# by every OTA — see ota.sh's COMPONENTS list). globals.env is checked first
# and used whenever the key exists there at all, even set to "" — an empty
# value there means the admin deliberately cleared it (e.g. nodemcu_del
# blanking NODEMCU_IP/NODEMCU_MAC/COIN_PSK) and must NOT be second-guessed by
# falling back to lmehspt.sh's shipped default, or an OTA that refreshes
# lmehspt.sh would silently resurrect the deleted primary NodeMCU with
# GitHub's default IP/MAC/PSK. lmehspt.sh is only consulted when the key has
# never been written to globals.env at all (pre-first-seed, or a key with no
# default.env entry).
read_lmehspt_var() {
    # The "x" in front tells a key that is there but empty from a key that is not there
    local _lv _lf
    for _lf in "$GLOBALS_ENV" "$LMEHSPT"; do
        _lv=$($BB sed -n -e "/^$1=/!d" -e "s/^[^=]*=\"\(.*\)\"/x\1/p;t" -e "s/^[^=]*='\(.*\)'/x\1/p;t" -e "s/^[^=]*=/x/p" "$_lf" 2>/dev/null)
        _lv=${_lv%%"
"*}
        [ -n "$_lv" ] && { printf '%s' "${_lv#x}"; return; }
    done
}

# ---------------------------------------------------------------------------
# Value safety for the env files below.
#
# set_lmehspt_var / save_coin_env_var / set_globals_var / set_tgbot_var write
#     KEY="value"
# into files a root shell later SOURCES or EXECUTES (lmehspt.sh,
# coin_config.env, globals.env, telegram_bot.env) -- coin_config.env is even
# sourced again inside the same request (load_coin_env). A value holding " $ `
# or \ therefore either corrupts the file (hotspot fails to start at the next
# boot: "Unterminated quoted string") or runs as root (value $(cmd)); "|" is
# the sed delimiter two of the writers use, and control characters (CR/LF)
# split the line. env_val_safe() refuses all of those. UTF-8 bytes are fine.
# ---------------------------------------------------------------------------
env_val_safe() {
    case "$1" in *'"'*|*'$'*|*'`'*|*'\'*|*'|'*) return 1 ;; esac
    # Map control chars to '#' and compare: any difference = a control char was
    # present. (Deleting them and testing for empty would be defeated by
    # $(...) stripping a trailing newline.)
    [ "$(printf '%s' "$1" | $BB tr '\000-\037\177' '#')" = "$1" ]
}

# Cosmetic free text (device title): drop the unsafe characters instead of
# rejecting, the same convention notify_set's san() already uses.
# aud_mark SLOT 1|0 - 1: the admin emptied this sound slot, an update must not bring the shipped sound back (ota.sh, module_ctl.sh)
aud_mark() {
    local _am=/lmepisowifi/hotspot_data/.audio_cleared
    { $BB grep -vx "$1" "$_am" 2>/dev/null; [ "$2" = 1 ] && echo "$1"; } > "$_am.tmp" 2>/dev/null
    $BB mv "$_am.tmp" "$_am" 2>/dev/null
}
# utf8_cut N TEXT - the first N bytes at most, never a part of a character (a cut one shows as a square)
utf8_cut() {
    local _uc=$1 _ub
    while [ "$_uc" -gt 0 ]; do
        _ub=$(printf '%s' "$2" | $BB tail -c +$((_uc + 1)) | $BB head -c 1 | $BB od -An -v -tu1 | $BB tr -cd '0-9')
        { [ "${_ub:-0}" -ge 128 ] && [ "${_ub:-0}" -le 191 ]; } || break
        _uc=$((_uc - 1))
    done
    printf '%s' "$2" | $BB head -c "$_uc"
}
# rule_off MAC - takes away the firewall rules of a session that has ended. The whitelist's rules are others (wl_rules) and stay.
rule_off() {
    iptables -t nat    -D HOTSPOT     -m mac --mac-source "$1" -j RETURN 2>/dev/null
    iptables -t filter -D HOTSPOT_FWD -m mac --mac-source "$1" -j ACCEPT 2>/dev/null
}
env_text_san() { printf '%s' "$1" | $BB tr -d '|"\\$\140\000-\037\177'"${LME_ROLE:+<>&}"; }      # from a regular user also no HTML: messages show it to the admin

# Per-key format check for config_set. $1 = KEY, $2 = non-empty value.
cfg_val_ok() {
    env_val_safe "$2" || return 1      # first, so a multi-line value can't slip
                                       # past the single-line greps below
    case "$1" in
        GLOBAL_RATE|PER_USER_RATE|PER_USER_BURST|UNAUTH_RATE|AUTORATE_DL_MIN|AUTORATE_DL_RATE|AUTORATE_DL_MAX|AUTORATE_UL_MIN|AUTORATE_UL_RATE|AUTORATE_UL_MAX)
            # tc rate / size, interpolated unquoted into tc commands: 50mbit, 10k, 1.5mbit
            printf '%s' "$2" | $BB grep -qE '^[0-9]+(\.[0-9]+)?[A-Za-z]{0,8}$' ;;
        INACTIVITY_TIMEOUT|COIN_TIMEOUT|COIN_STRIKE_THRESHOLD|COIN_COOLDOWN|VOUCHER_STRIKE_THRESHOLD|VOUCHER_COOLDOWN)
            printf '%s' "$2" | $BB grep -qE '^(0|[1-9][0-9]{0,6})$' ;;      # no "010": the shell reads it as 8
        NODEMCU_PORT|PORTAL_PORT)
            printf '%s' "$2" | $BB grep -qE '^[1-9][0-9]{0,4}$' && [ "$2" -le 65535 ] || return 1
            # 8080 is this page's own port
            [ "$1" != PORTAL_PORT ] || [ "$2" != 8080 ] ;;
        AUTO_PAUSE_ENABLED|AUTO_RESUME_ENABLED|RELOAD_AFTER_TIME_ADDED_ENABLED|EQUAL_SHARING_ENABLED|NODEMCU_1_ENABLED|AUTO_SWITCH|AUTORATE_ENABLED|ASK_CONVERT)
            [ "$2" = "0" ] || [ "$2" = "1" ] ;;
        QOS_QDISC)
            # Strict enum: this lands in lmehspt.sh / globals.env / coin_config.env.
            [ "$2" = "auto" ] || [ "$2" = "cake" ] || [ "$2" = "fq_codel" ] || [ "$2" = "sfq" ] ;;
        NODEMCU_IP|PORTAL_IP)
            _valid_ipv4 "$2" ;;
        NODEMCU_MAC)
            printf '%s' "$2" | $BB grep -qE '^[0-9A-Fa-f]{12}$' ;;
        COIN_RATES)
            # "PESO:MINUTES" or "PESO:MINUTES:VALIDITY", whole numbers (1:7.5 took the coin and gave no time), space separated. Also
            # echoed raw into JSON that the unauthenticated portal reads.
            printf '%s' "$2" | $BB grep -qE '^[0-9]{1,6}(:[0-9]{1,8}){1,2}( [0-9]{1,6}(:[0-9]{1,8}){1,2})*$' ;;
        DATA_RATES)
            # "PESO:MB" or "PESO:MB:VALIDITY_MIN", space separated (spec 5.1.1). Same shape as
            # COIN_RATES but integer pesos, MB may carry up to 6 decimals, validity is integer
            # minutes. The caps (6 digits each) are the ones of an amount_mb / validity_min voucher
            # token (spec 6.1.1), so every byte count stays exact in awk. Also echoed raw into
            # JSON that the unauthenticated portal reads, so nothing outside this alphabet.
            printf '%s' "$2" | $BB grep -qE '^[0-9]{1,6}:[0-9]{1,6}(\.[0-9]{1,6})?(:[0-9]{1,6})?( [0-9]{1,6}:[0-9]{1,6}(\.[0-9]{1,6})?(:[0-9]{1,6})?)*$' || return 1
            # A tier that would sell nothing is rejected, not skipped (a regex cannot test a number).
            printf '%s\n' "$2" | $BB tr ' ' '\n' | $BB awk -F: '{ if ($1 + 0 <= 0 || $2 + 0 <= 0) bad = 1 } END { exit bad }' ;;
        NODEMCU_1_TITLE)
            [ "${#2}" -le 64 ] ;;
        COIN_PSK)
            [ "${#2}" -le 127 ] ;;       # NodeMCU firmware's psk[128] buffer
        *)  return 1 ;;                  # unknown key: refuse
    esac
}

# One writer at a time for the settings files. Two saves at once (a double tap, two admin pages) shared one temp file: the live
# settings could end up with a single line, or one of the two saves was lost. Same rule for a dead holder as _lock.
_cfg_lock() {
    local i=0 p
    while ! mkdir /tmp/hotspot_cfg.lock 2>/dev/null; do
        if [ $((i % 10)) -eq 9 ]; then
            p=""; read -r p 2>/dev/null < /tmp/hotspot_cfg.lock/pid
            if [ "$i" -ge 100 ] || [ -z "$p" ] || ! kill -0 "$p" 2>/dev/null; then rm -f /tmp/hotspot_cfg.lock/pid; rmdir /tmp/hotspot_cfg.lock 2>/dev/null; fi
        fi
        $BB sleep 0.1 2>/dev/null || sleep 1
        i=$((i + 1))
    done
    read -r p i < /proc/self/stat
    { echo "$p" > /tmp/hotspot_cfg.lock/pid; } 2>/dev/null
}
_cfg_unlock() { rm -f /tmp/hotspot_cfg.lock/pid 2>/dev/null; rmdir /tmp/hotspot_cfg.lock 2>/dev/null; }

# Safely rewrite a var in lmehspt.sh
set_lmehspt_var() {
    local var="$1" val="$2"
    local esc
    env_val_safe "$val" || return 1
    esc=$(printf '%s' "$val" | $BB sed 's/[\/&]/\\&/g')
    _cfg_lock
    $BB sed -i "s|^${var}=.*|${var}=\"${esc}\"|" "$LMEHSPT"
    _cfg_unlock
}

# Write / update a key in coin_config.env (runtime hot-reload)
save_coin_env_var() {
    local var="$1" val="$2"
    env_val_safe "$val" || return 1
    _cfg_lock
    touch "$COIN_CONFIG"
    $BB grep -v "^${var}=" "$COIN_CONFIG" > /tmp/coin_cfg_upd.tmp 2>/dev/null
    echo "${var}=\"${val}\"" >> /tmp/coin_cfg_upd.tmp
    $BB mv /tmp/coin_cfg_upd.tmp "$COIN_CONFIG"
    _cfg_unlock
}

load_coin_env() { [ -f "$COIN_CONFIG" ] && . "$COIN_CONFIG"; }

# Write / update a key in /lmepisowifi/globals.env (persistent flash store).
# Adds the key if absent; replaces it if present.  Same sed pattern as
# set_lmehspt_var so the two files stay in sync after every UI save.
set_globals_var() {
    local var="$1" val="$2"
    local esc
    env_val_safe "$val" || return 1
    esc=$(printf '%s' "$val" | $BB sed 's/[\\/&]/\\&/g')
    _cfg_lock
    if $BB grep -q "^${var}=" "$GLOBALS_ENV" 2>/dev/null; then
        $BB sed -i "s|^${var}=.*|${var}=\"${esc}\"|" "$GLOBALS_ENV"
    else
        printf '%s="%s"\n' "$var" "$val" >> "$GLOBALS_ENV"
    fi
    _cfg_unlock
}

# lmehspt.sh is on its way (it waits for the vendor's start-up after a boot)
hotspot_starting() {
    local pid=""; { read -r pid < /tmp/lmehspt.starting/pid; } 2>/dev/null
    [ -n "$pid" ] && [ -d "/proc/$pid" ] && ! hotspot_running
}
# Is the hotspot watchdog currently alive?
hotspot_running() {
    [ -f /tmp/hotspot_watchdog.pid ] || return 1
    local pid=""; { read -r pid < /tmp/hotspot_watchdog.pid; } 2>/dev/null
    [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null
}

esc_json() {
    case "$1" in *[[:cntrl:]]*) set -- "$(printf '%s' "$1" | $BB tr -d '\001-\037\177')" ;; esac      # JSON.parse stops at them
    case "$1" in *\\*|*\"*) printf '%s' "$1" | $BB sed 's/\\/\\\\/g; s/"/\\"/g' ;; *) printf '%s' "$1" ;; esac
}
# How many lines of file $1 are not empty: sets _LINES
count_lines() {
    local _cl=""; _LINES=0
    [ -f "$1" ] || return 0
    while IFS= read -r _cl || [ -n "$_cl" ]; do [ -n "$_cl" ] && _LINES=$((_LINES + 1)); done < "$1"
    return 0
}

# True when a rate list has at least one token that sells something: PESO > 0 and
# the amount (minutes or MB) > 0. This is what "enabled" means (GOAL.md 2, spec 5.1.2).
rates_on() {
    local _rt _ra
    # Plain numbers: more than 0 = there is a digit from 1 to 9 in it. Anything else is left to awk.
    case "$1" in
        *[!0-9.:\ ]*|*.*.*) printf '%s\n' "$1" | $BB tr ' ' '\n' | $BB awk -F: '$1 + 0 > 0 && $2 + 0 > 0 { f = 1 } END { exit !f }'; return ;;
    esac
    for _rt in $1; do
        case "$_rt" in *:*) ;; *) continue ;; esac
        _ra=${_rt%%:*}; _rt=${_rt#*:}; _rt=${_rt%%:*}
        case "$_ra" in *[1-9]*) case "$_rt" in *[1-9]*) return 0 ;; esac ;; esac
    done
    return 1
}

# Admin gating (spec 2.0 rule 2): the data keys of a reply are present only when a data rate is
# configured or either data file exists. When this is false a reply is byte-identical to today's.
data_rel() {
    [ -f "${DATA_FILE:-$HDATA/data_balances.txt}" ] && return 0
    [ -f "${DATA_ACTIVE_FILE:-/tmp/data_active.txt}" ] && return 0
    load_coin_env
    if [ "${DATA_RATES+x}" = x ]; then _dr="$DATA_RATES"; else _dr="$(read_lmehspt_var DATA_RATES)"; fi
    rates_on "$_dr"
}

# Admin data amounts (spec 2.6 add_data / remove_data / create_session): $1 is the raw text of "mb".
# Digits only, REJECTED not reduced (1.5 is not 15), 1 to 6 digits, > 0. Sets MB_ERR ("" | missing_mb |
# bad_mb) and MB_BYTES (mb * 1,000,000, in awk: byte counts never go through shell arithmetic, D-7).
parse_mb() {
    MB_ERR=""; MB_BYTES=0
    if [ -z "$1" ]; then MB_ERR=missing_mb; return 1; fi
    case "$1" in *[!0-9]*) MB_ERR=bad_mb; return 1 ;; esac
    _pm=$(printf '%s' "$1" | $BB sed 's/^0*//')
    if [ -z "$_pm" ] || [ "${#_pm}" -gt 6 ]; then MB_ERR=bad_mb; return 1; fi
    MB_BYTES=$($BB awk -v m="$_pm" 'BEGIN { printf "%.0f", m * 1000000 }')
}

# grant_data (datalib.sh) leaves its reason in DATA_GRANT_REASON. Two families (spec 8.3 rule 4, D-36):
#   no_class | whitelisted | rules    the balance IS credited and stays PAUSED: only the start failed
#   lock | commit | args | no_rvd     NOTHING was credited
# grant_err prints the error name an admin reply uses for the second family.
grant_err() {
    case "$1" in
        lock|commit) echo try_again ;;
        no_rvd)      echo data_unavailable ;;
        '')          echo grant_failed ;;
        *)           echo "$1" ;;
    esac
}

# Resolve a wlan* netdev name to its WLAN(1)_MBSSIB_TBL row and report
# whether wlanbasic has it disabled. Naming per lmehspt.sh/wan-repurpose.cgi:
#   wlan0 / wlan1        → main AP   (idx 0)
#   wlan{0,1}-vap0..vap3 → VAPs      (idx 1-4)
#   wlan{0,1}-vxd        → repeater  (idx 5)
# Echoes "1" (disabled) or "0" (enabled); unknown/non-wlan names → "0".
wlan_iface_disabled() {
    case "$1" in
        wlan0)      WTBL="WLAN_MBSSIB_TBL";  WIDX=0 ;;
        wlan0-vap0) WTBL="WLAN_MBSSIB_TBL";  WIDX=1 ;;
        wlan0-vap1) WTBL="WLAN_MBSSIB_TBL";  WIDX=2 ;;
        wlan0-vap2) WTBL="WLAN_MBSSIB_TBL";  WIDX=3 ;;
        wlan0-vap3) WTBL="WLAN_MBSSIB_TBL";  WIDX=4 ;;
        wlan0-vxd)  WTBL="WLAN_MBSSIB_TBL";  WIDX=5 ;;
        wlan1)      WTBL="WLAN1_MBSSIB_TBL"; WIDX=0 ;;
        wlan1-vap0) WTBL="WLAN1_MBSSIB_TBL"; WIDX=1 ;;
        wlan1-vap1) WTBL="WLAN1_MBSSIB_TBL"; WIDX=2 ;;
        wlan1-vap2) WTBL="WLAN1_MBSSIB_TBL"; WIDX=3 ;;
        wlan1-vap3) WTBL="WLAN1_MBSSIB_TBL"; WIDX=4 ;;
        wlan1-vxd)  WTBL="WLAN1_MBSSIB_TBL"; WIDX=5 ;;
        *) printf '0'; return ;;
    esac
    WDIS=$(mib get "${WTBL}.${WIDX}.wlanDisabled" 2>/dev/null \
        | $BB grep "=" | $BB cut -d'=' -f2- | $BB tr -d '\r\n' | $BB sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    [ -z "$WDIS" ] && WDIS=1
    printf '%s' "$WDIS"
}

# Reports whether a wlan* netdev is currently in client/STA mode rather than
# AP mode, per the same wlanMode convention wan-repurpose.cgi reads:
#   Main AP (wlan0/wlan1, idx 0): wlanMode=1 means infrastructure client.
#   VXD (wlan{0,1}-vxd, idx 5):   inherently the client/repeater interface —
#                                 always treated as client mode.
#   VAPs (wlan{0,1}-vap0..vap3):  AP-mode only, never client mode.
# Echoes "1" (client mode) or "0" (AP mode); unknown/non-wlan names → "0".
# open_wifi_leaves LIST KEEP: does an interface of LIST that is not in KEEP carry a WiFi without a password that is on? Outside the hotspot it
# is part of the home network, so for a regular user that needs the Security page, as switching such a WiFi on does (wlanbasic.cgi)
open_wifi_leaves() {
    [ "$LME_ROLE" = user ] && ! user_changes wlansecurity || return 1
    local i t
    for i in $1; do
        case " $2 " in *" $i "*) continue ;; esac
        case "$i" in wlan0*) t=WLAN_MBSSIB_TBL ;; wlan1*) t=WLAN1_MBSSIB_TBL ;; *) continue ;; esac
        case "$i" in *-vap[0-3]) t=$t.$((${i##*-vap} + 1)) ;; *-*) continue ;; *) t=$t.0 ;; esac
        # only a clear "it is off": no answer from the mib is not one
        [ "$(mib get "$t.wlanDisabled" 2>/dev/null | $BB sed -n 's/^[^=]*=[[:space:]]*//p' | $BB tr -d '\r\n ')" = 1 ] && continue
        case "$(mib get "$t.encrypt" 2>/dev/null | $BB sed -n 's/^[^=]*=[[:space:]]*//p' | $BB tr -d '\r\n ')" in 0|'') return 0 ;; esac
    done
    return 1
}
wlan_iface_is_client() {
    case "$1" in
        wlan0)  CTBL="WLAN_MBSSIB_TBL"  ;;
        wlan1)  CTBL="WLAN1_MBSSIB_TBL" ;;
        wlan0-vxd|wlan1-vxd) printf '1'; return ;;
        *) printf '0'; return ;;
    esac
    CMODE=$(mib get "${CTBL}.0.wlanMode" 2>/dev/null \
        | $BB grep "=" | $BB cut -d'=' -f2- | $BB tr -d '\r\n' | $BB sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    [ -z "$CMODE" ] && CMODE=0
    printf '%s' "$CMODE"
}

# General-purpose application/x-www-form-urlencoded decoder.
# Decodes ANY %XX sequence (not a hardcoded subset) plus + as space.
# Verified under busybox awk: spaces encoded as %20 decode correctly;
# a bare % not followed by two hex digits passes through unchanged.
urldecode() {
    $BB awk '
    BEGIN {
        for (i = 0; i <= 255; i++) hx[sprintf("%02x", i)] = sprintf("%c", i)
        for (i = 0; i <= 255; i++) hx[sprintf("%02X", i)] = sprintf("%c", i)
    }
    {
        s = $0
        gsub(/\+/, " ", s)
        n = split(s, a, "%")
        out = a[1]
        for (i = 2; i <= n; i++) {
            h = substr(a[i], 1, 2)
            if (length(a[i]) >= 2 && (h in hx)) {
                out = out hx[h] substr(a[i], 3)
            } else {
                out = out "%" a[i]
            }
        }
        print out
    }'
}

# ---------------------------------------------------------------
# Route on QUERY_STRING action
# ---------------------------------------------------------------
QS="$QUERY_STRING"
# qs_has TEXT: is TEXT in the query string? (was echo | grep for each of the ~75 actions below: two processes per test)
qs_has() { case "$QS" in *"$1"*) return 0 ;; esac; return 1; }

# ================================================================
# Hotspot currency symbol. One UTF-8 line in hotspot_data/portal_currency, kept
# out of portal.env on purpose (portal_set and the logo upload rewrite that file
# from scratch). Missing or empty = the peso sign. portal_config.sh (the portal)
# and notify_templates.sh (the *currency* token) read the same file.
# ================================================================
cur_get() {
    _cg=""
    [ -f "$HDATA/portal_currency" ] && { IFS= read -r _cg < "$HDATA/portal_currency"; } 2>/dev/null
    case "$_cg" in *[[:cntrl:]]*) _cg=$(printf '%s' "$_cg" | $BB tr -d '\001-\037') ;; esac
    [ -n "$_cg" ] || _cg="₱"
    printf '%s' "$_cg"
}

# ================================================================
# GET ?action=currency_get  -> {ok, currency}
# Small and early in the file on purpose: the admin pages ask for it on load.
# ================================================================
if qs_has "action=currency_get"; then
    ok_json "{\"ok\":true,\"currency\":\"$(esc_json "$(cur_get)")\"}"
fi

# ================================================================
# GET ?action=config_get
# Returns all config vars (coin_config.env takes priority over lmehspt.sh)
# ================================================================
if qs_has "action=config_get"; then
    load_coin_env

    GR="${GLOBAL_RATE:-$(read_lmehspt_var GLOBAL_RATE)}"
    PUR="${PER_USER_RATE:-$(read_lmehspt_var PER_USER_RATE)}"
    PUB="${PER_USER_BURST:-$(read_lmehspt_var PER_USER_BURST)}"
    UAR="${UNAUTH_RATE:-$(read_lmehspt_var UNAUTH_RATE)}"
    IT="${INACTIVITY_TIMEOUT:-$(read_lmehspt_var INACTIVITY_TIMEOUT)}"
    AP="${AUTO_PAUSE_ENABLED:-$(read_lmehspt_var AUTO_PAUSE_ENABLED)}"
    AP_BOOL="false"; [ "${AP:-1}" = "1" ] && AP_BOOL="true"
    AR="${AUTO_RESUME_ENABLED:-$(read_lmehspt_var AUTO_RESUME_ENABLED)}"
    AR_BOOL="false"; [ "${AR:-0}" = "1" ] && AR_BOOL="true"
    RL="${RELOAD_AFTER_TIME_ADDED_ENABLED:-$(read_lmehspt_var RELOAD_AFTER_TIME_ADDED_ENABLED)}"
    RL_BOOL="false"; [ "${RL:-0}" = "1" ] && RL_BOOL="true"
    ES="${EQUAL_SHARING_ENABLED:-$(read_lmehspt_var EQUAL_SHARING_ENABLED)}"
    ES_BOOL="false"; [ "${ES:-0}" = "1" ] && ES_BOOL="true"
    AR_JSON=""
    for _k in AUTORATE_DL_MIN AUTORATE_DL_RATE AUTORATE_DL_MAX AUTORATE_UL_MIN AUTORATE_UL_RATE AUTORATE_UL_MAX; do
        eval "_v=\${$_k:-}"; [ -n "$_v" ] || _v=$(read_lmehspt_var $_k)
        AR_JSON="$AR_JSON\"$(echo $_k | $BB tr 'A-Z' 'a-z')\":\"$(esc_json "$_v")\","
    done
    _v="${AUTORATE_ENABLED:-$(read_lmehspt_var AUTORATE_ENABLED)}"
    [ "$_v" = "1" ] && _v=true || _v=false
    AR_JSON="$AR_JSON\"autorate_enabled\":$_v"
    _ard=""; _aru=""; _arp=""; { read -r _ard _aru _arp _x < /tmp/hotspot_autorate; } 2>/dev/null
    case "$_ard$_aru$_arp" in ''|*[!0-9]*) ;; *) AR_JSON="$AR_JSON,\"autorate_now\":{\"dl\":$_ard,\"ul\":$_aru,\"ping\":$_arp}" ;; esac
    ACV="${ASK_CONVERT:-$(read_lmehspt_var ASK_CONVERT)}"
    ACV_BOOL="false"; [ "$ACV" = "1" ] && ACV_BOOL="true"
    QD="${QOS_QDISC:-$(read_lmehspt_var QOS_QDISC)}"
    case "$QD" in auto|cake|fq_codel|sfq) ;; *) QD="auto" ;; esac
    # What lmehspt.sh's setup_qos() actually settled on (and why), published to
    # a tmpfs file on every QoS rebuild; empty until the first rebuild after boot.
    QDS="${QOS_QDISC_STATUS:-/tmp/hotspot_qdisc_status}"
    QDA=$($BB sed -n 's/^active=//p' "$QDS" 2>/dev/null | $BB head -n 1)
    QDN=$($BB sed -n 's/^note=//p'   "$QDS" 2>/dev/null | $BB head -n 1)
    # Hardware NAT state, one word that lmehspt.sh's hwnat_off() publishes to a
    # tmpfs file while the hotspot runs (D-17, O3-4). Read only: this CGI never
    # writes it. The whole file is read and whitelisted, so the reply stays valid
    # JSON and no file content reaches it; a missing file (hotspot stopped), a
    # file of two lines or any other word gives "".
    HWS="${HWNAT_STATE:-/tmp/hotspot_hwnat_state}"
    HWV=$($BB cat "$HWS" 2>/dev/null)
    case "$HWV" in
        off|kept-off|failed|n/a|config-off) ;;
        *) HWV="" ;;
    esac
    CE="${COIN_ENABLED:-$(read_lmehspt_var COIN_ENABLED)}"
    VE="${VOUCHER_ENABLED:-$(read_lmehspt_var VOUCHER_ENABLED)}"
    NIP="${NODEMCU_IP:-$(read_lmehspt_var NODEMCU_IP)}"
    NMC="${NODEMCU_MAC:-$(read_lmehspt_var NODEMCU_MAC)}"
    NPT="${NODEMCU_PORT:-$(read_lmehspt_var NODEMCU_PORT)}"
    NTL="${NODEMCU_1_TITLE:-$(read_lmehspt_var NODEMCU_1_TITLE)}"
    NEN="${NODEMCU_1_ENABLED:-$(read_lmehspt_var NODEMCU_1_ENABLED)}"
    NEN_BOOL="true"; [ "${NEN:-1}" = "0" ] && NEN_BOOL="false"
    CT="${COIN_TIMEOUT:-$(read_lmehspt_var COIN_TIMEOUT)}"
    # A rate list may be legitimately EMPTY (data-only or time-only operation, spec 1.7): when the
    # key is present in coin_config.env, even empty, it is the answer; only a missing key falls
    # back to the stored default (a cleared list must not resurrect the shipped time rates).
    if [ "${COIN_RATES+x}" = x ]; then CR="$COIN_RATES"; else CR="$(read_lmehspt_var COIN_RATES)"; fi
    if [ "${DATA_RATES+x}" = x ]; then DR="$DATA_RATES"; else DR="$(read_lmehspt_var DATA_RATES)"; fi
    ASW="${AUTO_SWITCH:-$(read_lmehspt_var AUTO_SWITCH)}"
    ASW_BOOL="false"; [ "${ASW:-0}" = "1" ] && ASW_BOOL="true"
    TIME_EN="false"; rates_on "$CR" && TIME_EN="true"
    DATA_EN="false"; rates_on "$DR" && DATA_EN="true"
    CPSK="${COIN_PSK:-$(read_lmehspt_var COIN_PSK)}"
    [ "$LME_ROLE" != user ] || CPSK=""      # no page of a regular user needs it here
    CST="${COIN_STRIKE_THRESHOLD:-$(read_lmehspt_var COIN_STRIKE_THRESHOLD)}"
    CCD="${COIN_COOLDOWN:-$(read_lmehspt_var COIN_COOLDOWN)}"
    CSE="${COIN_STRIKE_ENABLED:-$(read_lmehspt_var COIN_STRIKE_ENABLED)}"
    CSE_BOOL="true"; [ "${CSE:-1}" = "0" ] && CSE_BOOL="false"
    CQE="${COIN_QUEUE_ENABLED:-$(read_lmehspt_var COIN_QUEUE_ENABLED)}"
    CQE_BOOL="true"; [ "${CQE:-1}" = "0" ] && CQE_BOOL="false"
    PIP="${PORTAL_IP:-$(read_lmehspt_var PORTAL_IP)}"
    PPT="${PORTAL_PORT:-$(read_lmehspt_var PORTAL_PORT)}"
    HBR="${HOTSPOT_BR:-$(read_lmehspt_var HOTSPOT_BR)}"
    HIF="${HOTSPOT_INTERFACES:-$(read_lmehspt_var HOTSPOT_INTERFACES)}"
    AT="${ANTI_TETHER:-$(read_lmehspt_var ANTI_TETHER)}"
    AT_BOOL="false"; [ "${AT:-0}" = "1" ] && AT_BOOL="true"
    LI="${LAN_ISOLATE:-$(read_lmehspt_var LAN_ISOLATE)}"
    LI_BOOL="true"; [ "${LI:-1}" = "0" ] && LI_BOOL="false"
    MRF="${MAC_RANDOMIZATION_FIX:-$(read_lmehspt_var MAC_RANDOMIZATION_FIX)}"
    MRF_BOOL="true"; [ "${MRF:-1}" = "0" ] && MRF_BOOL="false"
    HI="${HOTSPOT_ISOLATE:-$(read_lmehspt_var HOTSPOT_ISOLATE)}"
    HI_BOOL="true"; [ "${HI:-1}" = "0" ] && HI_BOOL="false"
    # Router Access: blocked unless globals.env says "0"
    hs_acl() { if $BB grep -q "^HOTSPOT_BLOCK_$1=\"\{0,1\}0" "$GLOBALS_ENV" 2>/dev/null; then echo false; else echo true; fi; }
    POB="${PAUSE_ON_BOOT:-$(read_lmehspt_var PAUSE_ON_BOOT)}"
    POB_BOOL="true"; [ "${POB:-1}" = "0" ] && POB_BOOL="false"
    CRI="${COIN_REQUIRE_INTERNET:-$(read_lmehspt_var COIN_REQUIRE_INTERNET)}"
    CRI_BOOL="true"; [ "${CRI:-0}" = "0" ] && CRI_BOOL="false"
    VRI="${VOUCHER_REQUIRE_INTERNET:-$(read_lmehspt_var VOUCHER_REQUIRE_INTERNET)}"
    VRI_BOOL="true"; [ "${VRI:-0}" = "0" ] && VRI_BOOL="false"
    VSE="${VOUCHER_STRIKE_ENABLED:-$(read_lmehspt_var VOUCHER_STRIKE_ENABLED)}"
    VSE_BOOL="false"; [ "${VSE:-0}" = "1" ] && VSE_BOOL="true"
    VST="${VOUCHER_STRIKE_THRESHOLD:-$(read_lmehspt_var VOUCHER_STRIKE_THRESHOLD)}"
    VCD="${VOUCHER_COOLDOWN:-$(read_lmehspt_var VOUCHER_COOLDOWN)}"
    FWE="${FREE_WIFI_ENABLED:-$(read_lmehspt_var FREE_WIFI_ENABLED)}"
    FWE_BOOL="false"; [ "${FWE:-0}" = "1" ] && FWE_BOOL="true"
    FWM="${FREE_WIFI_MINUTES:-$(read_lmehspt_var FREE_WIFI_MINUTES)}"
    FWC="${FREE_WIFI_COOLDOWN:-$(read_lmehspt_var FREE_WIFI_COOLDOWN)}"
    FWR="${FREE_WIFI_REQUIRE_INTERNET:-$(read_lmehspt_var FREE_WIFI_REQUIRE_INTERNET)}"
    FWR_BOOL="true"; [ "${FWR:-1}" = "0" ] && FWR_BOOL="false"
    FWX="${FREE_WIFI_EXPIRY_MODE:-$(read_lmehspt_var FREE_WIFI_EXPIRY_MODE)}"
    case "$FWX" in none|custom|claim) ;; *) FWX="none" ;; esac
    FWXM="${FREE_WIFI_EXPIRY_MINUTES:-$(read_lmehspt_var FREE_WIFI_EXPIRY_MINUTES)}"
    case "$FWXM" in ""|*[!0-9]*) FWXM=60 ;; esac
    FW_CLAIMS=0
    # Only the devices that still wait: old rows stay in the file until the next claim. A cooldown of 0 = once per device: all of them.
    [ -f "$FREE_CLAIM_FILE" ] && FW_CLAIMS=$($BB awk -v cd="${FWC:-1440}" -v now="$(date +%s)" 'NF && (cd + 0 == 0 || now - $2 < cd * 60) { n++ } END { print n + 0 }' "$FREE_CLAIM_FILE" 2>/dev/null)
    case "$FW_CLAIMS" in ''|*[!0-9]*) FW_CLAIMS=0 ;; esac

    HSP_RUNNING="false"; hotspot_running && HSP_RUNNING="true"
    COIN_ON="false"; [ -f /tmp/coin_enabled ] && COIN_ON="true"
    VOUCHER_ON="true"; [ "${VE:-1}" = "0" ] && VOUCHER_ON="false"
    INET_UP="false"; [ -f "${INTERNET_UP_FILE:-/tmp/internet_up}" ] && INET_UP="true"

    # Portal, Internet Rates, Sessions and Vouchers ask here too. A regular user without Controls gets what these pages show, not the settings
    if [ "$LME_ROLE" = user ] && ! user_sees hotspot; then
        _cg_x=""
        user_sees hotspot-rates && _cg_x="$_cg_x,\"coin_rates\":\"$(esc_json "$CR")\",\"data_rates\":\"$(esc_json "$DR")\",\"hwnat_state\":\"$HWV\""
        user_sees hotspot-portal && _cg_x="$_cg_x,\"portal_ip\":\"$(esc_json "$PIP")\",\"portal_port\":\"$(esc_json "$PPT")\""
        ok_json "{\"ok\":true,\"time_enabled\":$TIME_EN,\"data_enabled\":$DATA_EN,\"hotspot_running\":$HSP_RUNNING$_cg_x}"
    fi
    # Controls shows no NodeMCU
    [ "$LME_ROLE" != user ] || user_sees hotspot-nodemcus || { NIP=""; NMC=""; NPT=""; NTL=""; }

    ok_json "{\"ok\":true,
\"global_rate\":\"$(esc_json "$GR")\",
\"per_user_rate\":\"$(esc_json "$PUR")\",
\"per_user_burst\":\"$(esc_json "$PUB")\",
\"unauth_rate\":\"$(esc_json "$UAR")\",
\"inactivity_timeout\":\"$(esc_json "$IT")\",
\"auto_pause_enabled\":$AP_BOOL,
\"auto_resume_enabled\":$AR_BOOL,
\"reload_after_time_added\":$RL_BOOL,
\"equal_sharing_enabled\":$ES_BOOL,
\"ask_convert\":$ACV_BOOL,
$AR_JSON,
\"qos_qdisc\":\"$(esc_json "$QD")\",
\"qos_qdisc_active\":\"$(esc_json "$QDA")\",
\"qos_qdisc_note\":\"$(esc_json "$QDN")\",
\"coin_enabled\":\"$(esc_json "$CE")\",
\"coin_on\":$COIN_ON,
\"voucher_on\":$VOUCHER_ON,
\"nodemcu_ip\":\"$(esc_json "$NIP")\",
\"nodemcu_mac\":\"$(esc_json "$NMC")\",
\"nodemcu_port\":\"$(esc_json "$NPT")\",
\"nodemcu_1_title\":\"$(esc_json "$NTL")\",
\"nodemcu_1_enabled\":$NEN_BOOL,
\"coin_timeout\":\"$(esc_json "$CT")\",
\"coin_rates\":\"$(esc_json "$CR")\",
\"coin_psk\":\"$(esc_json "$CPSK")\",
\"coin_strike_threshold\":\"$(esc_json "$CST")\",
\"coin_cooldown\":\"$(esc_json "$CCD")\",
\"coin_strike_enabled\":$CSE_BOOL,
\"coin_queue_enabled\":$CQE_BOOL,
\"portal_ip\":\"$(esc_json "$PIP")\",
\"portal_port\":\"$(esc_json "$PPT")\",
\"hotspot_br\":\"$(esc_json "$HBR")\",
\"hotspot_interfaces\":\"$(esc_json "$HIF")\",
\"anti_tether\":$AT_BOOL,
\"lan_isolate\":$LI_BOOL,
\"mac_randomization_fix\":$MRF_BOOL,
\"hotspot_isolate\":$HI_BOOL,
\"block_telnet\":$(hs_acl TELNET),
\"block_ssh\":$(hs_acl SSH),
\"block_ftp\":$(hs_acl FTP),
\"pause_on_boot\":$POB_BOOL,
\"coin_require_internet\":$CRI_BOOL,
\"voucher_require_internet\":$VRI_BOOL,
\"voucher_strike_enabled\":$VSE_BOOL,
\"voucher_strike_threshold\":\"$(esc_json "$VST")\",
\"voucher_cooldown\":\"$(esc_json "$VCD")\",
\"free_wifi_enabled\":$FWE_BOOL,
\"free_wifi_minutes\":\"$(esc_json "${FWM:-10}")\",
\"free_wifi_cooldown\":\"$(esc_json "${FWC:-1440}")\",
\"free_wifi_require_internet\":$FWR_BOOL,
\"free_wifi_expiry_mode\":\"$FWX\",
\"free_wifi_expiry_minutes\":\"$FWXM\",
\"free_wifi_claims\":$FW_CLAIMS,
\"hwnat_state\":\"$HWV\",
\"internet_up\":$INET_UP,
\"hotspot_running\":$HSP_RUNNING,\"hotspot_starting\":$(hotspot_starting && echo true || echo false),
\"data_rates\":\"$(esc_json "$DR")\",
\"time_enabled\":$TIME_EN,
\"data_enabled\":$DATA_EN,
\"auto_switch\":$ASW_BOOL}"
fi

# ================================================================
# POST ?action=config_set  (form-encoded body, any subset of config keys)
# Writes to coin_config.env AND lmehspt.sh.
# Uses application/x-www-form-urlencoded — same convention as lme.cgi and
# wlanmac.cgi — instead of hand-rolled JSON regex that breaks on " or \ in PSK.
# ================================================================
if qs_has "action=config_set"; then
    read_body
    [ "$LME_ROLE" != user ] || user_fields "$POST_DATA"      # Controls and Internet Rates both save here: only the fields of the page that is open to the user

    # form-encoded field extractor — uses urldecode() for full %XX support
    fget() {
        printf '%s' "$POST_DATA" \
            | $BB tr '&' '\n' \
            | $BB grep "^$1=" \
            | $BB sed 's/^[^=]*=//' \
            | urldecode \
            | head -1
    }

    apply_if() {
        local key="$1" val="$2"
        [ -z "$val" ] && return
        save_coin_env_var "$key" "$val"
        set_lmehspt_var "$key" "$val"
        set_globals_var  "$key" "$val"
    }

    # Validate EVERY submitted field before writing ANY of them: a bad value
    # must not leave the three config files half-updated, and none of these
    # values may reach a root-sourced file unchecked (see env_val_safe above).
    for _m in GLOBAL_RATE:global_rate PER_USER_RATE:per_user_rate PER_USER_BURST:per_user_burst UNAUTH_RATE:unauth_rate INACTIVITY_TIMEOUT:inactivity_timeout AUTO_PAUSE_ENABLED:auto_pause_enabled AUTO_RESUME_ENABLED:auto_resume_enabled RELOAD_AFTER_TIME_ADDED_ENABLED:reload_after_time_added EQUAL_SHARING_ENABLED:equal_sharing_enabled AUTORATE_ENABLED:autorate_enabled ASK_CONVERT:ask_convert AUTORATE_DL_MIN:autorate_dl_min AUTORATE_DL_RATE:autorate_dl_rate AUTORATE_DL_MAX:autorate_dl_max AUTORATE_UL_MIN:autorate_ul_min AUTORATE_UL_RATE:autorate_ul_rate AUTORATE_UL_MAX:autorate_ul_max QOS_QDISC:qos_qdisc NODEMCU_IP:nodemcu_ip NODEMCU_MAC:nodemcu_mac NODEMCU_PORT:nodemcu_port NODEMCU_1_TITLE:nodemcu_1_title NODEMCU_1_ENABLED:nodemcu_1_enabled COIN_TIMEOUT:coin_timeout COIN_RATES:coin_rates COIN_PSK:coin_psk COIN_STRIKE_THRESHOLD:coin_strike_threshold COIN_COOLDOWN:coin_cooldown VOUCHER_STRIKE_THRESHOLD:voucher_strike_threshold VOUCHER_COOLDOWN:voucher_cooldown PORTAL_IP:portal_ip PORTAL_PORT:portal_port DATA_RATES:data_rates; do
        _k=${_m%%:*}; _f=${_m#*:}
        _v=$(fget "$_f")
        [ -z "$_v" ] && continue
        cfg_val_ok "$_k" "$_v" || err_json "invalid_$_f"
    done

    # Clearing a rate list (spec 2.6, S2-6): X_clear=1 writes an EMPTY list to all three stores
    # (apply_if skips empty values, so an empty field alone can never clear anything). The matching
    # rate field must then be absent or empty. Checked before anything is written.
    _CLR_C=$(fget coin_rates_clear); _CLR_D=$(fget data_rates_clear)
    case "$_CLR_C" in ""|0|1) ;; *) err_json "invalid_coin_rates_clear" ;; esac
    case "$_CLR_D" in ""|0|1) ;; *) err_json "invalid_data_rates_clear" ;; esac
    if [ "$_CLR_C" = "1" ] && [ -n "$(fget coin_rates)" ]; then err_json "conflicting_rates"; fi
    if [ "$_CLR_D" = "1" ] && [ -n "$(fget data_rates)" ]; then err_json "conflicting_rates"; fi

    # Capture old NodeMCU values before overwriting so we can detect a change
    OLD_NIP=$(read_lmehspt_var NODEMCU_IP)
    OLD_NMC=$(read_lmehspt_var NODEMCU_MAC)
    OLD_NEN=$(read_lmehspt_var NODEMCU_1_ENABLED)

    apply_if "GLOBAL_RATE"         "$(fget global_rate)"
    apply_if "PER_USER_RATE"       "$(fget per_user_rate)"
    apply_if "PER_USER_BURST"      "$(fget per_user_burst)"
    apply_if "UNAUTH_RATE"         "$(fget unauth_rate)"
    apply_if "INACTIVITY_TIMEOUT"  "$(fget inactivity_timeout)"
    apply_if "AUTO_PAUSE_ENABLED"  "$(fget auto_pause_enabled)"
    apply_if "AUTO_RESUME_ENABLED" "$(fget auto_resume_enabled)"
    apply_if "RELOAD_AFTER_TIME_ADDED_ENABLED" "$(fget reload_after_time_added)"
    apply_if "EQUAL_SHARING_ENABLED" "$(fget equal_sharing_enabled)"
    apply_if "QOS_QDISC"           "$(fget qos_qdisc)"
    apply_if "ASK_CONVERT" "$(fget ask_convert)"
    apply_if "AUTORATE_ENABLED" "$(fget autorate_enabled)"
    apply_if "AUTORATE_DL_MIN" "$(fget autorate_dl_min)"
    apply_if "AUTORATE_DL_RATE" "$(fget autorate_dl_rate)"
    apply_if "AUTORATE_DL_MAX" "$(fget autorate_dl_max)"
    apply_if "AUTORATE_UL_MIN" "$(fget autorate_ul_min)"
    apply_if "AUTORATE_UL_RATE" "$(fget autorate_ul_rate)"
    apply_if "AUTORATE_UL_MAX" "$(fget autorate_ul_max)"
    apply_if "NODEMCU_IP"          "$(fget nodemcu_ip)"
    apply_if "NODEMCU_MAC"         "$(fget nodemcu_mac)"
    apply_if "NODEMCU_PORT"        "$(fget nodemcu_port)"
    apply_if "NODEMCU_1_TITLE"     "$(fget nodemcu_1_title)"
    apply_if "NODEMCU_1_ENABLED"   "$(fget nodemcu_1_enabled)"
    apply_if "COIN_TIMEOUT"        "$(fget coin_timeout)"
    apply_if "COIN_RATES"          "$(fget coin_rates)"
    apply_if "COIN_PSK"            "$(fget coin_psk)"
    apply_if "COIN_STRIKE_THRESHOLD" "$(fget coin_strike_threshold)"
    apply_if "COIN_COOLDOWN"       "$(fget coin_cooldown)"
    apply_if "VOUCHER_STRIKE_THRESHOLD" "$(fget voucher_strike_threshold)"
    apply_if "VOUCHER_COOLDOWN"    "$(fget voucher_cooldown)"
    apply_if "PORTAL_IP"           "$(fget portal_ip)"
    apply_if "PORTAL_PORT"         "$(fget portal_port)"
    apply_if "DATA_RATES"          "$(fget data_rates)"
    if [ "$_CLR_C" = "1" ]; then
        save_coin_env_var "COIN_RATES" ""; set_lmehspt_var "COIN_RATES" ""; set_globals_var "COIN_RATES" ""
    fi
    if [ "$_CLR_D" = "1" ]; then
        save_coin_env_var "DATA_RATES" ""; set_lmehspt_var "DATA_RATES" ""; set_globals_var "DATA_RATES" ""
    fi

    # Restart DHCP when the NodeMCU static-lease entry changed OR it was
    # enabled/disabled — start_dhcp() in lmehspt.sh bakes NODEMCU_IP/MAC (and
    # now whether the lease is emitted at all) into udhcpd.conf once; without
    # a restart the change won't take effect until the next hotspot start.
    NEW_NIP=$(read_lmehspt_var NODEMCU_IP)
    NEW_NMC=$(read_lmehspt_var NODEMCU_MAC)
    NEW_NEN=$(read_lmehspt_var NODEMCU_1_ENABLED)
    if [ "$OLD_NIP" != "$NEW_NIP" ] || [ "$OLD_NMC" != "$NEW_NMC" ] || [ "${OLD_NEN:-1}" != "${NEW_NEN:-1}" ]; then
        [ -f /tmp/hotspot_dhcp.pid ] && kill -9 "$(cat /tmp/hotspot_dhcp.pid)" 2>/dev/null
        load_coin_env
        LMEHSPT_LIB_ONLY=1
        . /lmepisowifi/lmehspt.sh --lib
        # busybox udhcpd re-issues whatever a MAC's leases-file entry already
        # says regardless of a freshly (re)written static_lease line — wipe
        # its memory so the restarted daemon has no stale record to fall
        # back on. Same fix apply_portal_ip_change already relies on for
        # subnet changes; this is the same class of staleness on a MAC swap.
        rm -f /tmp/udhcpd.leases
        start_dhcp

        # Flush the kernel's ARP/neighbor cache for the old and new NodeMCU
        # IPs. coin_result.sh's Guard 2 authenticates every coin-grant POST
        # by looking up who currently owns NODEMCU_IP in /proc/net/arp.
        # Swapping in a new NodeMCU (new MAC, same IP) leaves a STALE entry
        # pointing at the OLD device's MAC — and unlike a missing entry, a
        # stale-but-present one is never re-resolved on its own (Guard 2
        # only re-pings on a cache miss, not a mismatch), so every grant
        # from the new device gets silently rejected until the kernel
        # eventually garbage-collects the entry or the box reboots. Deleting
        # it here forces a genuine cache miss so the very next request
        # re-resolves the correct MAC immediately instead of binding on reboot.
        ip neigh del "$OLD_NIP" dev "$HOTSPOT_BR" 2>/dev/null
        $BB arp -d "$OLD_NIP" 2>/dev/null
        if [ "$NEW_NIP" != "$OLD_NIP" ]; then
            ip neigh del "$NEW_NIP" dev "$HOTSPOT_BR" 2>/dev/null
            $BB arp -d "$NEW_NIP" 2>/dev/null
        fi
        # Force the device off its current association so it re-DHCPs against
        # the just-restarted daemon right away instead of only picking up the
        # new static lease whenever its own renewal timer next fires.
        kick_sta_mac "$NEW_NMC"
        # Proactively re-resolve so the cache already reflects the new device
        # by the time it makes its first request, rather than relying solely
        # on Guard 2's own on-demand ping-and-retry.
        ping -c 1 -W 1 "$NEW_NIP" >/dev/null 2>&1
    fi
    # A QoS reload rebuilds every class and so destroys the per-client byte counters the data
    # meter reads (spec 3.7). Rate lists never touch QoS, so a save that carries nothing but rate
    # lists must not trigger one (spec 2.6, C group 1 change 5).
    if printf '%s' "$POST_DATA" | $BB tr '&' '\n' \
        | $BB grep -v -E '^(coin_rates|data_rates|coin_rates_clear|data_rates_clear)=' \
        | $BB grep -q '^[^=][^=]*=.'; then
        touch /tmp/hotspot_qos_reload
    fi
    ok_json "{\"ok\":true}"
fi

# ================================================================
# POST ?action=qos_apply
# Signals the watchdog to rebuild QoS with the freshly-saved rates.
# Using a trigger file (rather than deleting qdiscs directly from the CGI)
# ensures the watchdog always uses the correct WAN_INT — which may differ
# from the default br0 when the repurpose-as-WAN feature is active.
# The watchdog detects the file on its next tick (≤ 1s) and calls
# setup_qos() + restore_qos_sessions() with the updated coin_config.env.
# ================================================================
if qs_has "action=qos_apply"; then
    touch /tmp/hotspot_qos_reload
    ok_json "{\"ok\":true,\"msg\":\"QoS reload queued — rates active within 2s\"}"
fi

# ================================================================
# POST ?action=hotspot_start
# Launches lmehspt.sh in background; marks HOTSPOT_ENABLED=1 in coin_config.env,
# lmehspt.sh and the persistent globals.env. globals.env is sourced after
# lmehspt.sh's own default and wins at the next boot, so a Start after a Stop
# persists too (D-25).
# ================================================================
if qs_has "action=hotspot_start"; then
    if hotspot_running; then
        ok_json "{\"ok\":true,\"running\":true,\"msg\":\"already running\"}"
    fi
    set_lmehspt_var "HOTSPOT_ENABLED" "1"
    save_coin_env_var "HOTSPOT_ENABLED" "1"
    set_globals_var   "HOTSPOT_ENABLED" "1"
    /lmepisowifi/lmehspt.sh >/tmp/lmehspt_start.log 2>&1 &
    # Poll for the watchdog PID file instead of a fixed sleep — wait_for_wlan_ready
    # can block 90-180s at first boot, so sleep 2 would report false "not running"
    # and risk a second concurrent start if the user clicks the button again.
    # We report "starting" when still not up after 15s so the UI toast is honest.
    _waited=0
    while [ $_waited -lt 15 ]; do
        hotspot_running && break
        $BB sleep 1
        _waited=$(( _waited + 1 ))
    done
    RUNNING="false"; hotspot_running && RUNNING="true"
    MSG="started"
    [ "$RUNNING" = "false" ] && MSG="starting — WLAN still initialising, check again in a moment"
    ok_json "{\"ok\":true,\"running\":$RUNNING,\"starting\":$(hotspot_starting && echo true || echo false),\"msg\":\"$MSG\"}"
fi

# ================================================================
# POST ?action=hotspot_stop
# Kills the watchdog, tears down iptables/tc, marks HOTSPOT_ENABLED=0 in the
# same three stores. Without the globals.env write the stop was lost at the
# next boot: globals.env (seeded HOTSPOT_ENABLED="1") is sourced after
# lmehspt.sh's own value, the daemon came back and turned hardware NAT off
# again (D-25, V-11.7). With it the boot gate in lmehspt.sh exits before any
# setup, so hardware NAT stays at its boot value (D-17 R3 is unchanged: it is
# restored here, on a real Stop only).
# ================================================================
if qs_has "action=hotspot_stop"; then
    open_wifi_leaves "$(read_lmehspt_var HOTSPOT_INTERFACES)" "" && err_json "open_wifi_needs_security"
    _en_old=$(read_lmehspt_var HOTSPOT_ENABLED)
    set_globals_var   "HOTSPOT_ENABLED" "0"
    # Once more, now that it is written: a WiFi can have been switched on since the check above (open_wifi_again in wlanbasic.cgi)
    if open_wifi_leaves "$(read_lmehspt_var HOTSPOT_INTERFACES)" ""; then set_globals_var "HOTSPOT_ENABLED" "${_en_old:-1}"; err_json "open_wifi_needs_security"; fi
    set_lmehspt_var "HOTSPOT_ENABLED" "0"
    save_coin_env_var "HOTSPOT_ENABLED" "0"

    # Data sessions (spec 2.6, 3.7, D-34): while the counters still exist, snapshot every
    # running data client, flush the balances to flash and stop the meter. The rows of
    # DATA_ACTIVE_FILE are KEPT: the sessions resume with the hotspot. Taken with _lock (the
    # wait is bounded: _lock steals a dead holder's lock at once and any lock after 30 s) and
    # data_stop_prepare does its own bounded wait for DATA_LOCK; the stop goes on regardless.
    # Only when a data session is running, so a time-only Stop is exactly what it was.
    if type data_stop_prepare >/dev/null 2>&1 && [ -s "${DATA_ACTIVE_FILE:-/tmp/data_active.txt}" ]; then
        _lock
        data_stop_prepare >/dev/null 2>&1
        _unlock
    fi

    # Kill watchdog
    if [ -f /tmp/hotspot_watchdog.pid ]; then
        kill -9 "$(cat /tmp/hotspot_watchdog.pid)" 2>/dev/null
        rm -f /tmp/hotspot_watchdog.pid
    fi
    # Kill DHCP server
    if [ -f /tmp/hotspot_dhcp.pid ]; then
        kill -9 "$(cat /tmp/hotspot_dhcp.pid)" 2>/dev/null
        rm -f /tmp/hotspot_dhcp.pid
    fi
    # Kill portal httpd
    load_coin_env
    PIP="${PORTAL_IP:-192.168.99.1}"
    PPT="${PORTAL_PORT:-808}"
    for pid in $($BB ps | $BB grep httpd | $BB grep -v grep | $BB grep -F "$PIP:$PPT" | $BB awk '{print $1}'); do
        kill -9 "$pid" 2>/dev/null
    done

    # Source lmehspt.sh in --lib mode to get all its functions without
    # running the main boot sequence, then call cleanup_old_hotspot() directly.
    # This tears down tc on both WAN_INT and HOTSPOT_BR, removes iptables chains
    # (HOTSPOT nat + HOTSPOT_FWD filter + mangle marks), kills DHCP, shuts down
    # the portal httpd, brings down br1, and returns enslaved interfaces to br0
    # — exactly the same logic the script itself uses, with zero drift risk.
    LMEHSPT_LIB_ONLY=1
    . /lmepisowifi/lmehspt.sh --lib
    cleanup_old_hotspot

    # D-17 R3: this is a real disable, so give hardware NAT back. hwnat_restore
    # does nothing unless the daemon itself turned it off (marker file), so it
    # is safe on a router that never had it changed. Keep it HERE, after
    # cleanup_old_hotspot, and never inside cleanup_old_hotspot (that runs at
    # every restart, where D-17 says hardware NAT stays off). Silent on purpose:
    # ok_json prints the HTTP headers itself, so stray output would break the
    # reply. The type guard makes it a no-op against a lmehspt.sh without it.
    type hwnat_restore >/dev/null 2>&1 && hwnat_restore >/dev/null 2>&1

    ok_json "{\"ok\":true,\"running\":false}"
fi

# ================================================================
# GET ?action=sessions
# ================================================================
if qs_has "action=sessions"; then
    _lock
    read -r UPTIME _x < /proc/uptime; UPTIME=${UPTIME%%.*}
    OUT="["; SEP=""; SEEN_MACS=" "

    # Data (spec 2.6): when data is relevant every row also carries mode, data_remaining, data_total,
    # data_used and data_paused (and data_conflict when macfix refused a reconciliation), appended
    # before the closing brace through ${DJ}; ${DJ} is empty otherwise, so a time-only box gets
    # today's rows byte for byte. ONE row per MAC (the page keys its table by MAC): a MAC that holds
    # time AND data is one row, a MAC that is listed only for its data gets a row of its own below.
    # No DATA_LOCK (every writer replaces whole files).
    D_REL=0; DJ=""; _DF=/dev/null; _DAF=/dev/null; _CNF=/dev/null
    if data_rel; then
        D_REL=1; _CNF=/tmp/data_conflicts.txt
        _DF="${DATA_FILE:-$HDATA/data_balances.txt}"; _DAF="${DATA_ACTIVE_FILE:-/tmp/data_active.txt}"
        [ -f "$_DF" ] || _DF=/dev/null; [ -f "$_DAF" ] || _DAF=/dev/null
    fi
    # One awk looks up everything the rows below need, whatever their number, bytes only in awk. A line per row, in the order in which the
    # loops ask for them: S (live time), U (paused time), D (data), "." and C (coins only), each letter with the MAC behind it, then
    #   IP  coins  conflict  data left ("-" = no data)  data total  data used  data running
    # The shell keeps reading the time rows itself: its own arithmetic and its own idea of a line decide what the page gets.
    _ROWS="."
    if [ -s "$SESSION_DATA" ] || [ -s "$USERS_FILE" ] || [ -s "$COIN_BANK_FILE" ] || [ -s "$_DF" ] || [ -s "$_DAF" ]; then
        _ROWS=$($BB awk -v sf="$SESSION_DATA" -v uf="$USERS_FILE" -v bf="$COIN_BANK_FILE" -v mf=/tmp/hotspot_ip_map.txt -v df="$_DF" -v af="$_DAF" -v cf="$_CNF" '
            function key(l) { sub(/^[ \t]+/, "", l); sub(/[ \t].*$/, "", l); return l }
            function addr(m) { return (map[m] != "") ? map[m] : arp[m] }
            function row(k, m, ip, b) { print k m, ((ip == "") ? "?" : ip), ((b ~ /^[0-9]+$/) ? b : 0), ((m in conf) ? 1 : 0), ((m in dat) ? dat[m] : "- 0 0 0") }
            BEGIN {
                while ((getline l < "/proc/net/arp") > 0) { split(l, a, " "); if (!(a[4] in arp)) arp[a[4]] = a[1] }
                while ((getline l < mf) > 0) { p = index(l, " "); k = substr(l, 1, p - 1); split(l, a, " "); if (p > 1 && !(k in map)) map[k] = a[2] }
                while ((getline l < bf) > 0) { split(l, a, " "); if (!(a[1] in bank)) bank[a[1]] = a[2] }; close(bf)
                while ((getline l < cf) > 0) { split(l, a, " "); conf[a[1]] = 1; conf[a[2]] = 1 }
                while ((getline l < af) > 0) { n = split(l, a, " "); if (n >= 5) { run[a[1]] = 1; arem[a[1]] = a[5] } }
                while ((getline l < df) > 0) {
                    if (split(l, a, " ") < 3) continue
                    m = a[1]; rem = a[2]; tot = a[3]
                    if (m in run) rem = arem[m]
                    if (rem + 0 > tot + 0) tot = rem
                    used = tot - rem; if (used < 0) used = 0
                    if (!(m in dat)) { dat[m] = sprintf("%.0f %.0f %.0f %d", rem, tot, used, (m in run) ? 1 : 0); ord[++nd] = m }
                }
                for (m in run) if (!(m in dat)) { dat[m] = sprintf("%.0f %.0f 0 1", arem[m], arem[m]); ord[++nd] = m }
                while ((getline l < sf) > 0) { m = key(l); if (m != "") row("S", m, addr(m), bank[m]) }
                while ((getline l < uf) > 0) { split(l, a, " "); if (a[2] == "paused") { m = key(l); row("U", m, arp[m], bank[m]) } }
                for (i = 1; i <= nd; i++) row("D", ord[i], addr(ord[i]), bank[ord[i]])
                print "."
                while ((getline l < bf) > 0) { m = key(l); if (m != "") row("C", m, arp[m], 0) }
            }')
    fi
    _rows_open() {
        exec 3<<EOT
$_ROWS
EOT
    }
    # $1 = letter, $2 = mac: the line of that row, into ip, bank, _cf, _r, _tt, _u and _DRUN. Lines of rows that the loops left out are
    # skipped. A row that awk did not see goes without its address, and the search starts again at the top for the next one.
    _row() {
        while read -r _k ip bank _cf _r _tt _u _DRUN <&3; do [ "$_k" = "$1$2" ] && return 0; done
        ip="?"; bank=0; _cf=0; _r=-; _tt=0; _u=0; _DRUN=0; _rows_open
    }
    # $1 = "time" for a row built from a LIVE time session, else "" (derive). Sets DJ from what _row found.
    _dkeys() {
        DJ=""; [ "$D_REL" = "1" ] || return 0
        local _m="$1" _dp=false
        [ -n "$_m" ] || { if [ "$_DRUN" = "1" ]; then _m=data; else _m=none; fi; }
        if [ "$_r" = "-" ]; then _r=0; elif [ "$_DRUN" != "1" ]; then _dp=true; fi
        DJ=",\"mode\":\"$_m\",\"data_remaining\":$_r,\"data_total\":$_tt,\"data_used\":$_u,\"data_paused\":$_dp"
        [ "$_cf" = "1" ] && DJ="$DJ,\"data_conflict\":true"
    }
    _rows_open
    if [ -f "$SESSION_DATA" ]; then
        while read -r mac expiry total; do
            [ -n "$mac" ] || continue
            rem=$(( expiry - UPTIME ))
            [ "$rem" -le 0 ] && continue
            [ -z "$total" ] && total=$rem
            used=$(( total - rem )); [ "$used" -lt 0 ] && used=0
            _row S "$mac"; _dkeys time
            OUT="${OUT}${SEP}{\"mac\":\"$mac\",\"ip\":\"$ip\",\"remaining\":$rem,\"total\":$total,\"used\":$used,\"paused\":false,\"available_coins\":$bank${DJ}}"
            SEP=","
            SEEN_MACS="${SEEN_MACS}${mac} "
        done < "$SESSION_DATA"
    fi
    if [ -f "$USERS_FILE" ]; then
        while read -r mac status rem total fmt; do
            [ -n "$mac" ] && [ "$status" = "paused" ] || continue
            [ -z "$total" ] && total=$rem
            used=$(( total - rem )); [ "$used" -lt 0 ] && used=0
            _row U "$mac"; _dkeys ""
            _pz=true; [ "$_DRUN" = "1" ] && _pz=false
            OUT="${OUT}${SEP}{\"mac\":\"$mac\",\"ip\":\"$ip\",\"remaining\":$rem,\"total\":$total,\"used\":$used,\"paused\":$_pz,\"available_coins\":$bank${DJ}}"
            SEP=","
            SEEN_MACS="${SEEN_MACS}${mac} "
        done < "$USERS_FILE"
    fi
    # A MAC listed only because it holds data (nothing above surfaced it): its own row, time numbers 0,
    # "paused" = no data running. Added to SEEN_MACS so the coins-only loop below skips it.
    if [ "$D_REL" = "1" ]; then
        while read -r _k ip bank _cf _r _tt _u _DRUN <&3; do
            case "$_k" in .) break ;; D*) mac=${_k#D} ;; *) continue ;; esac
            case "$SEEN_MACS" in *" ${mac} "*) continue ;; esac
            _dkeys ""
            _pz=true; [ "$_DRUN" = "1" ] && _pz=false
            OUT="${OUT}${SEP}{\"mac\":\"$mac\",\"ip\":\"$ip\",\"remaining\":0,\"total\":0,\"used\":0,\"paused\":$_pz,\"available_coins\":$bank${DJ}}"
            SEP=","
            SEEN_MACS="${SEEN_MACS}${mac} "
        done
    fi
    # A MAC that inserted coins below the minimum tier has no active/paused
    # session at all until it crosses one — nothing above would otherwise
    # surface it, so the admin would have no way to see the balance is
    # sitting there. Give it its own row instead.
    if [ -f "$COIN_BANK_FILE" ]; then
        while read -r mac coins; do
            [ -n "$mac" ] || continue
            case "$coins" in ''|*[!0-9]*) coins=0 ;; esac
            [ "$coins" -gt 0 ] || continue
            case "$SEEN_MACS" in *" ${mac} "*) continue ;; esac
            _row C "$mac"; _dkeys ""
            OUT="${OUT}${SEP}{\"mac\":\"$mac\",\"ip\":\"$ip\",\"remaining\":0,\"total\":0,\"used\":0,\"paused\":false,\"coins_only\":true,\"available_coins\":$coins${DJ}}"
            SEP=","
        done < "$COIN_BANK_FILE"
    fi
    exec 3<&-
    _unlock
    ok_json "${OUT}]"
fi

# ================================================================
# POST ?action=kick   body: mac=xx:xx:xx:xx:xx:xx
# ================================================================
if qs_has "action=kick"; then
    read_body
    # The browser sends mac=encodeURIComponent("aa:bb:..") so the colons arrive
    # as %3A. Decode it (urldecode) before matching, otherwise the literal
    # "aa%3abb%3a.." never matches the colon-form MAC stored in the session
    # files / ip_map and the kick silently no-ops. tr -cd also strips any stray
    # chars so the value is safe to use in grep regex and iptables --mac-source.
    MAC=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*mac=\([^&]*\).*/\1/p' | urldecode | $BB tr 'A-Z' 'a-z' | $BB tr -cd 'a-f0-9:')
    [ -z "$MAC" ] && err_json "missing_mac"

    ACTIVITY_FILE="/tmp/hotspot_activity.txt"
    UPTIME=$($BB awk '{print int($1)}' /proc/uptime)
    PAUSED="false"
    K_DATA=0; _K_DAF="${DATA_ACTIVE_FILE:-/tmp/data_active.txt}"

    _lock
    # Kick == PAUSE: move the device out of RAM active and into the flash master database
    # as paused with its REMAINING time preserved.
    if [ -f "$SESSION_DATA" ] && $BB grep -q "^$MAC " "$SESSION_DATA"; then
        LINE=$($BB grep "^$MAC " "$SESSION_DATA" | head -1)
        K_EXP=$(printf '%s' "$LINE" | $BB awk '{print $2}')
        K_TOT=$(printf '%s' "$LINE" | $BB awk '{print $3}')
        REM=$(( K_EXP - UPTIME )); [ "$REM" -lt 0 ] && REM=0
        [ -z "$K_TOT" ] && K_TOT=$REM

        # remove from active
        $BB grep -v "^$MAC " "$SESSION_DATA" > /tmp/kick_s.tmp; $BB mv /tmp/kick_s.tmp "$SESSION_DATA"

        # Freeze this MAC's expiring (rate-validity) bucket, if it has one
        # — see ratevalidity.sh. No-op for a purely no-expiry balance.
        rv_freeze "$MAC" "$UPTIME" "$REM"

        # add/replace in master db as paused
        mkdir -p "$HDATA"; touch "$USERS_FILE"
        if _users_file_stage_excl "$MAC"; then
            [ "$REM" -gt 0 ] && echo "$MAC paused $REM $K_TOT $(_fmt_secs "$REM")" >> "${USERS_FILE}.tmp"
            _users_file_commit
        fi
        # Kick is a MANUAL pause (see the notify template's reason below) —
        # drop any stale "system auto-paused this MAC" marker so
        # AUTO_RESUME_ENABLED can't silently resume it.
        [ -f "$AUTO_PAUSED_FILE" ] && { $BB grep -vx "$MAC" "$AUTO_PAUSED_FILE" > /tmp/kick_ap.tmp 2>/dev/null; $BB mv /tmp/kick_ap.tmp "$AUTO_PAUSED_FILE"; }
        PAUSED="true"

    # A MAC that is running DATA has no SESSION_DATA row, yet the iptables lines below delete its
    # rules unconditionally; and a kick must PAUSE it, keeping the balance (spec 2.6, [E], [B]).
    # data_pause_mac (datalib.sh, _lock held by this CGI) takes DATA_LOCK itself with a BOUNDED wait
    # (D-38), snapshots first, moves the row to DATA_FILE with its frozen bucket, removes the two
    # iptables rules and drops the active row; the QoS class stays (D-36, A-29). It can FAIL (lock or
    # flush) and then removes NOTHING and the session keeps running: that is reported, and nothing
    # below runs (cutting the rules of a session whose row is still there would split the two).
    elif [ -f "$_K_DAF" ] && $BB grep -q "^$MAC " "$_K_DAF" 2>/dev/null && type data_pause_mac >/dev/null 2>&1; then
        if ! data_pause_mac "$MAC"; then
            _unlock; err_json "try_again"
        fi
        K_DATA=1
        # The alert's figures: the exact balance as paused (DATA_PAUSED_REMAIN) and the TOTAL of the
        # row the pause just wrote.
        K_DREM="${DATA_PAUSED_REMAIN:-0}"
        K_DTOT=$($BB awk -v m="$MAC" '$1==m { print $3; exit }' "${DATA_FILE:-$HDATA/data_balances.txt}" 2>/dev/null)
        case "$K_DREM" in ''|*[!0-9]*) K_DREM=0 ;; esac
        case "$K_DTOT" in ''|*[!0-9]*) K_DTOT=$K_DREM ;; esac
        [ -f "$AUTO_PAUSED_FILE" ] && { $BB grep -vx "$MAC" "$AUTO_PAUSED_FILE" > /tmp/kick_ap.tmp 2>/dev/null; $BB mv /tmp/kick_ap.tmp "$AUTO_PAUSED_FILE"; }
        PAUSED="true"
    fi
    _unlock

    # Cut internet access immediately (whether they were active or already paused). A data session's rules went with data_pause_mac.
    rule_off "$MAC"

    # Reset activity bookkeeping + ip map (their paused entry in $PAUSED_DATA stays)
    [ -f "$ACTIVITY_FILE" ] && { $BB grep -v "^$MAC " "$ACTIVITY_FILE" > /tmp/kick_a.tmp 2>/dev/null; $BB mv /tmp/kick_a.tmp "$ACTIVITY_FILE"; }
    [ -f /tmp/hotspot_ip_map.txt ] && { $BB grep -v "^$MAC " /tmp/hotspot_ip_map.txt > /tmp/kick_i.tmp; $BB mv /tmp/kick_i.tmp /tmp/hotspot_ip_map.txt; }

    # Fire the "session paused" alert — admin kick is a MANUAL pause.
    # Only when a session was actually moved to paused (REM > 0). Uses the
    # session_paused event key so it can be muted from the notifications UI.
    if [ "$PAUSED" = "true" ]; then
        . /lmepisowifi/hotspot/notify_templates.sh
        _P_ACTIVE=$($BB grep -c '.' "$SESSION_DATA" 2>/dev/null)
        [ -n "$_P_ACTIVE" ] || _P_ACTIVE=0
        # activeusrcount counts the running data sessions too (spec 8.x, the /kick alert row).
        if [ -f "$_K_DAF" ]; then
            _P_D=$($BB grep -c '.' "$_K_DAF" 2>/dev/null)
            [ -n "$_P_D" ] && _P_ACTIVE=$(( _P_ACTIVE + _P_D ))
        fi
        if [ "$K_DATA" = "1" ]; then
            # The data wording is TPL_DATA_SESSION_PAUSED (T2, notify_templates.sh): until it exists no
            # alert is sent rather than a time-shaped message with a byte count in it.
            if [ -n "${TPL_DATA_SESSION_PAUSED:-}" ]; then
                _KDR="$K_DREM"; _KDT="$K_DTOT"
                if type _fmt_bytes >/dev/null 2>&1; then _KDR=$(_fmt_bytes "$K_DREM"); _KDT=$(_fmt_bytes "$K_DTOT"); fi
                _P_MSG=$(tpl_render "$TPL_DATA_SESSION_PAUSED" \
                    reason "Manually" \
                    remainingdata "$_KDR" \
                    totaldata "$_KDT" \
                    mac "$MAC" \
                    activeusrcount "${_P_ACTIVE:-0}")
                ( /lmepisowifi/hotspot/notify.sh "$_P_MSG" "" session_paused "$MAC" >/dev/null 2>&1 </dev/null & )
            fi
        else
            _P_MSG=$(tpl_render "$TPL_SESSION_PAUSED" \
                reason "Manually" \
                remainingtime "$(_fmt_secs "$REM")" \
                totaltime "$(_fmt_secs "$K_TOT")" \
                mac "$MAC" \
                activeusrcount "${_P_ACTIVE:-0}")
            ( /lmepisowifi/hotspot/notify.sh "$_P_MSG" "" session_paused "$MAC" >/dev/null 2>&1 </dev/null & )
        fi
    fi

    # "mode":"data" is added on the data branch only; the time reply is untouched.
    if [ "$K_DATA" = "1" ]; then
        ok_json "{\"ok\":true,\"mac\":\"$MAC\",\"paused\":$PAUSED,\"mode\":\"data\"}"
    fi
    ok_json "{\"ok\":true,\"mac\":\"$MAC\",\"paused\":$PAUSED}"
fi

# ================================================================
# POST ?action=add_time   body: mac=xx:xx:..&minutes=N
# Extends an active or paused session by N minutes. If the device has
# no session, a fresh active one is created and its firewall rules opened.
# ================================================================
if qs_has "action=add_time"; then
    read_body
    MAC=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*mac=\([^&]*\).*/\1/p' | urldecode | $BB tr 'A-Z' 'a-z' | $BB tr -cd 'a-f0-9:')
    MINS=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*minutes=\([^&]*\).*/\1/p' | $BB tr -cd '0-9')
    [ -z "$MAC" ]  && err_json "missing_mac"
    [ -z "$MINS" ] && err_json "missing_minutes"
    [ "$MINS" -le 0 ] 2>/dev/null && err_json "bad_minutes"
    ADD=$(( MINS * 60 ))
    UPTIME=$($BB awk '{print int($1)}' /proc/uptime)
    FOUND=0
    # A MAC that is running DATA gets its time as a BALANCE only (D-8, A-35): a paused time row is
    # extended or created, no live row and no rules, so the mode never changes under the customer.
    DATA_RUN=0; _AT_DAF="${DATA_ACTIVE_FILE:-/tmp/data_active.txt}"

    _lock
    $BB grep -q "^$MAC " "$SESSION_DATA" 2>/dev/null || ! type users_orphan_to_paused >/dev/null 2>&1 || users_orphan_to_paused "$MAC"
    [ -f "$_AT_DAF" ] && $BB grep -q "^$MAC " "$_AT_DAF" 2>/dev/null && DATA_RUN=1
    # Active session -> update RAM and Flash
    if [ -f "$SESSION_DATA" ] && $BB grep -q "^$MAC " "$SESSION_DATA"; then
        $BB awk -v m="$MAC" -v add="$ADD" -v up="$UPTIME" '
            $1==m {
                xe=$2; tot=$3
                if (xe=="") xe=up
                if (tot=="") tot=xe-up
                base=(xe>up?xe:up)
                print m, base+add, tot+add
                next
            }
            { print }
        ' "$SESSION_DATA" > /tmp/at_s.tmp && $BB mv /tmp/at_s.tmp "$SESSION_DATA"
        
        # Sync Flash
        NEW_EXP=$($BB grep "^$MAC " "$SESSION_DATA" | $BB awk '{print $2}')
        NEW_TOT=$($BB grep "^$MAC " "$SESSION_DATA" | $BB awk '{print $3}')
        REM=$(( NEW_EXP - UPTIME ))
        if _users_file_stage_excl "$MAC"; then
            echo "$MAC active $REM $NEW_TOT $(_fmt_secs "$REM")" >> "${USERS_FILE}.tmp"
            _users_file_commit
        fi
        FOUND=1
        
    # Paused session in users.txt -> update Flash
    elif [ -f "$USERS_FILE" ] && $BB grep -q "^$MAC paused " "$USERS_FILE"; then
        OLD_P=$($BB grep "^$MAC paused " "$USERS_FILE" | head -1)
        P_REM=$($BB echo "$OLD_P" | $BB awk '{print $3}')
        P_TOT=$($BB echo "$OLD_P" | $BB awk '{print $4}')
        [ -z "$P_TOT" ] && P_TOT=$P_REM
        N_REM=$(( P_REM + ADD ))
        N_TOT=$(( P_TOT + ADD ))
        
        if _users_file_stage_excl_paused "$MAC"; then
            echo "$MAC paused $N_REM $N_TOT $(_fmt_secs "$N_REM")" >> "${USERS_FILE}.tmp"
            _users_file_commit
        fi
        FOUND=1
    fi

    # No existing session -> create a fresh active one (a PAUSED balance row for a MAC running data)
    if [ "$FOUND" -eq 0 ] && [ "$DATA_RUN" = "1" ]; then
        mkdir -p "$HDATA"; touch "$USERS_FILE"
        if _users_file_stage_excl "$MAC"; then
            echo "$MAC paused $ADD $ADD $(_fmt_secs "$ADD")" >> "${USERS_FILE}.tmp"
            _users_file_commit
        fi
    elif [ "$FOUND" -eq 0 ]; then
        mkdir -p "$HDATA"; touch "$SESSION_DATA"; touch "$USERS_FILE"
        echo "$MAC $(( UPTIME + ADD )) $ADD" >> "$SESSION_DATA"
        
        if _users_file_stage_excl "$MAC"; then
            echo "$MAC active $ADD $ADD $(_fmt_secs "$ADD")" >> "${USERS_FILE}.tmp"
            _users_file_commit
        fi
        
        iptables -t nat    -I HOTSPOT     1 -m mac --mac-source "$MAC" -j RETURN 2>/dev/null
        iptables -t filter -I HOTSPOT_FWD 1 -m mac --mac-source "$MAC" -j ACCEPT 2>/dev/null
    fi
    _unlock

    CREATED="false"; [ "$FOUND" -eq 0 ] && CREATED="true"
    if [ "$DATA_RUN" = "1" ]; then
        ok_json "{\"ok\":true,\"mac\":\"$MAC\",\"added\":$ADD,\"created\":$CREATED,\"balance_only\":true}"
    fi
    ok_json "{\"ok\":true,\"mac\":\"$MAC\",\"added\":$ADD,\"created\":$CREATED}"
fi

# ================================================================
# POST ?action=create_session   body: mac=xx:xx:xx:xx:xx:xx&minutes=N
# Manual admin entry: creates a brand-new ACTIVE session for a MAC
# that has no session yet. Unlike add_time (which happily extends or
# creates), this REFUSES outright if the MAC already has an active or
# paused session - use +Time on the existing row for that instead.
# ================================================================
if qs_has "action=create_session"; then
    read_body
    MAC=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*mac=\([^&]*\).*/\1/p' | urldecode | $BB tr 'A-Z' 'a-z' | $BB tr -cd 'a-f0-9:')
    MINS=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*minutes=\([^&]*\).*/\1/p' | $BB tr -cd '0-9')
    # New optional fields (spec 2.6): mode=time|data (default time) and mb (data). Anchored extractor.
    SES_MODE=$(printf '%s' "$POST_DATA" | $BB tr '&' '\n' | $BB grep '^mode=' | $BB sed 's/^mode=//' | head -1)
    SES_MB=$(printf '%s' "$POST_DATA" | $BB tr '&' '\n' | $BB grep '^mb=' | $BB sed 's/^mb=//' | head -1)
    [ -z "$SES_MODE" ] && SES_MODE="time"
    case "$SES_MODE" in time|data) ;; *) err_json "bad_mode" ;; esac
    [ -z "$MAC" ]  && err_json "missing_mac"
    if [ "$SES_MODE" = "time" ]; then
        [ -z "$MINS" ] && err_json "missing_minutes"
        [ "$MINS" -le 0 ] 2>/dev/null && err_json "bad_minutes"
    fi

    # Manual entry has no ARP/DHCP source to sanity-check against (every
    # other action here only ever sees MACs the router itself already
    # observed), so require a strict xx:xx:xx:xx:xx:xx shape before it's
    # allowed anywhere near iptables --mac-source or the session files.
    case "$MAC" in
        [0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]) ;;
        *) err_json "bad_mac" ;;
    esac

    if [ "$SES_MODE" = "data" ]; then
        # There is no "missing_mb" here: an absent amount is a bad one (spec 2.6 lists bad_mb only).
        parse_mb "$SES_MB" || err_json "bad_mb"
        type grant_data >/dev/null 2>&1 || err_json "data_unavailable"
    else
        ADD=$(( MINS * 60 ))
    fi
    UPTIME=$($BB awk '{print int($1)}' /proc/uptime)

    _lock
    # Duplicate guard: same two places add_time checks for an existing
    # session (live RAM table, then the flash-persisted paused row).
    # A MAC is in one mode at a time: a time session is refused when the MAC has a live or paused
    # time row OR runs data; a data session when it already has a data row OR runs time.
    _CS_DAF="${DATA_ACTIVE_FILE:-/tmp/data_active.txt}"; _CS_DF="${DATA_FILE:-$HDATA/data_balances.txt}"
    if [ -f "$SESSION_DATA" ] && $BB grep -q "^$MAC " "$SESSION_DATA"; then
        _unlock; err_json "session_exists"
    fi
    if [ "$SES_MODE" = "time" ]; then
        $BB grep -q "^$MAC " "$SESSION_DATA" 2>/dev/null || ! type users_orphan_to_paused >/dev/null 2>&1 || users_orphan_to_paused "$MAC"
        if [ -f "$USERS_FILE" ] && $BB grep -q "^$MAC paused " "$USERS_FILE"; then
            _unlock; err_json "session_exists"
        fi
        if [ -f "$_CS_DAF" ] && $BB grep -q "^$MAC " "$_CS_DAF"; then
            _unlock; err_json "session_exists"
        fi
    else
        if { [ -f "$_CS_DF" ] && $BB grep -q "^$MAC " "$_CS_DF"; } || { [ -f "$_CS_DAF" ] && $BB grep -q "^$MAC " "$_CS_DAF"; }; then
            _unlock; err_json "session_exists"
        fi
        # grant_data (datalib.sh): guarded DATA_FILE write, active row, nat + HOTSPOT_FWD rules, class check.
        if ! grant_data "$MAC" "$MB_BYTES" 0 0 RESUME; then
            _CS_WHY="$DATA_GRANT_REASON"
            _unlock
            case "$_CS_WHY" in
                no_class|whitelisted|rules)
                    # The balance WAS credited and stays paused; only the start failed. The spec's error
                    # names are kept, and "credited":true says what the admin would otherwise discover
                    # later in the list.
                    ok_json "{\"ok\":false,\"error\":\"$_CS_WHY\",\"credited\":true}" ;;
                *) err_json "$(grant_err "$_CS_WHY")" ;;
            esac
        fi
        _unlock
        ok_json "{\"ok\":true,\"mac\":\"$MAC\",\"added_bytes\":$MB_BYTES}"
    fi

    mkdir -p "$HDATA"; touch "$SESSION_DATA"; touch "$USERS_FILE"
    echo "$MAC $(( UPTIME + ADD )) $ADD" >> "$SESSION_DATA"

    if _users_file_stage_excl "$MAC"; then
        echo "$MAC active $ADD $ADD $(_fmt_secs "$ADD")" >> "${USERS_FILE}.tmp"
        _users_file_commit
    fi

    iptables -t nat    -I HOTSPOT     1 -m mac --mac-source "$MAC" -j RETURN 2>/dev/null
    iptables -t filter -I HOTSPOT_FWD 1 -m mac --mac-source "$MAC" -j ACCEPT 2>/dev/null
    _unlock

    ok_json "{\"ok\":true,\"mac\":\"$MAC\",\"added\":$ADD}"
fi

# ================================================================
# POST ?action=add_data   body: mac=xx:xx:..&mb=N
# Adds N MB (1,000,000 bytes each) to a MAC's data balance (spec 2.6). Running data: added to the
# live row and to DATA_FILE; any other state: added to the PAUSED balance, creating it. A data
# session is STARTED only for a MAC with no balance in either mode that runs nothing (the add-time
# parity rule; every other state is balance-only, D-8) and only if a class exists. grant_data
# (datalib.sh) does the guarded writes, the active row and the rules.
# ================================================================
if qs_has "action=add_data"; then
    read_body
    MAC=$(printf '%s' "$POST_DATA" | $BB tr '&' '\n' | $BB grep '^mac=' | $BB sed 's/^mac=//' | head -1 | urldecode | $BB tr 'A-Z' 'a-z' | $BB tr -cd 'a-f0-9:')
    ADD_MB=$(printf '%s' "$POST_DATA" | $BB tr '&' '\n' | $BB grep '^mb=' | $BB sed 's/^mb=//' | head -1)
    [ -z "$MAC" ] && err_json "missing_mac"
    parse_mb "$ADD_MB" || err_json "$MB_ERR"
    case "$MAC" in
        [0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]) ;;
        *) err_json "bad_mac" ;;
    esac
    type grant_data >/dev/null 2>&1 || err_json "data_unavailable"
    _AD_DAF="${DATA_ACTIVE_FILE:-/tmp/data_active.txt}"; _AD_DF="${DATA_FILE:-$HDATA/data_balances.txt}"

    _lock
    AD_RUN=0; AD_HAS_DATA=0; AD_HAS_TIME=0; AD_CREATED=false; AD_STARTED=false
    [ -f "$_AD_DAF" ] && $BB grep -q "^$MAC " "$_AD_DAF" && AD_RUN=1
    [ -f "$_AD_DF" ]  && $BB grep -q "^$MAC " "$_AD_DF"  && AD_HAS_DATA=1
    { [ -f "$SESSION_DATA" ] && $BB grep -q "^$MAC " "$SESSION_DATA"; } && AD_HAS_TIME=1
    { [ -f "$USERS_FILE" ] && $BB grep -q "^$MAC " "$USERS_FILE"; } && AD_HAS_TIME=1
    if [ "$AD_RUN" = "1" ]; then
        grant_data "$MAC" "$MB_BYTES" 0 0 BALANCE_ONLY || { _AD_WHY="$DATA_GRANT_REASON"; _unlock; err_json "$(grant_err "$_AD_WHY")"; }
    elif [ "$AD_HAS_DATA" = "0" ] && [ "$AD_HAS_TIME" = "0" ]; then
        # Nothing at all yet: start a session if the class and rules allow it. A RESUME that could not
        # START (no_class, whitelisted, rules) has still CREDITED the balance, paused (D-36): that is
        # a success with started:false and is never granted a second time. Any other reason means
        # nothing was credited: an error.
        if grant_data "$MAC" "$MB_BYTES" 0 0 RESUME; then
            AD_STARTED=true; AD_CREATED=true
        else
            _AD_WHY="$DATA_GRANT_REASON"
            case "$_AD_WHY" in
                no_class|whitelisted|rules) AD_CREATED=true ;;
                *) _unlock; err_json "$(grant_err "$_AD_WHY")" ;;
            esac
        fi
    else
        grant_data "$MAC" "$MB_BYTES" 0 0 BALANCE_ONLY || { _AD_WHY="$DATA_GRANT_REASON"; _unlock; err_json "$(grant_err "$_AD_WHY")"; }
        [ "$AD_HAS_DATA" = "0" ] && AD_CREATED=true
    fi
    _unlock
    ok_json "{\"ok\":true,\"mac\":\"$MAC\",\"added_bytes\":$MB_BYTES,\"created\":$AD_CREATED,\"started\":$AD_STARTED}"
fi

# ================================================================
# POST ?action=remove_data   body: mac=xx:xx:..&mb=N
# Subtracts N MB from REMAIN and TOTAL with a FLOOR of 1,000,000 bytes on REMAIN (kick or
# remove_user zero a balance, A-36), keeps TOTAL >= REMAIN, and for a running MAC also updates the
# live row and clamps its expiring part to REMAIN. The reply's removed_bytes is what was ACTUALLY
# removed (it can be less than asked at the floor; remove_time echoes the asked amount, S2-8).
# All byte arithmetic is awk; _lock then DATA_LOCK.
# ================================================================
if qs_has "action=remove_data"; then
    read_body
    MAC=$(printf '%s' "$POST_DATA" | $BB tr '&' '\n' | $BB grep '^mac=' | $BB sed 's/^mac=//' | head -1 | urldecode | $BB tr 'A-Z' 'a-z' | $BB tr -cd 'a-f0-9:')
    RM_MB=$(printf '%s' "$POST_DATA" | $BB tr '&' '\n' | $BB grep '^mb=' | $BB sed 's/^mb=//' | head -1)
    [ -z "$MAC" ] && err_json "missing_mac"
    parse_mb "$RM_MB" || err_json "$MB_ERR"
    type data_lock >/dev/null 2>&1 || err_json "data_unavailable"
    _RD_DAF="${DATA_ACTIVE_FILE:-/tmp/data_active.txt}"; _RD_DF="${DATA_FILE:-$HDATA/data_balances.txt}"

    _lock
    data_lock
    RD_RUN=0
    [ -f "$_RD_DAF" ] && $BB grep -q "^$MAC " "$_RD_DAF" && RD_RUN=1
    RD_ROW=""; [ -f "$_RD_DF" ] && RD_ROW=$($BB grep "^$MAC " "$_RD_DF" | head -1)
    if [ -z "$RD_ROW" ] && [ "$RD_RUN" = "0" ]; then data_unlock; _unlock; err_json "data_not_found"; fi
    # new REMAIN / TOTAL / removed, all in awk: "NEW_REMAIN NEW_TOTAL REMOVED"
    RD_LIVE=""; [ "$RD_RUN" = "1" ] && RD_LIVE=$($BB awk -v m="$MAC" '$1==m { print $5; exit }' "$_RD_DAF")
    RD_RES=$($BB awk -v row="$RD_ROW" -v live="$RD_LIVE" -v subb="$MB_BYTES" 'BEGIN {
        split(row, f, " ")
        rem = (live != "") ? live + 0 : f[2] + 0
        tot = (f[3] != "") ? f[3] + 0 : rem
        if (tot < rem) tot = rem
        nr = rem - subb
        if (nr < 1000000) nr = (rem < 1000000) ? rem : 1000000
        removed = rem - nr
        nt = tot - removed
        if (nt < nr) nt = nr
        printf "%.0f %.0f %.0f", nr, nt, removed }')
    RD_NR=${RD_RES%% *}; RD_REST=${RD_RES#* }; RD_NT=${RD_REST%% *}; RD_REMOVED=${RD_REST#* }
    RD_LM="data"; [ -n "$RD_ROW" ] && RD_LM=$(printf '%s' "$RD_ROW" | $BB awk '{ print ($4 == "time" || $4 == "data") ? $4 : "data" }')
    if [ "$RD_RUN" = "1" ]; then
        # live row first (it is the authority while running), then the DATA_FILE mirror
        $BB awk -v m="$MAC" -v nr="$RD_NR" '$1 == m && !d { d = 1; $5 = sprintf("%.0f", nr); if ($6 + 0 > nr + 0) $6 = sprintf("%.0f", nr) } { print }' "$_RD_DAF" > "${_RD_DAF}.tmp" && $BB mv "${_RD_DAF}.tmp" "$_RD_DAF"
    fi
    if _data_file_stage_excl "$MAC"; then
        echo "$MAC $RD_NR $RD_NT $RD_LM" >> "${_RD_DF}.tmp"
        _data_file_commit
    fi
    data_unlock
    _unlock
    ok_json "{\"ok\":true,\"mac\":\"$MAC\",\"removed_bytes\":$RD_REMOVED}"
fi

# ================================================================
# POST ?action=remove_time   body: mac=xx:xx:..&minutes=N
# Subtracts N minutes from an active or paused session.
# Clamps to a minimum of 60 s remaining so the session is never
# wiped accidentally — use Kick if you want to end it outright.
# ================================================================
if qs_has "action=remove_time"; then
    read_body
    MAC=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*mac=\([^&]*\).*/\1/p' | urldecode | $BB tr 'A-Z' 'a-z' | $BB tr -cd 'a-f0-9:')
    MINS=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*minutes=\([^&]*\).*/\1/p' | $BB tr -cd '0-9')
    [ -z "$MAC" ]  && err_json "missing_mac"
    [ -z "$MINS" ] && err_json "missing_minutes"
    [ "$MINS" -le 0 ] 2>/dev/null && err_json "bad_minutes"
    SUB=$(( MINS * 60 ))
    MIN_REM=60   # floor: keep at least 60 s so the watchdog doesn't expire it mid-op
    UPTIME=$($BB awk '{print int($1)}' /proc/uptime)
    FOUND=0

    _lock
    $BB grep -q "^$MAC " "$SESSION_DATA" 2>/dev/null || ! type users_orphan_to_paused >/dev/null 2>&1 || users_orphan_to_paused "$MAC"
    # Active session — update RAM session file
    if [ -f "$SESSION_DATA" ] && $BB grep -q "^$MAC " "$SESSION_DATA"; then
        $BB awk -v m="$MAC" -v deduct="$SUB" -v up="$UPTIME" -v minr="$MIN_REM" '
            $1==m {
                xe=$2; tot=$3
                if (xe=="") xe=up; if (tot=="") tot=xe-up
                newxe = xe - deduct; newtot = tot - deduct
                if (newxe < up + minr) newxe = up + minr
                if (newtot < minr)     newtot = minr
                print m, newxe, newtot; next
            }
            { print }
        ' "$SESSION_DATA" > /tmp/rt_s.tmp && $BB mv /tmp/rt_s.tmp "$SESSION_DATA"

        NEW_EXP=$($BB grep "^$MAC " "$SESSION_DATA" | $BB awk '{print $2}')
        NEW_TOT=$($BB grep "^$MAC " "$SESSION_DATA" | $BB awk '{print $3}')
        REM=$(( NEW_EXP - UPTIME ))
        if _users_file_stage_excl "$MAC"; then
            echo "$MAC active $REM $NEW_TOT $(_fmt_secs "$REM")" >> "${USERS_FILE}.tmp"
            _users_file_commit
        fi
        FOUND=1

    # Paused session — update flash only
    elif [ -f "$USERS_FILE" ] && $BB grep -q "^$MAC paused " "$USERS_FILE"; then
        OLD_P=$($BB grep "^$MAC paused " "$USERS_FILE" | head -1)
        P_REM=$($BB echo "$OLD_P" | $BB awk '{print $3}')
        P_TOT=$($BB echo "$OLD_P" | $BB awk '{print $4}')
        [ -z "$P_TOT" ] && P_TOT=$P_REM
        N_REM=$(( P_REM - SUB )); [ "$N_REM" -lt "$MIN_REM" ] && N_REM=$MIN_REM
        N_TOT=$(( P_TOT - SUB )); [ "$N_TOT" -lt "$MIN_REM" ] && N_TOT=$MIN_REM

        if _users_file_stage_excl_paused "$MAC"; then
            echo "$MAC paused $N_REM $N_TOT $(_fmt_secs "$N_REM")" >> "${USERS_FILE}.tmp"
            _users_file_commit
        fi
        FOUND=1
    fi
    _unlock

    [ "$FOUND" -eq 0 ] && err_json "session_not_found"
    ok_json "{\"ok\":true,\"mac\":\"$MAC\",\"removed\":$SUB}"
fi

# ================================================================
# POST ?action=remove_user   body: mac=xx:xx:..
# Permanently removes a user and all their time from the active
# session table AND the persistent database. Cannot be undone.
# ================================================================
if qs_has "action=remove_user"; then
    read_body
    MAC=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*mac=\([^&]*\).*/\1/p' | urldecode | $BB tr 'A-Z' 'a-z' | $BB tr -cd 'a-f0-9:')
    [ -z "$MAC" ] && err_json "missing_mac"
    RM_ACTIVITY="/tmp/hotspot_activity.txt"

    _lock
    [ -f "$SESSION_DATA" ] && { $BB grep -v "^$MAC " "$SESSION_DATA" > /tmp/rm_s.tmp; $BB mv /tmp/rm_s.tmp "$SESSION_DATA"; }
    _users_file_stage_excl "$MAC" && _users_file_commit

    # Data balance (spec 2.6): the user's data rows go too, with NO snapshot: the balance is
    # being destroyed. Active row first, then the balance, then the expiring bucket, so a cut
    # in between never leaves a running session without a balance (I-3). Under _lock (held) and
    # DATA_LOCK. Skipped entirely when no data file exists: a time-only install is untouched.
    _RM_DAF="${DATA_ACTIVE_FILE:-/tmp/data_active.txt}"; _RM_DF="${DATA_FILE:-$HDATA/data_balances.txt}"
    if type data_lock >/dev/null 2>&1 && { [ -f "$_RM_DAF" ] || [ -f "$_RM_DF" ] || [ -f "${RVD_FROZEN_FILE:-$HDATA/rate_validity_data.txt}" ]; }; then
        data_lock
        if [ -f "$_RM_DAF" ]; then
            _RM_RC=0
            $BB grep -v "^$MAC " "$_RM_DAF" > "${_RM_DAF}.tmp" 2>/dev/null || _RM_RC=$?
            if [ "$_RM_RC" -gt 1 ]; then rm -f "${_RM_DAF}.tmp" 2>/dev/null; else $BB mv "${_RM_DAF}.tmp" "$_RM_DAF"; fi
        fi
        if [ -f "$_RM_DF" ] && type _data_file_stage_excl >/dev/null 2>&1; then
            _data_file_stage_excl "$MAC" && _data_file_commit
        fi
        rvd_clear "$MAC"
        data_unlock
    fi
    _unlock

    # Revoke internet access (no-op if already paused/removed)
    rule_off "$MAC"
    # A client that was running data keeps its QoS class, exactly as a removed time client does:
    # this CGI never calls del_user_qos, and D-36 (A-29) leaves the class in place on every data
    # pause too. Its two iptables rules went with the lines above.

    # Clean up auxiliary files
    [ -f "$RM_ACTIVITY" ]         && { $BB grep -v "^$MAC " "$RM_ACTIVITY"         > /tmp/rm_a.tmp 2>/dev/null; $BB mv /tmp/rm_a.tmp "$RM_ACTIVITY"; }
    [ -f /tmp/hotspot_ip_map.txt ] && { $BB grep -v "^$MAC " /tmp/hotspot_ip_map.txt > /tmp/rm_i.tmp;           $BB mv /tmp/rm_i.tmp /tmp/hotspot_ip_map.txt; }
    [ -f "$COIN_BANK_FILE" ]       && { $BB grep -v "^$MAC " "$COIN_BANK_FILE"       > /tmp/rm_b.tmp 2>/dev/null; $BB mv /tmp/rm_b.tmp "$COIN_BANK_FILE"; }
    [ -f "$AUTO_PAUSED_FILE" ]     && { $BB grep -vx "$MAC" "$AUTO_PAUSED_FILE"      > /tmp/rm_ap.tmp 2>/dev/null; $BB mv /tmp/rm_ap.tmp "$AUTO_PAUSED_FILE"; }
    rv_clear "$MAC"

    ok_json "{\"ok\":true,\"mac\":\"$MAC\"}"
fi

# ================================================================
# GET ?action=users_export
# Streams the raw persistent users.txt database back as plain text so
# the admin can save it as a backup or move it to another box. Same
# row format action=users_import reads back in.
# ================================================================
if qs_has "action=users_export"; then
    _lock
    EXPORT_DATA=$($BB cat "$USERS_FILE" 2>/dev/null)
    _unlock
    printf "Status: 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n"
    printf '%s\n' "$EXPORT_DATA"
    exit 0
fi

# ================================================================
# POST ?action=users_import   body: mode=overwrite|merge & data=<users.txt text>
# overwrite: wipes every current user (active sessions get kicked and
#            their firewall rule dropped first) and replaces the whole
#            database with the imported rows.
# merge:     keeps every current user; a MAC present in BOTH the current
#            database and the imported file is overwritten with the
#            imported file's value, everything else is left untouched.
# Every imported row lands as "paused" regardless of its original
# status - import only ever seeds a balance, it never opens a firewall
# rule on its own. A device is promoted back to active the normal way,
# through the captive portal's own login/resume flow, exactly like any
# other paused row.
# ================================================================
if qs_has "action=users_import"; then
    ! type _flash_room >/dev/null 2>&1 || _flash_room || err_json "flash_full"
    read_body

    fget() {
        printf '%s' "$POST_DATA" \
            | $BB tr '&' '\n' \
            | $BB grep "^$1=" \
            | $BB sed 's/^[^=]*=//' \
            | urldecode \
            | head -1
    }

    MODE=$(fget mode | $BB tr -cd 'a-z')
    case "$MODE" in overwrite|merge) ;; *) err_json "bad_mode" ;; esac

    # data may be many lines - unlike fget's single-value fields this one
    # must NOT be truncated to the first line, so it's pulled out by hand.
    RAW=$(printf '%s' "$POST_DATA" | $BB tr '&' '\n' | $BB grep "^data=" | $BB sed 's/^data=//' | urldecode)
    # empty_ok=1: "Overwrite all" with a full export in which nobody has this kind of balance
    EMPTY_OK=0; [ "$MODE" = "overwrite" ] && [ "$(fget empty_ok)" = "1" ] && EMPTY_OK=1
    [ -z "$RAW" ] && [ "$EMPTY_OK" = "0" ] && err_json "no_data"

    # Sanitize: keep only well-formed "mac ... remaining total ..." rows,
    # normalize the MAC to lowercase, dedup by MAC (last occurrence in the
    # uploaded file wins). Nothing past this point reads the raw upload -
    # only this filtered, validated set ever reaches users.txt.
    IMPORT_TMP=$(mktemp /tmp/users_import.XXXXXX)
    TOTAL_LINES=$(printf '%s\n' "$RAW" | $BB tr -d '\r' | $BB grep -c '[^[:space:]]')
    printf '%s\n' "$RAW" | $BB tr -d '\r' | $BB awk '
        {
            mac = tolower($1)
            if (mac !~ /^[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]$/) next
            rem = $3; tot = $4
            if (rem !~ /^[0-9]+$/ || rem+0 <= 0 || rem+0 > 999999999) next      # more than 31 years does not fit the shell
            if (tot !~ /^[0-9]+$/ || tot+0 <= 0 || tot+0 > 999999999) tot = rem
            val[mac] = sprintf("%s %d %d", mac, rem, tot)
        }
        END { for (m in val) print val[m] }
    ' > "$IMPORT_TMP"

    IMPORTED_COUNT=$($BB grep -c '.' "$IMPORT_TMP" 2>/dev/null); [ -z "$IMPORTED_COUNT" ] && IMPORTED_COUNT=0
    if [ "$IMPORTED_COUNT" -eq 0 ] && [ "$EMPTY_OK" = "0" ]; then
        rm -f "$IMPORT_TMP"
        err_json "no_valid_rows"
    fi
    SKIPPED_COUNT=$(( TOTAL_LINES - IMPORTED_COUNT )); [ "$SKIPPED_COUNT" -lt 0 ] && SKIPPED_COUNT=0

    _lock
    mkdir -p "$HDATA"; touch "$USERS_FILE"; touch "$SESSION_DATA"

    if [ "$MODE" = "overwrite" ]; then
        # Full reset: nothing from the current database survives, so revoke
        # every currently-active MAC's firewall rule and clear RAM state
        # before the persistent file is replaced wholesale below.
        while read -r mac expiry total; do
            [ -n "$mac" ] || continue
            iptables -t nat    -D HOTSPOT     -m mac --mac-source "$mac" -j RETURN 2>/dev/null
            iptables -t filter -D HOTSPOT_FWD -m mac --mac-source "$mac" -j ACCEPT 2>/dev/null
        done < "$SESSION_DATA"
        : > "$SESSION_DATA"
        BASE_SRC="/dev/null"
    else
        # Merge: any imported MAC that's currently active gets pulled out of
        # RAM and its rule revoked first, so a live active-in-RAM record
        # never sits alongside the freshly-imported paused row for the same
        # MAC once the database is rewritten below.
        while read -r mac expiry total; do
            [ -n "$mac" ] || continue
            if $BB grep -q "^$mac " "$IMPORT_TMP"; then
                iptables -t nat    -D HOTSPOT     -m mac --mac-source "$mac" -j RETURN 2>/dev/null
                iptables -t filter -D HOTSPOT_FWD -m mac --mac-source "$mac" -j ACCEPT 2>/dev/null
            fi
        done < "$SESSION_DATA"
        $BB awk -v importf="$IMPORT_TMP" '
            BEGIN { while ((getline line < importf) > 0) { split(line, a, " "); skip[a[1]] = 1 } }
            { if (!($1 in skip)) print }
        ' "$SESSION_DATA" > /tmp/ui_s.tmp && $BB mv /tmp/ui_s.tmp "$SESSION_DATA"
        BASE_SRC="$USERS_FILE"
    fi

    # Existing rows not being overwritten (empty set in overwrite mode),
    # followed by every imported row - written in as paused with the time
    # column recomputed fresh.
    {
        if [ "$BASE_SRC" != "/dev/null" ] && [ -f "$BASE_SRC" ]; then
            $BB awk -v importf="$IMPORT_TMP" '
                BEGIN { while ((getline line < importf) > 0) { split(line, a, " "); skip[a[1]] = 1 } }
                { if (!($1 in skip)) print }
            ' "$BASE_SRC"
        fi
        while read -r mac rem tot; do
            [ -n "$mac" ] || continue
            echo "$mac paused $rem $tot $(_fmt_secs "$rem")"
        done < "$IMPORT_TMP"
    } > "${USERS_FILE}.tmp"
    _users_file_commit
    # The balance is a new one: the part of the old one that expires went with it (it took time away from the imported balance)
    if [ "$MODE" = "overwrite" ]; then
        $BB awk '{ print $1 }' "$RV_LIVE_FILE" "$RV_FROZEN_FILE" 2>/dev/null | while read -r mac; do rv_clear "$mac"; done
    else
        while read -r mac rem tot; do [ -n "$mac" ] && rv_clear "$mac"; done < "$IMPORT_TMP"
    fi
    # Imported rows are admin-supplied, never system-auto-paused — strip any
    # of these MACs out of the auto-pause marker so a stale entry from
    # before the import can't make AUTO_RESUME_ENABLED fire on them.
    if [ -f "$AUTO_PAUSED_FILE" ]; then
        $BB awk -v importf="$IMPORT_TMP" '
            BEGIN { while ((getline line < importf) > 0) { split(line, a, " "); skip[a[1]] = 1 } }
            { if (!($1 in skip)) print }
        ' "$AUTO_PAUSED_FILE" > /tmp/ui_ap.tmp 2>/dev/null && $BB mv /tmp/ui_ap.tmp "$AUTO_PAUSED_FILE"
    fi
    rm -f "$IMPORT_TMP"
    _unlock

    ok_json "{\"ok\":true,\"mode\":\"$MODE\",\"imported\":$IMPORTED_COUNT,\"skipped\":$SKIPPED_COUNT}"
fi

# ================================================================
# GET ?action=data_export
# The raw data balances (DATA_FILE: "MAC REMAIN TOTAL LASTMODE", one row per MAC)
# as plain text, for a backup or a move to another box. A missing file is an
# empty reply. Read-only and lock-free, like every list view: every writer
# replaces the whole file with a mv. Note a running customer's REMAIN here is
# the last flushed value (up to one flush interval old, spec 1.2 rule 4).
# ================================================================
if qs_has "action=data_export"; then
    printf "Status: 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n"
    [ -f "${DATA_FILE:-$HDATA/data_balances.txt}" ] && $BB cat "${DATA_FILE:-$HDATA/data_balances.txt}" 2>/dev/null
    exit 0
fi

# ================================================================
# POST ?action=data_import   body: mode=overwrite|merge & data=<data_balances.txt text>
# The data twin of users_import. Only well-formed rows are kept (a MAC, a
# REMAIN > 0, a TOTAL that is not below it, a LASTMODE of time or data, else
# data); last row per MAC wins; every row lands PAUSED. overwrite first pauses
# every running data session (data_pause_all) and replaces the whole file;
# merge pauses only the imported MACs that are running and replaces just
# those rows. The imported balance replaces the old one, so the old expiring
# bucket of those MACs is dropped (rvd_clear). Needs datalib.sh; without it the
# answer is data_unavailable and nothing is touched.
# ================================================================
if qs_has "action=data_import"; then
    ! type _flash_room >/dev/null 2>&1 || _flash_room || err_json "flash_full"
    read_body

    fget() {
        printf '%s' "$POST_DATA" \
            | $BB tr '&' '\n' \
            | $BB grep "^$1=" \
            | $BB sed 's/^[^=]*=//' \
            | urldecode \
            | head -1
    }

    MODE=$(fget mode | $BB tr -cd 'a-z')
    case "$MODE" in overwrite|merge) ;; *) err_json "bad_mode" ;; esac

    # data may be many lines: pulled out by hand, not through fget (first line only).
    RAW=$(printf '%s' "$POST_DATA" | $BB tr '&' '\n' | $BB grep "^data=" | $BB sed 's/^data=//' | urldecode)
    # empty_ok=1: "Overwrite all" with a full export in which nobody has this kind of balance
    EMPTY_OK=0; [ "$MODE" = "overwrite" ] && [ "$(fget empty_ok)" = "1" ] && EMPTY_OK=1
    [ -z "$RAW" ] && [ "$EMPTY_OK" = "0" ] && err_json "no_data"

    for _f in data_lock data_unlock _data_file_commit data_pause_all data_pause_mac; do
        type "$_f" >/dev/null 2>&1 || err_json "data_unavailable"
    done

    IMPORT_TMP=$(mktemp /tmp/data_import.XXXXXX)
    TOTAL_LINES=$(printf '%s\n' "$RAW" | $BB tr -d '\r' | $BB grep -c '[^[:space:]]')
    printf '%s\n' "$RAW" | $BB tr -d '\r' | $BB awk '
        {
            mac = tolower($1)
            if (mac !~ /^[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]$/) next
            rem = $2; tot = $3; lm = $4
            if (rem !~ /^[0-9]+$/ || length(rem) > 15) next
            sub(/^0+/, "", rem); if (rem == "") next
            if (tot !~ /^[0-9]+$/ || length(tot) > 15) tot = rem
            else { sub(/^0+/, "", tot); if (tot == "" || tot + 0 < rem + 0) tot = rem }
            if (lm != "time" && lm != "data") lm = "data"
            val[mac] = mac " " rem " " tot " " lm
        }
        END { for (m in val) print val[m] }
    ' > "$IMPORT_TMP"

    IMPORTED_COUNT=$($BB grep -c '.' "$IMPORT_TMP" 2>/dev/null); [ -z "$IMPORTED_COUNT" ] && IMPORTED_COUNT=0
    if [ "$IMPORTED_COUNT" -eq 0 ] && [ "$EMPTY_OK" = "0" ]; then
        rm -f "$IMPORT_TMP"
        err_json "no_valid_rows"
    fi
    SKIPPED_COUNT=$(( TOTAL_LINES - IMPORTED_COUNT )); [ "$SKIPPED_COUNT" -lt 0 ] && SKIPPED_COUNT=0

    DF="${DATA_FILE:-$HDATA/data_balances.txt}"
    # Refuse the whole import (touch nothing) if the existing file cannot be read.
    if [ -f "$DF" ] && ! $BB cat "$DF" >/dev/null 2>&1; then
        rm -f "$IMPORT_TMP"
        logger -t lmehspt "data_balances.txt: refused import after read error - kept existing file" 2>/dev/null
        err_json "read_error"
    fi

    # _lock for the mode changes, then DATA_LOCK for the file (order _lock, DATA_LOCK).
    _lock
    mkdir -p "$HDATA"
    DROP_TMP=$(mktemp /tmp/data_import_drop.XXXXXX)
    $BB awk '{ print $1 }' "$IMPORT_TMP" > "$DROP_TMP"
    # The pause functions can FAIL (datalib.sh: data_pause_all returns 1 when it cannot take DATA_LOCK
    # and then cut nothing; data_pause_mac returns 1 and removes nothing). Writing DATA_FILE while a
    # session still runs would split its live row from its balance, so a failed pause stops the whole
    # import before anything is written.
    _DI_FAIL=""
    if [ "$MODE" = "overwrite" ]; then
        [ -f "$DF" ] && $BB awk '{ print $1 }' "$DF" >> "$DROP_TMP"
        data_pause_all || _DI_FAIL=1
    else
        while read -r _dmac _; do
            [ -n "$_dmac" ] || continue
            [ -f "${DATA_ACTIVE_FILE:-/tmp/data_active.txt}" ] && $BB grep -q "^$_dmac " "${DATA_ACTIVE_FILE:-/tmp/data_active.txt}" || continue
            data_pause_mac "$_dmac" || { _DI_FAIL=1; break; }
        done < "$IMPORT_TMP"
    fi
    if [ -n "$_DI_FAIL" ]; then
        rm -f "$IMPORT_TMP" "$DROP_TMP"
        _unlock
        err_json "try_again"
    fi

    data_lock
    {
        if [ "$MODE" = "merge" ] && [ -f "$DF" ]; then
            $BB awk -v importf="$IMPORT_TMP" '
                BEGIN { while ((getline line < importf) > 0) { split(line, a, " "); skip[a[1]] = 1 } }
                { if (!($1 in skip)) print }
            ' "$DF"
        fi
        $BB cat "$IMPORT_TMP"
    } > "${DF}.tmp"
    _data_file_commit
    # The old expiring buckets belonged to the balances just replaced.
    while read -r _dmac; do
        [ -n "$_dmac" ] && rvd_clear "$_dmac"
    done < "$DROP_TMP"
    data_unlock
    rm -f "$IMPORT_TMP" "$DROP_TMP"
    _unlock

    ok_json "{\"ok\":true,\"mode\":\"$MODE\",\"imported\":$IMPORTED_COUNT,\"skipped\":$SKIPPED_COUNT}"
fi

# ================================================================
# GET  ?action=coins_export
# POST ?action=coins_import   body: mode=overwrite|merge & data=<coin_bank.txt text>
# The saved coins ("MAC PESOS", one row per MAC): too few for a rate, kept for the customer's next coins. Same rules as
# users_import: only well-formed rows, the last row of a MAC wins, merge replaces the rows of the imported MACs only.
# ================================================================
if qs_has "action=coins_export"; then
    printf "Status: 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n"
    [ -f "$COIN_BANK_FILE" ] && $BB cat "$COIN_BANK_FILE" 2>/dev/null
    exit 0
fi

if qs_has "action=coins_import"; then
    ! type _flash_room >/dev/null 2>&1 || _flash_room || err_json "flash_full"
    read_body
    _ci() { printf '%s' "$POST_DATA" | $BB tr '&' '\n' | $BB grep "^$1=" | $BB sed 's/^[^=]*=//' | urldecode; }
    MODE=$(_ci mode | $BB tr -cd 'a-z')
    case "$MODE" in overwrite|merge) ;; *) err_json "bad_mode" ;; esac
    EMPTY_OK=0; [ "$MODE" = "overwrite" ] && [ "$(_ci empty_ok)" = "1" ] && EMPTY_OK=1
    RAW=$(_ci data)
    [ -z "$RAW" ] && [ "$EMPTY_OK" = "0" ] && err_json "no_data"

    IMPORT_TMP=$(mktemp /tmp/coins_import.XXXXXX)
    TOTAL_LINES=$(printf '%s\n' "$RAW" | $BB tr -d '\r' | $BB grep -c '[^[:space:]]')
    printf '%s\n' "$RAW" | $BB tr -d '\r' | $BB awk '
        {
            mac = tolower($1)
            if (mac !~ /^[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]$/) next
            if ($2 !~ /^[0-9]+$/ || length($2) > 7 || $2 + 0 < 1) next
            val[mac] = mac " " ($2 + 0)
        }
        END { for (m in val) print val[m] }
    ' > "$IMPORT_TMP"
    IMPORTED_COUNT=$($BB grep -c '.' "$IMPORT_TMP" 2>/dev/null); [ -z "$IMPORTED_COUNT" ] && IMPORTED_COUNT=0
    if [ "$IMPORTED_COUNT" -eq 0 ] && [ "$EMPTY_OK" = "0" ]; then
        rm -f "$IMPORT_TMP"
        err_json "no_valid_rows"
    fi
    SKIPPED_COUNT=$(( TOTAL_LINES - IMPORTED_COUNT )); [ "$SKIPPED_COUNT" -lt 0 ] && SKIPPED_COUNT=0

    # The same lock that coin.sh and coin_result.sh hold while they change this file
    _lock
    mkdir -p "$HDATA"; _CI_OK=1
    if [ "$MODE" = "merge" ] && [ -f "$COIN_BANK_FILE" ]; then
        $BB awk -v importf="$IMPORT_TMP" '
            BEGIN { while ((getline line < importf) > 0) { split(line, a, " "); skip[a[1]] = 1 } }
            { if (!($1 in skip)) print }
        ' "$COIN_BANK_FILE" > "${COIN_BANK_FILE}.tmp" 2>/dev/null || _CI_OK=0
    else
        : > "${COIN_BANK_FILE}.tmp" || _CI_OK=0
    fi
    [ "$_CI_OK" = "1" ] && { $BB cat "$IMPORT_TMP" >> "${COIN_BANK_FILE}.tmp" || _CI_OK=0; }
    if [ "$_CI_OK" = "1" ] && $BB mv "${COIN_BANK_FILE}.tmp" "$COIN_BANK_FILE"; then
        $BB chmod 600 "$COIN_BANK_FILE" 2>/dev/null; busybox sync 2>/dev/null
    else
        _CI_OK=0; rm -f "${COIN_BANK_FILE}.tmp"
    fi
    rm -f "$IMPORT_TMP"
    _unlock
    [ "$_CI_OK" = "1" ] || err_json "write_failed"
    ok_json "{\"ok\":true,\"mode\":\"$MODE\",\"imported\":$IMPORTED_COUNT,\"skipped\":$SKIPPED_COUNT}"
fi

# ================================================================
# GET ?action=whitelist_get
# ================================================================
if qs_has "action=whitelist_get"; then
    OUT="["; SEP=""
    if [ -f "$WHITELIST_FILE" ]; then
        while read -r entry; do
            case "$entry" in \#*|"") continue ;; esac
            OUT="${OUT}${SEP}\"$entry\""
            SEP=","
        done < "$WHITELIST_FILE"
    fi
    ok_json "{\"ok\":true,\"list\":${OUT}]}"
fi

# wl_rules MAC 1|0 - the whitelist's own pair of firewall rules: there while the MAC is on the list (1), gone when it is not (0). They name the hotspot's
# bridge (setup_whitelist in lmehspt.sh), so a session that ends never takes them. Call it with _lock held.
wl_rules() {
    local _wm=$1 _ww=$2 _wr _i _br
    _br="${HOTSPOT_BR:-$(read_lmehspt_var HOTSPOT_BR)}"; _br="${_br:-br1}"
    for _wr in "nat HOTSPOT RETURN" "filter HOTSPOT_FWD ACCEPT"; do
        set -- $_wr
        _i=0; while [ "$_i" -lt 50 ] && iptables -t "$1" -D "$2" -i "$_br" -m mac --mac-source "$_wm" -j "$3" 2>/dev/null; do _i=$(( _i + 1 )); done
        [ "$_ww" != 1 ] || iptables -t "$1" -I "$2" 1 -i "$_br" -m mac --mac-source "$_wm" -j "$3" 2>/dev/null
        # Rules without the bridge belong to a paid session. With none running they are left over, and would keep the device online
        $BB grep -qi "^$_wm " "$SESSION_DATA" 2>/dev/null && continue
        _i=0; while [ "$_i" -lt 50 ] && iptables -t "$1" -D "$2" -m mac --mac-source "$_wm" -j "$3" 2>/dev/null; do _i=$(( _i + 1 )); done
    done
}

# ================================================================
# POST ?action=whitelist_add  body: mac=aabbccddeeff
# ================================================================
if qs_has "action=whitelist_add"; then
    read_body
    MAC=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*mac=\([^&]*\).*/\1/p' | urldecode | $BB tr 'A-Z' 'a-z' | $BB tr -cd 'a-f0-9')
    [ -z "$MAC" ] && err_json "missing_mac"
    [ "${#MAC}" -eq 12 ] || err_json "invalid_mac"
    # A MAC that is running data has a DATA_ACTIVE_FILE row. A whitelist rule identical to its
    # session rule would make an iptables -D remove the SESSION's ACCEPT rule and its byte counter
    # (spec 2.6, E finding 3), so refuse: the admin kicks the client first.
    if [ -f "${DATA_ACTIVE_FILE:-/tmp/data_active.txt}" ]; then
        _WL_COLON=$(printf '%s' "$MAC" | $BB sed 's/\(..\)\(..\)\(..\)\(..\)\(..\)\(..\)/\1:\2:\3:\4:\5:\6/')
        $BB grep -q "^$_WL_COLON " "${DATA_ACTIVE_FILE:-/tmp/data_active.txt}" 2>/dev/null && err_json "session_active"
    fi
    # One at a time: a double click sends two requests
    _lock
    mkdir -p "$HDATA"; touch "$WHITELIST_FILE"
    WL_NEW=false
    $BB grep -qi "^${MAC}$" "$WHITELIST_FILE" || { WL_NEW=true; echo "$MAC" >> "$WHITELIST_FILE"; }
    RAW_MAC=$(printf '%s' "$MAC" | $BB sed 's/\(..\)\(..\)\(..\)\(..\)\(..\)\(..\)/\1:\2:\3:\4:\5:\6/')
    wl_rules "$RAW_MAC" 1
    _unlock
    ok_json "{\"ok\":true,\"mac\":\"$MAC\",\"new\":$WL_NEW}"
fi

# ================================================================
# POST ?action=whitelist_del  body: mac=aabbccddeeff
# ================================================================
if qs_has "action=whitelist_del"; then
    read_body
    MAC=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*mac=\([^&]*\).*/\1/p' | urldecode | $BB tr 'A-Z' 'a-z' | $BB tr -cd 'a-f0-9')
    [ -z "$MAC" ] && err_json "missing_mac"
    [ "${#MAC}" -eq 12 ] || err_json "invalid_mac"
    # A MAC that is running data has a DATA_ACTIVE_FILE row. A whitelist rule identical to its
    # session rule would make an iptables -D remove the SESSION's ACCEPT rule and its byte counter
    # (spec 2.6, E finding 3), so refuse: the admin kicks the client first.
    if [ -f "${DATA_ACTIVE_FILE:-/tmp/data_active.txt}" ]; then
        _WL_COLON=$(printf '%s' "$MAC" | $BB sed 's/\(..\)\(..\)\(..\)\(..\)\(..\)\(..\)/\1:\2:\3:\4:\5:\6/')
        $BB grep -q "^$_WL_COLON " "${DATA_ACTIVE_FILE:-/tmp/data_active.txt}" 2>/dev/null && err_json "session_active"
    fi
    _lock
    if [ -f "$WHITELIST_FILE" ]; then
        WL_RC=0
        $BB grep -iv "^${MAC}$" "$WHITELIST_FILE" > /tmp/wl_del.tmp 2>/dev/null || WL_RC=$?
        if [ "$WL_RC" -gt 1 ]; then
            rm -f /tmp/wl_del.tmp 2>/dev/null
            logger -t lmehspt "whitelist.txt: refused overwrite after read error (rc=$WL_RC) - kept existing file" 2>/dev/null
            _unlock
            err_json "read_error"
        fi
        $BB mv /tmp/wl_del.tmp "$WHITELIST_FILE"
    fi
    RAW_MAC=$(printf '%s' "$MAC" | $BB sed 's/\(..\)\(..\)\(..\)\(..\)\(..\)\(..\)/\1:\2:\3:\4:\5:\6/')
    wl_rules "$RAW_MAC" 0
    _unlock
    ok_json "{\"ok\":true,\"mac\":\"$MAC\"}"
fi

# ================================================================
# GET ?action=vouchers_get
# One voucher_parse_stream pass over the whole file (datalib.sh, spec 6.1): the
# list shows exactly what the portal would accept. Time rows keep today's
# {"code","duration"} shape; a row with a use-by window adds validity_min; data
# rows add type and amount_mb; a row the portal would refuse is listed with
# "bad":"<reason>" so the admin can find and delete it (rows whose code has
# unsafe characters are left out, their code cannot be echoed). "type":"time"
# is added to time rows only when the data feature is visible to the admin
# (a data rate is configured, a data file exists, or the list holds a data row),
# so a time-only install keeps getting today's reply byte for byte. Without
# datalib.sh (a partial update) the old loop below runs unchanged.
# ================================================================
if qs_has "action=vouchers_get"; then
    OUT="["; SEP=""
    if [ -f "$VOUCHER_FILE" ]; then
      if type voucher_parse_stream >/dev/null 2>&1; then
        VOUT=$(voucher_parse_stream < "$VOUCHER_FILE")
        V_VIS=0
        if [ -f "${DATA_FILE:-$HDATA/data_balances.txt}" ] || [ -f "${DATA_ACTIVE_FILE:-/tmp/data_active.txt}" ]; then
            V_VIS=1
        elif printf '%s\n' "$VOUT" | $BB grep -q '^1 [^ ]* data '; then
            V_VIS=1
        else
            load_coin_env
            if [ "${DATA_RATES+x}" = x ]; then V_DR="$DATA_RATES"; else V_DR="$(read_lmehspt_var DATA_RATES)"; fi
            rates_on "$V_DR" && V_VIS=1
        fi
        # fields: 1|0, code, type (or what is wrong), seconds, MB, bytes, window in minutes, epoch of an old release
        OUT="[$(printf '%s\n' "$VOUT" | $BB awk -v vis="$V_VIS" '
            $1 == "1" { j = "{\"code\":\"" $2 "\",\"duration\":" $4
                if (vis == "1") j = j ",\"type\":\"" $3 "\""
                if ($3 == "data") j = j ",\"amount_mb\":" $5
                if ($7 != "0") j = j ",\"validity_min\":" $7
                printf "%s%s}", sep, j; sep = ","; next }
            $1 == "0" && $3 != "code" { printf "%s{\"code\":\"%s\",\"duration\":0,\"bad\":\"%s\"}", sep, $2, $3; sep = "," }')"
      else
        # Voucher format is now just: CODE DURATION (expiry removed).
        # Skip comment/blank lines and any row with a non-numeric duration
        # so the emitted JSON is always valid.
        while read -r code duration _rest; do
            case "$code"     in \#*|"") continue ;; esac
            case "$duration" in *[!0-9]*|"") continue ;; esac
            OUT="${OUT}${SEP}{\"code\":\"$code\",\"duration\":$duration}"
            SEP=","
        done < "$VOUCHER_FILE"
      fi
    fi
    ok_json "{\"ok\":true,\"vouchers\":${OUT}]}"
fi

# ================================================================
# GET ?action=voucher_print_info: what a printed voucher says besides its code
# ================================================================
if qs_has "action=voucher_print_info"; then
    PORTAL_TITLE="lmepisowifi"; [ -f "$HDATA/portal.env" ] && . "$HDATA/portal.env" 2>/dev/null
    _vs=""
    for _vi in $(read_lmehspt_var HOTSPOT_INTERFACES); do
        case "$_vi" in wlan0*) _vt=WLAN_MBSSIB_TBL ;; wlan1*) _vt=WLAN1_MBSSIB_TBL ;; *) continue ;; esac
        case "$_vi" in *-vap[0-3]) _vt=$_vt.$((${_vi##*-vap} + 1)) ;; *-*) continue ;; *) _vt=$_vt.0 ;; esac
        _vn=$(mib get "$_vt.ssid" 2>/dev/null | $BB sed -n 's/^[^=]*=[[:space:]]*//p' | $BB head -n 1)
        [ -n "$_vn" ] || continue
        _vn="\"$(esc_json "$_vn")\""; case ",$_vs," in *",$_vn,"*) ;; *) _vs="$_vs${_vs:+,}$_vn" ;; esac
    done
    ok_json "{\"ok\":true,\"title\":\"$(esc_json "$PORTAL_TITLE")\",\"currency\":\"$(esc_json "$(cur_get)")\",\"ssids\":[$_vs]}"
fi

# v_tail: checks what the new voucher(s) give, V_TAIL is the row behind the code. An ANCHORED extractor ("x_amount=" can never be read as "amount=").
_vfield() { printf '%s' "$POST_DATA" | $BB tr '&' '\n' | $BB grep "^$1=" | $BB sed 's/^[^=]*=//' | head -1; }
v_tail() {
    V_TYPE_SET=0; printf '%s' "$POST_DATA" | $BB tr '&' '\n' | $BB grep -q '^type=' && V_TYPE_SET=1
    V_TYPE=$(_vfield type); V_AMT=$(_vfield amount); V_VAL=$(_vfield validity)
    V_KIND="time"
    if [ "$V_TYPE_SET" = "1" ]; then
        case "$V_TYPE" in time) ;; data) V_KIND="data" ;; *) err_json "bad_type" ;; esac
    fi
    if [ "$V_KIND" = "time" ]; then
        [ -z "$DUR" ] && err_json "missing_duration"
        _vd=$(printf '%s' "$DUR" | $BB sed 's/^0*//')
        { [ -z "$_vd" ] || [ "${#_vd}" -gt 9 ]; } && err_json "bad_duration"
    else
        [ -z "$V_AMT" ] && err_json "missing_amount"
        case "$V_AMT" in *[!0-9]*) err_json "bad_amount" ;; esac
        _va=$(printf '%s' "$V_AMT" | $BB sed 's/^0*//')
        { [ -z "$_va" ] || [ "${#_va}" -gt 6 ]; } && err_json "bad_amount"
    fi
    case "$V_VAL" in *[!0-9]*) err_json "bad_validity" ;; esac
    _vv=$(printf '%s' "$V_VAL" | $BB sed 's/^0*//')
    [ "${#_vv}" -gt 6 ] && err_json "bad_validity"
    if [ "$V_KIND" = "data" ]; then V_TAIL="0 type=data amount_mb=$_va"; else V_TAIL="$DUR"; fi
    [ -z "$_vv" ] || V_TAIL="$V_TAIL validity_min=$_vv"
}

# ================================================================
# POST ?action=voucher_add  body: code=XX&duration=3600
#                           or  code=XX&type=data&amount=<MB>[&validity=<minutes>]
# type time (default): "CODE DUR" exactly as before, plus " validity_min=M" when a
# use-by window (minutes after redemption) is given. type data: "CODE 0 type=data
# amount_mb=N[ validity_min=M]" (field 2 is 0 on purpose: an older login.sh reads it
# as seconds). The checks are the parser's own (spec 6.1.1), so an admin can never
# write a row the portal refuses; amount and validity are REJECTED, never reduced
# (1.5 must not become 15). A data voucher is accepted whether or not a data rate
# exists. This action never calls rv_* / rvd_*: redemption applies the numbers.
# ================================================================
if qs_has "action=voucher_add"; then
    read_body
    # Expiry (valid_until) removed. Sanitize CODE to alnum and DUR to digits
    # so they're safe in the grep regex / file write and never break the row.
    CODE=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*code=\([^&]*\).*/\1/p'     | urldecode | $BB tr 'a-z' 'A-Z' | $BB tr -cd 'A-Z0-9')
    DUR=$( printf '%s' "$POST_DATA" | $BB sed -n 's/.*duration=\([^&]*\).*/\1/p' | $BB tr -cd '0-9')
    [ -z "$CODE" ] && err_json "missing_code"
    v_tail; V_ROW="$CODE $V_TAIL"
    mkdir -p "$HDATA"; touch "$VOUCHER_FILE"
    # Locked: login.sh's redemption path takes this same lock before it
    # touches VOUCHER_FILE. Without taking it here too, an admin add landing
    # mid-redemption is a lost-update race - both sides read the pre-change
    # file, so whichever mv() lands second silently reverts the other's
    # change (e.g. resurrecting a code a customer just redeemed).
    # Staged BESIDE the file (flash, like voucher_del and login.sh), not in
    # /tmp: the mv is then a rename, not a copy and a delete (spec 6.3.1, O6-1).
    ! type _flash_room >/dev/null 2>&1 || _flash_room || err_json "flash_full"
    _lock
    VCH_RC=0
    $BB grep -v "^$CODE " "$VOUCHER_FILE" > "${VOUCHER_FILE}.tmp" 2>/dev/null || VCH_RC=$?
    if [ "$VCH_RC" -gt 1 ]; then
        rm -f "${VOUCHER_FILE}.tmp" 2>/dev/null
        logger -t lmehspt "vouchers.txt: refused overwrite after read error (rc=$VCH_RC) - kept existing file" 2>/dev/null
        err_json "read_error"
    fi
    echo "$V_ROW" >> "${VOUCHER_FILE}.tmp"
    $BB mv "${VOUCHER_FILE}.tmp" "$VOUCHER_FILE"
    $BB chmod 600 "$VOUCHER_FILE" 2>/dev/null
    busybox sync 2>/dev/null
    _unlock
    ok_json "{\"ok\":true,\"code\":\"$CODE\"}"
fi

# ================================================================
# POST ?action=voucher_bulk      body: n=50&duration=3600&codes=AAA,BBB   (or type=data&amount=.., and validity=.., as voucher_add)
# POST ?action=vouchers_delete  body: n=50&codes=AAA,BBB
# All or nothing. The page makes the codes, as for one voucher; one that is there already refuses all ("exists"), the page makes new ones then.
# ================================================================
if qs_has "action=voucher_bulk" || qs_has "action=vouchers_delete"; then
    read_body
    if qs_has "action=voucher_bulk"; then
        DUR=$(_vfield duration | $BB tr -cd '0-9'); v_tail
    fi
    VB_N=$(_vfield n); case "$VB_N" in ''|0*|*[!0-9]*|????*) err_json "bad_codes" ;; esac
    [ "$VB_N" -le 500 ] || err_json "bad_codes"
    VB_T=$(mktemp /tmp/vbulk.XXXXXX) || err_json "write_failed"
    # deleting: also codes that somebody wrote into the file by hand, exactly as they are
    VB_D=0; qs_has "action=vouchers_delete" && VB_D=1
    _vfield codes | $BB sed 's/%2[Cc]/,/g' | $BB tr ',' '\n' | $BB awk -v n="$VB_N" -v d="$VB_D" '
        $0 == "" { next }
        d == 0 { $0 = toupper($0) }
        ($0 in h) || (d == 0 ? ($0 !~ /^[A-Z0-9]+$/ || length($0) > 20) : $0 !~ /^[A-Za-z0-9_-]+$/) { bad = 1; exit }
        { h[$0] = 1; print; c++ } END { exit (bad || c != n) ? 1 : 0 }' > "$VB_T" || { rm -f "$VB_T"; err_json "bad_codes"; }
    mkdir -p "$HDATA"; [ -e "$VOUCHER_FILE" ] || : > "$VOUCHER_FILE"
    ! type _flash_room >/dev/null 2>&1 || _flash_room || { rm -f "$VB_T"; err_json "flash_full"; }
    _lock; VB_E=""
    if qs_has "action=vouchers_delete"; then
        VB_K=$($BB awk -v l="$VB_T" 'BEGIN { while ((getline c < l) > 0) h[c] = 1 } $1 in h { k++ } END { print k + 0 }' "$VOUCHER_FILE") || VB_E=read_error
        [ -n "$VB_E" ] || $BB awk -v l="$VB_T" 'BEGIN { while ((getline c < l) > 0) h[c] = 1 } !($1 in h)' "$VOUCHER_FILE" > "${VOUCHER_FILE}.tmp" || VB_E=${VB_E:-write_failed}
        VB_R="\"deleted\":$VB_K"
    else
        $BB awk -v l="$VB_T" -v n="$VB_N" 'BEGIN { while ((getline c < l) > 0) h[c] = 1 } $1 in h { e = 1; exit } /./ { t++ } END { exit e ? 3 : (t + n > 5000) ? 4 : 0 }' "$VOUCHER_FILE"
        case $? in 0) ;; 3) VB_E=exists ;; 4) VB_E=too_many ;; *) VB_E=read_error ;; esac
        [ -n "$VB_E" ] || { $BB awk 1 "$VOUCHER_FILE" && $BB awk -v t="$V_TAIL" '{ print $0 " " t }' "$VB_T"; } > "${VOUCHER_FILE}.tmp" || VB_E=write_failed
        VB_R="\"added\":$VB_N"
    fi
    [ -n "$VB_E" ] || $BB mv "${VOUCHER_FILE}.tmp" "$VOUCHER_FILE" || VB_E=write_failed
    rm -f "$VB_T"
    if [ -n "$VB_E" ]; then rm -f "${VOUCHER_FILE}.tmp"; _unlock; err_json "$VB_E"; fi
    $BB chmod 600 "$VOUCHER_FILE" 2>/dev/null; busybox sync 2>/dev/null
    _unlock
    ok_json "{\"ok\":true,$VB_R}"
fi

# ================================================================
# POST ?action=voucher_del  body: code=XX
# ================================================================
if qs_has "action=voucher_del"; then
    read_body
    CODE=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*code=\([^&]*\).*/\1/p' | urldecode | $BB tr 'a-z' 'A-Z' | $BB tr -cd 'A-Z0-9')
    [ -z "$CODE" ] && err_json "missing_code"
    # Locked: see the identical note in voucher_add above - login.sh's
    # redemption path takes this same lock, so this side needs to as well.
    _lock
    if [ -f "$VOUCHER_FILE" ] && ! _voucher_file_replace_excl "$CODE"; then
        _unlock
        err_json "read_error"
    fi
    _unlock
    ok_json "{\"ok\":true,\"code\":\"$CODE\"}"
fi

# The interface a unit's MAC is connected through right now (wlan1, eth0.2.0,
# ...), or nothing when it can't be told / ifacelib.sh is absent.
_unit_iface() { type mac_iface >/dev/null 2>&1 || return 0; mac_iface "$1" "${HOTSPOT_BR:-br1}"; }
# A unit's admin-defined interface group ("wlan0,wlan1"), nothing when none.
_unit_group() { type nm_ifgroup >/dev/null 2>&1 || return 0; nm_ifgroup "$1"; }

# ================================================================
# GET ?action=nodemcus_get
# Full merged registry (primary + extras) for the NodeMCUs admin page.
# ================================================================
if qs_has "action=nodemcus_get"; then
    load_coin_env
    N1_TITLE="${NODEMCU_1_TITLE:-$(read_lmehspt_var NODEMCU_1_TITLE)}"
    N1_EN="${NODEMCU_1_ENABLED:-$(read_lmehspt_var NODEMCU_1_ENABLED)}"
    N1_IP="${NODEMCU_IP:-$(read_lmehspt_var NODEMCU_IP)}"
    N1_MAC="${NODEMCU_MAC:-$(read_lmehspt_var NODEMCU_MAC)}"
    N1_PORT="${NODEMCU_PORT:-$(read_lmehspt_var NODEMCU_PORT)}"
    N1_PSK="${COIN_PSK:-$(read_lmehspt_var COIN_PSK)}"
    N1_EN_BOOL="true"; [ "${N1_EN:-1}" = "0" ] && N1_EN_BOOL="false"
    [ "$LME_ROLE" != user ] || { user_key "$N1_PSK" hotspot-nodemcus; N1_PSK=$USER_KEY; }

    # Build "id<TAB>{json}" rows for every unit, then emit them in the saved
    # display order (nodemcus_order.txt). The primary (#1) is only included
    # while it is still configured - after a primary delete its IP and MAC are
    # both cleared, and that empty state is the signal that there is no primary
    # any more (so it drops out of the table entirely).
    NM_MAP="/tmp/nm_map.$$"
    : > "$NM_MAP"
    if [ -n "$N1_IP" ] || [ -n "$N1_MAC" ]; then
        printf '1\t{"id":1,"title":"%s","ip":"%s","mac":"%s","port":"%s","psk":"%s","enabled":%s,"primary":true,"iface":"%s","group":"%s"}\n' \
            "$(esc_json "${N1_TITLE:-Coin Slot}")" "$(esc_json "$N1_IP")" "$(esc_json "$N1_MAC")" "$(esc_json "$N1_PORT")" "$(esc_json "$N1_PSK")" "$N1_EN_BOOL" "$(esc_json "$(_unit_iface "$N1_MAC")")" "$(esc_json "$(_unit_group "$N1_MAC")")" >> "$NM_MAP"
    fi

    if [ -f "$NODEMCU_EXTRA_FILE" ]; then
        while IFS='|' read -r nid ntitle nip nmac nport npsk nen; do
            case "$nid" in ''|*[!0-9]*) continue ;; esac
            EN_BOOL="true"; [ "${nen:-1}" = "0" ] && EN_BOOL="false"
            [ "$LME_ROLE" != user ] || { user_key "$npsk" hotspot-nodemcus; npsk=$USER_KEY; }
            printf '%s\t{"id":%s,"title":"%s","ip":"%s","mac":"%s","port":"%s","psk":"%s","enabled":%s,"primary":false,"iface":"%s","group":"%s"}\n' \
                "$nid" "$nid" "$(esc_json "$ntitle")" "$(esc_json "$nip")" "$(esc_json "$nmac")" "$(esc_json "$nport")" "$(esc_json "$npsk")" "$EN_BOOL" "$(esc_json "$(_unit_iface "$nmac")")" "$(esc_json "$(_unit_group "$nmac")")" >> "$NM_MAP"
        done < "$NODEMCU_EXTRA_FILE"
    fi

    OUT=$($BB awk -F'\t' -v orderfile="$NODEMCU_ORDER_FILE" '
        BEGIN{
            n=0;
            while((getline l < orderfile) > 0){ gsub(/[^0-9]/,"",l); if(l!="") ord[n++]=l; }
            close(orderfile);
        }
        { obj[$1]=$2; nat[nn++]=$1; have[$1]=1; }
        END{
            out=""; sep="";
            for(i=0;i<n;i++){ id=ord[i]; if(have[id] && !done[id]){ out=out sep obj[id]; sep=","; done[id]=1; } }
            for(i=0;i<nn;i++){ id=nat[i]; if(!done[id]){ out=out sep obj[id]; sep=","; done[id]=1; } }
            printf "[%s]", out;
        }' "$NM_MAP")
    rm -f "$NM_MAP"
    NMAX=$(_nodemcu_pool_size)
    AIF="${NODEMCU_AUTO_IFACE:-$(read_lmehspt_var NODEMCU_AUTO_IFACE)}"
    AIF_B=false; [ "$AIF" = "1" ] && AIF_B=true
    IFD_B=false; type mac_iface >/dev/null 2>&1 && IFD_B=true
    # Member ports of the hotspot bridge: what an interface group can be made of.
    PORTS_J=""; PORTS_S=""
    if type bridge_ports >/dev/null 2>&1; then
        for _bp in $(bridge_ports "${HOTSPOT_BR:-br1}"); do
            PORTS_J="${PORTS_J}${PORTS_S}\"$(esc_json "$_bp")\""; PORTS_S=","
        done
    fi
    ok_json "{\"ok\":true,\"nodemcus\":${OUT},\"max_nodemcus\":$NMAX,\"auto_iface\":$AIF_B,\"iface_detect\":$IFD_B,\"ports\":[${PORTS_J}]}"
fi

# nm_sync_off ID: a regular user without the Security page puts another device in the place of this unit, or a new one. The router would send
# it the WiFi's password at the next change (WiFi Basic > NodeMCU), so that is switched off until somebody with Security switches it on.
# Sets NM_NOTE for the answer; 1 = could not be written. Without the file wlanbasic.cgi would make one with unit 1 switched on, so unit 1 always gets its line.
nm_sync_off() {
    NM_NOTE=""
    [ "$LME_ROLE" = user ] && ! user_changes wlansecurity || return 0
    local f=/lmepisowifi/www2/data/nodemcu_ifaces.txt t
    [ "$1" = 1 ] || [ -f "$f" ] || return 0
    if [ -f "$f" ] && ! $BB grep -q "^$1|1|" "$f"; then
        [ "$1" = 1 ] && ! $BB grep -q '^1|' "$f" || return 0
    fi
    mkdir -p "${f%/*}"; t=$f.tmp.$$
    { [ ! -f "$f" ] || $BB grep -v "^$1|" "$f"; printf '%s|0|24|0\n' "$1"; } > "$t" 2>/dev/null
    $BB grep -q "^$1|0|" "$t" && $BB mv "$t" "$f" || { rm -f "$t"; return 1; }
    NM_NOTE=",\"wifi_sync_off\":true"
    log_to hotspot notice "NodeMCU #$1 was changed by the regular user: it does not get WiFi changes any more until WiFi Basic > NodeMCU switches that on" 2>/dev/null
    return 0
}

# ================================================================
# POST ?action=nodemcu_auto_set  body: enabled=1|0
# "Pick the coin slot by interface" master switch (coin.sh _node_list_json).
# Persisted the same three-way way as voucher_toggle so it survives a hotspot
# restart / reboot; coin.sh picks it up from coin_config.env on its next call.
# ================================================================
if qs_has "action=nodemcu_auto_set"; then
    read_body
    VAL=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*enabled=\([^&]*\).*/\1/p')
    case "$VAL" in 0|1) ;; *) err_json "bad_value" ;; esac
    save_coin_env_var "NODEMCU_AUTO_IFACE" "$VAL"
    set_lmehspt_var   "NODEMCU_AUTO_IFACE" "$VAL"
    set_globals_var   "NODEMCU_AUTO_IFACE" "$VAL"
    if [ "$VAL" = "1" ]; then ok_json "{\"ok\":true,\"auto_iface\":true}"; fi
    ok_json "{\"ok\":true,\"auto_iface\":false}"
fi

# ================================================================
# POST ?action=nodemcu_ifgroup_set  body: mac=<12 hex>&ifaces=wlan0,wlan1
# A unit's interface group (ifacelib.sh): extra interfaces whose customers are
# offered this unit when "Pick the coin slot by interface" is on - typically the
# 5GHz radio, since a NodeMCU is 2.4GHz only. Keyed by the unit's MAC, so the
# group follows the unit when it is renumbered (primary delete promotes the
# next unit). Empty ifaces clears it. Lines for MACs that are no longer a
# configured unit are dropped on every save.
# ================================================================
if qs_has "action=nodemcu_ifgroup_set"; then
    read_body
    type nm_ifgroup >/dev/null 2>&1 || err_json "unsupported"
    GMAC=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*mac=\([^&]*\).*/\1/p' | urldecode | $BB tr 'A-F' 'a-f' | $BB tr -cd '0-9a-f')
    GRAW=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*ifaces=\([^&]*\).*/\1/p' | urldecode)
    printf '%s' "$GMAC" | $BB grep -qE '^[0-9a-f]{12}$' || err_json "invalid_mac"

    # Names go into a file that coin.sh matches against bridge port names:
    # interface-name characters only, no globbing while splitting.
    GLIST=""; GN=0
    set -f
    for _t in $(printf '%s' "$GRAW" | $BB tr ', ' '\n\n'); do
        [ -n "$_t" ] || continue
        printf '%s' "$_t" | $BB grep -qE '^[A-Za-z0-9._:-]{1,15}$' || { set +f; err_json "invalid_iface"; }
        case ",$GLIST," in *",$_t,"*) continue ;; esac
        GN=$((GN + 1))
        [ "$GN" -le 16 ] || { set +f; err_json "too_many"; }
        GLIST="${GLIST:+$GLIST,}$_t"
    done
    set +f

    load_coin_env
    CFG_MACS=$(printf '%s' "${NODEMCU_MAC:-$(read_lmehspt_var NODEMCU_MAC)}" | $BB tr 'A-F' 'a-f' | $BB tr -cd '0-9a-f')
    if [ -f "$NODEMCU_EXTRA_FILE" ]; then
        CFG_MACS="$CFG_MACS $($BB awk -F'|' '$1 ~ /^[0-9]+$/ {printf " %s", tolower($4)}' "$NODEMCU_EXTRA_FILE")"
    fi
    case " $CFG_MACS " in *" $GMAC "*) ;; *) err_json "not_found" ;; esac

    mkdir -p "$HDATA"
    GTMP="${NM_IFGROUP_FILE}.tmp"
    _lock
    : > "$GTMP" || { _unlock; err_json "write_error"; }
    if [ -f "$NM_IFGROUP_FILE" ]; then
        $BB awk -F'|' -v keep=" $CFG_MACS " -v me="$GMAC" \
            '$1 ~ /^[0-9a-f]{12}$/ && $1 != me && $2 != "" && index(keep, " " $1 " ") > 0 { print }' \
            "$NM_IFGROUP_FILE" > "$GTMP" || { rm -f "$GTMP"; _unlock; err_json "read_error"; }
    fi
    if [ -n "$GLIST" ]; then printf '%s|%s\n' "$GMAC" "$GLIST" >> "$GTMP"; fi
    $BB mv "$GTMP" "$NM_IFGROUP_FILE"
    busybox sync 2>/dev/null
    _unlock
    ok_json "{\"ok\":true,\"group\":\"$GLIST\"}"
fi

# ================================================================
# POST ?action=nodemcu_reorder  body: order=1,3,2
# Persists the display order shared by the NodeMCUs admin table and the
# captive portal's coin-slot picker (coin.sh reads the same file). Any id not
# listed here falls back to its natural position (primary first, then the
# extras file), so a partial list can never drop a unit.
# ================================================================
if qs_has "action=nodemcu_reorder"; then
    read_body
    ORD=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*order=\([^&]*\).*/\1/p' | urldecode)
    mkdir -p "$HDATA"
    printf '%s' "$ORD" | $BB tr ',' '\n' | $BB tr -cd '0-9\n' | $BB grep -v '^$' > "${NODEMCU_ORDER_FILE}.tmp" 2>/dev/null
    $BB mv "${NODEMCU_ORDER_FILE}.tmp" "$NODEMCU_ORDER_FILE" 2>/dev/null
    busybox sync 2>/dev/null
    ok_json "{\"ok\":true}"
fi
# ================================================================
# POST ?action=nodemcu_add  body: title,ip,mac,port,psk,enabled
# Adds an additional coin acceptor unit (#2+). The primary (#1) is managed
# through action=config_set above, not here.
# ================================================================
if qs_has "action=nodemcu_add"; then
    read_body
    NTITLE=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*title=\([^&]*\).*/\1/p' | urldecode | $BB tr -d '|\r\n')
    NMACV=$(printf '%s'  "$POST_DATA" | $BB sed -n 's/.*mac=\([^&]*\).*/\1/p'   | urldecode | $BB tr 'A-F' 'a-f' | $BB tr -cd '0-9a-f')
    NPSKV=$(printf '%s'  "$POST_DATA" | $BB sed -n 's/.*psk=\([^&]*\).*/\1/p'   | urldecode | $BB tr -d '\r\n')
    NENV=$(printf '%s'   "$POST_DATA" | $BB sed -n 's/.*enabled=\([^&]*\).*/\1/p')

    NTITLE=$(env_text_san "$NTITLE"); NTITLE=$(printf '%s' "$NTITLE" | $BB cut -c1-64)
    [ -z "$NTITLE" ] && NTITLE="Coin Slot"
    printf '%s' "$NMACV" | grep -qE '^[0-9a-f]{12}$' || err_json "invalid_mac"
    [ -z "$NPSKV" ]  && err_json "missing_psk"
    # PSK is a shared secret: never silently alter it, refuse unsafe characters
    # instead (they would corrupt/inject into the sourced env files).
    env_val_safe "$NPSKV" && [ "${#NPSKV}" -le 127 ] || err_json "invalid_psk"
    [ "$NENV" = "0" ] && NENV=0 || NENV=1
    NPORTV=8080   # fixed: NodeMCU firmware always listens on 8080
    load_coin_env

    mkdir -p "$HDATA"; touch "$NODEMCU_EXTRA_FILE"

    # Everything that decides identity (duplicate MAC, free IP, next id) is
    # evaluated INSIDE the lock so two concurrent adds can't be handed the same
    # address or id.
    _lock
    if _nodemcu_mac_in_use "$NMACV" 0; then
        _unlock
        err_json "mac_in_use"
    fi
    # IP is auto-assigned from the pool below the DHCP start; adding is refused
    # once every usable address is taken (that cap IS the NodeMCU limit).
    NIPV=$(_next_free_nodemcu_ip)
    if [ -z "$NIPV" ]; then
        _unlock
        err_json "pool_full"
    fi
    NEXT_ID=$(_nodemcu_next_id)
    nm_sync_off "$NEXT_ID" || { _unlock; err_json "write_error"; }

    printf '%s|%s|%s|%s|%s|%s|%s\n' "$NEXT_ID" "$NTITLE" "$NIPV" "$NMACV" "$NPORTV" "$NPSKV" "$NENV" >> "$NODEMCU_EXTRA_FILE"
    busybox sync 2>/dev/null
    _unlock

    # Apply immediately: static DHCP lease + FORWARD isolation for the new
    # unit — same live-apply "source lmehspt.sh --lib" pattern config_set
    # already uses above for the primary node's IP/MAC changes.
    LMEHSPT_LIB_ONLY=1
    . /lmepisowifi/lmehspt.sh --lib
    [ -f /tmp/hotspot_dhcp.pid ] && kill -9 "$(cat /tmp/hotspot_dhcp.pid)" 2>/dev/null
    # This unit's MAC almost always already holds a DYNAMIC lease from before
    # it was registered here — seeing it associate with SOME address is
    # usually how its MAC got noticed in the first place. busybox udhcpd
    # keeps re-issuing whatever a MAC's existing leases-file entry says
    # regardless of the static_lease line we just added, so wipe the lease
    # DB before restarting: same fix apply_portal_ip_change relies on for
    # subnet changes.
    rm -f /tmp/udhcpd.leases
    start_dhcp
    apply_extra_nodemcu_fw
    # Flush any stale kernel ARP entry for the pool IP we just assigned —
    # _next_free_nodemcu_ip() hands out the lowest free address in the pool,
    # which may well have belonged to some OTHER device before (a removed
    # NodeMCU, or a customer's dynamic lease before this address fell inside
    # the reserved range). Without this, coin_result.sh's Guard 2 (ARP-based
    # MAC verification) keeps matching the OLD MAC still cached for this IP
    # and rejects every coin POST from the brand-new unit with "MAC
    # mismatch" until the cache entry ages out on its own — which in
    # practice meant "reboot the router" to get a newly-added NodeMCU
    # working. Same fix nodemcu_edit/config_set already apply on their own
    # IP changes just below.
    ip neigh del "$NIPV" dev "$HOTSPOT_BR" 2>/dev/null
    $BB arp -d "$NIPV" 2>/dev/null
    # Force this unit to drop its current association so it re-DHCPs right
    # away instead of sitting on its old address until its own lease/renewal
    # timer happens to fire. Only this MAC is kicked — other connected
    # customers on wlan1 are untouched.
    kick_sta_mac "$NMACV"
    ping -c 1 -W 1 "$NIPV" >/dev/null 2>&1

    ok_json "{\"ok\":true,\"id\":$NEXT_ID$NM_NOTE}"
fi

# ================================================================
# POST ?action=nodemcu_edit  body: id,title,ip,mac,port,psk,enabled
# ================================================================
if qs_has "action=nodemcu_edit"; then
    read_body
    NID=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*id=\([^&]*\).*/\1/p' | $BB tr -cd '0-9')
    [ -z "$NID" ] && err_json "missing_id"

    NTITLE=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*title=\([^&]*\).*/\1/p' | urldecode | $BB tr -d '|\r\n')
    NMACV=$(printf '%s'  "$POST_DATA" | $BB sed -n 's/.*mac=\([^&]*\).*/\1/p'   | urldecode | $BB tr 'A-F' 'a-f' | $BB tr -cd '0-9a-f')
    NPSKV=$(printf '%s'  "$POST_DATA" | $BB sed -n 's/.*psk=\([^&]*\).*/\1/p'   | urldecode | $BB tr -d '\r\n')
    NENV=$(printf '%s'   "$POST_DATA" | $BB sed -n 's/.*enabled=\([^&]*\).*/\1/p')

    NTITLE=$(env_text_san "$NTITLE"); NTITLE=$(printf '%s' "$NTITLE" | $BB cut -c1-64)
    # a regular user sees stars instead of the key: when they come back, the key stays
    if [ "$LME_ROLE" = user ] && [ "$NPSKV" = "********" ]; then _nodemcu_conn "$NID"; NPSKV=$CPSK; fi
    printf '%s' "$NMACV" | grep -qE '^[0-9a-f]{12}$' || err_json "invalid_mac"
    [ -z "$NPSKV" ]  && err_json "missing_psk"
    env_val_safe "$NPSKV" && [ "${#NPSKV}" -le 127 ] || err_json "invalid_psk"
    [ "$NENV" = "0" ] && NENV=0 || NENV=1
    NPORTV=8080   # fixed: NodeMCU firmware always listens on 8080
    load_coin_env

    # The IP is auto-assigned (from the DHCP pool at add time) and is NOT
    # user-editable, so an edit keeps whatever IP the unit already holds.
    NM_NOTE=""

    # ---- Primary (#1): config vars, not the extras file ----
    if [ "$NID" = "1" ]; then
        [ -z "$NTITLE" ] && NTITLE="Coin Slot"
        OLD_NIP=$(read_lmehspt_var NODEMCU_IP)
        OLD_NMC=$(read_lmehspt_var NODEMCU_MAC)
        OLD_NEN=$(read_lmehspt_var NODEMCU_1_ENABLED)
        if [ "$NMACV" != "$OLD_NMC" ] && _nodemcu_mac_in_use "$NMACV" 1; then
            err_json "mac_in_use"
        fi
        [ "$NMACV" = "$OLD_NMC" ] || nm_sync_off 1 || err_json "write_error"

        # The unit keeps its address. It has none when the hotspot never started with it, or (up to 1.6.8 / 1.6.4) when a shipped entry was
        # edited before the first start: then it gets the lowest free one. Always written, or the next start finds no address for it.
        NIPV="${NODEMCU_IP:-$OLD_NIP}"
        if [ -n "$NIPV" ] && [ -z "$NODEMCU_IP" ] && _nodemcu_ip_in_use "$NIPV" 1; then NIPV=""; fi
        if [ -z "$NIPV" ]; then
            NIPV=$(_next_free_nodemcu_ip)
            [ -n "$NIPV" ] || err_json "pool_full"
        fi
        for _kv in "NODEMCU_IP=$NIPV" "NODEMCU_MAC=$NMACV" "NODEMCU_PORT=$NPORTV" "NODEMCU_1_TITLE=$NTITLE" "NODEMCU_1_ENABLED=$NENV" "COIN_PSK=$NPSKV"; do
            _k=${_kv%%=*}; _v=${_kv#*=}
            save_coin_env_var "$_k" "$_v"
            set_lmehspt_var  "$_k" "$_v"
            set_globals_var  "$_k" "$_v"
        done

        NEW_NMC=$(read_lmehspt_var NODEMCU_MAC)
        NEW_NEN=$(read_lmehspt_var NODEMCU_1_ENABLED)
        if [ "$OLD_NMC" != "$NEW_NMC" ] || [ "${OLD_NEN:-1}" != "${NEW_NEN:-1}" ] || [ "$NIPV" != "$NODEMCU_IP" ]; then
            [ -f /tmp/hotspot_dhcp.pid ] && kill -9 "$(cat /tmp/hotspot_dhcp.pid)" 2>/dev/null
            load_coin_env
            LMEHSPT_LIB_ONLY=1
            . /lmepisowifi/lmehspt.sh --lib
            rm -f /tmp/udhcpd.leases
            start_dhcp
            ip neigh del "$NIPV" dev "$HOTSPOT_BR" 2>/dev/null
            $BB arp -d "$NIPV" 2>/dev/null
            kick_sta_mac "$NEW_NMC"
            ping -c 1 -W 1 "$NIPV" >/dev/null 2>&1
        fi
        touch /tmp/hotspot_qos_reload
        ok_json "{\"ok\":true$NM_NOTE}"
    fi

    # ---- Additional units (#2+): rows in NODEMCU_EXTRA_FILE ----
    [ -z "$NTITLE" ] && NTITLE="Coin Slot $NID"
    [ -f "$NODEMCU_EXTRA_FILE" ] && $BB grep -q "^${NID}|" "$NODEMCU_EXTRA_FILE" || err_json "not_found"

    _lock
    OLD_ROW=$($BB grep "^${NID}|" "$NODEMCU_EXTRA_FILE" | head -1)
    OLD_IPV=$(printf '%s' "$OLD_ROW" | awk -F'|' '{print $3}')
    OLD_MACV=$(printf '%s' "$OLD_ROW" | awk -F'|' '{print $4}')
    NIPV="$OLD_IPV"   # keep the unit's existing (auto-assigned) IP
    # Only police the MAC when it is being CHANGED, so an install that already
    # has a duplicate can still edit title/PSK on those units.
    if [ "$OLD_MACV" != "$NMACV" ] && _nodemcu_mac_in_use "$NMACV" "$NID"; then
        _unlock
        err_json "mac_in_use"
    fi

    [ "$OLD_MACV" = "$NMACV" ] || nm_sync_off "$NID" || { _unlock; err_json "write_error"; }

    # Temp file lives NEXT TO the target (same filesystem) so the mv is an
    # atomic rename; /tmp -> flash is copy+unlink and a power cut mid-copy
    # could truncate the file and lose every unit's PSK.
    NM_RC=0
    $BB grep -v "^${NID}|" "$NODEMCU_EXTRA_FILE" > "${NODEMCU_EXTRA_FILE}.tmp" 2>/dev/null || NM_RC=$?
    if [ "$NM_RC" -gt 1 ]; then
        rm -f "${NODEMCU_EXTRA_FILE}.tmp" 2>/dev/null
        _unlock
        err_json "read_error"
    fi
    printf '%s|%s|%s|%s|%s|%s|%s\n' "$NID" "$NTITLE" "$NIPV" "$NMACV" "$NPORTV" "$NPSKV" "$NENV" >> "${NODEMCU_EXTRA_FILE}.tmp"
    $BB mv "${NODEMCU_EXTRA_FILE}.tmp" "$NODEMCU_EXTRA_FILE"
    busybox sync 2>/dev/null
    _unlock

    LMEHSPT_LIB_ONLY=1
    . /lmepisowifi/lmehspt.sh --lib
    [ -f /tmp/hotspot_dhcp.pid ] && kill -9 "$(cat /tmp/hotspot_dhcp.pid)" 2>/dev/null
    rm -f /tmp/udhcpd.leases
    start_dhcp
    apply_extra_nodemcu_fw
    ip neigh del "$NIPV" dev "$HOTSPOT_BR" 2>/dev/null
    $BB arp -d "$NIPV" 2>/dev/null
    if [ "$OLD_MACV" != "$NMACV" ]; then
        kick_sta_mac "$NMACV"
    fi
    ping -c 1 -W 1 "$NIPV" >/dev/null 2>&1

    ok_json "{\"ok\":true$NM_NOTE}"
fi

# ================================================================
# GET ?action=dhcp_get  -> gateway, DHCP range, DNS, NodeMCU pool info
# ================================================================
if qs_has "action=dhcp_get"; then
    load_coin_env
    D_PIP="${PORTAL_IP:-$(read_lmehspt_var PORTAL_IP)}"
    D_BITS=$(_dhcp_bits)
    D_DS=$(_dhcp_start_pos)
    D_DE="${DHCP_END:-$(read_lmehspt_var DHCP_END)}"; case "$D_DE" in ''|*[!0-9]*) D_DE=254 ;; esac
    D_DNS="${DHCP_DNS:-$(read_lmehspt_var DHCP_DNS)}"; [ -z "$D_DNS" ] && D_DNS="1.1.1.1"
    D_MAX=$(_nodemcu_pool_size)
    D_CNT=$(_nodemcu_count)
    D_POOL=$(_nodemcu_pool_ips | $BB awk 'BEGIN{s="";sep=""}{s=s sep "\"" $0 "\"";sep=","}END{printf "[%s]", s}')
    ok_json "{\"ok\":true,\"gateway\":\"$(esc_json "$D_PIP")\",\"bits\":$D_BITS,\"dhcp_start\":\"$(_pos_ips "$D_PIP" "$D_BITS" "$D_DS" "$D_DS")\",\"dhcp_end\":\"$(_pos_ips "$D_PIP" "$D_BITS" "$D_DE" "$D_DE")\",\"dns\":\"$(esc_json "$D_DNS")\",\"nodemcu_pool\":$D_POOL,\"max_nodemcus\":$D_MAX,\"nodemcu_count\":$D_CNT}"
fi

# ================================================================
# POST ?action=dhcp_set  body: gateway, bits (22, 23, 24; optional), dhcp_start, dhcp_end, dns
# Writes the gateway (PORTAL_IP), the dynamic DHCP range, and DNS servers, then
# re-normalises every NodeMCU into the (possibly moved) usable pool and applies
# live. A gateway move reuses the portal-IP reload path (full rebuild); a
# range/DNS-only change uses the lighter hotspot_dhcp_reload path.
# ================================================================
if qs_has "action=dhcp_set"; then
    read_body
    dget() { printf '%s' "$POST_DATA" | $BB tr '&' '\n' | $BB grep "^$1=" | $BB sed 's/^[^=]*=//' | urldecode | head -1; }
    D_GW=$(dget gateway    | $BB tr -cd '0-9.')
    D_S=$(dget dhcp_start  | $BB tr -cd '0-9.')
    D_E=$(dget dhcp_end    | $BB tr -cd '0-9.')
    D_DNS_RAW=$(dget dns)

    _valid_ipv4 "$D_GW" || err_json "bad_gateway"
    _valid_ipv4 "$D_S"  || err_json "bad_dhcp_start"
    _valid_ipv4 "$D_E"  || err_json "bad_dhcp_end"

    load_coin_env
    OLD_BITS=$(_dhcp_bits)
    D_BITS=$(dget bits | $BB tr -cd '0-9')
    case "$D_BITS" in 22|23|24) ;; "") D_BITS=$OLD_BITS ;; *) err_json "bad_bits" ;; esac
    LAST_POS=$(( $(_net_size "$D_BITS") - 2 ))
    # positions in the network of the new gateway
    GW_OCT=$(_ip_pos "$D_GW" "$D_GW" "$D_BITS")
    S_OCT=$(_ip_pos "$D_S" "$D_GW" "$D_BITS")
    E_OCT=$(_ip_pos "$D_E" "$D_GW" "$D_BITS")

    [ -n "$S_OCT" ] && [ -n "$E_OCT" ] || err_json "range_wrong_subnet"
    [ "$GW_OCT" -ge 1 ] && [ "$GW_OCT" -le "$LAST_POS" ] || err_json "bad_gateway"
    [ "$S_OCT" -gt "$GW_OCT" ] || err_json "start_le_gateway"
    [ "$S_OCT" -le "$E_OCT" ]  || err_json "start_gt_end"
    [ "$E_OCT" -le "$LAST_POS" ] || err_json "end_out_of_range"

    OLD_PIP=$(read_lmehspt_var PORTAL_IP)
    # The hotspot's network must not swallow the LAN's, or the router no longer knows where to send what.
    if [ "$D_GW" != "$OLD_PIP" ] || [ "$D_BITS" != "$OLD_BITS" ]; then
        LAN_IP=$(ifconfig br0 2>/dev/null | $BB sed -n 's/.*inet \(addr:\)\{0,1\}\([0-9.]*\).*/\2/p' | $BB head -n 1)
        [ -n "$LAN_IP" ] && { [ -n "$(_ip_pos "$LAN_IP" "$D_GW" "$D_BITS")" ] || [ -n "$(_ip_pos "$D_GW" "$LAN_IP" 24)" ]; } && err_json "overlaps_lan"
    fi
    OLD_PPT=$(read_lmehspt_var PORTAL_PORT)

    NEW_POOL=$(( S_OCT - GW_OCT - 1 )); [ "$NEW_POOL" -lt 0 ] && NEW_POOL=0
    CUR_CNT=$(_nodemcu_count)
    if [ "$CUR_CNT" -gt "$NEW_POOL" ]; then
        ok_json "{\"ok\":false,\"error\":\"pool_too_small\",\"max\":$NEW_POOL,\"count\":$CUR_CNT}"
    fi

    # Normalise DNS: commas/newlines -> spaces, keep only valid IPv4 tokens.
    D_DNS=$(printf '%s' "$D_DNS_RAW" | $BB tr ',\r\n' '   ' | $BB tr -s ' ')
    _dns_ok=""
    for _d in $D_DNS; do _valid_ipv4 "$_d" && _dns_ok="${_dns_ok:+$_dns_ok }$_d"; done
    [ -z "$_dns_ok" ] && _dns_ok="1.1.1.1"
    D_DNS="$_dns_ok"

    for _kv in "DHCP_START=$S_OCT" "DHCP_END=$E_OCT" "DHCP_DNS=$D_DNS"; do
        _k=${_kv%%=*}; _v=${_kv#*=}
        save_coin_env_var "$_k" "$_v"; set_lmehspt_var "$_k" "$_v"; set_globals_var "$_k" "$_v"
    done

    GW_CHANGED=0; { [ "$D_GW" != "$OLD_PIP" ] || [ "$D_BITS" != "$OLD_BITS" ]; } && GW_CHANGED=1
    if [ "$GW_CHANGED" = "1" ]; then
        save_coin_env_var PORTAL_BITS "$D_BITS"; set_lmehspt_var PORTAL_BITS "$D_BITS"; set_globals_var PORTAL_BITS "$D_BITS"
        save_coin_env_var PORTAL_IP "$D_GW"; set_lmehspt_var PORTAL_IP "$D_GW"; set_globals_var PORTAL_IP "$D_GW"
    fi

    # Update in-memory values so the pool helpers compute against the NEW
    # gateway/start when re-normalising the NodeMCU IPs.
    PORTAL_IP="$D_GW"; PORTAL_BITS="$D_BITS"; DHCP_START="$S_OCT"; DHCP_END="$E_OCT"
    _dhcp_renormalize_ips

    if hotspot_running; then
        if [ "$GW_CHANGED" = "1" ]; then
            printf '%s\n' "$D_GW"    > /tmp/hotspot_portal_ip_new
            printf '%s\n' "$OLD_PPT" > /tmp/hotspot_portal_port_new
            printf '%s\n' "$OLD_PIP" > /tmp/hotspot_portal_ip_old
            printf '%s\n' "$OLD_PPT" > /tmp/hotspot_portal_port_old
            touch /tmp/hotspot_portal_ip_reload
        else
            touch /tmp/hotspot_dhcp_reload
        fi
    fi
    ok_json "{\"ok\":true,\"max_nodemcus\":$NEW_POOL}"
fi

# ================================================================
# GET ?action=dhcp_leases  -> current dynamic DHCP leases on the hotspot
# subnet (NOT NodeMCU/static units — see the NodeMCUs page for those).
# Reads via `busybox dumpleases`, the same binary that wrote the file, so
# this is immune to guessing the on-disk struct layout.
# ================================================================
if qs_has "action=dhcp_leases"; then
    if ! _bb_has dumpleases; then
        ok_json "{\"ok\":true,\"supported\":false,\"leases\":[]}"
    fi
    load_coin_env
    OUT=""
    if [ -s "$LEASES_FILE" ]; then
        # The NodeMCUs have static leases. dumpleases dumps the raw file
        # regardless of static_lease config, so a MAC that's since been pinned
        # static can leave a stale dynamic-looking row in the file. Hide those
        # rather than offer renew/delete on a unit that's actually served
        # statically.
        OUT=$($BB dumpleases -r -d -f "$LEASES_FILE" 2>/dev/null \
            | $BB awk -v first="${NODEMCU_MAC:-$(read_lmehspt_var NODEMCU_MAC)}" -v extra="$NODEMCU_EXTRA_FILE" '
            function plain(m) { m = tolower(m); gsub(/:/, "", m); return m }
            function esc(t) { gsub(/["\\]/, "\\\\&", t); return t }
            BEGIN {
                h = "[0-9a-f][0-9a-f]"; row = "^" h ":" h ":" h ":" h ":" h ":" h "[ \t\r\v\f]"
                own[plain(first)] = 1
                while ((getline l < extra) > 0) { split(l, a, "|"); if (a[1] ~ /^[0-9]+$/ && a[4] != "") own[plain(a[4])] = 1 }
            }
            $0 !~ row || (plain($1) in own) { next }
            $NF == "expired" { rem = "0"; gone = "true" }
            $NF != "expired" { if ($NF ~ /[^0-9]/) next; rem = $NF; gone = "false" }
            { printf "%s{\"mac\":\"%s\",\"ip\":\"%s\",\"remaining\":%s,\"expired\":%s}", sep, esc($1), esc($2), rem, gone; sep = "," }')
    fi
    ok_json "{\"ok\":true,\"supported\":true,\"leases\":[${OUT}]}"
fi

# ================================================================
# POST ?action=dhcp_lease_renew   body: mac, minutes
# Extends one lease's expiry and restarts udhcpd so it takes effect —
# busybox udhcpd only reads the lease file at startup, so an on-disk-only
# edit would get silently overwritten by the daemon's own next flush.
# Only the matched record's 4-byte "expires" field is modified; every
# other byte (and every other lease) is copied through untouched, and the
# target MAC is cross-checked against `dumpleases` before anything is
# written, so a layout surprise on some other busybox build fails safely
# ("not_found"/"unsupported") instead of corrupting the file. No station
# kick here on purpose — the device's association is undisturbed, only
# the server-side timer for its lease resets.
# ================================================================
if qs_has "action=dhcp_lease_renew"; then
    read_body
    RMAC=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*mac=\([^&]*\).*/\1/p' | urldecode | $BB tr 'A-Z' 'a-z' | $BB tr -cd 'a-f0-9:')
    RMIN=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*minutes=\([^&]*\).*/\1/p' | $BB tr -cd '0-9')
    case "$RMAC" in
        [0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]) ;;
        *) err_json "bad_mac" ;;
    esac
    [ -z "$RMIN" ] && err_json "missing_minutes"
    [ "$RMIN" -le 0 ] 2>/dev/null && err_json "bad_minutes"

    _bb_has dumpleases && _bb_has dd && _bb_has od || err_json "unsupported"
    [ -s "$LEASES_FILE" ] || err_json "not_found"
    H=$(_lease_header_size)
    [ "$H" = "8" ] || err_json "unsupported"   # relative-expiry math needs the written_at header

    $BB dumpleases -f "$LEASES_FILE" 2>/dev/null | $BB grep -q "^$RMAC[[:space:]]" || err_json "not_found"

    RMAC_HEX=$(printf '%s' "$RMAC" | $BB tr -d ':')
    FSZ=$($BB wc -c < "$LEASES_FILE"); N=$(( (FSZ - H) / LEASE_REC_SIZE ))
    IDX=-1; _ri=0
    while [ "$_ri" -lt "$N" ]; do
        _roff=$(( H + _ri * LEASE_REC_SIZE ))
        [ "$(_read_mac_hex "$LEASES_FILE" $(( _roff + 8 )))" = "$RMAC_HEX" ] && { IDX=$_ri; break; }
        _ri=$(( _ri + 1 ))
    done
    [ "$IDX" -ge 0 ] || err_json "not_found"

    _dhcp_lease_lock
    HI=$(_read_be32 "$LEASES_FILE" 0)
    WRITTEN_AT=$(_read_be32 "$LEASES_FILE" 4)
    if [ "$HI" != "0" ] || [ -z "$WRITTEN_AT" ]; then
        _dhcp_lease_unlock; err_json "unreadable_lease_file"
    fi
    NOW=$($BB date +%s)
    NEWVAL=$(( RMIN * 60 + (NOW - WRITTEN_AT) ))
    [ "$NEWVAL" -lt 0 ] && NEWVAL=$(( RMIN * 60 ))
    _write_be32 "$LEASES_FILE" "$(( H + IDX * LEASE_REC_SIZE ))" "$NEWVAL"

    load_coin_env
    LMEHSPT_LIB_ONLY=1
    . /lmepisowifi/lmehspt.sh --lib
    _dhcp_restart_preserving_leases
    _dhcp_lease_unlock

    ok_json "{\"ok\":true}"
fi

# ================================================================
# POST ?action=dhcp_lease_delete   body: mac
# Drops one lease record entirely (freeing its IP for reuse) and restarts
# udhcpd so it takes effect, then kicks the station off wifi so the
# device actually loses its connection rather than quietly keeping an IP
# the server no longer remembers. Every other lease is copied through
# byte-for-byte untouched — delete doesn't need to interpret the record
# at all beyond its length, so (unlike renew) it works even on the older
# no-header lease format.
# ================================================================
if qs_has "action=dhcp_lease_delete"; then
    read_body
    DMAC=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*mac=\([^&]*\).*/\1/p' | urldecode | $BB tr 'A-Z' 'a-z' | $BB tr -cd 'a-f0-9:')
    case "$DMAC" in
        [0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]) ;;
        *) err_json "bad_mac" ;;
    esac

    _bb_has dumpleases && _bb_has dd && _bb_has od || err_json "unsupported"
    [ -s "$LEASES_FILE" ] || err_json "not_found"
    H=$(_lease_header_size)
    [ -n "$H" ] || err_json "unsupported"

    DIP=$($BB dumpleases -f "$LEASES_FILE" 2>/dev/null | $BB awk -v m="$DMAC" '$1==m{print $2; exit}')
    [ -n "$DIP" ] || err_json "not_found"

    DMAC_HEX=$(printf '%s' "$DMAC" | $BB tr -d ':')
    FSZ=$($BB wc -c < "$LEASES_FILE"); N=$(( (FSZ - H) / LEASE_REC_SIZE ))
    IDX=-1; _di=0
    while [ "$_di" -lt "$N" ]; do
        _doff=$(( H + _di * LEASE_REC_SIZE ))
        [ "$(_read_mac_hex "$LEASES_FILE" $(( _doff + 8 )))" = "$DMAC_HEX" ] && { IDX=$_di; break; }
        _di=$(( _di + 1 ))
    done
    [ "$IDX" -ge 0 ] || err_json "not_found"

    _dhcp_lease_lock
    rm -f /tmp/udhcpd_leases.tmp
    [ "$H" -gt 0 ] && $BB dd if="$LEASES_FILE" of=/tmp/udhcpd_leases.tmp bs=1 count="$H" 2>/dev/null
    _di=0
    while [ "$_di" -lt "$N" ]; do
        if [ "$_di" -ne "$IDX" ]; then
            $BB dd if="$LEASES_FILE" bs=1 skip=$(( H + _di * LEASE_REC_SIZE )) count="$LEASE_REC_SIZE" 2>/dev/null >> /tmp/udhcpd_leases.tmp
        fi
        _di=$(( _di + 1 ))
    done
    $BB mv /tmp/udhcpd_leases.tmp "$LEASES_FILE"

    load_coin_env
    LMEHSPT_LIB_ONLY=1
    . /lmepisowifi/lmehspt.sh --lib
    _dhcp_restart_preserving_leases
    ip neigh del "$DIP" dev "$HOTSPOT_BR" 2>/dev/null
    $BB arp -d "$DIP" 2>/dev/null
    kick_sta_mac "$DMAC"
    ping -c 1 -W 1 "$DIP" >/dev/null 2>&1
    _dhcp_lease_unlock

    ok_json "{\"ok\":true}"
fi

# ================================================================
# POST ?action=nodemcu_del  body: id
# ================================================================
if qs_has "action=nodemcu_del"; then
    read_body
    NID=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*id=\([^&]*\).*/\1/p' | $BB tr -cd '0-9')
    [ -z "$NID" ] && err_json "missing_id"
    FORCE=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*force=\([^&]*\).*/\1/p' | $BB tr -cd '0-9')

    # Refuse while the unit has a live session or unreplayed coins; the admin
    # UI offers a confirmed retry with force=1.
    if [ "$FORCE" != "1" ] && _nodemcu_busy "$NID"; then
        err_json "node_busy"
    fi

    # ---- Deleting the primary (#1): there is no separate row to drop, so its
    # config vars are rewritten instead. If another unit exists, the first one
    # in display order is PROMOTED into the #1 slot (it moves out of the extras
    # file and its IP/MAC/PSK/title/enabled become the primary's vars), so the
    # box keeps a primary and every "no id means #1" default keeps working.
    # Only when the primary was the LAST unit are the vars blanked and the box
    # left with no primary until one is configured again (the "allow empty"
    # behaviour). Promotion renumbers the unit (N -> 1) and its lock/queue/
    # pending rows are keyed by id, so it must be idle too (promote_busy), or
    # the same force=1 retry applies. ----
    if [ "$NID" = "1" ]; then
        PROMO_ID=$(_nodemcu_promote_candidate)
        if [ -n "$PROMO_ID" ]; then
            PROMO_ROW=$($BB awk -F'|' -v id="$PROMO_ID" '$1==id {print; exit}' "$NODEMCU_EXTRA_FILE")
            P_TITLE=$(printf '%s' "$PROMO_ROW" | $BB awk -F'|' '{print $2}')
            P_IP=$(printf '%s'    "$PROMO_ROW" | $BB awk -F'|' '{print $3}')
            P_MAC=$(printf '%s'   "$PROMO_ROW" | $BB awk -F'|' '{print $4}')
            P_PORT=$(printf '%s'  "$PROMO_ROW" | $BB awk -F'|' '{print $5}')
            P_PSK=$(printf '%s'   "$PROMO_ROW" | $BB awk -F'|' '{print $6}')
            P_EN=$(printf '%s'    "$PROMO_ROW" | $BB awk -F'|' '{print $7}')
            [ -z "$P_TITLE" ] && P_TITLE="Coin Slot"
            [ -z "$P_PORT" ] && P_PORT=8080
            [ "$P_EN" = "0" ] || P_EN=1
            # A malformed row is not promotable: fall back to the plain delete
            # below instead of writing junk into the primary's vars.
            if ! _valid_ipv4 "$P_IP" \
               || ! printf '%s' "$P_MAC" | $BB grep -qE '^[0-9a-f]{12}$' \
               || [ -z "$P_PSK" ] || ! env_val_safe "$P_PSK" || ! env_val_safe "$P_TITLE"; then
                PROMO_ID=""
            fi
        fi
        if [ -n "$PROMO_ID" ] && [ "$FORCE" != "1" ] && _nodemcu_busy "$PROMO_ID"; then
            err_json "promote_busy"
        fi

        load_coin_env
        OLD_NIP=$(read_lmehspt_var NODEMCU_IP)
        nm_sync_off 1 && { [ -z "$PROMO_ID" ] || nm_sync_off "$PROMO_ID"; } || err_json "write_error"
        if [ -n "$PROMO_ID" ]; then
            # Take the unit out of the extras file first: that is the one step
            # that can refuse (read error), and it refuses before anything has
            # changed. A duplicate of the promoted unit under #1 is what a
            # crash between the two steps must never leave behind.
            _lock
            if ! _nodemcu_file_replace_excl "$PROMO_ID"; then
                _unlock
                err_json "read_error"
            fi
            _unlock
            for _kv in "NODEMCU_IP=$P_IP" "NODEMCU_MAC=$P_MAC" "NODEMCU_PORT=$P_PORT" "NODEMCU_1_TITLE=$P_TITLE" "NODEMCU_1_ENABLED=$P_EN" "COIN_PSK=$P_PSK"; do
                _k=${_kv%%=*}; _v=${_kv#*=}
                save_coin_env_var "$_k" "$_v"
                set_lmehspt_var  "$_k" "$_v"
                set_globals_var  "$_k" "$_v"
            done
        else
            for _k in NODEMCU_IP NODEMCU_MAC NODEMCU_1_TITLE COIN_PSK; do
                save_coin_env_var "$_k" ""
                set_lmehspt_var  "$_k" ""
                set_globals_var  "$_k" ""
            done
            save_coin_env_var "NODEMCU_1_ENABLED" "0"
            set_lmehspt_var  "NODEMCU_1_ENABLED" "0"
            set_globals_var  "NODEMCU_1_ENABLED" "0"
        fi

        [ -f /tmp/hotspot_dhcp.pid ] && kill -9 "$(cat /tmp/hotspot_dhcp.pid)" 2>/dev/null
        load_coin_env
        LMEHSPT_LIB_ONLY=1
        . /lmepisowifi/lmehspt.sh --lib
        rm -f /tmp/udhcpd.leases
        start_dhcp
        if [ -n "$OLD_NIP" ]; then
            ip neigh del "$OLD_NIP" dev "$HOTSPOT_BR" 2>/dev/null
            $BB arp -d "$OLD_NIP" 2>/dev/null
            # Its FORWARD DROP used to be left behind until the next restart.
            while iptables -t filter -D FORWARD -d "$OLD_NIP" -j DROP 2>/dev/null; do :; done
        fi
        if [ -n "$PROMO_ID" ]; then
            NODEMCU_IP="$P_IP"
            # Extras first: it drops the promoted unit's old extra-side DROP rule
            # (it is gone from the file now); apply_primary_nodemcu_fw then sweeps
            # any leftover for that address and inserts the single #1 rule.
            apply_extra_nodemcu_fw
        else
            NODEMCU_IP=""
        fi
        apply_primary_nodemcu_fw
        _nodemcu_purge_state "1" "$FORCE"
        if [ -n "$PROMO_ID" ]; then
            _nodemcu_purge_state "$PROMO_ID" "$FORCE"
        fi
        touch /tmp/hotspot_qos_reload
        if [ -n "$PROMO_ID" ]; then
            _order_promote_id "$PROMO_ID"
            ok_json "{\"ok\":true,\"id\":1,\"promoted\":$PROMO_ID}"
        fi
        _order_remove_id "1"
        ok_json "{\"ok\":true,\"id\":1}"
    fi

    nm_sync_off "$NID" || err_json "write_error"
    _lock
    if [ -f "$NODEMCU_EXTRA_FILE" ] && ! _nodemcu_file_replace_excl "$NID"; then
        _unlock
        err_json "read_error"
    fi
    _unlock

    load_coin_env
    LMEHSPT_LIB_ONLY=1
    . /lmepisowifi/lmehspt.sh --lib
    [ -f /tmp/hotspot_dhcp.pid ] && kill -9 "$(cat /tmp/hotspot_dhcp.pid)" 2>/dev/null
    rm -f /tmp/udhcpd.leases
    start_dhcp
    apply_extra_nodemcu_fw
    _nodemcu_purge_state "$NID" "$FORCE"

    _order_remove_id "$NID"
    ok_json "{\"ok\":true,\"id\":$NID}"
fi
# ================================================================
# POST ?action=voucher_toggle  body: enabled=1|0
# Master switch for voucher code redemption (see login.sh). When off,
# login.sh refuses all new voucher submissions with "voucher_disabled" and
# the portal hides the voucher-code input entirely — same shape as
# coin_toggle below, but persisted the three-way way (coin_config.env +
# lmehspt.sh + globals.env) like voucher_strike_set, so the setting
# actually survives a hotspot restart/reboot.
# ================================================================
if qs_has "action=voucher_toggle"; then
    read_body
    VAL=$($BB echo "$POST_DATA" | $BB sed -n 's/.*enabled=\([^&]*\).*/\1/p')
    if [ "$VAL" = "1" ]; then
        save_coin_env_var "VOUCHER_ENABLED" "1"
        set_lmehspt_var   "VOUCHER_ENABLED" "1"
        set_globals_var   "VOUCHER_ENABLED" "1"
        ok_json "{\"ok\":true,\"voucher_on\":true}"
    elif [ "$VAL" = "0" ]; then
        save_coin_env_var "VOUCHER_ENABLED" "0"
        set_lmehspt_var   "VOUCHER_ENABLED" "0"
        set_globals_var   "VOUCHER_ENABLED" "0"
        ok_json "{\"ok\":true,\"voucher_on\":false}"
    else
        err_json "bad_value"
    fi
fi

# ================================================================
# POST ?action=coin_toggle  body: enabled=1|0
# ================================================================
if qs_has "action=coin_toggle"; then
    read_body
    VAL=$($BB echo "$POST_DATA" | $BB sed -n 's/.*enabled=\([^&]*\).*/\1/p')
    if [ "$VAL" = "1" ]; then
        touch /tmp/coin_enabled
        save_coin_env_var "COIN_ENABLED" "1"
        set_lmehspt_var "COIN_ENABLED" "1"
        set_globals_var "COIN_ENABLED" "1"        # the one that is read at the next start and survives an update
        hotspot_running && touch /tmp/hotspot_dhcp_reload     # the NodeMCU's fixed address
        ok_json "{\"ok\":true,\"coin_on\":true}"
    else
        rm -f /tmp/coin_enabled
        save_coin_env_var "COIN_ENABLED" "0"
        set_lmehspt_var "COIN_ENABLED" "0"
        set_globals_var "COIN_ENABLED" "0"
        ok_json "{\"ok\":true,\"coin_on\":false}"
    fi
fi

# ================================================================
# POST ?action=lan_isolate_set   body: enabled=1|0
# Instantly applies or removes LAN isolation rules for both the hotspot
# bridge (br1) and the repurposed WAN interface (if currently active).
# Saves the new value to coin_config.env, lmehspt.sh, and globals.env so
# the watchdog picks it up on its next tick.
# ================================================================
if qs_has "action=lan_isolate_set"; then
    read_body
    VAL=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*enabled=\([^&]*\).*/\1/p')
    load_coin_env
    HBR="${HOTSPOT_BR:-$(read_lmehspt_var HOTSPOT_BR)}"
    HBR="${HBR:-br1}"
    _W2P="8080"
    # Resolve repurposed WAN interface(s) — /tmp/repurpose_active is a
    # shared registry, one interface per line, since multiple interfaces
    # can be repurposed as DHCP-client WAN at once (empty when the feature
    # is not active for any interface).
    _RWAN_LIST=$($BB cat /tmp/repurpose_active 2>/dev/null | $BB grep -E '^[a-z0-9._-]+$')
    if [ "$VAL" = "1" ]; then
        # ── Enable: apply hotspot isolation ──────────────────────────────────
        _old_lan=$(cat /tmp/hotspot_lan_isolate.mark 2>/dev/null)
        [ -n "$_old_lan" ] && iptables -t filter -D FORWARD -i "$HBR" -d "$_old_lan" -j DROP 2>/dev/null
        _lan_gw=$($BB route -n 2>/dev/null | $BB awk 'NR>1&&$1=="0.0.0.0"&&$2!="0.0.0.0"{print $2;exit}')
        [ -z "$_lan_gw" ] && _lan_gw="192.168.18.1"
        _lan_subnet=$(printf '%s' "$_lan_gw" | $BB sed 's/\.[^.]*$/.0\/24/')
        iptables -t filter -I FORWARD 1 -i "$HBR" -d "$_lan_subnet" -j DROP
        printf '%s\n' "$_lan_subnet" > /tmp/hotspot_lan_isolate.mark
        iptables -t filter -D INPUT -i "$HBR" -p tcp --dport "$_W2P" -j ACCEPT 2>/dev/null
        iptables -t filter -I INPUT 1 -i "$HBR" -p tcp --dport "$_W2P" -j ACCEPT
        # ── Enable: apply repurposed WAN isolation (for every active iface) ───
        if [ -n "$_RWAN_LIST" ]; then
            echo "$_RWAN_LIST" | while IFS= read -r _rwan; do
                [ -z "$_rwan" ] && continue
                iptables -t filter -D FORWARD -i "$_rwan" -o br0 -m state --state NEW -j DROP 2>/dev/null
                iptables -t filter -D FORWARD -i "$_rwan" -o br0 -j DROP 2>/dev/null
                # the same rule as in repurposeaswan.sh: answers to the home network have to come through
                iptables -t filter -I FORWARD 1 -i "$_rwan" -o br0 -m state --state NEW -j DROP 2>/dev/null \
                    || iptables -t filter -I FORWARD 1 -i "$_rwan" -o br0 -j DROP
                iptables -t filter -D INPUT -i "$_rwan" -p tcp --dport "$_W2P" -j ACCEPT 2>/dev/null
                iptables -t filter -I INPUT 1 -i "$_rwan" -p tcp --dport "$_W2P" -j ACCEPT
            done
        fi
        save_coin_env_var "LAN_ISOLATE" "1"
        set_lmehspt_var   "LAN_ISOLATE" "1"
        set_globals_var   "LAN_ISOLATE" "1"
        ok_json '{"ok":true,"lan_isolate":true}'
    else
        # ── Disable: remove hotspot isolation ────────────────────────────────
        _old_lan=$(cat /tmp/hotspot_lan_isolate.mark 2>/dev/null)
        [ -n "$_old_lan" ] && iptables -t filter -D FORWARD -i "$HBR" -d "$_old_lan" -j DROP 2>/dev/null
        rm -f /tmp/hotspot_lan_isolate.mark
        iptables -t filter -D INPUT -i "$HBR" -p tcp --dport "$_W2P" -j ACCEPT 2>/dev/null
        # ── Disable: remove repurposed WAN isolation (for every active iface) ─
        if [ -n "$_RWAN_LIST" ]; then
            echo "$_RWAN_LIST" | while IFS= read -r _rwan; do
                [ -z "$_rwan" ] && continue
                iptables -t filter -D FORWARD -i "$_rwan" -o br0 -m state --state NEW -j DROP 2>/dev/null
                iptables -t filter -D FORWARD -i "$_rwan" -o br0 -j DROP 2>/dev/null
                iptables -t filter -D INPUT -i "$_rwan" -p tcp --dport "$_W2P" -j ACCEPT 2>/dev/null
            done
        fi
        save_coin_env_var "LAN_ISOLATE" "0"
        set_lmehspt_var   "LAN_ISOLATE" "0"
        set_globals_var   "LAN_ISOLATE" "0"
        ok_json '{"ok":true,"lan_isolate":false}'
    fi
fi

# ================================================================
# POST ?action=auto_switch_set   body: enabled=1|0
# Global auto-switch between time and data when the active balance runs out (GOAL.md 4,
# spec 2.6). Its own action, not part of config_set, so the Hotspot page saves it at once;
# accepted even when only one rate type exists (inert then). Same three stores as every toggle.
# ================================================================
if qs_has "action=auto_switch_set"; then
    read_body
    VAL=$(printf '%s' "$POST_DATA" | $BB tr '&' '\n' | $BB grep '^enabled=' | $BB sed 's/^enabled=//' | head -1)
    case "$VAL" in
        1|0)
            save_coin_env_var "AUTO_SWITCH" "$VAL"
            set_lmehspt_var   "AUTO_SWITCH" "$VAL"
            set_globals_var   "AUTO_SWITCH" "$VAL"
            if [ "$VAL" = "1" ]; then ok_json '{"ok":true,"auto_switch":true}'; else ok_json '{"ok":true,"auto_switch":false}'; fi
            ;;
        *) err_json "bad_value" ;;
    esac
fi

# ================================================================
# POST ?action=mac_fix_set   body: enabled=1|0
# Toggles the cookie-based MAC-randomization session-continuity fix (see
# /lmepisowifi/hotspot/macfix.sh). Unlike anti-tether/LAN-isolate there's no
# firewall chain to build or tear down here — it only changes how the
# portal's own CGI scripts (login.sh/status.sh/logout.sh) look up a
# returning device — so this just persists the flag across all three
# config tiers, same as every other simple on/off toggle.
# ================================================================
if qs_has "action=mac_fix_set"; then
    read_body
    VAL=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*enabled=\([^&]*\).*/\1/p')
    case "$VAL" in
        1)
            save_coin_env_var "MAC_RANDOMIZATION_FIX" "1"
            set_lmehspt_var   "MAC_RANDOMIZATION_FIX" "1"
            set_globals_var   "MAC_RANDOMIZATION_FIX" "1"
            ok_json '{"ok":true,"mac_randomization_fix":true}'
            ;;
        0)
            save_coin_env_var "MAC_RANDOMIZATION_FIX" "0"
            set_lmehspt_var   "MAC_RANDOMIZATION_FIX" "0"
            set_globals_var   "MAC_RANDOMIZATION_FIX" "0"
            ok_json '{"ok":true,"mac_randomization_fix":false}'
            ;;
        *) err_json "bad_value" ;;
    esac
fi

# ================================================================
# POST ?action=router_access_set   body: service=telnet|ssh|ftp&enabled=1|0
# 1 = customers cannot open this service of the router. The rules are in
# ipacl.sh; they are applied now when the hotspot runs, else at its start.
# still_closed: switched off here, but the router's own access list
# (ACC_TBL) keeps it closed for the home network, and so for customers.
# ================================================================
if qs_has "action=router_access_set"; then
    read_body
    SVC=$(printf '%s' "$POST_DATA" | $BB tr '&' '\n' | $BB sed -n 's/^service=//p')
    VAL=$(printf '%s' "$POST_DATA" | $BB tr '&' '\n' | $BB sed -n 's/^enabled=//p')
    case "$SVC" in telnet) _RA=TELNET ;; ssh) _RA=SSH ;; ftp) _RA=FTP ;; *) err_json "invalid_service" ;; esac
    case "$VAL" in 0|1) ;; *) err_json "invalid_value" ;; esac
    # an older firmware's file has no rules for the hotspot
    $BB grep -q '^ipacl_hotspot()' /lmepisowifi/www2/sh/ipacl.sh 2>/dev/null || err_json "firmware_update_needed"
    set_globals_var "HOTSPOT_BLOCK_$_RA" "$VAL"
    $BB grep -q "^HOTSPOT_BLOCK_$_RA=\"$VAL\"" "$GLOBALS_ENV" 2>/dev/null || err_json "write_failed"
    if hotspot_running; then
        HBR=$(read_lmehspt_var HOTSPOT_BR)
        sh /lmepisowifi/www2/sh/ipacl.sh hotspot "${HBR:-br1}" >/dev/null 2>&1 </dev/null
    fi
    _RA_CLOSED=false
    if [ "$VAL" = 0 ]; then
        case "$(mib get "ACC_TBL.0.$SVC" 2>/dev/null | $BB sed -n 's/^[^=]*=//p' | $BB tr -d ' \r\n')" in 2|3) ;; *) _RA_CLOSED=true ;; esac
    fi
    [ "$VAL" = 1 ] && _RA_B=true || _RA_B=false
    ok_json "{\"ok\":true,\"blocked\":$_RA_B,\"still_closed\":$_RA_CLOSED}"
fi

# ================================================================
# POST ?action=hotspot_isolate_set   body: enabled=1|0
# Instantly applies or removes client-to-client isolation on the hotspot
# bridge (see HOTSPOT_ISOLATE in defaults.env / apply_hotspot_isolate() in
# lmehspt.sh for the full rationale — this is the network-level backstop
# for the fact that MAC_RANDOMIZATION_FIX's cookie above travels over
# plain HTTP on shared WiFi). Uses the same mark-file format as
# lmehspt.sh's own apply/teardown, so whichever runs next — this request,
# or the watchdog's own next tick — tears down exactly what was actually
# applied rather than assuming.
# ================================================================
if qs_has "action=hotspot_isolate_set"; then
    read_body
    VAL=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*enabled=\([^&]*\).*/\1/p')
    load_coin_env
    HBR="${HOTSPOT_BR:-$(read_lmehspt_var HOTSPOT_BR)}"
    HBR="${HBR:-br1}"
    _HI_MARK="/tmp/hotspot_isolate.mark"
    if [ -f "$_HI_MARK" ]; then
        while IFS='|' read -r _tool _a _b; do
            [ -n "$_tool" ] || continue
            case "$_tool" in
                ebtables) ebtables -D FORWARD --logical-in "$_a" --logical-out "$_a" -j DROP 2>/dev/null ;;
                physdev)  iptables -t filter -D FORWARD -m physdev --physdev-in "$_a" --physdev-out "$_b" -j DROP 2>/dev/null ;;
            esac
        done < "$_HI_MARK"
    fi
    : > "$_HI_MARK"
    case "$VAL" in
        1)
            if (ebtables --version >/dev/null 2>&1 || $BB ebtables --version >/dev/null 2>&1) \
                && ebtables -I FORWARD 1 --logical-in "$HBR" --logical-out "$HBR" -j DROP 2>/dev/null \
                && ebtables -L FORWARD 2>/dev/null | $BB grep -q "$HBR"; then
                # Inserted at position 1 (see lmehspt.sh's apply_hotspot_isolate
                # for the full rationale) and confirmed via -L, not just a
                # clean exit code.
                printf 'ebtables|%s|\n' "$HBR" >> "$_HI_MARK"
            else
                _hi_ports=""
                for ifpath in /sys/class/net/"$HBR"/brif/*; do
                    [ -e "$ifpath" ] || continue
                    _hi_ports="$_hi_ports $($BB basename "$ifpath")"
                done
                for _hi_a in $_hi_ports; do
                    for _hi_b in $_hi_ports; do
                        [ "$_hi_a" = "$_hi_b" ] && continue
                        iptables -t filter -I FORWARD 1 -m physdev --physdev-in "$_hi_a" --physdev-out "$_hi_b" -j DROP 2>/dev/null \
                            && printf 'physdev|%s|%s\n' "$_hi_a" "$_hi_b" >> "$_HI_MARK"
                    done
                done
            fi
            save_coin_env_var "HOTSPOT_ISOLATE" "1"
            set_lmehspt_var   "HOTSPOT_ISOLATE" "1"
            set_globals_var   "HOTSPOT_ISOLATE" "1"
            ok_json '{"ok":true,"hotspot_isolate":true}'
            ;;
        0)
            save_coin_env_var "HOTSPOT_ISOLATE" "0"
            set_lmehspt_var   "HOTSPOT_ISOLATE" "0"
            set_globals_var   "HOTSPOT_ISOLATE" "0"
            ok_json '{"ok":true,"hotspot_isolate":false}'
            ;;
        *) err_json "bad_value" ;;
    esac
fi

# ================================================================
# POST ?action=pause_on_boot_set   body: enabled=1|0
# Toggles whether the boot-time sync (BOOT_MARKER block in lmehspt.sh)
# converts any users.txt row still "active" from before a reboot into
# "paused". Same save_coin_env_var/set_lmehspt_var/set_globals_var pattern
# as every other simple on/off toggle here — no firewall chain or
# running-daemon effect to apply live, this only changes what the boot
# sequence does the *next* time the box actually reboots.
# ================================================================
if qs_has "action=pause_on_boot_set"; then
    read_body
    VAL=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*enabled=\([^&]*\).*/\1/p')
    case "$VAL" in
        1)
            save_coin_env_var "PAUSE_ON_BOOT" "1"
            set_lmehspt_var   "PAUSE_ON_BOOT" "1"
            set_globals_var   "PAUSE_ON_BOOT" "1"
            ok_json '{"ok":true,"pause_on_boot":true}'
            ;;
        0)
            save_coin_env_var "PAUSE_ON_BOOT" "0"
            set_lmehspt_var   "PAUSE_ON_BOOT" "0"
            set_globals_var   "PAUSE_ON_BOOT" "0"
            ok_json '{"ok":true,"pause_on_boot":false}'
            ;;
        *) err_json "bad_value" ;;
    esac
fi

# ================================================================
# POST ?action=free_wifi_set
#   body: any subset of  enabled=1|0  minutes=N  cooldown=N  require_internet=1|0
#                        expiry_mode=none|custom|claim  expiry_minutes=N
# Free WiFi (one-tap free session — see hotspot/freewifi.sh, login.sh's
# free=1 branch, status.sh's free_minutes/free_wait). Same three-way
# persistence as every other simple setting here (coin_config.env for the
# live CGIs, lmehspt.sh inline default, globals.env for the flash copy).
# Rules: minutes 1..1440; cooldown is 0 ("once per device") or minutes..
# 525600, and never shorter than the session itself — otherwise a device
# could pause a free session and claim a second one on top of it.
# Expiry: expiry_mode none (never), custom (expiry_minutes, 1..525600) or
# claim (same length as the free session) - applied per claim through the
# rate-validity bucket, see freewifi.sh's fw_validity_mins / login.sh.
# ================================================================
if qs_has "action=free_wifi_set"; then
    read_body
    _fwf() { printf '&%s' "$POST_DATA" | $BB sed -n "s/.*&$1=\([^&]*\).*/\1/p"; }
    _FW_EN=$(_fwf enabled);  _FW_MIN=$(_fwf minutes)
    _FW_CD=$(_fwf cooldown); _FW_RI=$(_fwf require_internet)
    _FW_XM=$(_fwf expiry_mode); _FW_XMIN=$(_fwf expiry_minutes)

    case "$_FW_EN" in ""|0|1) ;; *) err_json "bad_value" ;; esac
    case "$_FW_RI" in ""|0|1) ;; *) err_json "bad_value" ;; esac
    case "$_FW_MIN" in *[!0-9]*) err_json "bad_minutes" ;; esac
    case "$_FW_CD"  in *[!0-9]*) err_json "bad_cooldown" ;; esac
    case "$_FW_XM"  in ""|none|custom|claim) ;; *) err_json "bad_expiry_mode" ;; esac
    case "$_FW_XMIN" in *[!0-9]*) err_json "bad_expiry_minutes" ;; esac

    _FW_CUR_MIN="${FREE_WIFI_MINUTES:-$(read_lmehspt_var FREE_WIFI_MINUTES)}"
    _FW_CUR_CD="${FREE_WIFI_COOLDOWN:-$(read_lmehspt_var FREE_WIFI_COOLDOWN)}"
    case "$_FW_CUR_MIN" in ""|*[!0-9]*) _FW_CUR_MIN=10 ;; esac
    case "$_FW_CUR_CD"  in ""|*[!0-9]*) _FW_CUR_CD=1440 ;; esac
    _FW_CUR_XM="${FREE_WIFI_EXPIRY_MODE:-$(read_lmehspt_var FREE_WIFI_EXPIRY_MODE)}"
    _FW_CUR_XMIN="${FREE_WIFI_EXPIRY_MINUTES:-$(read_lmehspt_var FREE_WIFI_EXPIRY_MINUTES)}"
    case "$_FW_CUR_XM" in none|custom|claim) ;; *) _FW_CUR_XM=none ;; esac
    case "$_FW_CUR_XMIN" in ""|*[!0-9]*) _FW_CUR_XMIN=60 ;; esac
    _FW_NEW_XM="${_FW_XM:-$_FW_CUR_XM}"
    _FW_NEW_XMIN="${_FW_XMIN:-$_FW_CUR_XMIN}"
    _FW_NEW_XMIN=$(printf '%s' "$_FW_NEW_XMIN" | $BB sed 's/^0*\([0-9]\)/\1/')
    [ -n "$_FW_NEW_XMIN" ] || _FW_NEW_XMIN=0
    [ "${#_FW_NEW_XMIN}" -le 7 ] || err_json "bad_expiry_minutes"
    _FW_NEW_MIN="${_FW_MIN:-$_FW_CUR_MIN}"
    _FW_NEW_CD="${_FW_CD:-$_FW_CUR_CD}"
    # Strip leading zeros so "007" can never be read as octal by shell
    # arithmetic later (busybox ash crashes on 08/09), and bound the digit
    # count so a huge number can't overflow the comparisons below.
    _FW_NEW_MIN=$(printf '%s' "$_FW_NEW_MIN" | $BB sed 's/^0*\([0-9]\)/\1/')
    _FW_NEW_CD=$(printf '%s' "$_FW_NEW_CD"  | $BB sed 's/^0*\([0-9]\)/\1/')
    [ -n "$_FW_NEW_MIN" ] || _FW_NEW_MIN=0
    [ -n "$_FW_NEW_CD" ]  || _FW_NEW_CD=0
    [ "${#_FW_NEW_MIN}" -le 6 ] || err_json "bad_minutes"
    [ "${#_FW_NEW_CD}" -le 7 ]  || err_json "bad_cooldown"

    [ "$_FW_NEW_MIN" -ge 1 ] && [ "$_FW_NEW_MIN" -le 1440 ] || err_json "bad_minutes"
    [ "$_FW_NEW_CD" -le 525600 ] || err_json "bad_cooldown"
    if [ "$_FW_NEW_CD" -ne 0 ] && [ "$_FW_NEW_CD" -lt "$_FW_NEW_MIN" ]; then
        err_json "cooldown_shorter_than_session"
    fi
    # Custom expiry needs a real length (0 would silently mean "no expiry").
    [ "$_FW_NEW_XMIN" -le 525600 ] || err_json "bad_expiry_minutes"
    if [ "$_FW_NEW_XM" = "custom" ] && [ "$_FW_NEW_XMIN" -lt 1 ]; then
        err_json "bad_expiry_minutes"
    fi

    if [ -n "$_FW_MIN" ]; then
        save_coin_env_var "FREE_WIFI_MINUTES" "$_FW_NEW_MIN"
        set_lmehspt_var   "FREE_WIFI_MINUTES" "$_FW_NEW_MIN"
        set_globals_var   "FREE_WIFI_MINUTES" "$_FW_NEW_MIN"
    fi
    if [ -n "$_FW_CD" ]; then
        save_coin_env_var "FREE_WIFI_COOLDOWN" "$_FW_NEW_CD"
        set_lmehspt_var   "FREE_WIFI_COOLDOWN" "$_FW_NEW_CD"
        set_globals_var   "FREE_WIFI_COOLDOWN" "$_FW_NEW_CD"
    fi
    if [ -n "$_FW_EN" ]; then
        save_coin_env_var "FREE_WIFI_ENABLED" "$_FW_EN"
        set_lmehspt_var   "FREE_WIFI_ENABLED" "$_FW_EN"
        set_globals_var   "FREE_WIFI_ENABLED" "$_FW_EN"
    fi
    if [ -n "$_FW_RI" ]; then
        save_coin_env_var "FREE_WIFI_REQUIRE_INTERNET" "$_FW_RI"
        set_lmehspt_var   "FREE_WIFI_REQUIRE_INTERNET" "$_FW_RI"
        set_globals_var   "FREE_WIFI_REQUIRE_INTERNET" "$_FW_RI"
    fi
    if [ -n "$_FW_XM" ]; then
        save_coin_env_var "FREE_WIFI_EXPIRY_MODE" "$_FW_NEW_XM"
        set_lmehspt_var   "FREE_WIFI_EXPIRY_MODE" "$_FW_NEW_XM"
        set_globals_var   "FREE_WIFI_EXPIRY_MODE" "$_FW_NEW_XM"
    fi
    if [ -n "$_FW_XMIN" ]; then
        save_coin_env_var "FREE_WIFI_EXPIRY_MINUTES" "$_FW_NEW_XMIN"
        set_lmehspt_var   "FREE_WIFI_EXPIRY_MINUTES" "$_FW_NEW_XMIN"
        set_globals_var   "FREE_WIFI_EXPIRY_MINUTES" "$_FW_NEW_XMIN"
    fi

    _FW_NOW_EN="${_FW_EN:-${FREE_WIFI_ENABLED:-$(read_lmehspt_var FREE_WIFI_ENABLED)}}"
    _FW_NOW_RI="${_FW_RI:-${FREE_WIFI_REQUIRE_INTERNET:-$(read_lmehspt_var FREE_WIFI_REQUIRE_INTERNET)}}"
    _FW_EN_B="false"; [ "${_FW_NOW_EN:-0}" = "1" ] && _FW_EN_B="true"
    _FW_RI_B="true";  [ "${_FW_NOW_RI:-1}" = "0" ] && _FW_RI_B="false"
    ok_json "{\"ok\":true,\"free_wifi_enabled\":$_FW_EN_B,\"free_wifi_minutes\":\"$_FW_NEW_MIN\",\"free_wifi_cooldown\":\"$_FW_NEW_CD\",\"free_wifi_require_internet\":$_FW_RI_B,\"free_wifi_expiry_mode\":\"$_FW_NEW_XM\",\"free_wifi_expiry_minutes\":\"$_FW_NEW_XMIN\"}"
fi

# ================================================================
# POST ?action=free_wifi_reset
# Forgets every device's Free WiFi claim so everyone can claim again
# (e.g. a new day, an event, or after switching cooldown to "once only").
# Doesn't touch any session that is already running.
# ================================================================
if qs_has "action=free_wifi_reset"; then
    cleared=0
    [ -f "$FREE_CLAIM_FILE" ] && cleared=$($BB grep -c '.' "$FREE_CLAIM_FILE" 2>/dev/null)
    case "$cleared" in ''|*[!0-9]*) cleared=0 ;; esac
    $BB rm -f "$FREE_CLAIM_FILE" "${FREE_CLAIM_FILE}.tmp" "${FREE_CLAIM_FILE}.tmp2" 2>/dev/null
    busybox sync 2>/dev/null
    ok_json "{\"ok\":true,\"cleared\":$cleared}"
fi

# ================================================================
# POST ?action=coin_internet_set   body: enabled=1|0
# When on, coin.sh's "start" action refuses to open a brand new coin
# session while the router has no internet connectivity (an in-flight
# session someone already paid for is never interrupted by this — see
# coin.sh's own comments). Same simple three-tier persistence as every
# other on/off toggle here.
# ================================================================
if qs_has "action=coin_internet_set"; then
    read_body
    VAL=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*enabled=\([^&]*\).*/\1/p')
    case "$VAL" in
        1)
            save_coin_env_var "COIN_REQUIRE_INTERNET" "1"
            set_lmehspt_var   "COIN_REQUIRE_INTERNET" "1"
            set_globals_var   "COIN_REQUIRE_INTERNET" "1"
            ok_json '{"ok":true,"coin_require_internet":true}'
            ;;
        0)
            save_coin_env_var "COIN_REQUIRE_INTERNET" "0"
            set_lmehspt_var   "COIN_REQUIRE_INTERNET" "0"
            set_globals_var   "COIN_REQUIRE_INTERNET" "0"
            ok_json '{"ok":true,"coin_require_internet":false}'
            ;;
        *) err_json "bad_value" ;;
    esac
fi

# ================================================================
# POST ?action=voucher_internet_set   body: enabled=1|0
# When on, login.sh refuses to redeem (burn) a voucher code while the
# router has no internet connectivity — returns error "no_internet"
# instead. Resuming an already-paused session is unaffected.
# ================================================================
if qs_has "action=voucher_internet_set"; then
    read_body
    VAL=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*enabled=\([^&]*\).*/\1/p')
    case "$VAL" in
        1)
            save_coin_env_var "VOUCHER_REQUIRE_INTERNET" "1"
            set_lmehspt_var   "VOUCHER_REQUIRE_INTERNET" "1"
            set_globals_var   "VOUCHER_REQUIRE_INTERNET" "1"
            ok_json '{"ok":true,"voucher_require_internet":true}'
            ;;
        0)
            save_coin_env_var "VOUCHER_REQUIRE_INTERNET" "0"
            set_lmehspt_var   "VOUCHER_REQUIRE_INTERNET" "0"
            set_globals_var   "VOUCHER_REQUIRE_INTERNET" "0"
            ok_json '{"ok":true,"voucher_require_internet":false}'
            ;;
        *) err_json "bad_value" ;;
    esac
fi

# ================================================================
# POST ?action=voucher_strike_set   body: enabled=1|0
# Master switch for the wrong-voucher anti-troll strike system (see
# login.sh). When on, login.sh temporarily suspends further voucher
# attempts from a device after VOUCHER_STRIKE_THRESHOLD wrong codes in a
# row, for VOUCHER_COOLDOWN seconds — same shape as the coin acceptor's
# own anti-griefing strike system. Same simple three-tier persistence as
# every other on/off toggle here.
# ================================================================
if qs_has "action=voucher_strike_set"; then
    read_body
    VAL=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*enabled=\([^&]*\).*/\1/p')
    case "$VAL" in
        1)
            save_coin_env_var "VOUCHER_STRIKE_ENABLED" "1"
            set_lmehspt_var   "VOUCHER_STRIKE_ENABLED" "1"
            set_globals_var   "VOUCHER_STRIKE_ENABLED" "1"
            ok_json '{"ok":true,"voucher_strike_enabled":true}'
            ;;
        0)
            save_coin_env_var "VOUCHER_STRIKE_ENABLED" "0"
            set_lmehspt_var   "VOUCHER_STRIKE_ENABLED" "0"
            set_globals_var   "VOUCHER_STRIKE_ENABLED" "0"
            ok_json '{"ok":true,"voucher_strike_enabled":false}'
            ;;
        *) err_json "bad_value" ;;
    esac
fi

# ================================================================
# POST ?action=coin_strike_set   body: enabled=1|0
# Master switch for the coin acceptor's own anti-griefing strike system
# (see coin.sh / coin_result.sh). When off, repeated empty coin sessions
# never accumulate strikes or trigger a suspension — the coin acceptor
# itself stays on and works normally, only this specific check is
# skipped. On by default, matching the system's original always-on
# behavior. Same simple three-tier persistence as every other toggle.
# ================================================================
if qs_has "action=coin_strike_set"; then
    read_body
    VAL=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*enabled=\([^&]*\).*/\1/p')
    case "$VAL" in
        1)
            save_coin_env_var "COIN_STRIKE_ENABLED" "1"
            set_lmehspt_var   "COIN_STRIKE_ENABLED" "1"
            set_globals_var   "COIN_STRIKE_ENABLED" "1"
            ok_json '{"ok":true,"coin_strike_enabled":true}'
            ;;
        0)
            save_coin_env_var "COIN_STRIKE_ENABLED" "0"
            set_lmehspt_var   "COIN_STRIKE_ENABLED" "0"
            set_globals_var   "COIN_STRIKE_ENABLED" "0"
            ok_json '{"ok":true,"coin_strike_enabled":false}'
            ;;
        *) err_json "bad_value" ;;
    esac
fi

# ================================================================
# POST ?action=coin_queue_set   body: enabled=1|0
# Master switch for the Insert Coin waiting line (see coin.sh's "start"
# action). On by default: a client who finds the slot busy is placed in
# line and notified when it's their turn. When off, a busy slot is reported
# immediately as "Coin slot is in use, try again later." and no one is
# queued. Same simple three-tier persistence as every other on/off toggle.
# ================================================================
if qs_has "action=coin_queue_set"; then
    read_body
    VAL=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*enabled=\([^&]*\).*/\1/p')
    case "$VAL" in
        1)
            save_coin_env_var "COIN_QUEUE_ENABLED" "1"
            set_lmehspt_var   "COIN_QUEUE_ENABLED" "1"
            set_globals_var   "COIN_QUEUE_ENABLED" "1"
            ok_json '{"ok":true,"coin_queue_enabled":true}'
            ;;
        0)
            save_coin_env_var "COIN_QUEUE_ENABLED" "0"
            set_lmehspt_var   "COIN_QUEUE_ENABLED" "0"
            set_globals_var   "COIN_QUEUE_ENABLED" "0"
            ok_json '{"ok":true,"coin_queue_enabled":false}'
            ;;
        *) err_json "bad_value" ;;
    esac
fi

# ================================================================
# POST ?action=nodemcu_reset  body: id (also handles action=coin_reset)
# Factory resets any NodeMCU unit (#1 or #2+) back into PisoWifi-Setup AP:
#   1. GET /nonce         → fresh single-use nonce
#   2. GET /reset?token   → token = md5(PSK:nonce:reset)
# ================================================================
if qs_has "action=nodemcu_reset" || qs_has "action=coin_reset"; then
    read_body
    NID=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*id=\([^&]*\).*/\1/p' | $BB tr -cd '0-9')
    [ -z "$NID" ] && NID="1"

    _nodemcu_conn "$NID"
    [ -n "$NIP" ] && [ -n "$CPSK" ] || err_json "coin_not_configured"

    # Step 1: Get a fresh one-time nonce from NodeMCU
    NONCE_RESP=$(wget -q -T 5 -O - "http://${NIP}:${NPT}/nonce" 2>/dev/null)
    NONCE=$($BB echo "$NONCE_RESP" | $BB grep -o '"nonce":"[^"]*"' | awk -F'"' '{print $4}')
    [ -n "$NONCE" ] || err_json "nodemcu_offline"

    # Step 2: Sign — md5(PSK:nonce:reset)
    TOKEN=$(printf '%s' "${CPSK}:${NONCE}:reset" | md5sum | awk '{print $1}')

    # Step 3: Send signed reset request
    RESP=$(wget -q -T 5 -O - "http://${NIP}:${NPT}/reset?token=${TOKEN}" 2>/dev/null)
    printf '%s' "$RESP" | $BB grep -q '"ok":true' || err_json "reset_failed"

    ok_json "{\"ok\":true,\"id\":$NID,\"msg\":\"NodeMCU wiped and rebooting into setup AP\"}"
fi

# ================================================================
# POST ?action=nodemcu_reboot  body: id
# Sends an authenticated reboot command to any NodeMCU unit (#1 or #2+):
#   1. GET /nonce          → fresh single-use nonce
#   2. GET /reboot?token   → token = md5(PSK:nonce:reboot)
# ================================================================
if qs_has "action=nodemcu_reboot"; then
    read_body
    NID=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*id=\([^&]*\).*/\1/p' | $BB tr -cd '0-9')
    [ -z "$NID" ] && err_json "missing_id"

    _nodemcu_conn "$NID"
    [ -n "$NIP" ] && [ -n "$CPSK" ] || err_json "coin_not_configured"

    # Step 1: Get fresh one-time nonce
    NONCE_RESP=$(wget -q -T 5 -O - "http://${NIP}:${NPT}/nonce" 2>/dev/null)
    NONCE=$($BB echo "$NONCE_RESP" | $BB grep -o '"nonce":"[^"]*"' | awk -F'"' '{print $4}')
    [ -n "$NONCE" ] || err_json "nodemcu_offline"

    # Step 2: Sign — md5(PSK:nonce:reboot)
    TOKEN=$(printf '%s' "${CPSK}:${NONCE}:reboot" | md5sum | awk '{print $1}')

    # Step 3: Send signed request
    RESP=$(wget -q -T 5 -O - "http://${NIP}:${NPT}/reboot?token=${TOKEN}" 2>/dev/null)
    if printf '%s' "$RESP" | $BB grep -q '"error":"busy"'; then
        err_json "busy"
    fi
    printf '%s' "$RESP" | $BB grep -q '"ok":true' || err_json "reboot_failed"

    ok_json "{\"ok\":true,\"id\":$NID,\"msg\":\"NodeMCU is rebooting\"}"
fi

# ================================================================
# GET ?action=nodemcu_portal_check
# Before the gateway or the portal port is changed: which NodeMCUs will get the new
# address by themselves ("auto"), and which are off or have an older firmware.
# ================================================================
if qs_has "action=nodemcu_portal_check"; then
    OUT=$(sh /lmepisowifi/hotspot/nodemcu_portal.sh check 2>/dev/null)
    [ -n "$OUT" ] || OUT='{"ok":true,"units":[]}'
    ok_json "$OUT"
fi

# ================================================================
# GET ?action=nodemcu_status  body/query: id
# Queries live firmware version and actual CPU frequency from the unit:
# ================================================================
if qs_has "action=nodemcu_status"; then
    NID=$(printf '%s' "$QS" | $BB sed -n 's/.*id=\([^&]*\).*/\1/p' | $BB tr -cd '0-9')
    [ -z "$NID" ] && NID="1"

    _nodemcu_conn "$NID"
    [ -n "$NIP" ] || err_json "not_found"

    RESP=$(wget -q -T 2 -O - "http://${NIP}:${NPT}/version" 2>/dev/null)
    if [ -n "$RESP" ] && printf '%s' "$RESP" | $BB grep -q '"ok":true'; then
        ok_json "$RESP"
    else
        ok_json "{\"ok\":false,\"online\":false}"
    fi
fi

# ================================================================
# POST ?action=nodemcu_setfreq  body: id, freq (80 or 160)
# Pushes a signed CPU-frequency change to one NodeMCU unit and reboots it
# to apply it. Same two-step signed handshake as action=coin_reset above,
# just targeting the firmware's /setfreq endpoint instead of /reset, and
# resolved against ANY configured unit (not just the primary) via
# _nodemcu_conn — see that function above for the id|title|ip|mac|port|psk|
# enabled row format for units #2+.
#   1. GET /nonce                → fresh single-use nonce
#   2. GET /setfreq?freq&token   → token = md5(PSK:nonce:freq:setfreq)
# ================================================================
if qs_has "action=nodemcu_setfreq"; then
    read_body
    NID=$(printf '%s'  "$POST_DATA" | $BB sed -n 's/.*id=\([^&]*\).*/\1/p'   | $BB tr -cd '0-9')
    FREQ=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*freq=\([^&]*\).*/\1/p' | $BB tr -cd '0-9')
    [ -z "$NID" ] && err_json "missing_id"
    [ "$FREQ" = "80" ] || [ "$FREQ" = "160" ] || err_json "bad_freq"

    _nodemcu_conn "$NID"
    [ -n "$NIP" ] && [ -n "$CPSK" ] || err_json "coin_not_configured"

    # Step 1: fresh one-time nonce
    NONCE_RESP=$(wget -q -T 5 -O - "http://${NIP}:${NPT}/nonce" 2>/dev/null)
    NONCE=$($BB echo "$NONCE_RESP" | $BB grep -o '"nonce":"[^"]*"' | awk -F'"' '{print $4}')
    [ -n "$NONCE" ] || err_json "nodemcu_offline"

    # Step 2: sign — md5(PSK:nonce:freq:setfreq)
    TOKEN=$(printf '%s' "${CPSK}:${NONCE}:${FREQ}:setfreq" | md5sum | awk '{print $1}')

    # Step 3: send signed request
    RESP=$(wget -q -T 5 -O - "http://${NIP}:${NPT}/setfreq?freq=${FREQ}&token=${TOKEN}" 2>/dev/null)
    if printf '%s' "$RESP" | $BB grep -q '"error":"busy"'; then
        err_json "busy"
    fi
    printf '%s' "$RESP" | $BB grep -q '"ok":true' || err_json "setfreq_failed"

    ok_json "{\"ok\":true,\"id\":$NID,\"freq\":$FREQ,\"msg\":\"NodeMCU rebooting at ${FREQ}MHz\"}"
fi

# ── WAN port safety check ─────────────────────────────────────────────────────
# PON_MODE=0 (RJ45 Ethernet WAN) puts the vendor WAN on the RJ45 LAN port picked
# by WAN_PHY_PORT: 0=ge1/eth0.2.0  1=ge2/eth0.3.0  2=ge3/eth0.4.0  3=ge4/eth0.5.0.
# lmehspt.sh skips that port at runtime; the Interfaces page must not offer it.
# Keep in sync with wan_claimed_lan_iface() in lmehspt.sh.
_wan_mib_val() {
    mib get "$1" 2>/dev/null | $BB grep '=' | $BB head -1 | $BB cut -d= -f2- | $BB tr -d ' \t\r\n'
}
wan_claimed_lan_iface() {
    local _pm _pp
    _pm=$(_wan_mib_val PON_MODE)
    [ "$_pm" = "0" ] || return 0
    _pp=$(_wan_mib_val WAN_PHY_PORT)
    case "$_pp" in
        0|1|2|3) echo "eth0.$((_pp + 2)).0" ;;
    esac
    return 0
}

# hs_iface_ok NAME: one that the hotspot can have (no WAN, no repeater, no part of the router itself)
hs_iface_ok() {
    case "$1" in
        lo|br*|sit*|ip6*|ppp*|tunl*|gre*|dummy*|mon.*|nas*|eth0|pwlan0) return 1 ;;
        eth0.*)
            case "$1" in
                eth0.2.0|eth0.3.0) ;;
                *) return 1 ;;
            esac
            ;;
        wlan*)
            [ "$(wlan_iface_disabled "$1")" = "1" ] && return 1
            [ "$(wlan_iface_is_client "$1")" = "1" ] && return 1
            ;;
    esac
    return 0
}

# ================================================================
# GET ?action=ifaces_get
# Returns available network interfaces + current config + live bridge members
# ================================================================
if qs_has "action=ifaces_get"; then
    load_coin_env
    HBR="${HOTSPOT_BR:-$(read_lmehspt_var HOTSPOT_BR)}"
    HBR="${HBR:-br1}"
    HIF="${HOTSPOT_INTERFACES:-$(read_lmehspt_var HOTSPOT_INTERFACES)}"
    PIP="${PORTAL_IP:-$(read_lmehspt_var PORTAL_IP)}"
    PPT="${PORTAL_PORT:-$(read_lmehspt_var PORTAL_PORT)}"

    HSP_RUNNING="false"; hotspot_running && HSP_RUNNING="true"

    # Port the vendor WAN has claimed (PON_MODE=0 + WAN_PHY_PORT), if any
    WAN_PORT_IF=$(wan_claimed_lan_iface)

    # --- Bridge members (live kernel state) ---
    BRIDGE_MEMBERS="["
    BM_SEP=""
    for ifpath in /sys/class/net/"$HBR"/brif/*; do
        [ -e "$ifpath" ] || continue
        bm=$(basename "$ifpath")
        bm_mac=$(cat "/sys/class/net/$bm/address" 2>/dev/null)
        bm_op=$(cat "/sys/class/net/$bm/operstate" 2>/dev/null)
        bm_up="false"
        [ "$bm_op" = "up" ] && bm_up="true"
        BRIDGE_MEMBERS="${BRIDGE_MEMBERS}${BM_SEP}{\"name\":\"$bm\",\"mac\":\"${bm_mac:-}\",\"up\":$bm_up}"
        BM_SEP=","
    done
    BRIDGE_MEMBERS="${BRIDGE_MEMBERS}]"

    # --- All available interfaces (filter lo/br/sit/ip6/ppp/etc.) ---
    IFACE_LIST="["
    IF_SEP=""
    for ifpath in /sys/class/net/*; do
        iface=$(basename "$ifpath")
        hs_iface_ok "$iface" || continue
        mac=$(cat "/sys/class/net/$iface/address" 2>/dev/null)
        op=$(cat  "/sys/class/net/$iface/operstate" 2>/dev/null)
        type_f=$(cat "/sys/class/net/$iface/type" 2>/dev/null)
        iface_type=""
        case "$iface" in wlan*) iface_type="WLAN" ;; eth*)  iface_type="Ethernet" ;; esac
        is_up="false"; [ "$op" = "up" ] && is_up="true"
        # Check if it's in the bridge right now
        in_bridge="false"
        [ -e "/sys/class/net/$HBR/brif/$iface" ] && in_bridge="true"
        is_wan="false"
        [ -n "$WAN_PORT_IF" ] && [ "$iface" = "$WAN_PORT_IF" ] && is_wan="true"
        IFACE_LIST="${IFACE_LIST}${IF_SEP}{\"name\":\"$iface\",\"mac\":\"${mac:-}\",\"type\":\"$iface_type\",\"up\":$is_up,\"in_bridge\":$in_bridge,\"wan_port\":$is_wan}"
        IF_SEP=","
    done
    IFACE_LIST="${IFACE_LIST}]"

    ok_json "{\"ok\":true,
\"hotspot_br\":\"$(esc_json "$HBR")\",
\"hotspot_interfaces\":\"$(esc_json "$HIF")\",
\"portal_ip\":\"$(esc_json "$PIP")\",
\"portal_port\":\"$(esc_json "$PPT")\",
\"hotspot_running\":$HSP_RUNNING,\"hotspot_starting\":$(hotspot_starting && echo true || echo false),
\"wan_port_iface\":\"$(esc_json "$WAN_PORT_IF")\",
\"bridge_members\":$BRIDGE_MEMBERS,
\"interfaces\":$IFACE_LIST}"
fi

# ================================================================
# POST ?action=ifaces_set  (form-encoded body)
# Updates HOTSPOT_BR, HOTSPOT_INTERFACES, PORTAL_IP, PORTAL_PORT
# ================================================================
if qs_has "action=ifaces_set"; then
    read_body

    fget() {
        printf '%s' "$POST_DATA" \
            | $BB tr '&' '\n' \
            | $BB grep "^$1=" \
            | $BB sed 's/^[^=]*=//' \
            | urldecode \
            | head -1
    }

    # Always the bridge that is there: the DHCP server, the WLAN pages and the vendor's rules all know it by this name. Another one stopped the hotspot.
    BR=$(read_lmehspt_var HOTSPOT_BR); BR="${BR:-br1}"; IF=$(fget hotspot_interfaces)
    PIP=$(fget portal_ip);  PPT=$(fget portal_port)

    [ -z "$BR" ] && err_json "missing_hotspot_br"
    [ -z "$IF" ] && err_json "missing_hotspot_interfaces"
    # Interface names go unquoted into brctl/iptables/ip and into the sourced
    # env files: kernel ifname charset only, <=15 chars each (IFNAMSIZ).
    env_val_safe "$BR" && printf '%s' "$BR" | $BB grep -qE '^[A-Za-z0-9._-]{1,15}$' \
        || err_json "invalid_hotspot_br"
    env_val_safe "$IF" && printf '%s' "$IF" | $BB grep -qE '^[A-Za-z0-9._-]{1,15}( [A-Za-z0-9._-]{1,15})*$' \
        || err_json "invalid_hotspot_interfaces"
    # Only what ifaces_get offers, or what is in the list already (a WiFi that is switched off for now, for example)
    _if_old=" $(read_lmehspt_var HOTSPOT_INTERFACES) "
    for _if in $IF; do
        case "$_if_old" in *" $_if "*) continue ;; esac
        [ -e "/sys/class/net/$_if" ] && hs_iface_ok "$_if" || err_json "iface_not_offered"
    done
    open_wifi_leaves "$_if_old" "$IF" && err_json "open_wifi_needs_security"
    # Refuse to newly bind the RJ45 port the vendor WAN is running on — the
    # hotspot and the system would fight over it. A port that was already
    # configured before it became the WAN is allowed through unchanged: the
    # runtime guard in lmehspt.sh skips it, and keeping it listed lets it
    # rejoin the hotspot automatically if the WAN moves back to fiber.
    _wan_if=$(wan_claimed_lan_iface)
    if [ -n "$_wan_if" ]; then
        case " $IF " in
            *" $_wan_if "*)
                case " $(read_lmehspt_var HOTSPOT_INTERFACES) " in
                    *" $_wan_if "*) ;;
                    *) err_json "wan_port_in_use" ;;
                esac
                ;;
        esac
    fi
    [ -z "$PIP" ] || { env_val_safe "$PIP" && _valid_ipv4 "$PIP"; } || err_json "invalid_portal_ip"
    [ "$PPT" != 8080 ] || err_json "port_8080_used"          # this page's own port
    [ -z "$PPT" ] || cfg_val_ok PORTAL_PORT "$PPT" || err_json "invalid_portal_port"

    # Capture current values before overwriting — needed to detect changes
    OLD_PIP=$(read_lmehspt_var PORTAL_IP)
    OLD_PPT=$(read_lmehspt_var PORTAL_PORT)

    set_globals_var "HOTSPOT_INTERFACES" "$IF"
    # Once more, now that it is written (see hotspot_stop)
    if open_wifi_leaves "$_if_old" "$IF"; then
        _if_old=${_if_old# }; set_globals_var "HOTSPOT_INTERFACES" "${_if_old% }"; err_json "open_wifi_needs_security"
    fi
    set_globals_var "HOTSPOT_BR"         "$BR"
    set_lmehspt_var "HOTSPOT_BR"         "$BR"
    set_lmehspt_var "HOTSPOT_INTERFACES" "$IF"
    save_coin_env_var "HOTSPOT_BR"         "$BR"
    save_coin_env_var "HOTSPOT_INTERFACES" "$IF"

    [ -n "$PIP" ] && {
        set_lmehspt_var   "PORTAL_IP" "$PIP"
        save_coin_env_var "PORTAL_IP" "$PIP"
        set_globals_var   "PORTAL_IP" "$PIP"
    }
    [ -n "$PPT" ] && {
        set_lmehspt_var   "PORTAL_PORT" "$PPT"
        save_coin_env_var "PORTAL_PORT" "$PPT"
        set_globals_var   "PORTAL_PORT" "$PPT"
    }

    # Trigger a live portal IP/port apply when either value changed and
    # the hotspot watchdog is currently running.  The watchdog picks up
    # /tmp/hotspot_portal_ip_reload on its next tick (≤1 s) and calls
    # apply_portal_ip_change() which rebuilds firewall, DHCP, httpd, and
    # redirect.sh without requiring a full hotspot restart.
    _pip_changed=0; _ppt_changed=0
    [ -n "$PIP" ] && [ "$PIP" != "$OLD_PIP" ] && _pip_changed=1
    [ -n "$PPT" ] && [ "$PPT" != "$OLD_PPT" ] && _ppt_changed=1
    if hotspot_running && { [ "$_pip_changed" = "1" ] || [ "$_ppt_changed" = "1" ]; }; then
        printf '%s\n' "${PIP:-$OLD_PIP}" > /tmp/hotspot_portal_ip_new
        printf '%s\n' "${PPT:-$OLD_PPT}" > /tmp/hotspot_portal_port_new
        # Also stash the pre-change values. save_coin_env_var() above already
        # rewrote /tmp/coin_config.env with the NEW port, and the watchdog
        # re-sources that file every tick — so by the time it processes this
        # reload, its own $PORTAL_PORT may already equal the new port. Without
        # these _old files it has no reliable way left to know what to kill.
        printf '%s\n' "$OLD_PIP" > /tmp/hotspot_portal_ip_old
        printf '%s\n' "$OLD_PPT" > /tmp/hotspot_portal_port_old
        touch /tmp/hotspot_portal_ip_reload
    fi

    touch /tmp/hotspot_qos_reload
    ok_json "{\"ok\":true}"
fi

# ================================================================
# GET ?action=income   -> daily / monthly / yearly / total income
# ================================================================
if qs_has "action=income_reset"; then
    read_body
    WHICH=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*which=\([^&]*\).*/\1/p' | $BB tr -cd 'a-z')
    case "$WHICH" in
        daily|monthly|yearly|total|all) ;;
        *) err_json "bad_which" ;;
    esac
    OUT=$(/lmepisowifi/hotspot/income.sh reset "$WHICH" 2>/dev/null)
    [ -n "$OUT" ] || err_json "reset_failed"
    ok_json "$OUT"
fi

# GET ?action=income_days&from=YYYY-MM-DD&to=YYYY-MM-DD   -> sales per day; with from = to also per hour
if qs_has "action=income_days"; then
    _idf=$(printf '%s' "$QS" | $BB sed -n 's/.*[?&]from=\([0-9-]*\).*/\1/p'); _idt=$(printf '%s' "$QS" | $BB sed -n 's/.*[?&]to=\([0-9-]*\).*/\1/p')
    OUT=$(/lmepisowifi/hotspot/income.sh days "$_idf" "$_idt" 2>/dev/null)
    case "$OUT" in '{"ok":true'*) ok_json "$OUT" ;; *) err_json "bad_date" ;; esac
fi

if qs_has "action=income"; then
    OUT=$(/lmepisowifi/hotspot/income.sh get 2>/dev/null)
    [ -n "$OUT" ] || OUT='{"daily":0,"monthly":0,"yearly":0,"total":0,"day":"","month":"","year":"","synced":false}'
    ok_json "$OUT"
fi

# The Telegram / Discord alert and router-bot actions (notify_*, bot_templates_*, telegram_*) are in telegram.cgi.

# ================================================================
# GET ?action=hotspot_stats  -> running state + session count + income
# ================================================================
if qs_has "action=hotspot_stats"; then
    _running=false
    hotspot_running && _running=true
    count_lines "$SESSION_DATA"; _sessions=$_LINES
    _income=$(/lmepisowifi/hotspot/income.sh get 2>/dev/null)
    [ -n "$_income" ] || _income='{"daily":0,"monthly":0,"yearly":0,"total":0,"synced":false}'
    [ "$LME_ROLE" != user ] || user_sees hotspot-income || _income=null      # Home does not tell what the Income page is closed for
    # Data sessions (spec 2.6): "sessions" becomes time + data, and time_sessions / data_sessions are
    # added, only when data is relevant; otherwise this reply is byte-identical to today's.
    _dkeys_json=""
    if data_rel; then
        count_lines "${DATA_ACTIVE_FILE:-/tmp/data_active.txt}"; _dsess=$_LINES
        _dkeys_json=",\"time_sessions\":${_sessions},\"data_sessions\":${_dsess}"
        _sessions=$(( _sessions + _dsess ))
    fi
    ok_json "{\"running\":${_running},\"sessions\":${_sessions},\"income\":${_income}${_dkeys_json},\"currency\":\"$(esc_json "$(cur_get)")\"}"
fi

# ================================================================
# GET ?action=portal_disk_space  -> UBIFS size/used/avail/usable bytes
# usable_bytes = avail_bytes − 3 MB reserve (0 when at or below floor)
# ================================================================
if qs_has "action=portal_disk_space"; then
    _dfline=$($BB df -k /lmepisowifi 2>/dev/null | $BB awk 'NR==2')
    _dfl=$( echo "$_dfline" | $BB awk '{print $2+0}')
    _dfu=$( echo "$_dfline" | $BB awk '{print $3+0}')
    _dfa=$( echo "$_dfline" | $BB awk '{print $4+0}')
    _sz_b=$(( ${_dfl:-0} * 1024 ))
    _used_b=$(( ${_dfu:-0} * 1024 ))
    _avail_b=$(( ${_dfa:-0} * 1024 ))
    _reserve_b=3145728
    _usable_b=$(( _avail_b - _reserve_b ))
    [ "$_usable_b" -lt 0 ] && _usable_b=0
    ok_json "{\"ok\":true,\"size_bytes\":${_sz_b},\"used_bytes\":${_used_b},\"avail_bytes\":${_avail_b},\"usable_bytes\":${_usable_b},\"reserve_bytes\":${_reserve_b}}"
fi

# ================================================================
# GET ?action=portal_get  -> title, brand, logo, promos[]
# ================================================================
if qs_has "action=portal_get"; then
    PCFG="$HDATA/portal.env"
    PORTAL_TITLE="lmepisowifi"; PORTAL_BRAND="beta"; PORTAL_LOGO="/img/favicon.ico"
    PORTAL_FOOTER="Your device is identified by MAC address. Vouchers are single-use."
    [ -f "$PCFG" ] && . "$PCFG" 2>/dev/null
    # Build promos JSON — detect which promo1..5 files exist
    _pj=""
    for _n in 1 2 3 4 5; do
        for _e in jpg jpeg png gif webp; do
            if [ -f "/lmepisowifi/hotspot/img/promo${_n}.${_e}" ]; then
                _pj="${_pj},\"/img/promo${_n}.${_e}\""
                break
            fi
        done
    done
    # Build audio paths — detect bg_music, coin_sound, and insert_bg_music
    _bg=""; _cs=""; _ins_bg=""
    for _e in ogg wav mp3; do
        if [ -f "/lmepisowifi/hotspot/audio/bg_music.${_e}" ]; then
            _bg="/audio/bg_music.${_e}"; break
        fi
    done
    for _e in ogg wav mp3; do
        if [ -f "/lmepisowifi/hotspot/audio/coin_sound.${_e}" ]; then
            _cs="/audio/coin_sound.${_e}"; break
        fi
    done
    for _e in ogg wav mp3; do
        if [ -f "/lmepisowifi/hotspot/audio/insert_bg_music.${_e}" ]; then
            _ins_bg="/audio/insert_bg_music.${_e}"; break
        fi
    done
    ok_json "{\"ok\":true,\"title\":\"$(esc_json "$PORTAL_TITLE")\",\"brand\":\"$(esc_json "$PORTAL_BRAND")\",\"logo\":\"$(esc_json "$PORTAL_LOGO")\",\"promos\":[${_pj#,}],\"bg_music\":\"$(esc_json "$_bg")\",\"coin_sound\":\"$(esc_json "$_cs")\",\"insert_bg_music\":\"$(esc_json "$_ins_bg")\",\"footer\":\"$(esc_json "$PORTAL_FOOTER")\",\"currency\":\"$(esc_json "$(cur_get)")\"}"
fi

# ================================================================
# POST ?action=portal_set  body: title=&brand=&reset_logo=0|1
# Writes title/brand to portal.env; optionally resets logo to default
# ================================================================
if qs_has "action=portal_set"; then
    read_body

    fget() {
        printf '%s' "$POST_DATA" \
            | $BB tr '&' '\n' \
            | $BB grep "^$1=" \
            | $BB sed 's/^[^=]*=//' \
            | urldecode \
            | head -1
    }
    san_txt() { printf '%s' "$1" | $BB tr -d '\001-\037\177"\\`$<>'; }      # what a quoted value of a sourced file cannot hold; "&" and ";" can

    PCFG="$HDATA/portal.env"
    PORTAL_TITLE="lmepisowifi"; PORTAL_BRAND="beta"; PORTAL_LOGO="/img/favicon.ico"
    PORTAL_FOOTER="Your device is identified by MAC address. Vouchers are single-use."
    [ -f "$PCFG" ] && . "$PCFG" 2>/dev/null

    NEW_TITLE=$(utf8_cut 64 "$(san_txt "$(fget title)")")
    NEW_BRAND=$(utf8_cut 32 "$(san_txt "$(fget brand)")")
    NEW_FOOTER=$(utf8_cut 200 "$(san_txt "$(fget footer)")")
    RESET_LOGO=$(fget reset_logo)
    [ -n "$NEW_TITLE" ] && PORTAL_TITLE="$NEW_TITLE"
    [ -n "$NEW_BRAND" ] && PORTAL_BRAND="$NEW_BRAND"
    # An empty footer clears it; "Reset logo" sends none, and that keeps it
    printf '%s' "$POST_DATA" | $BB tr '&' '\n' | $BB grep -q '^footer=' && PORTAL_FOOTER="$NEW_FOOTER"
    [ "$RESET_LOGO" = "1" ] && { PORTAL_LOGO="/img/favicon.ico"; rm -f /lmepisowifi/hotspot/img/portal_logo.* 2>/dev/null; }

    # Currency symbol: optional, so a page that does not send it never resets it.
    # Rejected (not silently trimmed) when it holds a space, a control character or one of
    # " ' \ ` < > & | ; % * + = (it ends up in JSON, HTML text and Telegram templates),
    # or when it is longer than 12 bytes (4 characters of 3 bytes). Empty = back to the peso sign.
    SET_CUR=0; NEW_CUR=""
    if printf '%s' "$POST_DATA" | $BB tr '&' '\n' | $BB grep -q '^currency='; then
        SET_CUR=1
        _cur_raw=$(fget currency)
        NEW_CUR=$(printf '%s' "$_cur_raw" | $BB tr -d '\001-\040\042\045-\047\052\053\073-\076\134\140\174\177')
        [ "$NEW_CUR" = "$_cur_raw" ] || err_json "bad_currency"
        [ "$(printf '%s' "$NEW_CUR" | $BB wc -c | $BB tr -cd '0-9')" -le 12 ] || err_json "currency_too_long"
    fi

    mkdir -p "$HDATA"
    { printf 'PORTAL_TITLE="%s"\n' "$PORTAL_TITLE"
      printf 'PORTAL_BRAND="%s"\n' "$PORTAL_BRAND"
      printf 'PORTAL_LOGO="%s"\n'  "$PORTAL_LOGO"
      printf 'PORTAL_FOOTER="%s"\n' "$PORTAL_FOOTER"; } > "$PCFG.tmp"
    $BB mv "$PCFG.tmp" "$PCFG"
    if [ "$SET_CUR" = "1" ]; then
        if [ -n "$NEW_CUR" ]; then
            { printf '%s\n' "$NEW_CUR" > "$HDATA/portal_currency.tmp" \
                && $BB mv "$HDATA/portal_currency.tmp" "$HDATA/portal_currency"; } 2>/dev/null \
                || { rm -f "$HDATA/portal_currency.tmp"; err_json "write_failed"; }
        else
            rm -f "$HDATA/portal_currency"
        fi
    fi
    ok_json "{\"ok\":true,\"currency\":\"$(esc_json "$(cur_get)")\"}"
fi

# ================================================================
# POST ?action=portal_upload
# body: img_slot=logo|promo1..promo5 & img_ext=jpg|png|... & img_data=<base64>
# logo   -> saves portal_logo.<ext>, updates portal.env PORTAL_LOGO
# promoN -> saves promoN.<ext> (removes old promoN.* first), no portal.env change
# ================================================================
if qs_has "action=portal_upload"; then
    read_body

    fget() {
        printf '%s' "$POST_DATA" \
            | $BB tr '&' '\n' \
            | $BB grep "^$1=" \
            | $BB sed 's/^[^=]*=//' \
            | urldecode \
            | head -1
    }

    SLOT=$(fget img_slot | $BB tr -cd 'a-z0-9')
    EXT=$( fget img_ext  | $BB tr -cd 'a-z0-9' | $BB cut -c1-5)
    
    # Bypassing the slow character-by-character awk urldecode for the massive base64 payload.
    # Base64 only percent-encodes +, /, and = which we can decode instantly using sed.
    B64=$(printf '%s' "$POST_DATA" \
        | $BB tr '&' '\n' \
        | $BB grep "^img_data=" \
        | b64_field img_data)

    case "$SLOT" in logo|promo1|promo2|promo3|promo4|promo5) ;; *) err_json "bad_slot" ;; esac
    case "$EXT"  in jpg|jpeg|png|ico|gif|webp) ;; *) err_json "bad_ext" ;; esac
    [ -z "$B64" ] && err_json "no_data"

    case "$SLOT" in
        logo)
            DEST="/lmepisowifi/hotspot/img/portal_logo.${EXT}"
            ;;
        promo*)
            PNUM="${SLOT#promo}"
            DEST="/lmepisowifi/hotspot/img/promo${PNUM}.${EXT}"
            ;;
    esac

    # Disk-space guard: reject before writing if the file would breach the 3 MB floor
    # B64 chars × 3/4 ≈ decoded bytes (slight overestimate — safe to use for comparison)
    _img_avkb=$($BB df -k /lmepisowifi 2>/dev/null | $BB awk 'NR==2 {print $4+0}')
    _img_avail=$(( ${_img_avkb:-0} * 1024 ))
    _img_b64len=$(printf '%s' "$B64" | $BB wc -c | $BB tr -cd '0-9')
    _img_fsize=$(( (${_img_b64len:-0} * 3 + 3) / 4 ))
    [ $(( _img_avail - _img_fsize )) -lt 3145728 ] && err_json "insufficient_space"

    if ! printf '%s' "$B64" | $BB base64 -d > "${DEST}.tmp" 2>/dev/null; then
        printf '%s' "$B64" | openssl enc -d -base64 -A > "${DEST}.tmp" 2>/dev/null \
            || { rm -f "${DEST}.tmp"; err_json "decode_failed"; }
    fi
    [ -s "${DEST}.tmp" ] && $BB mv "${DEST}.tmp" "$DEST" || { rm -f "${DEST}.tmp"; err_json "write_failed"; }
    # The new one is there: now the old one with another ending goes
    for _old in "${DEST%.*}".*; do [ "$_old" = "$DEST" ] || rm -f "$_old" 2>/dev/null; done

    # Only logo upload needs portal.env update
    if [ "$SLOT" = "logo" ]; then
        IMG_PATH="/img/portal_logo.${EXT}"
        PCFG="$HDATA/portal.env"
        PORTAL_TITLE="lmepisowifi"; PORTAL_BRAND="beta"; PORTAL_LOGO="/img/favicon.ico"
        PORTAL_FOOTER="Your device is identified by MAC address. Vouchers are single-use."
        [ -f "$PCFG" ] && . "$PCFG" 2>/dev/null
        PORTAL_LOGO="$IMG_PATH"
        mkdir -p "$HDATA"
        { printf 'PORTAL_TITLE="%s"\n' "$PORTAL_TITLE"
          printf 'PORTAL_BRAND="%s"\n' "$PORTAL_BRAND"
          printf 'PORTAL_LOGO="%s"\n'  "$PORTAL_LOGO"
          printf 'PORTAL_FOOTER="%s"\n' "$PORTAL_FOOTER"; } > "$PCFG.tmp"
        $BB mv "$PCFG.tmp" "$PCFG"
        ok_json "{\"ok\":true,\"path\":\"$(esc_json "$IMG_PATH")\"}"
    else
        IMG_PATH="/img/promo${PNUM}.${EXT}"
        ok_json "{\"ok\":true,\"path\":\"$(esc_json "$IMG_PATH")\"}"
    fi
fi

# ================================================================
# The operator's own portal page (Hotspot > Portal > Your Own Page)
#   GET  ?action=own_info                 -> {ok,on,free,files:[{name,size}]}
#   POST ?action=own_put&name=N   body: the file itself
#   POST ?action=own_del&name=N
#   POST ?action=own_set&on=0|1           needs an index.html
#   GET  ?action=own_get&name=N           -> the file; &std=portal|simple -> the built-in page, or the small example
# The files are in hotspot_data/custom_portal: hotspot/ is replaced by an update. hotspot/custom is a link to it, so the portal's web server has
# them as /custom/N. That server only runs what is in /cgi-bin/, so a file from here is never executed.
# ================================================================
case "$_ACT_PRE" in own_*)
    OWN_DIR="$HDATA/custom_portal"; OWN_ON="$HDATA/custom_portal.on"; OWN_LINK=/lmepisowifi/hotspot/custom
    OWN_NAME=""; case "&$QUERY_STRING" in *"&name="*) OWN_NAME="&$QUERY_STRING"; OWN_NAME=${OWN_NAME#*"&name="}; OWN_NAME=${OWN_NAME%%&*} ;; esac
    if [ -n "$OWN_NAME" ]; then
        case "$OWN_NAME" in [.]*|*[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-]*) err_json "bad_name" ;; esac
        [ "${#OWN_NAME}" -le 64 ] || err_json "bad_name"
    fi
    case "$_ACT_PRE" in own_put|own_del) [ -n "$OWN_NAME" ] || err_json "bad_name" ;; esac
    case "$_ACT_PRE" in own_put|own_del|own_set) [ "$REQUEST_METHOD" = POST ] || err_json "bad_method" ;; esac
    own_link() { [ -e "$OWN_LINK/." ] || { rm -f "$OWN_LINK" 2>/dev/null; ln -s ../hotspot_data/custom_portal "$OWN_LINK" 2>/dev/null; }; }

    case "$_ACT_PRE" in
    own_info)
        _ow_l=""
        for _ow_f in "$OWN_DIR"/*; do
            [ -f "$_ow_f" ] || continue
            _ow_s=$($BB wc -c < "$_ow_f" 2>/dev/null | $BB tr -cd '0-9')
            _ow_l="$_ow_l,{\"name\":\"$(esc_json "${_ow_f##*/}")\",\"size\":${_ow_s:-0}}"
        done
        _ow_a=$($BB df -k /lmepisowifi 2>/dev/null | $BB awk 'NR==2 {print $4+0}'); _ow_a=$(( ${_ow_a:-0} - 3072 )); [ "$_ow_a" -lt 0 ] && _ow_a=0
        _ow_o=false; [ -f "$OWN_ON" ] && [ -s "$OWN_DIR/index.html" ] && _ow_o=true
        ok_json "{\"ok\":true,\"on\":$_ow_o,\"free\":$(( _ow_a * 1024 )),\"files\":[${_ow_l#,}]}" ;;
    own_put)
        case "$OWN_NAME" in *.html|*.htm|*.css|*.js|*.json|*.png|*.jpg|*.jpeg|*.gif|*.webp|*.svg|*.ico|*.woff|*.woff2|*.ttf|*.mp3|*.ogg|*.wav) ;;
            *.HTML|*.HTM|*.CSS|*.JS|*.PNG|*.JPG|*.JPEG|*.GIF|*.WEBP|*.SVG|*.ICO|*.MP3) ;; *) err_json "bad_type" ;; esac
        { [ "${#CONTENT_LENGTH}" -le 7 ] && [ "$CONTENT_LENGTH" -le 4194304 ]; } || err_json "too_large"
        [ "$CONTENT_LENGTH" -gt 0 ] || err_json "cut_short"
        _ow_a=$($BB df -k /lmepisowifi 2>/dev/null | $BB awk 'NR==2 {print $4+0}')
        [ $(( ${_ow_a:-0} - CONTENT_LENGTH / 1024 )) -lt 3072 ] && err_json "insufficient_space"
        mkdir -p "$OWN_DIR" 2>/dev/null
        if [ ! -e "$OWN_DIR/$OWN_NAME" ]; then
            _ow_n=0; for _ow_f in "$OWN_DIR"/*; do _ow_n=$((_ow_n + 1)); done
            [ "$_ow_n" -lt 40 ] || err_json "too_many"
        fi
        _ow_t="$OWN_DIR/.up.$$"
        $BB head -c "$CONTENT_LENGTH" > "$_ow_t" 2>/dev/null
        _ow_s=$($BB wc -c < "$_ow_t" 2>/dev/null | $BB tr -cd '0-9')
        [ "$_ow_s" = "$CONTENT_LENGTH" ] || { rm -f "$_ow_t"; err_json "cut_short"; }
        $BB chmod 644 "$_ow_t" 2>/dev/null
        $BB mv -f "$_ow_t" "$OWN_DIR/$OWN_NAME" 2>/dev/null || { rm -f "$_ow_t"; err_json "write_failed"; }
        own_link; $BB sync
        ok_json '{"ok":true}' ;;
    own_del)
        rm -f "$OWN_DIR/$OWN_NAME" 2>/dev/null
        [ -s "$OWN_DIR/index.html" ] || rm -f "$OWN_ON"
        ok_json '{"ok":true}' ;;
    own_set)
        case "&$QUERY_STRING&" in
            *"&on=1&"*) [ -s "$OWN_DIR/index.html" ] || err_json "no_page"; own_link; [ -s "$OWN_LINK/index.html" ] && : > "$OWN_ON" || err_json "write_failed" ;;
            *) rm -f "$OWN_ON" ;;
        esac
        ok_json '{"ok":true}' ;;
    own_get)
        case "&$QUERY_STRING&" in *"&std=portal&"*) _ow_f=/lmepisowifi/hotspot/index.html; OWN_NAME=portal.html ;;
            *"&std=simple&"*) _ow_f=/lmepisowifi/hotspot/examples/simple-portal.html; OWN_NAME=simple-portal.html ;;
            *) _ow_f="$OWN_DIR/$OWN_NAME" ;; esac
        { [ -n "$OWN_NAME" ] && [ -f "$_ow_f" ]; } || err_json "not_found"
        # always a download, never a page of the admin address: a script in it would run with the admin's session
        printf 'Status: 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Disposition: attachment; filename="%s"\r\nX-Content-Type-Options: nosniff\r\nCache-Control: no-store\r\n\r\n' "$OWN_NAME"
        cat "$_ow_f"; exit 0 ;;
    esac
    err_json "bad_action" ;;
esac

# ================================================================
# POST ?action=portal_clear_promo  body: promo_slot=promo1..promo5
# Removes the promo image file(s) for the given slot
# ================================================================
if qs_has "action=portal_clear_promo"; then
    read_body
    fget() {
        printf '%s' "$POST_DATA" \
            | $BB tr '&' '\n' \
            | $BB grep "^$1=" \
            | $BB sed 's/^[^=]*=//' \
            | urldecode \
            | head -1
    }
    SLOT=$(fget promo_slot | $BB tr -cd 'a-z0-9')
    case "$SLOT" in promo1|promo2|promo3|promo4|promo5) ;; *) err_json "bad_slot" ;; esac
    PNUM="${SLOT#promo}"
    rm -f "/lmepisowifi/hotspot/img/promo${PNUM}".* 2>/dev/null
    ok_json "{\"ok\":true}"
fi

# ================================================================
# POST ?action=portal_audio_upload
# body: audio_slot=bg_music|coin_sound & audio_ext=mp3|ogg|wav & audio_data=<base64>
# Saves audio to /lmepisowifi/hotspot/audio/<slot>.<ext>
# ================================================================
if qs_has "action=portal_audio_upload"; then
    read_body

    fget() {
        printf '%s' "$POST_DATA" \
            | $BB tr '&' '\n' \
            | $BB grep "^$1=" \
            | $BB sed 's/^[^=]*=//' \
            | urldecode \
            | head -1
    }

    SLOT=$(fget audio_slot | $BB tr -cd 'a-z_')
    EXT=$( fget audio_ext  | $BB tr -cd 'a-z0-9' | $BB cut -c1-4)

    # Base64: only +, /, = and = need re-encoding
    B64=$(printf '%s' "$POST_DATA" \
        | $BB tr '&' '\n' \
        | $BB grep "^audio_data=" \
        | b64_field audio_data)

    case "$SLOT" in bg_music|coin_sound|insert_bg_music) ;; *) err_json "bad_slot" ;; esac
    case "$EXT"  in mp3|ogg|wav)         ;; *) err_json "bad_ext"  ;; esac
    [ -z "$B64" ] && err_json "no_data"

    mkdir -p /lmepisowifi/hotspot/audio
    DEST="/lmepisowifi/hotspot/audio/${SLOT}.${EXT}"

    # Disk-space guard: reject before writing if the file would breach the 3 MB floor
    _aud_avkb=$($BB df -k /lmepisowifi 2>/dev/null | $BB awk 'NR==2 {print $4+0}')
    _aud_avail=$(( ${_aud_avkb:-0} * 1024 ))
    _aud_b64len=$(printf '%s' "$B64" | $BB wc -c | $BB tr -cd '0-9')
    _aud_fsize=$(( (${_aud_b64len:-0} * 3 + 3) / 4 ))
    [ $(( _aud_avail - _aud_fsize )) -lt 3145728 ] && err_json "insufficient_space"

    if ! printf '%s' "$B64" | $BB base64 -d > "${DEST}.tmp" 2>/dev/null; then
        printf '%s' "$B64" | openssl enc -d -base64 -A > "${DEST}.tmp" 2>/dev/null \
            || { rm -f "${DEST}.tmp"; err_json "decode_failed"; }
    fi
    [ -s "${DEST}.tmp" ] && $BB mv "${DEST}.tmp" "$DEST" || { rm -f "${DEST}.tmp"; err_json "write_failed"; }
    for _old in "${DEST%.*}".*; do [ "$_old" = "$DEST" ] || rm -f "$_old" 2>/dev/null; done
    aud_mark "$SLOT" 0

    ok_json "{\"ok\":true,\"path\":\"/audio/${SLOT}.${EXT}\"}"
fi

# ================================================================
# POST ?action=portal_audio_clear  body: audio_slot=bg_music|coin_sound
# Removes the audio file for the given slot
# ================================================================
if qs_has "action=portal_audio_clear"; then
    read_body
    fget() {
        printf '%s' "$POST_DATA" \
            | $BB tr '&' '\n' \
            | $BB grep "^$1=" \
            | $BB sed 's/^[^=]*=//' \
            | urldecode \
            | head -1
    }
    SLOT=$(fget audio_slot | $BB tr -cd 'a-z_')
    case "$SLOT" in bg_music|coin_sound|insert_bg_music) ;; *) err_json "bad_slot" ;; esac
    rm -f "/lmepisowifi/hotspot/audio/${SLOT}".* 2>/dev/null
    aud_mark "$SLOT" 1
    ok_json "{\"ok\":true}"
fi

# ================================================================
# GET ?action=sound_catalog[&refresh=1]
# Lists the portal sounds published in the repo's sounds.txt manifest and
# flags the one currently installed for its slot (matched by sha256). Every
# sound carries its own "slot" (bg_music | insert_bg_music | coin_sound), so
# the page can keep background music and coin sounds in separate pickers.
# The work lives in hotspot/sound_ctl.sh.
# ================================================================
if qs_has "action=sound_catalog"; then
    SOUND_CTL="/lmepisowifi/hotspot/sound_ctl.sh"
    [ -f "$SOUND_CTL" ] || err_json "sound_ctl_missing"
    _sc_arg=""
    echo "$QS" | $BB grep -q "refresh=1" && _sc_arg="refresh"
    _sc_out=$(sh "$SOUND_CTL" catalog $_sc_arg 2>/dev/null)
    [ -n "$_sc_out" ] || err_json "sound_ctl_failed"
    ok_json "$_sc_out"
fi

# ================================================================
# POST ?action=sound_select
# body: audio_slot=bg_music|insert_bg_music|coin_sound & sound_id=<id from sounds.txt>
# Downloads the library sound, verifies its sha256 against sounds.txt and
# installs it to /lmepisowifi/hotspot/audio/<slot>.<ext> — the same place
# portal_audio_upload writes — replacing whatever the slot had.
# ================================================================
if qs_has "action=sound_select"; then
    read_body
    fget() {
        printf '%s' "$POST_DATA" \
            | $BB tr '&' '\n' \
            | $BB grep "^$1=" \
            | $BB sed 's/^[^=]*=//' \
            | urldecode \
            | head -1
    }
    SLOT=$(fget audio_slot | $BB tr -cd 'a-z_')
    SID=$(fget sound_id | $BB tr -cd 'a-z0-9_-' | $BB cut -c1-48)
    case "$SLOT" in bg_music|coin_sound|insert_bg_music) ;; *) err_json "bad_slot" ;; esac
    [ -n "$SID" ] || err_json "bad_id"
    SOUND_CTL="/lmepisowifi/hotspot/sound_ctl.sh"
    [ -f "$SOUND_CTL" ] || err_json "sound_ctl_missing"
    _sc_out=$(sh "$SOUND_CTL" select "$SLOT" "$SID" 2>/dev/null)
    [ -n "$_sc_out" ] || err_json "sound_ctl_failed"
    case "$_sc_out" in *'"ok":true'*) aud_mark "$SLOT" 0 ;; esac
    ok_json "$_sc_out"
fi

# ================================================================
# POST ?action=anti_tether_set   body: enabled=1|0
# Enables or disables anti-tethering (TTL-based blocking of shared
# sessions). The setting is only SAVED here: runtime (coin_config.env, which
# the hotspot watchdog re-sources every tick), lmehspt.sh, and the persistent
# globals.env (which wins at the next start and survives an OTA). The
# watchdog's hot-toggle then runs the same setup_anti_tether /
# teardown_anti_tether as at start, within about a second; with the hotspot
# stopped the saved value is applied by the next Start.
# This handler used to build its own mangle chain (HOTSPOT_AT: DROP every
# forwarded packet with TTL below 64). FORWARD sees the TTL after the router's
# decrement, so an ordinary TTL-64 client arrives at 63 and was dropped too:
# switching the toggle ON cut the internet for those clients while 10.0.0.1
# (INPUT, not FORWARD) stayed reachable. The chain is removed below in case an
# earlier version of this handler left it.
# ================================================================
if qs_has "action=anti_tether_set"; then
    read_body
    VAL=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*enabled=\([^&]*\).*/\1/p')
    HBR="${HOTSPOT_BR:-$(read_lmehspt_var HOTSPOT_BR)}"
    HBR="${HBR:-br1}"
    AT_CHAIN="HOTSPOT_AT"
    _at_i=0
    while [ "$_at_i" -lt 8 ] && iptables -t mangle -D FORWARD -i "$HBR" -j "$AT_CHAIN" 2>/dev/null; do
        _at_i=$((_at_i + 1))
    done
    iptables -t mangle -F "$AT_CHAIN" 2>/dev/null
    iptables -t mangle -X "$AT_CHAIN" 2>/dev/null
    if [ "$VAL" = "1" ]; then
        save_coin_env_var "ANTI_TETHER" "1"
        set_lmehspt_var   "ANTI_TETHER" "1"
        set_globals_var   "ANTI_TETHER" "1"
        ok_json "{\"ok\":true,\"anti_tether\":true}"
    else
        save_coin_env_var "ANTI_TETHER" "0"
        set_lmehspt_var   "ANTI_TETHER" "0"
        set_globals_var   "ANTI_TETHER" "0"
        ok_json "{\"ok\":true,\"anti_tether\":false}"
    fi
fi

# ================================================================
# Portal themes
#
# A theme is a folder hotspot/themes/<id>/ holding theme.info (name, blurb,
# swatch colours) and, for anything other than the stock look, theme.css —
# see THEMES.md. hotspot/index.html loads the chosen theme's stylesheet from
# /cgi-bin/portal_theme.sh as its OWN <link>, so a theme can only restyle the
# page, never replace it, and the portal drops it again by itself if it ever
# hides a control (same safety net as the custom CSS below, which still loads
# AFTER the theme and so can tweak it).
#
# The choice is one line — the theme id — in hotspot_data/portal_theme. That
# survives OTA / module reinstalls (they re-lay hotspot/, not hotspot_data/),
# and is deliberately NOT a portal.env key: portal_set and the logo upload
# rewrite portal.env from scratch, which would silently reset the theme.
#
#   GET  ?action=portal_theme_list  -> {ok,current,themes:[{id,name,description,
#                                       author,license,swatch:["#rrggbb",..]}]}
#   POST ?action=portal_theme_set   body: theme=<id>     ("default" = stock look)
# ================================================================
PTHEME_DIR="/lmepisowifi/hotspot/themes"
PTHEME_SEL="$HDATA/portal_theme"

# ptheme_usable ID — same test the portal applies (portal_config.sh /
# portal_theme.sh), so the admin can never pick something that would render
# as the stock look. "default" restyles nothing and is always available.
ptheme_usable() {
    case "$1" in ""|*[!a-z0-9_-]*) return 1 ;; esac
    [ "${#1}" -le 32 ] || return 1
    [ "$1" = "default" ] && return 0
    [ -f "$PTHEME_DIR/$1/theme.info" ] && [ -f "$PTHEME_DIR/$1/theme.css" ]
}

# ptheme_raw — the saved id, sanitised but NOT checked against the folders.
ptheme_raw() {
    [ -f "$PTHEME_SEL" ] || return 0
    $BB head -n1 "$PTHEME_SEL" 2>/dev/null | $BB tr -cd 'a-z0-9_-' | $BB cut -c1-32
}

# ptheme_field FILE KEY MAXLEN — one theme.info value, trimmed, control
# characters dropped (esc_json is applied by the caller).
ptheme_field() {
    $BB sed -n "s/^$2=//p" "$1" 2>/dev/null | $BB head -n1 | $BB tr -d '\000-\037' \
        | $BB cut -c1-"$3" | $BB sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

# ptheme_swatch CSV — up to four #rgb / #rrggbb colours as a JSON array body.
ptheme_swatch() {
    printf '%s' "$1" | $BB tr ',' '\n' | $BB sed 's/^[[:space:]]*//;s/[[:space:]]*$//' \
        | $BB grep -E '^#([0-9a-fA-F]{3}|[0-9a-fA-F]{6})$' | $BB head -n4 \
        | $BB sed 's/.*/"&"/' | $BB tr '\n' ',' | $BB sed 's/,$//'
}

# ptheme_json ID — the list entry for one theme.
ptheme_json() {
    _pj_inf="$PTHEME_DIR/$1/theme.info"
    _pj_name=""; _pj_desc=""; _pj_auth=""; _pj_lic=""; _pj_sw=""
    if [ -f "$_pj_inf" ]; then
        _pj_name=$(ptheme_field "$_pj_inf" name 40)
        _pj_desc=$(ptheme_field "$_pj_inf" description 240)
        _pj_auth=$(ptheme_field "$_pj_inf" author 40)
        _pj_lic=$(ptheme_field "$_pj_inf" license 40)
        _pj_sw=$(ptheme_swatch "$(ptheme_field "$_pj_inf" swatch 80)")
    fi
    [ -n "$_pj_name" ] || { [ "$1" = "default" ] && _pj_name="Default" || _pj_name="$1"; }
    printf '{"id":"%s","name":"%s","description":"%s","author":"%s","license":"%s","swatch":[%s]}' \
        "$1" "$(esc_json "$_pj_name")" "$(esc_json "$_pj_desc")" \
        "$(esc_json "$_pj_auth")" "$(esc_json "$_pj_lic")" "$_pj_sw"
}

if qs_has "action=portal_theme_list"; then
    _pt_cur=$(ptheme_raw)
    # legacy id (releases up to 1.5.70) -> current id, so the picker highlights
    # the right card; "Use this theme" then rewrites the file with the new id
    [ "$_pt_cur" = "pisofi" ] && _pt_cur="banner-classic"
    ptheme_usable "$_pt_cur" || _pt_cur="default"
    # Stock look first, then the rest alphabetically (the glob is sorted). A
    # folder that is not a usable theme is skipped, so a half-copied theme
    # simply does not show up until it is complete.
    _pt_list=$(ptheme_json default)
    for _pt_d in "$PTHEME_DIR"/*/; do
        _pt_id="${_pt_d%/}"; _pt_id="${_pt_id##*/}"
        [ "$_pt_id" = "default" ] && continue
        ptheme_usable "$_pt_id" || continue
        _pt_list="${_pt_list},$(ptheme_json "$_pt_id")"
    done
    ok_json "{\"ok\":true,\"current\":\"${_pt_cur}\",\"themes\":[${_pt_list}]}"
fi

if qs_has "action=portal_theme_set"; then
    read_body
    # Theme ids are [a-z0-9_-] so there is nothing to url-decode: anything
    # else (including a %-encoded id) fails ptheme_usable and is refused
    # rather than being "cleaned" into some other theme's id.
    _pt_new=$(printf '%s' "$POST_DATA" | $BB tr '&' '\n' | $BB sed -n 's/^theme=//p' | $BB head -n1 | $BB tr -d '\r\n')
    ptheme_usable "$_pt_new" || err_json "no_such_theme"

    if [ "$_pt_new" = "default" ]; then
        # Removing the file (not writing "default" into it) means a stale or
        # unusable leftover can never come back to life later, e.g. when an
        # OTA brings that theme back.
        rm -f "$PTHEME_SEL" 2>/dev/null
        [ -e "$PTHEME_SEL" ] && err_json "write_failed"
    elif [ "$(ptheme_raw)" != "$_pt_new" ]; then
        # Only touch flash when the choice actually changes. Write beside the
        # target and verify before it can replace anything.
        mkdir -p "$HDATA" 2>/dev/null
        { printf '%s\n' "$_pt_new" > "$PTHEME_SEL.tmp"; } 2>/dev/null
        if [ "$($BB cat "$PTHEME_SEL.tmp" 2>/dev/null)" != "$_pt_new" ]; then
            rm -f "$PTHEME_SEL.tmp" 2>/dev/null
            err_json "write_failed"
        fi
        $BB mv -f "$PTHEME_SEL.tmp" "$PTHEME_SEL" 2>/dev/null || { rm -f "$PTHEME_SEL.tmp" 2>/dev/null; err_json "write_failed"; }
    fi
    ok_json "{\"ok\":true,\"theme\":\"${_pt_new}\"}"
fi

# ================================================================
# Custom portal CSS
#
# hotspot/index.html loads the operator's CSS from /cgi-bin/portal_css.sh as
# its OWN stylesheet, after the built-in styles. Because it is a separate
# stylesheet, a syntax error in it can only ever hurt the custom rules
# themselves, never the stock look. It lives in hotspot_data/ (not hotspot/)
# so OTA / module reinstalls, which re-lay hotspot/, leave it alone.
#
#   GET  ?action=portal_css_info            -> {ok,has_css,enabled,has_prev,bytes,max_bytes}
#   GET  ?action=portal_css_get             -> the saved CSS (text/plain)
#   POST ?action=portal_css_save    body: css_b64=<base64>&css_len=<bytes>
#                                           validate -> back up old -> save
#   POST ?action=portal_css_draft   body: css_b64=<base64>&css_len=<bytes>
#                                           validate -> stage in RAM for the
#                                           admin live preview only
#   POST ?action=portal_css_enable  body: enabled=1|0   (keeps the file)
#   POST ?action=portal_css_revert          swap saved <-> previous (undoable)
#   POST ?action=portal_css_reset           stock look; old CSS kept as previous
# ================================================================
PCSS_FILE="$HDATA/portal_custom.css"
PCSS_PREV="$HDATA/portal_custom.css.prev"
PCSS_OFF="$HDATA/portal_custom.off"
PCSS_DRAFT="/tmp/portal_css_draft.css"
PCSS_MAX=24576

# portal_css_validate FILE
# Prints one "line N: problem" per issue (at most 6) and returns 1 when the CSS
# must be rejected; prints nothing and returns 0 when it is fine.
#
# This is about accidents, not hostile admins: the portal is a walled garden,
# so the realistic ways to wreck it are a pasted `@import url(https://fonts...)`
# (blocks rendering until it times out), an external background image, or an
# unclosed brace that silently swallows every rule after it. Comments and
# string contents are skipped, so none of those can hide in (or be tripped by)
# them.
portal_css_validate() {
    _pv_f="$1"
    _pv_sz=$($BB wc -c < "$_pv_f" 2>/dev/null | $BB tr -cd '0-9')
    [ -n "$_pv_sz" ] || { echo "could not read the CSS"; return 1; }
    if [ "$_pv_sz" -gt "$PCSS_MAX" ]; then
        echo "CSS is ${_pv_sz} bytes; the limit is ${PCSS_MAX}"
        return 1
    fi
    # Control characters other than TAB/LF/CR (NUL, ESC...) never belong here
    _pv_clean=$($BB tr -d '\000-\010\013\014\016-\037' < "$_pv_f" 2>/dev/null | $BB wc -c | $BB tr -cd '0-9')
    if [ "$_pv_clean" != "$_pv_sz" ]; then
        echo "CSS contains control characters"
        return 1
    fi
    _pv_out=$($BB awk '
    function err(n, m) {
        if (ne < 6) { ne++; msgs[ne] = "line " n ": " m }
    }
    BEGIN { incom = 0; q = ""; depth = 0; ne = 0; sq = "\047" }
    {
        line = $0; n = length(line); code = ""; plain = ""; i = 1
        while (i <= n) {
            c = substr(line, i, 1)
            if (incom) {
                if (c == "*" && substr(line, i + 1, 1) == "/") { incom = 0; i += 2 } else i++
                continue
            }
            if (q != "") {
                plain = plain c
                if (c == "\\") { plain = plain substr(line, i + 1, 1); i += 2; continue }
                if (c == q) { q = ""; code = code c }
                i++
                continue
            }
            if (c == "/" && substr(line, i + 1, 1) == "*") { incom = 1; comstart = NR; i += 2; continue }
            if (c == "\"" || c == sq) { q = c; code = code c; plain = plain c; i++; continue }
            code = code c; plain = plain c; i++
        }
        q = ""    # CSS strings cannot run past the end of a line

        # --- braces (on code only: comments and string contents removed)
        for (i = 1; i <= length(code); i++) {
            c = substr(code, i, 1)
            if (c == "{") depth++
            else if (c == "}") {
                depth--
                if (depth < 0) { err(NR, "unexpected closing brace (no matching opening brace)"); depth = 0 }
            }
        }

        # --- things that fetch from, or script against, the outside world
        lc = tolower(code)
        if (index(lc, "@import"))
            err(NR, "@import is not allowed (a blocked or slow external file stalls the whole portal); paste the rules in directly")
        if (match(lc, /@[ \t]*\\/))
            err(NR, "escaped at-rules are not allowed")
        if (index(lc, "image-set("))
            err(NR, "image-set() is not allowed; use url(/img/...)")
        if (index(lc, "expression(") || index(lc, "javascript:") || index(lc, "vbscript:") || index(lc, "behavior:") || index(lc, "-moz-binding"))
            err(NR, "script-capable CSS is not allowed")

        # --- url(): only the portal own /img/ and /graphics/ files, or inline data: URIs
        pl = tolower(plain); pos = 1
        while ((k = index(substr(pl, pos), "url(")) > 0) {
            s = pos + k + 3
            rest = substr(plain, s)
            sub(/^[ \t]+/, "", rest)
            f = substr(rest, 1, 1)
            if (f == "\"" || f == sq) {
                rest = substr(rest, 2); e = index(rest, f)
                arg = (e > 0) ? substr(rest, 1, e - 1) : rest
            } else {
                e = index(rest, ")")
                arg = (e > 0) ? substr(rest, 1, e - 1) : rest
                sub(/[ \t]+$/, "", arg)
            }
            la = tolower(arg); ok = 0
            if (substr(la, 1, 5) == "/img/" || substr(la, 1, 10) == "/graphics/") ok = 1
            else if (substr(la, 1, 11) == "data:image/") ok = 1
            else if (substr(la, 1, 5) == "data:" && index(la, "font")) ok = 1
            else if (substr(la, 1, 1) == "#") ok = 1
            if (!ok) {
                shown = substr(arg, 1, 40); gsub(/["\\]/, "", shown)
                err(NR, "url(" shown ") is not allowed; use a file under /img/ or /graphics/ (e.g. /img/promo1.png) or an inline data:image URI")
            }
            pos = s
        }
    }
    END {
        if (incom) err(comstart, "comment is never closed (missing */)")
        if (depth > 0) err(NR, depth " opening brace(s) never closed")
        for (i = 1; i <= ne; i++) print msgs[i]
    }' "$_pv_f" 2>/dev/null)
    if [ -n "$_pv_out" ]; then
        printf '%s\n' "$_pv_out"
        return 1
    fi
    return 0
}

# Same JSON-array-body formatter for validator output lines
_pcss_details_json() {
    printf '%s\n' "$1" | $BB awk 'BEGIN{ORS=""} { gsub(/\\/, "\\\\"); gsub(/"/, "\\\""); printf "%s\"%s\"", (NR>1 ? "," : ""), $0 }'
}

# Decodes POST css_b64 into $1 (a RAM temp file), cross-checks the byte count
# against the client-sent css_len (a transfer cut short by the body-size clamp
# would otherwise decode to a *valid-looking but truncated* stylesheet), then
# validates it. Calls err_json (and exits) on any problem.
_pcss_read_post() {
    _pr_out="$1"; _pr_allow_empty="$2"
    read_body
    _pr_b64=$(printf '%s' "$POST_DATA" \
        | $BB tr '&' '\n' \
        | $BB grep "^css_b64=" \
        | b64_field css_b64)
    _pr_len=$(printf '%s' "$POST_DATA" | $BB tr '&' '\n' | $BB grep "^css_len=" | $BB sed 's/^css_len=//' | $BB tr -cd '0-9' | head -1)
    if [ -z "$_pr_b64" ]; then
        if [ "$_pr_allow_empty" = "1" ] && [ "${_pr_len:-x}" = "0" ]; then
            : > "$_pr_out"
            return 0
        fi
        err_json "no_data"
    fi
    if ! printf '%s' "$_pr_b64" | $BB base64 -d > "$_pr_out" 2>/dev/null; then
        printf '%s' "$_pr_b64" | openssl enc -d -base64 -A > "$_pr_out" 2>/dev/null \
            || { rm -f "$_pr_out"; err_json "decode_failed"; }
    fi
    _pr_got=$($BB wc -c < "$_pr_out" 2>/dev/null | $BB tr -cd '0-9')
    if [ -z "$_pr_len" ] || [ "$_pr_got" != "$_pr_len" ]; then
        rm -f "$_pr_out"
        err_json "size_mismatch"
    fi
    $BB tr -d '\r' < "$_pr_out" > "$_pr_out.n" 2>/dev/null && $BB mv -f "$_pr_out.n" "$_pr_out"
    _pr_det=$(portal_css_validate "$_pr_out") || {
        rm -f "$_pr_out"
        ok_json "{\"ok\":false,\"error\":\"invalid_css\",\"details\":[$(_pcss_details_json "$_pr_det")]}"
    }
    # Whitespace-only CSS is not CSS (use reset to go back to the stock look)
    if [ "$_pr_allow_empty" != "1" ] && [ -z "$($BB tr -d ' \t\n' < "$_pr_out" 2>/dev/null)" ]; then
        rm -f "$_pr_out"
        err_json "empty_css"
    fi
    return 0
}

case "$QS" in
*action=portal_css_info*)
    _pc_has=0; _pc_en=1; _pc_prev=0; _pc_bytes=0
    [ -f "$PCSS_FILE" ] && { _pc_has=1; _pc_bytes=$($BB wc -c < "$PCSS_FILE" 2>/dev/null | $BB tr -cd '0-9'); }
    [ -e "$PCSS_OFF" ]  && _pc_en=0
    [ -f "$PCSS_PREV" ] && _pc_prev=1
    ok_json "{\"ok\":true,\"has_css\":${_pc_has},\"enabled\":${_pc_en},\"has_prev\":${_pc_prev},\"bytes\":${_pc_bytes:-0},\"max_bytes\":${PCSS_MAX}}"
    ;;

*action=portal_css_get*)
    printf "Status: 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\n\r\n"
    [ -f "$PCSS_FILE" ] && $BB cat "$PCSS_FILE" 2>/dev/null
    exit 0
    ;;

*action=portal_css_draft*)
    _pc_in="/tmp/portal_css_in.$$"
    _pcss_read_post "$_pc_in" 1
    $BB mv -f "$_pc_in" "$PCSS_DRAFT" 2>/dev/null || { rm -f "$_pc_in"; err_json "write_failed"; }
    ok_json "{\"ok\":true}"
    ;;

*action=portal_css_save*)
    _pc_in="/tmp/portal_css_in.$$"
    _pcss_read_post "$_pc_in" 0
    _pc_sz=$($BB wc -c < "$_pc_in" 2>/dev/null | $BB tr -cd '0-9')

    mkdir -p "$HDATA"
    # Disk-space guard: same 3 MB floor as the image/audio uploads. Needs room
    # for the new file AND the copy kept as "previous".
    _pc_avkb=$($BB df -k /lmepisowifi 2>/dev/null | $BB awk 'NR==2 {print $4+0}')
    _pc_avail=$(( ${_pc_avkb:-0} * 1024 ))
    if [ $(( _pc_avail - _pc_sz * 2 )) -lt 3145728 ]; then
        rm -f "$_pc_in"; err_json "insufficient_space"
    fi

    # Write beside the target, then verify it is complete BEFORE it can replace
    # anything (a write that hit ENOSPC mid-way must never be promoted).
    $BB cp -f "$_pc_in" "$PCSS_FILE.tmp" 2>/dev/null
    _pc_wsz=$($BB wc -c < "$PCSS_FILE.tmp" 2>/dev/null | $BB tr -cd '0-9')
    if [ "$_pc_wsz" != "$_pc_sz" ]; then
        rm -f "$_pc_in" "$PCSS_FILE.tmp"; err_json "write_incomplete"
    fi
    rm -f "$_pc_in"

    # Keep the version being replaced (only when it actually differs) so
    # "Undo" has something to go back to.
    if [ -f "$PCSS_FILE" ] && [ "$($BB cat "$PCSS_FILE" 2>/dev/null)" != "$($BB cat "$PCSS_FILE.tmp" 2>/dev/null)" ]; then
        $BB cp -f "$PCSS_FILE" "$PCSS_PREV.tmp" 2>/dev/null
        if [ "$($BB wc -c < "$PCSS_PREV.tmp" 2>/dev/null | $BB tr -cd '0-9')" = "$($BB wc -c < "$PCSS_FILE" 2>/dev/null | $BB tr -cd '0-9')" ]; then
            $BB mv -f "$PCSS_PREV.tmp" "$PCSS_PREV"
        else
            rm -f "$PCSS_PREV.tmp"
        fi
    fi
    $BB mv -f "$PCSS_FILE.tmp" "$PCSS_FILE" 2>/dev/null || { rm -f "$PCSS_FILE.tmp"; err_json "write_failed"; }
    rm -f "$PCSS_OFF" "$PCSS_DRAFT" 2>/dev/null     # saving switches it on and retires the draft
    ok_json "{\"ok\":true,\"bytes\":${_pc_sz}}"
    ;;

*action=portal_css_enable*)
    read_body
    _pc_val=$(printf '%s' "$POST_DATA" | $BB sed -n 's/.*enabled=\([^&]*\).*/\1/p')
    if [ "$_pc_val" = "1" ]; then
        rm -f "$PCSS_OFF" 2>/dev/null
    else
        mkdir -p "$HDATA"
        : > "$PCSS_OFF" 2>/dev/null || err_json "write_failed"
    fi
    ok_json "{\"ok\":true,\"enabled\":$([ "$_pc_val" = "1" ] && echo 1 || echo 0)}"
    ;;

*action=portal_css_revert*)
    [ -f "$PCSS_PREV" ] || err_json "no_previous"
    # 3-way swap so Undo is itself undoable. If power dies mid-swap the worst
    # case is no portal_custom.css at all (= stock look); .prev/.swap survive.
    [ -f "$PCSS_FILE" ] && $BB mv -f "$PCSS_FILE" "$PCSS_FILE.swap"
    $BB mv -f "$PCSS_PREV" "$PCSS_FILE" 2>/dev/null || err_json "write_failed"
    [ -f "$PCSS_FILE.swap" ] && $BB mv -f "$PCSS_FILE.swap" "$PCSS_PREV"
    rm -f "$PCSS_OFF" 2>/dev/null
    ok_json "{\"ok\":true}"
    ;;

*action=portal_css_reset*)
    # Back to the stock look. The CSS is moved to "previous", not deleted, so
    # a misclick on Reset is one Undo away from being fixed.
    [ -f "$PCSS_FILE" ] && $BB mv -f "$PCSS_FILE" "$PCSS_PREV" 2>/dev/null
    rm -f "$PCSS_OFF" "$PCSS_DRAFT" 2>/dev/null
    ok_json "{\"ok\":true}"
    ;;
esac

# ================================================================
# Fallback
# ================================================================
printf "Status: 400 Bad Request\r\nContent-Type: application/json\r\n\r\n{\"ok\":false,\"error\":\"unknown_action\"}"
