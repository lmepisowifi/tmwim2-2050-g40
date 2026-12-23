#!/bin/bash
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

# ont-bundle.sh KIT MODEL TMWI SHA256 VERSION OUT
# Puts the TMWI package of a release into the installer that runs on the ONT itself (lme-ont.tar.gz of the website).
# KIT: that installer. TMWI: lmepisowifi-default.tar.gz of the release; SHA256 and VERSION: what manifest.txt says about it.
# Everything else in the installer stays byte for byte as it is; only the TMWI package, tmwi.list and MD5SUMS are new.
set -euo pipefail
die() { echo "ERROR: $*" >&2; exit 1; }
[ $# = 6 ] || die "usage: ont-bundle.sh KIT MODEL TMWI SHA256 VERSION OUT"
KIT=$1 MODEL=$2 TMWI=$3 SHA=$4 VER=$5 OUT=$6
W=$(mktemp -d); mkdir "$W/kit" "$W/new" "$W/new/lme"; L=$W/new/lme

[ -n "$SHA" ] && [ "$(sha256sum < "$TMWI" | cut -d' ' -f1)" = "$SHA" ] || die "the TMWI package is not the one in manifest.txt"
[ "$(tar -xzOf "$TMWI" VERSION)" = "$VER" ] || die "the TMWI package is not version $VER"

tar -xzf "$KIT" -C "$W/kit" || die "the installer from the website is damaged"
( cd "$W/kit/lme" && md5sum --quiet -c MD5SUMS ) || die "the installer from the website is damaged"
for f in lme-ont.sh lme-rebuild.sh lme-flash.sh lme-tmwi.sh lme-payload.tar.gz mksquashfs unsquashfs README.txt; do
  [ -s "$W/kit/lme/$f" ] || die "the installer from the website has no $f"
done
for f in "$W"/kit/lme/*; do
  case ${f##*/} in tmwi-*.tar.gz|tmwi.list|MD5SUMS) ;; *) cp -p "$f" "$L/" ;; esac
done

cp "$TMWI" "$L/tmwi-$MODEL.tar.gz"; chmod 644 "$L/tmwi-$MODEL.tar.gz"
echo "$MODEL tmwi-$MODEL.tar.gz $SHA $VER" > "$L/tmwi.list"
( cd "$L" && md5sum -- * > "$W/MD5SUMS" ); cp "$W/MD5SUMS" "$L/MD5SUMS"
# ustar and root as the owner: the tar of the stock firmware unpacks it
tar -C "$W/new" --owner=0 --group=0 --numeric-owner --format=ustar --sort=name -cf - lme | gzip -n9 > "$OUT"
gzip -t "$OUT"
echo "$OUT: TMWI $VER for the $MODEL, $(wc -c < "$OUT") bytes"
