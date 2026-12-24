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

# /lmepisowifi/hotspot/ratevalidity.sh — WiFi Rates expiry/validity buckets
# ============================================================================
# A rate in COIN_RATES can carry a third ":validity" field (minutes; 0/absent
# = never expires): "5:90:540" = ₱5 buys 90 minutes that must be used or
# resumed within 540 minutes (9h) of being granted, or whatever's left
# forfeits. Rates with no validity behave exactly as before.
#
# A customer's remaining time is really up to TWO pools: an expiring pool
# (backed by this file) with a hard deadline, and an implicit no-expiry pool
# that is just the rest of USERS_FILE/SESSION_FILE's own REMAIN/TOTAL — this
# file never needs to know that second number, only how much of it is the
# expiring kind. Expiring time is always treated as spent before no-expiry
# time (see rv_grant), so once the expiring pool hits zero the rest of a
# customer's balance is ordinary unlimited-validity time again.
#
# The deadline only matters while a session is PAUSED (offline, not
# ticking): pausing freezes the expiring pool's remaining seconds; if the
# customer doesn't resume before the deadline, that frozen chunk forfeits at
# the next Resume/top-up attempt (see rv_apply_resume) — the pool is never
# force-checked mid-session while a customer stays actively connected.
# Deliberate scope limit: if a validity window is configured shorter than
# its own rate's duration, a customer who never pauses simply never
# triggers a forfeiture (they'll naturally burn through the whole grant,
# expiring bucket first, well before the deadline could matter).
#
# CLOCK — everything here is /proc/uptime, never the wall clock. A device
# with no RTC (or one that hasn't synced yet after a cold boot) can't be
# trusted to know what time it is, so a wall-clock deadline is either
# unenforceable or wrong on exactly the devices that need it most. Uptime
# has no such problem, but it comes with a real trade-off: an uptime value
# only means anything within the boot that produced it. That trade-off is
# deliberately turned into the reboot policy below rather than worked
# around.
#
# REBOOT POLICY — [comment corrected for the data-rates milestone (spec 5.4
# item 4); the code is unchanged and is what this describes.] A PAUSED
# (frozen) bucket is NOT forfeited just because the box rebooted. Once a
# reboot is detected the bucket is judged by the window it still had when it
# was frozen: it forfeits only if it had ALREADY expired at freeze time
# (FREEZE_UPTIME >= DEADLINE_UPTIME); otherwise it is kept and the deadline is
# re-anchored to the new boot (resume_uptime + (DEADLINE_UPTIME -
# FREEZE_UPTIME)), so time with the power off does not count against it.
# Detection: every frozen row names the boot that wrote it (5th field,
# /proc/sys/kernel/random/boot_id), like the data buckets (rvd_*, below). A
# different id means a reboot, whatever the uptimes look like. Rows without
# one (written before this field existed, or while the id was unreadable) are
# judged by uptime alone: a reading LOWER than FREEZE_UPTIME can only mean a
# reboot. That misses a reboot once the new boot has been up longer than the
# old one was at the pause, so rv_stamp_boot() completes old rows at the next
# start of the hotspot, while the uptime is still low.
#
# A LIVE (actively ticking, not paused) bucket has no reboot policy to
# apply directly — same as a paused bucket, there's no way to recover real
# elapsed time from uptime alone across a reboot. Historically this file
# just left it at that: RV_LIVE_FILE is tmpfs, so a live bucket was simply
# gone after any reboot, forced or not, same as SESSION_FILE — except
# SESSION_FILE's balance actually survives a reboot too, via
# lmehspt.sh's periodic sync_to_persistent_db() mirroring it into
# persistent USERS_FILE every 5 minutes and once at boot. A live bucket
# had no equivalent, so its deadline/validity constraint (not the
# underlying money-value time itself) was the one thing that didn't
# survive — it just silently stopped being enforced, rather than
# forfeiting like the paused case already correctly does.
#
# rv_snapshot_live() closes that gap: called on the same 5-minute cadence
# as sync_to_persistent_db() (see lmehspt.sh's main loop), it writes each
# currently-live bucket's remaining-seconds/deadline into RV_FROZEN_FILE as
# a dormant shadow row, without touching RV_LIVE_FILE or the session
# itself. rv_peek() always checks RV_LIVE_FILE first, so a live MAC's own
# shadow row is inert and never consulted while that MAC really is live —
# it only becomes visible once RV_LIVE_FILE is wiped out from under it by
# a reboot, at which point the
# reboot detection in _rv_rebooted() applies to it exactly as it would to
# a real pause, forfeiting the same way. rv_freeze()/rv_apply_resume()
# both already clear any stale RV_FROZEN_FILE row for a MAC before writing
# their own real one, so a leftover shadow row never conflicts with an
# actual freeze or resume — the real event always wins. Worst case, a
# shadow row can be up to ~5 minutes stale at the moment of a reboot, the
# same staleness SESSION_FILE's own USERS_FILE mirror already accepts.
#
# STORAGE — split the same way SESSION_FILE/USERS_FILE already are: while a
# bucket is "live" (ticking down as part of an active session) it's kept
# in a boundary form anchored to /proc/uptime — meaningless across a
# reboot — so that half lives in tmpfs. Once frozen (paused, or a live
# bucket's periodic shadow copy), a bucket is a plain seconds count plus
# the uptime deadline/reboot-detection pair above, all three perfectly
# safe to persist, so that half lives in hotspot_data, exactly like
# USERS_FILE's paused rows. A MAC is never in both files with a row that
# actually MATTERS at once — a live MAC's shadow row in RV_FROZEN_FILE is
# real storage but a dormant standby, not a second live bucket.
#   RV_LIVE_FILE   "MAC BOUNDARY_UPTIME DEADLINE_UPTIME"              (tmpfs)
#   RV_FROZEN_FILE "MAC REMAIN_SECS FREEZE_UPTIME DEADLINE_UPTIME BOOT" (hotspot_data)
# Absence from both = no expiring bucket at all (the common case for a
# purely no-expiry balance, or a rate purchased with no validity set).
#
# Sourced by: coin_result.sh (rv_grant), coin.sh/login.sh/logout.sh/
# status.sh (mf_reconcile's rv_reconcile_mac call + their own pause/resume/
# display use), lmehspt.sh (pause_session + the expiry watchdog + the
# periodic rv_snapshot_live() call alongside sync_to_persistent_db()),
# macfix.sh (optionally, via rv_reconcile_mac — see there), hotspot.cgi and
# notify.sh's Telegram bot (the admin "kick" == pause action in each).
# Requires the sourcing script to already define BB.
# ============================================================================

RV_LIVE_FILE="/tmp/rate_validity_live.txt"
RV_FROZEN_FILE="/lmepisowifi/hotspot_data/rate_validity.txt"

_rv_now_uptime() { $BB awk '{print int($1)}' /proc/uptime 2>/dev/null; }

# " <boot id>" of this boot, ready to be the end of a frozen row, into _RV_TAG; empty when the id cannot be read
_rv_tag() { _RV_TAG=""; _rvd_boot_load && _RV_TAG=" $_RVD_CUR_BOOT"; return 0; }

# True (rc 0) if the frozen bucket in RV_FREEZE_UPTIME / RV_BOOT (rv_peek or _rv_load_frozen first) was written before the last
# reboot. $1 = uptime now. False for a live bucket (RV_FREEZE_UPTIME 0).
_rv_rebooted() {
    [ "${RV_FREEZE_UPTIME:-0}" -gt 0 ] || return 1
    if [ "${#RV_BOOT}" -eq 36 ] && _rvd_boot_load; then
        [ "$RV_BOOT" != "$_RVD_CUR_BOOT" ]
        return
    fi
    [ "$1" -lt "$RV_FREEZE_UPTIME" ]
}

# Rows that the caller has read already, for the read-only rv_peek / rvd_peek of status.sh: with RV_ROWS_OF = the MAC they take these
# (empty = no row) and do not open the files. Only for a process that reads the rows, uses them at once and ends.
RV_ROWS_OF=""; RV_ROW_LIVE=""; RV_ROW_FROZEN=""; RVD_ROW_ACTIVE=""; RVD_ROW_FROZEN=""; RVD_ROW_DATA=""

_rv_grep_row() {
    # $1=file $2=mac
    [ -f "$1" ] || return 0
    $BB grep "^$2 " "$1" 2>/dev/null | $BB head -1
}

# Is there room on the flash to write a customer file anew? With a full flash the new file was cut short without an error (BusyBox grep and echo say
# nothing), and the mv after it replaced everybody's balance with what had fitted. All writers of such files ask here first and leave the old file.
_flash_room() {
    local _k
    _k=$($BB df -k /lmepisowifi/hotspot_data 2>/dev/null | $BB awk 'END { print $(NF - 2) }')
    case "$_k" in ''|*[!0-9]*) return 0 ;; esac
    [ "$_k" -lt 96 ] || return 0
    logger -t lmehspt "the flash is full ($_k KB free): customer data is not written. Remove uploaded sounds, pictures or pages." 2>/dev/null
    return 1
}

# Stages "$1.tmp" with every line of file $1 except MAC $2's, WITHOUT
# committing — same exclude-then-recommit idiom (and the same refuse-on-
# read-error guard) as _users_file_stage_excl elsewhere in this project.
# Call this INSIDE the caller's own _lock.
_rv_stage_excl() {
    local file="$1" mac="$2" existed=0 rc=0
    [ -e "$file" ] && existed=1
    case "$file" in /tmp/*) ;; *) _flash_room || return 1 ;; esac
    $BB grep -v "^${mac} " "$file" > "${file}.tmp" 2>/dev/null || rc=$?
    if [ "$existed" -eq 1 ] && [ "$rc" -gt 1 ]; then
        rm -f "${file}.tmp" 2>/dev/null
        return 1
    fi
    return 0
}
_rv_commit() {
    $BB mkdir -p /lmepisowifi/hotspot_data 2>/dev/null
    $BB mv "${1}.tmp" "$1"
}

# Removes MAC $1's row from both files. A bucket can only ever legitimately
# be "no row anywhere", or exactly one row in exactly one of the two files
# — never both at once, so clearing both is always safe.
rv_clear() {
    local mac="$1"
    _rv_stage_excl "$RV_LIVE_FILE" "$mac"   && _rv_commit "$RV_LIVE_FILE"
    _rv_stage_excl "$RV_FROZEN_FILE" "$mac" && _rv_commit "$RV_FROZEN_FILE"
}

# Sets RV_REMAIN / RV_DEADLINE to MAC $1's CURRENT expiring-bucket state —
# both 0 if it has none. Also sets RV_FREEZE_UPTIME (0 unless the bucket is
# currently frozen), for the reboot-detection check in rv_peek_forfeit /
# rv_apply_resume below — see REBOOT POLICY above. Checks the live file
# first (decaying its boundary against $2, defaulting to right now, if
# found), then the frozen one (already static values, no decay needed).
# Read-only; never itself judges forfeiture.
rv_peek() {
    local mac="$1" now_up="${2:-$(_rv_now_uptime)}" row boundary deadline remain freeze_up _x
    RV_REMAIN=0; RV_DEADLINE=0; RV_FREEZE_UPTIME=0; RV_BOOT=""

    if [ -n "$mac" ] && [ "$RV_ROWS_OF" = "$mac" ]; then row=$RV_ROW_LIVE; else row=$(_rv_grep_row "$RV_LIVE_FILE" "$mac"); fi
    if [ -n "$row" ]; then
        read -r _x boundary deadline _x <<EOT
$row
EOT
        case "$boundary" in ''|*[!0-9]*) boundary=0 ;; esac
        case "$deadline" in ''|*[!0-9]*) deadline=0 ;; esac
        remain=$(( boundary - now_up ))
        [ "$remain" -lt 0 ] && remain=0
        RV_REMAIN=$remain
        RV_DEADLINE=$deadline
        return 0
    fi

    if [ -n "$mac" ] && [ "$RV_ROWS_OF" = "$mac" ]; then row=$RV_ROW_FROZEN; else row=$(_rv_grep_row "$RV_FROZEN_FILE" "$mac"); fi
    if [ -n "$row" ]; then
        read -r _x remain freeze_up deadline RV_BOOT _x <<EOT
$row
EOT
        case "$remain" in ''|*[!0-9]*) remain=0 ;; esac
        case "$freeze_up" in ''|*[!0-9]*) freeze_up=0 ;; esac
        case "$deadline" in ''|*[!0-9]*) deadline=0 ;; esac
        RV_REMAIN=$remain
        RV_DEADLINE=$deadline
        RV_FREEZE_UPTIME=$freeze_up
    fi
}

# True (rc 0) if MAC $1's currently-frozen bucket (RV_REMAIN/RV_DEADLINE/
# RV_FREEZE_UPTIME — call rv_peek first) has forfeited as of uptime $2:
# either its deadline has passed, or a reboot happened since it was frozen
# — see REBOOT POLICY above. Pure predicate — reads the RV_* globals rv_peek
# already set, writes nothing, judges nothing about a live (non-frozen)
# bucket (RV_FREEZE_UPTIME is 0 there, so only the deadline arm can fire,
# same as before this bucket ever had a reboot to worry about).
_rv_forfeited() {
    local now_up="$1"
    [ "${RV_REMAIN:-0}" -gt 0 ] || return 1

    # If a reboot occurred while frozen, only forfeit if it had ALREADY
    # expired before the freeze/reboot.
    if _rv_rebooted "$now_up"; then
        if [ "${RV_DEADLINE:-0}" -gt 0 ] && [ "${RV_FREEZE_UPTIME:-0}" -ge "${RV_DEADLINE:-0}" ]; then
            return 0
        fi
        return 1
    fi

    # Normal check within the same boot
    if [ "${RV_DEADLINE:-0}" -gt 0 ] && [ "$now_up" -gt "$RV_DEADLINE" ]; then
        return 0
    fi
    return 1
}

# Read-only variant for a hot, frequently-polled caller (status.sh): sets
# RV_FORFEITABLE to how many seconds of MAC $1's bucket WOULD forfeit if
# resumed/checked right now (0 if none, or it's not yet forfeit-eligible).
# Never writes anything — the actual forfeiture is only ever committed by
# rv_apply_resume, at an actual resume/top-up.
rv_peek_forfeit() {
    local now_up="${2:-$(_rv_now_uptime)}"
    rv_peek "$1" "$now_up"
    RV_FORFEITABLE=0
    if _rv_forfeited "$now_up"; then
        RV_FORFEITABLE=$RV_REMAIN
    elif [ "${RV_DEADLINE:-0}" -gt "${RV_FREEZE_UPTIME:-0}" ] && _rv_rebooted "$now_up"; then
        # what a Resume right now would make of it: the caller shows RV_DEADLINE as "expires in"
        RV_DEADLINE=$(( now_up + RV_DEADLINE - RV_FREEZE_UPTIME ))
    fi
    return 0
}

# Call whenever a session pauses (auto-pause, manual logout, admin kick) —
# freezes MAC $1's expiring bucket, if it has one, out of the live file and
# into the frozen one at pause time $2 (uptime), recording $2 itself as the
# new FREEZE_UPTIME (see REBOOT POLICY above). $3, if given, clamps the
# frozen amount to at most that many seconds (the ACTUAL total being
# paused) as a defensive safety net. No-op (and clears any stale row) once
# there's nothing left to freeze. Mirrors rv_apply_resume/rv_peek_forfeit's
# scope note: freezing an already-frozen bucket (re-kicking, in practice
# never reachable — pause_session()/logout.sh/hotspot.cgi/notify.sh all
# only ever call this on a currently-active MAC) does not itself re-check
# forfeiture; that's only ever evaluated at the next Resume/top-up attempt.
rv_freeze() {
    local mac="$1" pause_up="$2" clamp="${3:-}"
    rv_peek "$mac" "$pause_up"
    if [ -n "$clamp" ] && [ "${RV_REMAIN:-0}" -gt "$clamp" ]; then
        RV_REMAIN=$clamp
    fi

    # Re-anchor deadline if freezing across a reboot
    if _rv_rebooted "$pause_up"; then
        if [ "${RV_DEADLINE:-0}" -gt "$RV_FREEZE_UPTIME" ]; then
            RV_DEADLINE=$(( pause_up + (RV_DEADLINE - RV_FREEZE_UPTIME) ))
        fi
    fi

    _rv_stage_excl "$RV_LIVE_FILE" "$mac" && _rv_commit "$RV_LIVE_FILE"

    if [ "${RV_REMAIN:-0}" -le 0 ]; then
        _rv_stage_excl "$RV_FROZEN_FILE" "$mac" && _rv_commit "$RV_FROZEN_FILE"
        return 0
    fi
    if _rv_stage_excl "$RV_FROZEN_FILE" "$mac"; then
        _rv_tag
        printf '%s %d %d %d%s\n' "$mac" "$RV_REMAIN" "$pause_up" "${RV_DEADLINE:-0}" "$_RV_TAG" >> "${RV_FROZEN_FILE}.tmp"
        _rv_commit "$RV_FROZEN_FILE"
    fi
}

# Call whenever a paused session is about to become active again (an
# explicit Resume tap, or a voucher/coin top-up stacking onto a paused
# balance). $2 = uptime "now" for the resulting active session. Moves any
# still-valid frozen bucket into the live file anchored at $2, or forfeits
# (drops) one whose deadline has passed or that was rebooted through while
# frozen — see REBOOT POLICY above. Sets RV_FORFEITED to the seconds just
# forfeited (0 if none) — the caller MUST subtract this from whatever
# remaining/total it is about to grant back.
rv_apply_resume() {
    local mac="$1" resume_up="$2"
    rv_peek "$mac" "$resume_up"
    RV_FORFEITED=0

    _rv_stage_excl "$RV_LIVE_FILE" "$mac"   && _rv_commit "$RV_LIVE_FILE"
    _rv_stage_excl "$RV_FROZEN_FILE" "$mac" && _rv_commit "$RV_FROZEN_FILE"

    [ "${RV_REMAIN:-0}" -gt 0 ] || return 0

    if _rv_forfeited "$resume_up"; then
        RV_FORFEITED=$RV_REMAIN
        return 0
    fi

    # Across a reboot, re-anchor the deadline to the new boot's uptime:
    if _rv_rebooted "$resume_up"; then
        if [ "${RV_DEADLINE:-0}" -gt "$RV_FREEZE_UPTIME" ]; then
            RV_DEADLINE=$(( resume_up + (RV_DEADLINE - RV_FREEZE_UPTIME) ))
        fi
    fi

    # 1. Update RAM live file
    if _rv_stage_excl "$RV_LIVE_FILE" "$mac"; then
        printf '%s %d %d\n' "$mac" "$(( resume_up + RV_REMAIN ))" "${RV_DEADLINE:-0}" >> "${RV_LIVE_FILE}.tmp"
        _rv_commit "$RV_LIVE_FILE"
    fi

    # 2. IMMEDIATELY record shadow row to persistent storage on Flash
    if _rv_stage_excl "$RV_FROZEN_FILE" "$mac"; then
        _rv_tag
        printf '%s %d %d %d%s\n' "$mac" "$RV_REMAIN" "$resume_up" "${RV_DEADLINE:-0}" "$_RV_TAG" >> "${RV_FROZEN_FILE}.tmp"
        _rv_commit "$RV_FROZEN_FILE"
        busybox sync 2>/dev/null
    fi
}

# --- data-rates milestone (spec 5.4): frozen-mode support for time buckets ----

# Loads MAC $1's row from RV_FROZEN_FILE ONLY into RV_REMAIN / RV_DEADLINE /
# RV_FREEZE_UPTIME (all 0 if it has none). Unlike rv_peek this never looks at
# RV_LIVE_FILE, so a "frozen" caller can never fold a live bucket into the
# frozen file.
_rv_load_frozen() {
    local row _m remain freeze_up deadline boot
    RV_REMAIN=0; RV_DEADLINE=0; RV_FREEZE_UPTIME=0; RV_BOOT=""
    row=$(_rv_grep_row "$RV_FROZEN_FILE" "$1")
    [ -n "$row" ] || return 0
    read -r _m remain freeze_up deadline boot <<EOT
$row
EOT
    case "$remain" in ''|*[!0-9]*) remain=0 ;; esac
    case "$freeze_up" in ''|*[!0-9]*) freeze_up=0 ;; esac
    case "$deadline" in ''|*[!0-9]*) deadline=0 ;; esac
    RV_REMAIN=$remain; RV_FREEZE_UPTIME=$freeze_up; RV_DEADLINE=$deadline; RV_BOOT=$boot
}

# Resolve-only half of rv_apply_resume: judges MAC $1's FROZEN bucket at uptime
# $2. Forfeited: the row is dropped and RV_FORFEITED is set to the seconds
# lost (the caller subtracts them, grant protocol G1). Kept: if a reboot is
# detected the deadline is re-anchored to this boot exactly as rv_apply_resume
# does, and the FROZEN row is rewritten. Never writes RV_LIVE_FILE and never
# makes the bucket live.
rv_resolve_frozen() {
    local mac="$1" now_up="$2"
    RV_FORFEITED=0
    _rv_load_frozen "$mac"
    [ "${RV_REMAIN:-0}" -gt 0 ] || return 0

    if _rv_forfeited "$now_up"; then
        RV_FORFEITED=$RV_REMAIN
        _rv_stage_excl "$RV_FROZEN_FILE" "$mac" && _rv_commit "$RV_FROZEN_FILE"
        return 0
    fi

    if _rv_rebooted "$now_up"; then
        if [ "${RV_DEADLINE:-0}" -gt "$RV_FREEZE_UPTIME" ]; then
            RV_DEADLINE=$(( now_up + (RV_DEADLINE - RV_FREEZE_UPTIME) ))
        fi
        if _rv_stage_excl "$RV_FROZEN_FILE" "$mac"; then
            _rv_tag
            printf '%s %d %d %d%s\n' "$mac" "$RV_REMAIN" "$now_up" "${RV_DEADLINE:-0}" "$_RV_TAG" >> "${RV_FROZEN_FILE}.tmp"
            _rv_commit "$RV_FROZEN_FILE"
        fi
    fi
}

# rv_grant's "frozen" mode: merge a purchase into MAC $1's FROZEN bucket and
# leave it frozen (no RV_LIVE_FILE row, no activation). Same stacking formula
# as the live path. A purchase with no validity window only resolves what is
# already there.
_rv_grant_frozen() {
    local mac="$1" new_secs="${2:-0}" new_valid_secs="${3:-0}" now_up="$4"
    local exist_remain exist_deadline combined_remain combined_deadline

    rv_resolve_frozen "$mac" "$now_up"
    [ "$new_secs" -gt 0 ] && [ "$new_valid_secs" -gt 0 ] || return 0

    _rv_load_frozen "$mac"
    exist_remain=${RV_REMAIN:-0}
    exist_deadline=${RV_DEADLINE:-0}
    combined_remain=$(( exist_remain + new_secs ))
    if [ "$exist_deadline" -gt "$now_up" ]; then
        combined_deadline=$(( exist_deadline + new_valid_secs ))
    else
        combined_deadline=$(( now_up + new_valid_secs ))
    fi

    if _rv_stage_excl "$RV_FROZEN_FILE" "$mac"; then
        _rv_tag
        printf '%s %d %d %d%s\n' "$mac" "$combined_remain" "$now_up" "$combined_deadline" "$_RV_TAG" >> "${RV_FROZEN_FILE}.tmp"
        _rv_commit "$RV_FROZEN_FILE"
        busybox sync 2>/dev/null
    fi
}

# Merges a freshly-purchased expiring bucket into MAC $1's existing one (if
# any) and writes the result as a single live row anchored at $4 (uptime
# "now" of the resulting session — always active, since a successful grant
# always leaves the customer connected).
#   $2 = seconds of THIS purchase that came from a rate tier with a
#        validity window (0 if none)
#   $3 = that tier's validity duration in seconds (0 if $2 is 0)
#   $4 = current uptime
#
# Two validity windows combine into ONE pool by STACKING: if the customer
# already has a deadline in the future, this purchase's window is added on top
# of it; otherwise the window starts now. (An earlier version of this comment
# said the EARLIER deadline applied to the whole pool; the code has always
# stacked, which is also what GOAL.md asks for. Comment corrected for the
# data-rates milestone, code unchanged.)
#
#   $5 = "live" (default, byte-for-byte the behaviour described above: the
#        grantee is an ACTIVE time session and the bucket goes live) or
#        "frozen" (data-rates milestone, D-8: the purchase was made while the
#        MAC is NOT running time, e.g. it runs data or stays paused; see
#        _rv_grant_frozen). Any other value means "live".
rv_grant() {
    local mac="$1" new_secs="${2:-0}" new_valid_secs="${3:-0}" now_up="$4"
    local exist_remain exist_deadline new_deadline combined_remain combined_deadline

    if [ "${5:-live}" = "frozen" ]; then
        _rv_grant_frozen "$mac" "$new_secs" "$new_valid_secs" "$now_up"
        return $?
    fi

    if [ "$new_secs" -gt 0 ] && [ "$new_valid_secs" -gt 0 ]; then
        rv_apply_resume "$mac" "$now_up"
        rv_peek "$mac" "$now_up"
        exist_remain=${RV_REMAIN:-0}
        exist_deadline=${RV_DEADLINE:-0}

        combined_remain=$(( exist_remain + new_secs ))

        # STACK VALIDITY:
        # If the customer already has an active deadline in the future,
        # add the new validity window on top of the existing deadline.
        if [ "$exist_deadline" -gt "$now_up" ]; then
            combined_deadline=$(( exist_deadline + new_valid_secs ))
        else
            combined_deadline=$(( now_up + new_valid_secs ))
        fi

        # 1. Update RAM live file
        if _rv_stage_excl "$RV_LIVE_FILE" "$mac"; then
            printf '%s %d %d\n' "$mac" "$(( now_up + combined_remain ))" "$combined_deadline" >> "${RV_LIVE_FILE}.tmp"
            _rv_commit "$RV_LIVE_FILE"
        fi

        # 2. IMMEDIATELY record shadow row to persistent storage on Flash
        if _rv_stage_excl "$RV_FROZEN_FILE" "$mac"; then
            _rv_tag
            printf '%s %d %d %d%s\n' "$mac" "$combined_remain" "$now_up" "$combined_deadline" "$_RV_TAG" >> "${RV_FROZEN_FILE}.tmp"
            _rv_commit "$RV_FROZEN_FILE"
            busybox sync 2>/dev/null
        fi
    else
        # This purchase itself carries no validity, but a pre-existing
        # expiring bucket must still be resolved rather than left stranded.
        rv_apply_resume "$mac" "$now_up" >/dev/null
    fi
}

# Completes frozen rows that name no boot yet (see REBOOT POLICY). Call it at a start of the hotspot, inside _lock; $1 = uptime now.
#   FREEZE_UPTIME above the uptime: from an earlier boot for sure. It gets an id that no boot has.
#   else: taken as written in this boot, which is how it was judged before.
# Without a readable boot id, or with nothing to complete, the file is not touched.
rv_stamp_boot() {
    [ -s "$RV_FROZEN_FILE" ] || return 0
    _rv_tag; [ -n "$_RV_TAG" ] || return 0
    $BB awk 'NF == 4 { f = 1 } END { exit !f }' "$RV_FROZEN_FILE" 2>/dev/null || return 0
    if $BB awk -v now="$1" -v cur="${_RV_TAG# }" -v old="00000000-0000-0000-0000-000000000000" '
        NF == 4 { print $0, ($3 + 0 > now + 0) ? old : cur; next } { print }' "$RV_FROZEN_FILE" > "${RV_FROZEN_FILE}.tmp" 2>/dev/null; then
        _rv_commit "$RV_FROZEN_FILE"
    else
        rm -f "${RV_FROZEN_FILE}.tmp"
    fi
}

# Renames MAC $2 (old)'s row in file $1 onto MAC $3 (new) — or, if $3
# already has a row of its own there, leaves BOTH exactly where they are
# rather than guess how to combine them (same philosophy as macfix.sh's
# own _mf_reconcile_row declining to merge a "users" collision it isn't
# sure about).
_rv_migrate_file() {
    local file="$1" old="$2" new="$3" old_row existed=0 rc=0
    [ -f "$file" ] || return 0
    old_row=$($BB grep "^${old} " "$file" 2>/dev/null | $BB head -1)
    [ -n "$old_row" ] || return 0
    $BB grep -q "^${new} " "$file" 2>/dev/null && return 0

    [ -e "$file" ] && existed=1
    $BB grep -v "^${old} " "$file" > "${file}.tmp" 2>/dev/null || rc=$?
    if [ "$existed" -eq 1 ] && [ "$rc" -gt 1 ]; then
        rm -f "${file}.tmp" 2>/dev/null
        return 1
    fi
    printf '%s\n' "${new}${old_row#"$old"}" >> "${file}.tmp"
    $BB mv "${file}.tmp" "$file"
}

# MAC-randomization continuity: called from macfix.sh's mf_reconcile() once
# CLIENT_MAC's users.txt row has already been migrated the same way, so a
# customer's expiring bucket follows their browser across a MAC rotation
# instead of being orphaned under the old MAC.
rv_reconcile_mac() {
    _rv_migrate_file "$RV_LIVE_FILE"   "$1" "$2"
    _rv_migrate_file "$RV_FROZEN_FILE" "$1" "$2"
}

# users_orphan_to_paused MAC: a users.txt row that says "active" while the MAC has no session is what a power cut leaves behind with
# PAUSE_ON_BOOT=0, until the 5-minute sync turns it into "paused". In those minutes the portal said "disconnected", and a coin, a voucher or a
# free claim replaced the row: the paid time was gone. This does for one MAC what the sync does. The CALLER holds _lock and has checked that
# there is no session row. Returns 0 when the row was changed. One grep when there is nothing to do.
users_orphan_to_paused() {
    local f="${USERS_FILE:-/lmepisowifi/hotspot_data/users.txt}" row rc=0
    row=$($BB grep "^$1 active " "$f" 2>/dev/null | $BB head -n 1)
    [ -n "$row" ] || return 1
    set -- "$1" $row
    [ "${4:-0}" -gt 0 ] 2>/dev/null || return 1
    $BB grep -v "^$1 " "$f" > "${f}.tmp" 2>/dev/null || rc=$?
    if [ "$rc" -gt 1 ]; then rm -f "${f}.tmp" 2>/dev/null; return 1; fi
    echo "$1 paused ${row#* active }" >> "${f}.tmp"
    $BB mv "${f}.tmp" "$f" || return 1
    $BB chmod 600 "$f" 2>/dev/null
    busybox sync 2>/dev/null
    return 0
}

# Call on the same periodic cadence as lmehspt.sh's sync_to_persistent_db()
# (same 5-minute main-loop tick, inside the same _lock). Gives every
# currently-LIVE expiring bucket a persistent shadow copy in RV_FROZEN_FILE
# so it survives a reboot instead of just vanishing — see the REBOOT POLICY
# section above for why this is safe to sit alongside a live MAC's real
# RV_LIVE_FILE row. $1 = uptime "now" for this snapshot (defaults to a
# fresh read). Never touches RV_LIVE_FILE or the session itself — this is
# a backup, not a state transition. No-op if nothing is currently live.
#
# Same I/O-glitch guard as sync_to_persistent_db(): a `while read` loop
# doesn't surface a mid-read flash error the way grep's exit status does,
# so probe both files with `cat` first and skip the whole rebuild (leaving
# RV_FROZEN_FILE untouched) rather than risk silently truncating a real
# paused customer's row on a transient read failure.
rv_snapshot_live() {
    local now_up="${1:-$(_rv_now_uptime)}"
    [ -s "$RV_LIVE_FILE" ] || return 0

    if [ -s "$RV_FROZEN_FILE" ] && ! $BB cat "$RV_FROZEN_FILE" >/dev/null 2>&1; then
        return 1
    fi
    if ! $BB cat "$RV_LIVE_FILE" >/dev/null 2>&1; then
        return 1
    fi

    _flash_room || return 1
    : > "${RV_FROZEN_FILE}.tmp"

    # Carry over every existing frozen row EXCEPT one whose MAC is also
    # currently live — that MAC's old row (a real paused freeze, or a
    # now-stale shadow from a previous tick) is superseded by the fresh
    # shadow snapshot written just below instead.
    if [ -f "$RV_FROZEN_FILE" ]; then
        local fmac frest
        while read -r fmac frest; do
            [ -n "$fmac" ] || continue
            $BB grep -q "^${fmac} " "$RV_LIVE_FILE" 2>/dev/null && continue
            printf '%s %s\n' "$fmac" "$frest" >> "${RV_FROZEN_FILE}.tmp"
        done < "$RV_FROZEN_FILE"
    fi

    # One dormant shadow row per live MAC that still has time left.
    local mac boundary deadline remain
    while read -r mac boundary deadline; do
        [ -n "$mac" ] || continue
        case "$boundary" in ''|*[!0-9]*) boundary=0 ;; esac
        remain=$(( boundary - now_up ))
        [ "$remain" -gt 0 ] || continue
        _rv_tag
        printf '%s %d %d %d%s\n' "$mac" "$remain" "$now_up" "${deadline:-0}" "$_RV_TAG" >> "${RV_FROZEN_FILE}.tmp"
    done < "$RV_LIVE_FILE"

    _rv_commit "$RV_FROZEN_FILE"
}

# ============================================================================
# DATA-RATES MILESTONE — rvd_*: the data-bucket twins of rv_* (spec section 5).
# ============================================================================
# A customer's data is up to two pools inside one balance (DATA_FILE.REMAIN):
# an expiring pool with a deadline and the rest, which never expires. The
# expiring pool's numbers live in ONE of two places (spec 1.3, 1.4, 5.2):
#   - the MAC has a row in DATA_ACTIVE_FILE (tmpfs, "running data"): fields
#     6 (EXP_REMAIN) and 7 (DEADLINE, uptime of THIS boot) of that row;
#   - otherwise a row in RVD_FROZEN_FILE (flash):
#         MAC EXP_REMAIN FREEZE_UPTIME DEADLINE_UPTIME BOOT
#     BOOT is /proc/sys/kernel/random/boot_id of the boot that wrote the row.
#     A different BOOT means a reboot happened, whatever the uptimes look
#     like (D-9); across it the window is FROZEN, not forfeited (D-12).
# "Frozen" means "not running data", including while the customer is online
# on time (spec 5.2 rule 3).
#
# Rules this block follows:
#   - Bytes are integers and are only ever added, compared or clamped in awk,
#     printed with %.0f (spec 1.6 rule 1); shell arithmetic is used only for
#     uptime seconds, which are small.
#   - Every write holds DATA_LOCK (datalib.sh: data_lock / data_unlock), never
#     _lock (the CGIs hold that, order is _lock then DATA_LOCK). The public
#     functions take DATA_LOCK themselves UNLESS this process already holds
#     it, so a caller that holds it (the meter, data_pause_mac, ...) can call
#     them without deadlocking itself.
#   - Writes use the guarded stage/commit of _rv_stage_excl: a read error
#     refuses the whole write. chmod 600 after every commit; sync after a
#     grant or a resume (same as rv_grant / rv_apply_resume).
#   - Nothing here creates a data file that does not exist yet unless it
#     writes a row, so a time-only install never gets one (spec 1.4 rule 5).
#   - They never change DATA_FILE: the caller has already written the balance
#     (grant protocol G1 to G3) and subtracts RVD_FORFEITED itself.
# ============================================================================

RVD_FROZEN_FILE="${RVD_FROZEN_FILE:-/lmepisowifi/hotspot_data/rate_validity_data.txt}"
RVD_BOOT_ID_FILE="${RVD_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}"

# The rvd_* functions need datalib.sh (DATA_LOCK). Sourcing it defines
# functions and defaults only; datalib.sh must never source this file.
type data_lock >/dev/null 2>&1 || { [ -f /lmepisowifi/hotspot/datalib.sh ] && . /lmepisowifi/hotspot/datalib.sh; }
:

# --- small helpers ------------------------------------------------------------

# $1 non-empty digits with at least one non-zero digit (a byte count > 0).
_rvd_pos() { case "$1" in ''|*[!0-9]*) return 1 ;; *[1-9]*) return 0 ;; *) return 1 ;; esac; }

# Sets _RVD_I to $1 as a plain decimal: not numeric -> 0, leading zeros removed
# (BusyBox ash stops with an arithmetic error on 08 and 09).
_rvd_int() {
    local v="$1"
    case "$v" in ''|*[!0-9]*) _RVD_I=0; return 0 ;; esac
    while [ "${v#0}" != "$v" ]; do v="${v#0}"; done
    _RVD_I="${v:-0}"
}

_rvd_min() { $BB awk -v a="$1" -v b="$2" 'BEGIN { x = a + 0; y = b + 0; printf "%.0f", (x < y) ? x : y }'; }

# The same into _RVD_M without a process, for two plain numbers. Compared by length, then in two pieces of at most 9 digits:
# the ash of BusyBox 1.22 counts in 32 bits.
_rvd_min_v() {
    local a b x y
    _rvd_int "$1"; a=$_RVD_I; _rvd_int "$2"; b=$_RVD_I; _RVD_M=$a
    if [ "${#a}" -gt 15 ] || [ "${#b}" -gt 15 ]; then _RVD_M=$(_rvd_min "$a" "$b"); return 0; fi
    if [ "${#a}" -ne "${#b}" ]; then [ "${#a}" -lt "${#b}" ] || _RVD_M=$b; return 0; fi
    x=$a; y=$b
    if [ "${#a}" -gt 9 ]; then
        x=${a%?????????}; y=${b%?????????}
        if [ "$x" = "$y" ]; then x=${a#"$x"}; y=${b#"$y"}; fi
    fi
    [ "$x" -le "$y" ] || _RVD_M=$b
    return 0
}

# This boot's id into _RVD_CUR_BOOT; _RVD_BOOT_OK is 1 only for 36 chars of [0-9a-f-].
_rvd_boot_load() {
    _RVD_CUR_BOOT=""; _RVD_BOOT_OK=0
    { read -r _RVD_CUR_BOOT < "$RVD_BOOT_ID_FILE"; } 2>/dev/null
    case "$_RVD_CUR_BOOT" in *[!0-9a-f-]*|'') return 1 ;; esac
    [ "${#_RVD_CUR_BOOT}" -eq 36 ] || return 1
    _RVD_BOOT_OK=1
}

_rvd_active_row() { [ -f "${DATA_ACTIVE_FILE:-/tmp/data_active.txt}" ] && $BB grep "^$1 " "${DATA_ACTIVE_FILE:-/tmp/data_active.txt}" 2>/dev/null | $BB head -1; }

# The MAC's REMAIN in DATA_FILE ("0" if it has no row): the clamp of spec 5.2 rule 1.
_rvd_data_remain() {
    local row _m r
    row=""
    if [ -n "$1" ] && [ "$RV_ROWS_OF" = "$1" ]; then row=$RVD_ROW_DATA
    elif [ -f "${DATA_FILE:-/lmepisowifi/hotspot_data/data_balances.txt}" ]; then
        row=$($BB grep "^$1 " "${DATA_FILE:-/lmepisowifi/hotspot_data/data_balances.txt}" 2>/dev/null | $BB head -1)
    fi
    r=0
    [ -n "$row" ] && { read -r _m r _ <<EOT
$row
EOT
    }
    case "$r" in ''|*[!0-9]*) r=0 ;; esac
    echo "$r"
}

# DATA_LOCK, unless this process already holds it. Pair with _rvd_unlock. Not
# re-entrant on its own flag: the public functions below call only the
# _..._nl internals, never each other.
# Bounded wait (D-41 2, spec 5.3): at most RVD_LOCK_POLLS polls of 0.1 s (default
# 20, about 2 s; a value that is not a number counts as 20, 0 means do not wait),
# then return 1 and log, instead of waiting behind a stuck live holder until
# data_lock's 30 s failsafe steals the lock. A caller that already holds
# DATA_LOCK never waits. A failed rvd_* call is "could not": the caller goes on.
_rvd_lock() {
    _RVD_LOCKED=0
    type data_lock >/dev/null 2>&1 || return 1
    local _h="" _rp="${RVD_LOCK_POLLS:-20}"
    { read -r _h < "${DATA_LOCK:-/tmp/hotspot_data.lock}/pid"; } 2>/dev/null
    [ -n "$_h" ] && [ "$_h" = "${_DATA_PID:-$$}" ] && return 0
    case "$_rp" in ''|*[!0-9]*) _rp=20 ;; esac
    if ! data_lock "$_rp"; then
        logger -t ratevalidity "rvd: DATA_LOCK still busy after ${_rp} polls - call skipped (a validity window may be lost, balance untouched)" 2>/dev/null
        return 1
    fi
    _RVD_LOCKED=1
}
_rvd_unlock() { [ "${_RVD_LOCKED:-0}" = 1 ] && data_unlock; _RVD_LOCKED=0; return 0; }

_rvd_commit() {
    $BB mkdir -p "${1%/*}" 2>/dev/null
    $BB mv "${1}.tmp" "$1" && $BB chmod 600 "$1" 2>/dev/null
}

# Rewrites MAC $1's row in RVD_FROZEN_FILE to "$2" (a full row), or removes it
# when $2 is empty. Does nothing (and creates no file) when there is nothing to
# remove. Caller holds DATA_LOCK.
_rvd_frozen_put() {
    local mac="$1" row="$2"
    if [ -z "$row" ]; then
        [ -f "$RVD_FROZEN_FILE" ] && $BB grep -q "^${mac} " "$RVD_FROZEN_FILE" 2>/dev/null || return 0
    fi
    [ -n "$row" ] && $BB mkdir -p "${RVD_FROZEN_FILE%/*}" 2>/dev/null
    _rv_stage_excl "$RVD_FROZEN_FILE" "$mac" || return 1
    [ -n "$row" ] && printf '%s\n' "$row" >> "${RVD_FROZEN_FILE}.tmp"
    _rvd_commit "$RVD_FROZEN_FILE"
}

# --- the one place the rule lives (spec 5.3.1) --------------------------------

# Loads MAC $1's frozen row into _RVD_EXP_RAW / _RVD_FREEZE / _RVD_DEADLINE /
# _RVD_BOOT ("" / 0 / 0 / "" when there is none). Never looks at the active file.
_rvd_load_frozen() {
    local row _m e f d b
    _RVD_EXP_RAW=0; _RVD_FREEZE=0; _RVD_DEADLINE=0; _RVD_BOOT=""
    if [ -n "$1" ] && [ "$RV_ROWS_OF" = "$1" ]; then row=$RVD_ROW_FROZEN
    else
        [ -f "$RVD_FROZEN_FILE" ] || return 0
        row=$($BB grep "^$1 " "$RVD_FROZEN_FILE" 2>/dev/null | $BB head -1)
    fi
    [ -n "$row" ] || return 0
    read -r _m e f d b _ <<EOT
$row
EOT
    case "$e" in ''|*[!0-9]*) e=0 ;; esac
    _rvd_int "$f"; _RVD_FREEZE=$_RVD_I
    _rvd_int "$d"; _RVD_DEADLINE=$_RVD_I
    _RVD_EXP_RAW=$e; _RVD_BOOT=$b
}

# Judges the row loaded by _rvd_load_frozen at uptime $1. Sets _RVD_VERDICT:
#   none     no expiring part, nothing to judge
#   keep     still valid; _RVD_DEADLINE_NEW is the deadline for THIS boot
#   forfeit  expired (same boot: past the deadline; after a reboot: it had
#            already expired when it was written)
#   drop     the row's BOOT is malformed: its expiring part is dropped and the
#            balance stays as ordinary no-expiry data (spec 1.4 rule 3), no loss
# If THIS boot's id cannot be read nothing can be compared: the row is kept
# unchanged (customer-favourable; [assumed], the spec is silent on readers).
_rvd_judge() {
    local n
    _rvd_int "$1"; n=$_RVD_I
    _RVD_VERDICT=none; _RVD_DEADLINE_NEW=$_RVD_DEADLINE; _RVD_REANCHOR=0
    _rvd_pos "$_RVD_EXP_RAW" || return 0
    case "$_RVD_BOOT" in *[!0-9a-f-]*|'') _RVD_VERDICT=drop; return 0 ;; esac
    [ "${#_RVD_BOOT}" -eq 36 ] || { _RVD_VERDICT=drop; return 0; }
    if [ "${_RVD_BOOT_OK:-0}" != 1 ]; then _RVD_VERDICT=keep; return 0; fi
    if [ "$_RVD_BOOT" != "$_RVD_CUR_BOOT" ]; then
        if [ "$_RVD_DEADLINE" -gt 0 ] && [ "$_RVD_FREEZE" -ge "$_RVD_DEADLINE" ]; then
            _RVD_VERDICT=forfeit; return 0
        fi
        _RVD_VERDICT=keep; _RVD_REANCHOR=1
        if [ "$_RVD_DEADLINE" -gt 0 ]; then _RVD_DEADLINE_NEW=$(( n + _RVD_DEADLINE - _RVD_FREEZE )); else _RVD_DEADLINE_NEW=0; fi
        return 0
    fi
    if [ "$_RVD_DEADLINE" -gt 0 ] && [ "$n" -gt "$_RVD_DEADLINE" ]; then _RVD_VERDICT=forfeit; else _RVD_VERDICT=keep; fi
}

# --- read-only ----------------------------------------------------------------

# rvd_peek MAC NOW -> RVD_EXP (expiring bytes, net of what would forfeit and
# clamped to the balance), RVD_DEADLINE_REL (seconds until the effective
# deadline, 0 = none), RVD_LIVE (1 = the MAC has an active row), and
# RVD_FORFEITABLE (bytes that would be forfeited now; 0 for a live bucket,
# which is never judged while it runs, spec 5.2 rule 2). Writes nothing, takes
# no lock (every writer replaces whole files).
rvd_peek() {
    local mac="$1" now_up row _m c u d remain exp dl
    _rvd_int "$2"; now_up=$_RVD_I
    RVD_EXP=0; RVD_DEADLINE_REL=0; RVD_LIVE=0; RVD_FORFEITABLE=0
    if [ -n "$mac" ] && [ "$RV_ROWS_OF" = "$mac" ]; then row=$RVD_ROW_ACTIVE; else row=$(_rvd_active_row "$mac"); fi
    if [ -n "$row" ]; then
        RVD_LIVE=1
        read -r _m c u d remain exp dl _ <<EOT
$row
EOT
        case "$remain" in ''|*[!0-9]*) remain=0 ;; esac
        case "$exp" in ''|*[!0-9]*) exp=0 ;; esac
        _rvd_min_v "$exp" "$remain"; RVD_EXP=$_RVD_M
        if _rvd_pos "$RVD_EXP"; then
            _rvd_int "$dl"
            [ "$_RVD_I" -gt "$now_up" ] && RVD_DEADLINE_REL=$(( _RVD_I - now_up ))
        fi
        return 0
    fi
    _rvd_boot_load
    _rvd_load_frozen "$mac"
    _rvd_judge "$now_up"
    case "$_RVD_VERDICT" in
        keep)
            _rvd_min_v "$_RVD_EXP_RAW" "$(_rvd_data_remain "$mac")"; RVD_EXP=$_RVD_M
            [ "$_RVD_DEADLINE_NEW" -gt "$now_up" ] && RVD_DEADLINE_REL=$(( _RVD_DEADLINE_NEW - now_up )) ;;
        forfeit)
            _rvd_min_v "$_RVD_EXP_RAW" "$(_rvd_data_remain "$mac")"; RVD_FORFEITABLE=$_RVD_M ;;
    esac
    return 0
}
rvd_peek_forfeit() { rvd_peek "$@"; }

# --- writers ------------------------------------------------------------------

# Resolve (no lock): judge the FROZEN row of a MAC that is not running data;
# forfeit -> drop the row and set RVD_FORFEITED (bytes, clamped to the
# balance); keep after a reboot -> re-anchor and rewrite the row; same boot and
# still valid -> nothing is written. Never makes the bucket live.
_rvd_resolve_nl() {
    local mac="$1" now_up="$2"
    RVD_FORFEITED=0
    [ -n "$(_rvd_active_row "$mac")" ] && return 0
    _rvd_boot_load
    _rvd_load_frozen "$mac"
    _rvd_judge "$now_up"
    case "$_RVD_VERDICT" in
        forfeit)
            RVD_FORFEITED=$(_rvd_min "$_RVD_EXP_RAW" "$(_rvd_data_remain "$mac")")
            _rvd_frozen_put "$mac" "" ;;
        drop)
            logger -t datalib "rate_validity_data: malformed BOOT in the row of $mac, expiring part dropped" 2>/dev/null
            _rvd_frozen_put "$mac" "" ;;
        keep)
            [ "$_RVD_REANCHOR" = 1 ] && _rvd_frozen_put "$mac" "$mac $_RVD_EXP_RAW $now_up $_RVD_DEADLINE_NEW $_RVD_CUR_BOOT" ;;
    esac
    return 0
}
rvd_resolve() { _rvd_lock || return 1; _rvd_resolve_nl "$@"; _rvd_unlock; return 0; }

# rvd_grant MAC EXP VALID NOW [live|frozen]
#   EXP   = bytes of this purchase that came from a tier with a validity window
#   VALID = the summed window in SECONDS (both from `_greedy data`)
# EXP = 0 or VALID = 0 means this purchase has no validity: frozen only
# resolves, live does nothing (spec 5.3.3 step 3; note rv_grant would ACTIVATE
# a frozen bucket there, which is wrong for data). The caller has already
# written the balance (G1 to G3); this only merges the bucket (G4). Sets
# RVD_FORFEITED (frozen path).
#   frozen: resolve, then combined = existing + EXP, deadline = existing
#           deadline + VALID if it is still in the future, else NOW + VALID;
#           ONE row "MAC combined NOW deadline BOOT", sync.
#   live:   the bucket is NOT judged (spec 5.2 rule 2). Deadline still in the
#           future: stack as above. Already passed: the old bytes stop being
#           expiring (they stay in REMAIN as no-expiry data) and the purchase
#           starts a fresh bucket EXP / NOW + VALID [S5-2]. EXP_REMAIN and
#           DEADLINE of the active row are rewritten in one mv; its REMAIN is
#           NOT touched (the caller's G2 already added the purchase to it), but
#           EXP_REMAIN is clamped to it.
_rvd_grant_nl() {
    local mac="$1" exp="${2:-0}" valid="${3:-0}" now_up="${4:-0}" mode="${5:-frozen}" out c d
    RVD_FORFEITED=0
    _rvd_int "$now_up"; now_up=$_RVD_I
    _rvd_int "$valid";  valid=$_RVD_I
    if [ "$mode" = live ]; then
        _rvd_pos "$exp" && [ "$valid" -gt 0 ] || return 0
        [ -n "$(_rvd_active_row "$mac")" ] || return 1
        out=$($BB awk -v mac="$mac" -v x="$exp" -v v="$valid" -v n="$now_up" '
            $1 == mac && !done {
                done = 1; r = $5 + 0; e = $6 + 0; ed = $7 + 0
                if (ed > n && e > 0) { e = e + x; ed = ed + v } else { e = x + 0; ed = n + v }
                if (e > r) e = r
                $6 = sprintf("%.0f", e); $7 = sprintf("%.0f", ed)
            }
            { print }' "${DATA_ACTIVE_FILE:-/tmp/data_active.txt}") || return 1
        printf '%s\n' "$out" > "${DATA_ACTIVE_FILE:-/tmp/data_active.txt}.tmp" || return 1
        $BB mv "${DATA_ACTIVE_FILE:-/tmp/data_active.txt}.tmp" "${DATA_ACTIVE_FILE:-/tmp/data_active.txt}"
        return 0
    fi
    _rvd_resolve_nl "$mac" "$now_up"
    _rvd_pos "$exp" && [ "$valid" -gt 0 ] || return 0
    _rvd_boot_load
    if [ "$_RVD_BOOT_OK" != 1 ]; then
        # No readable boot id: write no row; the purchase carries no window.
        logger -t datalib "rate_validity_data: unreadable boot_id, no validity window written for $mac" 2>/dev/null
        return 0
    fi
    _rvd_load_frozen "$mac"
    _rvd_judge "$now_up"
    [ "$_RVD_VERDICT" = keep ] || { _RVD_EXP_RAW=0; _RVD_DEADLINE_NEW=0; }
    out=$($BB awk -v e="$_RVD_EXP_RAW" -v ed="$_RVD_DEADLINE_NEW" -v x="$exp" -v v="$valid" -v n="$now_up" \
        'BEGIN { c = e + x; d = (ed > n) ? ed + v : n + v; printf "%.0f %.0f", c, d }')
    c=${out% *}; d=${out#* }
    _rvd_frozen_put "$mac" "$mac $c $now_up $d $_RVD_CUR_BOOT" || return 1
    busybox sync 2>/dev/null
}
rvd_grant() { _rvd_lock || return 1; _rvd_grant_nl "$@"; local rc=$?; _rvd_unlock; return $rc; }

# rvd_freeze MAC NOW CLAMP: a data pause / kick / mode switch away from data /
# exhaustion with auto-switch. Moves the live bucket out of the MAC's ACTIVE
# row into RVD_FROZEN_FILE ("MAC EXP NOW DEADLINE BOOT"); EXP is clamped to
# CLAMP (the balance actually being paused). EXP <= 0 deletes the row. No-op
# when the MAC has no active row, so a switch time -> data can never overwrite
# a frozen row with a stale one. The deadline is not re-anchored: the active
# row is tmpfs and was written in this boot. It does not remove the active
# row (the caller does).
_rvd_freeze_nl() {
    local mac="$1" now_up="$2" clamp="${3:-}" row _m c u d remain exp dl
    row=$(_rvd_active_row "$mac")
    [ -n "$row" ] || return 0
    read -r _m c u d remain exp dl _ <<EOT
$row
EOT
    case "$exp" in ''|*[!0-9]*) exp=0 ;; esac
    case "$remain" in ''|*[!0-9]*) remain=0 ;; esac
    exp=$(_rvd_min "$exp" "$remain")
    [ -n "$clamp" ] && exp=$(_rvd_min "$exp" "$clamp")
    _rvd_int "$dl"; dl=$_RVD_I
    _rvd_int "$now_up"; now_up=$_RVD_I
    if ! _rvd_pos "$exp"; then _rvd_frozen_put "$mac" ""; return 0; fi
    _rvd_boot_load
    if [ "$_RVD_BOOT_OK" != 1 ]; then
        logger -t datalib "rate_validity_data: unreadable boot_id, expiring part of $mac not frozen" 2>/dev/null
        _rvd_frozen_put "$mac" ""; return 0
    fi
    _rvd_frozen_put "$mac" "$mac $exp $now_up $dl $_RVD_CUR_BOOT"
}
rvd_freeze() { _rvd_lock || return 1; _rvd_freeze_nl "$@"; _rvd_unlock; return 0; }

# rvd_apply_resume MAC NOW: a resume into data or a switch time -> data. Resolve
# (forfeit or re-anchor), then hand the bucket to the caller for the new active
# row: RVD_EXP and RVD_DEADLINE_ABS (0 / 0 when there is none), and leave the
# frozen row as a SHADOW (FREEZE = NOW, this boot's id, sync) so a power cut
# right after the resume keeps the window. RVD_FORFEITED > 0 must be
# subtracted by the caller before it writes DATA_FILE (G1). Never touches the
# active file.
_rvd_apply_resume_nl() {
    local mac="$1" now_up="$2"
    RVD_EXP=0; RVD_DEADLINE_ABS=0
    _rvd_int "$now_up"; now_up=$_RVD_I
    _rvd_resolve_nl "$mac" "$now_up"
    _rvd_boot_load
    _rvd_load_frozen "$mac"
    _rvd_judge "$now_up"
    [ "$_RVD_VERDICT" = keep ] || return 0
    RVD_EXP=$(_rvd_min "$_RVD_EXP_RAW" "$(_rvd_data_remain "$mac")")
    _rvd_pos "$RVD_EXP" || { RVD_EXP=0; return 0; }
    RVD_DEADLINE_ABS=$_RVD_DEADLINE_NEW
    if [ "$_RVD_BOOT_OK" = 1 ]; then
        _rvd_frozen_put "$mac" "$mac $RVD_EXP $now_up $RVD_DEADLINE_ABS $_RVD_CUR_BOOT" && busybox sync 2>/dev/null
    fi
    return 0
}
rvd_apply_resume() { _rvd_lock || return 1; _rvd_apply_resume_nl "$@"; _rvd_unlock; return 0; }

# rvd_clear MAC: remove the MAC's row from RVD_FROZEN_FILE. Time buckets are in
# other files, so rv_clear cannot delete this and this cannot delete those.
rvd_clear() {
    [ -f "$RVD_FROZEN_FILE" ] || return 0
    $BB grep -q "^$1 " "$RVD_FROZEN_FILE" 2>/dev/null || return 0
    _rvd_lock || return 1
    _rvd_frozen_put "$1" ""
    _rvd_unlock
    return 0
}

# rvd_reconcile_mac OLD NEW (D-11): rename OLD's frozen row to NEW. Never
# merges: if NEW already has a row both stay where they are. Called from
# mf_reconcile only when the DATA_FILE rename happened (the active row is
# rekeyed by datalib's own function).
rvd_reconcile_mac() {
    local old="$1" new="$2" row
    [ -f "$RVD_FROZEN_FILE" ] || return 0
    row=$($BB grep "^${old} " "$RVD_FROZEN_FILE" 2>/dev/null | $BB head -1)
    [ -n "$row" ] || return 0
    $BB grep -q "^${new} " "$RVD_FROZEN_FILE" 2>/dev/null && return 0
    _rvd_lock || return 1
    _rv_stage_excl "$RVD_FROZEN_FILE" "$old" && {
        printf '%s\n' "${new}${row#"$old"}" >> "${RVD_FROZEN_FILE}.tmp"
        _rvd_commit "$RVD_FROZEN_FILE"
    }
    _rvd_unlock
    return 0
}
