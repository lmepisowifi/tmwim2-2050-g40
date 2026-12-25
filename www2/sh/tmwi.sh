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
# tmwi.sh - the command "tmwi": the web interface from the command line (Terminal, SSH, Telnet).
# It asks the same programs in www2/cgi-bin as the pages do, with an admin session of its own that lasts only for the command. So every check and
# every way back is the one of the page. Nothing listens anywhere for this: who can run it has a root shell already.
# New command: add it to "help" and to the case at the end; "call" reaches everything else.

BB=busybox; W=/lmepisowifi/www2; CGI=$W/cgi-bin; YES=0; Q=0
TAB=$(printf '\t'); T=/tmp/tmwi.$$; SID=""
die() { echo "tmwi: $*" >&2; exit 1; }
trap 'rm -rf "$T"; [ -z "$SID" ] || rm -f "/tmp/sessions/$SID"' EXIT
trap 'exit 130' INT TERM HUP
[ -d "$CGI" ] || die "the web interface is not installed"
(umask 077; mkdir "$T") 2>/dev/null || die "cannot write to /tmp"

# ── asking the pages' programs ────────────────────────────────────────────────
session() {
    [ -n "$SID" ] || SID=$($BB head -c 32 /dev/urandom | $BB md5sum | $BB cut -c1-32)
    [ "${#SID}" = 32 ] || die "no random number"
    mkdir -p /tmp/sessions; date +%s > "/tmp/sessions/$SID"
}
# any text for a form, encoded exactly as a browser does it: letters, digits and -_.!~*'() stay (some programs read digits without decoding)
enc() { printf '%s' "$1" | $BB od -An -v -tu1 | $BB awk '{ for (i = 1; i <= NF; i++) { c = $i + 0
    if ((c > 47 && c < 58) || (c > 64 && c < 91) || (c > 96 && c < 123) || c == 45 || c == 95 || c == 46 || c == 33 || c == 126 || (c > 38 && c < 43)) printf "%c", c; else printf "%%%02X", c } }'; }
form() { # key=value ... -> a form body in $BODY
    BODY=""; local a
    for a; do case $a in ?*=*) BODY="$BODY${BODY:+&}${a%%=*}=$(enc "${a#*=}")" ;; *) die "expected name=value, got: $a" ;; esac; done
}
# ask CGI QUERY [BODY]: the answer is in $T/out. With a body (also an empty one) it is a change (POST). Returns 1 when the program says no.
ask() {
    local m=GET s; [ -f "$CGI/$1.cgi" ] || die "there is no program $1.cgi"
    [ $# -lt 3 ] || m=POST
    session; printf '%s' "$3" > "$T/in"
    HTTP_COOKIE="session=$SID" REMOTE_ADDR=127.0.0.1 QUERY_STRING="$2" REQUEST_METHOD=$m CONTENT_LENGTH=$($BB wc -c < "$T/in" | $BB tr -d ' ') \
        CONTENT_TYPE=application/x-www-form-urlencoded sh "$CGI/$1.cgi" < "$T/in" > "$T/raw" 2> "$T/err"
    s=$($BB sed -n '1,/^\r*$/{s/^[Ss]tatus: *\([0-9]*\).*/\1/p}' "$T/raw" | $BB head -n 1)
    $BB sed '1,/^\r*$/d' "$T/raw" > "$T/out"
    case ${s:-200} in 2*) ;; 3*) die "the session was not accepted" ;; *) return 1 ;; esac
    ! $BB grep -qE '"ok": *false|^ *\{"error":' "$T/out"
}
why() { # what the program said, in words where the code is short
    local e; e=$(val detail); [ -n "$e" ] || e=$(val error); [ -n "$e" ] || e=$($BB head -c 300 "$T/out" | $BB tr '\n' ' ')
    printf '%s' "${e:-no answer}" | $BB tr '_' ' '
}
do_() { ask "$@" || die "not done: $(why)"; }       # a change that has to work

# flat FILE: JSON as lines "path<TAB>value", for example  vouchers.0.code<TAB>AAA1   (sed cuts at the strings, so awk never walks through a long line)
flat() {
    $BB sed -r 's/"([^"\\]|\\.)*"/\n&\n/g' "$1" | $BB awk '
        function put(v) { print path() "\t" v }
        function path(  i, s) { s = ""; for (i = 1; i <= d; i++) s = s (i > 1 ? "." : "") (arr[i] ? n[i] : key[i]); return s }
        function word(w) { if (w != "") { put(w); want = 0 } }
        /^"/ { s = substr($0, 2, length($0) - 2)
            if (!arr[d] && d > 0 && !want) { key[d] = s; next }
            gsub(/\\"/, "\"", s); gsub(/\\\//, "/", s); gsub(/\\n/, " ", s); gsub(/\\t/, " ", s); gsub(/\\\\/, "\\", s); put(s); want = 0; next }
        { w = ""; for (i = 1; i <= length($0); i++) { c = substr($0, i, 1)
            if (c == "{" || c == "[") { d++; arr[d] = (c == "["); n[d] = 0; want = 0 }
            else if (c == "}" || c == "]") { word(w); w = ""; d--; want = 0 }
            else if (c == ",") { word(w); w = ""; want = 0; if (arr[d]) n[d]++ }
            else if (c == ":") want = 1
            else if (c != " " && c != "\r" && c != "\t") w = w c }
          word(w) }'
}
val() { flat "$T/out" | $BB awk -F'\t' -v k="$1" '$1 == k { print $2; exit }'; }            # one value of the last answer
# table PREFIX TITLE=field ...: the list PREFIX of the last answer, one line for each entry. A field may be calculated: see the functions in the awk
table() {
    local p=$1; shift
    flat "$T/out" | $BB awk -F'\t' -v p="$p" -v cols="$*" '
        function dur(s,  d, h, m) { s = int(s); d = int(s / 86400); h = int(s % 86400 / 3600); m = int(s % 3600 / 60); return (d ? d "d " : "") (h ? h "h " : "") (m || !(d + h) ? m "m" : "") }
        function size(b) { return b >= 1e9 ? int(b / 1e8) / 10 " GB" : int(b / 1e6) " MB" }
        BEGIN { c = split(cols, C, " "); for (i = 1; i <= c; i++) { j = index(C[i], "="); H[i] = substr(C[i], 1, j - 1); F[i] = substr(C[i], j + 1); W[i] = length(H[i]) } }
        { s = $1; if (p != "") { if (index(s, p ".") != 1) next; s = substr(s, length(p) + 2) }
          j = index(s, "."); if (!j) next; r = substr(s, 1, j - 1) + 0; V[r, substr(s, j + 1)] = $2; if (r + 1 > rows) rows = r + 1 }
        END { for (r = 0; r < rows; r++) for (i = 1; i <= c; i++) {
                f = F[i]; t = ""; if (f ~ /:/) { t = substr(f, index(f, ":") + 1); f = substr(f, 1, index(f, ":") - 1) }
                x = V[r, f]; if (t == "dur") x = x == "" ? "" : dur(x); else if (t == "size") x = x + 0 ? size(x) : ""; else if (t == "min") x = x + 0 ? dur(x * 60) : "";
                else if (t == "mb") x = x + 0 ? size(x * 1e6) : ""; else if (t == "yes") x = (x == "true" || x == "1") ? "yes" : "no"; else if (t == "not") x = (x == "true" || x == "1") ? "off" : "on"
                Z[r, i] = x; if (length(x) > W[i]) W[i] = length(x) }
              if (!rows) { print "(none)"; exit }
              l = ""; for (i = 1; i <= c; i++) l = l sprintf(i < c ? "%-" W[i] "s  " : "%s", H[i]); print l
              for (r = 0; r < rows; r++) { l = ""; for (i = 1; i <= c; i++) l = l sprintf(i < c ? "%-" W[i] "s  " : "%s", Z[r, i]); print l } }'
}

# ── small helpers ─────────────────────────────────────────────────────────────
sure() { # asks before something that customers notice
    [ "$YES" = 1 ] && return 0; local a
    [ -t 0 ] || die "$1 Add -y to do it without a question."
    printf '%s [y/N] ' "$1"; read -r a; case $a in y|Y|yes) ;; *) echo "Nothing was changed."; exit 0 ;; esac
}
need() { [ -n "$2" ] || die "$1 is missing. See: tmwi help"; }
ok() { [ "$Q" = 1 ] || echo "$*"; }
num() { case $1 in ''|*[!0-9]*|????????*) return 1 ;; esac; }
# amount TEXT: 30m 2h 1d (also 1h30m) -> KIND=time MIN=minutes;   500MB 2GB -> KIND=data MB=megabytes
amount() {
    local s n; s=$(printf '%s' "$1" | $BB tr 'A-Z' 'a-z'); KIND=time; MIN=0; MB=0
    while case $s in 0[0-9]*) true ;; *) false ;; esac; do s=${s#0}; done      # 0500 is not an octal number
    case $s in *mb) n=${s%mb}; num "$n" && [ "$n" -gt 0 ] || return 1; KIND=data; MB=$((n + 0)); return 0 ;; *gb) n=${s%gb}; num "$n" && [ "$n" -gt 0 ] || return 1; KIND=data; MB=$((n * 1000)); return 0 ;; esac
    while [ -n "$s" ]; do
        n=${s%%[dhm]*}; num "$n" || return 1; n=$(printf '%s' "$n" | $BB sed 's/^0*\(.\)/\1/')
        case ${s#${s%%[dhm]*}} in d*) MIN=$((MIN + n * 1440)) ;; h*) MIN=$((MIN + n * 60)) ;; m*) MIN=$((MIN + n)) ;; *) return 1 ;; esac
        s=${s#*[dhm]}
    done
    [ "$MIN" -gt 0 ]
}
mac() { MAC=$(printf '%s' "$1" | $BB tr 'A-Z-' 'a-z:'); case $MAC in ??:??:??:??:??:??) ;; *) die "not a MAC address: $1" ;; esac; case $MAC in *[!0-9a-f:]*) die "not a MAC address: $1" ;; esac; }
hs_here() { [ -f "$CGI/hotspot.cgi" ] || die "the Hotspot module is not installed"; }
rndcode() { # N codes with 8 characters, the alphabet and the rule of the page: none that a spreadsheet takes for a number
    $BB head -c $(($1 * 8 + 4000)) /dev/urandom | $BB od -An -v -tu1 | $BB awk -v n="$1" -v p="$2" '
        { for (i = 1; i <= NF; i++) { c = c substr("ABCDEFGHJKLMNPQRSTUVWXYZ23456789", $i % 32 + 1, 1); if (length(c) == 8) { x = p c; c = ""; if (!(x in h) && x !~ /^[0-9]+(E[0-9]+)?$/) { h[x] = 1; print x; if (++k == n) exit } } } }'
}

# ── the commands ──────────────────────────────────────────────────────────────
c_status() {
    local up v; read -r up v < /proc/uptime; up=${up%%.*}
    echo "Version    $($BB head -n 1 /lmepisowifi/VERSION 2>/dev/null || echo unknown)"
    echo "Uptime     $((up / 86400))d $((up % 86400 / 3600))h $((up % 3600 / 60))m"
    if [ -f "$CGI/hotspot.cgi" ] && ask hotspot action=hotspot_stats; then
        v=$(val currency)
        echo "Hotspot    $([ "$(val running)" = true ] && echo running || echo stopped)"
        echo "Customers  $(val sessions) online"
        echo "Income     $v$(val income.daily) today, $v$(val income.monthly) this month, $v$(val income.yearly) this year"
    else echo "Hotspot    not installed"; fi
    if [ -f "$CGI/wan-profile.cgi" ] && ask wan-profile action=list; then
        v=$(flat "$T/out" | $BB awk -F'\t' '{ split($1, a, "."); if (a[1] == "profiles") V[a[2], a[3]] = $2; if (a[2] + 1 > n) n = a[2] + 1 }
            END { for (i = 0; i < n; i++) if (V[i, "dgw"] == 1 && V[i, "enable"] == 1) print V[i, "ifname"] ", " (V[i, "live_ip"] != "" ? V[i, "live_ip"] : V[i, "status"]) }' | $BB head -n 1)
        [ -z "$(val other_wan)" ] || v="$(val other_wan) (Interfaces > DHCP Client)"
        echo "WAN        ${v:-no profile has the default route}"
    fi
}
c_hotspot() {
    hs_here
    case $1 in
        start) do_ hotspot action=hotspot_start ""; ok "The hotspot is starting." ;;
        stop) sure "Stop the hotspot? Customers lose their internet, their time is kept."; do_ hotspot action=hotspot_stop ""; ok "The hotspot is stopped." ;;
        ''|status) ask hotspot action=hotspot_stats || die "$(why)"; [ "$(val running)" = true ] && echo running || echo stopped ;;
        *) die "hotspot start | stop | status" ;;
    esac
}
c_sessions() {
    hs_here; local a=$1 w
    case $a in
        ''|list) ask hotspot action=sessions || die "$(why)"; table "" MAC=mac IP=ip LEFT=remaining:dur PAUSED=paused:yes DATA=data_remaining:size COINS=available_coins; return ;;
    esac
    need "The MAC address" "$2"; mac "$2"
    case $a in
        add|take)
            need "The amount (30m, 2h, 500MB)" "$3"; amount "$3" || die "not an amount: $3"
            if [ $KIND = data ]; then form mac="$MAC" mb=$MB; w=data; else form mac="$MAC" minutes=$MIN; w=time; fi
            if [ "$a" = add ]; then
                if ! ask hotspot action=add_$w "$BODY"; then
                    [ $w = time ] && case $(val error) in *not_found*|*no_session*) do_ hotspot action=create_session "$BODY"; ok "$MAC got $3 (a new session)."; return ;; esac
                    die "not done: $(why)"
                fi
                ok "$MAC got $3 more."
            else do_ hotspot action=remove_$w "$BODY"; ok "$3 taken from $MAC."; fi ;;
        pause) form mac="$MAC"; do_ hotspot action=kick "$BODY"; ok "$MAC is paused, the time is kept." ;;
        remove) sure "Remove $MAC with all its time and data?"; form mac="$MAC"; do_ hotspot action=remove_user "$BODY"; ok "$MAC removed." ;;
        *) die "sessions list | add MAC AMOUNT | take MAC AMOUNT | pause MAC | remove MAC" ;;
    esac
}
c_vouchers() {
    hs_here; local a=$1 n x v="" p="" b codes; [ $# = 0 ] || shift
    case $a in
        ''|list) ask hotspot action=vouchers_get || die "$(why)"; table vouchers CODE=code TIME=duration:dur DATA=amount_mb:mb USE-WITHIN=validity_min:min PROBLEM=bad ;;
        make|add)
            if [ "$a" = make ]; then n=$1; num "$n" && [ "$n" -ge 1 ] && [ "$n" -le 500 ] || die "vouchers make HOW-MANY AMOUNT, for example: vouchers make 50 1h    (1 to 500)"
            else n=1; codes=$(printf '%s' "$1" | $BB tr 'a-z' 'A-Z'); need "The code" "$codes"; case $codes in *[!A-Z0-9]*|?????????????????????*) die "a code has up to 20 letters and numbers" ;; esac; fi
            need "The amount (30m, 2h, 1d, 500MB, 1GB)" "$2"; amount "$2" || die "not an amount: $2"; x=$2; shift 2
            if [ $KIND = data ]; then b="type=data&amount=$MB"; else b="duration=$((MIN * 60))"; fi
            while [ $# -gt 0 ]; do
                case $1 in
                    within) amount "$2" && [ $KIND = time ] || die "within needs a time, for example: within 1d"; v="&validity=$MIN"; shift 2 ;;
                    prefix) [ "$a" = make ] || die "prefix is for: vouchers make"; p=$(printf '%s' "$2" | $BB tr 'a-z' 'A-Z'); case $p in ''|*[!A-Z0-9]*|???????*) die "the prefix has up to 6 letters and numbers" ;; esac; shift 2 ;;
                    *) die "unknown: $1" ;;
                esac
            done
            [ "$a" = add ] || codes=$(rndcode "$n" "$p")
            do_ hotspot action=voucher_bulk "n=$n&$b$v&codes=$(printf '%s' "$codes" | $BB tr '\n' ',')"
            [ "$a" = add ] && ok "Voucher $codes added: $x." || printf '%s\n' "$codes" ;;
        delete)
            [ $# -gt 0 ] || die "vouchers delete CODE ... | vouchers delete all"
            if [ "$1" = all ]; then
                ask hotspot action=vouchers_get || die "$(why)"; flat "$T/out" | $BB awk -F'\t' '$1 ~ /^vouchers\..*\.code$/ { print $2 }' > "$T/codes"; n=$($BB grep -c . "$T/codes")
                [ "$n" -gt 0 ] || { echo "There are no vouchers."; return; }
                sure "Delete all $n vouchers, also printed and sold ones?"
            else # as it is in the list; "add" makes capitals, so small letters mean those
                ask hotspot action=vouchers_get || die "$(why)"; flat "$T/out" | $BB awk -F'\t' '$1 ~ /^vouchers\..*\.code$/ { print $2 }' > "$T/have"
                for x; do $BB grep -qxF -e "$x" "$T/have" || x=$(printf '%s' "$x" | $BB tr 'a-z' 'A-Z'); echo "$x"; done | $BB awk '!s[$0]++' > "$T/codes"
            fi
            n=0
            while [ -s "$T/codes" ]; do
                $BB head -n 500 "$T/codes" > "$T/part"; $BB tail -n +501 "$T/codes" > "$T/rest"; mv "$T/rest" "$T/codes"
                do_ hotspot action=vouchers_delete "n=$($BB grep -c . "$T/part")&codes=$($BB tr '\n' ',' < "$T/part")"; n=$((n + $(val deleted)))
            done
            ok "$n deleted."; [ "$n" -gt 0 ] ;;
        *) die "vouchers list | make N AMOUNT [within TIME] [prefix AB] | add CODE AMOUNT [within TIME] | delete CODE ... | delete all" ;;
    esac
}
# prices are kept as  pesos:minutes:use-within   and for data   pesos:MB:use-within; here they are written  5=1h  10=3h/1d  15=1GB
c_rates() {
    hs_here; local a=$1 r="" x p v; [ $# = 0 ] || shift
    case $a in
        '') ask hotspot action=config_get || die "$(why)"; x=$(val currency); { echo "PRICE GIVES USE-WITHIN"; { val coin_rates; } | $BB tr ' ' '\n' | rate_lines m; val data_rates | $BB tr ' ' '\n' | rate_lines d; } | $BB awk '{ printf "%-7s %-9s %s\n", $1, $2, $3 }' ;;
        time|data)
            [ $# -gt 0 ] || die "rates $a 5=1h 10=3h ...   (this replaces all $a rates; \"rates $a none\" removes them)"
            if [ "$1" = none ]; then sure "Remove all $a rates?"
                [ "$a" = time ] && BODY="coin_rates_clear=1" || BODY="data_rates_clear=1"
            else
                for x; do
                    p=${x%%=*}; v=${x#*=}; num "$p" && [ "$p" -gt 0 ] && [ "$v" != "$x" ] || die "a rate looks like 5=1h or 5=1h/1d, not: $x"
                    amount "${v%%/*}" || die "not an amount: ${v%%/*}"; { [ $a = time ] && [ $KIND = time ]; } || { [ $a = data ] && [ $KIND = data ]; } || die "$x is not a $a rate"
                    [ $a = time ] && r="$r${r:+ }$p:$MIN" || r="$r${r:+ }$p:$MB"
                    case $v in */*) amount "${v#*/}" && [ $KIND = time ] || die "not a time: ${v#*/}"; r="$r:$MIN" ;; *) r="$r:0" ;; esac
                done
                [ $a = time ] && form coin_rates="$r" || form data_rates="$r"
            fi
            do_ hotspot action=config_set "$BODY"; c_rates ;;
        *) die "rates | rates time 5=1h 10=3h/1d | rates data 5=500MB" ;;
    esac
}
rate_lines() { $BB awk -F: -v k="$1" 'function dur(m,  d, h) { d = int(m / 1440); h = int(m % 1440 / 60); m = m % 60; return (d ? d "d" : "") (h ? h "h" : "") (m ? m "m" : "") }
    $1 != "" { print $1, (k == "m" ? dur($2) : ($2 >= 1000 && $2 % 1000 == 0 ? $2 / 1000 "GB" : $2 "MB")), ($3 + 0 ? dur($3) : "-") }'; }
c_income() {
    hs_here; local c
    case $1 in
        '') ask hotspot action=hotspot_stats || die "$(why)"; c=$(val currency); echo "Today       $c$(val income.daily)"; echo "This month  $c$(val income.monthly)"; echo "This year   $c$(val income.yearly)"; echo "Total       $c$(val income.total)" ;;
        ????-??-??) ask hotspot "action=income_days&from=$1&to=${2:-$1}" || die "$(why)"; flat "$T/out" | $BB awk -F'\t' '$1 ~ /^days\./ { print substr($1, 6) "  " $2; s += $2 } END { print "Total       " s + 0 }' ;;
        *) die "income | income 2026-12-01 2026-12-31" ;;
    esac
}
c_whitelist() {
    hs_here
    case $1 in
        ''|list) ask hotspot action=whitelist_get || die "$(why)"; flat "$T/out" | $BB awk -F'\t' '$1 ~ /^list\./ { print $2; n++ } END { if (!n) print "(none)" }' ;;
        add|remove) need "The MAC address" "$2"; mac "$2"; form mac="$MAC"; [ "$1" = add ] && do_ hotspot action=whitelist_add "$BODY" || do_ hotspot action=whitelist_del "$BODY"; ok "Done: $1 $MAC." ;;
        *) die "whitelist list | add MAC | remove MAC" ;;
    esac
}
c_nodemcu() {
    hs_here
    case $1 in
        ''|list) ask hotspot action=nodemcus_get || die "$(why)"; table nodemcus ID=id NAME=title IP=ip MAC=mac ON=enabled:yes ;;
        status) form id="${2:-1}"; ask hotspot action=nodemcu_status "$BODY" || die "$(why)"; flat "$T/out" | $BB awk -F'\t' '$1 !~ /psk|key/ { printf "%-14s %s\n", $1, $2 }' ;;
        reboot) need "The number of the coin slot" "$2"; form id="$2"; sure "Restart coin slot $2?"; do_ hotspot action=nodemcu_reboot "$BODY"; ok "Coin slot $2 restarts." ;;
        *) die "nodemcu list | status [ID] | reboot ID" ;;
    esac
}
# WiFis are written as on the page: 5 and 24 are the main ones, 5.1 to 5.4 the extra ones
wifi_of() {
    BAND=${1%%.*}; IDX=${1#*.}; [ "$IDX" != "$1" ] || IDX=0
    case $BAND in 5|24) ;; *) die "which WiFi? 5 or 24, extra ones 5.1 to 5.4 and 24.1 to 24.4. See: tmwi wifi" ;; esac; case $IDX in [0-4]) ;; *) die "no such WiFi: $1" ;; esac
    ask wlanbasic "action=status&band=$BAND" || die "$(why)"; flat "$T/out" > "$T/wl"
    [ -n "$(wl ifaces.$IDX.idx)" ] || die "no such WiFi: $1"
}
wl() { $BB awk -F'\t' -v k="$1" '$1 == k { print $2; exit }' "$T/wl"; }
wifi_save() { # SSID DISABLED
    if [ "$IDX" = 0 ]; then
        form ssid="$1" disabled="$2" wlanMode="$(wl ifaces.0.wlanMode)" wlanBand="$(wl ifaces.0.wlanBand)" channel="$(wl channel)" autoChannel="$(wl autoChannel)" channelwidth="$(wl channelwidth)" controlband="$(wl controlband)" txpower="$(wl txpower)"
        do_ wlanbasic "action=save_ap&band=$BAND" "$BODY"
    else form disabled="$2" ssid="$1"; do_ wlanbasic "action=save_iface&band=$BAND&idx=$IDX" "$BODY"; fi
    later "$BAND"
}
later() { # the page's way back
    ask wlanbasic "action=status&band=$1" && [ "$(val pending)" = true ] || { ok "Saved."; return; }
    echo "Saved. It goes back to the old setting in $(val remaining) seconds. When you still have a connection, type:  tmwi confirm"
}
c_wifi() {
    local b
    case $1 in
        ''|list) for b in 5 24; do ask wlanbasic "action=status&band=$b" || continue
                [ $b = 5 ] && echo "5 GHz (5, 5.1 ...)  channel $(val channel)" || echo "2.4 GHz (24, 24.1 ...)  channel $(val channel)"
                table ifaces NO=idx KIND=type STATE=disabled:not NAME=ssid | $BB sed 's/^/  /'; done ;;
        name) need "The WiFi (5, 24, 5.1 ...)" "$2"; need "The new name" "$3"; wifi_of "$2"; wifi_save "$3" "$(wl ifaces.$IDX.disabled)" ;;
        on|off) need "The WiFi (5, 24, 5.1 ...)" "$2"; wifi_of "$2"; [ "$1" = on ] && b=0 || { sure "Switch \"$(wl ifaces.$IDX.ssid)\" off?"; b=1; }; wifi_save "$(wl ifaces.$IDX.ssid)" $b ;;
        password)
            need "The WiFi (5, 24, 5.1 ...)" "$2"; wifi_of "$2"
            if [ -n "$3" ]; then b=$3; else printf 'New password for "%s" (not shown): ' "$(wl ifaces.$IDX.ssid)"; stty -echo 2>/dev/null; IFS= read -r b; stty echo 2>/dev/null; echo; fi
            case ${#b} in 0|1|2|3|4|5|6|7) die "a WiFi password has 8 to 63 characters" ;; esac; [ ${#b} -le 63 ] || die "a WiFi password has 8 to 63 characters"
            [ "$(wl ifaces.$IDX.radius)" != 1 ] || die "\"$(wl ifaces.$IDX.ssid)\" uses RADIUS: everybody signs in with an own name and password. Change that on the Security page."
            n=$(wl ifaces.$IDX.encrypt); local u=0 u2=2
            case $n in 4|6|16|20) u=$(wl ifaces.$IDX.unicastCipher); u2=$(wl ifaces.$IDX.wpa2UnicastCipher) ;; *) n=4 ;; esac        # an open or old one becomes WPA2
            form encrypt=$n unicastCipher=${u:-0} wpa2UnicastCipher=${u2:-2} psk="$b"; do_ wlanbasic "action=save_security&band=$BAND&idx=$IDX" "$BODY"; later "$BAND" ;;
        *) die "wifi list | name WIFI NAME | password WIFI [PASSWORD] | on WIFI | off WIFI" ;;
    esac
}
c_confirm() {
    local b n=0
    for b in 5 24; do ask wlanbasic "action=status&band=$b" || continue
        [ "$(val pending)" = true ] || continue; ask wlanbasic "action=confirm&band=$b" && { n=$((n + 1)); [ $b = 5 ] && echo "5 GHz: kept." || echo "2.4 GHz: kept."; }; done
    [ $n -gt 0 ] || echo "Nothing is waiting."
}
c_wan() {
    case $1 in
        ''|list) ask wan-profile action=list || die "$(why)"; table profiles INTERFACE=ifname NAME=name STATUS=status ADDRESS=live_ip DEFAULT=dgw:yes
            [ -z "$(val other_wan)" ] || echo "The internet comes over $(val other_wan) (Interfaces > DHCP Client), not over one of these." ;;
        default) need "The interface, for example nas0_0" "$2"; local i=none
            ask wan-profile action=list || die "$(why)"
            [ -z "$(val other_wan)" ] || die "$(val other_wan) is the WAN with the default route. Change that first, on Interfaces > DHCP Client."
            [ "$2" = none ] || { i=$(flat "$T/out" | $BB awk -F'\t' -v w="$2" '$1 ~ /^profiles\.[0-9]+\.ifname$/ && $2 == w { split($1, a, "."); print a[2]; exit }'); [ -n "$i" ] || die "there is no $2. See: tmwi wan"; i=$(val "profiles.$i.index"); }
            sure "Use $2 for the internet? The connection is down for some seconds."; form idx="$i"; do_ wan-profile action=set_dgw "$BODY"
            if [ "$(val changed)" = 0 ]; then ok "It is that one already."
            elif [ "$(val applied)" = reboot ]; then ok "Saved. It is used after a restart of the router: tmwi reboot"
            else ok "Saved. See: tmwi wan"; fi ;;
        *) die "wan list | wan default INTERFACE | wan default none" ;;
    esac
}
c_update() {
    case $1 in
        ''|status) ask ota action=status || die "$(why)"; echo "Version    $(val version)"; echo "Last job   $(val status)"; ask ota action=config && { echo "Channel    $(val channel)"; echo "Automatic  $([ "$(val auto)" = 1 ] && echo on || echo off)"; } ;;
        check) ask ota action=check || die "$(why)"; [ "$(val update_available)" = true ] && echo "There is a new version: $(val latest) (this router has $(val current)). To install it: tmwi update install" || echo "This router has $(val current), nothing newer in its channel." ;;
        install) ask ota action=check || die "$(why)"; [ "$(val update_available)" = true ] || { echo "Nothing newer is there."; return; }
            sure "Install $(val latest)? The hotspot restarts for a moment."; do_ ota action=apply confirm=1; ok "It is being installed. To follow it: tmwi update log" ;;
        rollback) sure "Go back to the version before?"; do_ ota action=rollback confirm=1; ok "Going back. To follow it: tmwi update log" ;;
        channel) case $2 in stable|dev|lts) form channel="$2"; do_ ota action=setchannel "$BODY"; ok "This router follows $2 now." ;; *) die "update channel stable | dev | lts" ;; esac ;;
        auto) case $2 in on) form auto=1 ;; off) form auto=0 ;; *) die "update auto on | off" ;; esac; do_ ota action=setauto "$BODY"; ok "Automatic updates: $2." ;;
        log) ask ota action=log; $BB tail -n 30 "$T/out" ;;
        *) die "update status | check | install | rollback | channel stable|dev|lts | auto on|off | log" ;;
    esac
}
c_leases() { hs_here; ask hotspot action=dhcp_leases || die "$(why)"; table leases IP=ip MAC=mac NAME=hostname LEFT=remaining:dur; }
c_reboot() { sure "Restart the router now?"; do_ lme action=reboot confirm=1; ok "The router restarts."; }
# call PROGRAM ACTION [name=value ...]: any other action. With values, or with "post", it is a change.
c_call() {
    local p=$1 a=$2; need "The program, for example hotspot" "$p"; need "The action, for example config_get" "$a"; shift 2
    case $a in *[!a-zA-Z0-9_=\&.-]*) die "not an action: $a" ;; esac
    if [ $# -gt 0 ]; then [ "$1" = post ] && shift; form "$@"; ask "$p" "action=$a" "$BODY"; else ask "$p" "action=$a"; fi
    local r=$?; if [ "$FLAT" = 1 ]; then flat "$T/out" | $BB awk -F'\t' '{ print $1 " = " $2 }'; else cat "$T/out"; echo; fi; return $r
}
c_actions() { # what "call" can reach
    local f; if [ -n "$1" ]; then [ -f "$CGI/$1.cgi" ] || die "there is no program $1"
        # most programs ask for "action=NAME"; a few have a list of cases instead
        { $BB grep -oE 'action=[a-z_0-9]+' "$CGI/$1.cgi" | $BB sed 's/action=//'
          $BB awk '/^case "\$(ACT|\(arg action\))" in/ { on = 1; next } /^esac/ { on = 0 } on && /^    [a-z_]+\)/ { sub(/\).*/, ""); print $1 }' "$CGI/$1.cgi"; } | $BB sort -u
    else for f in "$CGI"/*.cgi; do f=${f##*/}; echo "${f%.cgi}"; done; echo; echo "The actions of one of them: tmwi actions hotspot"; fi
}
c_help() { cat <<'H'
tmwi - the web interface from the command line

  tmwi status                              version, hotspot, customers, income, WAN
  tmwi hotspot start | stop | status
  tmwi sessions                            the customers
  tmwi sessions add MAC 30m                give time (30m, 2h, 1d) or data (500MB, 1GB)
  tmwi sessions take MAC 30m | pause MAC | remove MAC
  tmwi vouchers                            the list
  tmwi vouchers make 50 1h                 50 random codes. Also: within 1d   prefix SHOP
  tmwi vouchers add MYCODE 2h              a code of your own
  tmwi vouchers delete CODE ... | delete all
  tmwi rates                               the prices
  tmwi rates time 5=1h 10=3h/1d            all time rates anew; /1d: use within 1 day
  tmwi rates data 5=500MB                  all data rates anew
  tmwi income [2026-12-01 2026-12-31]
  tmwi whitelist [add MAC | remove MAC]
  tmwi leases                              devices on the hotspot
  tmwi nodemcu [status ID | reboot ID]     the coin slots
  tmwi wifi                                the WiFis: 5, 24, extra ones 5.1, 24.1 ...
  tmwi wifi name 5 "My WiFi" | password 5 | on 5.1 | off 5.1
  tmwi confirm                             keep the WiFi change (else it goes back after 90 s)
  tmwi wan [default nas0_0]                the WAN profiles, and which one has the internet
  tmwi update [check | install | rollback | channel dev | auto on | log]
  tmwi reboot

  tmwi actions [PROGRAM]                   everything that the pages can do ...
  tmwi call PROGRAM ACTION [name=value ...]     ... and how to do it from here
  tmwi show PROGRAM ACTION                 the same, the answer line by line

  -y  before the command: do not ask       -q  say nothing when it worked
H
}
while :; do case $1 in -y) YES=1; shift ;; -q) Q=1; shift ;; *) break ;; esac; done
c=$1; [ $# = 0 ] || shift; FLAT=0
case $c in
    status|hotspot|sessions|vouchers|rates|income|whitelist|leases|nodemcu|wifi|confirm|wan|update|reboot|call|actions) c_$c "$@" ;;
    show) FLAT=1; c_call "$@" ;;
    ''|help|-h|--help) c_help ;;
    *) die "unknown command: $c. See: tmwi help" ;;
esac
