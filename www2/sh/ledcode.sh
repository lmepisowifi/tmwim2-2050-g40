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
# ledcode.sh - blinks the password reset code with the router's lights (started by cgi-bin/pwreset.cgi)
# Both WiFi lights, and on the PGN6401V the power light too. The M2-2050's power light is wired to the power, software cannot switch it.
# One round: a long light, a pause, then each digit as that many short blinks. It ends when the request is over ($D/blink is gone) or after its time.
D=/tmp/pwreset
P=/sys/class/leds/power/brightness
nap() { busybox sleep "$1" 2>/dev/null || sleep 1; }
lights() {   # 1 on, 0 off, 2 back to normal
    for _w in /proc/wlan0/led /proc/wlan1/led; do [ -e "$_w" ] && echo "$1" > "$_w" 2>/dev/null; done
    [ -e "$P" ] && case "$1" in 0) echo 0 ;; *) echo 255 ;; esac > "$P" 2>/dev/null
    return 0
}
case "$1" in normal) lights 2; exit 0 ;; esac
read -r CODE END < "$D/blink" 2>/dev/null || exit 0
case "$CODE$END" in ''|*[!0-9]*) exit 0 ;; esac
on_air() {
    local c="" e="" u=""
    { read -r c e < "$D/blink"; } 2>/dev/null; read -r u _ < /proc/uptime
    [ "$c $e" = "$CODE $END" ] && [ "${u%%.*}" -lt "$END" ]
}
trap 'lights 2' EXIT
trap 'exit 0' TERM INT HUP
while on_air; do
    lights 0; nap 1.5; lights 1; nap 3; lights 0; nap 2
    R=$CODE
    while [ -n "$R" ]; do
        N=${R%"${R#?}"}; R=${R#?}
        on_air || exit 0
        while [ "$N" -gt 0 ]; do lights 1; nap 0.4; lights 0; nap 0.4; N=$((N - 1)); done
        nap 1.6
    done
done
