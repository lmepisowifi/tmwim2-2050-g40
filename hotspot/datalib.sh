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
#
# datalib.sh - the shared library of data-based rates (spec DATA_RATES_SPEC.md 1.1, 3.3, 3.8, 3.9).
#
# Self-contained: it defines its own BB, paths and lock, so it can be sourced by lmehspt.sh, by CGIs, by
# notify.sh and by reboot_sched.sh alike (no coin_config.env needed for the path defaults). Sourcing it runs
# no code except defaulting variables and defining functions; sourcing it twice only redefines the same
# functions. It must NOT source ratevalidity.sh (ratevalidity.sh sources this file, spec 5.3 S5-5).
#
# Byte arithmetic is done in awk and printed with %.0f, never in shell $(( )) (spec 1.6 rule 1).
# Lock order is _lock, then DATA_LOCK, never the reverse (spec A-6, A-34).
#
# Added after D-36 (issue #19): voucher_parse_stream, _data_ip_to_cid, data_pause_mac, data_pause_all, data_start_mac (G5, also the
# time-to-data switch), grant_data. grant_data needs rvd_* from ratevalidity.sh at run time and never sources it.

# ---- paths and settings (every one overridable from the environment) ----
BB="${BB:-}"
[ -f /lmepisowifi/www2/sh/syslog.sh ] && . /lmepisowifi/www2/sh/syslog.sh   # logger asks first whether the hotspot may log
DATA_FILE="${DATA_FILE:-/lmepisowifi/hotspot_data/data_balances.txt}"
DATA_BACKUP_A="${DATA_BACKUP_A:-${DATA_FILE}_backup_a}"
DATA_BACKUP_B="${DATA_BACKUP_B:-${DATA_FILE}_backup_b}"
DATA_BACKUP_GEN="${DATA_BACKUP_GEN:-${DATA_FILE}_backup_gen}"
RVD_FROZEN_FILE="${RVD_FROZEN_FILE:-/lmepisowifi/hotspot_data/rate_validity_data.txt}"
RVD_BOOT_ID_FILE="${RVD_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}"   # same name and default as ratevalidity.sh: both must stamp the same boot
DATA_EMPTY_MARK="${DATA_EMPTY_MARK:-/lmepisowifi/hotspot_data/.data_empty}"      # on flash, as .users_empty: used-up data must not come back after a reboot
[ ! -e /tmp/hotspot_data_empty_expected ] || { [ -s "$DATA_FILE" ] || : > "$DATA_EMPTY_MARK"; $BB rm -f /tmp/hotspot_data_empty_expected; } 2>/dev/null   # where it was before
DATA_METER_PID="${DATA_METER_PID:-/tmp/hotspot_data_meter.pid}"
DATA_BEAT="${DATA_BEAT:-/tmp/hotspot_data_beat}"
DATA_CONFLICTS="${DATA_CONFLICTS:-/tmp/data_conflicts.txt}"
DATA_LOCK="${DATA_LOCK:-/tmp/hotspot_data.lock}"
DATA_ACTIVE_FILE="${DATA_ACTIVE_FILE:-/tmp/data_active.txt}"
DATA_AWK="${DATA_AWK:-/lmepisowifi/hotspot/data_meter.awk}"
DATA_WL="${DATA_WL:-/lmepisowifi/hotspot_data/whitelist.txt}"
DATA_HOLD="${DATA_HOLD:-/tmp/hotspot_data_hold}"
DATA_TMIN="${DATA_TMIN:-0.25}"; DATA_TMAX="${DATA_TMAX:-1}"

# ---- lock, own PID, rate, hold, one metering tick: the tested code of spec 3.3 ----
_data_self_pid() { local _dx; read -r _DATA_PID _dx < /proc/self/stat; }

data_unlock() {
    local _do=""; { read -r _do < "$DATA_LOCK/pid"; } 2>/dev/null
    [ "$_do" = "${_DATA_PID:-$$}" ] || return 0
    $BB rm -f "$DATA_LOCK/pid" 2>/dev/null; $BB rmdir "$DATA_LOCK" 2>/dev/null
}
data_lock() {   # $1 = optional max 0.1 s polls: give up (return 1) instead of waiting; without it, a 30 s failsafe steals the lock
    local _di=0 _de=0 _dhp
    while ! $BB mkdir "$DATA_LOCK" 2>/dev/null; do
        [ -n "$1" ] && [ "$_di" -ge "$1" ] && return 1
        if [ $((_di % 10)) -eq 0 ] && [ "$_di" -gt 0 ]; then
            if [ "$_di" -ge 300 ]; then
                $BB rm -f "$DATA_LOCK/pid" 2>/dev/null; $BB rmdir "$DATA_LOCK" 2>/dev/null
            else
                _dhp=""; { read -r _dhp < "$DATA_LOCK/pid"; } 2>/dev/null
                if [ -z "$_dhp" ]; then
                    if [ "$_de" = 1 ]; then $BB rm -f "$DATA_LOCK/pid" 2>/dev/null; $BB rmdir "$DATA_LOCK" 2>/dev/null; _de=0; else _de=1; fi
                elif ! kill -0 "$_dhp" 2>/dev/null; then
                    $BB rm -f "$DATA_LOCK/pid" 2>/dev/null; $BB rmdir "$DATA_LOCK" 2>/dev/null
                fi
            fi
        fi
        $BB sleep 0.1 2>/dev/null || $BB sleep 1
        _di=$((_di + 1))
    done
    { echo "${_DATA_PID:-$$}" > "$DATA_LOCK/pid"; } 2>/dev/null
    return 0
}

# D-38 (spec 3.3): every function below that reads or writes a data file takes DATA_LOCK itself UNLESS this process already holds it, and releases it only
# if it took it (a LOCAL flag per function, passed to _data_unlock_if; a global flag breaks under nesting). "Holds" is the test data_unlock uses: the pid
# file names ${_DATA_PID:-$$} (a background subshell must call _data_self_pid first). NOTE the spec names this helper _data_held too, which is already
# the hold-marker test below (3.3 "a planned rebuild is in progress"): the lock test is _data_lock_held here (reported on #19).
_data_lock_held() { local _lh=""; { read -r _lh < "$DATA_LOCK/pid"; } 2>/dev/null; [ -n "$_lh" ] && [ "$_lh" = "${_DATA_PID:-$$}" ]; }
_data_unlock_if() { [ "$1" = 1 ] && data_unlock; return 0; }

data_rate_bps() {   # "50mbit" -> 6250000 (bytes per second, one direction); unparsable -> 12500000 (100 mbit, polls faster)
    $BB awk -v r="$1" 'BEGIN { u = tolower(r); n = r + 0; m = 0
        if (u ~ /gbps$/) m = 8e9; else if (u ~ /mbps$/) m = 8e6; else if (u ~ /kbps$/) m = 8e3
        else if (u ~ /g(bit)?$/) m = 1e9; else if (u ~ /m(bit)?$/) m = 1e6; else if (u ~ /k(bit)?$/) m = 1e3
        if (n > 0 && m > 0) printf "%.0f", n * m / 8; else printf "12500000" }'
}

_data_held() {   # a planned rebuild is in progress; ignore a hold older than 30 s (the daemon died mid-rebuild)
    [ -f "$DATA_HOLD" ] || return 1
    local _dh="" _du _dx; { read -r _dh < "$DATA_HOLD"; } 2>/dev/null; read -r _du _dx < /proc/uptime
    [ -n "$_dh" ] && [ $(( ${_du%%.*} - _dh )) -lt 30 ] && return 0
    $BB rm -f "$DATA_HOLD" 2>/dev/null; return 1
}

# One pass. $1 = optional MAC (snapshot of that client only), $2 = "force" (ignore the hold marker; used by snapshots and rebases, which the
# daemon calls while it holds the marker itself), $3 = "" | ul | dl | all (re-base after a rebuild). Sets DATA_EVENTS and DATA_NEXT. Return 0 = ran, 1 = could not read counters.
data_tick() {
    local _dup _dx _dnow _dwl _tk=0
    [ -n "$DATA_IPT" ] || data_env_init                  # [issue #19, D] not in the spec excerpt: a CGI that never ran data_env_init must not run an empty command
    DATA_EVENTS=""; DATA_NEXT="$DATA_TMAX"
    [ -s "$DATA_ACTIVE_FILE" ] || return 0
    [ -z "$2" ] && _data_held && return 0
    _data_lock_held || { data_lock $DATA_LOCK_POLLS || return 1; _tk=1; }
    read -r _dup _dx < /proc/uptime; _dnow=${_dup%%.*}
    _dwl="$DATA_WL"; [ -f "$_dwl" ] || _dwl=/dev/null
    if ! $DATA_IPT > "$DATA_ACTIVE_FILE.ul" 2>/dev/null; then _data_unlock_if "$_tk"; return 1; fi
    $DATA_TC > "$DATA_ACTIVE_FILE.tc" 2>/dev/null
    if ! DATA_EVENTS=$($BB awk -v f_ul="$DATA_ACTIVE_FILE.ul" -v f_tc="$DATA_ACTIVE_FILE.tc" -v f_arp="$DATA_ARP" \
            -v f_wl="$_dwl" -v f_act="$DATA_ACTIVE_FILE" -v now="$_dnow" -v out="$DATA_ACTIVE_FILE.tmp" -v only="$1" -v rebase="$3" \
            -v br="$HOTSPOT_BR" -v gw="$DATA_GW" -v bits="$DATA_BITS" -v rate="$DATA_RATE_BPS" -v tmin="$DATA_TMIN" -v tmax="$DATA_TMAX" \
            -f "$DATA_AWK" "$DATA_ACTIVE_FILE.ul" "$DATA_ACTIVE_FILE.tc" "$DATA_ARP" "$_dwl" "$DATA_ACTIVE_FILE"); then
        $BB rm -f "$DATA_ACTIVE_FILE.tmp" 2>/dev/null; _data_unlock_if "$_tk"; return 1
    fi
    $BB mv "$DATA_ACTIVE_FILE.tmp" "$DATA_ACTIVE_FILE"
    _data_unlock_if "$_tk"
    DATA_NEXT=${DATA_EVENTS##*NEXT }            # NEXT is always the last line: split it off with parameter expansion (no fork)
    case "$DATA_EVENTS" in *NEXT\ *) DATA_EVENTS=${DATA_EVENTS%NEXT *} ;; esac
    return 0
}

data_snapshot_mac() { data_tick "$1" force; }      # exact balance of one client, before a pause / kick / switch / rekey
data_snapshot_all() { data_tick "" force; }        # exact balances of all clients, before a planned counter reset
data_rebase_all() { data_tick "" force "$1"; }    # $1 = ul | dl | all: which counters the rebuild destroyed

data_env_init() {   # derive the meter's inputs from the daemon's own variables; safe to call repeatedly
    DATA_IPT="iptables -t filter -L HOTSPOT_FWD -v -n -x"
    DATA_TC="tc -s class show dev ${HOTSPOT_BR:-br1} parent 2:"
    DATA_ARP=/proc/net/arp
    DATA_GW=$PORTAL_IP; DATA_BITS=${PORTAL_BITS:-24}          # the hotspot's network, as in ip_to_cid
    DATA_RATE_BPS=$(data_rate_bps "${GLOBAL_RATE:-50mbit}")
}
data_hold()    { local _dx _dy; read -r _dx _dy < /proc/uptime; echo "${_dx%%.*}" > "$DATA_HOLD"; }
data_release() { $BB rm -f "$DATA_HOLD" 2>/dev/null; }

# ---- guarded stage/commit of DATA_FILE: the pattern of _users_file_stage_excl / _users_file_commit (lmehspt.sh) ----
# Call these INSIDE _lock. The stage and commit halves are the "_nl" primitives of D-38: they take NO lock, the caller holds DATA_LOCK across
# stage, append and commit (data_import, grant_data); _data_file_replace_excl below is the self-locking one-call form. Same read-error guard: grep -v exits 0
# (lines kept), 1 (every line matched, also an empty file: normal when the last row is removed), 2+ (read error).
_data_file_stage_excl() {   # $1 = MAC: stage "${DATA_FILE}.tmp" with every line except the one starting "$1 ", WITHOUT committing
    local mac="$1" existed=0 rc=0
    ! type _flash_room >/dev/null 2>&1 || _flash_room || return 1
    [ -e "$DATA_FILE" ] && existed=1
    if [ "$existed" -eq 1 ]; then
        $BB grep -v "^${mac} " "$DATA_FILE" > "${DATA_FILE}.tmp" 2>/dev/null || rc=$?
    else
        : > "${DATA_FILE}.tmp" 2>/dev/null || rc=2
    fi
    if [ "$rc" -gt 1 ]; then
        $BB rm -f "${DATA_FILE}.tmp" 2>/dev/null
        logger -t datalib "data_balances.txt: refused overwrite after read error (rc=$rc) - kept existing file" 2>/dev/null
        return 1
    fi
    return 0
}
_data_file_commit() {   # commit "${DATA_FILE}.tmp": one atomic mv, then sync (unless $1 = nosync), the empty-expected marker, chmod 600
    $BB mv "${DATA_FILE}.tmp" "$DATA_FILE" || return 1
    [ "$1" = nosync ] || busybox sync 2>/dev/null
    if [ -s "$DATA_FILE" ]; then $BB rm -f "$DATA_EMPTY_MARK" 2>/dev/null; else : > "$DATA_EMPTY_MARK" 2>/dev/null; busybox sync 2>/dev/null; fi
    $BB chmod 600 "$DATA_FILE" 2>/dev/null
    return 0
}
_data_file_replace_excl() {   # $1 = MAC: pure removal of that MAC's row, stage and commit in one call; takes DATA_LOCK unless already held (D-38)
    local _tk=0 _rc=1
    _data_lock_held || { data_lock $DATA_LOCK_POLLS || return 1; _tk=1; }
    if _data_file_stage_excl "$1" && _data_file_commit; then _rc=0; fi
    _data_unlock_if "$_tk"
    return $_rc
}

# ---- two-generation backup, the scheme of _backup_rotate (lmehspt.sh): skipped when the source is empty ----
_data_backup_rotate() {   # $1=source $2=backup_a $3=backup_b $4=gen_marker
    local src="$1" a="$2" b="$3" genf="$4" gen target
    [ -s "$src" ] || return 0
    { read -r gen < "$genf"; } 2>/dev/null
    if [ "$gen" = "a" ]; then target="$b"; gen="b"; else target="$a"; gen="a"; fi
    $BB cp "$src" "${target}.tmp" 2>/dev/null \
        && $BB mv "${target}.tmp" "$target" 2>/dev/null \
        && printf '%s' "$gen" > "$genf" 2>/dev/null
}
backup_data_file() {   # takes DATA_LOCK unless already held (D-38, bounded by DATA_LOCK_POLLS): a busy lock skips this backup, the next flush that writes asks again
    local _tk=0 _rc
    _data_lock_held || { data_lock $DATA_LOCK_POLLS || return 1; _tk=1; }
    _data_backup_rotate "$DATA_FILE" "$DATA_BACKUP_A" "$DATA_BACKUP_B" "$DATA_BACKUP_GEN"; _rc=$?
    _data_unlock_if "$_tk"
    return $_rc
}

# ---- display: spec 4.1.3 (decimal units, always rounded down; the division is in awk) ----
_fmt_bytes() {   # bytes -> "0 MB" | "<1 KB" | "N KB" | "N MB" | "N.N GB" (a trailing .0 dropped)
    $BB awk -v n="${1:-0}" 'BEGIN { n += 0
        if (n <= 0) print "0 MB"
        else if (n < 1000) print "<1 KB"
        else if (n < 1000000) printf "%.0f KB\n", int(n / 1000)
        else if (n < 1000000000) printf "%.0f MB\n", int(n / 1000000)
        else { t = int(n / 100000000); w = int(t / 10); f = t - w * 10
               if (f == 0) printf "%.0f GB\n", w; else printf "%.0f.%.0f GB\n", w, f } }'
}

# ---- whitelist (spec 3.9 rule 4): mirrors is_whitelisted; the daemon's own variable is not available to CGIs ----
data_is_whitelisted() {   # $1 = MAC with or without colons
    [ -f "$DATA_WL" ] || return 1
    local raw
    raw=$(printf '%s' "$1" | $BB tr -d ':' | $BB tr 'A-F' 'a-f')
    [ -n "$raw" ] && $BB grep -qi "^${raw}$" "$DATA_WL"
}

# ---- flush: persist the live balances (spec 3.8, D-4) ----
# data_flush_all: callers hold _lock; this takes DATA_LOCK itself unless this process already holds it (D-38; "data_lock $DATA_LOCK_POLLS": set DATA_LOCK_POLLS to bound the wait,
# then a busy lock returns 1 and nothing is written). Sets DATA_FLUSH_WROTE=1 when DATA_FILE changed, so the 300 s caller can run
# backup_data_file only then. With no active row it does nothing and writes nothing to flash (A-12). One sync, after the files.
data_flush_all() {
    local _dup _dx _dnow _dboot="" _dwrote=0 _drc _tk=0
    DATA_FLUSH_WROTE=0
    [ -s "$DATA_ACTIVE_FILE" ] || return 0
    [ -f "$DATA_FILE" ] || return 0                     # no data file, so nothing a live row could be mirrored into (I-3 writes it first)
    ! type _flash_room >/dev/null 2>&1 || _flash_room || return 1      # a full flash cuts the new file short, without an error
    _data_lock_held || { data_lock $DATA_LOCK_POLLS || return 1; _tk=1; }
    read -r _dup _dx < /proc/uptime; _dnow=${_dup%%.*}
    { read -r _dboot < "$RVD_BOOT_ID_FILE"; } 2>/dev/null
    case "$_dboot" in
        ????????-????-????-????-????????????) case "$_dboot" in *[!0-9a-f-]*) _dboot="" ;; esac ;;
        *) _dboot="" ;;
    esac
    [ -n "$_dboot" ] || logger -t datalib "boot_id unreadable or malformed: no shadow rows written (spec 1.4 rule 3)" 2>/dev/null
    # step 2a: DATA_FILE rows of live MACs get REMAIN from the active row (TOTAL and LASTMODE unchanged); REMAIN 0 deletes the row
    $BB awk -v f_act="$DATA_ACTIVE_FILE" '
        FILENAME == f_act { if ($1 != "") { ar[$1] = $5 + 0; act[$1] = 1 }; next }
        { if ($1 in act) {
              r = ar[$1]; if (r <= 0) next
              t = $3 + 0; if (t < r) t = r
              lm = ($4 == "data" || $4 == "time") ? $4 : "data"
              printf "%s %.0f %.0f %s\n", $1, r, t, lm
          } else print $0 }' "$DATA_ACTIVE_FILE" "$DATA_FILE" > "${DATA_FILE}.tmp" 2>/dev/null
    _drc=$?
    if [ "$_drc" -ne 0 ]; then
        $BB rm -f "${DATA_FILE}.tmp" 2>/dev/null
        logger -t datalib "data_flush_all: awk failed (rc=$_drc) - kept existing data_balances.txt" 2>/dev/null
        _data_unlock_if "$_tk"; return 1
    fi
    if $BB cmp -s "${DATA_FILE}.tmp" "$DATA_FILE" 2>/dev/null; then
        $BB rm -f "${DATA_FILE}.tmp" 2>/dev/null
    else
        _data_file_commit nosync && { _dwrote=1; DATA_FLUSH_WROTE=1; }
    fi
    # step 2b and 3: shadow rows "MAC EXP NOW DEADLINE BOOT" for every live expiring bucket; orphan rows (no DATA_FILE row) are dropped
    local _dold="$RVD_FROZEN_FILE"; [ -f "$_dold" ] || _dold=/dev/null
    $BB awk -v f_act="$DATA_ACTIVE_FILE" -v f_dat="$DATA_FILE" -v now="$_dnow" -v boot="$_dboot" '
        FILENAME == f_act { m = $1; if (m == "") next; handled[m] = 1
                            if (($6 + 0) > 0 && boot != "") sh[m] = sprintf("%s %.0f %s %.0f %s", m, $6, now, $7, boot)
                            next }
        FILENAME == f_dat { have[$1] = 1; next }
        { if (($1 in have) && !($1 in handled)) print $0 }
        END { for (m in sh) if (m in have) print sh[m] }' "$DATA_ACTIVE_FILE" "$DATA_FILE" "$_dold" > "${RVD_FROZEN_FILE}.tmp" 2>/dev/null
    _drc=$?
    if [ "$_drc" -ne 0 ]; then
        $BB rm -f "${RVD_FROZEN_FILE}.tmp" 2>/dev/null
        logger -t datalib "data_flush_all: awk failed on the data bucket file (rc=$_drc) - kept existing" 2>/dev/null
    elif [ ! -s "${RVD_FROZEN_FILE}.tmp" ] && [ ! -e "$RVD_FROZEN_FILE" ]; then
        $BB rm -f "${RVD_FROZEN_FILE}.tmp" 2>/dev/null                 # not created when unused (1.4 rule 5)
    elif $BB cmp -s "${RVD_FROZEN_FILE}.tmp" "$RVD_FROZEN_FILE" 2>/dev/null; then
        $BB rm -f "${RVD_FROZEN_FILE}.tmp" 2>/dev/null
    else
        $BB mv "${RVD_FROZEN_FILE}.tmp" "$RVD_FROZEN_FILE" && { $BB chmod 600 "$RVD_FROZEN_FILE" 2>/dev/null; _dwrote=1; }
    fi
    [ "$_dwrote" -eq 1 ] && busybox sync 2>/dev/null
    _data_unlock_if "$_tk"
    return 0
}

# ---- stopping the meter, and the stop sequence of spec 3.7 ----
data_meter_stop() {   # kill the metering loop named by DATA_METER_PID; drop DATA_LOCK if the killed meter held it
    local _dmp="" _dlp=""
    { read -r _dmp < "$DATA_METER_PID"; } 2>/dev/null
    if [ -n "$_dmp" ]; then
        kill "$_dmp" 2>/dev/null
        { read -r _dlp < "$DATA_LOCK/pid"; } 2>/dev/null
        [ "$_dlp" = "$_dmp" ] && { $BB rm -f "$DATA_LOCK/pid" 2>/dev/null; $BB rmdir "$DATA_LOCK" 2>/dev/null; }
    fi
    $BB rm -f "$DATA_METER_PID" 2>/dev/null
    return 0
}
# data_stop_prepare: hold, exact snapshot of every running client, flush, stop the meter. DATA_ACTIVE_FILE is KEPT (S3-10, D-34): the sessions
# resume with the hotspot. The lock waits are bounded (DATA_STOP_POLLS tenth-seconds, default 50 = 5 s) and then it carries on, so a stop is never
# blocked by a stuck holder. The hold marker is left in place: the caller removes it with data_release after its rebuild, and one older than 30 s is
# ignored anyway. Callers that can hold _lock should do so (spec 2.6, 3.5); this function does not take it.
data_stop_prepare() {
    local _dsave="$DATA_LOCK_POLLS"
    data_hold
    DATA_LOCK_POLLS="${DATA_STOP_POLLS:-50}"
    data_snapshot_all
    data_flush_all
    DATA_LOCK_POLLS="$_dsave"
    data_meter_stop
    return 0
}

# ---- voucher row parser (spec 6.1.2, 6.1.3: the reference implementation, 30 of 30 vectors of 6.1.4) ----
# Reads voucher-file rows on stdin, writes one line per row on stdout. Opens no file, takes no lock, forks only its own awk.
#   valid row:    1 CODE TYPE SECS MB BYTES VALID_MIN EPOCH      (EPOCH is "-" when the row has none)
#   unredeemable: 0 CODE REASON    REASON = code | fields | duration | type | amount | validity   (reason "code" prints "-" for the code)
voucher_parse_stream() {
    $BB awk '
function digits(s) { return s ~ /^[0-9]+$/ }
function strip(s,   t) { t = s; sub(/^0+/, "", t); return (t == "") ? "0" : t }
{
  sub(/\r$/, "")
  if ($0 ~ /^[ \t]*(#|$)/) next
  code = $1
  if (code !~ /^[A-Za-z0-9_-]+$/) { print "0 - code"; next }
  if (NF < 2 || !digits($2)) { printf "0 %s fields\n", code; next }
  ep = ""; st = 0; sa = 0; sv = 0
  for (i = 3; i <= NF; i++) {
    f = $i
    if (i == 3 && digits(f)) { ep = f; continue }
    p = index(f, "=")
    if (p < 2) continue
    k = substr(f, 1, p - 1); v = substr(f, p + 1)
    if (k == "type")              { if (!st) { st = 1; tv = v } }
    else if (k == "amount_mb")    { if (!sa) { sa = 1; av = v } }
    else if (k == "validity_min") { if (!sv) { sv = 1; vv = v } }
  }
  type = "time"
  if (st) {
    if (tv == "data" || tv == "time") type = tv
    else { printf "0 %s type\n", code; next }
  }
  vmin = 0
  if (sv) {
    if (!digits(vv) || length(strip(vv)) > 6) { printf "0 %s validity\n", code; next }
    vmin = strip(vv) + 0
  }
  if (ep == "") ep = "-"
  if (type == "data") {
    if (!sa || !digits(av) || length(strip(av)) > 6 || strip(av) + 0 == 0) { printf "0 %s amount\n", code; next }
    m = strip(av) + 0
    printf "1 %s data 0 %d %.0f %d %s\n", code, m, m * 1000000, vmin, ep
  } else {
    s = strip($2)
    if (s + 0 == 0 || length(s) > 9) { printf "0 %s duration\n", code; next }
    printf "1 %s time %d 0 0 %d %s\n", code, s + 0, vmin, ep
  }
}'
}

# ---- MAC -> class id without the daemon (spec 8.3 rule 4, D-36): ip_to_cid's rule on get_ip_for_mac's lookup ----
# Prints the CID (see ip_to_cid in lmehspt.sh) or nothing. Needs PORTAL_IP and PORTAL_BITS (coin_config.env).
_data_ip_to_cid() {
    local _dm="$1" _dip=""
    [ -n "$_dm" ] || return 0
    [ -n "$DATA_GW" ] || data_env_init
    # neighbour table scoped to the bridge, FAILED dropped (STALE and DELAY still map), as get_ip_for_mac; /proc/net/arp is the meter's own source
    _dip=$(ip neigh show dev "${HOTSPOT_BR:-br1}" 2>/dev/null | $BB grep -i "$_dm" | $BB grep -vi FAILED | $BB awk '{print $1}' | $BB head -n 1)
    [ -n "$_dip" ] || _dip=$($BB awk -v m="$_dm" -v br="${HOTSPOT_BR:-br1}" \
        'FNR > 1 && $6 == br && $3 != "0x0" && tolower($4) == tolower(m) { print $1; exit }' "${DATA_ARP:-/proc/net/arp}" 2>/dev/null)
    printf '%s' "$_dip" | $BB awk -F. -v g="$DATA_GW" -v b="$DATA_BITS" '
        BEGIN { split(g, a, "."); s = (b == 22) ? 1024 : (b == 23) ? 512 : 256; n = int((a[3] * 256 + a[4]) / s) }
        NF == 4 && $1 == a[1] && $2 == a[2] && int(($3 * 256 + $4) / s) == n {
            h = ($3 * 256 + $4) % s
            if (h >= 5 && h <= s - 2) print (h <= 254) ? h + 400 : h + 1400 }'
}

# Counter baselines read now (A-29: never assume 0): DATA_UL_BASE from the MAC's HOTSPOT_FWD ACCEPT rule, DATA_DL_BASE from class 2:CID
# (0 when the class does not exist yet: the meter creates it and the first tick charges nothing for it). Return 1 = no listing, or no rule for the MAC.
_data_read_base() {   # $1 = MAC, $2 = CID
    local _dm="$1" _dc="$2" _dl
    [ -n "$DATA_IPT" ] || data_env_init
    _dl=$($DATA_IPT 2>/dev/null) || return 1
    DATA_UL_BASE=$(printf '%s\n' "$_dl" | $BB awk -v m="$_dm" 'BEGIN { m = tolower(m) }
        $3 == "ACCEPT" { for (i = 9; i < NF; i++) if ($i == "MAC" && tolower($(i + 1)) == m) { s += $2; f = 1 } }
        END { if (f) printf "%.0f", s; else printf "-" }')
    [ "$DATA_UL_BASE" = "-" ] && return 1
    DATA_DL_BASE=$($DATA_TC 2>/dev/null | $BB awk -v c="$_dc" '
        $1 == "class" && $2 == "htb" { split($3, a, ":"); cur = a[2]; next }
        $1 == "Sent" && cur != "" { if (cur == c) { printf "%.0f", $2; f = 1 } cur = "" }
        END { if (!f) printf "0" }')
    return 0
}

# ---- the MAC's two session rules (the pair login.sh / logout.sh use); the QoS class is never touched here (D-36) ----
_data_rules_del() { iptables -t nat -D HOTSPOT -m mac --mac-source "$1" -j RETURN 2>/dev/null; iptables -t filter -D HOTSPOT_FWD -m mac --mac-source "$1" -j ACCEPT 2>/dev/null; return 0; }
# guarded insert (A-27: -C first, so a resume or a switch never creates a duplicate). Sets _DATA_NAT_NEW / _DATA_FWD_NEW to 1 for a rule WE created.
_data_rules_add() {
    _DATA_NAT_NEW=0; _DATA_FWD_NEW=0
    if ! iptables -t nat -C HOTSPOT -m mac --mac-source "$1" -j RETURN 2>/dev/null; then
        iptables -t nat -I HOTSPOT 1 -m mac --mac-source "$1" -j RETURN 2>/dev/null || return 1
        _DATA_NAT_NEW=1
    fi
    if ! iptables -t filter -C HOTSPOT_FWD -m mac --mac-source "$1" -j ACCEPT 2>/dev/null; then
        if ! iptables -t filter -I HOTSPOT_FWD 1 -m mac --mac-source "$1" -j ACCEPT 2>/dev/null; then
            [ "$_DATA_NAT_NEW" = 1 ] && iptables -t nat -D HOTSPOT -m mac --mac-source "$1" -j RETURN 2>/dev/null
            _DATA_NAT_NEW=0; return 1
        fi
        _DATA_FWD_NEW=1
    fi
    return 0
}

# ---- active-row writers (call INSIDE DATA_LOCK; tmpfs, so no sync) ----
_data_active_put() {   # $1 = a whole row: replace the row of its MAC, or add it
    local _dm="${1%% *}" _drc=0
    if [ -e "$DATA_ACTIVE_FILE" ]; then
        $BB grep -v "^${_dm} " "$DATA_ACTIVE_FILE" > "${DATA_ACTIVE_FILE}.tmp" 2>/dev/null || _drc=$?
    else
        : > "${DATA_ACTIVE_FILE}.tmp" 2>/dev/null || _drc=2
    fi
    if [ "$_drc" -gt 1 ]; then $BB rm -f "${DATA_ACTIVE_FILE}.tmp" 2>/dev/null; return 1; fi
    printf '%s\n' "$1" >> "${DATA_ACTIVE_FILE}.tmp" 2>/dev/null && $BB mv "${DATA_ACTIVE_FILE}.tmp" "$DATA_ACTIVE_FILE" && return 0
    $BB rm -f "${DATA_ACTIVE_FILE}.tmp" 2>/dev/null; return 1
}
_data_active_add() {   # $1 = MAC, $2 = signed byte delta for REMAIN (floor 0, EXP_REMAIN kept <= REMAIN): one whole-file mv
    $BB awk -v m="$1" -v d="$2" '$1 == m { r = $5 + d; if (r < 0) r = 0; e = $6 + 0; if (e > r) e = r
            printf "%s %s %s %s %.0f %.0f %s %s\n", $1, $2, $3, $4, r, e, $7, $8; next } { print }' \
        "$DATA_ACTIVE_FILE" > "${DATA_ACTIVE_FILE}.tmp" 2>/dev/null \
        && $BB mv "${DATA_ACTIVE_FILE}.tmp" "$DATA_ACTIVE_FILE" && return 0
    $BB rm -f "${DATA_ACTIVE_FILE}.tmp" 2>/dev/null; return 1
}
_data_active_drop() { # $1 = MAC, or "" for every row
    local _drc=0
    if [ -z "$1" ]; then : > "${DATA_ACTIVE_FILE}.tmp" 2>/dev/null || _drc=2
    else $BB grep -v "^${1} " "$DATA_ACTIVE_FILE" > "${DATA_ACTIVE_FILE}.tmp" 2>/dev/null || _drc=$?; fi
    if [ "$_drc" -gt 1 ]; then $BB rm -f "${DATA_ACTIVE_FILE}.tmp" 2>/dev/null; return 1; fi
    $BB mv "${DATA_ACTIVE_FILE}.tmp" "$DATA_ACTIVE_FILE"
}

# ---- pause (spec 2.5, 2.6 kick, D-36): the class STAYS, only the two rules go ----
# data_pause_mac MAC: caller holds _lock; this takes DATA_LOCK itself unless this process already holds it (D-38). Order: exact snapshot, flush (DATA_FILE row with the live REMAIN, the frozen
# bucket as a shadow row: the row rvd_freeze writes, here written by the one flush path so no rvd_* is needed), then under DATA_LOCK remove the two
# rules and drop the row. Returns 0 paused (DATA_PAUSED_REMAIN = bytes left, as paused), 1 = not running data, or the lock/flush failed and NOTHING
# was removed (the session keeps running).
data_pause_mac() {
    local _dm="$1" _dr _tk=0
    DATA_PAUSED_REMAIN=0
    [ -n "$_dm" ] || return 1
    $BB grep -q "^${_dm} " "$DATA_ACTIVE_FILE" 2>/dev/null || return 1
    _data_lock_held || { data_lock $DATA_LOCK_POLLS || return 1; _tk=1; }     # D-38: one lock around snapshot, flush and cut; the nested calls see it held
    data_snapshot_mac "$_dm"                    # a failed counter read keeps the last tick's balance (customer-favourable)
    data_flush_all || { _data_unlock_if "$_tk"; return 1; }
    _dr=$($BB grep "^${_dm} " "$DATA_ACTIVE_FILE" 2>/dev/null | $BB awk '{ printf "%.0f", $5 }')
    _data_rules_del "$_dm"
    if ! _data_active_drop "$_dm"; then _data_unlock_if "$_tk"; return 1; fi
    _data_unlock_if "$_tk"
    DATA_PAUSED_REMAIN="${_dr:-0}"
    return 0
}

# data_pause_all (D-34): every running data session to paused, then stop the meter. Used by ota.sh on a rollback to a version without datalib.sh,
# by data_import overwrite and by the reboot flush. Flush first (a flush with no active row writes nothing), then under DATA_LOCK cut every row's two
# rules and empty the active file, then stop the meter. Waits are bounded (DATA_STOP_POLLS, default 5 s). 1 = could not take the lock: nothing cut.
data_pause_all() {
    local _dsave="$DATA_LOCK_POLLS" _dm _dx _drc=0 _tk=0
    DATA_LOCK_POLLS="${DATA_STOP_POLLS:-50}"
    if [ -s "$DATA_ACTIVE_FILE" ]; then
        _data_lock_held || { if ! data_lock "$DATA_LOCK_POLLS"; then DATA_LOCK_POLLS="$_dsave"; return 1; fi; _tk=1; }     # D-38: one lock around snapshot, flush, cut
        data_snapshot_all
        data_flush_all
        while read -r _dm _dx; do
            [ -n "$_dm" ] && _data_rules_del "$_dm"
        done < "$DATA_ACTIVE_FILE"
        _data_active_drop "" || _drc=1
        _data_unlock_if "$_tk"
    fi
    DATA_LOCK_POLLS="$_dsave"
    data_meter_stop
    return "$_drc"
}

# ---- start a data session for a MAC that has a DATA_FILE balance (grant protocol G5; also the time -> data switch and the auto-switch) ----
# data_start_mac MAC: caller holds _lock (this takes DATA_LOCK itself unless this process already holds it, D-38). Returns 0 = running. Returns 1 with DATA_GRANT_REASON set:
#   no_class (no resolvable IP / class id), whitelisted, rules (an insert failed or the counters cannot be read), and the internal ones
#   no_balance (no DATA_FILE row: I-3 needs it first), no_rvd (rvd_apply_resume not loaded), lock, commit. After a failure nothing of ours is left behind:
#   the rules WE inserted are removed again, a rule that already existed is not touched.
data_start_mac() {
    local _dm="$1" _dcid _dnow _dup _dx _dold _dr _dt _dl _dex _ddl _dlm _dnew _dfx _tk=0
    DATA_GRANT_REASON=""
    data_is_whitelisted "$_dm" && { DATA_GRANT_REASON=whitelisted; return 1; }
    _dcid=$(_data_ip_to_cid "$_dm")
    [ -n "$_dcid" ] || { DATA_GRANT_REASON=no_class; return 1; }
    type rvd_apply_resume >/dev/null 2>&1 || { DATA_GRANT_REASON=no_rvd; return 1; }
    $BB grep -q "^${_dm} " "$DATA_FILE" 2>/dev/null || { DATA_GRANT_REASON=no_balance; return 1; }
    [ -n "$DATA_IPT" ] || data_env_init
    read -r _dup _dx < /proc/uptime; _dnow=${_dup%%.*}
    RVD_FORFEITED=0; RVD_EXP=0; RVD_DEADLINE_ABS=0
    rvd_apply_resume "$_dm" "$_dnow" || logger -t datalib "data_start_mac: rvd_apply_resume failed - starting without a window" 2>/dev/null
    _dfx="${RVD_FORFEITED:-0}"; case "$_dfx" in ''|*[!0-9]*) _dfx=0 ;; esac
    _dex="${RVD_EXP:-0}";       case "$_dex" in ''|*[!0-9]*) _dex=0 ;; esac
    _ddl="${RVD_DEADLINE_ABS:-0}"; case "$_ddl" in ''|*[!0-9]*) _ddl=0 ;; esac
    if ! _data_rules_add "$_dm"; then DATA_GRANT_REASON=rules; return 1; fi
    if ! _data_read_base "$_dm" "$_dcid"; then
        [ "$_DATA_NAT_NEW" = 1 ] && iptables -t nat -D HOTSPOT -m mac --mac-source "$_dm" -j RETURN 2>/dev/null
        [ "$_DATA_FWD_NEW" = 1 ] && iptables -t filter -D HOTSPOT_FWD -m mac --mac-source "$_dm" -j ACCEPT 2>/dev/null
        DATA_GRANT_REASON=rules; return 1
    fi
    if ! _data_lock_held && ! { data_lock "${DATA_GRANT_POLLS:-20}" && _tk=1; }; then
        [ "$_DATA_NAT_NEW" = 1 ] && iptables -t nat -D HOTSPOT -m mac --mac-source "$_dm" -j RETURN 2>/dev/null
        [ "$_DATA_FWD_NEW" = 1 ] && iptables -t filter -D HOTSPOT_FWD -m mac --mac-source "$_dm" -j ACCEPT 2>/dev/null
        DATA_GRANT_REASON=lock; return 1
    fi
    # DATA_FILE first (I-3): LASTMODE becomes data, and a late forfeit is taken off REMAIN and TOTAL (G1)
    _dold=$($BB grep "^${_dm} " "$DATA_FILE" 2>/dev/null | $BB head -n 1)
    _dnew=$($BB awk -v mac="$_dm" -v f="$_dfx" -v row="$_dold" 'BEGIN { n = split(row, o, " "); if (n < 3) exit
        r = o[2] - f; t = o[3] - f; if (r < 0) r = 0; if (t < 0) t = 0; if (t < r) t = r
        printf "%s %.0f %.0f data\n", mac, r, t }')
    read -r _dx _dr _dt _dl <<EOT
$_dnew
EOT
    case "$_dr" in ''|*[!0-9]*) _dr="" ;; esac
    if [ -z "$_dr" ] || [ "$_dr" = 0 ]; then
        _data_unlock_if "$_tk"
        [ "$_DATA_NAT_NEW" = 1 ] && iptables -t nat -D HOTSPOT -m mac --mac-source "$_dm" -j RETURN 2>/dev/null
        [ "$_DATA_FWD_NEW" = 1 ] && iptables -t filter -D HOTSPOT_FWD -m mac --mac-source "$_dm" -j ACCEPT 2>/dev/null
        DATA_GRANT_REASON=no_balance; return 1
    fi
    if [ "$_dnew" != "$_dold" ]; then
        if ! { _data_file_stage_excl "$_dm" && printf '%s\n' "$_dnew" >> "${DATA_FILE}.tmp" && _data_file_commit; } 2>/dev/null; then
            _data_unlock_if "$_tk"
            [ "$_DATA_NAT_NEW" = 1 ] && iptables -t nat -D HOTSPOT -m mac --mac-source "$_dm" -j RETURN 2>/dev/null
            [ "$_DATA_FWD_NEW" = 1 ] && iptables -t filter -D HOTSPOT_FWD -m mac --mac-source "$_dm" -j ACCEPT 2>/dev/null
            DATA_GRANT_REASON=commit; return 1
        fi
    fi
    # the expiring part can never exceed what is left; an empty bucket has no deadline (spec 5.2 rule 1)
    _dex=$($BB awk -v e="$_dex" -v r="$_dr" 'BEGIN { if (e + 0 > r + 0) e = r; printf "%.0f", e + 0 }')
    [ "$_dex" = 0 ] && _ddl=0
    if ! _data_active_put "$_dm $_dcid $DATA_UL_BASE $DATA_DL_BASE $_dr $_dex $_ddl $_dnow"; then
        _data_unlock_if "$_tk"
        [ "$_DATA_NAT_NEW" = 1 ] && iptables -t nat -D HOTSPOT -m mac --mac-source "$_dm" -j RETURN 2>/dev/null
        [ "$_DATA_FWD_NEW" = 1 ] && iptables -t filter -D HOTSPOT_FWD -m mac --mac-source "$_dm" -j ACCEPT 2>/dev/null
        DATA_GRANT_REASON=lock; return 1
    fi
    _data_unlock_if "$_tk"
    return 0
}

# A time balance exists for the MAC (live session row, or a paused users.txt row with seconds left): chooses LASTMODE of a data row we create (1.2 rule 6).
_data_has_time_balance() {
    local _du="${USERS_FILE:-/lmepisowifi/hotspot_data/users.txt}" _ds="${SESSION_FILE:-/tmp/active_sessions.txt}"
    [ -f "$_ds" ] && $BB grep -q "^$1 " "$_ds" 2>/dev/null && return 0
    [ -f "$_du" ] && $BB awk -v m="$1" '$1 == m && $2 == "paused" && ($3 + 0) > 0 { f = 1 } END { exit !f }' "$_du" 2>/dev/null
}

# The new DATA_FILE row of a credit (G1 forfeit off, G2 bytes on). Prints "MAC REMAIN TOTAL LASTMODE". A running MAC takes its REMAIN from the active row
# (the authoritative one, 1.2 rule 4), TOTAL from the row. $1=MAC $2=bytes $3=forfeited $4=LASTMODE for a row we create $5=old row text $6=active row text
_data_credit_row() {
    $BB awk -v mac="$1" -v b="$2" -v f="$3" -v lm="$4" -v old="$5" -v act="$6" 'BEGIN {
        n = split(old, o, " "); m = split(act, a, " ")
        if (m >= 5)      { r = a[5] + 0; t = (n >= 3) ? o[3] + 0 : r }
        else if (n >= 3) { r = o[2] + 0; t = o[3] + 0 }
        else             { r = 0; t = 0 }
        if (t < r) t = r
        r -= f; if (r < 0) r = 0; t -= f; if (t < 0) t = 0
        r += b; t += b; if (t < r) t = r
        l = (n >= 4) ? o[4] : lm
        if (l != "time" && l != "data") l = "data"
        printf "%s %.0f %.0f %s\n", mac, r, t, l }'
}

# ---- grant_data MAC BYTES EXP_BYTES VALID_SECS BALANCE_ONLY|RESUME  (spec 8.3 rule 4 as amended by D-36; 5.4 G1 to G5; 6.4.4 paths C and D) ----
# Caller holds _lock; DATA_LOCK is taken inside unless this process already holds it (D-38), in short pieces, and not held by grant_data itself while an
# rvd_* function runs (they take it unless held, 5.3.7, and B's _rvd_lock honours that); a caller that holds it keeps it throughout. Needs rvd_resolve, rvd_grant, rvd_apply_resume (ratevalidity.sh, T3) loaded at run time: if not, it fails BEFORE crediting anything.
# Returns 0 = credited (and, for RESUME, running). Returns 1 with DATA_GRANT_REASON:
#   no_class | whitelisted | rules   the balance IS credited and stays paused (a RESUME that could not start): the caller answers success, "online":false, "reason"
#   lock | commit | args | no_rvd    NOTHING was credited: the caller restores the voucher and answers try_again (6.4.5)
# A MAC that already has an active row is credited live whatever the mode argument says. G1 resolve runs only for a MAC that is not running data.
grant_data() {
    local _gm="$1" _gb="$2" _ge="${3:-0}" _gv="${4:-0}" _gmode="$5" _gup _gx _gnow _gf=0 _glive=0 _glm _gold _gact _gnew _gk _gcr=0 _tk=0
    DATA_GRANT_REASON=""
    case "$_gm" in ??:??:??:??:??:??) ;; *) DATA_GRANT_REASON=args; return 1 ;; esac
    case "$_gb" in ''|*[!0-9]*) DATA_GRANT_REASON=args; return 1 ;; esac
    case "$_gb" in *[!0]*) ;; *) DATA_GRANT_REASON=args; return 1 ;; esac
    case "$_ge$_gv" in *[!0-9]*) DATA_GRANT_REASON=args; return 1 ;; esac
    case "$_gmode" in BALANCE_ONLY|RESUME) ;; *) DATA_GRANT_REASON=args; return 1 ;; esac
    type rvd_resolve >/dev/null 2>&1 && type rvd_grant >/dev/null 2>&1 && type rvd_apply_resume >/dev/null 2>&1 \
        || { DATA_GRANT_REASON=no_rvd; logger -t datalib "grant_data: rvd_* not loaded (source ratevalidity.sh first)" 2>/dev/null; return 1; }
    [ -n "$DATA_IPT" ] || data_env_init
    read -r _gup _gx < /proc/uptime; _gnow=${_gup%%.*}
    $BB grep -q "^${_gm} " "$DATA_ACTIVE_FILE" 2>/dev/null && _glive=1

    # G1: a MAC that is not running data has its frozen bucket judged now; the forfeit leaves REMAIN and TOTAL before the purchase is added
    if [ "$_glive" = 0 ]; then
        RVD_FORFEITED=0
        rvd_resolve "$_gm" "$_gnow" || logger -t datalib "grant_data: rvd_resolve failed - forfeiture not applied, judged at the next resume" 2>/dev/null
        _gf="${RVD_FORFEITED:-0}"; case "$_gf" in ''|*[!0-9]*) _gf=0 ;; esac
    fi

    # G2, G3: add the bytes, commit. A running MAC: the active row first (tmpfs, undone if the flash write fails), then DATA_FILE
    _glm=data; _data_has_time_balance "$_gm" && _glm=time
    _data_lock_held || { data_lock "${DATA_GRANT_POLLS:-20}" || { DATA_GRANT_REASON=lock; return 1; }; _tk=1; }
    _gold=""; [ -f "$DATA_FILE" ] && _gold=$($BB grep "^${_gm} " "$DATA_FILE" 2>/dev/null | $BB head -n 1)
    _gact=""; [ "$_glive" = 1 ] && _gact=$($BB grep "^${_gm} " "$DATA_ACTIVE_FILE" 2>/dev/null | $BB head -n 1)
    _gnew=$(_data_credit_row "$_gm" "$_gb" "$_gf" "$_glm" "$_gold" "$_gact")
    [ -n "$_gnew" ] || _gcr=1
    if [ "$_gcr" = 0 ] && [ -n "$_gact" ]; then _data_active_add "$_gm" "$_gb" || _gcr=1; fi
    if [ "$_gcr" = 0 ]; then
        if ! { _data_file_stage_excl "$_gm" && printf '%s\n' "$_gnew" >> "${DATA_FILE}.tmp" && _data_file_commit; } 2>/dev/null; then
            _gcr=1; $BB rm -f "${DATA_FILE}.tmp" 2>/dev/null
            [ -n "$_gact" ] && _data_active_add "$_gm" "-$_gb"
        fi
    fi
    _data_unlock_if "$_tk"
    if [ "$_gcr" != 0 ]; then DATA_GRANT_REASON=commit; return 1; fi

    # G4: merge the bucket (live when the MAC runs data, else frozen). No window: G1 already resolved, nothing more to do (5.3.3 item 3)
    _gk=frozen; [ "$_glive" = 1 ] && _gk=live
    case "$_ge" in *[!0]*) case "$_gv" in *[!0]*)
        rvd_grant "$_gm" "$_ge" "$_gv" "$_gnow" "$_gk" || logger -t datalib "grant_data: rvd_grant failed - balance kept, window missing" 2>/dev/null ;;
    esac ;; esac

    # G5: only for RESUME on a MAC that was not running; may fail without undoing the credit
    if [ "$_gmode" = RESUME ] && [ "$_glive" = 0 ]; then
        data_start_mac "$_gm" || {
            case "$DATA_GRANT_REASON" in no_class|whitelisted|rules) ;; *)       # the balance is credited and paused: only the three public reasons exist for that
                logger -t datalib "grant_data: start failed ($DATA_GRANT_REASON) - balance credited, paused" 2>/dev/null; DATA_GRANT_REASON=rules ;; esac
            return 1
        }
    fi
    return 0
}
