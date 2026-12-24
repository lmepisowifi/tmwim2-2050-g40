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
# webuser_lib.sh - the regular user of these pages: one more name and password that sees only what the admin picked in System > Accounts
# Sourced by auth.cgi, check_auth.cgi, webuser.cgi and lme.cgi. The settings are in $WU_CONF (mode 600, outside the folder the web server
# shows): ENABLED=0|1, NAME=, HASH= (sha512 crypt), PERM=page:r page:w ... It is read line by line and never run.
# GEN= is new at every save, and every session of the regular user starts with it: older ones end at once, whoever still writes them.
# The sessions are in a folder of their own: whatever knows only /tmp/sessions keeps refusing a regular user.
WU_CONF=/lmepisowifi/webuser.conf
WU_TABLE=/lmepisowifi/www2/sh/user_perms.txt
WU_WWW=/lmepisowifi/www2
WU_DIR=/tmp/sessions_user

# name, hash: is it one that webuser.cgi has written? Anything else (half a file after a power cut, a hand edit) counts as not there
wu_name_ok() { case "$1" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac; [ "${#1}" -le 29 ]; }
wu_hash_ok() {
    case "$1" in '$6$'*) ;; *) return 1 ;; esac
    WU_SALT=${1#???}; local h="${WU_SALT#*\$}"; WU_SALT=${WU_SALT%%\$*}
    case "$WU_SALT$h" in *[!A-Za-z0-9./]*) return 1 ;; esac
    [ "${#WU_SALT}" -eq 16 ] && [ "${#h}" -eq 86 ]
}

# wu_read: WU_ON=1 only when the user is switched on AND name and password are complete. No process is started.
wu_read() {
    local l on=0; WU_ON=0; WU_NAME=""; WU_HASH=""; WU_PERM=""; WU_SALT=""; WU_GEN=""
    [ -f "$WU_CONF" ] || return 0
    # a last line without its end was cut off: read does not hand it over
    while IFS= read -r l; do
        case "$l" in
            ENABLED=1) on=1 ;;
            NAME=*) WU_NAME=${l#NAME=} ;;
            HASH=*) WU_HASH=${l#HASH=} ;;
            PERM=*) WU_PERM=${l#PERM=} ;;
            GEN=*) WU_GEN=${l#GEN=} ;;
        esac
    done < "$WU_CONF"
    wu_name_ok "$WU_NAME" || WU_NAME=""
    wu_hash_ok "$WU_HASH" || WU_HASH=""
    [ "$on" = 1 ] && [ -n "$WU_NAME" ] && [ -n "$WU_HASH" ] && WU_ON=1
    return 0
}

# wu_crypt PASSWORD SALT: the password goes through a pipe, a list of processes shows only the salt
wu_crypt() { printf '%s' "$1" | busybox mkpasswd -P 0 -m sha512 -S "$2" 2>/dev/null; }

# wu_check NAME PASSWORD (after wu_read). The hash is worked out for every name, so the time says nothing about whether the name exists,
# and never for a long text: 64 KB of "password" would keep the router busy for a minute.
wu_check() {
    local p="$2" ok=1 h
    [ "${#p}" -ge 4 ] && [ "${#p}" -le 29 ] || { p="not a password"; ok=0; }
    h=$(wu_crypt "$p" "$WU_SALT")
    [ "$ok" = 1 ] && [ -n "$h" ] && [ "$h" = "$WU_HASH" ] && [ "$1" = "$WU_NAME" ]
}

# wu_same A B: the same name, capitals or not
wu_same() { [ "$(printf '%s' "$1" | busybox tr 'A-Z' 'a-z')" = "$(printf '%s' "$2" | busybox tr 'A-Z' 'a-z')" ]; }

# wu_pages FUNCTION: calls it with ID LABEL GROUP r|rw for every page that can be offered and is on this router, in the order of the table
wu_pages() {
    local i l g m rest
    [ -f "$WU_TABLE" ] || return 0
    while IFS='|' read -r i l g m rest || [ -n "$i" ]; do
        case "$i" in @*) i=${i#@} ;; *) continue ;; esac
        case "$i" in ''|*[!A-Za-z0-9_-]*) continue ;; esac
        case "$l$g" in *[\"\\]*) continue ;; esac
        case "$m" in r|rw) ;; *) continue ;; esac
        [ -f "$WU_WWW/$i.html" ] && "$1" "$i" "$l" "$g" "$m"
    done < "$WU_TABLE"
    return 0
}

# wu_level ID MAX: r, w or nothing, into WU_L. Never more than the table allows today, whatever was saved once
wu_level() {
    case " $WU_PERM " in
        *" $1:w "*) WU_L=w; [ "$2" = rw ] || WU_L=r ;;
        *" $1:r "*) WU_L=r ;;
        *) WU_L="" ;;
    esac
}

# wu_first: the page after the login, into WU_FIRST
_wu_first() { [ -z "$WU_FIRST" ] || return 0; wu_level "$1" "$4"; [ -z "$WU_L" ] || WU_FIRST=$1; }
wu_first() { WU_FIRST=""; wu_pages _wu_first; }

# wu_alive FOLDER ID: a session that is not older than 10 minutes? Then its time starts again
wu_alive() {
    local f="$1/$2" t
    case "$2" in ''|*[!0-9a-fA-F]*) return 1 ;; esac
    [ -f "$f" ] || return 1
    [ "$1" != "$WU_DIR" ] || case "$2" in "$WU_GEN"*) ;; *) rm -f "$f"; return 1 ;; esac
    LAST=""; { read -r LAST < "$f"; } 2>/dev/null
    NOW=$(date +%s)
    case "$LAST" in *[!0-9]*) LAST=0 ;; '') LAST=$NOW ;; esac      # empty: another request is writing it right now
    [ "$LAST" -lt 1000000000 ] && [ -f /lmepisowifi/www2/sh/session_clock.sh ] && . /lmepisowifi/www2/sh/session_clock.sh
    if [ $((NOW - LAST)) -gt 600 ]; then rm -f "$f"; return 1; fi
    t=$(mktemp "$1/.tmp.XXXXXX" 2>/dev/null) || return 0
    if echo "$NOW" > "$t"; then busybox mv "$t" "$f"; else rm -f "$t"; fi 2>/dev/null
    return 0
}
