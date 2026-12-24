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


. /lmepisowifi/www2/sh/auth_lockout.sh --lib

# 0. Global lockout gate — checked first, before even reading the POST body.
#    Blocks EVERYONE (not just whichever client tripped it) until the
#    lockout expires, regardless of what credentials this request carries.
_LOCK_RES=$(lockout_status)
case "$_LOCK_RES" in
    locked*)
        _LOCK_SECS=$(printf '%s' "$_LOCK_RES" | busybox cut -d' ' -f2)
        printf "Status: 302 Found\r\n"
        printf "Location: /login.html?locked=1&secs=%s\r\n\r\n" "$_LOCK_SECS"
        exit 0
        ;;
esac

# A bare GET (no submitted credentials) isn't a login attempt — don't let it
# consume a slot in the failure counter, or anyone could grief-lock the
# admin by just repeatedly loading this URL.
if [ "$REQUEST_METHOD" != "POST" ]; then
    printf "Status: 302 Found\r\n"
    printf "Location: /login.html\r\n\r\n"
    exit 0
fi

# 1. Read POST data
# Clamp body size: reject non-numeric and cap to 64KB to stop a
# malicious Content-Length from forcing a huge/slow byte-by-byte read (DoS).
__CL="${CONTENT_LENGTH:-0}"; case "$__CL" in *[!0-9]*|"") __CL=0 ;; esac
[ "$__CL" -gt 65536 ] && __CL=65536
POST_DATA=$(busybox dd bs=1 count="$__CL" 2>/dev/null)

# 2. Extract and decode submitted credentials
FORM_USER=$(echo "$POST_DATA" | busybox sed -n 's/.*username=\([^&]*\).*/\1/p')
FORM_PASS=$(echo "$POST_DATA" | busybox sed -n 's/.*password=\([^&]*\).*/\1/p')
# trimmed like the stored values below, so a space at the end (phone keyboards add one) cannot make the two differ
FORM_USER=$(busybox httpd -d "$FORM_USER" | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
FORM_PASS=$(busybox httpd -d "$FORM_PASS" | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')

# 2b. One password at a time. A hundred sent at the same moment were all compared before the first one was counted, so "5 attempts" was no limit.
_LL=/tmp/login.lock; _LI=0
while ! mkdir "$_LL" 2>/dev/null; do
    _LI=$((_LI + 1))
    if [ $((_LI % 10)) -eq 0 ]; then
        _LP=$(cat "$_LL/pid" 2>/dev/null)
        { [ -n "$_LP" ] && kill -0 "$_LP" 2>/dev/null; } || { rm -f "$_LL/pid"; rmdir "$_LL" 2>/dev/null; }
    fi
    if [ "$_LI" -gt 150 ]; then
        printf "Status: 302 Found\r\nLocation: /login.html?error=1\r\n\r\n"; exit 0
    fi
    busybox sleep 0.1 2>/dev/null || sleep 1
done
echo $$ > "$_LL/pid"
trap 'rm -f "$_LL/pid"; rmdir "$_LL" 2>/dev/null' EXIT
_LOCK_RES=$(lockout_status)
case "$_LOCK_RES" in
    locked*)
        printf "Status: 302 Found\r\nLocation: /login.html?locked=1&secs=%s\r\n\r\n" "${_LOCK_RES#* }"; exit 0 ;;
esac

# 3. Get real credentials from MIB
REAL_USER=$(mib get SUSER_NAME | grep "^SUSER_NAME[[:space:]]*=" | busybox cut -d'=' -f2- | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
REAL_PASS=$(mib get SUSER_PASSWORD | grep "^SUSER_PASSWORD[[:space:]]*=" | busybox cut -d'=' -f2- | busybox tr -d '\r\n' | busybox sed 's/^[[:space:]]*//;s/[[:space:]]*$//')

# 4. Validate credentials: the admin's first, then the regular user's (System > Accounts) when there is one
ROLE=""
# (an empty REAL_PASS: the settings did not answer, and an empty password would fit)
if [ -n "$FORM_USER" ] && [ -n "$REAL_PASS" ] && [ "$FORM_USER" = "$REAL_USER" ] && [ "$FORM_PASS" = "$REAL_PASS" ]; then
    ROLE=admin; SESSION_DIR=/tmp/sessions; START_PAGE=index
elif [ -f /lmepisowifi/www2/sh/webuser_lib.sh ]; then
    . /lmepisowifi/www2/sh/webuser_lib.sh
    wu_read
    if [ "$WU_ON" = 1 ] && wu_check "$FORM_USER" "$FORM_PASS"; then
        ROLE=user; SESSION_DIR=$WU_DIR; wu_first; START_PAGE=${WU_FIRST:-index}
    fi
fi

if [ -n "$ROLE" ]; then

    # Correct password — clear the global failure/lockout cycle immediately,
    # server-side, right here. This (not a client-side reload of login.html,
    # which never happens on success) is what keeps the next wrong password
    # from anyone starting from a stale count.
    # Only the admin's password does that. A regular user could otherwise try four passwords of the admin, log in with the own
    # one to get the count back to zero, and go on like that for ever.
    WHO="login"
    if [ "$ROLE" = admin ]; then lockout_reset; else WHO="login of the regular user"; fi
    [ -f /lmepisowifi/www2/sh/syslog.sh ] && . /lmepisowifi/www2/sh/syslog.sh && log_to login notice "$WHO from ${REMOTE_ADDR:-?}"

    # Generate the session ID from 256 bits of kernel randomness. It used to be
    # sha256(date + $RANDOM + username): $RANDOM is only 15 bits, and the date
    # (to the second) and username are both guessable, so a hotspot customer
    # who can reach this port could enumerate valid session IDs offline-ish
    # via check_auth.cgi. Fail CLOSED if /dev/urandom can't deliver exactly
    # 32 bytes -- hashing an empty read would yield one constant, publicly
    # known "session ID" for every login.
    SESSION_ID=$(busybox dd if=/dev/urandom bs=32 count=1 2>/dev/null \
        | busybox od -An -v -tx1 | busybox tr -d ' \n')
    case "$SESSION_ID" in
        *[!0-9a-f]*|"") SESSION_ID="" ;;
    esac
    if [ "${#SESSION_ID}" -ne 64 ]; then
        printf "Status: 302 Found\r\n"
        printf "Location: /login.html?error=1\r\n\r\n"
        exit 0
    fi

    # A regular user's starts with GEN of the settings (webuser_lib.sh). 16 of the 64 characters, the others stay random
    [ "$ROLE" = admin ] || [ "${#WU_GEN}" -ne 16 ] || SESSION_ID=$WU_GEN${SESSION_ID#????????????????}

    # Ensure session directory exists and write timestamp for this session
    mkdir -p "$SESSION_DIR"
    [ "$ROLE" = admin ] || chmod 700 "$SESSION_DIR"
    date +%s > "$SESSION_DIR/$SESSION_ID"

    # The session this browser had until now ends, the admin's as well as a regular user's: its cookie is replaced below, and nobody would
    # log it out any more
    OLD_SESSION=$(echo "$HTTP_COOKIE" | busybox sed -n 's/.*session=\([^;]*\).*/\1/p' | busybox tr -cd 'a-fA-F0-9')
    [ -n "$OLD_SESSION" ] && rm -f "/tmp/sessions/$OLD_SESSION" "/tmp/sessions_user/$OLD_SESSION"

    # Sweep expired sessions (older than 600s) to keep /tmp clean
    NOW=$(date +%s)
    for f in /tmp/sessions/* /tmp/sessions_user/*; do
        [ -f "$f" ] || continue
        LAST=$(cat "$f" 2>/dev/null | busybox tr -d '\r\n')
        [ -z "$LAST" ] && rm -f "$f" && continue
        [ "${LAST:-0}" -lt 1000000000 ] 2>/dev/null && [ -f /lmepisowifi/www2/sh/session_clock.sh ] && . /lmepisowifi/www2/sh/session_clock.sh
        [ $((NOW - LAST)) -gt 600 ] && rm -f "$f"
    done

    printf "Status: 302 Found\r\n"
    printf "Set-Cookie: session=%s; Path=/; HttpOnly; SameSite=Strict\r\n" "$SESSION_ID"
    # a hint for js/nav.js, so that its menu asks the right questions at once; the session says who it really is
    if [ "$ROLE" = user ]; then printf "Set-Cookie: lme_role=user; Path=/; SameSite=Strict\r\n"
    else printf "Set-Cookie: lme_role=; Path=/; Max-Age=0; SameSite=Strict\r\n"; fi
    printf "Location: /%s.html\r\n\r\n" "$START_PAGE"
else
    _FAIL_RES=$(lockout_register_failure)
    [ -f /lmepisowifi/www2/sh/syslog.sh ] && . /lmepisowifi/www2/sh/syslog.sh && log_to login warning "wrong user name or password from ${REMOTE_ADDR:-?}, answer: ${_FAIL_RES%% *}"
    case "$_FAIL_RES" in
        locked*)
            _FAIL_SECS=$(printf '%s' "$_FAIL_RES" | busybox cut -d' ' -f2)
            printf "Status: 302 Found\r\n"
            printf "Location: /login.html?locked=1&secs=%s\r\n\r\n" "$_FAIL_SECS"
            ;;
        ok*)
            _REMAINING=$(printf '%s' "$_FAIL_RES" | busybox cut -d' ' -f2)
            printf "Status: 302 Found\r\n"
            printf "Location: /login.html?error=1&remaining=%s\r\n\r\n" "$_REMAINING"
            ;;
    esac
fi