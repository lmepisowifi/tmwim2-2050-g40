#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Builds lanapply with any big-endian MIPS gcc (Debian/Ubuntu: gcc-mips-linux-gnu) against the C library of the router's own rootfs,
# so that it asks for nothing newer:   ROOT=/path/to/stock/rootfs ./lanapply_build.sh
set -e
CC=${CC:-mips-linux-gnu-gcc}; : "${ROOT:?set ROOT to an unpacked stock rootfs}"
$CC -Os -msoft-float -mips32r2 -mabi=32 -ffreestanding -fno-stack-protector -mabicalls -fPIC -no-pie -nostdlib -Wl,--dynamic-linker=/lib/ld.so.1 \
    -Wl,--hash-style=sysv -Wl,-z,max-page-size=4096 -Wl,-rpath-link,"$ROOT/lib" -s -o lanapply start.S lanapply.c "$ROOT/lib/libdl.so.2" "$ROOT/lib/libc.so.6"
