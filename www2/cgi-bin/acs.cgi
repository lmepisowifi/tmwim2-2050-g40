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
# acs.cgi - the page Access Points (module "acs"). Hands its requests to acs_ctl.sh, or to the TR-069 server on 127.0.0.1.

SESSION_TIMEOUT=600
BROWSER_SESSION=$(echo "$HTTP_COOKIE" | busybox sed -n 's/.*session=\([^;]*\).*/\1/p' | busybox tr -d '\r\n')
BROWSER_SESSION=$(echo "$BROWSER_SESSION" | busybox tr -cd 'a-fA-F0-9')
SESSION_FILE="/tmp/sessions/$BROWSER_SESSION"
if [ -z "$BROWSER_SESSION" ] || [ ! -f "$SESSION_FILE" ]; then
    printf "Status: 302 Found\r\n"; printf "Location: /login.html\r\n\r\n"; exit 0
fi
LAST=$(cat "$SESSION_FILE" 2>/dev/null | busybox tr -d '\r\n')
NOW=$(date +%s); [ -z "$LAST" ] && LAST=$NOW
[ "${LAST:-0}" -lt 1000000000 ] 2>/dev/null && [ -f /lmepisowifi/www2/sh/session_clock.sh ] && . /lmepisowifi/www2/sh/session_clock.sh
if [ $((NOW - LAST)) -gt $SESSION_TIMEOUT ]; then
    rm -f "${SESSION_FILE:?}"; printf "Status: 302 Found\r\n"; printf "Location: /login.html\r\n\r\n"; exit 0
fi
_SESS_TMP=$(mktemp /tmp/sessions/.tmp.XXXXXX); echo "$NOW" > "$_SESS_TMP"; busybox mv "$_SESS_TMP" "$SESSION_FILE"
[ -f /lmepisowifi/www2/sh/syslog.sh ] && . /lmepisowifi/www2/sh/syslog.sh && log_request

BB="busybox"; CTL=/lmepisowifi/acs/acs_ctl.sh
ok_json()  { printf 'Status: 200 OK\r\nContent-Type: application/json\r\nCache-Control: no-store\r\n\r\n%s' "$1"; exit 0; }
err_json() { ok_json "{\"ok\":false,\"error\":\"$1\"}"; }
[ -f "$CTL" ] || err_json "module_not_installed"
case "$CONTENT_LENGTH" in *[!0-9]*|"") CONTENT_LENGTH=0 ;; esac
[ "$CONTENT_LENGTH" -le 65536 ] || err_json "too_big"
arg() { printf '%s' "$QUERY_STRING" | $BB tr '&' '\n' | $BB sed -n "s/^$1=//p" | $BB head -n 1; }
BODY=""; [ "$REQUEST_METHOD" = POST ] && [ "$CONTENT_LENGTH" -gt 0 ] && BODY=$($BB head -c "$CONTENT_LENGTH")
field() { printf '%s' "$BODY" | $BB tr '&' '\n' | $BB sed -n "s/^$1=//p" | $BB head -n 1; }
dec() { $BB httpd -d "$1"; }
changes() { [ "$REQUEST_METHOD" = POST ] || err_json "post_only"; }

case "$(arg action)" in
    status) ok_json "$(sh "$CTL" status)" ;;
    set_enabled) changes; ok_json "$(sh "$CTL" set-enabled "$(field enabled | $BB tr -cd 01 | $BB cut -c1)")" ;;
    allow_add) changes; ok_json "$(sh "$CTL" allow-add "$(dec "$(field mac)")" "$(dec "$(field name)")")" ;;
    allow_del) changes; ok_json "$(sh "$CTL" allow-del "$(dec "$(field mac)")")" ;;
    api)
        # p = the path below /api/, q = a search word, both in the letters that a URL may have; m = GET, POST, PUT or DELETE
        M=$(arg m); P=$(arg p); S=$(arg q)
        case "$M" in GET) ;; POST|PUT|DELETE) changes ;; *) err_json "bad_request" ;; esac
        case "$P" in ''|*[!A-Za-z0-9/_.-]*|*..*) err_json "bad_request" ;; esac
        case "$S" in *[!A-Za-z0-9%_.~-]*) err_json "bad_request" ;; esac
        TOKEN=$($BB cat /tmp/acs/token 2>/dev/null); [ -n "$TOKEN" ] || err_json "not_running"
        A=$(mktemp /tmp/acs/answer.XXXXXX) || err_json "busy"; trap 'rm -f "${A:?}"' EXIT
        { printf '%s /api/%s%s HTTP/1.0\r\nHost: 127.0.0.1\r\nX-Token: %s\r\nContent-Type: application/json\r\nContent-Length: %s\r\n\r\n' \
              "$M" "$P" "${S:+?q=$S}" "$TOKEN" "$(printf '%s' "$BODY" | $BB wc -c | $BB tr -d ' ')"
          printf '%s' "$BODY"; } | $BB nc 127.0.0.1 7558 > "$A" 2>/dev/null
        [ -s "$A" ] || err_json "not_running"
        printf 'Status: 200 OK\r\nContent-Type: application/json\r\nCache-Control: no-store\r\n\r\n'
        $BB sed '1,/^\r*$/d' "$A" ;;
    *) err_json "unknown_action" ;;
esac
