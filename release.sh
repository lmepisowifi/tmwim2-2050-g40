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

# release.sh — lmepisowifi release helper
# Usage: ./release.sh "your commit message"
#        ./release.sh "your commit message" 1.0.5   (force a specific version)
#   That makes a DEV version: only routers set to the Dev channel get it. When it has proved itself on your own units:
#        ./release.sh promote stable [1.0.5]        all routers get it (without a version: the newest Dev one)
#        ./release.sh promote lts [1.0.5]           long-term (without a version: the Stable one)
#        ./release.sh channels                      what each channel has now
#   GitHub tests the code first (tests/README.md). When a test fails, there is no release. Only in an emergency, to release without the tests:
#        ./release.sh --skip-checks "your commit message"
set -e

# ── Channels ──────────────────────────────────────────────────
ch_ver() { git show "origin/main:$1" 2>/dev/null | sed -n 's/^version=//p' | head -n 1; }
channels() {
    git fetch -q origin main
    DEV=$(ch_ver channels/dev/manifest.txt); STABLE=$(ch_ver manifest.txt); LTS=$(ch_ver channels/lts/manifest.txt)
    echo "  Dev       : ${DEV:-nothing yet}"
    echo "  Stable    : ${STABLE:-nothing yet}"
    if git show origin/main:channels/lts/manifest.txt 2>/dev/null | grep -q '^follows=stable'; then echo "  Long-term : ${LTS:-nothing yet} (goes along with Stable until you promote one)"
    else echo "  Long-term : ${LTS:-nothing yet}"; fi
}
if [ "$1" = channels ] && [ $# = 1 ]; then channels; exit 0; fi
if [ "$1" = promote ]; then
    channels
    case "$2" in
        stable) V=${3:-$DEV}; NOW=$STABLE; WHO="ALL routers that are not set to another channel" ;;
        lts|long-term) set -- promote lts "$3"; V=${3:-$STABLE}; NOW=$LTS; WHO="the routers set to Long-term" ;;
        *) echo "Usage: $0 promote stable|lts [version]"; exit 1 ;;
    esac
    V=${V#v}
    echo "$V" | grep -Eq '^[0-9]+(\.[0-9]+){1,3}$' || { echo "There is no version to promote."; exit 1; }
    if [ "$V" = "$NOW" ] && ! { [ "$2" = lts ] && git show origin/main:channels/lts/manifest.txt | grep -q '^follows=stable'; }; then echo "$2 has $V already."; exit 0; fi
    echo ""
    printf "Give %s to %s? %s get it, those with automatic updates by themselves within 6 hours. [y/N] " "$V" "$2" "$WHO"
    read -r CONFIRM
    case "$CONFIRM" in y|Y) ;; *) echo "Aborted."; exit 0 ;; esac
    # The tag only starts the workflow "promote" on GitHub. It sits on the newest commit, because the workflow is taken from there
    git push -q origin ":refs/tags/$2-$V" 2>/dev/null || true
    git push -q origin "refs/remotes/origin/main^{commit}:refs/tags/$2-$V"
    echo "GitHub is doing it now. Look here in a minute: $(git remote get-url origin | sed 's,^git@github.com:,https://github.com/,;s,\.git$,,;s,//[^/@]*@,//,')/actions"
    exit 0
fi
SKIP=0
if [ "$1" = --skip-checks ]; then SKIP=1; shift; fi
case "$1" in -*) echo "Unknown option: $1"; exit 1 ;; esac
MSG="$1"
FORCE_VER="$2"

# ── Require a commit message ─────────────────────────────────────────────────
if [ -z "$MSG" ]; then
    echo "Usage: $0 \"commit message\" [version]"
    echo "  e.g. $0 \"Fix wlanbasic wget issue\""
    echo "  e.g. $0 \"Fix wlanbasic wget issue\" 1.0.5"
    exit 1
fi

# ── Not in the middle of a rebase ────────────────────────────────────────────
# A pull or git am that stopped half-way leaves git without a branch: a commit made now would sit on a half-finished history.
G=$(git rev-parse --git-dir)
if [ -d "$G/rebase-merge" ] || [ -d "$G/rebase-apply" ] || [ -f "$G/MERGE_HEAD" ] || ! git symbolic-ref -q HEAD >/dev/null; then
    echo "Stopped: git is in the middle of a rebase, merge or git am, or not on a branch. Nothing was changed."
    echo "Look at 'git status'. To give up what is half-done:  git rebase --abort   (or  git am --abort)"
    exit 1
fi

# ── Auto-increment patch version from latest git tag ────────────────────────
if [ -n "$FORCE_VER" ]; then
    NEW_VER="$FORCE_VER"
else
    LATEST=$(git tag --sort=-v:refname | grep '^v' | head -1)
    if [ -z "$LATEST" ]; then
        LATEST="v1.0.0"
    fi
    VER="${LATEST#v}"
    MAJOR=$(echo "$VER" | cut -d. -f1)
    MINOR=$(echo "$VER" | cut -d. -f2)
    PATCH=$(echo "$VER" | cut -d. -f3)
    PATCH=$((PATCH + 1))
    NEW_VER="$MAJOR.$MINOR.$PATCH"
fi
TAG="v$NEW_VER"

echo "┌─────────────────────────────────────────┐"
echo "  lmepisowifi release helper"
echo "  Message : $MSG"
echo "  Version : $TAG"
[ $SKIP = 0 ] || echo "  WITHOUT THE TESTS (--skip-checks)"
echo "└─────────────────────────────────────────┘"
echo ""

# ── Confirm ──────────────────────────────────────────────────────────────────
printf "Proceed? [y/N] "
read -r CONFIRM
case "$CONFIRM" in
    y|Y) ;;
    *) echo "Aborted."; exit 0 ;;
esac
echo ""
find ./ -type f \( -name "*.cgi" -o -name "*.sh" \) -exec chmod +x {} +
chmod +x ./www2/tool/*
# ── Stage and commit ─────────────────────────────────────────────────────────
echo "► Staging all changes..."
git add .

if git diff --cached --quiet; then
    echo "  No changes to commit — skipping commit step."
else
    echo "► Committing..."
    git commit -m "$MSG" -m "Co-Authored-By: Claude <noreply@anthropic.com>"
fi
echo ""

# ── Pull with rebase (avoids divergent branch errors) ────────────────────────
echo "► Pulling latest from GitHub..."
git pull --rebase origin main
echo ""

# ── Push main ────────────────────────────────────────────────────────────────
echo "► Pushing main branch..."
git push origin main
echo ""

# ── Tag and push — this is what triggers GitHub Actions to do the release ────
# DO NOT run gh release create here. The release.yml workflow handles:
#   building NodeMCU firmware, packing the tarball, computing sha256,
#   writing manifest.txt, committing it, and creating the GitHub Release.
# Running any of that here would race against the workflow and corrupt
# the manifest sha256.
if git tag | grep -q "^${TAG}$"; then
    echo "  Tag $TAG already exists locally — removing and recreating..."
    git tag -d "$TAG"
fi
echo "► Tagging $TAG..."
# The text in the tag tells GitHub to leave the tests out (checks.yml)
if [ $SKIP = 1 ]; then git tag -a "$TAG" -m "$TAG [skip-checks]"; else git tag "$TAG"; fi
git push origin "$TAG"
echo ""

echo "┌─────────────────────────────────────────┐"
echo "  Done! $TAG pushed to GitHub. It goes to the Dev channel only."
if [ $SKIP = 1 ]; then echo "  GitHub Actions is now building the release, without the tests."
else echo "  GitHub Actions tests it now and then builds the release (about 15 minutes)."
echo "  A red cross there means: a test failed and there is NO release. See tests/README.md"; fi
echo "  Tested on a spare and good?  ./release.sh promote stable"
echo "  Check: https://github.com/lmepisowifi/tmwim2-2050-g40/actions"
echo "└─────────────────────────────────────────┘"
