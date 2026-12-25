#!/bin/bash
# busybox.sh - builds the two busybox versions of the routers from the public source: old = 1.22.1 as the vendor's /bin/sh (its applets, no "command"),
# new = 1.36.1 for what the scripts call as "busybox ...". They land in $LME_BB (default: ~/.cache/lme-tests). Does nothing when they are there.
set -euo pipefail; H=$(cd "$(dirname "$0")" && pwd); O=${LME_BB:-$HOME/.cache/lme-tests}; J=$(nproc); mkdir -p "$O"
get() { [ -d "$O/src-$1" ] || { git clone -q --depth 1 -b "$2" https://github.com/mirror/busybox "$O/src-$1.part" 2>/dev/null; mv "$O/src-$1.part" "$O/src-$1"; }; }
set_() { sed -i "/^CONFIG_$1=/d; /^# CONFIG_$1 is/d" .config; if [ "$2" = n ]; then echo "# CONFIG_$1 is not set"; else echo "CONFIG_$1=$2"; fi >> .config; }
if [ ! -x "$O/old/busybox" ]; then
    get old 1_22_1; cd "$O/src-old"; make -s defconfig > /dev/null 2>&1
    # only the applets that the vendor's binary has
    want=" $(tr '\n' ' ' < "$H/applets-1.22.txt") "
    for c in $(sed -n 's/^CONFIG_\([A-Z0-9_]*\)=y$/\1/p' .config); do
        l=$(printf '%s' "$c" | tr 'A-Z' 'a-z')
        if grep -rqE "applet:IF_$c\(APPLET|^IF_$c\(APPLET" --include='*.c' --include='*.h' . 2>/dev/null; then case $want in *" $l "*) ;; *) set_ "$c" n ;; esac; fi
    done
    for c in ASH_CMDCMD INETD RPCINFO FEATURE_MOUNT_NFS FEATURE_INETD_RPC NSENTER SELINUX FEATURE_SYNC; do set_ $c n; done
    for c in ASH ASH_BASH_COMPAT ASH_JOB_CONTROL ASH_ALIAS SH_MATH_SUPPORT STATIC; do set_ $c y; done
    # stime() is gone from today's C library
    sed -i 's/\bstime(/lme_stime(/; s/^#include "libbb.h"/&\nstatic int lme_stime(const time_t *t) { struct timespec s = { *t, 0 }; return clock_settime(CLOCK_REALTIME, \&s); }/' coreutils/date.c
    yes '' 2>/dev/null | make -s oldconfig > /dev/null 2>&1 || true
    make -s -j"$J" HOSTCFLAGS="-w -fcommon" EXTRA_CFLAGS="-w -fcommon -std=gnu89" busybox > "$O/old.log" 2>&1 || { tail -n 20 "$O/old.log"; exit 1; }
    mkdir -p "$O/old"; cp busybox "$O/old/"
fi
if [ ! -x "$O/new/busybox" ]; then
    get new 1_36_1; cd "$O/src-new"; make -s defconfig > /dev/null 2>&1; set_ STATIC y; set_ TC n; set_ FEATURE_TC_INGRESS n; set_ SHA1_HWACCEL n; set_ SHA256_HWACCEL n
    yes '' 2>/dev/null | make -s oldconfig > /dev/null 2>&1 || true
    make -s -j"$J" busybox > "$O/new.log" 2>&1 || { tail -n 20 "$O/new.log"; exit 1; }
    mkdir -p "$O/new"; cp busybox "$O/new/"
fi
rm -rf "$O/src-old" "$O/src-new"
for v in old new; do "$O/$v/busybox" echo -n || { echo "The $v busybox does not start"; exit 1; }; done
