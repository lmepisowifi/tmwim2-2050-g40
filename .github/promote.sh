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
# promote.sh - gives a release that is already built to another channel. Nothing is built again: the channel gets the same version, the
# same files and the same checksums that the Dev routers had. Run by .github/workflows/promote.yml, in a checkout of main with all its history.
#   CHANNEL=stable|lts  VERSION=1.6.12 (empty: the newest Dev version, for lts the Stable one)  FORCE=1 (also a lower version than the channel has)
#
# Where a channel lives:
#   stable  manifest.txt, modules.txt          the place that every router knows, also those from before there were channels
#   dev     channels/dev/                      written by release.yml at every release
#   lts     channels/lts/                      goes along with stable (follows=stable) until a version is given to it by hand
# and channels/<name>/CHANGELOG.md, the list as it was in that version.
set -euo pipefail
REPO="${GITHUB_REPOSITORY:?}"; CHANNEL="${CHANNEL:-}"; VERSION="${VERSION:-}"; VERSION="${VERSION#v}"; FORCE="${FORCE:-0}"
fail() { echo "::error::$*"; exit 1; }
case "$CHANNEL" in stable|lts) ;; *) fail "the channel must be stable or lts, not '$CHANNEL'" ;; esac
val() { sed -n "s/^$1=//p" "$2" 2>/dev/null | tr -d '\r' | head -n 1; }
field() { awk -v id="$2" -v f="$3" '/^id=/ { c = substr($0, 4) } c == id && index($0, f "=") == 1 { print substr($0, length(f) + 2); exit }' "$1"; }
older() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" = "$1" ]; }      # is $1 lower than $2?

if [ -z "$VERSION" ]; then
  if [ "$CHANNEL" = lts ]; then VERSION=$(val version manifest.txt); else VERSION=$(val version channels/dev/manifest.txt); fi
fi
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){1,3}$ ]] || fail "'$VERSION' is not a version like 1.6.12"
if [ "$CHANNEL" = stable ]; then T=manifest.txt; TM=modules.txt; else T=channels/lts/manifest.txt; TM=channels/lts/modules.txt; fi
NOW=$(val version "$T")
echo "$CHANNEL: ${NOW:-nothing} -> $VERSION"

# --- The two files as they were when that version came out: they are in the history of main ---
W=$(mktemp -d); FOUND=""
for p in channels/dev manifest; do
  if [ "$p" = manifest ]; then m=manifest.txt; r=modules.txt; else m=$p/manifest.txt; r=$p/modules.txt; fi
  for h in $(git log --format=%H -- "$m"); do
    git show "$h:$m" > "$W/manifest" 2>/dev/null || continue
    [ "$(val version "$W/manifest")" = "$VERSION" ] || continue
    git show "$h:$r" > "$W/modules" 2>/dev/null || continue
    FOUND=$h; break 2
  done
done
[ -n "$FOUND" ] || fail "version $VERSION was never released from main"
sed -i '/^follows=/d;/^default_url_mirror=/d' "$W/manifest"

INFO=$(gh release view "v$VERSION" --json isDraft,isPrerelease --jq '"\(.isDraft) \(.isPrerelease)"') || fail "there is no GitHub release v$VERSION"
[ "${INFO% *}" = false ] || fail "the GitHub release v$VERSION is a draft"
[ "$CHANNEL" = stable ] || [ "${INFO#* }" = false ] || fail "v$VERSION is still a Dev version. Give it to stable first, long-term is for what has proved itself"
# Routers never go back by themselves. A lower version only makes sense to stop a bad one from spreading further
if [ -n "$NOW" ] && older "$VERSION" "$NOW" && [ "$FORCE" != 1 ]; then
  fail "$CHANNEL has $NOW already, $VERSION is lower. Routers that have $NOW keep it. To do it anyway (it stops $NOW from spreading): run it by hand with 'force'"
fi

# --- All files must still be there, exactly the same, before any router hears of it ---
check() {      # LABEL URL SHA256 [KEEP_AS]
  [ -n "$2" ] && [ -n "$3" ] || fail "$1: no address or checksum in the files of $VERSION"
  case "$2" in "https://github.com/$REPO/releases/download/"*) ;; *) fail "$1: strange address $2" ;; esac
  curl -fsSL --retry 5 --retry-delay 5 -o "$W/file" "$2" || fail "$1: could not be downloaded: $2"
  [ "$(sha256sum "$W/file" | awk '{print $1}')" = "$3" ] || fail "$1: the file on GitHub is not the one that was released"
  [ -z "${4:-}" ] || mv "$W/file" "$4"
  echo "  ok: $1"
}
check "web interface" "$(val url "$W/manifest")" "$(val sha256 "$W/manifest")"
for id in $(sed -n 's/^id=//p' "$W/modules"); do check "module $id" "$(field "$W/modules" "$id" url)" "$(field "$W/modules" "$id" sha256)"; done
check "new installs" "$(val default_url "$W/manifest")" "$(val default_sha256 "$W/manifest")" "$W/default.tar.gz"

put() {        # MANIFEST MODULES CHANNEL
  mkdir -p "channels/$3" dist; cp "$W/manifest" "$1"; cp "$W/modules" "$2"
  git show "v$VERSION:CHANGELOG.md" > "channels/$3/CHANGELOG.md" 2>/dev/null || cp CHANGELOG.md "channels/$3/CHANGELOG.md"
  git add -f "$1" "$2" "channels/$3/CHANGELOG.md"
}
apply() {
  put "$T" "$TM" "$CHANNEL"
  if [ "$CHANNEL" = stable ]; then
    # The copy with the fixed name is for new installs, so it follows stable and not dev
    cp "$W/default.tar.gz" dist/lmepisowifi-default.tar.gz; git add -f dist/lmepisowifi-default.tar.gz
    echo "default_url_mirror=https://cdn.jsdelivr.net/gh/$REPO@main/dist/lmepisowifi-default.tar.gz" >> manifest.txt; git add manifest.txt
    # Dev is never behind stable
    if [ ! -f channels/dev/manifest.txt ] || older "$(val version channels/dev/manifest.txt)" "$VERSION"; then put channels/dev/manifest.txt channels/dev/modules.txt dev; fi
    if [ ! -f channels/lts/manifest.txt ] || [ "$(val follows channels/lts/manifest.txt)" = stable ]; then
      put channels/lts/manifest.txt channels/lts/modules.txt lts; echo "follows=stable" >> channels/lts/manifest.txt; git add channels/lts/manifest.txt
    fi
  fi
}
git config user.name github-actions; git config user.email github-actions@github.com
# Somebody can push to main meanwhile: then it is done again on top of that
for n in 1 2 3 4 5; do
  apply
  if git diff --cached --quiet; then echo "nothing to change"; break; fi
  git commit -qm "$CHANNEL: $VERSION"
  git push origin HEAD:main && break
  [ "$n" != 5 ] || fail "could not push to main"
  sleep 3; git fetch -q origin main; git reset -q --hard origin/main
done

# "Latest" on GitHub is where new installs and the installer for the ONT come from
if [ "$CHANNEL" = stable ]; then gh release edit "v$VERSION" --prerelease=false --latest; fi

for f in manifest.txt modules.txt dist/lmepisowifi-default.tar.gz channels/{stable,dev,lts}/{manifest.txt,modules.txt,CHANGELOG.md}; do
  curl -sL "https://purge.jsdelivr.net/gh/$REPO@main/$f" > /dev/null || true
done
echo "$CHANNEL is $VERSION now. Routers look every 6 hours."
