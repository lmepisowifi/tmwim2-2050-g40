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

# Portal branding config endpoint — no auth required
# Returns title/brand/logo/promos JSON for captive portal dynamic branding.
BB="busybox"
HDATA="/lmepisowifi/hotspot_data"
PCFG="$HDATA/portal.env"
PORTAL_TITLE="lmepisowifi"
PORTAL_BRAND="beta"
PORTAL_LOGO="/img/favicon.ico"
PORTAL_FOOTER="Your device is identified by MAC address. Vouchers are single-use."
[ -f "$PCFG" ] && . "$PCFG" 2>/dev/null

# Active portal theme id (same rule as portal_theme.sh: whitelisted, and the
# folder must exist). The page only uses it to tag <html data-lme-theme="...">
# so operator Custom CSS can target one theme; the look itself comes from
# portal_theme.sh. Kept out of portal.env on purpose — see portal_theme.sh.
PORTAL_THEME="default"
if [ -f "$HDATA/portal_theme" ]; then
    _pt=$($BB head -n1 "$HDATA/portal_theme" 2>/dev/null | $BB tr -cd 'a-z0-9_-' | $BB cut -c1-32)
    # legacy id (releases up to 1.5.70) -> current id; see portal_theme.sh
    [ "$_pt" = "pisofi" ] && _pt="banner-classic"
    [ -n "$_pt" ] && [ -f "/lmepisowifi/hotspot/themes/$_pt/theme.info" ] \
        && [ -f "/lmepisowifi/hotspot/themes/$_pt/theme.css" ] && PORTAL_THEME="$_pt"
fi

# Currency symbol shown next to amounts (coin window, rates table, toasts). One
# UTF-8 line in hotspot_data/portal_currency, kept out of portal.env on purpose
# (portal_set and the logo upload rewrite that file from scratch). Missing or
# empty = the peso sign. Set on www2 > Hotspot > Portal > Branding.
PORTAL_CURRENCY=""
[ -f "$HDATA/portal_currency" ] && PORTAL_CURRENCY=$($BB head -n1 "$HDATA/portal_currency" 2>/dev/null | $BB tr -d '\001-\037')
[ -n "$PORTAL_CURRENCY" ] || PORTAL_CURRENCY="₱"

esc_j() {
    case "$1" in
        *\\*|*\"*) printf '%s' "$1" | $BB sed 's/\\/\\\\/g; s/"/\\"/g' ;;
        *) printf '%s' "$1" ;;
    esac
}

# Cache-buster: append ?v=<mtime> to a URL so browsers refetch whenever the
# underlying file is replaced (filename stays the same on re-upload, so the
# mtime is what actually changes). $1 = filesystem path, $2 = URL to stamp.
bust() {
    _mt=$($BB stat -c %Y "$1" 2>/dev/null)
    [ -z "$_mt" ] && _mt=0
    printf '%s?v=%s' "$2" "$_mt"
}

# Auto-detect promo images promo1.* through promo5.*
PROMOS_JSON=""
for _n in 1 2 3 4 5; do
    for _e in jpg jpeg png gif webp; do
        _pf="/lmepisowifi/hotspot/img/promo${_n}.${_e}"
        if [ -f "$_pf" ]; then
            PROMOS_JSON="${PROMOS_JSON},\"$(bust "$_pf" "/img/promo${_n}.${_e}")\""
            break
        fi
    done
done

# Cache-bust the logo too (it can be replaced via the UI while keeping its name)
if [ -f "/lmepisowifi/hotspot${PORTAL_LOGO}" ]; then
    PORTAL_LOGO="$(bust "/lmepisowifi/hotspot${PORTAL_LOGO}" "$PORTAL_LOGO")"
fi

# Auto-detect audio files
BG_MUSIC=""
COIN_SOUND=""
INSERT_BG_MUSIC=""

for _e in ogg wav mp3; do
    if [ -f "/lmepisowifi/hotspot/audio/bg_music.${_e}" ]; then
        BG_MUSIC="$(bust "/lmepisowifi/hotspot/audio/bg_music.${_e}" "/audio/bg_music.${_e}")"
        break
    fi
done

for _e in ogg wav mp3; do
    if [ -f "/lmepisowifi/hotspot/audio/coin_sound.${_e}" ]; then
        COIN_SOUND="$(bust "/lmepisowifi/hotspot/audio/coin_sound.${_e}" "/audio/coin_sound.${_e}")"
        break
    fi
done

# NEW: Auto-detect insert coin background music
for _e in ogg wav mp3; do
    if [ -f "/lmepisowifi/hotspot/audio/insert_bg_music.${_e}" ]; then
        INSERT_BG_MUSIC="$(bust "/lmepisowifi/hotspot/audio/insert_bg_music.${_e}" "/audio/insert_bg_music.${_e}")"
        break
    fi
done

# "custom":true only while the operator's own page is in use: the built-in page then goes there (somebody opened it by its address)
CUSTOM_JSON=""
[ -f "$HDATA/custom_portal.on" ] && [ -s /lmepisowifi/hotspot/custom/index.html ] && CUSTOM_JSON=',"custom":true'

printf "Content-Type: application/json\r\nCache-Control: no-cache, no-store\r\n\r\n"
printf '{"title":"%s","brand":"%s","logo":"%s","promos":[%s],"bg_music":"%s","coin_sound":"%s","insert_bg_music":"%s","footer":"%s","theme":"%s","currency":"%s"%s}\n' \
    "$(esc_j "$PORTAL_TITLE")" \
    "$(esc_j "$PORTAL_BRAND")" \
    "$(esc_j "$PORTAL_LOGO")" \
    "${PROMOS_JSON#,}" \
    "$(esc_j "$BG_MUSIC")" \
    "$(esc_j "$COIN_SOUND")" \
    "$(esc_j "$INSERT_BG_MUSIC")" \
    "$(esc_j "$PORTAL_FOOTER")" \
    "$PORTAL_THEME" \
    "$(esc_j "$PORTAL_CURRENCY")" "$CUSTOM_JSON"
