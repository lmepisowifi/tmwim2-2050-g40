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

# /lmepisowifi/hotspot/macfix.sh — MAC-randomization session-continuity fix
# ============================================================================
# Recent iOS/Android builds hand out a freshly randomized MAC address on
# every WiFi reconnect (not just once per network). Every session, firewall
# rule and balance in this project is keyed by MAC (see SESSION_FILE /
# USERS_FILE usage in login.sh, logout.sh, status.sh) — so a customer who's
# mid-session and simply locks their phone, walks out of range for a moment,
# or has their radio bounce comes back looking like a brand-new,
# unauthenticated device, even though their paid time is still sitting there
# under their OLD MAC.
#
# The fix issues each BROWSER (not each MAC) a long-lived, server-signed
# cookie the first time it's seen. Every hotspot CGI request that sources
# this file calls mf_reconcile() once CLIENT_MAC is known: it verifies the
# cookie's signature (never trusts a value just because it was sent — see
# _mf_verify_cookie), looks up which MAC that same browser last presented,
# and — if that differs from the MAC it's presenting right now — moves the
# live SESSION_FILE / USERS_FILE row, any banked below-minimum-tier coin
# balance (MACFIX_BANK_FILE — see coin_result.sh), and firewall rule over
# to the new MAC *before* the caller does its own MAC-keyed lookup. If the
# new MAC already has its own separate live row (e.g. it was paid for on
# its own before this browser's cookie tied the two MACs together), the
# two rows' remaining time (or banked pesos) are combined into one instead
# of being left as two shadowing/duplicate rows under the same MAC — see
# _mf_reconcile_row. Every existing MAC-keyed code path downstream
# (resume, stacking, pause, status polling, coin banking) keeps working
# completely unmodified.
#
# Cookie is set purely via the HTTP Set-Cookie response header — no
# document.cookie / localStorage JS involved on the frontend at all, so it
# behaves the same across every browser/webview a customer might land in
# (the in-app WebView that auto-opens the portal, then later Safari/Chrome/
# whatever they switch to — each still gets recognized once it presents the
# same cookie back), including the locked-down CNA-style sandboxes that
# have previously thrown SecurityErrors on localStorage in this project.
#
# The captive portal necessarily runs over plain HTTP, so this cookie is
# visible in cleartext to anything else on the same WiFi segment — it's a
# bearer token, not proof of hardware identity. A copy of it presented from
# a second, different MAC looks identical to a genuine MAC-randomization
# reconnect. mf_reconcile() narrows that gap with one check: a real
# reconnect is a disassociate-then-reassociate, so if the OLD MAC is still
# showing live network activity at the same moment the cookie shows up on
# a NEW one, that's not a phone rotating its own address — it's two devices
# existing at once. See the ip-neigh check inside mf_reconcile() below.
# Every reconciliation attempt — applied or refused — is appended to
# MACFIX_LOG_FILE for later forensics (see _mf_log_migration).
#
# Toggle: MAC_RANDOMIZATION_FIX ("1"/"0", default "1" — see defaults.env,
# www2 > Hotspot).
#
# Data-based rates: when hotspot/datalib.sh is loaded (the four callers source
# ratevalidity.sh, which loads it), a customer's data balance moves with them
# too: the DATA_FILE row, its validity row and, for a running data session, the
# DATA_ACTIVE_FILE row, with new rules and fresh counter baselines for the new
# MAC (see _mf_data_move). Refused, with both rows left as they are and a line
# in /tmp/data_conflicts.txt, when both MACs have a data balance (D-11), when
# the old MAC has a data balance (paused or running) and the new one runs time
# (D-41, spec 1.2 rule 11), and, skipping the time move too,
# when the old MAC runs time and the new one data (a MAC is never in
# SESSION_FILE and DATA_ACTIVE_FILE at once). Without the library nothing here
# runs and the behaviour is as before.
#
# Sourced (not executed) by login.sh / logout.sh / status.sh / coin.sh.
# Requires the sourcing script to already define: BB, CLIENT_MAC, _lock,
# _unlock — all already present at the top of each. SESSION_FILE and
# USERS_FILE are optional: a caller that doesn't define them (coin.sh has
# no need for either) simply skips reconciliation for those two files —
# the coin-bank balance (MACFIX_BANK_FILE, always defined below) still
# gets migrated regardless.
# ============================================================================

MACFIX_SECRET_FILE="/lmepisowifi/hotspot_data/.macfix_secret"
MACFIX_MAP_FILE="/lmepisowifi/hotspot_data/device_fp.txt"
# Same physical file as coin_result.sh's COIN_BANK_FILE — duplicated as a
# literal constant here rather than sourced, matching how this project
# already repeats e.g. USERS_FILE's path across lmehspt.sh/coin_result.sh/
# status.sh instead of centralizing it.
MACFIX_BANK_FILE="/lmepisowifi/hotspot_data/coin_bank.txt"
# Same idea for freewifi.sh's FREE_CLAIM_FILE: without migrating it, a phone
# that re-randomizes its MAC would look like a brand-new device and could
# claim Free WiFi again on every reconnect, defeating the cooldown.
MACFIX_FREE_FILE="/lmepisowifi/hotspot_data/free_claims.txt"
MACFIX_COOKIE_NAME="lme_fp"
MACFIX_COOKIE_MAXAGE=2678400   # ~31 days — was 1 year, but MACFIX_MAP_MAX_AGE below prunes the
                                # fp->MAC row after 30 days anyway, so a cookie that outlives it
                                # can't reconcile anything; keeping it that short instead of a
                                # year also shrinks the window a copy of it (sniffed in cleartext
                                # off this WiFi segment — see notes above) stays worth anything
# How long a fingerprint→MAC row is kept in MACFIX_MAP_FILE before the prune
# at the end of mf_reconcile() drops it as stale. Without this, the file
# grows by one permanent row for every hit whose cookie is never recognized
# back — chiefly OS-level captive-portal probes (Android's
# CaptivePortalLogin, iOS's CNA) that use a private, non-cookie-persisting
# context for the very first hit that opens the portal, so that fp_id is
# guaranteed to never recur. 30 days comfortably outlives any realistic
# pause/return-visit window while keeping the file bounded to recent
# traffic instead of the device's whole operational history.
MACFIX_MAP_MAX_AGE=${MACFIX_MAP_MAX_AGE:-2592000}

# D-44 (spec 0.2). status.sh calls mf_reconcile on every request, and a data page polls it every 5 s, but every call used to rewrite
# MACFIX_MAP_FILE on the persistent volume (grep -v, append, prune, two mv, chmod). Now a call whose row ALREADY holds this MAC and is
# younger than MACFIX_MAP_REFRESH seconds (default 3600) writes nothing; anything else writes exactly as before. A row is pruned only after
# MACFIX_MAP_MAX_AGE (30 days), so an hour of staleness loses nothing. 0 writes on every call (the old behaviour). A value that is not a
# number counts as the default. Only a client that sends its cookie back can skip: a call without a valid cookie mints a new fingerprint
# and so always writes.
MACFIX_MAP_REFRESH=${MACFIX_MAP_REFRESH:-3600}

# A coin session that is open while the phone changes its address: $1 becomes $2 in the session, the lock, the waiting line and the flash mirror.
# Without it the page got "Session mismatch" and the coins went to the old address. Call inside _lock.
_mf_coin_move() {
    local _f _hit=0
    for _f in /tmp/coin_sessions/* /tmp/coin_lock_* /tmp/coin_queue_*.txt /lmepisowifi/hotspot_data/coin_pending/*; do
        [ -f "$_f" ] || continue
        case "$_f" in *.tmp|*.result|*.amt|*.miss|*.rem|*.gone) continue ;; esac
        $BB grep -q -F "$1" "$_f" 2>/dev/null || continue
        $BB sed "s/$1/$2/" "$_f" > "$_f.tmp" 2>/dev/null && [ -s "$_f.tmp" ] && $BB mv "$_f.tmp" "$_f"
        case "$_f" in */coin_pending/*) _hit=1 ;; esac
    done
    [ $_hit = 0 ] || $BB sync
}

_mf_now() { $BB awk '{print int($1)}' /proc/uptime 2>/dev/null || date +%s; }

# D-44. $1 = the timestamp stored in the fingerprint's row. Returns 0 when the row is recent enough to leave the file alone: 0 <= now - $1 <
# MACFIX_MAP_REFRESH. Anything doubtful returns 1 (write): a stored value that is not a plain number (or has a leading zero, which $(( )) would read
# as octal), one in the future (the clock was unset after a boot, or a real clock came earlier), or one too old. Same clock as the write below.
# $2 = the clock, when the caller has read it already.
_mf_map_fresh() {
    local _t="$1" _r="${MACFIX_MAP_REFRESH:-3600}" _n="$2" _d
    case "$_t" in ''|*[!0-9]*|0?*) return 1 ;; esac
    [ "${#_t}" -le 10 ] || return 1
    case "$_r" in ''|*[!0-9]*|0?*) _r=3600 ;; esac
    [ "${#_r}" -le 9 ] || _r=3600
    [ -n "$_n" ] || _n=$(date +%s 2>/dev/null || _mf_now)
    case "$_n" in ''|*[!0-9]*|0?*) return 1 ;; esac
    [ "${#_n}" -le 10 ] || return 1
    _d=$(( _n - _t ))
    [ "$_d" -ge 0 ] && [ "$_d" -lt "$_r" ]
}

# The Set-Cookie header, built on every call (also when the map file is left alone).
_mf_set_cookie() {
    _mf_sign "$MF_FP_ID"
    MF_COOKIE_HEADER="Set-Cookie: ${MACFIX_COOKIE_NAME}=${MF_FP_ID}.${MF_SIG}; Path=/; Max-Age=${MACFIX_COOKIE_MAXAGE}; HttpOnly; SameSite=Lax"
}

# Loads the private signing key, generating it once on first use. Lives on
# the non-volatile data partition (same as users.txt/income.env) so it
# survives reboots — regenerating it would invalidate every customer's
# cookie in one shot. Never shipped/OTA'd and never written to globals.env,
# matching the "no secrets in globals.env" rule at the top of defaults.env.
_mf_secret() {
    if [ ! -s "$MACFIX_SECRET_FILE" ]; then
        # _lock/_unlock close the check-then-create race: without it, every
        # request that hits this on a bare/just-provisioned device before
        # the file exists would independently pass the "-s" check and each
        # mint its own key, with whichever mv() lands last silently
        # invalidating cookies already signed against the others.
        _lock
        if [ ! -s "$MACFIX_SECRET_FILE" ]; then
            $BB mkdir -p /lmepisowifi/hotspot_data 2>/dev/null
            # Kernel CSPRNG, not the old uptime+$$+$RANDOM+date mix: uptime
            # is near-zero at boot, $$ is a small guessable PID range on a
            # freshly booted embedded system, ash's $RANDOM is 15 bits, and
            # date is public — combined they're brute-forceable offline
            # against one observed cookie, which breaks the "can't forge a
            # signature" guarantee this whole file depends on.
            if ! ( $BB dd if=/dev/urandom bs=32 count=1 2>/dev/null | sha256sum | awk '{print $1}' \
                    > "${MACFIX_SECRET_FILE}.tmp" 2>/dev/null ) || [ ! -s "${MACFIX_SECRET_FILE}.tmp" ]; then
                # /dev/urandom missing/unreadable should not happen on any
                # real Linux kernel; kept only so provisioning still
                # completes instead of leaving the file empty forever.
                printf '%s %d %d %s\n' \
                    "$(cat /proc/uptime 2>/dev/null)" "$$" "${RANDOM:-0}" "$(date +%s 2>/dev/null)" \
                    | sha256sum | awk '{print $1}' > "${MACFIX_SECRET_FILE}.tmp" 2>/dev/null
            fi
            $BB chmod 600 "${MACFIX_SECRET_FILE}.tmp" 2>/dev/null
            $BB mv "${MACFIX_SECRET_FILE}.tmp" "$MACFIX_SECRET_FILE" 2>/dev/null
        fi
        _unlock
    fi
    cat "$MACFIX_SECRET_FILE" 2>/dev/null
}

# Keyed hash of $1 using the private secret above — same "PSK:payload →
# digest" idiom coin.sh/coin_result.sh already use for NodeMCU reply
# signatures, just sha256 instead of md5 since this token lives for a year.
# The digest goes into MF_SIG. A request that checks a cookie sends the same one back, so the last answer is kept for the same text.
_mf_sign() {
    local key="" more=""
    [ -n "$1" ] && [ "$1" = "$_mf_sig_of" ] && return 0
    MF_SIG=""; _mf_sig_of=""
    # The key is one line. Anything else in the file (or no file yet) goes through _mf_secret, which reads all of it.
    { { IFS= read -r key && ! IFS= read -r more && [ -z "$more" ]; } < "$MACFIX_SECRET_FILE"; } 2>/dev/null && [ -n "$key" ] || key=$(_mf_secret)
    # Never sign with an empty key: sha256(":$payload") would be
    # computable by anyone, silently turning "verified" cookies into
    # unverified ones the moment secret persistence ever fails (e.g. the
    # disk-space glitches already seen elsewhere on this fleet). Returning
    # empty here makes _mf_verify_cookie's comparison fail closed instead,
    # which just disables the MAC-continuity fix rather than faking it.
    [ -n "$key" ] || return 1
    MF_SIG=$(printf '%s:%s' "$key" "$1" | sha256sum)
    MF_SIG=${MF_SIG%%[ 	]*}
    [ -z "$MF_SIG" ] || _mf_sig_of=$1
    return 0
}

# A new identity for a browser that has none, into MF_FP_ID.
_mf_new_id() {
    local up=""
    { read -r up < /proc/uptime; } 2>/dev/null
    MF_FP_ID=$(printf '%s %s %s %d %d\n' "$up" "$CLIENT_MAC" "$(date +%s 2>/dev/null)" "$$" "${RANDOM:-0}" | sha256sum)
    MF_FP_ID=${MF_FP_ID%%[ 	]*}
}

MACFIX_LOG_FILE="/lmepisowifi/hotspot_data/macfix_migrations.log"
MACFIX_LOG_MAX_LINES=${MACFIX_LOG_MAX_LINES:-2000}
# Minimum seconds between liveness probes (ping + ip neigh, ~1s each, forked
# per attempt) for the SAME fp_id after a "refused" verdict. None of
# login.sh/status.sh/coin.sh rate-limit ahead of mf_reconcile() (status.sh's
# poll loop has no rate limiter at all, and login.sh's own is keyed on
# REMOTE_ADDR and applied after this call), so without this, a client that
# keeps presenting a mismatched MAC - deliberately (retrying a sniffed
# cookie, hoping the real device goes idle) or just buggy - can force a
# fresh probe on every single request. A successful "applied" migration
# never needs this: once it lands, PREV_MAC becomes CLIENT_MAC and the
# mismatch that triggers a probe stops recurring for that fp_id on its own.
MACFIX_REFUSAL_COOLDOWN=${MACFIX_REFUSAL_COOLDOWN:-5}

# Appends one forensics line for every reconciliation attempt — both the
# ones actually applied and the ones the concurrent-activity guard below
# refuses — so a question like "who ended up with this MAC's balance, and
# when" can be answered by reading a log instead of reconstructing it after
# the fact from OUI bits and uptime-vs-reboot arithmetic. Bounded by line
# count rather than age: these events should be rare, so a fixed tail is
# enough to keep this self-trimming without needing timestamp math like
# MACFIX_MAP_FILE's own prune above.
_mf_log_migration() {
    local verdict="$1" fp="$2" old="$3" new="$4"
    # This log links a browser fingerprint to real customer MACs and visit
    # timestamps - lock it down on first write instead of trusting umask.
    [ -e "$MACFIX_LOG_FILE" ] || { : > "$MACFIX_LOG_FILE" 2>/dev/null; $BB chmod 600 "$MACFIX_LOG_FILE" 2>/dev/null; }
    printf '%s verdict=%s fp=%s old=%s new=%s ua=%s\n' \
        "$(date +%s 2>/dev/null || _mf_now)" "$verdict" "$fp" "$old" "$new" \
        "$(printf '%s' "${HTTP_USER_AGENT:-}" | $BB tr -d '\n\r' | $BB head -c 120)" \
        >> "$MACFIX_LOG_FILE" 2>/dev/null
    $BB tail -n "$MACFIX_LOG_MAX_LINES" "$MACFIX_LOG_FILE" > "${MACFIX_LOG_FILE}.tmp" 2>/dev/null \
        && $BB mv "${MACFIX_LOG_FILE}.tmp" "$MACFIX_LOG_FILE"
}

# Verifies $HTTP_COOKIE's fingerprint cookie, if any. Sets MF_FP_ID and
# returns 0 on a signature match; returns 1 (MF_FP_ID cleared) for anything
# else — no cookie, malformed cookie, or a value that doesn't verify. A
# customer editing the cookie in devtools just looks like a first-ever
# visit; they can't pick their own ID or anyone else's without the secret.
_mf_verify_cookie() {
    local raw="" sig
    case "$HTTP_COOKIE" in *"${MACFIX_COOKIE_NAME}="*) raw=${HTTP_COOKIE##*"${MACFIX_COOKIE_NAME}="}; raw=${raw%%;*} ;; esac
    # fp_id/sig are always plain sha256 hex plus one separating dot — strip
    # anything else so a hostile cookie value can never reach grep/file
    # paths below with unexpected characters.
    case "$raw" in *[!abcdef0123456789.]*) raw=$(printf '%s' "$raw" | $BB tr -cd 'a-f0-9.') ;; esac
    MF_FP_ID=""
    case "$raw" in
        *.*) ;;
        *) return 1 ;;
    esac
    MF_FP_ID="${raw%%.*}"
    sig="${raw#*.}"
    [ -n "$MF_FP_ID" ] && [ -n "$sig" ] || { MF_FP_ID=""; return 1; }
    _mf_sign "$MF_FP_ID"
    [ "$MF_SIG" = "$sig" ] || { MF_FP_ID=""; return 1; }
    return 0
}

# Self-contained "Xd Xh Xm" formatter for USERS_FILE's trailing display
# field. Duplicated here rather than relying on the sourcing script's own
# _fmt_secs, because status.sh - one of macfix.sh's three sourcing
# scripts - never defines one (it only ever reads USERS_FILE, never
# writes it), so it can't be assumed present.
_mf_fmt_secs() {
    local s="${1:-0}" d h m
    s="${s#-}"
    case "$s" in ""|*[!0-9]*) s=0 ;; esac
    d=$(( s / 86400 )); h=$(( (s % 86400) / 3600 )); m=$(( (s % 3600) / 60 ))
    if [ "$d" -gt 0 ]; then printf '%dd %dh %dm' "$d" "$h" "$m"
    elif [ "$h" -gt 0 ]; then printf '%dh %dm' "$h" "$m"
    else printf '%dm' "$m"; fi
}

# Renames $2 (old MAC)'s row in a MAC-keyed flat file ($1) onto $3 (new
# MAC) - or, if $3 already has a row of its own there too, COMBINES
# whatever time is actually left on each side into one merged row under
# $3, instead of the old behaviour of just appending a second row and
# leaving both to shadow/duplicate each other. $4 selects the row layout:
# "session" for SESSION_FILE's "MAC EXPIRY TOTAL", or "users" for
# USERS_FILE's "MAC STATUS REMAINING TOTAL FMT...".
#
# For "users" rows, a merge only ever happens when BOTH sides say
# "active" - a row that's merely "paused" is left exactly where it is
# (old MAC, untouched) rather than risk silently reactivating a session
# the customer hasn't asked to resume, or double-counting a balance
# against a mismatched state. That paused time isn't lost - it's just
# left recoverable under its old MAC instead of guessed at here.
#
# Same exclude-then-recommit safety idiom as _users_file_stage_excl
# elsewhere in this project (refuses to commit over a transient read
# error rather than risking a wipe). Returns 1 with the file untouched if
# there's no old-MAC row to reconcile, or if a collision exists that this
# function has deliberately chosen not to merge.
_mf_reconcile_row() {
    local file="$1" old="$2" new="$3" kind="$4"
    local old_row new_row rc=0 existed=0 now
    case "$file" in /tmp/*) ;; *) ! type _flash_room >/dev/null 2>&1 || _flash_room || return 1 ;; esac

    [ -e "$file" ] && existed=1
    old_row=$($BB grep "^${old} " "$file" 2>/dev/null | $BB head -1)
    [ -n "$old_row" ] || return 1
    new_row=$($BB grep "^${new} " "$file" 2>/dev/null | $BB head -1)

    if [ -n "$new_row" ] && [ "$kind" = "users" ]; then
        case "$old_row" in *" active "*) ;; *) return 1 ;; esac
        case "$new_row" in *" active "*) ;; *) return 1 ;; esac
    fi

    # Exclude both MACs' rows in two read-checked passes (rather than one
    # combined pattern) so a transient flash read glitch on the on-disk
    # file is still caught the same way _users_file_stage_excl catches it
    # - never silently committing a truncated/empty result over the live
    # file.
    $BB grep -v "^${old} " "$file" > "${file}.tmp" 2>/dev/null || rc=$?
    if [ "$existed" -eq 1 ] && [ "$rc" -gt 1 ]; then
        rm -f "${file}.tmp" 2>/dev/null
        return 1
    fi
    if [ -n "$new_row" ]; then
        rc=0
        $BB grep -v "^${new} " "${file}.tmp" > "${file}.tmp2" 2>/dev/null || rc=$?
        if [ "$rc" -gt 1 ]; then
            rm -f "${file}.tmp" "${file}.tmp2" 2>/dev/null
            return 1
        fi
        $BB mv "${file}.tmp2" "${file}.tmp"
    fi

    if [ -z "$new_row" ]; then
        # No collision - plain rename, every other field untouched.
        printf '%s\n' "${new}${old_row#"$old"}" >> "${file}.tmp"
    else
        case "$kind" in
            session)
                # "MAC EXPIRY TOTAL" - remaining is derived from EXPIRY.
                local o_exp o_tot n_exp n_tot o_rem n_rem
                now=$(_mf_now)
                o_exp=$($BB echo "$old_row" | $BB awk '{print $2}')
                o_tot=$($BB echo "$old_row" | $BB awk '{print $3}')
                n_exp=$($BB echo "$new_row" | $BB awk '{print $2}')
                n_tot=$($BB echo "$new_row" | $BB awk '{print $3}')
                o_rem=$(( o_exp - now )); [ "$o_rem" -lt 0 ] && o_rem=0
                n_rem=$(( n_exp - now )); [ "$n_rem" -lt 0 ] && n_rem=0
                [ -n "$o_tot" ] || o_tot=$o_rem
                [ -n "$n_tot" ] || n_tot=$n_rem
                printf '%s %d %d\n' "$new" "$(( now + o_rem + n_rem ))" "$(( o_tot + n_tot ))" >> "${file}.tmp"
                ;;
            users)
                # "MAC STATUS REMAINING TOTAL FMT..." - REMAINING is
                # already a remaining-seconds count, no EXPIRY math needed.
                local o_rem o_tot n_rem n_tot m_rem m_tot
                o_rem=$($BB echo "$old_row" | $BB awk '{print $3}')
                o_tot=$($BB echo "$old_row" | $BB awk '{print $4}')
                n_rem=$($BB echo "$new_row" | $BB awk '{print $3}')
                n_tot=$($BB echo "$new_row" | $BB awk '{print $4}')
                [ -n "$o_rem" ] || o_rem=0; [ "$o_rem" -lt 0 ] && o_rem=0
                [ -n "$n_rem" ] || n_rem=0; [ "$n_rem" -lt 0 ] && n_rem=0
                [ -n "$o_tot" ] || o_tot=$o_rem
                [ -n "$n_tot" ] || n_tot=$n_rem
                m_rem=$(( o_rem + n_rem ))
                m_tot=$(( o_tot + n_tot ))
                printf '%s active %d %d %s\n' "$new" "$m_rem" "$m_tot" "$(_mf_fmt_secs "$m_rem")" >> "${file}.tmp"
                ;;
            bank)
                # "MAC AMOUNT" - plain pesos, no time math needed. Always
                # summed on collision (unlike "users", there's no
                # active/paused state to worry about mismatching here).
                local o_amt n_amt
                o_amt=$($BB echo "$old_row" | $BB awk '{print $2}')
                n_amt=$($BB echo "$new_row" | $BB awk '{print $2}')
                [ -n "$o_amt" ] || o_amt=0
                [ -n "$n_amt" ] || n_amt=0
                printf '%s %d\n' "$new" "$(( o_amt + n_amt ))" >> "${file}.tmp"
                ;;
            free)
                # "MAC LAST_CLAIM_EPOCH CLAIM_COUNT" - on collision keep the
                # MOST RECENT claim time (the stricter cooldown wins, so
                # merging two MACs can never shorten anyone's wait) and
                # the larger count (both rows stay, so a sum would grow with every move).
                local o_ts n_ts o_cnt n_cnt
                o_ts=$($BB echo "$old_row" | $BB awk '{print $2}')
                n_ts=$($BB echo "$new_row" | $BB awk '{print $2}')
                o_cnt=$($BB echo "$old_row" | $BB awk '{print $3}')
                n_cnt=$($BB echo "$new_row" | $BB awk '{print $3}')
                case "$o_ts" in ''|*[!0-9]*) o_ts=0 ;; esac
                case "$n_ts" in ''|*[!0-9]*) n_ts=0 ;; esac
                case "$o_cnt" in ''|*[!0-9]*) o_cnt=0 ;; esac
                case "$n_cnt" in ''|*[!0-9]*) n_cnt=0 ;; esac
                [ "$o_ts" -gt "$n_ts" ] && n_ts=$o_ts
                [ "$o_cnt" -gt "$n_cnt" ] && n_cnt=$o_cnt
                printf '%s %d %d\n' "$new" "$n_ts" "$n_cnt" >> "${file}.tmp"
                ;;
        esac
    fi

    # A free claim is COPIED: the old MAC keeps its wait too, or going back to it (without the cookie) gives a second free session.
    [ "$kind" = "free" ] && printf '%s\n' "$old_row" >> "${file}.tmp"

    $BB mv "${file}.tmp" "$file"
    # $file is always SESSION_FILE/USERS_FILE/MACFIX_BANK_FILE/MACFIX_FREE_FILE - every one of
    # them MAC-linked, and every one of them already chmod 600'd by its own
    # writer elsewhere (login.sh/logout.sh/coin.sh/coin_result.sh). Without
    # re-applying it here too, a migration landing right after one of those
    # writes would silently put the file back to umask-default permissions
    # via this mv, undoing that protection until the next unrelated write.
    $BB chmod 600 "$file" 2>/dev/null
    return 0
}

# ---- data-based rates: moving a customer's data balance to the new MAC (spec 1.2 rule 11, D-11) ----
# Callers hold _lock. Everything below needs datalib.sh (and rvd_* from ratevalidity.sh): when they are not loaded, or no data row and no
# running data session exists, each function returns at once and mf_reconcile behaves exactly as before.
_mf_data_loaded() { type data_lock >/dev/null 2>&1 && type _data_file_stage_excl >/dev/null 2>&1; }
_mf_data_has() { [ -s "$1" ] && $BB grep -q "^$2 " "$1" 2>/dev/null; }      # $1 = file, $2 = MAC: the file has a row for it
# Every refusal is flagged (D-11): one syslog line, and one line "OLD NEW UPTIME" in the tmpfs file the admin Sessions page reads.
_mf_data_flag() {   # $1 = old, $2 = new, $3 = why
    local _up _rest
    read -r _up _rest < /proc/uptime 2>/dev/null; _up=${_up%%.*}
    printf '%s %s %s\n' "$1" "$2" "${_up:-0}" >> "${DATA_CONFLICTS:-/tmp/data_conflicts.txt}" 2>/dev/null
    logger -t macfix "data: left $1 and $2 as they are: $3" 2>/dev/null
}
# Sets MF_DATA_VERDICT:
#   ok            move the data row if the old MAC has one
#   refuse_data   leave both data rows where they are; the time rows are reconciled as usual. Chosen when both MACs have a data row, or the
#                 old MAC has a data balance (paused or running) and the new one runs time (D-41)
#   refuse_all    the old MAC runs TIME and the new one runs DATA: moving the time session would leave the new MAC in SESSION_FILE and
#                 DATA_ACTIVE_FILE at once (I-2, A-30), so the session and users moves are skipped too
# The old MAC's RUNNING session has just moved to a MAC that has PAUSED time of its own: add that time to the session. Left alone, the
# next sync_to_persistent_db would drop the paused row (the MAC has a session) and keep the old MAC's row as a second, paused copy of the
# running time. $1 = old, $2 = new. Call inside _lock, after the session row was moved and the users.txt merge was refused.
_mf_fold_paused() {
    local row ses rem tot now exp stot rc=0
    row=$($BB grep "^$2 paused " "$USERS_FILE" 2>/dev/null | $BB head -n 1)
    ses=$($BB grep "^$2 " "$SESSION_FILE" 2>/dev/null | $BB head -n 1)
    [ -n "$row" ] && [ -n "$ses" ] || return 1
    rem=$(printf '%s' "$row" | $BB awk '{print $3 + 0}'); tot=$(printf '%s' "$row" | $BB awk '{print $4 + 0}')
    [ "$tot" -ge "$rem" ] || tot=$rem
    exp=$(printf '%s' "$ses" | $BB awk '{print $2 + 0}'); stot=$(printf '%s' "$ses" | $BB awk '{print $3 + 0}')
    now=$(_mf_now)
    [ "$exp" -gt "$now" ] || return 1
    # users.txt first: when it cannot be read or written, nothing has changed yet
    $BB grep -v -e "^$1 " -e "^$2 " "$USERS_FILE" > "${USERS_FILE}.tmp" 2>/dev/null || rc=$?
    if [ "$rc" -gt 1 ]; then rm -f "${USERS_FILE}.tmp" 2>/dev/null; return 1; fi
    # the part of the paused time whose "Valid" limit has passed is gone, as with a resume
    RV_FORFEITED=0
    type rv_apply_resume >/dev/null 2>&1 && rv_apply_resume "$2" "$now"
    rem=$(( rem - ${RV_FORFEITED:-0} )); tot=$(( tot - ${RV_FORFEITED:-0} ))
    [ "$rem" -gt 0 ] || { rem=0; tot=0; }
    exp=$(( exp + rem )); stot=$(( stot + tot ))
    printf '%s active %d %d %s\n' "$2" "$(( exp - now ))" "$stot" "$(_mf_fmt_secs "$(( exp - now ))")" >> "${USERS_FILE}.tmp"
    $BB mv "${USERS_FILE}.tmp" "$USERS_FILE" || return 1
    $BB chmod 600 "$USERS_FILE" 2>/dev/null
    $BB grep -v "^$2 " "$SESSION_FILE" > "${SESSION_FILE}.tmp" 2>/dev/null
    printf '%s %d %d\n' "$2" "$exp" "$stot" >> "${SESSION_FILE}.tmp"
    $BB mv "${SESSION_FILE}.tmp" "$SESSION_FILE"
    $BB chmod 600 "$SESSION_FILE" 2>/dev/null
    return 0
}

_mf_data_check() {   # $1 = old, $2 = new
    MF_DATA_VERDICT=ok
    _mf_data_loaded || return 0
    local _o_act=0 _n_act=0 _o_row=0 _n_row=0 _o_ses=0 _n_ses=0
    _mf_data_has "$DATA_ACTIVE_FILE" "$1" && _o_act=1
    _mf_data_has "$DATA_ACTIVE_FILE" "$2" && _n_act=1
    _mf_data_has "$DATA_FILE" "$1" && _o_row=1
    _mf_data_has "$DATA_FILE" "$2" && _n_row=1
    [ -n "$SESSION_FILE" ] && _mf_data_has "$SESSION_FILE" "$1" && _o_ses=1
    [ -n "$SESSION_FILE" ] && _mf_data_has "$SESSION_FILE" "$2" && _n_ses=1
    if [ "$_o_ses" = 1 ] && [ "$_n_act" = 1 ]; then
        MF_DATA_VERDICT=refuse_all; _mf_data_flag "$1" "$2" "the old MAC runs time and the new one runs data"
    elif { [ "$_o_row" = 1 ] || [ "$_o_act" = 1 ]; } && [ "$_n_ses" = 1 ]; then
        MF_DATA_VERDICT=refuse_data; _mf_data_flag "$1" "$2" "the old MAC has a data balance (paused or running) and the new one runs time"
    elif [ "$_o_row" = 1 ] && [ "$_n_row" = 1 ]; then
        MF_DATA_VERDICT=refuse_data; _mf_data_flag "$1" "$2" "both have a data balance"
    fi
    return 0
}
# Rename the DATA_FILE row old -> new (every other field untouched). The caller holds DATA_LOCK. Returns 1 and changes nothing on a read error.
_mf_data_rename_row() {
    local _row
    _row=$($BB grep "^$1 " "$DATA_FILE" 2>/dev/null | $BB head -1)
    [ -n "$_row" ] || return 1
    _data_file_stage_excl "$1" || return 1
    printf '%s\n' "${2}${_row#"$1"}" >> "${DATA_FILE}.tmp" && _data_file_commit && return 0
    $BB rm -f "${DATA_FILE}.tmp" 2>/dev/null; return 1
}
# Move the old MAC's data balance (and its running session) to the new MAC. Only after _mf_data_check said ok. Under DATA_LOCK, bounded (5 s), else
# nothing is changed. A PAUSED balance is just renamed (plus its validity row, rvd_reconcile_mac). A RUNNING session keeps running on the new MAC:
# exact snapshot and flush first, then the new rules and baselines are read, the rows renamed, the old rules removed (a new MAC means new rules and a new
# class, spec 3). When the new MAC has no usable class id, or is whitelisted, the session is PAUSED on the new MAC instead (balance kept, customer resumes).
_mf_data_move() {   # $1 = old, $2 = new
    local _old="$1" _new="$2" _tk=0 _cid="" _row _rest _rc=0
    _mf_data_loaded || return 0
    _mf_data_has "$DATA_FILE" "$_old" || return 0
    _data_lock_held || { data_lock 50 || { logger -t macfix "data: DATA_LOCK busy, balance of $_old not moved" 2>/dev/null; return 1; }; _tk=1; }
    if _mf_data_has "$DATA_ACTIVE_FILE" "$_old"; then
        data_snapshot_mac "$_old"
        data_flush_all || { _data_unlock_if "$_tk"; return 1; }
        data_is_whitelisted "$_new" || _cid=$(_data_ip_to_cid "$_new")
        if [ -z "$_cid" ]; then
            data_pause_mac "$_old" || { _data_unlock_if "$_tk"; return 1; }        # paused: rules gone, row dropped, balance flushed
        else
            if ! _data_rules_add "$_new"; then _data_unlock_if "$_tk"; return 1; fi
            if ! _data_read_base "$_new" "$_cid"; then
                [ "$_DATA_NAT_NEW" = 1 ] && iptables -t nat -D HOTSPOT -m mac --mac-source "$_new" -j RETURN 2>/dev/null
                [ "$_DATA_FWD_NEW" = 1 ] && iptables -t filter -D HOTSPOT_FWD -m mac --mac-source "$_new" -j ACCEPT 2>/dev/null
                _data_unlock_if "$_tk"; return 1
            fi
            _row=$($BB grep "^${_old} " "$DATA_ACTIVE_FILE" 2>/dev/null | $BB head -1)
            _rest=$(printf '%s' "$_row" | $BB awk '{ printf "%s %s %s %s", $5, $6, $7, $8 }')
            if ! _mf_data_rename_row "$_old" "$_new"; then
                [ "$_DATA_NAT_NEW" = 1 ] && iptables -t nat -D HOTSPOT -m mac --mac-source "$_new" -j RETURN 2>/dev/null
                [ "$_DATA_FWD_NEW" = 1 ] && iptables -t filter -D HOTSPOT_FWD -m mac --mac-source "$_new" -j ACCEPT 2>/dev/null
                _data_unlock_if "$_tk"; return 1
            fi
            _data_active_drop "$_old"
            _data_active_put "$_new $_cid $DATA_UL_BASE $DATA_DL_BASE $_rest" || _rc=1
            _data_rules_del "$_old"
            type rvd_reconcile_mac >/dev/null 2>&1 && rvd_reconcile_mac "$_old" "$_new"
            _data_unlock_if "$_tk"; return $_rc
        fi
    fi
    _mf_data_rename_row "$_old" "$_new" || _rc=1
    type rvd_reconcile_mac >/dev/null 2>&1 && rvd_reconcile_mac "$_old" "$_new"
    _data_unlock_if "$_tk"
    return $_rc
}

mf_reconcile() {
    MF_COOKIE_HEADER=""; MF_SIG=""; _mf_sig_of=""
    # Shape-check CLIENT_MAC first and UNCONDITIONALLY - ahead of the
    # MAC_RANDOMIZATION_FIX toggle below, not behind it. login.sh/logout.sh/
    # status.sh/coin.sh each already refuse to proceed on an empty
    # CLIENT_MAC right after calling this function; blanking a malformed
    # (non-empty, non-shape) value here means every one of those existing
    # guards is what ends up rejecting it, in all four callers, whether or
    # not this feature happens to be enabled - instead of leaving each
    # caller's own grep "^${mac} " / iptables --mac-source call to trust
    # whatever shape CLIENT_MAC arrived in. Everything below still treats
    # CLIENT_MAC/PREV_MAC as a plain literal token, so this is the one
    # place a bad value from a future caller gets stopped, rather than
    # turning into a BRE metacharacter or an unexpected iptables argument
    # five call sites downstream.
    case "$CLIENT_MAC" in
        ''|[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]) ;;
        *) CLIENT_MAC=""; return 0 ;;
    esac
    [ "${MAC_RANDOMIZATION_FIX:-1}" = "1" ] || return 0
    [ -n "$CLIENT_MAC" ] && [ "$CLIENT_MAC" != "00:00:00:00:00:00" ] || return 0

    _mf_row=""
    if ! _mf_verify_cookie; then
        # First time we've seen this browser (or its old cookie didn't
        # verify) — mint a fresh identity. It cannot have a row yet.
        _mf_new_id
        [ -z "$MF_FP_ID" ] || _mf_row="  "
    fi

    # Unlocked read: Read PREV_MAC and perform the liveness probe before
    # taking _lock so the ARP timeout (~1s) doesn't stall other clients.
    # The same read keeps the row's timestamp (D-44) and gives the clock to compare it with: "CLOCK MAC TIMESTAMP", from the last row.
    [ -n "$_mf_row" ] || _mf_row=$($BB awk -v id="$MF_FP_ID " 'index($0, id) == 1 { r = $2 " " $3 } END { print systime() " " r }' "$MACFIX_MAP_FILE" 2>/dev/null)
    _mf_clock=${_mf_row%% *}; _mf_row=${_mf_row#* }
    PREV_MAC=${_mf_row%% *}; _mf_prev_ts=${_mf_row#* }

    if [ -n "$PREV_MAC" ] && [ "$PREV_MAC" != "$CLIENT_MAC" ]; then
        _mf_last_refusal=$($BB grep " verdict=refused fp=${MF_FP_ID} " "$MACFIX_LOG_FILE" 2>/dev/null \
            | $BB tail -n 1 | $BB awk '{print $1}')
        case "$_mf_last_refusal" in ''|*[!0-9]*) _mf_last_refusal="" ;; esac
        if [ -n "$_mf_last_refusal" ]; then
            _mf_since=$(( $(date +%s 2>/dev/null || _mf_now) - _mf_last_refusal ))
            if [ "$_mf_since" -ge 0 ] && [ "$_mf_since" -lt "$MACFIX_REFUSAL_COOLDOWN" ]; then
                # Same fp_id, refused this recently already - repeat the
                # verdict without forking ping/ip neigh again.
                _mf_log_migration "refused" "$MF_FP_ID" "$PREV_MAC" "$CLIENT_MAC"
                _mf_new_id
                PREV_MAC=""
            fi
        fi
    fi

    if [ -n "$PREV_MAC" ] && [ "$PREV_MAC" != "$CLIENT_MAC" ]; then
        _mf_old_live=0
        if type ip >/dev/null 2>&1 || type arp >/dev/null 2>&1; then
            _mf_br="${HOTSPOT_BR:-br1}"

            # 1. Scoped strictly to the hotspot bridge (ignores wlan0-vxd/br0)
            #    and excludes FAILED entries in case multiple IPs exist on br1.
            _mf_old_ip=$(ip -f inet neigh show dev "$_mf_br" 2>/dev/null \
                | $BB grep -i " ${PREV_MAC} " | $BB grep -vi FAILED | $BB awk '{print $1}' | $BB head -1)
            [ -z "$_mf_old_ip" ] && _mf_old_ip=$($BB grep -i "^${PREV_MAC} " \
                /tmp/hotspot_ip_map.txt 2>/dev/null | $BB awk '{print $2}' | $BB head -1)

            if [ -n "$_mf_old_ip" ]; then
                # 2. Flush cached state to force kernel into NUD_INCOMPLETE (broadcast ARP)
                $BB arp -d "$_mf_old_ip" 2>/dev/null
                ip neigh flush to "$_mf_old_ip" dev "$_mf_br" 2>/dev/null

                # 3. Ping sends ICMP and triggers ARP request
                $BB ping -c 1 -W 1 "$_mf_old_ip" >/dev/null 2>&1

                # 4. Extract resolved MAC portably across BusyBox versions
                #    (the word after "lladdr": with "dev" in the question, ip leaves "dev br1" out of the answer, and the address is not the 5th word)
                _mf_resolved=$(ip -f inet neigh show dev "$_mf_br" 2>/dev/null | $BB awk -v a="$_mf_old_ip" '
                    $1 == a && / (REACHABLE|DELAY|PROBE)/ { for (i = 2; i < NF; i++) if ($i == "lladdr") { print $(i + 1); exit } }')

                # 5. Case-normalized comparison
                _mf_pmac_lc=$(printf '%s' "$PREV_MAC" | $BB tr 'A-Z' 'a-z')
                _mf_res_lc=$(printf '%s' "$_mf_resolved" | $BB tr 'A-Z' 'a-z')
                [ -n "$_mf_res_lc" ] && [ "$_mf_pmac_lc" = "$_mf_res_lc" ] && _mf_old_live=1
            fi
        fi

        if [ "$_mf_old_live" = "1" ]; then
            _mf_log_migration "refused" "$MF_FP_ID" "$PREV_MAC" "$CLIENT_MAC"
            _mf_new_id
            PREV_MAC=""
        fi
    fi

    # D-44: the row already holds THIS MAC and is recent: there is nothing to migrate and nothing to write, so leave the file alone. Checked here,
    # BEFORE _lock, on purpose: the check is read-only (the same unlocked read as PREV_MAC above, and the writers replace the file with one atomic
    # mv, so it sees the old or the new file, never a torn one), and _lock is the session lock every CGI shares, so taking it only to find there is
    # nothing to do would make every 5-second poll queue behind a login or a coin sale. If a migration by another request lands between this read and
    # now, the worst case is that this call does not write the old MAC back over it. The cookie is still built.
    if [ -n "$PREV_MAC" ] && [ "$PREV_MAC" = "$CLIENT_MAC" ] && _mf_map_fresh "$_mf_prev_ts" "$_mf_clock"; then
        _mf_set_cookie
        return 0
    fi

    # Lock is only acquired when mutating files and iptables
    _lock

    if [ -n "$PREV_MAC" ] && [ "$PREV_MAC" != "$CLIENT_MAC" ]; then
        _mf_time_moved=0
        _mf_data_check "$PREV_MAC" "$CLIENT_MAC"      # data-based rates: MF_DATA_VERDICT (always "ok" when no data is in play)
        if [ "$MF_DATA_VERDICT" != "refuse_all" ] && _mf_reconcile_row "$SESSION_FILE" "$PREV_MAC" "$CLIENT_MAC" session; then
            _mf_time_moved=1
            iptables -t nat -D HOTSPOT -m mac --mac-source "$PREV_MAC" -j RETURN 2>/dev/null
            iptables -t filter -D HOTSPOT_FWD -m mac --mac-source "$PREV_MAC" -j ACCEPT 2>/dev/null
            iptables -t nat -D HOTSPOT -m mac --mac-source "$CLIENT_MAC" -j RETURN 2>/dev/null
            iptables -t filter -D HOTSPOT_FWD -m mac --mac-source "$CLIENT_MAC" -j ACCEPT 2>/dev/null
            iptables -t nat -I HOTSPOT 1 -m mac --mac-source "$CLIENT_MAC" -j RETURN 2>/dev/null
            iptables -t filter -I HOTSPOT_FWD 1 -m mac --mac-source "$CLIENT_MAC" -j ACCEPT 2>/dev/null
        fi
        if [ "$MF_DATA_VERDICT" != "refuse_all" ]; then
            if _mf_reconcile_row "$USERS_FILE" "$PREV_MAC" "$CLIENT_MAC" users; then _mf_time_moved=1
            elif [ "$_mf_time_moved" = 1 ]; then _mf_fold_paused "$PREV_MAC" "$CLIENT_MAC"; fi
        fi
        _mf_reconcile_row "$MACFIX_BANK_FILE" "$PREV_MAC" "$CLIENT_MAC" bank
        _mf_reconcile_row "$MACFIX_FREE_FILE" "$PREV_MAC" "$CLIENT_MAC" free
        # The "Valid" limit belongs to the time: it moves only when the time did. Moved alone, it put the deadline of the old MAC's paused
        # (free) time on the new MAC's paid time.
        [ "$_mf_time_moved" = 1 ] && type rv_reconcile_mac >/dev/null 2>&1 && rv_reconcile_mac "$PREV_MAC" "$CLIENT_MAC"
        [ "$MF_DATA_VERDICT" = "ok" ] && _mf_data_move "$PREV_MAC" "$CLIENT_MAC"
        # paused by the router, not by the customer: that goes with the time, or Auto-Resume does not work on the new address
        _mf_ap=/lmepisowifi/hotspot_data/auto_paused.txt
        [ "$_mf_time_moved" = 1 ] && $BB grep -qx "$PREV_MAC" "$_mf_ap" 2>/dev/null \
            && $BB sed "s/^$PREV_MAC\$/$CLIENT_MAC/" "$_mf_ap" > "$_mf_ap.tmp" 2>/dev/null && $BB mv "$_mf_ap.tmp" "$_mf_ap"
        _mf_coin_move "$PREV_MAC" "$CLIENT_MAC"
        # the upload mark of the old address: the watchdog gives the new one its own
        [ "$_mf_time_moved" = 1 ] && iptables -t mangle -S FORWARD 2>/dev/null | $BB grep -i -e "--mac-source $PREV_MAC " | $BB sed 's/^-A/-D/' \
            | while read -r _mf_rule; do iptables -t mangle $_mf_rule 2>/dev/null; done
        _mf_log_migration "applied" "$MF_FP_ID" "$PREV_MAC" "$CLIENT_MAC"
    fi

    local now
    now=$(date +%s 2>/dev/null || _mf_now)
    case "$now" in ''|*[!0-9]*) now=0 ;; esac
    # A row written before the clock was set (1970, after a power cut) is as old as now, not 30 days too old: it was thrown away, and the phone was
    # not recognised any more when it came back with a new address.
    $BB awk -v id="$MF_FP_ID " -v now="$now" -v cutoff="$(( now - MACFIX_MAP_MAX_AGE ))" '
        index($0, id) == 1 { next } $3 < 1000000000 && now > 1000000000 { $3 = now } $3 >= cutoff' "$MACFIX_MAP_FILE" \
        > "${MACFIX_MAP_FILE}.tmp" 2>/dev/null
    # No identity (sha256sum is missing): no row, it would be taken for everybody's.
    [ -z "$MF_FP_ID" ] || printf '%s %s %s\n' "$MF_FP_ID" "$CLIENT_MAC" "$now" >> "${MACFIX_MAP_FILE}.tmp"
    $BB mv "${MACFIX_MAP_FILE}.tmp" "$MACFIX_MAP_FILE"
    $BB chmod 600 "$MACFIX_MAP_FILE" 2>/dev/null
    _unlock

    _mf_set_cookie
}
