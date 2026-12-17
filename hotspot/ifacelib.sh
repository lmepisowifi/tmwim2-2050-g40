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

# /lmepisowifi/hotspot/ifacelib.sh — which interface is a MAC connected through?
#
# Sourced (never executed) by coin.sh and hotspot.cgi. Used for "pick the coin
# slot by interface": a customer on the same interface as a NodeMCU is sent to
# that unit instead of being asked which one.
#
# mac_iface MAC [BRIDGE]
#   Prints the bridge port MAC is reachable through (wlan1, wlan1-va0,
#   eth0.2.0, ...) and returns 0. Prints nothing and returns 1 when it can't
#   tell — callers must treat that as "unknown", never as an error.
#   BRIDGE defaults to $HOTSPOT_BR (br1).
#
#   1) Wi-Fi stations are matched against each member radio's own associated-
#      station table, /proc/<if>/sta_info — the same source status.sh and
#      wlanmac.cgi already read. Exact, and a NodeMCU that is associated shows
#      up here even while it is idle.
#   2) Anything else (a LAN port, or an AP/switch plugged into one) is looked
#      up in the bridge's forwarding table, /sys/class/net/<br>/brforward
#      (16-byte records: mac[6] port_no is_local ageing[4] port_hi pad[3]),
#      read with od, and the port number is mapped back to a name through
#      <port>/brport/port_no. That table only holds addresses seen on the wire
#      recently (the bridge ageing time), so an idle device can be missing —
#      the answer is then "unknown".
#
# IFL_PROC / IFL_SYS exist only so the lookup can be tested against fake trees.

IFL_PROC="${IFL_PROC:-/proc}"
IFL_SYS="${IFL_SYS:-/sys/class/net}"

# Interface groups: per NodeMCU, the admin can name more interfaces that belong
# to that unit's location on top of the one it is connected through - mainly
# the 5GHz radio, because a NodeMCU only does 2.4GHz and its customers
# standing next to it are usually on 5GHz. One line per unit, keyed by the
# unit's MAC (so a promoted/renumbered unit keeps its group):
#   aabbccddee02|wlan0,wlan1-va0
NM_IFGROUP_FILE="${NM_IFGROUP_FILE:-/lmepisowifi/hotspot_data/nodemcus_ifaces.txt}"

mac_iface() {
    local _mi_m _mi_br _mi_p _mi_n _mi_no _mi_pn
    _mi_m=$(printf '%s' "$1" | tr 'A-Z' 'a-z' | tr -cd '0-9a-f')
    [ ${#_mi_m} -eq 12 ] || return 1
    _mi_br="${2:-${HOTSPOT_BR:-br1}}"
    [ -d "$IFL_SYS/$_mi_br/brif" ] || return 1

    # 1) Wi-Fi: associated-station table of every radio/AP in the bridge.
    for _mi_p in "$IFL_SYS/$_mi_br"/brif/*; do
        [ -e "$_mi_p" ] || continue
        _mi_n=${_mi_p##*/}
        [ -r "$IFL_PROC/$_mi_n/sta_info" ] || continue
        if awk -v want="$_mi_m" '
            /hwaddr:/ {
                v = $0; sub(/^[^:]*:[ \t]*/, "", v); gsub(/[^0-9a-fA-F]/, "", v)
                if (tolower(v) == want) { f = 1; exit }
            }
            END { exit !f }' "$IFL_PROC/$_mi_n/sta_info" 2>/dev/null; then
            printf '%s\n' "$_mi_n"
            return 0
        fi
    done

    # 2) Wired / behind-an-AP: the bridge forwarding table.
    [ -r "$IFL_SYS/$_mi_br/brforward" ] || return 1
    _mi_no=$(od -An -v -tx1 "$IFL_SYS/$_mi_br/brforward" 2>/dev/null | awk -v want="$_mi_m" '
        { for (i = 1; i <= NF; i++) b[n++] = $i }
        END {
            for (o = 0; o + 15 < n; o += 16) {
                m = b[o] b[o+1] b[o+2] b[o+3] b[o+4] b[o+5]
                if (m != want || b[o+7] != "00") continue   # not it / the bridge own address
                p = b[o+12] b[o+6]; sub(/^0+/, "", p)
                print (p == "" ? "0" : p)
                exit
            }
        }')
    [ -n "$_mi_no" ] || return 1
    for _mi_p in "$IFL_SYS/$_mi_br"/brif/*; do
        [ -e "$_mi_p" ] || continue
        _mi_n=${_mi_p##*/}
        [ -r "$IFL_SYS/$_mi_n/brport/port_no" ] || continue
        _mi_pn=$(sed 's/^0x//; s/^0*//' "$IFL_SYS/$_mi_n/brport/port_no" 2>/dev/null)
        if [ "$_mi_pn" = "$_mi_no" ]; then
            printf '%s\n' "$_mi_n"
            return 0
        fi
    done
    return 1
}

# nm_ifgroup MAC - the unit's interface group as "wlan0,wlan1" (nothing if none).
nm_ifgroup() {
    local _g_m
    _g_m=$(printf '%s' "$1" | tr 'A-Z' 'a-z' | tr -cd '0-9a-f')
    [ ${#_g_m} -eq 12 ] && [ -f "$NM_IFGROUP_FILE" ] || return 0
    awk -F'|' -v m="$_g_m" '$1 == m { print $2; exit }' "$NM_IFGROUP_FILE" 2>/dev/null
}

# iface_in_group GROUP IFACE - true when IFACE is one of the comma separated names.
iface_in_group() {
    [ -n "$1" ] && [ -n "$2" ] || return 1
    case ",$1," in *",$2,"*) return 0 ;; esac
    return 1
}

# bridge_ports [BRIDGE] - the member ports of the hotspot bridge, one per line
# (what an interface group can be made of).
bridge_ports() {
    local _bp_br _bp_p
    _bp_br="${1:-${HOTSPOT_BR:-br1}}"
    for _bp_p in "$IFL_SYS/$_bp_br"/brif/*; do
        [ -e "$_bp_p" ] || continue
        printf '%s\n' "${_bp_p##*/}"
    done
}
