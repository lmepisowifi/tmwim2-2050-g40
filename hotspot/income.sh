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

# ============================================================
# income.sh — persistent hotspot income counters
#   income.sh add <pesos>   add a sale amount to all buckets
#   income.sh get           print current income as JSON ("est_month" is the
#                           estimated total of this month, see est_month)
#   income.sh days FROM TO  sales of each day from FROM to TO (YYYY-MM-DD) as JSON, with the 24 hours when FROM = TO
#
# Sales per day: when a day ends, one line "DAY AMOUNT ID H0,H1,...,H23" goes to hotspot_data/income_days.txt (one flash write a day); the
# running day is in income.env. ID is the time at which the counting of that day began: a line that was written twice because the power went
# off in between counts once, and a day that was counted in two parts (the time zone was changed) is added up. Resetting "Today" does not
# change this record (INCOME_DAY_KEPT holds what was taken off the counter); resetting the all-time total starts it again.
#
# Stored in /lmepisowifi/hotspot_data/income.env so it survives reboots.
# Uses the (NTP-synced) wall clock to roll daily / monthly / yearly
# buckets back to 0 when the calendar period changes. If the clock is
# clearly not yet synced (year < MIN_YEAR), no reset is performed so a
# pre-NTP boot can't wipe the totals with a bogus 1970/2000 date.
# ============================================================

BB="busybox"
DATA_DIR="/lmepisowifi/hotspot_data"
F="$DATA_DIR/income.env"
DAYS="$DATA_DIR/income_days.txt"
LOCK="$DATA_DIR/.income.lock"
MIN_YEAR=2024
NTP_MARK="/tmp/ntp_synced"   # maintained by busybox ntpd's -S handler
NTP_MAX_AGE=1800             # marker must be fresh within 30 min (ntpd fires ~11 min)

bb() { if [ -n "$BB" ]; then "$BB" "$@"; else "$@"; fi; }

# True only when the clock is GENUINELY NTP-synced: the ntpd -S handler
# wrote /tmp/ntp_synced recently. A stale/missing marker => not synced.
# Compares with $NOW: call read_clock before.
is_ntp_synced() {
    [ -f "$NTP_MARK" ] || return 1
    _mt=""; { IFS= read -r _mt < "$NTP_MARK"; } 2>/dev/null
    case "$_mt" in ''|*[!0-9]*) return 1 ;; esac
    case "$NOW" in ''|*[!0-9]*) return 1 ;; esac
    _age=$(( NOW - _mt ))
    [ "$_age" -ge 0 ] && [ "$_age" -le "$NTP_MAX_AGE" ]
}

# The clock, read once: CLOCK is "epoch year month day hour minute second", the other names are parts of it. All of them empty without a clock.
read_clock() {
    CLOCK=$(date '+%s %Y %m %d %H %M %S' 2>/dev/null)
    NOW=${CLOCK%% *}; CUR_YEAR=""; CUR_MON=""; CUR_DAY=""
    case "$CLOCK" in
        *" "*" "*" "*)
            _c=${CLOCK#* };  CUR_YEAR=${_c%% *}
            _c=${_c#* };     CUR_MON="$CUR_YEAR-${_c%% *}"
            _c=${_c#* };     CUR_DAY="$CUR_MON-${_c%% *}" ;;
    esac
}

[ -d "$DATA_DIR" ] || mkdir -p "$DATA_DIR" 2>/dev/null

# ---- defaults ----
INCOME_DAY=""; INCOME_MONTH=""; INCOME_YEAR=""
INCOME_DAILY=0; INCOME_MONTHLY=0; INCOME_YEARLY=0; INCOME_TOTAL=0
INCOME_MONTH_FROM=""         # epoch at which this month's counter started, only when that was not the 1st (first run, manual reset)

load() {
    INCOME_MONTH_FROM=""; INCOME_DAY=""; INCOME_MONTH=""; INCOME_YEAR=""
    INCOME_DAILY=0; INCOME_MONTHLY=0; INCOME_YEARLY=0; INCOME_TOTAL=0
    INCOME_DAY_KEPT=0; INCOME_DAY_ID=0; INCOME_HOURS=""
    [ -f "$F" ] && . "$F" 2>/dev/null
    case "$INCOME_DAY_KEPT" in ''|*[!0-9]*) INCOME_DAY_KEPT=0 ;; esac
    case "$INCOME_DAY_ID"   in ''|*[!0-9]*) INCOME_DAY_ID=0 ;;   esac
    case "$INCOME_HOURS"    in *[!0-9\ ]*) INCOME_HOURS="" ;;    esac
    # coerce numerics
    case "$INCOME_DAILY"   in ''|*[!0-9]*) INCOME_DAILY=0 ;;   esac
    case "$INCOME_MONTHLY" in ''|*[!0-9]*) INCOME_MONTHLY=0 ;; esac
    case "$INCOME_YEARLY"  in ''|*[!0-9]*) INCOME_YEARLY=0 ;;  esac
    case "$INCOME_TOTAL"   in ''|*[!0-9]*) INCOME_TOTAL=0 ;;   esac
}

# The record of a day that has ended. Before income.env is written: if the power goes off in between, the line is written again with the same ID.
day_write() {
    [ -n "$DAY_ROW" ] || return 0
    printf '%s\n' "$DAY_ROW" >> "$DAYS" 2>/dev/null
    DAY_ROW=""
    _dl=$(bb wc -l < "$DAYS" 2>/dev/null)
    if [ "${_dl:-0}" -gt 1200 ] 2>/dev/null; then     # more than three years
        bb tail -n 1100 "$DAYS" > "$DAYS.tmp" 2>/dev/null && mv "$DAYS.tmp" "$DAYS" 2>/dev/null
    fi
    bb sync 2>/dev/null
}

# Adds $1 pesos to the present hour. Without a clock that is in the running day they count for the day only.
hour_add() {
    [ -n "$CUR_DAY" ] && [ "$CUR_DAY" = "$INCOME_DAY" ] || return 0
    _hh=${CLOCK% * *}; _hh=${_hh##* }; _hh=${_hh#0}; _ha=$1
    set -- $INCOME_HOURS
    [ $# = 24 ] || set -- 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
    INCOME_HOURS=""; _hn=0
    for _hv in "$@"; do
        [ "$_hn" = "$_hh" ] && _hv=$((_hv + _ha))
        INCOME_HOURS="$INCOME_HOURS${INCOME_HOURS:+ }$_hv"; _hn=$((_hn + 1))
    done
}

save() {
    day_write
    {
        echo "INCOME_DAY=\"$INCOME_DAY\""
        echo "INCOME_MONTH=\"$INCOME_MONTH\""
        echo "INCOME_YEAR=\"$INCOME_YEAR\""
        echo "INCOME_DAILY=\"$INCOME_DAILY\""
        echo "INCOME_MONTHLY=\"$INCOME_MONTHLY\""
        echo "INCOME_YEARLY=\"$INCOME_YEARLY\""
        echo "INCOME_TOTAL=\"$INCOME_TOTAL\""
        echo "INCOME_DAY_KEPT=\"$INCOME_DAY_KEPT\""
        echo "INCOME_DAY_ID=\"$INCOME_DAY_ID\""
        echo "INCOME_HOURS=\"$INCOME_HOURS\""
        [ -n "$INCOME_MONTH_FROM" ] && echo "INCOME_MONTH_FROM=\"$INCOME_MONTH_FROM\""
        echo "INCOME_END=1"
    } > "$F.tmp" 2>/dev/null
    # On a full flash the file is cut short: then keep the old one (INCOME_END is its last line)
    if bb grep -q '^INCOME_END=1' "$F.tmp" 2>/dev/null; then mv "$F.tmp" "$F" 2>/dev/null; else rm -f "$F.tmp" 2>/dev/null; fi
}

# SYNCED is set to 1 when the wall clock looks valid (NTP done)
SYNCED=0
CHANGED=0   # set to 1 when roll_periods alters stored data (gate flash writes)
# Rollover report queue (label|amount) — filled by roll_periods, sent after unlock
RPT_DAILY=""; RPT_MONTHLY=""; RPT_YEARLY=""
DAY_ROW=""  # the line of a day that has ended, written by save
roll_periods() {
    read_clock
    SYNCED=0
    case "$CUR_YEAR" in
        ''|*[!0-9]*) return ;;     # date unusable
    esac
    # Require REAL NTP sync (marker from ntpd -S handler), plus a sanity check
    # that the year is plausible. Without a genuine sync we never reset.
    if is_ntp_synced && [ "$CUR_YEAR" -ge "$MIN_YEAR" ] 2>/dev/null; then
        SYNCED=1
    fi
    [ "$SYNCED" = "1" ] || return  # clock not trusted yet -> never reset

    # initialize stamps on first trusted run (no rollover, no report)
    [ -z "$INCOME_DAY" ]   && { INCOME_DAY="$CUR_DAY"; INCOME_DAY_ID=$NOW; CHANGED=1; }
    [ -z "$INCOME_MONTH" ] && { INCOME_MONTH="$CUR_MON"; INCOME_MONTH_FROM=$NOW; CHANGED=1; }
    [ -z "$INCOME_YEAR" ]  && { INCOME_YEAR="$CUR_YEAR"; CHANGED=1; }

    # On each period change: queue a report of the period that just ended
    # (only if it earned > 0, mirroring the MikroTik daily-report behaviour),
    # then zero the bucket and advance the marker.
    if [ "$INCOME_DAY" != "$CUR_DAY" ]; then
        [ "${INCOME_DAILY:-0}" -gt 0 ] 2>/dev/null && RPT_DAILY="${INCOME_DAY}|${INCOME_DAILY}"
        _dh=""; for _dv in $INCOME_HOURS; do _dh="$_dh${_dh:+,}$_dv"; done
        DAY_ROW="$INCOME_DAY $((INCOME_DAILY + INCOME_DAY_KEPT)) $INCOME_DAY_ID${_dh:+ $_dh}"
        INCOME_DAILY=0; INCOME_DAY="$CUR_DAY"; CHANGED=1
        INCOME_DAY_KEPT=0; INCOME_DAY_ID=$NOW; INCOME_HOURS=""
    fi
    if [ "$INCOME_MONTH" != "$CUR_MON" ]; then
        [ "${INCOME_MONTHLY:-0}" -gt 0 ] 2>/dev/null && RPT_MONTHLY="${INCOME_MONTH}|${INCOME_MONTHLY}"
        INCOME_MONTHLY=0; INCOME_MONTH="$CUR_MON"; INCOME_MONTH_FROM=""; CHANGED=1
    fi
    if [ "$INCOME_YEAR" != "$CUR_YEAR" ]; then
        [ "${INCOME_YEARLY:-0}" -gt 0 ] 2>/dev/null && RPT_YEARLY="${INCOME_YEAR}|${INCOME_YEARLY}"
        INCOME_YEARLY=0; INCOME_YEAR="$CUR_YEAR"; CHANGED=1
    fi
}

# Estimated total of this month: the sales so far, plus the average per day so far for the rest of the month. The average is taken over the
# time that was really counted (since the 1st, or since INCOME_MONTH_FROM), and over at least one full day, so the first coin of a month does
# not predict a fortune. Prints a whole number. When the clock is not in the month of the counter (no NTP yet), it prints the sales so far.
est_month() {
    if [ -z "$CUR_MON" ] || [ "$INCOME_MONTH" != "$CUR_MON" ]; then printf '%s' "${INCOME_MONTHLY:-0}"; return; fi
    [ "$INCOME_MONTHLY" = 0 ] && { printf 0; return; }
    bb awk -v m="${INCOME_MONTHLY:-0}" -v from="$INCOME_MONTH_FROM" '
        { y = $2 + 0; mo = $3 + 0; dim = 31
          if (mo == 4 || mo == 6 || mo == 9 || mo == 11) dim = 30
          if (mo == 2) dim = ((y % 4 == 0 && y % 100 != 0) || y % 400 == 0) ? 29 : 28
          gone = ($4 - 1) * 86400 + $5 * 3600 + $6 * 60 + $7
          left = dim * 86400 - gone
          cnt = gone
          if (from + 0 > 0 && $1 - from >= 0 && $1 - from < gone) cnt = $1 - from
          if (cnt < 86400) cnt = 86400
          if (left < 0) left = 0
          e = m + m / cnt * left; ok = 1 }
        END { printf "%.0f", ok ? e : m }' <<EOT
$CLOCK
EOT
}

# Send any queued rollover reports via notify.sh (which honours NOTIFY_ENABLED).
# Called AFTER the lock is released so the network call never holds the lock.
send_rollover_reports() {
    [ -n "$RPT_DAILY$RPT_MONTHLY$RPT_YEARLY" ] || return
    NOTIFY="/lmepisowifi/hotspot/notify.sh"
    [ -x "$NOTIFY" ] || return
    # Customizable Telegram/Discord message templates
    [ -f /lmepisowifi/hotspot/notify_templates.sh ] && . /lmepisowifi/hotspot/notify_templates.sh
    # period_emoji is the bar-chart glyph (UTF-8), peso is ₱
    if [ -n "$RPT_DAILY" ]; then
        _lbl=${RPT_DAILY%%|*}; _amt=${RPT_DAILY##*|}
        # The report of a month's last day is sent in the new month: *estmonthlyamt* is then the finished month's real total, not a guess at the new one.
        if [ -n "$RPT_MONTHLY" ] && [ "${_lbl%-*}" = "${RPT_MONTHLY%%|*}" ]; then
            _msg=$(tpl_render "$TPL_DAILY_REPORT" label "$_lbl" amount "$_amt" estmonthlyamt "${RPT_MONTHLY##*|}")
        else
            _msg=$(tpl_render "$TPL_DAILY_REPORT" label "$_lbl" amount "$_amt")
        fi
        ( "$NOTIFY" "$_msg" "" daily_report >/dev/null 2>&1 </dev/null & )
    fi
    if [ -n "$RPT_MONTHLY" ]; then
        _lbl=${RPT_MONTHLY%%|*}; _amt=${RPT_MONTHLY##*|}
        _msg=$(tpl_render "$TPL_MONTHLY_REPORT" label "$_lbl" amount "$_amt" estmonthlyamt "$_amt")
        ( "$NOTIFY" "$_msg" "" monthly_report >/dev/null 2>&1 </dev/null & )
    fi
    if [ -n "$RPT_YEARLY" ]; then
        _lbl=${RPT_YEARLY%%|*}; _amt=${RPT_YEARLY##*|}
        _msg=$(tpl_render "$TPL_YEARLY_REPORT" label "$_lbl" amount "$_amt")
        ( "$NOTIFY" "$_msg" "" yearly_report >/dev/null 2>&1 </dev/null & )
    fi
}

lock() {
    i=0
    while ! mkdir "$LOCK" 2>/dev/null; do
        i=$((i + 1))
        [ "$i" -gt 25 ] && break
        sleep 0.2 2>/dev/null || sleep 1
    done
}
unlock() { rmdir "$LOCK" 2>/dev/null; }

CMD="$1"
case "$CMD" in
    add)
        AMT="$2"
        case "$AMT" in ''|*[!0-9]*) exit 0 ;; esac   # ignore non-numeric
        [ "$AMT" -gt 0 ] || exit 0
        lock
        load
        roll_periods
        hour_add "$AMT"
        INCOME_DAILY=$((INCOME_DAILY + AMT))
        INCOME_MONTHLY=$((INCOME_MONTHLY + AMT))
        INCOME_YEARLY=$((INCOME_YEARLY + AMT))
        INCOME_TOTAL=$((INCOME_TOTAL + AMT))
        save
        unlock
        send_rollover_reports
        ;;
    reset)
        # Manual reset of one (or all) buckets, triggered from the admin UI.
        #   income.sh reset daily|monthly|yearly|total|all
        # The all-time TOTAL is only cleared by an explicit 'total' or 'all'
        # so a stray 'daily' reset can never wipe lifetime earnings.
        WHICH="$2"
        case "$WHICH" in daily|monthly|yearly|total|all) ;; *) exit 1 ;; esac
        lock
        load
        case "$WHICH" in monthly|all) INCOME_MONTH_FROM=""; read_clock; is_ntp_synced && INCOME_MONTH_FROM=$NOW ;; esac
        case "$WHICH" in
            daily)   INCOME_DAY_KEPT=$((INCOME_DAY_KEPT + INCOME_DAILY)); INCOME_DAILY=0 ;;
            monthly) INCOME_MONTHLY=0 ;;
            yearly)  INCOME_YEARLY=0 ;;
            total)   INCOME_TOTAL=0 ;;
            all)     INCOME_DAILY=0; INCOME_MONTHLY=0; INCOME_YEARLY=0; INCOME_TOTAL=0 ;;
        esac
        case "$WHICH" in total|all) INCOME_DAY_KEPT=0; INCOME_HOURS=""; : > "$DAYS" ;; esac      # the sales per day start again too
        save
        unlock
        printf '{"ok":true,"reset":"%s"}\n' "$WHICH"
        ;;
    get|"")
        # save() swaps in a whole file, so reading needs no lock (it is a directory on flash, and this runs every minute). Somebody holds the
        # lock, or a new period began: wait for the lock, then read the file again, so that no sale and no reset is lost.
        _busy=0; [ -d "$LOCK" ] && _busy=1
        [ "$_busy" = 0 ] && { load; roll_periods; }
        if [ "$_busy" = 1 ] || [ "$CHANGED" = 1 ]; then
            lock
            CHANGED=0; RPT_DAILY=""; RPT_MONTHLY=""; RPT_YEARLY=""; DAY_ROW=""
            load
            roll_periods
            [ "$CHANGED" = "1" ] && save   # only touch flash when something changed
            unlock
        fi
        send_rollover_reports
        SYNC_STR="false"; [ "$SYNCED" = "1" ] && SYNC_STR="true"
        printf '{"daily":%s,"monthly":%s,"yearly":%s,"total":%s,"day":"%s","month":"%s","year":"%s","synced":%s,"est_month":%s}\n' \
            "${INCOME_DAILY:-0}" "${INCOME_MONTHLY:-0}" "${INCOME_YEARLY:-0}" "${INCOME_TOTAL:-0}" \
            "$INCOME_DAY" "$INCOME_MONTH" "$INCOME_YEAR" "$SYNC_STR" "$(est_month)"
        ;;
    days)
        for _dd in "$2" "$3"; do
            case "$_dd" in [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;; *) echo '{"ok":false,"error":"bad_date"}'; exit 1 ;; esac
        done
        load; read_clock
        _dt=$INCOME_DAY; is_ntp_synced && _dt=$CUR_DAY
        _dh=""; for _dv in $INCOME_HOURS; do _dh="$_dh${_dh:+,}$_dv"; done
        # both sources in one stream, the running day last
        { [ -f "$DAYS" ] && cat "$DAYS"
          [ -n "$INCOME_DAY" ] && echo "$INCOME_DAY $((INCOME_DAILY + INCOME_DAY_KEPT)) $INCOME_DAY_ID $_dh"; } 2>/dev/null | bb awk -v from="$2" -v to="$3" -v today="$_dt" '
            $1 !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/ || $2 !~ /^[0-9]+$/ || $3 !~ /^[0-9]+$/ { next }      # a line cut off by a power failure
            { if (first == "" || $1 "" < first "") first = $1 }
            $1 "" < from "" || $1 "" > to "" { next }
            { k = $1 " " $3; if (!(k in amt)) { n++; key[n] = k; day[n] = $1 }; amt[k] = $2; hrs[k] = $4 }
            END {
                for (i = 1; i <= n; i++) { if (!(day[i] in sum)) { m++; list[m] = day[i] }; sum[day[i]] += amt[key[i]] }
                printf "{\"ok\":true,\"today\":\"%s\",\"first\":\"%s\",\"days\":{", today, first
                for (i = 1; i <= m; i++) printf "%s\"%s\":%.0f", (i > 1 ? "," : ""), list[i], sum[list[i]]
                printf "}"
                if (from "" == to "") {
                    for (i = 1; i <= n; i++) { c = split(hrs[key[i]], a, ","); if (c == 24) for (h = 1; h <= 24; h++) hr[h] += a[h] }
                    printf ",\"hours\":["; for (h = 1; h <= 24; h++) printf "%s%.0f", (h > 1 ? "," : ""), hr[h]; printf "]"
                }
                print "}"
            }'
        ;;
    *)
        echo "usage: income.sh {add <pesos>|get|days <from> <to>|reset <daily|monthly|yearly|total|all>}" >&2
        exit 1
        ;;
esac
