#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Builds the program of the Doom module: doomgeneric (GPL-2.0-or-later) with dg_lme.c, for the ONT (big-endian MIPS, no FPU, static).
#   src/doom/build.sh OUT_FILE          needs git, and:  pip install ziglang==0.17.1
set -eu
REPO_URL=https://github.com/ozkl/doomgeneric.git
REF=e257a09527062bfb986b6e5e0780839b6cbd5b71
here=$(cd "$(dirname "$0")" && pwd)
out=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
git -c advice.detachedHead=false clone -q "$REPO_URL" "$work/src"
git -C "$work/src" -c advice.detachedHead=false checkout -q "$REF"
cd "$work/src/doomgeneric"
files="dummy am_map doomdef doomstat dstrings d_event d_items d_iwad d_loop d_main d_mode d_net f_finale f_wipe g_game hu_lib hu_stuff info i_cdmus i_endoom i_joystick i_scale i_sound i_system i_timer memio m_argv m_bbox m_cheat m_config m_controls m_fixed m_menu m_misc m_random p_ceilng p_doors p_enemy p_floor p_inter p_lights p_map p_maputl p_mobj p_plats p_pspr p_saveg p_setup p_sight p_spec p_switch p_telept p_tick p_user r_bsp r_data r_draw r_main r_plane r_segs r_sky r_things sha1 sounds statdump st_lib st_stuff s_sound tables v_video wi_stuff w_checksum w_file w_main w_wad z_zone w_file_stdc i_input i_video doomgeneric mus2mid"
list=""; for f in $files; do list="$list $f.c"; done
# $list is meant to be split
python3 -m ziglang cc -target mips-linux-musleabi -mcpu=mips32r2 -O2 -static -s -fno-sanitize=undefined -w \
    -DCMAP256 -DDOOMGENERIC_RESX=320 -DDOOMGENERIC_RESY=200 -DNORMALUNIX -DLINUX -D_DEFAULT_SOURCE -I. $list "$here/dg_lme.c" -o "$out"
