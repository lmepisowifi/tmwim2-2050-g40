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
# repeater_backup.sh - the 2.4 GHz repeater takes over while the 5 GHz one cannot connect (WLAN > WiFi Basic).
#   start | stop | boot | run | status
#
# Only one of the two connections is ever in use, so there is no loop although both lead to the same network:
#   - The 2.4 GHz repeater is OFF in the saved settings. It is switched on in the memory only, so after a power cut it is off again.
#   - ebtables shuts the bridge port of the one that is not in use, before the other one is opened. If that rule cannot be set,
#     nothing is switched on.
# When the 5 GHz repeater is a WAN (Interfaces > DHCP Client), the 2.4 GHz one becomes the WAN for as long as it is needed.
BB=busybox
ROOT=${RB_ROOT:-/lmepisowifi}; PROC=${RB_PROC:-/proc}; NET=${RB_NET:-/sys/class/net}; UDP=${RB_UDP:-/var/run}
CONF=$ROOT/repeater_backup.env
PIDF=/tmp/repeater_backup.pid; STATE=/tmp/repeater_backup.state; LOG=/tmp/repeater_backup.log
APPLY=$ROOT/www2/tool/wlanapply; SH=$ROOT/www2/sh
P5=wlan0-vxd; P2=wlan1-vxd; T5=WLAN_MBSSIB_TBL; T2=WLAN1_MBSSIB_TBL
STEP=${RB_STEP:-5}          # seconds between two looks
DOWN=${RB_DOWN:-45}         # 5 GHz gone this long: use 2.4 GHz
BOOTWAIT=${RB_BOOTWAIT:-90} # the first time after a start (a DFS channel needs a minute)
STABLE=${RB_STABLE:-30}     # 5 GHz back this long: use it again
TRY=${RB_TRY:-60}           # 2.4 GHz gets this long to connect ...
PAUSE=${RB_PAUSE:-300}      # ... or is switched off for this long: a repeater that searches disturbs the WiFi on its band
[ -f $SH/syslog.sh ] && . $SH/syslog.sh || log_to() { :; }
[ -r $SH/repurpose_lib.sh ] && . $SH/repurpose_lib.sh

now() { local _u _x; read -r _u _x < /proc/uptime; echo "${_u%%.*}"; }
say() { [ "$($BB wc -c < $LOG 2>/dev/null || echo 0)" -gt 20000 ] && : > $LOG; echo "$($BB date '+%m-%d %H:%M:%S') $2" >> $LOG; log_to wlan "$1" "$2"; }
state() { [ "$S" = "$1" ] && return; S=$1; echo "$1 $(now)" > $STATE.t && $BB mv $STATE.t $STATE; }
mraw() { mib get "$1" 2>/dev/null | $BB grep '=' | $BB head -n 1 | $BB tr -d '\r\n' | $BB sed -e 's/^[A-Za-z0-9_.]* \{1,\}= //' -e t -e 's/^[^=]*=//'; }
mget() { mraw "$1" | $BB tr -d ' \t'; }
conf() { RB_ON=0; RB_SSID=0; RB_PSK=0; [ -r $CONF ] && while IFS='=' read -r _k _v; do case "$_k=$_v" in RB_ON=1) RB_ON=1 ;; RB_SSID=1) RB_SSID=1 ;; RB_PSK=1) RB_PSK=1 ;; esac; done < $CONF; }
alive() { local _p=; [ -r $PIDF ] && read -r _p < $PIDF; [ -n "$_p" ] && [ -d "/proc/$_p" ] && $BB grep -q repeater_backup "/proc/$_p/cmdline" 2>/dev/null; }

# linked IF OPEN - connected to an access point, and signed in (OPEN=1: a network without a password has no handshake)
linked() {
    [ -r $PROC/$1/mib_bssdesc ] || return 1
    $BB awk -v open="$2" '
        { sub(/^[ \t]+/, "") }
        /^bssid:/ && b == "" { b = $2 }
        /^4-way status:/ && s == "" { s = $3 }
        /^4-way finished:/ && f == "" { f = $3 }
        END { exit !(b != "" && b != "000000000000" && (open == 1 || (s == "0" && f == "1"))) }' $PROC/$1/mib_bssdesc $PROC/$1/mib_auth 2>/dev/null
}
wan() { $BB grep -qx "$1" /tmp/repurpose_active 2>/dev/null; }
has_ip() { ip addr show dev "$1" 2>/dev/null | $BB grep -q 'inet '; }

# shut IF: no frame passes this bridge port in either direction. open_port IF: takes that back.
RULES="INPUT:-i FORWARD:-i FORWARD:-o OUTPUT:-o"
open_port() { local _r _n; for _r in $RULES; do _n=0; while [ $_n -lt 8 ] && ebtables -D "${_r%:*}" "${_r#*:}" "$1" -j DROP 2>/dev/null; do _n=$((_n + 1)); done; done; }
shut() {
    local _r
    open_port "$1"
    for _r in $RULES; do ebtables -I "${_r%:*}" 1 "${_r#*:}" "$1" -j DROP 2>/dev/null || { say err "the bridge port of $1 cannot be shut"; return 1; }; done
}
# is_shut IF - the rules are still there (a firewall restart may have thrown them away)
is_shut() { [ "$(ebtables -L 2>/dev/null | $BB grep -c -- "-[io] $1 .*-j DROP")" -ge 4 ]; }

# copy_net - the 2.4 GHz repeater gets the name and the password of the 5 GHz one, unless it has its own
copy_net() {
    local _k _e
    if [ $RB_SSID = 0 ]; then _k=$(mraw $T5.5.ssid); [ -n "$_k" ] || return 1; mib set $T2.5.ssid "$_k" >/dev/null 2>&1; mib set REPEATER_SSID2 "$_k" >/dev/null 2>&1; fi
    # an access point pinned earlier in Site Survey belongs to another network
    mib get $T2.5.LME_BSSID_LOCKING 2>/dev/null | $BB grep -q '=' && mib set $T2.5.LME_BSSID_LOCKING 000000000000 >/dev/null 2>&1
    [ $RB_PSK = 0 ] || return 0
    _e=$(mget $T5.5.encrypt); [ "$_e" != 1 ] || return 1        # WEP: no
    for _k in encrypt wpaAuth enable1X unicastCipher wpa2UnicastCipher wpaPSK wscPsk dotIEEE80211W sha256; do
        mib get $T5.5.$_k 2>/dev/null | $BB grep -q '=' && mib set $T2.5.$_k "$(mraw $T5.5.$_k)" >/dev/null 2>&1
    done
    return 0
}
# radio2 0|1 - the 2.4 GHz repeater off / on, in the memory only
radio2() {
    mib set $T2.5.wlanDisabled $((1 - $1)) >/dev/null 2>&1; mib set REPEATER_ENABLED2 $1 >/dev/null 2>&1
    [ -x $APPLY ] || chmod 755 $APPLY 2>/dev/null
    $APPLY restart 2g 5 >> $LOG 2>&1; local _r=$?
    if [ $1 = 0 ]; then ifconfig $P2 down 2>/dev/null; else sysconf multi_ap_agent_restart >/dev/null 2>&1; fi
    return $_r
}
flag() { local _f; _f=$($BB cat "/tmp/repurpose_defroute_$1" 2>/dev/null | $BB tr -d '\r\n'); echo "${_f:-1}"; }

# to_2g: 5 GHz is gone. The port of 5 GHz is shut first.
to_2g() {
    [ "$(mget $T2.0.wlanDisabled)" = 0 ] && [ "$(mget $T2.0.wlanMode)" != 1 ] || { state no24; return 1; }
    shut $P5 || { open_port $P5; state error; return 1; }
    copy_net && radio2 1 || { say err "the 2.4 GHz repeater could not be started"; radio2 0; open_port $P5; state error; return 1; }
    # As a WAN it leaves the bridge once it is connected; until then its port stays shut, or the LAN would get addresses from upstream.
    wan $P5 || open_port $P2
    T=$(now); state trying
    say notice "5 GHz repeater not connected: trying 2.4 GHz"
}
# wan_2g / wan_5g: the WAN moves over, only when the 5 GHz repeater is one
wan_2g() {
    wan $P5 || return 0
    local _f _p; _f=$(flag $P5)
    printf 0 > /tmp/repurpose_defroute_$P5
    ip route del default dev $P5 2>/dev/null; iptables -t nat -D POSTROUTING -o $P5 -j MASQUERADE 2>/dev/null; rm -f /tmp/repurpose_gw_$P5
    # both get an address of the same network: the old one must go, or the router looks for its gateway on the dead link. The watchdog of
    # this WAN starts its DHCP client again, which asks until 5 GHz is back.
    ip addr flush dev $P5 2>/dev/null; _p=$($BB cat $UDP/udhcpc.$P5.pid 2>/dev/null); [ -n "$_p" ] && kill "$_p" 2>/dev/null
    : > /tmp/repeater_backup.wan
    rp_registry_add $P2; printf '%s' "$_f" > /tmp/repurpose_defroute_$P2
    sh $SH/repurposeaswan.sh $P2 "$_f" </dev/null >/dev/null 2>&1 &
}
wan_5g() {
    [ -f /tmp/repeater_backup.wan ] || return 0
    local _f _p; _f=$(flag $P2); wan $P2 || _f=1
    sh $SH/revertwan.sh $P2 >/dev/null 2>&1; ifconfig $P2 down 2>/dev/null
    rm -f /tmp/repeater_backup.wan
    wan $P5 || return 0
    printf '%s' "$_f" > /tmp/repurpose_defroute_$P5
    _p=$($BB cat $UDP/udhcpc.$P5.pid 2>/dev/null); [ -n "$_p" ] && kill -USR1 "$_p" 2>/dev/null     # renew: sets the route
}
# off_2g: 2.4 GHz goes off, 5 GHz may be used. The port of 2.4 GHz is shut first and stays shut.
off_2g() { shut $P2; wan_5g; radio2 0; open_port $P5; }

# clean: everything as if the backup had never been on, in the saved settings too. A page that saved something while 2.4 GHz was in use saved it as
# "on"; after the next power cut both repeaters were in the LAN, without this script: a loop.
clean() { off_2g; mib commit >/dev/null 2>&1; open_port $P2; rm -f $STATE; }

run() {
    alive && exit 0
    echo $$ > $PIDF; S=""; conf; [ $RB_ON = 1 ] || exit 0
    trap 'clean; rm -f $PIDF; exit 0' TERM INT
    shut $P2        # before the wait: the vendor's start-up may be switching both on
    local _n=0; while $BB pidof startup >/dev/null 2>&1 && [ $_n -lt 120 ]; do $BB sleep 1; _n=$((_n + 1)); done
    local five=1 lost back=0 lim=$BOOTWAIT open5=0 open2=0 tick=0 ask=0 t
    lost=$(now); T=0; wan_5g         # an earlier run that was killed may have left the WAN on 2.4 GHz
    open_port $P5
    # saved while 2.4 GHz was in use (every page that saves something saves all of the memory)
    [ "$(mget $T2.5.wlanDisabled)" != 0 ] || { radio2 0; mib commit >/dev/null 2>&1; }
    while :; do
        t=$(now)
        if [ $((tick % 6)) = 0 ]; then
            conf; five=0; [ "$(mget $T5.5.wlanDisabled)" = 0 ] && [ "$(mget $T5.0.wlanMode)" != 1 ] && five=1     # 1: the 5 GHz WiFi is the client itself
            open5=0; [ "$(mget $T5.5.encrypt)" = 0 ] && open5=1
            open2=0; [ "$(mget $T2.5.encrypt)" = 0 ] && open2=1
            case "$S" in trying|backup) ;; *) [ $five = 0 ] || is_shut $P2 || shut $P2 ;; esac
        fi
        # at every look while both are on: the vendor's WAN restart empties ebtables
        case "$S" in trying|backup) is_shut $P5 || shut $P5 || { say err "stopped: no rule against a loop"; off_2g; T=$t; state error; } ;; esac
        tick=$((tick + 1))
        if [ $five = 0 ]; then                              # the 5 GHz repeater was switched off by the user
            case "$S" in trying|backup) off_2g; mib commit >/dev/null 2>&1; say notice "the 5 GHz repeater is off: the backup too" ;; esac
            [ "$S" = off5 ] || open_port $P2; state off5; lost=$t; back=0
        elif linked $P5 $open5; then
            [ $back = 0 ] && { back=$t; ask=$t; }
            lost=0; lim=$DOWN
            case "$S" in
                trying|backup)
                    # as a WAN it needs an address first: ask now, not at the end of the DHCP client's pause, and again every 20 s
                    # (each time it starts over, so not more often)
                    if wan $P5 && [ $t -ge $ask ] && ! has_ip $P5; then
                        ask=$((t + 20)); [ -r $UDP/udhcpc.$P5.pid ] && kill -USR1 "$($BB cat $UDP/udhcpc.$P5.pid)" 2>/dev/null
                    fi
                    if [ $((t - back)) -ge $STABLE ] && { ! wan $P5 || has_ip $P5; }; then
                        off_2g; state main; say notice "5 GHz repeater connected again: 2.4 GHz is off"
                    fi ;;
                *) state main ;;
            esac
        else
            back=0; [ $lost = 0 ] && lost=$t
            case "$S" in
                trying)
                    if linked $P2 $open2; then wan_2g; state backup; say warning "the 2.4 GHz repeater is in use"
                    elif [ $((t - T)) -ge $TRY ]; then off_2g; T=$t; state pause; say warning "2.4 GHz cannot connect either, next try in $((PAUSE / 60)) minutes"; fi ;;
                backup)
                    # lost as well: give it time to come back, then start over
                    if linked $P2 $open2; then T=$t; elif [ $((t - T)) -ge $((TRY * 2)) ]; then off_2g; T=$t; state pause; say warning "the 2.4 GHz repeater lost the connection too"; fi ;;
                pause|error|no24) [ $((t - T)) -lt $PAUSE ] || { T=$t; to_2g; } ;;
                *) if [ $((t - lost)) -ge $lim ]; then T=$t; to_2g; else state wait; fi ;;
            esac
        fi
        $BB sleep $STEP &
        wait $!
    done
}
case "$1" in
    boot)  conf; [ $RB_ON = 1 ] && run ;;
    run)   run ;;
    start) alive || { sh "$0" run </dev/null >/dev/null 2>&1 & } ;;
    stop)  if alive; then read -r _p < $PIDF; kill "$_p"; _n=0; while [ $_n -lt 40 ] && [ -d "/proc/$_p" ]; do $BB sleep 1; _n=$((_n + 1)); done; ! alive; elif [ -e $STATE ]; then conf; clean; fi ;;     # killed: nobody cleaned up
    status) if alive && [ -r $STATE ]; then read -r S T < $STATE; echo "$S $(( $(now) - T ))"; else echo "stopped 0"; fi ;;
    *) echo "usage: $0 start|stop|status"; exit 1 ;;
esac
