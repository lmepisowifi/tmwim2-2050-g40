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
# pwreset.cgi - "Forgot password?": a new password for whoever stands in front of the router
# The router blinks a code with its lights (sh/ledcode.sh) and the browser that asked has to send it back. The code itself never goes over the network.
#   GET  action=info                     may this browser use it? (no login)
#   POST action=start                    new code, answers a token for this browser
#   POST action=check  token= code=      3 tries for a code
#   POST action=set    token= password=  after the right code
#   POST action=cancel token=
#   GET  action=cfg / POST action=cfg_set on=0|1     the switch in System > Accounts (login needed)
# Only from the home network (br0): a hotspot customer, the WAN side and Tailscale are refused, whatever they know.
# State: $D/s = "token code address end tries stage", times are the router's uptime. All of it is in RAM: a restart ends a request.
D=/tmp/pwreset
OFF=/lmepisowifi/.pwreset_off
SH=/lmepisowifi/www2/sh
VALID=300          # seconds for the code, and again for the new password
TRIES=3            # per code
FAIL_DAY=9         # wrong codes a day, then it is closed
START_HOUR=5       # codes an hour

BB=busybox
json() { printf 'Content-Type: application/json\r\nCache-Control: no-store\r\n\r\n%s' "$1"; exit 0; }
no() { json "{\"ok\":false,\"error\":\"$1\"}"; }
qs() { case "&$QUERY_STRING&" in *"&action=$1&"*) return 0 ;; esac; return 1; }
field() { printf '%s' "$POST_DATA" | $BB tr '&' '\n' | $BB sed -n "s/^$1=//p" | $BB head -n 1; }
read -r NOW _ < /proc/uptime; NOW=${NOW%%.*}
umask 077

ADDR=$(printf '%s' "$REMOTE_ADDR" | $BB sed 's/^\[*::ffff://;s/\].*//')
case "$ADDR" in ''|*[!0-9.]*) ADDR="" ;; esac
is_home() { [ -n "$ADDR" ] && $BB awk -v a="$ADDR" '$1 == a && $6 == "br0" && $3 != "0x0" { f = 1 } END { exit !f }' /proc/net/arp; }
POWER=false; [ -e /sys/class/leds/power/brightness ] && POWER=true
has_lights() { [ -e /proc/wlan0/led ] || [ -e /proc/wlan1/led ] || [ "$POWER" = true ]; }

if qs info; then
    U=false; [ ! -f "$OFF" ] && has_lights && is_home && U=true
    json "{\"ok\":true,\"usable\":$U,\"power\":$POWER}"
fi

if qs cfg || qs cfg_set; then
    [ "$(sh /lmepisowifi/www2/cgi-bin/check_auth.cgi 2>/dev/null | $BB tail -n 1)" = authenticated ] || { printf 'Status: 403 Forbidden\r\n'; no login; }
    if qs cfg_set; then
        [ "$REQUEST_METHOD" = POST ] || no "Bad request"
        POST_DATA=$($BB head -c 64)
        case "$(field on)" in
            1) rm -f "$OFF" ;;
            0) : > "$OFF"; rm -rf /tmp/pwreset ;;
            *) no "Bad request" ;;
        esac
        busybox sync 2>/dev/null
    fi
    ON=true; [ -f "$OFF" ] && ON=false
    H=false; has_lights && H=true
    json "{\"ok\":true,\"on\":$ON,\"lights\":$H}"
fi

[ "$REQUEST_METHOD" = POST ] || no "Bad request"
# Another website open in the same browser cannot send this type without asking first, and is not allowed to
case "$CONTENT_TYPE" in application/json*) ;; *) no "Bad request" ;; esac
[ ! -f "$OFF" ] || no "This is switched off on this router."
is_home || no "This works only from your home network, not from the hotspot."
has_lights || no "This router has no light that can show a code."
CL="${CONTENT_LENGTH:-0}"; case "$CL" in ''|*[!0-9]*|?????*) CL=0 ;; esac
[ "$CL" -le 1024 ] || no "Bad request"
POST_DATA=$($BB head -c "$CL")

# One request at a time, or a hundred guesses sent together are all compared before the first one is counted
L=/tmp/pwreset.lock; I=0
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

T=""; CODE=""; WHO=""; END=0; LEFT=0; STAGE=""
{ read -r T CODE WHO END LEFT STAGE < "$D/s"; } 2>/dev/null
[ -n "$STAGE" ] && [ "$NOW" -lt "$END" ] || { T=""; STAGE=""; }
save() { echo "$T $CODE $WHO $END $LEFT $STAGE" > "$D/s.new" && mv "$D/s.new" "$D/s"; }
dark() {   # the lights back to normal
    rm -f "$D/blink"
    local p=""; { read -r p < "$D/pid"; } 2>/dev/null; rm -f "$D/pid"
    [ -n "$p" ] && $BB grep -q ledcode "/proc/$p/cmdline" 2>/dev/null && kill "$p" 2>/dev/null
    sh "$SH/ledcode.sh" normal
}
over() { dark; rm -f "$D/s" "$D/s.new"; }
# count FILE SECONDS [add]: how often in this period
count() {
    local n=0 s=0; { read -r n s < "$1"; } 2>/dev/null
    case "$n$s" in ''|*[!0-9]*) n=0; s=$NOW ;; esac
    [ $((NOW - s)) -lt "$2" ] || { n=0; s=$NOW; }
    [ "$n" -gt 0 ] || s=$NOW
    [ -z "$3" ] || { n=$((n + 1)); echo "$n $s" > "$1"; }
    echo "$n"
}
say() {   # LEVEL TEXT: system log, and the alerts when they are on
    [ -f "$SH/syslog.sh" ] && ( . "$SH/syslog.sh"; log_to login "$1" "$2" )
    [ -f "$SH/notify.sh" ] && ( sh "$SH/notify.sh" "$2" >/dev/null 2>&1 </dev/null & )
}
mine() { [ -n "$T" ] && [ "$(field token)" = "$T" ]; }

if qs start; then
    [ "$(count /tmp/pwreset.fail 86400)" -lt $FAIL_DAY ] || no "Too many wrong codes. Restart the router, or try again tomorrow."
    [ -z "$T" ] || [ "$WHO" = "$ADDR" ] || no "Another device is resetting the password right now. Try again in $(((END - NOW) / 60 + 1)) min."
    [ "$(count /tmp/pwreset.starts 3600)" -lt $START_HOUR ] || no "Too many codes in one hour. Try again later, or restart the router."
    mkdir -p "$D"
    T=$($BB head -c 24 /dev/urandom | $BB od -An -v -tx1 | $BB tr -d ' \n')
    CODE=$($BB head -c 64 /dev/urandom | $BB od -An -v -tu1 | $BB awk '{ for (i = 1; i <= NF && n < 5; i++) if ($i < 250) { printf "%d", $i % 5 + 1; n++ } }')
    case "$T" in *[!0-9a-f]*) T="" ;; esac
    case "$CODE" in *[!1-5]*) CODE="" ;; esac
    [ ${#T} -eq 48 ] && [ ${#CODE} -eq 5 ] || no "The router could not make a code. Try again."
    count /tmp/pwreset.starts 3600 add >/dev/null
    dark
    WHO=$ADDR; END=$((NOW + VALID)); LEFT=$TRIES; STAGE=code; save || no "The router could not store the request."
    echo "$CODE $END" > "$D/blink"
    # </dev/null and the rest: the web server waits for whoever still has the reply open
    sh "$SH/ledcode.sh" >/dev/null 2>&1 </dev/null &
    echo $! > "$D/pid"
    say warning "Someone at $ADDR in the home network asked for a password reset. The code is blinking on the router's lights."
    json "{\"ok\":true,\"token\":\"$T\",\"secs\":$VALID,\"tries\":$TRIES,\"power\":$POWER}"
fi

if qs cancel; then mine && over; json '{"ok":true}'; fi

mine || no "expired"

if qs check; then
    [ "$STAGE" = code ] || no "expired"
    G=$(field code); case "$G" in [1-5][1-5][1-5][1-5][1-5]) ;; *) no "The code has 5 numbers from 1 to 5." ;; esac
    if [ "$G" != "$CODE" ]; then
        LEFT=$((LEFT - 1)); save
        count /tmp/pwreset.fail 86400 add >/dev/null
        if [ "$LEFT" -le 0 ]; then over; say warning "Password reset: 3 wrong codes from $ADDR. The request is closed."; no "closed"; fi
        json "{\"ok\":false,\"error\":\"wrong\",\"tries\":$LEFT}"
    fi
    dark; STAGE=new; END=$((NOW + VALID)); save
    U=$(mib get SUSER_NAME 2>/dev/null | $BB sed -n 's/^SUSER_NAME[[:space:]]*=//p' | $BB head -n 1 | $BB tr -cd 'A-Za-z0-9._-')
    json "{\"ok\":true,\"user\":\"$U\",\"secs\":$VALID}"
fi

if qs set; then
    [ "$STAGE" = new ] || no "expired"
    P=$($BB httpd -d "$(field password)")
    N=$(printf '%s' "$P" | $BB wc -c | $BB tr -d ' ')
    [ "$N" -ge 4 ] && [ "$N" -le 29 ] || no "The password must have 4 to 29 characters."
    [ "$(printf '%s' "$P" | $BB tr -d '\001-\040\177' | $BB wc -c | $BB tr -d ' ')" = "$N" ] || no "Spaces are not allowed in the password."
    getp() { mib get SUSER_PASSWORD 2>/dev/null | $BB sed -n 's/^SUSER_PASSWORD[[:space:]]*=//p' | $BB head -n 1 | $BB tr -d '\r\n' | $BB sed 's/^[[:space:]]*//;s/[[:space:]]*$//'; }
    OLD=$(getp); [ -n "$OLD" ] || no "The router is busy. Try again."
    mib set SUSER_PASSWORD "$P" >/dev/null 2>&1
    if [ "$(getp)" != "$P" ]; then
        mib set SUSER_PASSWORD "$OLD" >/dev/null 2>&1
        no "The router did not store this password. Nothing was changed; try other characters."
    fi
    mib commit >/dev/null 2>&1
    over
    # Whoever was logged in with the old one has to log in again. The regular user too: someone who knew the old password can have made that one
    rm -f /tmp/sessions/* /tmp/sessions_user/* /tmp/pwreset.fail
    ( . "$SH/auth_lockout.sh" --lib; lockout_reset ) >/dev/null 2>&1
    say warning "The admin password was reset from $ADDR with the code from the router's lights."
    json '{"ok":true}'
fi
no "Bad request"
