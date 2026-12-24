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


SESSION_TIMEOUT=600

BROWSER_SESSION=$(echo "$HTTP_COOKIE" | busybox sed -n 's/.*session=\([^;]*\).*/\1/p' | busybox tr -d '\r\n')

printf "Content-Type: text/plain\r\n\r\n"

if [ -z "$BROWSER_SESSION" ]; then
    printf "anonymous"
    exit 0
fi

# Sanitize: session IDs are sha256 hex. Strip anything else to block
# path traversal (e.g. Cookie: session=../../config/foo) into rm/mv/cat.
BROWSER_SESSION=$(printf '%s' "$BROWSER_SESSION" | busybox tr -cd 'a-fA-F0-9')
SESSION_FILE="/tmp/sessions/$BROWSER_SESSION"

if [ ! -f "$SESSION_FILE" ]; then
    # A regular user? Another word than for the admin: whoever asks here compares with "authenticated"
    if [ -f "/tmp/sessions_user/$BROWSER_SESSION" ] && [ -f /lmepisowifi/www2/sh/webuser_lib.sh ]; then
        . /lmepisowifi/www2/sh/webuser_lib.sh
        wu_read
        [ "$WU_ON" = 1 ] && wu_alive "$WU_DIR" "$BROWSER_SESSION" && { printf "user"; exit 0; }
    fi
    printf "anonymous"
    exit 0
fi

LAST=$(cat "$SESSION_FILE" 2>/dev/null | busybox tr -d '\r\n')
NOW=$(date +%s)

# Empty file: another request is writing it right now, so the session is in use
[ -z "$LAST" ] && LAST=$NOW
[ "${LAST:-0}" -lt 1000000000 ] 2>/dev/null && [ -f /lmepisowifi/www2/sh/session_clock.sh ] && . /lmepisowifi/www2/sh/session_clock.sh

if [ $((NOW - LAST)) -le $SESSION_TIMEOUT ]; then
    # Atomic write — mv is a single rename() syscall, no truncation window
    TMPF=$(mktemp /tmp/sessions/.tmp.XXXXXX)
    echo "$NOW" > "$TMPF"
    mv "$TMPF" "$SESSION_FILE"
    printf "authenticated"
else
    rm -f "$SESSION_FILE"
    printf "anonymous"
fi