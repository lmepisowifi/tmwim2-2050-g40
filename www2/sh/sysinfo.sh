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
# sysinfo.sh - System > System Information: what this router is made of, as JSON (called by lme.cgi, action=sysinfo).
# Everything is read, nothing is written to a register or to flash. What the router does not tell is left out of the answer; the page then has no
# row for it. No serial number, MAC address or password: people post this page when they ask for help.
# ROOT is only for tests.
R=${ROOT:-}
CACHE=$R/tmp/lme_sysinfo_chip2     # chip and clock cannot change while the router runs, and the start messages with the clock scroll away
BB="busybox"

nv_get() { nv getenv "$1" 2>/dev/null | $BB sed -n 's/^[^=]*=//p' | $BB tr -d '\r\n'; }
first() { [ -r "$1" ] && { _v=""; IFS= read -r _v < "$1"; printf '%s' "$_v"; }; }

# The generation and revision of an RTL9607C, from its MODEL_NAME_INFO register (0x10000 of the switch). Gen2 when the low four bits
# are 1 (the test of the Bismarck boot loader), the revision as the Realtek SDK works it out. Read only, and only asked on this chip.
chip_ver() {
    _v=$(diag register get 0x10000 2>/dev/null | $BB sed -n 's/.*Register 0x10000 : 0x\([0-9a-fA-F]\{8\}\).*/\1/p' | $BB head -n 1)
    case $_v in 9607????) ;; *) return 0 ;; esac
    _n=$((0x${_v#????})); _g=Gen1
    [ $((_n & 15)) = 1 ] && _g=Gen2
    if [ $((_n >> 11 & 31)) = 3 ]; then
        case $(( (_n & 15) + 2 - (_n >> 4 & 1) )) in 1) _g="$_g, rev A" ;; 2) _g="$_g, rev B" ;; *) _g="$_g, rev C" ;; esac
    fi
    printf 'chip_ver\t%s\n' "$_g"
}

# chip_info -> lines KEY<tab>VALUE: chip, chip_id, chip_ver, clock (Hz), prid
chip_info() {
    _probe=$(diag debug get version 2>/dev/null)
    _chip=$(printf '%s\n' "$_probe" | $BB awk '
        sub(/^Chip probe result *:? */, "") { n = $0; id = ""
            if (match(n, /\(ID = 0x[0-9A-Fa-f]+\)/)) { id = substr(n, RSTART + 6, RLENGTH - 7); n = substr(n, 1, RSTART - 1) }
            sub(/ +$/, "", n); want = 1; next }
        want == 1 { want = 2; if ($0 ~ /^RTL[0-9A-Z]+[ \r]*$/) { gsub(/[ \r]/, ""); n = $0 } }       # the exact type, on the line after
        END { if (n != "" && n !~ /Unknown/) { print "chip\t" n; if (id != "") print "chip_id\t" id } }')
    [ -z "$_chip" ] || printf '%s\n' "$_chip"
    case $_probe in *"Chip probe result : RTL9607C "*) chip_ver ;; esac     # the probe's family: the exact type after it may differ
    { [ -n "$R" ] && cat "$R/dmesg" || $BB dmesg; } 2>/dev/null | $BB awk '
        /CPU clock is [0-9]+/      { if (!c) { c = $0; sub(/.*CPU clock is /, "", c); print "clock\t" c + 0 } }
        /CPU0 revision is: [0-9a-f]+/ { if (!p) { p = $0; sub(/.*CPU0 revision is: /, "", p); sub(/ .*/, "", p); print "prid\t0x" p } }'
}

{
    if [ -s "$CACHE" ]; then cat "$CACHE"
    else
        chip_info > "$CACHE.$$" 2>/dev/null; cat "$CACHE.$$" 2>/dev/null; $BB mv "$CACHE.$$" "$CACHE" 2>/dev/null
    fi

    # Processor. "cpu model : MIPS interAptiv (multi) V2.0  FPU V0.0": the V number is the revision of the core.
    $BB awk -F ': *' '
        /^cpu model/   { if (m == "") { m = $2; if (match(m, / V[0-9]+\.[0-9]+/)) { r = substr(m, RSTART + 1, RLENGTH - 1); m = substr(m, 1, RSTART - 1) } } }
        /^processor/   { t++ }
        /^core/        { if (!($2 in c)) { c[$2] = 1; n++ } }
        /^BogoMIPS/    { if (b == "") b = $2 }
        /^isa/         { if (i == "") { i = $2; sub(/ +$/, "", i); sub(/.* /, "", i) } }
        /^ASEs/        { if (a == "") a = $2 }
        END { print "cpu\t" m; print "cpu_rev\t" r; print "threads\t" t; print "cores\t" n; print "bogomips\t" b; print "isa\t" i; print "ases\t" a }' "$R/proc/cpuinfo" 2>/dev/null

    $BB awk '/^MemTotal:/ { print "ram_kb\t" $2 } /^SwapTotal:/ { if ($2 > 0) print "swap_kb\t" $2 }' "$R/proc/meminfo" 2>/dev/null

    # Flash
    _u=$R/sys/class/ubi/ubi0
    if [ -d "$_u" ]; then
        _m=$(first "$_u/mtd_num"); _d=$R/sys/class/mtd/mtd$_m
        printf 'flash_type\t%s\nflash_bytes\t%s\nflash_page\t%s\nflash_block\t%s\n' "$(first "$_d/type")" "$(first "$_d/size")" "$(first "$_d/writesize")" "$(first "$_d/erasesize")"
        printf 'flash_bad\t%s\nflash_wear\t%s\n' "$(first "$_u/bad_peb_count")" "$(first "$_u/max_ec")"
    fi
    $BB df -k "$R/lmepisowifi" 2>/dev/null | $BB awk 'NR > 1 && $(NF - 4) ~ /^[0-9]+$/ { print "data_kb\t" $(NF - 4); print "data_used_kb\t" $(NF - 3); exit }'

    # WiFi chips: wlan0 is the 5 GHz one
    for _w in wlan0 wlan1; do
        [ -r "$R/proc/$_w/mib_rf" ] || continue
        $BB awk -v w=$_w '/^ *chipVersion:/ { sub(/^ *chipVersion: */, ""); print w "\t" $0 } /^ *MIMO_TR_mode:/ { sub(/^ *MIMO_TR_mode: */, ""); print w "_mimo\t" $0 }' "$R/proc/$_w/mib_rf" 2>/dev/null
    done

    # Firmware: /etc/version is "V8.1.1 -- Wed Mar 15 18:56:02 CST 2023", /proc/version ends with "#1 SMP Wed Mar 15 18:34:07 CST 2023"
    _v=$(first "$R/etc/version")
    case "$_v" in *" -- "*) printf 'fw_name\t%s\nfw_built\t%s\n' "${_v%% -- *}" "${_v#* -- }" ;; ?*) printf 'fw_name\t%s\n' "$_v" ;; esac
    _s=$(nv_get sw_active)
    case "$_s" in 0|1) printf 'slot\t%s\nslot_version\t%s\nother_version\t%s\n' "$_s" "$(nv_get "sw_version$_s")" "$(nv_get "sw_version$((1 - _s))")" ;; esac
    $BB awk '{ k = $3; g = ""; b = ""
        if (match($0, /gcc version [0-9.]+/)) g = substr($0, RSTART, RLENGTH)
        if (match($0, /#[0-9]+ /)) { b = substr($0, RSTART + RLENGTH); sub(/^(SMP |PREEMPT )+/, "", b) }
        print "kernel\t" k; print "kernel_built\t" b; print "compiler\t" g; exit }' "$R/proc/version" 2>/dev/null
    printf 'tmwi\t%s\n' "$(first "$R/lmepisowifi/VERSION")"
    $BB 2>&1 | $BB awk '/^BusyBox v/ { print "busybox\t" $2; exit }'
    _t=""; [ -r "$R/proc/uptime" ] && read -r _t _x < "$R/proc/uptime"; printf 'uptime\t%s\n' "${_t%%.*}"
} | $BB awk -F '\t' '
    BEGIN { printf "{\"ok\":true" }
    { v = $2; gsub(/[\001-\037\177]/, " ", v); sub(/^ +/, "", v); sub(/ +$/, "", v); if (v == "" || !($1 ~ /^[a-z0-9_]+$/)) next
      o = ""; for (i = 1; i <= length(v); i++) { c = substr(v, i, 1); if (c == "\\" || c == "\"") o = o "\\"; o = o c }
      printf ",\"%s\":\"%s\"", $1, o }
    END { print "}" }'
