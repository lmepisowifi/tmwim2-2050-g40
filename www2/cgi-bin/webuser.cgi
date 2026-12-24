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
# webuser.cgi - the regular user: a second name and password for these pages that sees and changes only what the admin picked
#   GET  action=me     who is asking: {"role":"admin"}, {"role":"user","name":..,"pages":{..},..} or {"role":""}. No login needed.
#   GET  action=cfg    the settings for System > Accounts (admin)
#   POST action=save   on=0|1 name= password= (empty = keep the old one) perm=page:w,page:r (admin)
# The vendor's own second account is something else: it opens FTP and a shell, so it is always closed (sh/vendor_user.sh).
. /lmepisowifi/www2/sh/webuser_lib.sh || exit 1
BB=busybox
umask 077

json() { printf 'Content-Type: application/json\r\nCache-Control: no-store\r\n\r\n%s' "$1"; exit 0; }
no() { json "{\"ok\":false,\"error\":\"$1\"}"; }
qs() { case "&$QUERY_STRING&" in *"&action=$1&"*) return 0 ;; esac; return 1; }

ID=""; case "$HTTP_COOKIE" in *session=*) ID=${HTTP_COOKIE##*session=}; ID=${ID%%;*} ;; esac
ADMIN=0; wu_alive /tmp/sessions "$ID" && ADMIN=1

if qs me; then
    [ "$ADMIN" = 1 ] && json '{"role":"admin"}'
    wu_read
    [ "$WU_ON" = 1 ] && wu_alive "$WU_DIR" "$ID" || json '{"role":""}'
    LIST=""
    add() { wu_level "$1" "$4"; [ -z "$WU_L" ] || LIST="$LIST${LIST:+,}\"$1\":\"$WU_L\""; }
    wu_pages add
    # The same questions as hotspot.cgi (is it running?) and module_ctl.sh (is it installed?) ask, without starting either of them
    RUN=false; P=""; { read -r P < /tmp/hotspot_watchdog.pid; } 2>/dev/null
    case "$P" in ''|*[!0-9]*) ;; *) kill -0 "$P" 2>/dev/null && RUN=true ;; esac
    H=true; S=""; { read -r S < /lmepisowifi/modules/hotspot.state; } 2>/dev/null; [ "$S" = uninstalled ] && H=false
    T=false; S=""; { read -r S < /lmepisowifi/modules/tailscale.state; } 2>/dev/null; [ "$S" = installed ] && T=true
    json "{\"role\":\"user\",\"name\":\"$WU_NAME\",\"pages\":{$LIST},\"hotspot\":$RUN,\"modules\":{\"hotspot\":$H,\"tailscale\":$T}}"
fi

[ "$ADMIN" = 1 ] || { printf 'Status: 403 Forbidden\r\n'; no login; }

if qs cfg; then
    wu_read; ON=false; [ "$WU_ON" = 1 ] && ON=true
    PW=false; [ -n "$WU_HASH" ] && PW=true
    LIST=""
    add() { wu_level "$1" "$4"; LIST="$LIST${LIST:+,}{\"id\":\"$1\",\"label\":\"$2\",\"group\":\"$3\",\"max\":\"$4\",\"level\":\"$WU_L\"}"; }
    wu_pages add
    json "{\"ok\":true,\"on\":$ON,\"name\":\"$WU_NAME\",\"has_password\":$PW,\"pages\":[$LIST]}"
fi

qs save && [ "$REQUEST_METHOD" = POST ] || no "Bad request"
CL="${CONTENT_LENGTH:-0}"; case "$CL" in ''|*[!0-9]*|??????*) CL=0 ;; esac
[ "$CL" -gt 0 ] && [ "$CL" -le 8192 ] || no "Bad request"
POST_DATA=$($BB head -c "$CL")
case "$POST_DATA" in *%00*) no "Bad request" ;; esac

# field NAME: its decoded value into V. Not with "httpd -d": that would show the password in the list of processes. The dot keeps line ends
# at the end of the value, which the shell drops otherwise.
field() {
    V="&$POST_DATA&"
    case "$V" in *"&$1="*) V=${V#*"&$1="}; V=${V%%&*} ;; *) V=""; return ;; esac
    V=$(printf '%s\n' "$V" | $BB sed 's/\\/\\\\/g;s/+/ /g;s/%\([0-9A-Fa-f][0-9A-Fa-f]\)/\\x\1/g')
    V=$(printf '%b.' "$V"); V=${V%.}
}
field on; ON=$V
field name; NAME=$V
field password; PASS=$V
field perm; WANT=$V

case "$ON" in 0|1) ;; *) no "Bad request" ;; esac
# A name can be missing only while the user is off
[ "$ON$NAME" = 0 ] || wu_name_ok "$NAME" || no "The username must have 1 to 29 letters, numbers, dots, dashes or underscores."
if [ -n "$PASS" ]; then
    N=$(printf '%s' "$PASS" | $BB wc -c); N=$((N))
    [ "$N" -ge 4 ] && [ "$N" -le 29 ] || no "The password must have 4 to 29 characters."
    [ $(($(printf '%s' "$PASS" | $BB tr -d '\001-\040\177' | $BB wc -c))) -eq "$N" ] || no "Spaces are not allowed in the password."
fi

# Every page that was asked for has to be in the table, once, and not with more than the table allows. What is saved is built from the table.
ASKED=0; FOUND=0; PERM=""; OVER=""
case ",$WANT," in *[!A-Za-z0-9_:,-]*) no "Bad request" ;; ,,) ;; *,,*) ASKED=1 ;; esac
REST=$WANT
while [ -n "$REST" ]; do
    ASKED=$((ASKED + 1)); case "$REST" in *,*) REST=${REST#*,} ;; *) REST="" ;; esac
done
pick() {
    case ",$WANT," in
        *",$1:w,"*) [ "$4" = rw ] || OVER=$2; PERM="$PERM${PERM:+ }$1:w"; FOUND=$((FOUND + 1)) ;;
        *",$1:r,"*) PERM="$PERM${PERM:+ }$1:r"; FOUND=$((FOUND + 1)) ;;
    esac
}
wu_pages pick
[ "$ASKED" = "$FOUND" ] || no "The list of pages is not valid. Reload this page and try again."
[ -z "$OVER" ] || no "$OVER can only be viewed."
[ "$ON" = 0 ] || [ -n "$PERM" ] || no "Pick at least one page."

if [ "$ON" = 1 ]; then
    A=$(mib get SUSER_NAME 2>/dev/null | $BB sed -n 's/^SUSER_NAME[[:space:]]*=//p' | $BB head -n 1 | $BB tr -d '\r\n' | $BB sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    [ -n "$A" ] || no "The router is busy. Try again."
    wu_same "$A" "$NAME" && no "This is the admin's username. Choose another one."
fi
HASH=""
if [ -n "$PASS" ]; then
    SALT=$($BB head -c 512 /dev/urandom 2>/dev/null | $BB tr -cd 'A-Za-z0-9./' | $BB head -c 16)
    [ "${#SALT}" -eq 16 ] && HASH=$(wu_crypt "$PASS" "$SALT")
    wu_hash_ok "$HASH" || no "This router could not encrypt the password. Nothing was changed."
fi

# The lock of the login page: a login with the old password that is being checked right now would get its session after we removed them all
L=/tmp/login.lock; I=0
while ! mkdir "$L" 2>/dev/null; do
    I=$((I + 1))
    if [ $((I % 10)) -eq 0 ]; then
        LP=$(cat "$L/pid" 2>/dev/null)
        { [ -n "$LP" ] && kill -0 "$LP" 2>/dev/null; } || { rm -f "$L/pid"; rmdir "$L" 2>/dev/null; }
    fi
    [ "$I" -le 100 ] || no "The router is busy. Try again."
    $BB sleep 0.1 2>/dev/null || sleep 1
done
echo $$ > "$L/pid"
trap 'rm -f "$L/pid"; rmdir "$L" 2>/dev/null' EXIT

wu_read
[ -n "$HASH" ] || HASH=$WU_HASH
[ "$ON" = 0 ] || [ -n "$HASH" ] || no "Set a password for this user."

# 64 random bits in front of every session ID from now on (auth.cgi); the other 192 of an ID stay its own
GEN=$($BB head -c 8 /dev/urandom 2>/dev/null | $BB od -An -v -tx1 | $BB tr -d ' \n')
case "$GEN" in *[!0-9a-f]*) GEN="" ;; esac
[ "${#GEN}" -eq 16 ] || no "The router is busy. Try again."

# Written beside the file, read back, and only then put in its place: a full storage or a power cut leaves the old settings
T=$WU_CONF.new.$$
printf 'ENABLED=%s\nNAME=%s\nHASH=%s\nGEN=%s\nPERM=%s\n' "$ON" "$NAME" "$HASH" "$GEN" "$PERM" > "$T" 2>/dev/null
chmod 600 "$T" 2>/dev/null
if [ "$(cat "$T" 2>/dev/null)" != "ENABLED=$ON
NAME=$NAME
HASH=$HASH
GEN=$GEN
PERM=$PERM" ] || ! { $BB sync; $BB mv -f "$T" "$WU_CONF"; }; then
    rm -f "$T"
    no "The router could not save this. Its storage may be full. Nothing was changed."
fi
$BB sync

# Everybody out: the new GEN has ended their sessions. A request that was already past its check writes its file once more, so the same
# names are cleaned up again a little later (only those names: whoever logs in now stays)
cd "$WU_DIR" 2>/dev/null && {
    set -- *
    rm -f ./* ./.tmp.*
    [ "$1" = '*' ] || ( $BB sleep 2; rm -f "$@"; $BB sleep 8; rm -f "$@" ) </dev/null >/dev/null 2>&1 &
}
# </dev/null and the rest: the web server waits for whoever still has the reply open
sh /lmepisowifi/www2/sh/vendor_user.sh save </dev/null >/dev/null 2>&1 &
S=off; [ "$ON" = 1 ] && S=on
[ -f /lmepisowifi/www2/sh/syslog.sh ] && ( . /lmepisowifi/www2/sh/syslog.sh; log_to login notice "regular user saved ($S) from ${REMOTE_ADDR:-?}" )
json '{"ok":true}'
