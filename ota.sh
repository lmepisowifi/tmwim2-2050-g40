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

# ============================================================
# ota.sh — GitHub-based OTA updater for lmepisowifi
# RTL9607C ONT | rootfs = squashfs (ro) | /lmepisowifi = ubifs (rw)
# Metadata (manifest + changelog) is fetched through the jsDelivr CDN
# (cdn.jsdelivr.net/gh/...) instead of raw.githubusercontent.com to avoid
# GitHub's raw-file rate limit (HTTP 429). See cdnify()/fetch() below. The
# release tarball itself still comes from GitHub Releases (jsDelivr does not
# serve release binaries) and its sha256 is always verified.
#
# This is a FILE-SYNC OTA (not a firmware flash): it downloads a release
# tarball from GitHub, verifies its sha256, atomically swaps the app trees
# under /lmepisowifi, restarts the portal + admin httpd + hotspot watchdog,
# health-checks them, and auto-rolls-back if anything is unhealthy.
#
# Usage:
#   ota.sh check           # print JSON: current/latest/update_available/notes
#   ota.sh apply [VERSION] # download+verify+swap+restart (VERSION optional = latest)
#   ota.sh rollback        # restore the previous version kept from the last apply
#   ota.sh cron            # scheduled check; notify, and apply if OTA_AUTO=1
#   ota.sh status          # print the current status token
#   ota.sh get_channel | set_channel stable|dev|lts   # which releases this router follows (OTA_CHANNEL)
#   ota.sh get_insecure_tls | set_insecure_tls 0|1   # HTTPS cert check off/on (OTA_INSECURE_TLS)
#
# Only uses tools present on the device: wget(GNU), sha256sum, tar, gzip,
# sed, awk, grep, mv, cp, rm, mkdir.
# ============================================================

# System > System Log (does nothing while the log is off)
[ -f /lmepisowifi/www2/sh/syslog.sh ] && . /lmepisowifi/www2/sh/syslog.sh || { log_to() { :; }; log_on() { return 1; }; }

ROOT="/lmepisowifi"
ENV_FILE="$ROOT/ota.env"
VERSION_FILE="$ROOT/VERSION"
STAGE="$ROOT/.ota_stage"          # MUST be on the same fs as ROOT (ubifs) for atomic mv
BAK_SUFFIX=".ota_old"             # <component>.ota_old kept for rollback
DL="/tmp/ota"                     # downloads live in RAM (ramfs) — no flash wear
LOG="/tmp/ota.log"
STATUS_FILE="/tmp/ota_status"
LOCK="/tmp/ota.lock"
JOB="$ROOT/.ota_job"          # "update VERSION" or "rollback" while the parts are being exchanged: a power cut leaves it, and the next check goes on
BB="busybox"

# Components (top-level items) delivered by a release and swapped wholesale.
# Runtime state (hotspot_data/, globals.env, ota.env) is NOT in the payload,
# so it is never touched. User-customised files that live *inside* a replaced
# component are listed in PRESERVE below and carried across the swap.
# defaults.env is a tracked component: it holds canonical default values and is
# replaced on every update. globals.env (user settings) is NOT a component, so
# it is preserved; lmehspt.sh's seed_globals() merges any new default keys into
# it on boot after the swap.
# defaults.ota.env is the same idea for ota.env: shipped defaults for the OTA /
# module / sound-download keys, sourced BEFORE the preserved, device-local
# ota.env (which therefore always wins). Nothing is seeded into ota.env.
# NOTE: a device whose OLD ota.sh does not list defaults.ota.env won't get it
# from the swap that delivers this ota.sh (the old script is the one running
# the swap); it arrives with the next update. Until then every script
# falls back to the same values hard-coded in its own config block.
# sch, iptables = kernel modules insmod'ed by lmehspt.sh (sch/sch_fq_codel.ko
# and sch/sch_cake.ko for the QoS qdisc, iptables/xt_hl.ko for anti-tether's
# `-m ttl` match). sch/ also holds a bundled iproute2 `tc` (sch/tc) that
# lmehspt.sh runs only when the firmware's own tc cannot create a cake qdisc.
# Swapped like any other component; a bundle that predates one simply logs
# "skip <name> (not in bundle)", and rollback only restores components that
# have a .ota_old backup. A device whose OLD ota.sh doesn't list "iptables"
# yet won't get it from the base swap that delivers this ota.sh - it arrives
# moments later via module_ctl.sh auto_update (the hotspot module bundle ships
# it too), and lmehspt.sh just uses its original fallbacks until then.
COMPONENTS="hotspot www2 lmehspt.sh ota.sh defaults.env defaults.ota.env startup.sh module_ctl.sh sch iptables"
# NOTE: portal images (hotspot/img/promo1..5.* and portal_logo.*) are NOT
# listed here as fixed paths, because hotspot.cgi lets the admin upload any
# of jpg/jpeg/png/ico/gif/webp per slot — a fixed "promo1.jpg" entry would
# silently fail to match a "promo1.png" upload. See the glob-based preserve
# step below (preserve_portal_images) instead.
# www2/tailscale.html + www2/cgi-bin/tailscale.cgi: the tailscale MODULE's own
# www2 files. The base bundle deliberately excludes them (see release.yml) so
# a device that never opted into the module doesn't get a Tailscale page it
# can't use — module_ctl.sh install lays them down instead. But "www2" above
# is still swapped wholesale on every base OTA, and the freshly-downloaded
# bundle's www2 never contains these two files, so without preserving them
# here a device that HAS the module installed loses the page + its cgi to
# every base update (nav.js still shows "Tailscale", since that reads the
# module's install state, not these files — hence the page 404ing while the
# nav item stays). reconcile() doesn't catch this either: tailscale's sentinel
# is the daemon binary (tailscale/tailscaled-small), which lives outside www2
# and is untouched by this swap, so reconcile never sees these two as
# missing. On a device that never installed the module, $ROOT/$rel doesn't
# exist, so the preserve loop below is a no-op for both — they only get
# carried forward when they were actually there to begin with.
# www2/data/nodemcu_iface.json + www2/data/nodemcu_ifaces.txt: the coin-slot
# NodeMCU Wi-Fi-sync toggle(s). Missing from here originally, which caused a
# real bug: a device on the old single-switch build stores its on/off state
# in nodemcu_iface.json; the multi-unit release wholesale-swaps www2 without
# preserving it, so wlanbasic.cgi's nm_migrate_legacy_bind() finds nothing to
# migrate and every unit silently defaults to sync-off, even if the admin had
# it on. And once migrated, the new per-unit nodemcu_ifaces.txt was equally
# unpreserved, so the very next OTA after that would have reset it AGAIN.
# Both are now carried across every swap like dashboard_layout.json above.
# www2/data/br0_static.env: the default gateway / DNS Quick Setup saves for a
# static-IP Access Point or Extender (sh/br0static.sh re-applies it at boot).
# Device-owned, never shipped in the repo, so without this line the next OTA
# would silently drop the route and the device would lose internet access.
# www2/acs.html + www2/cgi-bin/acs.cgi: the same for the module "Access Points", and the two doom files for the module "Doom".
PRESERVE="www2/data/dashboard_layout.json www2/data/nodemcu_iface.json www2/data/nodemcu_ifaces.txt www2/data/merged_ssid.json www2/data/br0_static.env www2/uploads hotspot/audio www2/tailscale.html www2/cgi-bin/tailscale.cgi www2/acs.html www2/cgi-bin/acs.cgi www2/doom.html www2/cgi-bin/doom.cgi"

# ---- config ----------------------------------------------------------------
OTA_REPO=""
OTA_BRANCH="main"
OTA_MANIFEST_URL=""
OTA_CHANGELOG_URL=""
OTA_AUTO="0"
OTA_CACERT="$ROOT/cacert.pem"      # operator-supplied bundle (optional override)
OTA_INSECURE_TLS="0"               # 1 = skip HTTPS certificate verification (escape hatch, NOT recommended)
OTA_NOTIFY="1"
OTA_CHANNEL="stable"               # stable, dev (every release at once) or lts (changes rarely)
OTA_NODEMCU="1"                    # 1 = also push firmware to the coin-slot NodeMCU
# Shipped defaults (defaults.ota.env), then device-local overrides (ota.env).
[ -f "$ROOT/defaults.ota.env" ] && . "$ROOT/defaults.ota.env"
[ -f "$ENV_FILE" ] && . "$ENV_FILE"
# Fall back to the CA bundle that ships inside www2 (refreshed by every OTA).
# Before this, no bundle was shipped anywhere, so every device silently ran
# wget with --no-check-certificate: an on-path attacker could serve a forged
# manifest AND a matching tarball and get root code execution via OTA.
[ -f "$OTA_CACERT" ] || OTA_CACERT="$ROOT/www2/sh/cacert.pem"

# ---- helpers ---------------------------------------------------------------
log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*" >> "$LOG"; log_to update notice "$*"; }
set_status() { printf '%s' "$1" > "$STATUS_FILE"; }
now_ver() { [ -f "$VERSION_FILE" ] && tr -d ' \t\r\n' < "$VERSION_FILE" || echo "0.0.0"; }

notify() {
    [ "$OTA_NOTIFY" = "1" ] || return 0
    [ -f "$ROOT/www2/sh/notify.sh" ] || return 0
    ( sh "$ROOT/www2/sh/notify.sh" "$1" >/dev/null 2>&1 </dev/null & )
}

# notify_once VERSION TEXT: the check comes every 6 hours, the same failure of the same version is told once
notify_once() {
    _no="$ROOT/hotspot_data/.ota_failed"
    [ "$(cat "$_no" 2>/dev/null)" = "$1 $2" ] && return 0
    printf '%s\n' "$1 $2" > "$_no" 2>/dev/null; notify "$2"
}

# The Telegram bot's boot line (www2/sh/startup.sh) as older releases wrote it runs hotspot/notify.sh, which is gone once the
# Hotspot module is uninstalled. merge_startup_markers carries that line over an update as it is, so it is rewritten here.
fix_bot_boot_line() {
    _FBL="$ROOT/www2/sh/startup.sh"
    grep -q '^( /lmepisowifi/hotspot/notify.sh --bot-autostart ) &' "$_FBL" 2>/dev/null || return 0
    sed 's#^( /lmepisowifi/hotspot/notify.sh --bot-autostart ) &#( sh /lmepisowifi/www2/sh/notify.sh --bot-autostart ) \&#' "$_FBL" > "$_FBL.tmp" \
        && [ -s "$_FBL.tmp" ] && chmod 755 "$_FBL.tmp" && mv "$_FBL.tmp" "$_FBL" || rm -f "$_FBL.tmp"
}

# The admin switched the hotspot off on Hotspot > Controls (globals.env keeps that, see hotspot_stop in hotspot.cgi). It must stay off after an update.
hotspot_stopped() {
    grep -Eq '^HOTSPOT_ENABLED="?0"?[[:space:]]*$' "$ROOT/globals.env" 2>/dev/null
}

# Is the hotspot module installed? Hotspot is an optional module (see
# module_ctl.sh); when an operator uninstalls it, reconcile deletes hotspot/,
# lmehspt.sh, sch/ and iptables/ after every base swap. Anything in this script
# that reads, re-creates or restarts those paths must check this first, or it
# either does nothing useful or quietly resurrects a half-installed hotspot/
# directory (which module_ctl.sh's files_present() then counts as "installed").
# Same fail-open default as startup.sh's hotspot-launch gate: a missing
# module_ctl.sh can't answer, so assume installed rather than skip real work.
hotspot_on() {
    [ ! -x "$ROOT/module_ctl.sh" ] || "$ROOT/module_ctl.sh" is-active hotspot >/dev/null 2>&1
}

# ---- one-time repo migration (lmepisowifi/lmepisowifi -> lmepisowifi/tmwim2-2050-g40) ----
# ota.env is device-local and NEVER touched by an update (see its own header),
# so a bare GitHub rename would leave every already-deployed device pointing
# at the old OWNER/REPO forever — OTA_MANIFEST_URL/OTA_CHANGELOG_URL are
# separately hardcoded full URLs there too, not derived from OTA_REPO at
# runtime. This self-heals it the first time a migrated ota.sh runs: rewrite
# all three repo-baked keys in ota.env in place, atomically (same
# mktemp+sed+mv pattern do_set_auto() uses further down). Once OTA_REPO no
# longer matches OLD_REPO this block is a permanent no-op, so it's safe to
# leave in place after the migration is done.
OLD_REPO="lmepisowifi/lmepisowifi"
NEW_REPO="lmepisowifi/tmwim2-2050-g40"
if [ "$OTA_REPO" = "$OLD_REPO" ] && [ -f "$ENV_FILE" ]; then
    _tmp=$(mktemp /tmp/ota.env.XXXXXX)
    sed -e "s#^OTA_REPO=.*#OTA_REPO=\"$NEW_REPO\"#" \
        -e "s#cdn\.jsdelivr\.net/gh/${OLD_REPO}@#cdn.jsdelivr.net/gh/${NEW_REPO}@#g" \
        "$ENV_FILE" > "$_tmp" && mv "$_tmp" "$ENV_FILE"
    . "$ENV_FILE"
    log "migrated ota.env: OTA_REPO $OLD_REPO -> $NEW_REPO"
fi

# ---- release channel --------------------------------------------------------
# Stable is the manifest that every router always knew (OTA_MANIFEST_URL), the others are beside it in channels/<name>/. Anything else than the
# two names, a missing or damaged setting included, is stable. sound_ctl.sh keeps using OTA_MANIFEST_URL: the sounds have no channels.
case "$OTA_CHANNEL" in dev|lts) ;; *) OTA_CHANNEL=stable ;; esac
CH_BASE="${OTA_MANIFEST_URL%/manifest.txt}/channels"
if [ "$OTA_CHANNEL" != stable ] && [ -n "$OTA_MANIFEST_URL" ]; then OTA_MANIFEST_URL="$CH_BASE/$OTA_CHANNEL/manifest.txt"; fi

# JSON string escaper (backslash + double-quote only — enough for our fields).
json_esc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }

# Route GitHub raw-file URLs through the jsDelivr CDN to dodge
# raw.githubusercontent.com's rate limit (HTTP 429). jsDelivr caches raw repo
# files globally and does not rate-limit like GitHub raw does.
#   https://raw.githubusercontent.com/OWNER/REPO/REF/PATH
#     -> https://cdn.jsdelivr.net/gh/OWNER/REPO@REF/PATH
# Only raw.githubusercontent.com is rewritten. Release-asset URLs
# (github.com/.../releases/download/...) are left untouched because jsDelivr's
# /gh/ endpoint does NOT serve GitHub release binaries, and those downloads are
# not subject to the raw rate limit anyway.
cdnify() { # cdnify <url> -> prints CDN url (or the original url unchanged)
    case "$1" in
        https://raw.githubusercontent.com/*)
            _rest=${1#https://raw.githubusercontent.com/}
            _owner=$(echo "$_rest" | cut -d/ -f1)
            _repo=$(echo  "$_rest" | cut -d/ -f2)
            _ref=$(echo   "$_rest" | cut -d/ -f3)
            _path=$(echo  "$_rest" | cut -d/ -f4-)
            if [ -n "$_owner" ] && [ -n "$_repo" ] && [ -n "$_ref" ] && [ -n "$_path" ]; then
                echo "https://cdn.jsdelivr.net/gh/${_owner}/${_repo}@${_ref}/${_path}"
            else
                echo "$1"
            fi
            ;;
        *) echo "$1" ;;
    esac
}

# ── DNS guard ───────────────────────────────────────────────────────────────
# Every download needs name resolution, but the public-DNS fallback (1.1.1.1 /
# 8.8.8.8 in /etc/resolv.conf) used to exist only inside the hotspot module's
# watchdog. With hotspot uninstalled, a reboot left the vendor resolver alone
# and updates / module installs could no longer download anything.
# www2/sh/ensure_dns.sh adds the fallback only if the host being fetched really
# does not resolve. Checked once per host per run, never changes the download's
# return code, and a missing helper is simply skipped.
DNS_HELPER="$ROOT/www2/sh/ensure_dns.sh"
_DNS_SEEN=""
dns_guard() { # dns_guard <url>
    [ -f "$DNS_HELPER" ] || return 0
    _dgh=${1#https://}; _dgh=${_dgh%%/*}; _dgh=${_dgh%%:*}
    case " $_DNS_SEEN " in *" $_dgh "*) return 0 ;; esac
    _DNS_SEEN="$_DNS_SEEN $_dgh"
    sh "$DNS_HELPER" "$_dgh" || log "dns_guard: $_dgh does not resolve (no internet, or DNS is broken beyond the public-resolver fallback)"
    return 0
}

# wget wrapper: HTTPS-only, retries, timeouts, writable -O target, cert handling.
# Backgrounded + progress-polled: some ISPs black-hole (rather than refuse)
# traffic to specific GitHub-adjacent hosts — e.g. release-assets.
# githubusercontent.com, the Fastly-anycast host GitHub Release downloads
# redirect through — and DNS/TCP hangs there aren't always bound cleanly by
# -T/-t alone. This kills only on a genuine stall (output file not growing
# for 60s), so a slow-but-working transfer on a bad link still completes.
# sleep/kill/wait are already used elsewhere in this script, so this adds
# no new tool dependency.
fetch() { # fetch <url> <outfile>
    _u=$(cdnify "$1")
    dns_guard "$_u"
    _wf="--https-only -t 3 -T 30 --retry-connrefused -U lmepisowifi-ota"
    if [ "$OTA_INSECURE_TLS" = "1" ]; then
        _wf="$_wf --no-check-certificate"
    elif [ -f "$OTA_CACERT" ]; then
        _wf="$_wf --ca-certificate=$OTA_CACERT"
    else
        # One-time bootstrap only: a device that predates the shipped CA
        # bundle has nothing to verify against until this very update lands.
        log "WARNING: no CA bundle installed - HTTPS certificate NOT verified for $_u"
        _wf="$_wf --no-check-certificate"
    fi
    mkdir -p "$(busybox dirname "$2")" 2>/dev/null
    : > "$2" 2>/dev/null
    wget $_wf -q -O "$2" "$_u" &
    _fw_pid=$!
    # Stall watch runs as its own background process so the common case
    # (wget finishes on its own) is a plain blocking `wait` below with no
    # added latency — this used to poll in the foreground with a flat 5s
    # floor on every call, which is not what we want. This process just
    # kills wget after 60s of no growth in the output file; it never
    # touches fetch()'s own return value.
    ( _fw_stall=0; _fw_last=-1
      while kill -0 "$_fw_pid" 2>/dev/null; do
          sleep 5
          kill -0 "$_fw_pid" 2>/dev/null || exit 0
          _fw_now=$(wc -c < "$2" 2>/dev/null); _fw_now=${_fw_now:-0}
          if [ "$_fw_now" = "$_fw_last" ]; then
              _fw_stall=$((_fw_stall + 5))
          else
              _fw_stall=0
          fi
          _fw_last="$_fw_now"
          if [ "$_fw_stall" -ge 60 ]; then
              kill -9 "$_fw_pid" 2>/dev/null
              log "fetch: killed stalled wget (no progress 60s) — $_u"
              exit 0
          fi
      done
    ) &
    _fw_watch=$!
    wait "$_fw_pid"
    _fw_rc=$?
    kill "$_fw_watch" 2>/dev/null
    wait "$_fw_watch" 2>/dev/null
    # wget exit 5 = TLS certificate verification failure. Say so plainly (the
    # most common benign cause is a device clock that has not synced yet), and
    # never retry insecurely on our own.
    [ "$_fw_rc" -eq 5 ] && log "fetch: TLS certificate verification FAILED for $_u (bundle: $OTA_CACERT) - refusing to continue; check the device clock"
    return $_fw_rc
}

# Ensure hotspot/img/favicon.ico exists, fetching the repo's default from
# GitHub (via the same jsDelivr-cdnified raw-file path as the manifest) when
# it's missing. favicon.ico is the default PORTAL_LOGO target (see
# hotspot/cgi-bin/portal_config.sh) and is not part of PRESERVE's glob-rescue
# fallback path, so a device that never had one locally — a fresh install, or
# one whose hotspot.ota_old backup also lacked it — would otherwise be stuck
# without a tab icon / card header logo until an admin uploads one manually.
# Called from self_heal(), so it runs on every apply AND every 6-hour cron
# tick; safe to call anytime since it's a strict no-op once the file exists,
# and any download failure just leaves it missing to retry next tick.
ensure_default_favicon() {
    hotspot_on || return 0    # module uninstalled: don't re-create hotspot/img
    [ -e "$ROOT/hotspot/img/favicon.ico" ] && return 0
    [ -n "$OTA_REPO" ] || return 0
    # The favicon only serves the hotspot portal. On a device without the hotspot
    # module (e.g. a fresh install from lmepisowifi-default.tar.gz) fetching it
    # would recreate hotspot/, which module_ctl.sh's files_present() reads as
    # "hotspot files are here" and then deletes again on the next reconcile.
    [ -x "$ROOT/module_ctl.sh" ] && ! "$ROOT/module_ctl.sh" is-active hotspot >/dev/null 2>&1 && return 0
    _fi_branch="${OTA_BRANCH:-main}"
    _fi_url="https://raw.githubusercontent.com/$OTA_REPO/$_fi_branch/hotspot/img/favicon.ico"
    _fi_tmp="$DL/favicon.ico.tmp"
    mkdir -p "$DL"
    if fetch "$_fi_url" "$_fi_tmp" && [ -s "$_fi_tmp" ]; then
        # Guard against a CDN/GitHub error page (HTML) saved with HTTP 200 —
        # same class of check used for the manifest in do_check(). A real
        # favicon.ico is binary and won't match this text pattern.
        if grep -Eqi '<html|rate.limit|Too Many Requests|404: Not Found' "$_fi_tmp" 2>/dev/null; then
            log "ensure_default_favicon: fetch returned an error page — leaving favicon.ico missing (will retry)"
            rm -f "$_fi_tmp"
            return 1
        fi
        mkdir -p "$ROOT/hotspot/img"
        mv "$_fi_tmp" "$ROOT/hotspot/img/favicon.ico"
        log "ensure_default_favicon: fetched default favicon.ico from GitHub ($OTA_REPO@$_fi_branch)"
        notify "OTA: restored the default portal favicon from GitHub"
        return 0
    fi
    rm -f "$_fi_tmp"
    log "ensure_default_favicon: could not fetch default favicon.ico (will retry next cron tick)"
    return 1
}

# Same class of gap as ensure_default_favicon(), but for module_ctl.sh itself.
# module_ctl.sh is a brand-new top-level component (introduced alongside the
# www2 Modules page) — it has no .ota_old backup to rescue from like the
# startup.sh markers or portal images above, because it never existed in any
# prior release. The OLD ota.sh that ran THIS delivering update doesn't have
# "module_ctl.sh" in its COMPONENTS list yet, so even though the downloaded
# bundle contains it, that old swap loop never lays it down — it's simply
# dropped when $STAGE is cleared. Fetching it directly from GitHub (same
# idiom as the favicon) sidesteps needing another release: called from
# self_heal(), so a device nobody can walk up to heals itself within one
# cron tick, and both the Modules page (modules.cgi hard-requires this file)
# and startup.sh's hotspot-launch gate (STEP 1.5, "is-active hotspot") start
# working again without waiting on a new version.
ensure_module_ctl() {
    [ -x "$ROOT/module_ctl.sh" ] && return 0
    [ -n "$OTA_REPO" ] || return 0
    _mc_branch="${OTA_BRANCH:-main}"
    _mc_url="https://raw.githubusercontent.com/$OTA_REPO/$_mc_branch/module_ctl.sh"
    _mc_tmp="$DL/module_ctl.sh.tmp"
    mkdir -p "$DL"
    if fetch "$_mc_url" "$_mc_tmp" && [ -s "$_mc_tmp" ]; then
        # Same error-page guard as ensure_default_favicon: a shell script this
        # size won't ever legitimately match these patterns.
        if grep -Eqi '<html|rate.limit|Too Many Requests|404: Not Found' "$_mc_tmp" 2>/dev/null; then
            log "ensure_module_ctl: fetch returned an error page — leaving module_ctl.sh missing (will retry)"
            rm -f "$_mc_tmp"
            return 1
        fi
        mv "$_mc_tmp" "$ROOT/module_ctl.sh"
        chmod +x "$ROOT/module_ctl.sh"
        log "ensure_module_ctl: fetched module_ctl.sh from GitHub ($OTA_REPO@$_mc_branch) — a pre-fix OTA run never delivered it"
        notify "OTA: restored module_ctl.sh — a previous update failed to deliver it; the Modules page and hotspot autostart work again"
        # First run on this device: persist install state immediately. list/status
        # already fall back to migrate_installed() on the fly, but reconcile makes
        # it durable right away instead of only for this one request.
        "$ROOT/module_ctl.sh" reconcile >/dev/null 2>&1
        return 0
    fi
    rm -f "$_mc_tmp"
    log "ensure_module_ctl: could not fetch module_ctl.sh (will retry next cron tick)"
    return 1
}

# Same class of gap as ensure_default_favicon()/ensure_module_ctl(), but for
# the tailscale MODULE's own www2 files (www2/tailscale.html +
# www2/cgi-bin/tailscale.cgi). PRESERVE (above) stops a device from losing
# them to any FUTURE base OTA, but that's no help to a device that already
# lost both to an older do_apply() before PRESERVE covered this — and
# there's no .ota_old backup left to rescue from like the startup.sh
# markers or portal images get, because do_apply() rotates those backups
# away on every subsequent run. Reinstalling the module is the only way
# back for a device already in that state, so hand it to module_ctl.sh,
# which already knows how to fetch+verify+lay its files down again. Same
# "heals within one cron tick, no reboot, no visit to the Modules page
# needed" idiom as ensure_module_ctl.
ensure_module_www2() {
    [ -x "$ROOT/module_ctl.sh" ] || return 0
    for _em in tailscale acs doom; do
        "$ROOT/module_ctl.sh" is-active $_em >/dev/null 2>&1 || continue
        [ -f "$ROOT/www2/$_em.html" ] && [ -f "$ROOT/www2/cgi-bin/$_em.cgi" ] && continue
        log "ensure_module_www2: $_em installed but www2 page/cgi missing — reinstalling module"
        if "$ROOT/module_ctl.sh" install $_em >/dev/null 2>&1 && [ -f "$ROOT/www2/$_em.html" ] && [ -f "$ROOT/www2/cgi-bin/$_em.cgi" ]; then
            log "ensure_module_www2: restored www2/$_em.html + cgi-bin/$_em.cgi"
            case $_em in tailscale) _en=Tailscale ;; doom) _en=Doom ;; *) _en="Access Points" ;; esac
            notify "OTA: restored the $_en page — an earlier update had removed it"
        else log "ensure_module_www2: reinstall of $_em failed (will retry next cron tick)"; fi
    done
    return 0
}

# parse a key=value line from the manifest (strips CR)
mval() { sed -n "s/^$1=//p" "$DL/manifest.txt" | tr -d '\r' | head -1; }

# SECURITY: pin a download url to our own repo. Accepts either a GitHub
# Release asset or a jsDelivr-served file from the same repo tree
# (cdn.jsdelivr.net/gh/OWNER/REPO@...). Shared by do_apply() for both the
# primary url and the optional url_mirror, so the two allowlists can't
# drift apart.
_url_ok() {
    case "$1" in
        "https://github.com/$OTA_REPO/releases/download/"*) return 0 ;;
        "https://cdn.jsdelivr.net/gh/$OTA_REPO@"*) return 0 ;;
        *) return 1 ;;
    esac
}

# strictly-newer compare using dotted numeric fields: ver_gt A B  -> true if A>B
ver_gt() {
    _a="$1"; _b="$2"
    _i=1
    while [ "$_i" -le 4 ]; do
        _x=$(printf '%s' "$_a" | cut -d. -f$_i); _x=${_x:-0}
        _y=$(printf '%s' "$_b" | cut -d. -f$_i); _y=${_y:-0}
        # non-numeric guard
        case "$_x" in ''|*[!0-9]*) _x=0 ;; esac
        case "$_y" in ''|*[!0-9]*) _y=0 ;; esac
        [ "$_x" -gt "$_y" ] && return 0
        [ "$_x" -lt "$_y" ] && return 1
        _i=$((_i+1))
    done
    return 1
}

# ---- check -----------------------------------------------------------------
# Fetches the manifest and prints a JSON object. Returns 0 always (errors are
# reported inside the JSON so the CGI can render them).
do_check() {
    mkdir -p "$DL"
    _cur=$(now_ver)
    if [ -z "$OTA_MANIFEST_URL" ]; then
        printf '{"error":"OTA_MANIFEST_URL not set","current":"%s"}\n' "$(json_esc "$_cur")"
        return 0
    fi
    fetch "$OTA_MANIFEST_URL" "$DL/manifest.txt"; _frc=$?
    if [ "$_frc" -ne 0 ]; then
        if [ "$_frc" -eq 5 ]; then
            # wget exit 5 = TLS certificate verification failed (see fetch()).
            # Name it, so the admin knows about the "Skip certificate check" switch.
            printf '{"error":"HTTPS certificate check failed - the device clock is probably wrong. Fix the time, or turn on Skip certificate check below","current":"%s"}\n' "$(json_esc "$_cur")"
        elif grep -Eqi 'rate.limit|Too Many Requests|terms.*service' "$DL/manifest.txt" 2>/dev/null; then
            printf '{"error":"update server rate limited - wait a few minutes and try again","current":"%s"}\n' "$(json_esc "$_cur")"
        else
            printf '{"error":"could not reach update server (jsDelivr/GitHub)","current":"%s"}\n' "$(json_esc "$_cur")"
        fi
        return 0
    fi
    # Guard: the CDN/GitHub may return an error body with HTTP 200 (wget exits 0
    # but the file is an error page, not a real manifest).
    if grep -Eqi 'rate.limit|Too Many Requests|terms.*service' "$DL/manifest.txt" 2>/dev/null; then
        printf '{"error":"update server rate limited - wait a few minutes and try again","current":"%s"}\n' "$(json_esc "$_cur")"
        return 0
    fi
    _lat=$(mval version)
    _url=$(mval url)
    _notes=$(mval notes)
    if [ -z "$_lat" ] || [ -z "$_url" ]; then
        printf '{"error":"manifest missing version/url","current":"%s"}\n' "$(json_esc "$_cur")"
        return 0
    fi
    if ver_gt "$_lat" "$_cur"; then _upd=true; else _upd=false; fi
    # ahead: after a change to a channel with a lower version. Nothing goes back by itself, the router waits until the channel is there
    if ver_gt "$_cur" "$_lat"; then _ahead=true; else _ahead=false; fi
    printf '{"current":"%s","latest":"%s","update_available":%s,"ahead":%s,"channel":"%s","notes":"%s"}\n' \
        "$(json_esc "$_cur")" "$(json_esc "$_lat")" "$_upd" "$_ahead" "$OTA_CHANNEL" "$(json_esc "$_notes")"
    return 0
}

# Block until a currently-running `ota.sh apply` has fully exited (its lock
# file is gone), or until the safety cap elapses. Only used by the self-
# relaunch at the end of do_apply(): that relaunch starts life while the
# *original* apply is still finishing up (restart_services/health_ok/
# sync_nodemcu/notify), and must not touch $DL/$STAGE — or run a second
# do_apply() — until the original process, and its lock, are completely gone.
_wait_for_unlock() {
    _wfu_i=0
    while [ -f "$LOCK" ] && [ "$_wfu_i" -lt 90 ]; do sleep 1; _wfu_i=$((_wfu_i + 1)); done
}

# ---- wait for a customer who is inserting coins ----------------------------
# Restarting the hotspot takes the portal away for some seconds. The coins are safe (coin_state_tidy in lmehspt.sh keeps the session), but the
# customer should not have to see that. A live session is a file without an extension that its page's polls keep touching. At most OTA_COIN_WAIT
# seconds (default 300), so a busy or stuck slot can't block an update.
coin_live() {
    [ -n "$($BB find /tmp/coin_sessions -type f ! -name '*.*' -mmin -2 2>/dev/null | $BB head -n 1)" ]
}
wait_for_coins() {
    coin_live || return 0
    set_status "waiting"; log "a customer is inserting coins — waiting"
    _wc_i=0
    while [ "$_wc_i" -lt "${OTA_COIN_WAIT:-300}" ]; do
        sleep 2; _wc_i=$((_wc_i + 2))
        coin_live || { log "coin slot free after ${_wc_i}s"; return 0; }
    done
    log "coin slot still busy after ${_wc_i}s — going on"
}

# ---- one run at a time ------------------------------------------------------
# True while an update or rollback runs, also its last part (coin slots, modules) after "success". A lock whose program is gone (it was killed) does not count.
ota_busy() {
    [ -f "$LOCK" ] || return 1
    _ob=$(tr -cd '0-9' < "$LOCK" 2>/dev/null)
    if [ -n "$_ob" ] && [ ! -d "/proc/$_ob" ]; then rm -f "$LOCK"; return 1; fi
    return 0
}
take_lock() {
    if ota_busy; then log "another OTA run is in progress — aborting"; return 1; fi
    if ! ( set -C; echo $$ > "$LOCK" ) 2>/dev/null; then
        log "another OTA run is in progress — aborting"; return 1
    fi
    trap 'rm -f "$LOCK"' EXIT
    # Typed in the web Terminal: the restart of the web server ends the Terminal, which must not end this in the middle
    trap '' HUP
}
# A portal sound that the admin removed stays removed, although the bundle ships a default for the slot (hotspot.cgi keeps the list)
_drop_cleared_audio() {   # AUDIO_DIR
    [ -f "$ROOT/hotspot_data/.audio_cleared" ] || return 0
    while read -r _dca; do
        case "$_dca" in ''|*[!a-z_]*) ;; *) rm -f "${1:?}/${_dca:?}".* 2>/dev/null ;; esac
    done < "$ROOT/hotspot_data/.audio_cleared"
}
# _carry_custom WWW2 HOTSPOT DEST — the operator's own files out of these two folders into DEST/www2 and DEST/hotspot. 1 = a copy failed (flash full)
_carry_custom() {
    for rel in $PRESERVE; do
        case "$rel" in www2/*) _cc_s="$1/${rel#www2/}" ;; *) _cc_s="$2/${rel#hotspot/}" ;; esac
        if [ -e "$_cc_s" ]; then
            mkdir -p "$3/$(busybox dirname "$rel")"
            # Audio needs slot-aware copying: the bundle ships coin_sound.mp3 and
            # insert_bg_music.mp3 as defaults. A plain cp -a merge leaves the
            # bundle's .mp3 alongside a user-uploaded .ogg, and portal_config.sh
            # checks mp3 first — so the user's custom audio is silently ignored.
            # Fix: for each audio file the user has, remove any same-slot file
            # (regardless of extension) that the bundle already placed in the stage
            # before copying, so only the user's version survives.
            if [ "$rel" = "hotspot/audio" ]; then
                mkdir -p "$3/hotspot/audio"
                for _af in "$_cc_s"/*; do
                    [ -e "$_af" ] || continue
                    _abase=$(basename "$_af")
                    _aslot="${_abase%.*}"
                    rm -f "${3:?}/hotspot/audio/${_aslot}".* 2>/dev/null
                    cp -a "$_af" "$3/hotspot/audio/" 2>/dev/null || return 1
                    log "  preserving audio $_abase"
                done
                _drop_cleared_audio "$3/hotspot/audio"
            else
                cp -a "$_cc_s" "$3/$(busybox dirname "$rel")/" 2>/dev/null || return 1
            fi
        fi
    done
    # Portal carousel images (promo1..5.<ext>) and the portal logo
    # (portal_logo.<ext>) can be any of jpg/jpeg/png/ico/gif/webp (see
    # hotspot.cgi action=portal_upload), so preserve them by glob rather
    # than by fixed filename — a fixed "promo1.jpg" entry misses a
    # "promo1.png" upload entirely and it gets replaced by whatever (or
    # nothing) the new release ships in hotspot/img/.
    # favicon.ico is the default PORTAL_LOGO target; include it explicitly
    # so a user-customised favicon survives the hotspot component swap.
    if [ -d "$2/img" ]; then
        mkdir -p "$3/hotspot/img"
        for f in "$2"/img/promo[1-5].* "$2"/img/portal_logo.* "$2/img/favicon.ico"; do
            [ -e "$f" ] || continue
            cp -a "$f" "$3/hotspot/img/" 2>/dev/null || return 1
            log "  preserving portal image $(basename "$f")"
        done
    fi
    return 0
}
# What self_heal would find in this backup has been carried over: it must not bring a setting back that the admin removes later (see there)
_heal_mark_seen() {
    for _HMS in LAN_SPEEDS REBOOT_SCHED WAN_REPURPOSE TAILSCALE TELEGRAM_BOT TIMEZONE; do
        awk -v beg="# --- BEGIN_${_HMS} ---" -v end="# --- END_${_HMS} ---" '$0==beg { insec=1; next } $0==end { insec=0; next } insec { print }' \
            "$ROOT/www2$BAK_SUFFIX/sh/startup.sh" > "/tmp/ota_hms.$$" 2>/dev/null
        [ -s "/tmp/ota_hms.$$" ] && sha256sum "/tmp/ota_hms.$$" | awk '{ printf "%s", $1 }' > "$ROOT/.ota_heal_seen_${_HMS}"
        rm -f "/tmp/ota_hms.$$"
    done
}

# ---- apply -----------------------------------------------------------------
do_apply() {
    _want="$1"   # optional explicit version; default = manifest latest

    take_lock || return 1

    : > "$LOG"
    set_status "checking"
    log "OTA apply started (installed=$(now_ver))"
    mkdir -p "$DL"

    # Rescue anything a pre-fix ota.sh run left stranded in www2.ota_old/
    # hotspot.ota_old before the swap below clears those backups.
    self_heal

    if ! fetch "$OTA_MANIFEST_URL" "$DL/manifest.txt"; then
        set_status "failed"; log "ERROR: cannot fetch manifest"; return 1
    fi
    _lat=$(mval version); _url=$(mval url); _sum=$(mval sha256); _notes=$(mval notes)
    _murl=$(mval url_mirror)
    [ -n "$_want" ] && [ "$_want" != "$_lat" ] && {
        log "NOTE: requested $_want but manifest latest is $_lat — installing manifest version"
    }
    if [ -z "$_lat" ] || [ -z "$_url" ] || [ -z "$_sum" ]; then
        set_status "failed"; log "ERROR: manifest incomplete (need version/url/sha256)"; return 1
    fi
    # A power cut ended an update to another version than the one that is wanted now (the channel was changed, for example): its parts go back first
    _j=$(cat "$JOB" 2>/dev/null)
    case "$_j" in "update "*)
        if [ "${_j#update }" = "$(now_ver)" ]; then rm -f "$JOB"                 # everything was in place already
        elif ! ver_gt "$_lat" "$(now_ver)"; then
            log "the update to ${_j#update } was interrupted — putting $(now_ver) back"
            wait_for_coins; _ota_data_before_restore; _do_rollback_set "$COMPONENTS"; busybox sync 2>/dev/null; rm -f "$JOB"; restart_services
        fi ;;
    esac
    if ver_gt "$(now_ver)" "$_lat"; then
        set_status "failed"; log "this router has $(now_ver), the $OTA_CHANNEL channel is at $_lat — nothing was changed"; return 1
    fi
    # A page that was left open still has its button: installed again, the version before would be gone, and with it the way back
    if [ "$(now_ver)" = "$_lat" ]; then
        set_status "current"; log "this router has $_lat already — nothing was changed"; return 0
    fi
    if ! _url_ok "$_url"; then
        set_status "failed"; log "ERROR: refusing url outside repo (Releases or jsDelivr): $_url"; return 1
    fi

    set_status "downloading"; log "downloading $_lat"
    # Prefer the jsDelivr mirror when the manifest publishes one (url_mirror
    # is optional — older manifests simply don't have it, and mval() returns
    # empty, so this block is skipped entirely and behaviour is unchanged).
    # It's the same CDN path already relied on for manifest/favicon/
    # module_ctl.sh, and it sidesteps ISPs that black-hole the
    # release-assets.githubusercontent.com (Fastly) range that plain GitHub
    # Release downloads redirect through. Any failure — 404, unwarmed cache,
    # oversized file — falls straight back to the direct Release url below,
    # so nothing regresses when the mirror isn't available or isn't helping.
    _dl_ok=1
    if [ -n "$_murl" ] && _url_ok "$_murl"; then
        log "downloading via jsDelivr mirror"
        if fetch "$_murl" "$DL/bundle.tar.gz"; then
            _dl_ok=0
            # an error page or an old copy that came with "200 OK": ask GitHub itself
            [ "$(sha256sum "$DL/bundle.tar.gz" 2>/dev/null | awk '{print $1}')" = "$_sum" ] || { _dl_ok=1; log "the mirror's file is not the right one — falling back to $_url"; }
        else
            log "mirror download failed — falling back to $_url"
        fi
    fi
    if [ "$_dl_ok" -ne 0 ] && ! fetch "$_url" "$DL/bundle.tar.gz"; then
        set_status "failed"; log "ERROR: download failed"; notify_once "$_lat" "OTA: download of $_lat failed"; return 1
    fi

    set_status "verifying"; log "verifying sha256"
    _got=$(sha256sum "$DL/bundle.tar.gz" 2>/dev/null | awk '{print $1}')
    if [ -z "$_got" ] || [ "$_got" != "$_sum" ]; then
        set_status "failed"
        log "ERROR: sha256 MISMATCH — want=$_sum got=${_got:-<empty>} — discarding download"
        rm -f "$DL/bundle.tar.gz"; notify_once "$_lat" "OTA: $_lat FAILED checksum (rejected)"; return 1
    fi

    set_status "staging"; log "extracting"
    # The version before the present one takes room for a whole version. When there is too little, it goes now instead of a moment later (never when
    # it is the only complete one, after a power cut)
    _untar() { rm -rf "${STAGE:?}"; mkdir -p "$STAGE"; tar -xzf "$DL/bundle.tar.gz" -C "$STAGE" 2>>"$LOG"; }
    if ! _untar; then
        if [ ! -f "$JOB" ] && [ -e "$ROOT/www2$BAK_SUFFIX" ]; then
            log "too little free flash — removing the backup of the previous version and trying again"
            for c in $COMPONENTS; do rm -rf "${ROOT:?}/${c:?}${BAK_SUFFIX:?}"; done; rm -f "$ROOT/VERSION$BAK_SUFFIX"; busybox sync 2>/dev/null
            _untar
        else false; fi
    fi
    if [ $? -ne 0 ]; then
        set_status "failed"; log "ERROR: extract failed"; rm -rf "${STAGE:?}"
        notify_once "$_lat" "OTA: $_lat not installed: it could not be unpacked, the router's flash is probably full"; return 1
    fi
    rm -f "$DL/bundle.tar.gz"      # /tmp is RAM
    # Some tarballs wrap everything in a single top dir — flatten if so.
    if [ ! -f "$STAGE/lmehspt.sh" ]; then
        _inner=$(find "$STAGE" -maxdepth 2 -name lmehspt.sh 2>/dev/null | head -1)
        [ -n "$_inner" ] && STAGE=$(busybox dirname "$_inner")
    fi
    # sanity-check the payload
    if [ ! -f "$STAGE/lmehspt.sh" ] || [ ! -d "$STAGE/www2" ] || [ ! -d "$STAGE/hotspot" ]; then
        set_status "failed"; log "ERROR: bundle missing expected files (lmehspt.sh/www2/hotspot)"
        notify_once "$_lat" "OTA: $_lat not installed: files are missing in the package"
        rm -rf "$STAGE"; return 1
    fi

    wait_for_coins

    # Carry user-customised files (inside replaced components) into the stage.
    log "preserving local customisations"
    if ! _carry_custom "$ROOT/www2" "$ROOT/hotspot" "$STAGE"; then
        set_status "failed"; log "ERROR: the settings and uploads could not be copied (flash full?) — nothing was changed"
        notify_once "$_lat" "OTA: $_lat not installed: not enough free flash to keep your uploads"; rm -rf "${STAGE:?}"; return 1
    fi

    # ---- atomic swap (rename within the same ubifs volume) ----
    # Data-based rates: save running data customers' balances before the old code is replaced (R3). Takes effect from the
    # second data-aware update on, because the ota.sh that runs this apply is the one already installed (spec 7.1 note 4).
    _ota_data_run flush
    # Into the new file before the swap: after it, a power cut left the settings of this file (WAN, reboot times, Tailscale, bot) empty.
    merge_startup_markers "$ROOT/www2/sh/startup.sh" "$STAGE/www2/sh/startup.sh"
    # The new files were written seconds ago and are still in RAM only; the renames below reach the flash before them. A power cut then left files with
    # the right names and nothing in them.
    busybox sync 2>/dev/null
    set_status "applying"; log "swapping components"
    # An update that a power cut ended here before: its backups are the real old version, and some parts are new already. They must not become "the old version"
    _cut=""; case "$(cat "$JOB" 2>/dev/null)" in update*) _cut=1 ;; esac
    [ -n "$_cut" ] || for c in $COMPONENTS; do rm -rf "${ROOT:?}/${c:?}${BAK_SUFFIX:?}"; done
    echo "update $_lat" > "$JOB"; busybox sync 2>/dev/null
    _swapped=""
    for c in $COMPONENTS; do
        if [ ! -e "$STAGE/$c" ]; then
            log "  skip $c (not in bundle)"; continue
        fi
        _aside=$BAK_SUFFIX; [ -n "$_cut" ] && [ -e "$ROOT/$c$BAK_SUFFIX" ] && { _aside=.ota_rb; rm -rf "${ROOT:?}/${c:?}.ota_rb"; }
        if aside "$c" "$_aside" && mv "$STAGE/$c" "$ROOT/$c"; then
            _swapped="$_swapped $c"; log "  swapped $c"; rm -rf "${ROOT:?}/${c:?}.ota_rb"
        else
            log "  ERROR swapping $c — rolling back"
            [ "$_aside" = "$BAK_SUFFIX" ] || rm -rf "${ROOT:?}/${c:?}.ota_rb"
            [ -n "$_cut" ] && _swapped=$COMPONENTS
            _do_rollback_set "$_swapped $c"; rm -f "$JOB"; set_status "rolledback"; rm -rf "${STAGE:?}"; return 1
        fi
    done
    chmod +x "$ROOT/lmehspt.sh" "$ROOT/ota.sh" "$ROOT/startup.sh" "$ROOT/module_ctl.sh" 2>/dev/null
    chmod +x "$ROOT"/hotspot/cgi-bin/*.sh "$ROOT"/www2/cgi-bin/* "$ROOT"/www2/sh/*.sh 2>/dev/null

    # Restore runtime-persisted WAN-repurpose/reboot-sched/LAN-speed settings
    # into the freshly-swapped www2/sh/startup.sh (see function comment).
    case "$_swapped" in *www2*) _heal_mark_seen; fix_bot_boot_line; : > "$ROOT/www2$BAK_SUFFIX/.ota_carried" ;; esac      # this script has carried all over

    # Re-assert module install/uninstall state after the swap: the base bundle
    # always ships the hotspot files, so a device that had the hotspot module
    # UNINSTALLED would otherwise silently get it back on every update. reconcile
    # removes the re-laid hotspot files again (keeping hotspot_data + settings)
    # when the saved state is "uninstalled", and is a no-op when it's installed.
    [ -x "$ROOT/module_ctl.sh" ] && "$ROOT/module_ctl.sh" reconcile >/dev/null 2>&1

    # record new version early so health-checked processes see it
    # (back up the old VERSION so a failed health check can restore it)
    cp -a "$VERSION_FILE" "$ROOT/VERSION$BAK_SUFFIX" 2>/dev/null
    printf '%s\n' "$_lat" > "$VERSION_FILE"
    busybox sync 2>/dev/null; rm -f "$JOB"

    # ---- restart services ----
    set_status "restarting"; log "restarting services"
    restart_services

    # ---- health check ----
    log "health check"
    if health_ok; then
        rm -rf "$STAGE"
        # Keep the previous version as *.ota_old (and VERSION.ota_old) so the
        # admin can MANUALLY roll back until the next update, which rotates
        # these backups (see "clear any stale backups" above).
        set_status "success"; log "OTA success — now on $_lat (previous version kept for rollback)"
        notify "OTA: updated to $_lat"
        # a running Telegram bot goes on with the old code until it is restarted (lmehspt.sh does this too, but only with a hotspot)
        [ -f "$ROOT/www2/sh/notify.sh" ] && sh "$ROOT/www2/sh/notify.sh" --bot-refresh >/dev/null 2>&1
        refresh_repurposed
        # Coin-slot firmware: version-gated, so a portal-only release that didn't
        # bump nodemcu_version is a no-op here. Never fails the portal OTA.
        sync_nodemcu

        # Installed modules (Tailscale, etc.) ship as separate tarballs from a
        # separate registry (modules.txt) and were previously only refreshed by
        # module_ctl.sh's own auto_update — which was wired ONLY into do_cron()'s
        # unconditional tail call. That left the far more common path — an admin
        # manually clicking Apply from the web UI, since OTA_AUTO defaults to "0"
        # and cron only notifies in that mode — with no way to trigger it: this
        # do_apply() run never happens inside do_cron() in that case, so an
        # installed module just sat on its old version until the next 6h cron
        # tick happened to land (or, coincidentally, a later release also
        # touched ota.sh, piggy-backing a do_cron relaunch below for unrelated
        # self-heal reasons). Call it directly here, mirroring sync_nodemcu just
        # above, so every successful apply — manual or automatic — refreshes
        # installed modules right away. Best-effort: never fails the portal OTA.
        [ -x "$ROOT/module_ctl.sh" ] && "$ROOT/module_ctl.sh" auto_update >> "$LOG" 2>&1

        # If THIS apply swapped in a different ota.sh, any new self-heal fixes it
        # carries (like ensure_module_ctl above) ran under the OLD script for
        # this apply's own self_heal call at the top — they don't take effect
        # until ota.sh executes again, normally up to a 6h wait for the next
        # cron tick. Skip the wait: relaunch the just-installed ota.sh's own
        # `cron` path (via _postapply_cron, which waits for this process's lock
        # to clear first) so it self-heals under its own new code right away.
        # Gated on ota.sh actually differing, so a release that doesn't touch
        # ota.sh doesn't do a pointless extra relaunch.
        if [ -f "$ROOT/ota.sh$BAK_SUFFIX" ]; then
            _pac_new=$(sha256sum "$ROOT/ota.sh" 2>/dev/null | awk '{print $1}')
            _pac_old=$(sha256sum "$ROOT/ota.sh$BAK_SUFFIX" 2>/dev/null | awk '{print $1}')
            if [ -n "$_pac_new" ] && [ "$_pac_new" != "$_pac_old" ]; then
                log "ota.sh changed by this update — relaunching it for an immediate post-apply cron tick"
                ( setsid "$ROOT/ota.sh" _postapply_cron >/dev/null 2>&1 & ) 2>/dev/null || \
                    ( "$ROOT/ota.sh" _postapply_cron >/dev/null 2>&1 & )
            fi
        fi
        return 0
    fi

    log "health check FAILED — rolling back"
    _ota_data_before_restore                    # flush, or pause every data session when the old hotspot has no datalib.sh (D-34)
    echo rollback > "$JOB"
    _do_rollback_set "$_swapped" "$_lat"
    restart_services
    printf '%s\n' "$_lat" > "$ROOT/.ota_skip"     # the scheduled update leaves this version alone
    busybox sync 2>/dev/null
    set_status "rolledback"; log "rolled back after failed health check"
    notify "OTA: $_lat unhealthy — rolled back"
    return 1
}

# Carry forward the runtime-populated marker sections of
# www2/sh/startup.sh across a www2 component swap.
#
# www2/sh/startup.sh ships as part of the "www2" component and gets
# wholesale replaced on every OTA — but three of its sections are not
# static boilerplate, they're rewritten at runtime by the admin CGIs
# whenever the user changes a setting:
#   BEGIN_LAN_SPEEDS    (lme.cgi: per-port link speed persistence)
#   BEGIN_REBOOT_SCHED   (lme.cgi: scheduled auto-reboot)
#   BEGIN_WAN_REPURPOSE  (wan-repurpose.cgi: repurpose LAN/WLAN as WAN)
# Swapping www2 wholesale silently resets all three to empty (their
# shipped default), which is what caused WAN-repurpose (and reboot
# schedule / port speed) to revert to "off" after an update. This runs
# right after the component swap, while the old www2 is still sitting at
# www2.ota_old (this OTA run's own backup) so we can pull the old runtime
# values back out of it and splice them into the freshly-shipped file.
# (BEGIN_IPACL / BEGIN_BANDSTEER_WD are intentionally NOT merged here —
# their content is regenerated boilerplate, not user-set state, and
# should always come from the new release.)
# ---- self-heal: rescue state stranded by a pre-fix ota.sh run -------------
# This function exists to solve a bootstrapping problem: ota.sh is itself
# one of the swapped COMPONENTS, so the update that DELIVERS the preserve/
# merge fix above is still carried out by whatever OLDER (unfixed) ota.sh
# is already on the device — the new logic isn't running yet during that
# specific swap. That old run still leaves the pre-swap www2/hotspot
# sitting untouched in www2.ota_old/hotspot.ota_old, right up until the
# NEXT apply clears stale backups. This rescues from those backups into
# the currently-live tree — filling in only what's blank/missing, never
# overwriting anything already live (whether that's a value the user set
# since, or one an earlier heal pass already restored) — so it's safe to
# call unconditionally and repeatedly. Wired into do_cron (runs every 6h
# regardless of whether a new version is available) and the start of
# do_apply, so a device nobody can walk up to heals itself within one
# cron tick of receiving this fix, with no further release required.
self_heal() {
    # The update that brings vendor_user.sh does not restart the router: close the vendor's second account now, not only at the next start. Once.
    if [ ! -f "$ROOT/.ota_heal_vuser" ] && [ -f "$ROOT/www2/sh/vendor_user.sh" ]; then
        ( sh "$ROOT/www2/sh/vendor_user.sh" save >/dev/null 2>&1 </dev/null & )
        : > "$ROOT/.ota_heal_vuser"
    fi
    # Unified SSID was missing in PRESERVE until now: the update that brings this script reset it to the shipped setting. Once.
    if [ ! -f "$ROOT/.ota_heal_merged" ]; then
        [ -f "$ROOT/www2$BAK_SUFFIX/data/merged_ssid.json" ] && cp -a "$ROOT/www2$BAK_SUFFIX/data/merged_ssid.json" "$ROOT/www2/data/merged_ssid.json" 2>/dev/null \
            && log "self-heal: kept the Unified SSID setting"
        : > "$ROOT/.ota_heal_merged"
    fi
    # The ota.sh of before called "dirname". On a router without that command (the stock firmware has none, ours adds it) the owner's files of www2 were lost,
    # and it said "success". They are still in the backup. Once for each backup, right after the update that brought this script.
    if [ -d "$ROOT/www2$BAK_SUFFIX" ] && [ ! -f "$ROOT/www2$BAK_SUFFIX/.ota_carried" ]; then
        _dn=dirname
        if grep -q '[$](dirname "[$]rel")' "$ROOT/ota.sh$BAK_SUFFIX" 2>/dev/null && [ "$($_dn /a/b 2>/dev/null)" != /a ]; then
            for rel in $PRESERVE; do
                case "$rel" in www2/*) ;; *) continue ;; esac
                _sc="$ROOT/www2$BAK_SUFFIX/${rel#www2/}"; [ -e "$_sc" ] || continue
                case "$rel" in *tailscale.*|*acs.*|*doom.*) [ -e "$ROOT/$rel" ] && continue ;; esac      # their module has brought the new page already
                mkdir -p "$ROOT/${rel%/*}"
                if [ -d "$_sc" ]; then mkdir -p "$ROOT/$rel"; cp -a "$_sc/." "$ROOT/$rel/"; else cp -a "$_sc" "$ROOT/$rel"; fi 2>/dev/null && log "self-heal: kept $rel"
            done
            [ -f "$ROOT/www2/data/br0_static.env" ] && [ -f "$ROOT/www2/sh/br0static.sh" ] && ( sh "$ROOT/www2/sh/br0static.sh" >/dev/null 2>&1 </dev/null & )
        fi
        : > "$ROOT/www2$BAK_SUFFIX/.ota_carried"
    fi
    _SH_OLD_S="$ROOT/www2$BAK_SUFFIX/sh/startup.sh"
    _SH_NEW_S="$ROOT/www2/sh/startup.sh"
    if [ -f "$_SH_OLD_S" ] && [ -f "$_SH_NEW_S" ]; then
        for _SH_NAME in LAN_SPEEDS REBOOT_SCHED WAN_REPURPOSE TAILSCALE TELEGRAM_BOT TIMEZONE; do
            _SH_BAK_C="/tmp/ota_heal_bak_${_SH_NAME}.$$"
            awk -v beg="# --- BEGIN_${_SH_NAME} ---" -v end="# --- END_${_SH_NAME} ---" '
                $0==beg { insec=1; next }
                $0==end { insec=0; next }
                insec   { print }
            ' "$_SH_OLD_S" > "$_SH_BAK_C"
            if [ ! -s "$_SH_BAK_C" ]; then rm -f "$_SH_BAK_C"; continue; fi

            # Only ever use ONE SPECIFIC www2.ota_old backup as a healing
            # source once. Without this, an empty live marker is ambiguous —
            # it means EITHER "a pre-fix ota.sh run just stranded this
            # setting" (needs healing) OR "the admin legitimately cleared/
            # reverted it via the CGI since this backup was taken" (must NOT
            # be healed). do_cron calls self_heal unconditionally every 6h,
            # for as long as this same backup sticks around (until the NEXT
            # OTA apply clears it) — so without a one-shot guard per backup,
            # deleting a DHCP-client/WAN-repurpose interface (or clearing a
            # LAN-speed/reboot-schedule setting) gets silently undone the
            # next time self_heal happens to run while the stale backup is
            # still on disk. $ROOT/.ota_heal_seen_<NAME> lives outside every
            # swapped COMPONENT (untouched by the swap and by "clear stale
            # backups"), so it survives reboots and persists exactly as long
            # as the backup it fingerprints does. Recording that a given
            # backup's content has already been consulted — whether or not
            # it actually needed restoring — makes a later, legitimate
            # emptying of the live marker stick instead of getting reverted.
            _SH_BAK_HASH=$(sha256sum "$_SH_BAK_C" 2>/dev/null | awk '{print $1}')
            _SH_SEEN_FILE="$ROOT/.ota_heal_seen_${_SH_NAME}"
            if [ -n "$_SH_BAK_HASH" ] && [ "$(busybox cat "$_SH_SEEN_FILE" 2>/dev/null)" = "$_SH_BAK_HASH" ]; then
                rm -f "$_SH_BAK_C"; continue
            fi

            _SH_LIVE_C="/tmp/ota_heal_live_${_SH_NAME}.$$"
            awk -v beg="# --- BEGIN_${_SH_NAME} ---" -v end="# --- END_${_SH_NAME} ---" '
                $0==beg { insec=1; next }
                $0==end { insec=0; next }
                insec   { print }
            ' "$_SH_NEW_S" > "$_SH_LIVE_C"
            # Live already has content for this marker — leave it alone, but
            # still fingerprint this backup as consulted (see above) so a
            # later, legitimate clearing of the setting isn't resurrected
            # from it.
            if [ -s "$_SH_LIVE_C" ]; then
                rm -f "$_SH_LIVE_C" "$_SH_BAK_C"
                [ -n "$_SH_BAK_HASH" ] && printf '%s' "$_SH_BAK_HASH" > "$_SH_SEEN_FILE"
                continue
            fi
            rm -f "$_SH_LIVE_C"

            _SH_TMP="/tmp/ota_heal_startup_sh.$$"
            awk -v beg="# --- BEGIN_${_SH_NAME} ---" -v end="# --- END_${_SH_NAME} ---" \
                -v contentfile="$_SH_BAK_C" '
                $0==beg {
                    print; insec=1
                    while ((getline line < contentfile) > 0) print line
                    close(contentfile)
                    next
                }
                $0==end { insec=0; print; next }
                insec   { next }
                { print }
            ' "$_SH_NEW_S" > "$_SH_TMP" && mv "$_SH_TMP" "$_SH_NEW_S"
            rm -f "$_SH_BAK_C"
            [ -n "$_SH_BAK_HASH" ] && printf '%s' "$_SH_BAK_HASH" > "$_SH_SEEN_FILE"
            chmod 755 "$_SH_NEW_S" 2>/dev/null
            log "self-heal: recovered $_SH_NAME from www2.ota_old (lost by a pre-fix OTA run)"
            notify "OTA: recovered a $_SH_NAME setting a previous update had reset — please double-check it"

            # For WAN_REPURPOSE specifically: if a daemon was absent (device
            # rebooted after the broken apply before self_heal got to run), the
            # fixed startup.sh is now on disk but nothing re-executes it until
            # the next reboot. Parse EVERY interface (the block can now hold
            # one launch line per configured interface, not just one) and
            # launch repurposeaswan.sh for each that isn't already running,
            # so the setting takes effect immediately — no second reboot
            # required.
            # Line formats produced by wan-repurpose.cgi, both handled here:
            #   ( sh /lmepisowifi/www2/sh/repurposeaswan.sh IFACE ) &            (older, single-interface)
            #   ( sh /lmepisowifi/www2/sh/repurposeaswan.sh IFACE DEFROUTE ) &   (current)
            # Located by field position relative to the "repurposeaswan.sh"
            # token itself (not a fixed NF offset), so both forms parse
            # correctly and multiple lines in the block are each handled.
            if [ "$_SH_NAME" = "WAN_REPURPOSE" ]; then
                awk \
                    -v beg="# --- BEGIN_WAN_REPURPOSE ---" \
                    -v end="# --- END_WAN_REPURPOSE ---" \
                    '$0==beg{s=1;next} $0==end{s=0;next}
                     s && /repurposeaswan\.sh/{
                         for (i=1;i<=NF;i++) {
                             if ($i ~ /repurposeaswan\.sh$/) {
                                 iface=$(i+1)
                                 defr=(($(i+2)==")")? "" : $(i+2))
                                 print iface "|" defr
                             }
                         }
                     }' \
                    "$_SH_NEW_S" | busybox tr -d '\r' \
                | while IFS='|' read -r _SH_IFACE _SH_DEFR; do
                    [ -z "$_SH_IFACE" ] && continue
                    if [ ! -f "/tmp/repurpose_${_SH_IFACE}.pid" ] || \
                       ! kill -0 "$(busybox tr -d '\r\n' < "/tmp/repurpose_${_SH_IFACE}.pid" 2>/dev/null)" 2>/dev/null; then
                        ( sh "$ROOT/www2/sh/repurposeaswan.sh" "$_SH_IFACE" "$_SH_DEFR" ) &
                        log "self-heal: launched repurposeaswan.sh $_SH_IFACE immediately (was not running after OTA reboot)"
                        notify "OTA: WAN-repurpose on $_SH_IFACE re-started — no reboot needed"
                    fi
                done
            fi
        done
    fi

    _SH_OLD_IMG="$ROOT/hotspot$BAK_SUFFIX/img"
    _SH_ONCE="$ROOT/hotspot$BAK_SUFFIX/.ota_rescued"      # once for each backup: what the owner deletes later came back every 6 hours
    if hotspot_on && [ -d "$_SH_OLD_IMG" ] && [ ! -f "$_SH_ONCE" ]; then
        mkdir -p "$ROOT/hotspot/img"
        # favicon.ico is the default PORTAL_LOGO target; include it alongside
        # promo images and portal_logo so devices broken by a pre-fix OTA run
        # get their user-customised favicon rescued on the next cron tick.
        for f in "$_SH_OLD_IMG"/promo[1-5].* "$_SH_OLD_IMG"/portal_logo.* "$_SH_OLD_IMG/favicon.ico"; do
            [ -e "$f" ] || continue
            _SH_BASE=$(basename "$f")
            # Only rescue if that exact filename isn't already sitting live —
            # never clobber a file that's already there.
            if [ ! -e "$ROOT/hotspot/img/$_SH_BASE" ]; then
                cp -a "$f" "$ROOT/hotspot/img/" 2>/dev/null
                log "self-heal: recovered hotspot/img/$_SH_BASE from hotspot.ota_old"
                notify "OTA: recovered portal image $_SH_BASE that a previous update had removed"
            fi
        done
    fi

    # Last-resort tier: no local backup existed to rescue favicon.ico from
    # (fresh install, or hotspot.ota_old itself never had one), so pull the
    # canonical default straight from the GitHub repo instead of leaving the
    # portal without a tab icon / PORTAL_LOGO target.
    ensure_default_favicon

    # Same last-resort tier as the favicon: module_ctl.sh has never existed on
    # this device before, so there's no .ota_old copy anywhere to rescue it
    # from — fetch it straight from GitHub instead (see ensure_module_ctl()).
    ensure_module_ctl

    # Repair a device whose tailscale module www2 page/cgi were wiped by an
    # older do_apply() that pre-dates PRESERVE covering them (see PRESERVE
    # above and ensure_module_www2()).
    ensure_module_www2
    refresh_repurposed
    # the command "tmwi" in the Terminal: the start file writes it at a start only, and an update does not restart the router
    [ ! -f "$ROOT/www2/sh/tmwi.sh" ] || busybox grep -q '^tmwi()' /tmp/.profile 2>/dev/null || printf 'tmwi() { sh /lmepisowifi/www2/sh/tmwi.sh "$@"; }\n' >> /tmp/.profile

    # Audio rescue: recover user-uploaded audio stranded in hotspot.ota_old/audio/
    # by a pre-fix OTA run that either lacked hotspot/audio in PRESERVE or had the
    # same-extension-conflict bug. Uses slot-aware logic: a slot (e.g. coin_sound)
    # is only rescued when NO live file for that slot (any extension) currently
    # exists — this safely skips bundle-shipped defaults (coin_sound.mp3,
    # insert_bg_music.mp3) which the swap always places back in hotspot/audio/,
    # while still rescuing user-only slots (e.g. bg_music.*) that the bundle never
    # ships. For bundle-shipped slots the do_apply PRESERVE fix (slot-aware copy)
    # handles future runs correctly; self-heal covers the gap for the transition.
    _SH_OLD_AUD="$ROOT/hotspot$BAK_SUFFIX/audio"
    if hotspot_on && [ -d "$_SH_OLD_AUD" ] && [ ! -f "$_SH_ONCE" ]; then
        mkdir -p "$ROOT/hotspot/audio"
        for f in "$_SH_OLD_AUD"/*; do
            [ -e "$f" ] || continue
            _SH_AUD_BASE=$(basename "$f")
            _SH_AUD_SLOT="${_SH_AUD_BASE%.*}"
            # Check whether any live file for this slot (any extension) exists
            _SH_AUD_LIVE=0
            grep -qx "$_SH_AUD_SLOT" "$ROOT/hotspot_data/.audio_cleared" 2>/dev/null && continue      # removed by the admin
            for _l in "$ROOT/hotspot/audio/${_SH_AUD_SLOT}".*; do
                [ -e "$_l" ] && _SH_AUD_LIVE=1 && break
            done
            if [ "$_SH_AUD_LIVE" -eq 0 ]; then
                cp -a "$f" "$ROOT/hotspot/audio/" 2>/dev/null
                log "self-heal: recovered hotspot/audio/$_SH_AUD_BASE from hotspot.ota_old"
                notify "OTA: recovered portal audio $_SH_AUD_BASE that a previous update had removed"
            fi
        done
    fi

    [ -d "$ROOT/hotspot$BAK_SUFFIX" ] && hotspot_on && : > "$_SH_ONCE"

    # Patch older startup.sh files (pre-STEP-1.5b) to add the power-outage coin
    # session replay block. startup.sh is now a managed OTA component, so future
    # releases swap it wholesale, but this bridges the bootstrapping window: the
    # OLD ota.sh that delivers THIS ota.sh doesn't know about startup.sh yet, so
    # the first OTA won't swap it. The SECOND run (6h cron with the new ota.sh)
    # patches it in-place via heal_main_startup instead.
    heal_main_startup

    # One-time purge of coin_pending mirrors orphaned by a since-fixed bug in
    # coin.sh's stale-lock rescue path (it banked a rescued balance via
    # _bank_add but never called _clear_pending). See ensure_coin_pending_purged.
    ensure_coin_pending_purged
}

# ---------------------------------------------------------------------------
# ensure_coin_pending_purged — one-time cleanup for coin_pending/<SID> mirrors
# left behind by a fixed bug: coin.sh's stale-lock rescue path (RESUME_NODEMCU_
# OFFLINE / RESUME_SIG_MISMATCH / dead-session branches in action=start) banked
# the customer's stranded coins via _bank_add but never called _clear_pending
# afterward. That left the mirror sitting on flash forever, and startup.sh's
# boot replay rediscovers it on every future reboot — re-crediting the SAME
# pesos into coin_bank.txt again, even long after the customer already spent
# them. The rescue path itself is fixed now, so this only needs to run once
# per device to clean up whatever it already left behind.
#
# Marker lives outside every OTA-swapped component (same idiom as the
# .ota_heal_seen_<NAME> markers above) so it survives this update, every
# future update, and every reboot — the purge never re-fires after today.
#
# Safety: a mirror is only removed when NO matching /tmp/coin_sessions/<SID>
# exists. A session that's genuinely still in progress always keeps that
# tmpfs file until it completes or the device reboots, so this can never
# delete money a customer is mid-session on — only mirrors already orphaned
# by the old bug get touched.
# ---------------------------------------------------------------------------
COIN_PENDING_PURGE_MARKER="$ROOT/.ota_coin_pending_purge_done"
ensure_coin_pending_purged() {
    [ -f "$COIN_PENDING_PURGE_MARKER" ] && return 0
    _CPP_DIR="$ROOT/hotspot_data/coin_pending"
    _CPP_N=0
    if [ -d "$_CPP_DIR" ]; then
        for _cpp_f in "$_CPP_DIR"/*; do
            [ -f "$_cpp_f" ] || continue
            _cpp_sid=$(basename "$_cpp_f")
            case "$_cpp_sid" in *.tmp) continue ;; esac
            # Still-live session for this SID — never touch it; leave it for
            # its own normal completion (or a real crash replay) to clear.
            [ -f "/tmp/coin_sessions/${_cpp_sid}" ] && continue
            rm -f "$_cpp_f"
            _CPP_N=$(( _CPP_N + 1 ))
        done
        if [ "$_CPP_N" -gt 0 ]; then
            busybox sync 2>/dev/null
            log "ensure_coin_pending_purged: removed $_CPP_N orphaned coin_pending mirror(s) left by the fixed stale-lock rescue bug"
            notify "OTA: cleared $_CPP_N leftover coin-bank record(s) from a fixed bug — no action needed"
        fi
    fi
    : > "$COIN_PENDING_PURGE_MARKER"
}

# ---------------------------------------------------------------------------
# heal_main_startup — inject the STEP 1.5b power-outage coin-session-replay
# block into /lmepisowifi/startup.sh if it is absent (older devices that
# pre-date startup.sh becoming a managed OTA component).
#
# Detection:  COIN_PENDING_DIR= is unique to STEP 1.5b; its absence means
#             the block has never been added.
# Anchor:     "# --- STEP 1.6:" marks the start of the crond section, which
#             exists on every startup.sh since the original release.
# Strategy:   split the file at the STEP 1.6 anchor with awk, inject the
#             patch block in the gap, then stitch back together atomically.
# ---------------------------------------------------------------------------
heal_main_startup() {
    _HMS_FILE="$ROOT/startup.sh"
    [ -f "$_HMS_FILE" ] || return 0
    grep -q 'COIN_PENDING_DIR=' "$_HMS_FILE" && return 0   # already patched
    grep -q '# --- STEP 1\.6:' "$_HMS_FILE" || return 0    # unrecognised format

    _HMS_PATCH="/tmp/ota_heal_startup_patch.$$"
    _HMS_TMP="/tmp/ota_heal_startup.$$"

    # Write the STEP 1.5b block verbatim.  The heredoc label is single-quoted so
    # shell variables inside ($COIN_PENDING_DIR etc.) are NOT expanded here — they
    # must appear as literal text in the generated startup.sh.
    cat > "$_HMS_PATCH" << '__COIN_REPLAY_EOF__'
    # --- STEP 1.5b: Replay power-outage coin sessions ---
    # A Piso-Wifi unit and its coin slot share a power brick, so a blackout kills
    # both mid-session. The NodeMCU is now stateless (it no longer wears out its
    # flash mirroring coins), so the router owns crash recovery: coin.sh mirrors
    # each PSK-verified poll total to the non-volatile partition below (since
    # /tmp is tmpfs and dies in a blackout). On boot we grant the customer the
    # time they already paid for by re-running coin_result.sh's exact grant logic
    # locally, then drop the mirror. Backgrounded so it can wait for lmehspt.sh
    # to (re)publish /tmp/coin_config.env — which holds COIN_PSK, needed to sign
    # the grant — after that script's boot-time wipe of /tmp/coin_sessions.
    (
        COIN_PENDING_DIR="/lmepisowifi/hotspot_data/coin_pending"
        [ -d "$COIN_PENDING_DIR" ] || exit 0

        # Wait (up to ~90s) for lmehspt.sh to publish the runtime coin config.
        i=0
        while [ ! -f /tmp/coin_config.env ] && [ "$i" -lt 90 ]; do
            sleep 1
            i=$((i + 1))
        done
        [ -f /tmp/coin_config.env ] || exit 0
        . /tmp/coin_config.env
        [ -n "$COIN_PSK" ] || exit 0

        for f in "$COIN_PENDING_DIR"/*; do
            [ -f "$f" ] || continue          # empty dir → literal glob, skip
            case "$f" in *.tmp) continue ;; esac  # skip half-written mirrors

            # Mirror format written by coin.sh: "SID MAC AMOUNT CREATED_AT"
            read -r P_SID P_MAC P_AMOUNT P_CREATED < "$f"

            # Validate the mirrored fields before trusting them; drop junk.
            printf '%s' "$P_SID"    | grep -qE '^[0-9a-f]{16}$'  || { rm -f "$f"; continue; }
            printf '%s' "$P_MAC"    | grep -qE '^[0-9a-f:]{17}$' || { rm -f "$f"; continue; }
            printf '%s' "$P_AMOUNT" | grep -qE '^[0-9]+$'        || { rm -f "$f"; continue; }
            [ "${P_AMOUNT:-0}" -gt 0 ] || { rm -f "$f"; continue; }

            # Sign exactly as the NodeMCU recovery POST did:
            #   sig = md5(PSK:SID:AMOUNT:MAC:recover)
            # coin_result.sh re-verifies this (defense in depth) and clears the
            # mirror itself on a successful/duplicate grant.
            P_SIG=$(printf '%s' "${COIN_PSK}:${P_SID}:${P_AMOUNT}:${P_MAC}:recover" \
                    | md5sum | awk '{print $1}')

            # Reuse coin_result.sh's grant/extend logic via a direct LOCAL exec
            # (not HTTP). REMOTE_ADDR is empty for a local root invocation, which
            # is exactly what its boot-replay guard requires — a network caller
            # can neither blank REMOTE_ADDR nor set COIN_BOOT_REPLAY.
            COIN_BOOT_REPLAY=1 REMOTE_ADDR="" \
            SID="$P_SID" AMOUNT="$P_AMOUNT" SIG="$P_SIG" RECOVER_MAC="$P_MAC" \
                /bin/sh /lmepisowifi/hotspot/cgi-bin/coin_result.sh >/dev/null 2>&1

            # Safety net: if coin_result.sh couldn't clear it (e.g. a transient
            # failure) the mirror stays and is retried on the next boot. A
            # successful grant already removed it, so this is a no-op then.
        done
    ) &

__COIN_REPLAY_EOF__

    # First awk pass: everything BEFORE the STEP 1.6 anchor (exits without
    # printing it, so we can inject the patch in between).
    awk '/# --- STEP 1\.6:/{exit} {print}' "$_HMS_FILE" > "$_HMS_TMP"
    cat "$_HMS_PATCH" >> "$_HMS_TMP"
    # Second awk pass: STEP 1.6 anchor line and everything that follows.
    awk 'found || /# --- STEP 1\.6:/ { found=1; print }' "$_HMS_FILE" >> "$_HMS_TMP"

    rm -f "$_HMS_PATCH"
    mv "$_HMS_TMP" "$_HMS_FILE"
    chmod 755 "$_HMS_FILE" 2>/dev/null
    log "self-heal: injected STEP 1.5b coin-replay block into startup.sh"
    notify "OTA: updated startup.sh to add power-outage coin session recovery (takes effect on next reboot)"
}

merge_startup_markers() {
    _MSM_OLD="${1:-$ROOT/www2$BAK_SUFFIX/sh/startup.sh}"
    _MSM_NEW="${2:-$ROOT/www2/sh/startup.sh}"
    [ -f "$_MSM_OLD" ] && [ -f "$_MSM_NEW" ] || return 0

    # Markers whose content is regenerated boilerplate — rebuilt from MIB or
    # other persistent state on every boot, never user-set via a CGI — must
    # always come from the new release, not be carried forward. Everything
    # else discovered below is treated as persisted per-device runtime state.
    _MSM_EXCLUDE="IPACL BANDSTEER_WD OTA_CHECK"

    # A marker line is identified by normalizing away ONLY the decorative
    # characters around it (#, -, space, tab) and requiring what's left to
    # equal the bare marker name exactly — not merely contain it as a
    # substring. This tolerates cosmetic reformatting of the real
    # "# --- BEGIN_X ---" line (dash count, spacing) while refusing to be
    # fooled by a prose comment that happens to mention the marker name in a
    # sentence — e.g. this very file's own "The section between
    # BEGIN_LAN_SPEEDS and END_LAN_SPEEDS is managed automatically..." line.
    # A plain substring match treats that sentence itself as the anchor and
    # swallows everything up to the real marker, deleting the wait_for_iface()
    # helper function in between — found by testing this fix against the
    # actual file rather than a synthetic snippet.
    _msm_marker_found() {
        awk -v want="$1" '
            { t = $0; gsub(/[-# \t]/, "", t); if (t == want) f = 1 }
            END { exit (f ? 0 : 1) }
        ' "$2"
    }

    # Discover every persisted marker actually present on THIS device's own
    # prior startup.sh, instead of relying on a fixed, hand-maintained name
    # list — so a brand-new persisted-state marker a future release adds is
    # carried forward automatically, the same way WAN_REPURPOSE is here,
    # without anyone having to remember to register its name in this
    # function (and in self_heal()'s matching list) by hand.
    _MSM_NAMES=$(awk '
        { t = $0; gsub(/[-# \t]/, "", t); if (t ~ /^BEGIN_/) { sub(/^BEGIN_/, "", t); print t } }
    ' "$_MSM_OLD")

    for _MSM_NAME in $_MSM_NAMES; do
        case " $_MSM_EXCLUDE " in
            *" $_MSM_NAME "*) continue ;;
        esac

        _MSM_BEG="BEGIN_${_MSM_NAME}"
        _MSM_END="END_${_MSM_NAME}"

        # Require both anchors to be present in the freshly-shipped file
        # before touching it at all. These markers are the ONLY way this
        # function addresses a section; if a hand-edit to www2/sh/startup.sh
        # changed the anchor text badly enough that even the normalized
        # match above can't find it, we cannot safely locate that section,
        # let alone edit it. Guessing here is exactly how a live "wlan0-vxd"
        # WAN-repurpose setting could silently turn into whatever the
        # tarball's committed content happened to be: a match that finds no
        # anchor says nothing and just leaves the shipped content in place.
        if ! _msm_marker_found "$_MSM_BEG" "$_MSM_NEW" || ! _msm_marker_found "$_MSM_END" "$_MSM_NEW"; then
            log "  ERROR: $_MSM_NAME markers not found in new www2/sh/startup.sh — leaving this device's $_MSM_NAME setting UNVERIFIED, section left as shipped"
            notify "OTA: could not confirm your $_MSM_NAME setting after the update (startup.sh template changed shape) — please check it on the admin page and set it again if needed"
            continue
        fi

        _MSM_CONTENT="/tmp/ota_marker_${_MSM_NAME}.$$"
        awk -v beg="$_MSM_BEG" -v end="$_MSM_END" '
            function norm(s,   t) { t = s; gsub(/[-# \t]/, "", t); return t }
            { m = norm($0) }
            m==beg { insec=1; next }
            m==end { insec=0; next }
            insec  { print }
        ' "$_MSM_OLD" > "$_MSM_CONTENT"

        # $_MSM_CONTENT now holds this device's OWN prior state for this marker
        # — possibly empty, e.g. WAN-repurpose was never enabled here. Splice it
        # into the freshly-shipped file EITHER WAY, replacing whatever the release
        # tarball's own www2/sh/startup.sh happened to carry in that section. These
        # three markers are pure per-device runtime state; the committed template's
        # own marker content must never leak onto a device that never set it — if
        # the repo's copy is ever hand-edited (or generated from someone's own test
        # unit) with something non-empty checked in, a device with nothing persisted
        # must end up blank here, not silently inherit it. (Skipping the splice when
        # $_MSM_CONTENT was empty is exactly what let a committed
        # "eth0.3.0" WAN-repurpose line leak onto every device that had never
        # touched the feature.)
        _MSM_TMP="/tmp/ota_startup_sh.$$"
        awk -v beg="$_MSM_BEG" -v end="$_MSM_END" -v contentfile="$_MSM_CONTENT" '
            function norm(s,   t) { t = s; gsub(/[-# \t]/, "", t); return t }
            {
                m = norm($0)
                if (m == beg) {
                    print; insec = 1
                    while ((getline line < contentfile) > 0) print line
                    close(contentfile)
                    next
                }
                if (m == end) { insec = 0; print; next }
                if (insec) next
                print
            }
        ' "$_MSM_NEW" > "$_MSM_TMP" && mv "$_MSM_TMP" "$_MSM_NEW"
        if [ -s "$_MSM_CONTENT" ]; then
            log "  carried forward $_MSM_NAME from previous www2/sh/startup.sh"
        else
            log "  cleared $_MSM_NAME (not configured on this device) — ignored shipped template value"
        fi
        rm -f "$_MSM_CONTENT"
    done
    chmod 755 "$_MSM_NEW" 2>/dev/null
}

# ---- data sessions around a component swap (data-based rates, spec 7.4.2 R3, D-34) ----
# do_apply, do_rollback and the health-failure rollback replace or restore the hotspot component, and restart_services then kills the
# daemon with no snapshot of its own. A running data customer's balance is counted in RAM, so it is saved first, by the datalib.sh that is
# installed RIGHT NOW (call these BEFORE anything is renamed). Best effort and bounded (OTA_DATA_WAIT seconds, default 12): a stuck lock or a missing library never
# fails or stalls an update. Nothing here runs when no data session is running (the tmpfs active file is empty or absent).
#   flush: data_flush_all  - live balances into hotspot_data/data_balances.txt; nobody is paused (an update, or a rollback to a data-aware version)
#   pause: data_pause_all  - every running data session paused (D-34), used only when the code being restored has no datalib.sh, because the
#                            older daemon would delete the rules without understanding the rows
# Not called on the "ERROR swapping" path of do_apply: no service is restarted there, so the running daemon keeps its own meter.
_ota_data_run() {   # $1 = flush | pause
    [ -f "$ROOT/hotspot/datalib.sh" ] || return 0
    [ -s "${DATA_ACTIVE_FILE:-/tmp/data_active.txt}" ] || return 0
    _odr_fn=data_flush_all; [ "$1" = "pause" ] && _odr_fn=data_pause_all
    (
        [ -f /tmp/coin_config.env ] && . /tmp/coin_config.env
        . "$ROOT/hotspot/datalib.sh" || exit 1
        type "$_odr_fn" >/dev/null 2>&1 || exit 1
        _data_self_pid                              # a background subshell must name its own PID in DATA_LOCK ($$ is this script)
        DATA_LOCK_POLLS=50; DATA_STOP_POLLS=50      # tenth-seconds: at most about 5 s on a busy DATA_LOCK, then it gives up (D-38)
        "$_odr_fn"
    ) >/dev/null 2>&1 &
    _odr_pid=$!; _odr_i=0
    while kill -0 "$_odr_pid" 2>/dev/null && [ "$_odr_i" -lt "${OTA_DATA_WAIT:-12}" ]; do sleep 1; _odr_i=$((_odr_i + 1)); done
    if kill -0 "$_odr_pid" 2>/dev/null; then
        kill "$_odr_pid" 2>/dev/null; wait "$_odr_pid" 2>/dev/null
        log "data: $1 timed out after ${_odr_i}s — carrying on"; return 0
    fi
    wait "$_odr_pid" 2>/dev/null; _odr_rc=$?
    if [ "$_odr_rc" -eq 0 ]; then log "data: $1 done"; else log "data: $1 did not complete (rc=$_odr_rc) — carrying on"; fi
    return 0
}

# Before the components are restored from their .ota_old backups: flush, or pause when the hotspot being restored has no datalib.sh.
_ota_data_before_restore() {
    if [ -d "$ROOT/hotspot$BAK_SUFFIX" ] && [ ! -f "$ROOT/hotspot$BAK_SUFFIX/datalib.sh" ]; then
        _ota_data_run pause
    else
        _ota_data_run flush
    fi
}

# restore a specific set of components from their .ota_old backups
# aside PART SUFFIX: puts a part out of the way. A file is copied: the new one then takes its place in one step, so startup.sh and ota.sh are never
# missing, not even for a moment. A folder cannot be exchanged in one step; startup.sh puts it back when the power goes between the two.
aside() {
    [ -e "$ROOT/$1" ] || return 0
    if [ -d "$ROOT/$1" ]; then mv "$ROOT/$1" "$ROOT/$1$2"; else cp -a "$ROOT/$1" "$ROOT/$1$2" || { rm -f "${ROOT:?}/${1:?}${2:?}"; return 1; }; fi
}
# PARTS [SKIP]. ota.sh goes last: after a power cut only this one knows how to go on. With SKIP (the version that did not work) also VERSION goes back
_do_rollback_set() {
    _drs=""; for c in $1; do [ "$c" = ota.sh ] || _drs="$_drs $c"; done
    for c in $_drs ota.sh; do
        if [ "$c" = ota.sh ] && [ -n "$2" ]; then
            printf '%s\n' "$2" > "$ROOT/.ota_skip"
            [ -f "$ROOT/VERSION$BAK_SUFFIX" ] && mv "$ROOT/VERSION$BAK_SUFFIX" "$VERSION_FILE"
            busybox sync 2>/dev/null; rm -f "$JOB"      # before ota.sh: an older one would leave the note, and the next update would be taken back because of it
        fi
        if [ -e "$ROOT/$c$BAK_SUFFIX" ]; then
            [ ! -d "$ROOT/$c" ] || rm -rf "${ROOT:?}/${c:?}"
            mv "$ROOT/$c$BAK_SUFFIX" "$ROOT/$c"
            log "  restored $c"
        fi
    done
}

# manual rollback entrypoint: restore whatever .ota_old backups still exist
do_rollback() {
    # One at a time: of two rollbacks (the button pressed again while the first one waited for a customer), one restored a part and the other deleted it.
    take_lock || return 1
    : > "$LOG"; log "manual rollback requested"
    _rb_from=$(now_ver)
    wait_for_coins; set_status "restarting"
    _ota_data_before_restore                    # flush, or pause every data session when the old hotspot has no datalib.sh (D-34)
    RB=".ota_rb"; _any=""
    for c in $COMPONENTS; do [ ! -e "$ROOT/$c$BAK_SUFFIX" ] || _any=1; done
    if [ -z "$_any" ]; then set_status "failed"; log "no backup to roll back to"; return 1; fi
    # An update that a power cut ended before it had written its version: the version is the one of the backup already
    _j=$(cat "$JOB" 2>/dev/null)
    case "$_j" in "update "*) [ "${_j#update }" = "$_rb_from" ] || { rm -f "$ROOT/VERSION$BAK_SUFFIX"; _rb_from=${_j#update }; } ;; esac
    # the scheduled update installed the same version again within hours
    _rb_to=$(cat "$ROOT/VERSION$BAK_SUFFIX" 2>/dev/null); [ -n "$_rb_to" ] || _rb_to=$(now_ver)
    [ "$_rb_from" = "$_rb_to" ] || printf '%s\n' "$_rb_from" > "$ROOT/.ota_skip"
    echo rollback > "$JOB"; busybox sync 2>/dev/null
    # startup.sh and ota.sh go last: the older ones do not know this job, and a power cut before the settings are copied would leave it unfinished
    for c in $COMPONENTS; do
        case $c in startup.sh|ota.sh) continue ;; esac
        [ -e "$ROOT/$c$BAK_SUFFIX" ] || continue
        # aside first, deleted at the end: a power cut finds one of the two in place, not neither
        rm -rf "${ROOT:?}/${c:?}${RB:?}"
        aside "$c" "$RB"
        if mv "$ROOT/$c$BAK_SUFFIX" "$ROOT/$c"; then
            log "  restored $c"
        else
            [ -e "$ROOT/$c$RB" ] && mv "$ROOT/$c$RB" "$ROOT/$c"; log "  ERROR restoring $c — kept the current one"
        fi
    done
    # The settings and uploads of today, not those of the day of the update
    if [ -d "$ROOT/www2$RB" ]; then
        _rb_h="$ROOT/hotspot$RB"; [ -d "$_rb_h" ] || _rb_h=/nonexistent
        _carry_custom "$ROOT/www2$RB" "$_rb_h" "$ROOT" || log "  some uploads could not be copied (flash full?)"
        merge_startup_markers "$ROOT/www2$RB/sh/startup.sh" "$ROOT/www2/sh/startup.sh"
        # the Hotspot module was installed after the update: its pages are only in the www2 that goes away now
        [ -d "$ROOT/hotspot$RB" ] || [ ! -d "$ROOT/hotspot" ] || { cp -a "$ROOT/www2$RB"/hotspot*.html "$ROOT/www2/"; cp -a "$ROOT/www2$RB/cgi-bin/hotspot.cgi" "$ROOT/www2/cgi-bin/"; } 2>/dev/null
    fi
    [ -x "$ROOT/module_ctl.sh" ] && "$ROOT/module_ctl.sh" reconcile >/dev/null 2>&1      # and one that was removed after the update stays removed
    [ -f "$ROOT/VERSION.ota_old" ] && mv "$ROOT/VERSION.ota_old" "$VERSION_FILE"
    rm -f "$ROOT/www2/.ota_carried" "$ROOT/hotspot/.ota_rescued"; busybox sync 2>/dev/null
    for c in $COMPONENTS; do rm -rf "${ROOT:?}/${c:?}${RB:?}"; done
    for c in startup.sh ota.sh; do
        # the note goes before ota.sh: an older one would leave it, and the next update would be taken back because of it
        [ $c = startup.sh ] || { busybox sync 2>/dev/null; rm -f "$JOB"; }
        [ -e "$ROOT/$c$BAK_SUFFIX" ] && mv "$ROOT/$c$BAK_SUFFIX" "$ROOT/$c" && log "  restored $c"
    done
    busybox sync 2>/dev/null
    # Everybody's time (or data) is used up: the older versions do not know these notes, took the empty list for a damaged one and gave the last customers
    # their time back from the copies
    [ ! -e "$ROOT/hotspot_data/.users_empty" ] || [ -s "$ROOT/hotspot_data/users.txt" ] || rm -f "$ROOT/hotspot_data/users.txt_backup_a" "$ROOT/hotspot_data/users.txt_backup_b" "$ROOT/hotspot_data/users.txt_backup_gen"
    [ ! -e "$ROOT/hotspot_data/.data_empty" ] || [ -s "$ROOT/hotspot_data/data_balances.txt" ] || rm -f "$ROOT/hotspot_data/data_balances.txt_backup_a" "$ROOT/hotspot_data/data_balances.txt_backup_b" "$ROOT/hotspot_data/data_balances.txt_backup_gen"
    restart_services
    set_status "success"; log "rollback complete — now on $(now_ver). $_rb_from is not installed again by the scheduled update"
    return 0
}

# ---- a port or WiFi used as WAN: its program goes on with the code of before until it is started again ----
# It notes the checksum of its file when it starts (the versions before did not). Started again only when that is another one.
refresh_repurposed() {
    _rr_sh="$ROOT/www2/sh/repurposeaswan.sh"; [ -f "$_rr_sh" ] || return 0
    _rr_now=$(sha256sum "$_rr_sh" 2>/dev/null | awk '{ print $1 }'); [ -n "$_rr_now" ] || return 0
    for _rr_i in $(cat /tmp/repurpose_active 2>/dev/null); do
        case "$_rr_i" in *[!A-Za-z0-9._-]*) continue ;; esac
        _rr_p=$(busybox tr -cd '0-9' < "/tmp/repurpose_$_rr_i.pid" 2>/dev/null)
        [ -n "$_rr_p" ] && busybox grep -q repurposeaswan "/proc/$_rr_p/cmdline" 2>/dev/null || continue
        [ "$_rr_now" != "$(cat "/tmp/repurpose_$_rr_i.sum" 2>/dev/null)" ] || continue
        kill -9 "$_rr_p" 2>/dev/null
        _rr_m=$(busybox tr -cd '0-9' < "/tmp/repurpose_$_rr_i.monitor.pid" 2>/dev/null); [ -z "$_rr_m" ] || kill "$_rr_m" 2>/dev/null
        ( sh "$_rr_sh" "$_rr_i" "$(cat "/tmp/repurpose_defroute_$_rr_i" 2>/dev/null)" >/dev/null 2>&1 </dev/null & )
        log "self-heal: $_rr_i as WAN runs the new code now"
    done
}

# ---- restart the portal httpd, admin httpd and hotspot watchdog ----
restart_services() {
    # admin UI (www2) — binds 0.0.0.0:8080
    for pid in $($BB ps w 2>/dev/null | grep "httpd" | grep -v grep | grep -F "/lmepisowifi/www2" | awk '{print $1}'); do
        kill "$pid" 2>/dev/null
    done
    # Same flags as startup.sh. Without -c, httpd only finds www2/httpd.conf
    # through its fallback lookup, which doesn't count as the root config, so
    # the root-only directives (WebTerm, CacheControl) are ignored until the
    # next reboot and /ws answers 404. "-c" on a missing file makes httpd
    # exit, so only pass it when the file is there.
    _wconf=""
    [ -f "$ROOT/www2/httpd.conf" ] && _wconf="-c $ROOT/www2/httpd.conf"
    ( HOME=/tmp setsid $BB httpd -h "$ROOT/www2" -p 8080 $_wconf >/dev/null 2>&1 & ) 2>/dev/null || \
        ( HOME=/tmp $BB httpd -h "$ROOT/www2" -p 8080 $_wconf >/dev/null 2>&1 & )

    # portal + hotspot watchdog + firewall: lmehspt.sh tears down and
    # rebuilds. Kill any instance still running from before this update
    # first — it was parsed from the OLD file and keeps executing the OLD
    # function bodies (e.g. a pre-fix apply_hotspot_isolate) in memory
    # regardless of what's now on disk. Left alive, its own periodic tick
    # can re-assert stale firewall/isolation state right after the fresh
    # instance below has just fixed it, racing it indefinitely — nothing
    # used to kill this old PID, so the symptom only ever cleared on a
    # reboot, which resets the whole process table.
    for pid in $($BB ps w 2>/dev/null | grep "[l]mehspt\.sh" | awk '{print $1}'); do
        kill "$pid" 2>/dev/null
    done
    sleep 1
    for pid in $($BB ps w 2>/dev/null | grep "[l]mehspt\.sh" | awk '{print $1}'); do
        kill -9 "$pid" 2>/dev/null
    done

    # Only relaunch when the hotspot module is installed. With it uninstalled
    # startup.sh deliberately doesn't start lmehspt.sh either, and "--force"
    # would otherwise bring up the controller + firewall (reconcile normally
    # deleted lmehspt.sh already, but not if module_ctl.sh was missing/failed).
    if hotspot_on && hotspot_stopped; then
        log "restart: the hotspot is switched off in Hotspot > Controls — it stays off"
    elif hotspot_on; then
        ( setsid sh "$ROOT/lmehspt.sh" --force >/tmp/ota_lmehspt.log 2>&1 & ) 2>/dev/null || \
            ( sh "$ROOT/lmehspt.sh" --force >/tmp/ota_lmehspt.log 2>&1 & )
        sleep 4
    else
        log "restart: hotspot module not installed — skipping lmehspt.sh"
    fi
}

# ---- health check: admin UI answers and portal httpd is up ----
health_ok() {
    _tries=0
    while [ "$_tries" -lt 10 ]; do
        if wget -q -T 3 -O /dev/null "http://127.0.0.1:8080/login.html" 2>/dev/null; then
            # also confirm a portal httpd process exists (best-effort)
            if $BB ps w 2>/dev/null | grep "httpd" | grep -v grep | grep -qF "/lmepisowifi/hotspot"; then
                return 0
            fi
            return 0
        fi
        sleep 2; _tries=$((_tries+1))
    done
    return 1
}

# ---- scheduled check (cron) ----
do_cron() {
    # Always run self-heal first, even when no update is available.
    # This is what rescues state (WAN-repurpose/images/etc.) stranded
    # in .ota_old backups by the pre-fix ota.sh run that delivered
    # this very script — see self_heal() for the full explanation.
    self_heal
    fix_bot_boot_line
    case "$(cat "$JOB" 2>/dev/null)" in
        rollback) log "cron: finishing the rollback that was interrupted"; do_rollback; return ;;
        update*)  log "cron: finishing the update that was interrupted"; do_apply; return ;;
    esac
    # Alerts that could not be sent wait in a queue which the hotspot's watchdog empties every minute; with no hotspot running, do it here.
    if [ ! -f /tmp/hotspot_watchdog.pid ] && [ -f "$ROOT/www2/sh/notify.sh" ]; then
        ( sh "$ROOT/www2/sh/notify.sh" --drain >/dev/null 2>&1 </dev/null & )
    fi

    _json=$(do_check)

    if echo "$_json" | grep -q '"update_available":true'; then
        _lat=$(printf '%s' "$_json" | sed -n 's/.*"latest":"\([^"]*\)".*/\1/p')
        if [ "$OTA_AUTO" = "1" ] && [ "$(cat "$ROOT/.ota_skip" 2>/dev/null)" = "$_lat" ]; then
            log "cron: $_lat was rolled back here — not installed again by itself (Software Update does)"
            [ -x "$ROOT/module_ctl.sh" ] && "$ROOT/module_ctl.sh" auto_update >> "$LOG" 2>&1
        elif [ "$OTA_AUTO" = "1" ]; then
            log "cron: auto-updating to $_lat"
            do_apply "$_lat"
            # sync_nodemcu and module_ctl.sh auto_update are already called
            # inside do_apply() on success (see there) — skip both here so a
            # freshly-applied device doesn't check modules twice in a row.
        else
            # Notify only ONCE per new version so the 6-hour check doesn't spam.
            _seen_file="$ROOT/hotspot_data/.ota_notified"
            _seen=$(cat "$_seen_file" 2>/dev/null | tr -d ' \t\r\n')
            if [ "$_seen" != "$_lat" ]; then
                log "cron: update $_lat available (auto off) — notifying"
                notify "OTA: version $_lat is available. Open TMWI > Software Update to install it."
                printf '%s' "$_lat" > "$_seen_file" 2>/dev/null
            else
                log "cron: update $_lat available (already notified)"
            fi
            # Portal update is pending manual install; skip NodeMCU push here.
            # The hotspot/firmware/coin_nodemcu.bin on disk is still the old bundle,
            # and the manifest's nodemcu_version refers to the not-yet-applied release.
            # sync_nodemcu() will run after the user hits Apply.
            #
            # Modules are independent of the pending portal update (separate
            # registry, separate tarballs) — check them on this tick instead of
            # making them wait on the admin applying the portal update too.
            [ -x "$ROOT/module_ctl.sh" ] && "$ROOT/module_ctl.sh" auto_update >> "$LOG" 2>&1
        fi
    else
        case "$_json" in *'"error"'*) log "cron: could not look for an update: $(printf '%s' "$_json" | sed -n 's/.*"error":"\([^"]*\)".*/\1/p')" ;; *) log "cron: portal up to date" ;; esac
        # Even when no portal update is available, the NodeMCU may have missed its
        # firmware push because it was offline (or mid-coin-session) when the last
        # do_apply() called sync_nodemcu(). Re-check every cron tick so a late-coming
        # device catches up without waiting for the next full portal release.
        #
        # do_check() already fetched the manifest into $DL/manifest.txt, so mval()
        # works here at no extra cost. If the fetch failed, mval returns empty and
        # we skip gracefully.
        if [ "$OTA_NODEMCU" = "1" ]; then
            _cron_nver=$(mval nodemcu_version)
            if [ -n "$_cron_nver" ]; then
                log "cron: checking nodemcu firmware (manifest expects $_cron_nver)"
                sync_nodemcu
            else
                log "cron: no nodemcu_version in manifest — skipping nodemcu check"
            fi
        fi

        # Auto-update installed modules when MOD_AUTO_UPDATE is enabled (default:
        # on). No portal update landed on this tick, so this is what keeps
        # modules current in between portal releases (the other two branches
        # above each trigger it themselves — via do_apply() or directly).
        [ -x "$ROOT/module_ctl.sh" ] && "$ROOT/module_ctl.sh" auto_update >> "$LOG" 2>&1
    fi
}

# ---- auto-update toggle (persists OTA_AUTO in ota.env) ----
do_get_auto() { [ "$OTA_AUTO" = "1" ] && echo 1 || echo 0; }

do_set_auto() {
    case "$1" in 1) _v=1 ;; *) _v=0 ;; esac
    # as in do_set_channel. It was made in /tmp before: a power cut could leave no file at all (then: Stable, automatic updates on)
    _tmp=$(mktemp "$ENV_FILE.XXXXXX") || return 1
    { [ ! -f "$ENV_FILE" ] || sed '/^OTA_AUTO=/d' "$ENV_FILE"; } > "$_tmp" || { rm -f "$_tmp"; return 1; }
    printf '\nOTA_AUTO="%s"\n' "$_v" >> "$_tmp" && $BB sed -i '/./,$!d' "$_tmp" && grep -q "^OTA_AUTO=\"$_v\"" "$_tmp" \
        && mv "$_tmp" "$ENV_FILE" || { rm -f "$_tmp"; return 1; }
    busybox sync 2>/dev/null
    echo "$_v"
}

# ---- HTTPS certificate-check toggle (persists OTA_INSECURE_TLS in ota.env) ----
# 1 = wget runs with --no-check-certificate (verification OFF); 0 = verify
# against the CA bundle. The same key is honoured by module_ctl.sh and
# www2/sh/notify.sh, so this one switch covers updates, module installs and
# Telegram/Discord alerts. Driven from TMWI > Software Update.
do_set_channel() {
    case "$1" in stable|dev|lts) ;; *) echo "unknown channel"; return 1 ;; esac
    # Written beside ota.env and moved, so that a power cut leaves the old or the new file. Without this line (an ota.sh from before) it is stable
    _tmp=$(mktemp "$ENV_FILE.XXXXXX") || return 1
    { [ ! -f "$ENV_FILE" ] || sed '/^OTA_CHANNEL=/d' "$ENV_FILE"; } > "$_tmp" || { rm -f "$_tmp"; return 1; }
    printf '\nOTA_CHANNEL="%s"\n' "$1" >> "$_tmp" && $BB sed -i '/./,$!d' "$_tmp" && grep -q "^OTA_CHANNEL=\"$1\"" "$_tmp" \
        && mv "$_tmp" "$ENV_FILE" || { rm -f "$_tmp"; return 1; }
    busybox sync 2>/dev/null
    log "release channel: $1 (was $OTA_CHANNEL)"
    echo "$1"
}
do_get_insecure_tls() { [ "$OTA_INSECURE_TLS" = "1" ] && echo 1 || echo 0; }

do_set_insecure_tls() {
    case "$1" in 1) _v=1 ;; *) _v=0 ;; esac
    if [ -f "$ENV_FILE" ] && grep -q '^OTA_INSECURE_TLS=' "$ENV_FILE"; then
        # Temp file next to ota.env (same filesystem) so the mv is an atomic
        # rename, never a cross-fs copy that a power cut could truncate.
        _tmp=$(mktemp "$ENV_FILE.XXXXXX") || return 1
        if sed "s/^OTA_INSECURE_TLS=.*/OTA_INSECURE_TLS=\"$_v\"/" "$ENV_FILE" > "$_tmp"; then
            mv "$_tmp" "$ENV_FILE"
        else
            rm -f "$_tmp"; return 1
        fi
    else
        # Leading newline: harmless blank line in a sourced env file, and it
        # keeps the key off the end of a last line that has no trailing \n.
        printf '\nOTA_INSECURE_TLS="%s"\n' "$_v" >> "$ENV_FILE"
    fi
    if [ "$_v" = "1" ]; then
        log "HTTPS certificate verification DISABLED from the admin UI (OTA_INSECURE_TLS=1)"
    else
        log "HTTPS certificate verification ENABLED from the admin UI (OTA_INSECURE_TLS=0)"
    fi
    echo "$_v"
}

# ---- changelog (raw CHANGELOG.md from the repo) ----
do_changelog() {
    [ -n "$OTA_CHANGELOG_URL" ] || { echo "No changelog configured."; return 0; }
    mkdir -p "$DL"
    # The list of this channel, or the general one, which also has what is only in Dev so far
    if { fetch "$CH_BASE/$OTA_CHANNEL/CHANGELOG.md" "$DL/CHANGELOG.md" && grep -q '^# ' "$DL/CHANGELOG.md"; } \
        || { fetch "$OTA_CHANGELOG_URL" "$DL/CHANGELOG.md" && [ -s "$DL/CHANGELOG.md" ]; }; then
        cat "$DL/CHANGELOG.md"
    else
        echo "Could not fetch changelog."
    fi
}

# ---- coin-slot NodeMCU firmware push -----------------------------------------
# Version-GATED self-flash of the ESP8266 coin controller(s). Called at the end
# of a successful do_apply (and available standalone as `ota.sh nodemcu`).
#
# Why this never reflashes on a portal-only update: we compare each device's
# running FW_VERSION (GET /version) against the release manifest's
# nodemcu_version. A release that only touched www2/hotspot does NOT bump
# nodemcu_version, so running == release and that unit is skipped WITHOUT
# flashing.
#
# The image ships inside the release at hotspot/firmware/coin_nodemcu.bin, so
# after the hotspot swap it is already live and served by the captive httpd
# (busybox httpd -h /lmepisowifi/hotspot -p $PORTAL_PORT) at /firmware/
# coin_nodemcu.bin — the exact host:port every NodeMCU already reaches. Each
# device pulls it itself; we only hand it a signed authorisation.
#
# Auth mirrors wlanbasic.cgi's nm_push() / the firmware's /setwifi flow:
#   GET /version                          → gate
#   GET /nonce                            → single-use nonce
#   GET /update?md5=<hex>&token=<t>        t = md5(psk:nonce:md5:update)
#
# Multi-unit: pushes to every configured, ENABLED NodeMCU — the primary (#1,
# NODEMCU_IP/PORT/COIN_PSK in globals.env) plus any units listed in
# NODEMCU_EXTRA_FILE (ID|TITLE|IP|MAC|PORT|PSK|ENABLED). A unit with an empty
# IP/PSK is just that one unit's config being unset (e.g. the primary was
# deleted, or never configured on a hotspot-only box) — it is skipped
# INDIVIDUALLY rather than aborting the whole sync, so a box with no primary
# but a working #2 unit (or vice versa) still gets serviced.
_nodemcu_push_one() {
    _ph_label="$1"; _ph_ip="$2"; _ph_port="$3"; _ph_psk="$4"; _ph_nver="$5"; _ph_nmd5="$6"
    _ph_base="http://${_ph_ip}:${_ph_port:-8080}"

    # ---- GATE: Try to reach the device with retries (Network might still be settling) ----
    log "nodemcu $_ph_label: checking version at $_ph_base/version"
    _ph_vresp=""
    _ph_attempt=1
    while [ $_ph_attempt -le 3 ]; do
        _ph_vresp=$(wget -q -T 5 -O - "$_ph_base/version" 2>/dev/null)
        [ -n "$_ph_vresp" ] && break
        log "nodemcu $_ph_label: no reply (attempt $_ph_attempt/3), waiting..."
        sleep 10
        _ph_attempt=$((_ph_attempt + 1))
    done

    _ph_running=$(printf '%s' "$_ph_vresp" | sed -n 's/.*"fw":"\([^"]*\)".*/\1/p')

    if [ -z "$_ph_running" ]; then
        if [ -n "$_ph_vresp" ]; then
            log "nodemcu $_ph_label: device replied but version format is invalid: $_ph_vresp"
        else
            log "nodemcu $_ph_label: device at $_ph_ip is unreachable after 3 attempts"
        fi
        return 0
    fi

    # a unit that was flashed with a newer one over USB keeps it
    if ver_gt "$_ph_running" "$_ph_nver"; then
        log "nodemcu $_ph_label: running $_ph_running, newer than the release's $_ph_nver — left alone"
        return 0
    fi
    if [ "$_ph_running" = "$_ph_nver" ]; then
        log "nodemcu $_ph_label: already on $_ph_running — no flash needed"
        return 0
    fi
    log "nodemcu $_ph_label: running $_ph_running, release ships $_ph_nver — pushing update"

    # ---- signed handshake: nonce → update ----------------------------------
    _ph_nresp=$(wget -q -T 5 -O - "$_ph_base/nonce" 2>/dev/null)
    _ph_nonce=$(printf '%s' "$_ph_nresp" | grep -o '"nonce":"[^"]*"' | awk -F'"' '{print $4}' | head -n1)
    if [ -z "$_ph_nonce" ]; then
        log "nodemcu $_ph_label: no nonce from device — aborting push"; return 1
    fi
    _ph_tok=$(printf '%s' "${_ph_psk}:${_ph_nonce}:${_ph_nmd5}:update" | md5sum | awk '{print $1}')
    _ph_uresp=$(wget -q -T 20 -O - "$_ph_base/update?md5=${_ph_nmd5}&token=${_ph_tok}" 2>/dev/null)
    if printf '%s' "$_ph_uresp" | grep -q '"error":"busy"'; then
        log "nodemcu $_ph_label: coin session active — will retry on next cron/apply"
        return 0
    fi
    if ! printf '%s' "$_ph_uresp" | grep -q '"ok":true'; then
        log "nodemcu $_ph_label: update not accepted (resp=$_ph_uresp)"; return 1
    fi
    log "nodemcu $_ph_label: flash accepted, device downloading; verifying…"

    # ---- verify: device should come back reporting the new version --------
    _ph_i=0
    while [ "$_ph_i" -lt 15 ]; do
        sleep 4
        _ph_rv=$(wget -q -T 4 -O - "$_ph_base/version" 2>/dev/null | sed -n 's/.*"fw":"\([^"]*\)".*/\1/p')
        if [ "$_ph_rv" = "$_ph_nver" ]; then
            log "nodemcu $_ph_label: confirmed running $_ph_nver"
            notify "OTA: coin slot firmware ($_ph_label) updated to $_ph_nver"
            return 0
        fi
        _ph_i=$((_ph_i + 1))
    done
    log "nodemcu $_ph_label: could not confirm $_ph_nver after flash (last=$_ph_rv)"
    return 1
}

sync_nodemcu() {
    [ "$OTA_NODEMCU" = "1" ] || { log "nodemcu: push disabled (OTA_NODEMCU=0)"; return 0; }
    # globals.env (NODEMCU_IP/COIN_PSK) survives an uninstall, but the firmware
    # image and the portal that serves it do not — don't retry/push every tick.
    hotspot_on || { log "nodemcu: hotspot module not installed — skipping"; return 0; }

    _nver=$(mval nodemcu_version)
    _nmd5=$(mval nodemcu_md5)
    if [ -z "$_nver" ] || [ -z "$_nmd5" ]; then
        log "nodemcu: manifest has no nodemcu_version/nodemcu_md5 — nothing to push"
        return 0
    fi

    # The unit gets the file that is on this router. After a change to a channel with a lower version that is not the one the manifest means:
    # the unit would refuse it every time.
    if [ -f "$ROOT/hotspot/firmware/coin_nodemcu.bin" ] && [ "$(md5sum < "$ROOT/hotspot/firmware/coin_nodemcu.bin" | awk '{print $1}')" != "$_nmd5" ]; then
        log "nodemcu: the firmware on this router is not the $_nver of the manifest — nothing to push"
        return 0
    fi

    # Coin-slot connection details + PSK live in globals.env (user settings).
    NODEMCU_IP=""; NODEMCU_PORT="8080"; COIN_PSK=""; NODEMCU_1_ENABLED="1"
    NODEMCU_EXTRA_FILE="${NODEMCU_EXTRA_FILE:-/lmepisowifi/hotspot_data/nodemcus_extra.txt}"
    [ -f "$ROOT/globals.env" ] && . "$ROOT/globals.env"

    _any=0    # did we find at least one node worth checking (primary or extra)?
    _fail=0   # did any individual push explicitly fail?

    # Primary (#1). Its IP/PSK being empty just means #1 isn't configured
    # (deleted, or never set up on a box that only has extra units) — that's
    # not grounds to skip the extras below.
    if [ -n "$NODEMCU_IP" ] && [ -n "$COIN_PSK" ] && [ "${NODEMCU_1_ENABLED:-1}" = "1" ]; then
        _any=1
        _nodemcu_push_one "#1 (primary)" "$NODEMCU_IP" "${NODEMCU_PORT:-8080}" "$COIN_PSK" "$_nver" "$_nmd5" || _fail=1
    fi

    # Extras (#2+).
    if [ -f "$NODEMCU_EXTRA_FILE" ]; then
        while IFS='|' read -r _nid _ntitle _nip _nmac _nport _npsk _nen; do
            case "$_nid" in ''|*[!0-9]*) continue ;;
            esac
            [ "${_nen:-1}" = "1" ] || continue
            [ -n "$_nip" ] && [ -n "$_npsk" ] || continue
            _any=1
            _nodemcu_push_one "#${_nid} (${_ntitle:-unit $_nid})" "$_nip" "${_nport:-8080}" "$_npsk" "$_nver" "$_nmd5" || _fail=1
        done < "$NODEMCU_EXTRA_FILE"
    fi

    if [ "$_any" = "0" ]; then
        log "nodemcu: NODEMCU_IP/COIN_PSK not set in globals.env and no extra units configured — skipping"
        return 0
    fi

    return $_fail
}

# ---- dispatch ----
case "$1" in
    check)    do_check ;;
    apply)    rm -f "$ROOT/.ota_skip"; do_apply "$2" ;;
    rollback) do_rollback ;;
    cron)     do_cron ;;
    # Internal only: do_apply() relaunches a freshly-swapped ota.sh under this
    # verb for an immediate self-heal pass once the apply that installed it has
    # fully exited. Deliberately left out of the usage line below — it's
    # plumbing, not a command an operator needs — but harmless to run by hand:
    # it just waits out any in-progress lock, then does the same thing `cron` does.
    _postapply_cron) _wait_for_unlock; do_cron ;;
    changelog) do_changelog ;;
    get_auto) do_get_auto ;;
    busy)     ota_busy ;;
    set_auto) do_set_auto "$2" ;;
    get_channel) echo "$OTA_CHANNEL" ;;
    set_channel) do_set_channel "$2" ;;
    get_insecure_tls) do_get_insecure_tls ;;
    set_insecure_tls) do_set_insecure_tls "$2" ;;
    nodemcu)  mkdir -p "$DL"; fetch "$OTA_MANIFEST_URL" "$DL/manifest.txt" && sync_nodemcu ;;
    status)   cat "$STATUS_FILE" 2>/dev/null || echo "idle" ;;
    log)      cat "$LOG" 2>/dev/null ;;
    *) echo "usage: $0 {check|apply [version]|rollback|cron|changelog|get_auto|set_auto 0|1|get_channel|set_channel stable|dev|lts|get_insecure_tls|set_insecure_tls 0|1|nodemcu|status|log}" ; exit 2 ;;
esac
