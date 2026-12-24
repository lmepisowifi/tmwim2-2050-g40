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
# user_gate.sh - read by a CGI right after it has set SESSION_FILE, when nobody is logged in as admin under that session:
#   GATE_CGI=hotspot
#   [ -f "$SESSION_FILE" ] || [ ! -f .../user_gate.sh ] || . .../user_gate.sh
# It lets in the regular user (TMWI > Accounts), and only for what user_perms.txt lists for the pages in PERM= of webuser.conf.
#   no regular user behind the session, or the user is switched off: nothing is changed, and the CGI refuses as always
#   allowed: SESSION_FILE is the user's session, LME_ROLE=user, and the lists below are set
#   not allowed: the answer is 403 and the CGI ends here
# A CGI without this line knows nothing of regular users and keeps them out.
# One program runs per request (awk); webuser.conf is only ever read as text.

LME_ROLE=""; LME_PAGES=""; LME_WPAGES=""; LME_FIELDS=""; _UG_BODY=0

user_no() {
    # an upload that nobody reads would end as a broken connection in the browser instead of this answer
    case "$_UG_BODY:$REQUEST_METHOD:$CONTENT_LENGTH" in
        0:POST:*[!0123456789]*|0:POST:|0:POST:?????????*) ;;
        0:POST:*) busybox head -c "$CONTENT_LENGTH" >/dev/null 2>&1 ;;
    esac
    printf 'Status: 403 Forbidden\r\nContent-Type: application/json\r\nCache-Control: no-store\r\n\r\n{"ok":false,"error":"not_allowed"}'
    exit 0
}

# For the CGIs, only after LME_ROLE=user is known (the admin's requests never read this file):
user_sees()    { case "$LME_PAGES"  in *" $1 "*) return 0 ;; esac; return 1; }     # PAGE: open to this user
user_changes() { case "$LME_WPAGES" in *" $1 "*) return 0 ;; esac; return 1; }     # PAGE: also for changes

# After the body was read, which can take long: is this user still switched on, with the same settings, and logged in? No process is started.
user_still() {
    _UG_BODY=1
    local l on=0 g=""
    while IFS= read -r l; do case "$l" in ENABLED=*) on=${l#*=} ;; GEN=*) g=${l#*=} ;; esac; done < /lmepisowifi/webuser.conf 2>/dev/null
    [ "$on" = 1 ] && [ -f "$SESSION_FILE" ] && case "$BROWSER_SESSION" in "$g"*) return 0 ;; esac
    user_no
}

# BODY: refuse it when it has a field that the user's pages do not have. For actions that can set more than one page shows.
# Also a second "=" in a field: browsers write it as %3D, and some CGIs look for "name=" anywhere in the body.
user_fields() {
    _UG_BODY=1
    [ "$LME_FIELDS" != "*" ] || return 0
    local _i="$IFS" _f
    set -f; IFS='&'
    for _f in $1; do
        case "$_f" in =*|*=*=*) IFS="$_i"; set +f; user_no ;; '') continue ;; esac
        case ",$LME_FIELDS," in *",${_f%%=*},"*) ;; *) IFS="$_i"; set +f; user_no ;; esac
    done
    IFS="$_i"; set +f
}

# VALUE PAGE: the coin slot's key as this user sees it, in USER_KEY: stars where the page can change it (nodemcu_edit keeps the
# key when the stars come back), else nothing
user_key() { USER_KEY=""; if [ -n "$1" ] && user_changes "$2"; then USER_KEY="********"; fi; }

_ug_check() {
    [ "${#BROWSER_SESSION}" -eq 64 ] || return 0
    case "$BROWSER_SESSION" in *[!0123456789abcdef]*) return 0 ;; esac
    local f="/tmp/sessions_user/$BROWSER_SESSION" q="&$QUERY_STRING" a="-" r
    [ -f "$f" ] && [ ! -h "$f" ] || return 0

    # The CGIs look for their action in different ways (anywhere in the address, the last one, a part of the word). So only an
    # address that all of them read alike gets through: plain characters, nothing encoded, the text "action=" once at most and
    # at the start of a parameter. (The letters are written out because a range can mean more than these, depending on the language.)
    case "$q" in
        *[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.=\&-]*) a="!" ;;
        *action=*action=*) a="!" ;;
        *"&action="*) a=${q#*"&action="}; a=${a%%&*}; case "$a" in ''|*[!abcdefghijklmnopqrstuvwxyz0123456789_]*) a="!" ;; esac ;;
        *action=*) a="!" ;;
    esac

    # answer: nothing (switched off), "no", or "ok|pages|pages for changes|fields"
    r=$(busybox awk -F '|' -v conf=/lmepisowifi/webuser.conf -v cgi="$GATE_CGI" -v method="$REQUEST_METHOD" -v act="$a" -v sid="$BROWSER_SESSION" '
        { sub(/\r$/, "") }
        FILENAME == conf {
            if ($0 == "ENABLED=1") on = 1
            else if ($0 ~ /^ENABLED=/) off = 1
            else if ($0 ~ /^GEN=/) gen = substr($0, 5)
            else if ($0 ~ /^PERM=/) {
                n = split(substr($0, 6), p, " ")
                for (i = 1; i <= n; i++) if (split(p[i], x, ":") == 2 && (x[2] == "r" || x[2] == "w") && lev[x[1]] != "r") lev[x[1]] = x[2]
            }
            next
        }
        /^#/ { next }
        /^@/ { max[substr($1, 2)] = $4; next }
        $3 == cgi && $4 == method && $5 == act && NF >= 5 { m++; pg[m] = $1; lv[m] = $2; fl[m] = $6 }
        END {
            if (!on || off || (gen != "" && index(sid, gen) != 1)) exit      # GEN: a session from before the last change of the settings
            for (k in lev) {
                if (lev[k] == "" || !(k in max)) { lev[k] = ""; continue }     # not offered (any more)
                if (max[k] != "rw") lev[k] = "r"
                all = all k " "; if (lev[k] == "w") wr = wr k " "
            }
            for (i = 1; i <= m; i++) {
                k = pg[i]
                if (k != "common" && !(lev[k] == "w" || (lev[k] == "r" && lv[i] == "r"))) continue
                ok = 1; if (fl[i] == "") any = 1; else f = f (f == "" ? "" : ",") fl[i]
            }
            if (!ok) print "no"; else print "ok| " all "| " wr "|" (any ? "*" : f)
        }' /lmepisowifi/webuser.conf /lmepisowifi/www2/sh/user_perms.txt 2>/dev/null)
    case "$r" in
        "ok|"*) ;;
        no) # a session that has run out goes to the login page, as everywhere, instead of being told that this is not allowed
            local LAST="" NOW
            { read -r LAST < "$f"; } 2>/dev/null; NOW=$(date +%s)
            case "$LAST" in '') LAST=$NOW ;; *[!0123456789]*) LAST=0 ;; esac
            [ "$LAST" -ge 1000000000 ] || [ ! -f /lmepisowifi/www2/sh/session_clock.sh ] || . /lmepisowifi/www2/sh/session_clock.sh
            [ $((NOW - LAST)) -le 600 ] || { rm -f "$f"; return 0; }
            user_no ;;
        *)  return 0 ;;
    esac
    r=${r#*|}; LME_PAGES=${r%%|*}; r=${r#*|}; LME_WPAGES=${r%%|*}; LME_FIELDS=${r#*|}
    # the CGIs write the new time there first and then move it
    [ -d /tmp/sessions ] || mkdir -m 700 /tmp/sessions 2>/dev/null
    LME_ROLE=user; SESSION_FILE=$f
}
_ug_check
