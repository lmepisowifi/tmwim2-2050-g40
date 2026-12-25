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
# vendor_user.sh - closes the vendor's second account (USER_NAME / USER_PASSWORD in the mib, from the factory a known name and password)
#   vendor_user.sh boot    from sh/startup.sh, at every start
#   vendor_user.sh save    from webuser.cgi, when the regular user is saved
# That account is not only a login on port 80: the vendor writes it into /var/passwd with a shell, so it opens FTP and the console too (and on
# the M2 with the rights of root). Whoever has a shell or FTP reads every setting, so it is closed whether the regular user is on or not.
#   1. USER_PASSWORD becomes 29 random characters that nobody has seen. Every later rewrite of /var/passwd by the vendor uses that.
#   2. The account's line in /var/passwd is closed at once, for the file that the vendor wrote with the old password.
# The flash is written only when the password there was not a random one yet, so once: at the other starts the new one stays in RAM.
# Nothing is touched when the account has no name, or the same name as the admin's: both share one line, and port 80 asks for this password first.
[ -f /lmepisowifi/www2/sh/syslog.sh ] && . /lmepisowifi/www2/sh/syslog.sh || log_to() { :; }
BB=busybox
P=/var/passwd
OLD=/var/.passwd.old
NEW=/var/.passwd.new
LOCK=/tmp/vendor_user.lock
LEN=29                # the mib keeps 30 bytes with the end mark
# A hash that no password has. Not a plain "*": the login program of the PGN6401V crashes on it, this one is answered like a wrong password.
SHUT='$1$$*'
NL='
'
umask 077

val() { mib get "$1" 2>/dev/null | pick "$1"; }
pick() { $BB sed -n "s/^$1[[:space:]]*=//p" | $BB head -n 1 | $BB tr -d '\r\n' | $BB sed 's/^[[:space:]]*//;s/[[:space:]]*$//'; }

# The two names into U and A; 1 when the mib does not answer. An account without a name gives "USER_NAME=", no answer gives nothing: taken
# for "no such account", the known password would stay until the next start.
names() {
    A=$(val SUSER_NAME); U=$(mib get USER_NAME 2>/dev/null)
    case "$U" in *USER_NAME*=*) U=$(printf '%s\n' "$U" | pick USER_NAME) ;; *) A=""; U="" ;; esac
    [ -n "$A" ]
}

take() {
    local i=0 p
    while ! mkdir "$LOCK" 2>/dev/null; do
        i=$((i + 1))
        if [ $((i % 5)) -eq 0 ]; then
            p=$(cat "$LOCK/pid" 2>/dev/null)
            { [ -n "$p" ] && kill -0 "$p" 2>/dev/null; } || { rm -f "$LOCK/pid"; rmdir "$LOCK" 2>/dev/null; }
        fi
        [ "$i" -le 60 ] || return 1
        $BB sleep 1
    done
    echo $$ > "$LOCK/pid"
}
free() { rm -f "$LOCK/pid"; rmdir "$LOCK" 2>/dev/null; }

# COMMIT=1: the old value was one that somebody can know, so the flash has to be written
COMMIT=0
scramble() {
    local n o
    n=$($BB head -c 512 /dev/urandom 2>/dev/null | $BB tr -cd 'A-Za-z0-9' | $BB head -c $LEN)
    [ "${#n}" -eq $LEN ] || return 1
    o=$(val USER_PASSWORD)
    case "$o" in *[!A-Za-z0-9]*) o="" ;; esac
    # Before the check: when only the check gets no answer, the next try finds a random password here and would not write the flash
    [ "${#o}" -eq $LEN ] || COMMIT=1
    mib set USER_PASSWORD "$n" >/dev/null 2>&1
    [ "$(val USER_PASSWORD)" = "$n" ] || return 1
}

# close_lines FILE: its text into ALL, the same with the account closed into TEXT, OPEN=1 when that is a difference. Everything in the shell
# itself, because this runs every few seconds after a start. 1 = half a file: the vendor empties it first and writes it a moment later.
# LAX=1: a last line without its end is taken as a whole one, for a file that stays like that.
LAX=0
close_lines() {
    local l r n adm=0; ALL=""; TEXT=""; OPEN=0; l=""
    while IFS= read -r l || { [ "$LAX" = 1 ] && [ -n "$l" ]; }; do
        ALL="$ALL$l$NL"
        case "$l" in
            "$A:"*) adm=1 ;;
            "$U:x:"*) ;;                       # one of the system's own, which has no password
            "$U:"*)
                r=${l#"$U:"}; r=${r#*:}
                case "$r" in *:*:*:*:*) ;; *) return 1 ;; esac
                n="$U:$SHUT:${r%:*}:/dev/null"
                [ "$n" = "$l" ] || { OPEN=1; l=$n; } ;;
        esac
        TEXT="$TEXT$l$NL"
    done < "$1"
    [ -z "$l" ] && [ "$adm" = 1 ]
}

# shut_passwd: 0 = the account is closed or not in there. The admin's line has to survive everything, so the new file is written beside the old
# one, read back and put in its place in one step. The vendor could open the old file just before that and write into it just after: it would
# be lost, with a new password of the admin in it. So the old file is kept under a second name for a second and looked at again.
shut_passwd() {
    local n=0 i was want; LAX=0
    [ -n "$U" ] && [ "$U" != "$A" ] || return 0
    case "$U$A" in *:*) return 1 ;; esac
    while [ "$n" -lt 5 ]; do
        n=$((n + 1)); [ "$n" -lt 4 ] || LAX=1
        [ -f "$P" ] && [ ! -L "$P" ] || return 1
        close_lines "$P" || { $BB sleep 1; continue; }
        [ "$OPEN" = 1 ] || return 0
        was=$ALL; want=$TEXT
        rm -f "$OLD" "$NEW"
        $BB ln "$P" "$OLD" && $BB cp -p "$P" "$NEW" || break
        printf '%s' "$want" > "$NEW"
        close_lines "$NEW" && [ "$ALL" = "$want" ] || break
        close_lines "$P" && [ "$ALL" = "$was" ] && [ "$P" -ef "$OLD" ] || continue
        $BB mv -f "$NEW" "$P" || break
        $BB sleep 1; i=0
        until close_lines "$OLD"; do
            i=$((i + 1)); [ "$i" -lt 15 ] || { rm -f "$OLD"; return 0; }      # left empty: ours is the complete one
            $BB sleep 1
        done
        [ "$ALL" != "$was" ] || { rm -f "$OLD"; return 0; }
        $BB mv -f "$OLD" "$P" || break         # the vendor's newest text counts; close the account in that one
    done
    rm -f "$OLD" "$NEW"
    return 1
}

# once: the names again, because the admin can have changed them since
work() {
    take || return 1
    names; R=$?
    if [ "$R" = 0 ]; then
        [ -z "$U" ] || [ "$U" = "$A" ] || { [ "$1" != scramble ] || scramble || BADRND=1; }
        shut_passwd; R=$?
    fi
    free
    return $R
}
# look: is there anything to do? No process is started for this
look() { LAX=0; [ -f "$P" ] && close_lines "$P" && [ "$OPEN" = 0 ]; }

BADRND=0
case "$1" in
    save)
        work scramble; R=$?
        [ "$COMMIT" = 0 ] || mib commit >/dev/null 2>&1
        ;;
    boot)
        # The password first: the vendor's start-up may still be about to write /var/passwd, and then it writes this one
        # Without a limit: giving up would leave the account open until the next start, and nobody would know
        # An empty A is no answer, also when it had answered before. Only a random password that cannot be had is given up, after 10 tries
        I=0; W=0
        while :; do
            BADRND=0; A=""; work scramble; R=$?
            if [ -n "$A" ]; then
                I=$((I + 1)); [ "$BADRND" = 1 ] && [ "$I" -lt 10 ] || break
            else
                W=$((W + 1)); [ "$W" -ne 30 ] || log_to login warning "the router's settings do not answer yet, so the vendor's second account is still open"
            fi
            if [ "$W" -lt 30 ]; then $BB sleep 2; else $BB sleep 10; fi
        done
        [ -z "$U" ] || [ "$U" != "$A" ] || log_to login warning "the vendor's second account has the same name as the admin, so it cannot be closed: give the admin another name (System > Accounts)"
        [ -n "$U" ] && [ "$U" != "$A" ] || exit 0
        # It can also have read the old password already and write the file later. Watched until it is gone, and for two minutes more
        # (on the M2 another program writes the file for it).
        I=0; while [ "$I" -lt 150 ] && $BB pidof startup >/dev/null 2>&1; do
            I=$((I + 1)); $BB sleep 2; look || { work; R=$?; }
        done
        # Not earlier: the start-up commits too, and a start is when the power is weakest
        [ "$COMMIT" = 0 ] || mib commit >/dev/null 2>&1
        for S in 2 3 5 5 5 10 10 20 30 30; do
            $BB sleep "$S"; look || { work; R=$?; }
        done
        ;;
    *) echo "usage: $0 boot|save"; exit 2 ;;
esac
[ "$BADRND" = 0 ] || log_to login warning "the vendor's second account could not get a random password; it is closed in $P until the vendor writes that file again"
[ "$R" = 0 ] || log_to login warning "the vendor's second account could not be closed in $P"
exit "$R"
