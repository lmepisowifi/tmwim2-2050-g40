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
# module_ctl.sh — www2 module manager for lmepisowifi
# RTL9607C ONT | /lmepisowifi = ubifs (rw)
#
# Makes optional features installable + uninstallable from GitHub WITHOUT
# changing how the base OTA (ota.sh) works. Known modules:
#   hotspot    — the whole Hotspot / Piso-Wifi subsystem (ships in the base;
#                auto-marked "installed" on existing devices via migration).
#   tailscale  — Tailscale VPN (NOT in the base; never auto-installed — old
#                devices start out without it and opt in from the Modules page).
#   acs        — Access Points: a TR-069 server for other access points. Like tailscale, only for those who install it.
#
#   module_ctl.sh list                 # JSON: available modules + install state
#   module_ctl.sh status <id>          # JSON for one module
#   module_ctl.sh is-active <id>       # exit 0 if installed (for startup.sh)
#   module_ctl.sh install <id> [ver]   # download+verify+lay down+post-install
#   module_ctl.sh uninstall <id>       # stop+remove program files (keep data)
#   module_ctl.sh reconcile            # enforce saved state (boot + post-OTA)
#
# State (device-local, gitignored, never in any release payload, survives OTA):
#   /lmepisowifi/modules/<id>.state         -> "installed" | "uninstalled"
#   /lmepisowifi/modules/<id>.version       -> installed module version
#   /lmepisowifi/hotspot_data/<id>.assets/  -> preserved portal images/favicon/
#                                              audio (hotspot), restored on reinstall
#
# Uninstall keeps operator data: hotspot keeps hotspot_data/ (now including the
# preserved portal images/favicon/audio above) + globals.env settings; tailscale
# keeps everything under /config/ (state + config).
# ============================================================

# System > System Log (does nothing while the log is off)
[ -f /lmepisowifi/www2/sh/syslog.sh ] && . /lmepisowifi/www2/sh/syslog.sh || { log_to() { :; }; log_on() { return 1; }; }

ROOT="/lmepisowifi"
BB="busybox"
MODDIR="$ROOT/modules"
GLOBALS="$ROOT/globals.env"
ENV_FILE="$ROOT/ota.env"
DL="/tmp/module_dl"
LOG="/tmp/module_ctl.log"
TS_CTL="$ROOT/tailscale/tailscale_ctl.sh"
ACS_CTL="$ROOT/acs/acs_ctl.sh"

MODULES="hotspot tailscale acs doom"

OTA_REPO="lmepisowifi/tmwim2-2050-g40"
OTA_BRANCH="main"
OTA_MANIFEST_URL=""
OTA_CHANNEL="stable"           # release channel, see ota.sh
OTA_CACERT="$ROOT/cacert.pem"  # operator-supplied bundle (optional override)
OTA_INSECURE_TLS="0"           # ota.env: 1 = skip HTTPS certificate verification (NOT recommended)
MOD_AUTO_UPDATE="1"            # default on; ota.env may set "0" to disable
# Shipped defaults (defaults.ota.env), then device-local overrides (ota.env).
[ -f "$ROOT/defaults.ota.env" ] && . "$ROOT/defaults.ota.env"
[ -f "$ENV_FILE" ] && . "$ENV_FILE"
# Same shipped-bundle fallback as ota.sh (see the comment there).
[ -f "$OTA_CACERT" ] || OTA_CACERT="$ROOT/www2/sh/cacert.pem"

mkdir -p "$MODDIR" 2>/dev/null
log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*" >> "$LOG" 2>/dev/null; log_to modules notice "$*"; }
json_esc() { printf '%s' "$1" | $BB sed 's/\\/\\\\/g; s/"/\\"/g'; }

# ── Per-module definitions ──────────────────────────────────────────────────
# Files each module owns (relative to $ROOT). Operator data/config is NOT here.
hotspot_files() {
    cat <<'EOF'
hotspot
lmehspt.sh
sch
iptables
www2/cgi-bin/hotspot.cgi
www2/hotspot*.html
EOF
}
tailscale_files() {
    cat <<'EOF'
tailscale
www2/tailscale.html
www2/cgi-bin/tailscale.cgi
EOF
}
acs_files() {
    cat <<'EOF'
acs
www2/acs.html
www2/cgi-bin/acs.cgi
EOF
}
doom_files() {
    cat <<'EOF'
doom
www2/doom.html
www2/cgi-bin/doom.cgi
EOF
}
# the game runs only while its page is open (www2/cgi-bin/doom.cgi): an update or a removal ends it
doom_stop() {
    _dp=$($BB cat /tmp/doom/pid 2>/dev/null)
    case "$_dp" in ""|*[!0-9]*) return 0 ;; esac
    $BB grep -q doomlme "/proc/$_dp/cmdline" 2>/dev/null && kill "$_dp" 2>/dev/null
    return 0
}
module_files() { case "$1" in hotspot) hotspot_files ;; tailscale) tailscale_files ;; acs) acs_files ;; doom) doom_files ;; esac }
module_name()  { case "$1" in hotspot) echo "Hotspot / Piso-Wifi" ;; tailscale) echo "Tailscale VPN" ;; acs) echo "Access Points (TR-069)" ;; doom) echo "Doom" ;; *) echo "$1" ;; esac }

# A file that must exist in a valid payload / on a present install.
module_sentinel() { case "$1" in hotspot) echo "lmehspt.sh" ;; tailscale) echo "tailscale/tailscaled-small" ;; acs) echo "acs/acsd" ;; doom) echo "doom/doomlme" ;; esac }
files_present()   { [ -e "$ROOT/$(module_sentinel "$1")" ] || { [ "$1" = hotspot ] && [ -d "$ROOT/hotspot" ]; }; }

# Should a device with NO saved state be auto-marked installed on first boot?
# hotspot: yes when the built-in files are present (don't break old devices).
# tailscale: NEVER — old devices didn't ship it, so it must be opted into.
migrate_installed() { case "$1" in hotspot) files_present hotspot ;; *) return 1 ;; esac; }

# ── Registry (modules.txt) ──────────────────────────────────────────────────
modules_url() {
    local b="https://cdn.jsdelivr.net/gh/${OTA_REPO}@${OTA_BRANCH}"
    [ -z "$OTA_MANIFEST_URL" ] || b=${OTA_MANIFEST_URL%/manifest.txt}
    case "$OTA_CHANNEL" in dev|lts) b="$b/channels/$OTA_CHANNEL" ;; esac      # everything else is stable
    echo "$b/modules.txt"
}
# mod_newer A B: is version A higher than B? No version, or "unknown", is the lowest
mod_newer() {
    $BB awk -v a="$1" -v b="$2" 'BEGIN { n = split(a, x, "."); m = split(b, y, "."); for (i = 1; i <= n || i <= m; i++) if (x[i] + 0 != y[i] + 0) exit !(x[i] + 0 > y[i] + 0); exit 1 }'
}
cdnify() {
    case "$1" in
        https://raw.githubusercontent.com/*)
            _rest=${1#https://raw.githubusercontent.com/}
            _o=$(echo "$_rest" | cut -d/ -f1); _r=$(echo "$_rest" | cut -d/ -f2)
            _ref=$(echo "$_rest" | cut -d/ -f3); _p=$(echo "$_rest" | cut -d/ -f4-)
            [ -n "$_o$_r$_ref$_p" ] && echo "https://cdn.jsdelivr.net/gh/${_o}/${_r}@${_ref}/${_p}" || echo "$1" ;;
        *) echo "$1" ;;
    esac
}
# HTTPS verification options for wget: verify against the CA bundle whenever
# one is installed; only a device that has no bundle yet (first update that
# ships it) or an operator who set OTA_INSECURE_TLS=1 skips verification.
_tls_opts() {
    if [ "$OTA_INSECURE_TLS" = "1" ]; then
        printf '%s' "--no-check-certificate"
    elif [ -f "$OTA_CACERT" ]; then
        printf '%s' "--ca-certificate=$OTA_CACERT"
    else
        log "WARNING: no CA bundle installed - HTTPS certificate NOT verified"
        printf '%s' "--no-check-certificate"
    fi
}
# ── DNS guard ───────────────────────────────────────────────────────────────
# Every download needs name resolution, but the public-DNS fallback (1.1.1.1 /
# 8.8.8.8 in /etc/resolv.conf) used to exist only inside the hotspot module's
# watchdog. With hotspot uninstalled, a reboot left the vendor resolver alone
# and EVERY module — hotspot included — became impossible to install.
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
fetch() {
    _u=$(cdnify "$1")
    dns_guard "$_u"
    _wf="--https-only -t 3 -T 30 --retry-connrefused -U lmepisowifi-modctl $(_tls_opts)"
    wget $_wf -q -O "$2" "$_u"
}
# fetch_large — for module tarballs on slow connections. Uses a 5-minute
# read timeout (-T 300) so a large download that would exceed the 30-second
# chunk window in fetch() doesn't produce a partial file that then fails the
# sha256 check with a misleading "checksum_mismatch" error. -c resumes from
# an existing partial file at $2 (a no-op if $2 doesn't exist yet), which is
# what lets fetch_large_retry() below continue a stalled download instead of
# restarting it from byte 0.
fetch_large() {
    _u=$(cdnify "$1")
    dns_guard "$_u"
    _wf="--https-only -c -t 2 -T 300 --retry-connrefused -U lmepisowifi-modctl $(_tls_opts)"
    wget $_wf -q -O "$2" "$_u"
}
# fetch_large already retries transient hiccups WITHIN one connection attempt
# (-t 2 above). This retries across whole DROPPED connections — a link that
# stalls or resets for longer than that isn't rare on a weak wifi link to the
# ONT or a mobile hotspot, and previously a single such drop anywhere in the
# transfer meant giving up outright ("download_failed"), which is where most
# reports of a failed install on a bad connection came from. Three attempts
# with a short backoff, resuming via fetch_large's -c instead of paying for
# the download again from the start each time, gives a flaky link a real
# chance. This runs inside the background job modules.cgi already forks for
# install, so nothing client-side is left waiting on it.
fetch_large_retry() { # fetch_large_retry <url> <out>
    _flu="$1"; _flo="$2"; _fln=1; _flmax=3
    while [ "$_fln" -le "$_flmax" ]; do
        if [ "$_fln" -eq 1 ]; then set_mod_status "downloading"; else set_mod_status "download_retry_$((_fln - 1))"; fi
        fetch_large "$_flu" "$_flo" && return 0
        [ "$_fln" -eq "$_flmax" ] && break
        log "fetch_large_retry: attempt $_fln failed (connection dropped or stalled) — retrying"
        sleep $((_fln * 5))
        _fln=$((_fln + 1))
    done
    rm -f "$_flo" 2>/dev/null
    return 1
}
# set_mod_status — write a granular phase label to the per-module status file
# that modules.cgi set via the MOD_STATUS_FILE environment variable. No-op
# when MOD_STATUS_FILE is not set (e.g. when called from the CLI directly).
set_mod_status() { [ -n "$MOD_STATUS_FILE" ] && printf '%s' "$1" > "$MOD_STATUS_FILE" 2>/dev/null; }
# set_mod_size — total download size in bytes (0 = unknown), written beside the status file as
# "<status file>.size". modules.cgi install_status reports it together with how many bytes of
# $DL/<id>/mod.tar.gz exist so far; the Modules page turns the two into its progress bar.
# Same no-op-without-MOD_STATUS_FILE rule as set_mod_status.
set_mod_size() { [ -n "$MOD_STATUS_FILE" ] && printf '%s' "$1" > "$MOD_STATUS_FILE.size" 2>/dev/null; }
reg_field() { # reg_field <file> <id> <key>
    $BB awk -v want="$2" -v key="$3" '
        /^[[:space:]]*#/ { next }
        /^[[:space:]]*$/ { cur=""; next }
        { eq=index($0,"="); if(!eq) next; k=substr($0,1,eq-1); v=substr($0,eq+1);
          gsub(/^[ \t]+|[ \t]+$/,"",k); }
        k=="id" { cur=v }
        cur==want && k==key { print v; exit }
    ' "$1"
}

# ── State helpers ───────────────────────────────────────────────────────────
state_of()   { [ -f "$MODDIR/$1.state" ] && $BB tr -d ' \t\r\n' < "$MODDIR/$1.state" || echo ""; }
version_of() { [ -f "$MODDIR/$1.version" ] && $BB tr -d ' \t\r\n' < "$MODDIR/$1.version" || echo ""; }
# Beside it and renamed: emptied first and then written, a power cut left it empty, and an empty state of Tailscale or Access Points means "remove"
put_word()   { [ "$(cat "$1" 2>/dev/null)" = "$2" ] && return 0; printf '%s\n' "$2" > "$1.new" && busybox sync 2>/dev/null; mv "$1.new" "$1"; busybox sync 2>/dev/null; }
set_state()  { put_word "$MODDIR/$1.state" "$2"; }
set_version(){ put_word "$MODDIR/$1.version" "$2"; }

# ── Install lock ─────────────────────────────────────────────────────────────
# Stops two installs of the SAME module from running at once — an impatient
# extra click on Install, two browser tabs open to the Modules page, or the
# 6-hour auto_update cron firing while someone is also installing that module
# by hand all used to race on the same $DL/stage and $ROOT, occasionally
# leaving the per-module result file empty when both tried to write it at the
# same moment (surfaced to the user as a bare "unknown_error"). mkdir is
# atomic on the underlying filesystem, so "did I just create this directory"
# is a safe test-and-set without needing a separate lockfile utility (flock
# isn't guaranteed to exist in a minimal BusyBox build). The pid inside lets a
# later caller tell a genuinely-still-running install apart from a stale lock
# left behind by one that was killed (SIGKILL, reboot, OOM) before it got a
# chance to clean up after itself — see install_lock_live().
lock_dir_for() { echo "$MODDIR/$1.installing"; }
# Start time (field 22 of /proc/<pid>/stat, jiffies since boot) of a pid.
# Stored beside the pid in the lock: the lock dir lives on ubifs and survives a
# power cut, so after a reboot the recorded pid can belong to an unrelated live
# process; pid + start time identifies the real owner.
proc_start() { # proc_start <pid>
    [ -r "/proc/$1/stat" ] || return 1
    $BB sed 's/^.*) //' "/proc/$1/stat" 2>/dev/null | $BB awk '{print $20}'
}
install_lock_live() { # install_lock_live <id> — exit 0 iff a live process holds the lock
    _lld=$(lock_dir_for "$1")
    [ -d "$_lld" ] || return 1
    _llp=$($BB tr -d ' \t\r\n' < "$_lld/pid" 2>/dev/null)
    if [ -z "$_llp" ]; then
        # acquire_install_lock() makes the dir first and writes pid a moment
        # later; a caller landing in that gap used to see "no owner", call the
        # lock stale and take it. Give the owner a second to finish writing.
        sleep 1
        _llp=$($BB tr -d ' \t\r\n' < "$_lld/pid" 2>/dev/null)
        [ -n "$_llp" ] || return 1
    fi
    kill -0 "$_llp" 2>/dev/null || return 1
    _lls=$($BB tr -d ' \t\r\n' < "$_lld/start" 2>/dev/null)
    # No recorded start time (lock from an older module_ctl.sh, or no /proc):
    # fall back to trusting kill -0.
    [ -z "$_lls" ] && return 0
    [ "$(proc_start "$_llp")" = "$_lls" ]
}
acquire_install_lock() { # acquire_install_lock <id> — return 0 if acquired, 1 if held by a live process
    _lid="$1"; _ld=$(lock_dir_for "$_lid"); _lt=0
    while [ "$_lt" -lt 2 ]; do
        if mkdir "$_ld" 2>/dev/null; then
            proc_start "$$" > "$_ld/start" 2>/dev/null   # start first, pid last:
            echo "$$" > "$_ld/pid" 2>/dev/null           # a visible pid implies a visible start
            return 0
        fi
        install_lock_live "$_lid" && return 1
        # Lock dir exists but its owner is gone (killed, or power cut) — stale.
        # Move it aside atomically instead of rm -rf then mkdir: with two racing
        # callers the second rm -rf could delete the first one's brand-new lock.
        mv "$_ld" "$_ld.stale.$$" 2>/dev/null
        rm -rf "$_ld.stale.$$" 2>/dev/null
        _lt=$((_lt + 1))
    done
    return 1
}
release_install_lock() { rm -rf "$(lock_dir_for "$1")" 2>/dev/null; }

# Append-safe: if the file's last line has no trailing newline, a bare >> glues
# the new KEY="v" onto it and corrupts both assignments.
ensure_nl() { [ -s "$1" ] && [ -n "$($BB tail -c 1 "$1")" ] && echo >> "$1"; return 0; }
set_global() {
    [ -f "$GLOBALS" ] || : > "$GLOBALS"
    if $BB grep -q "^$1=" "$GLOBALS" 2>/dev/null; then
        $BB sed -i "s|^$1=.*|$1=\"$2\"|" "$GLOBALS"
    else
        ensure_nl "$GLOBALS"
        printf '%s="%s"\n' "$1" "$2" >> "$GLOBALS"
    fi
    busybox sync 2>/dev/null
}

# ── hotspot lifecycle (unchanged behavior) ─────────────────────────────────
# Data-based rates (spec 7.4.2 R2a): a running data customer's balance is counted in RAM and the kill below leaves no
# snapshot, so save it first with the installed datalib.sh (data_flush_all: the live balances into hotspot_data/data_balances.txt;
# nobody is paused). Subshell, because datalib.sh and coin_config.env define many globals. Bounded: the library's own wait for
# DATA_LOCK is about 3 s, this loop gives the whole job MOD_DATA_WAIT seconds (default 5), then the stop goes on regardless, so a lock held by
# someone else never hangs an install, update or uninstall (D-38). Does nothing when no data session is running or the library is
# not there (an older hotspot). Runs in mod_prestop, so at an uninstall the library is still on disk.
hotspot_data_flush() {
    [ -f "$ROOT/hotspot/datalib.sh" ] || return 0
    [ -s "${DATA_ACTIVE_FILE:-/tmp/data_active.txt}" ] || return 0
    (
        [ -f /tmp/coin_config.env ] && . /tmp/coin_config.env
        . "$ROOT/hotspot/datalib.sh" || exit 1
        type data_flush_all >/dev/null 2>&1 || exit 1
        _data_self_pid                          # a background subshell must name its own PID in DATA_LOCK
        DATA_LOCK_POLLS=30                      # tenth-seconds
        data_flush_all
    ) >/dev/null 2>&1 &
    _hdf_pid=$!; _hdf_i=0
    while kill -0 "$_hdf_pid" 2>/dev/null && [ "$_hdf_i" -lt "${MOD_DATA_WAIT:-5}" ]; do sleep 1; _hdf_i=$((_hdf_i + 1)); done
    if kill -0 "$_hdf_pid" 2>/dev/null; then
        kill "$_hdf_pid" 2>/dev/null; wait "$_hdf_pid" 2>/dev/null
        logger -t module_ctl "hotspot_stop: data flush still running after ${_hdf_i}s, stopping anyway" 2>/dev/null
        return 0
    fi
    wait "$_hdf_pid" 2>/dev/null
    return 0
}
hotspot_stop() {
    # One that is still starting too: the new one gave way to it, while it went on without the coin slot, or read on in the middle of the new file
    _hs_p=""; { read -r _hs_p < /tmp/lmehspt.starting/pid; } 2>/dev/null
    if [ -n "$_hs_p" ] && $BB grep -q lmehspt "/proc/$_hs_p/cmdline" 2>/dev/null; then
        kill -9 "$_hs_p" 2>/dev/null; log "the hotspot was still starting: ended, it starts again afterwards"
    fi
    rm -f /tmp/lmehspt.starting/pid; rmdir /tmp/lmehspt.starting 2>/dev/null
    hotspot_data_flush
    [ -f /tmp/hotspot_watchdog.pid ] && { kill -9 "$(cat /tmp/hotspot_watchdog.pid)" 2>/dev/null; rm -f /tmp/hotspot_watchdog.pid; }
    [ -f /tmp/hotspot_dhcp.pid ] && { kill -9 "$(cat /tmp/hotspot_dhcp.pid)" 2>/dev/null; rm -f /tmp/hotspot_dhcp.pid; }
    for _pid in $($BB ps | $BB grep httpd | $BB grep -v grep | $BB grep -F "hotspot/httpd.conf" | $BB awk '{print $1}'); do
        kill -9 "$_pid" 2>/dev/null
    done
    rm -f /tmp/coin_enabled 2>/dev/null
}
# hotspot_stop above only kills processes. On a real removal, also take down what
# the daemon left in the kernel (htb roots, anti-tether marks and TTL clamp, the
# HOTSPOT chains, br1) by running its own cleanup_old_hotspot: the same call the
# admin Stop makes in hotspot.cgi. Subshell, because lmehspt.sh redefines BB and
# many other globals. Never touches hardware NAT (that is mod_postremove, D-17).
# Skipped when lmehspt.sh is already gone or has no such function.
hotspot_teardown() {
    [ -f "$ROOT/lmehspt.sh" ] || return 0
    (
        LMEHSPT_LIB_ONLY=1
        . "$ROOT/lmehspt.sh" --lib
        type cleanup_old_hotspot >/dev/null 2>&1 && cleanup_old_hotspot
    ) >/dev/null 2>&1 || true
    return 0
}
hotspot_start() {
    [ -x "$ROOT/lmehspt.sh" ] || chmod +x "$ROOT/lmehspt.sh" 2>/dev/null
    [ -f "$ROOT/lmehspt.sh" ] && "$ROOT/lmehspt.sh" >/dev/null 2>&1 &
}
preserve_assets() {
    # Only a genuinely-installed instance can hold real, live customization
    # worth capturing. If $1's saved state isn't "installed" right now,
    # whatever's sitting in hotspot/img got there some other way — most
    # often a base OTA re-laying the hotspot component while the module is
    # uninstalled (see do_reconcile's cleanup branch below), which ships its
    # own generic default images, not anything an operator uploaded. The
    # same is true if this fires from do_install() on a fresh/reinstall
    # (state not yet "installed" at that point) rather than an in-place
    # upgrade of a live module. Snapshotting in either case would overwrite
    # the last real snapshot with junk (or emptiness), so leave the existing
    # snapshot untouched whenever there's no live install to take it from.
    [ "$(state_of "$1")" = "installed" ] || return 0
    _a="$ROOT/hotspot_data/$1.assets"
    rm -rf "${_a:?}"; mkdir -p "$_a/img" "$_a/audio"
    : > "$_a/.moving"; busybox sync 2>/dev/null      # until the state says "uninstalled": after a power cut in between, do_reconcile brings them back
    # moved, not copied: this is only for a removal, and a full flash (a good reason to remove something) has no room for a second copy
    for f in "$ROOT"/hotspot/img/promo[1-5].* "$ROOT"/hotspot/img/portal_logo.* "$ROOT/hotspot/img/favicon.ico"; do
        [ -e "$f" ] && mv "$f" "$_a/img/" 2>/dev/null
    done
    for f in "$ROOT"/hotspot/audio/*; do [ -e "$f" ] && mv "$f" "$_a/audio/" 2>/dev/null; done
    busybox sync 2>/dev/null
}
# keep_uploads STAGE: takes out of a new version what the owner has a file of his own for, or has switched off. So these files are never touched.
keep_uploads() {
    for f in "$ROOT"/hotspot/img/promo[1-5].* "$ROOT"/hotspot/img/portal_logo.* "$ROOT/hotspot/img/favicon.ico"; do
        [ -e "$f" ] && rm -f "${1:?}/hotspot/img/${f##*/}" 2>/dev/null
    done
    # by slot: a shipped coin_sound.mp3 beside an uploaded coin_sound.ogg was played instead of it
    for f in "$ROOT"/hotspot/audio/*; do [ -e "$f" ] || continue; f=${f##*/}; rm -f "${1:?}/hotspot/audio/${f%.*}".* 2>/dev/null; done
    [ -f "$ROOT/hotspot_data/.audio_cleared" ] && while read -r f; do
        case "$f" in ''|*[!a-z_]*) ;; *) rm -f "${1:?}/hotspot/audio/${f:?}".* 2>/dev/null ;; esac
    done < "$ROOT/hotspot_data/.audio_cleared"
    return 0
}
restore_assets() {
    _a="$ROOT/hotspot_data/$1.assets"
    # One-time migration: devices that uninstalled before this moved from
    # modules/<id>.assets/ into hotspot_data/ still have their preserved
    # files at the old path — bring them along instead of losing them.
    if [ ! -d "$_a" ] && [ -d "$MODDIR/$1.assets" ]; then
        mkdir -p "$ROOT/hotspot_data"
        mv "$MODDIR/$1.assets" "$_a" 2>/dev/null
    fi
    [ -d "$_a" ] || return 0
    [ -d "$_a/img" ]   && { mkdir -p "$ROOT/hotspot/img";   cp -a "$_a/img/"* "$ROOT/hotspot/img/" 2>/dev/null; }
    # The bundle's default of a slot goes first: beside an uploaded coin_sound.ogg the shipped coin_sound.mp3 was played.
    if [ -d "$_a/audio" ]; then
        for f in "$_a"/audio/*; do [ -e "$f" ] || continue; f=${f##*/}; rm -f "${ROOT:?}/hotspot/audio/${f%.*}".* 2>/dev/null; done
    fi
    if [ -f "$ROOT/hotspot_data/.audio_cleared" ]; then
        while read -r f; do case "$f" in ''|*[!a-z_]*) ;; *) rm -f "${ROOT:?}/hotspot/audio/${f:?}".* 2>/dev/null ;; esac; done < "$ROOT/hotspot_data/.audio_cleared"
    fi
    [ -d "$_a/audio" ] && { mkdir -p "$ROOT/hotspot/audio"; cp -a "$_a/audio/"* "$ROOT/hotspot/audio/" 2>/dev/null; }
    busybox sync 2>/dev/null
}

# gc_legacy_assets — finish (or redo) the modules/<id>.assets -> hotspot_data/
# migration that restore_assets() above only *starts*. restore_assets() only
# migrates when hotspot_data/<id>.assets doesn't exist yet; on a device where
# preserve_assets() snapshotted fresh files into hotspot_data/<id>.assets
# BEFORE restore_assets() ever got a chance to run (e.g. a base OTA re-laying
# hotspot while the module happened to be mid-reinstall), that guard is
# permanently false from then on — the old modules/<id>.assets copy is never
# looked at again, but nothing ever deletes it either. It just sits there,
# several MB of dead weight, on a filesystem that's often only tens of MB to
# begin with. Running this every boot/reconcile (rather than only at hotspot
# install time) means every affected device self-heals on its own, without
# needing the hotspot module itself to be reinstalled or updated first.
gc_legacy_assets() {
    _old="$MODDIR/$1.assets"
    [ -d "$_old" ] || return 0
    _new="$ROOT/hotspot_data/$1.assets"
    if [ -d "$_new" ]; then
        rm -rf "$_old" 2>/dev/null
        log "reconcile: removed stale legacy $_old (already superseded by $_new)"
    else
        mkdir -p "$ROOT/hotspot_data"
        mv "$_old" "$_new" 2>/dev/null
        log "reconcile: migrated legacy $_old -> $_new"
    fi
}

# ── Generic per-module hooks ────────────────────────────────────────────────
mod_postinstall() {   # $2 = stopped: an update of a hotspot that the admin had switched off; fresh: a new installation of Tailscale
    case "$1" in
        hotspot)   if [ "$2" = stopped ]; then
                       log "hotspot is switched off in Hotspot > Controls — it stays off"
                   else
                       set_global HOTSPOT_ENABLED 1; hotspot_start
                   fi ;;
        tailscale) [ -x "$TS_CTL" ] || chmod +x "$TS_CTL" 2>/dev/null
                   [ -x "$TS_CTL" ] && "$TS_CTL" postinstall $2 >/dev/null 2>&1 ;;
        acs)       [ -f "$ACS_CTL" ] && sh "$ACS_CTL" postinstall >/dev/null 2>&1 </dev/null ;;
    esac
}
mod_prestop() {   # stop services; $2 = remove: also rescue data, BEFORE files are removed
    case "$1" in
        hotspot)   hotspot_stop; [ "$2" = remove ] && preserve_assets hotspot ;;
        tailscale) [ -x "$TS_CTL" ] && "$TS_CTL" preuninstall >/dev/null 2>&1 ;;
        acs)       [ -f "$ACS_CTL" ] && sh "$ACS_CTL" preuninstall >/dev/null 2>&1 </dev/null ;;
        doom)      doom_stop ;;
    esac
}
mod_preremove() { # real removal only, files still present: do_uninstall and reconcile's cleanup branch. Never install or update (they only call mod_prestop).
    case "$1" in
        hotspot)   hotspot_teardown ;;
    esac
}
mod_postremove() {
    case "$1" in
        hotspot)   set_global HOTSPOT_ENABLED 0
                   # Hardware NAT (D-17 R3): lmehspt.sh is already gone here, so
                   # restore it inline, and only if the daemon turned it off (the
                   # marker is in tmpfs). Runs on uninstall and when reconcile
                   # removes re-laid files of an uninstalled module; never on
                   # install or update (those only call mod_prestop and
                   # mod_postinstall), so a restart does not turn it back on.
                   if [ -f /tmp/hotspot_hwnat_off ]; then
                       { echo 1 > /proc/fc/ctrl/hwnat; } 2>/dev/null
                       rm -f /tmp/hotspot_hwnat_off
                   fi
                   # The state word describes a running hotspot; stale after a removal
                   # (hwnat_restore removes it the same way on an admin stop).
                   rm -f /tmp/hotspot_hwnat_state ;;
        tailscale) : ;;   # /config state + config are intentionally preserved
    esac
}

remove_files() {
    module_files "$1" | while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        case "$rel" in ""|hotspot_data|globals.env|config|.|..|/*|*..*) continue ;; esac
        # $rel is deliberately unquoted: entries such as www2/hotspot*.html are
        # globs (the same pattern release.yml packs into the module tarball), so
        # a page added to the module later is removed on uninstall without this
        # list needing an edit. An unmatched glob stays literal and is skipped.
        for _p in "$ROOT"/$rel; do
            [ -e "$_p" ] || [ -L "$_p" ] || continue
            rm -rf "$_p" 2>/dev/null
        done
    done
    busybox sync 2>/dev/null
}

# Prints "y" when some file the module owns is still on disk. files_present looks only at the
# sentinel (lmehspt.sh) and hotspot/, the first two entries remove_files deletes, so after a cut
# in the middle of the list it says "gone" while pages remain. Same list and same skips as
# remove_files; removes and writes nothing.
files_left() {
    module_files "$1" | while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        case "$rel" in ""|hotspot_data|globals.env|config|.|..|/*|*..*) continue ;; esac
        for _p in "$ROOT"/$rel; do
            if [ -e "$_p" ] || [ -L "$_p" ]; then echo y; break 2; fi
        done
    done
}

# Is the mod_postremove half of an uninstall still undone? hotspot: globals.env still has
# HOTSPOT_ENABLED set to anything but 0 (the first thing mod_postremove writes), or one of the
# two tmpfs hardware-NAT markers is still there. Reads only: a clean boot writes and syncs nothing.
postremove_pending() {
    case "$1" in
        hotspot)
            if [ -f /tmp/hotspot_hwnat_off ] || [ -f /tmp/hotspot_hwnat_state ]; then return 0; fi
            if [ -f "$GLOBALS" ] && $BB grep -q '^HOTSPOT_ENABLED=' "$GLOBALS" 2>/dev/null &&
               ! $BB grep -Eq '^HOTSPOT_ENABLED=("0"|0)[[:space:]]*$' "$GLOBALS" 2>/dev/null; then return 0; fi
            return 1 ;;
        *) return 1 ;;
    esac
}

# ============================================================
# reconcile — enforce the saved state for every module. Safe on every boot
# and after every base OTA. Migrates first-seen devices, and makes an
# uninstall stick (a base OTA that re-lays a module's files gets undone here).
# ============================================================
# An update of Tailscale takes its line out of the start file and puts it back at the end. After a power cut in between it was on, and never started.
heal_ts_boot() {
    _hs="$ROOT/www2/sh/startup.sh"
    $BB grep -q '^TS_ENABLED="*1"*' /config/tailscale/config.env 2>/dev/null || return 0
    $BB grep -q '^# --- BEGIN_TAILSCALE ---' "$_hs" 2>/dev/null && ! $BB grep -q '^( */lmepisowifi/tailscale/tailscale_ctl.sh boot )' "$_hs" || return 0
    $BB awk '{ print } /^# --- BEGIN_TAILSCALE ---/ { print "( /lmepisowifi/tailscale/tailscale_ctl.sh boot ) &" }' "$_hs" > "$_hs.new" && [ -s "$_hs.new" ] \
        && chmod 755 "$_hs.new" && mv "$_hs.new" "$_hs" && log "reconcile: Tailscale is on, its line in the start file was missing"
    rm -f "${_hs:?}.new" 2>/dev/null; busybox sync 2>/dev/null
}

# ── Room, and putting the new files in place ────────────────────────────────
kb_free() { $BB df -k "$1" 2>/dev/null | $BB awk 'END { print $(NF-2) + 0 }'; }
kb_total() { $BB df -k "$1" 2>/dev/null | $BB awk 'END { print $(NF-4) + 0 }'; }
# room_ram BYTES: the package and its unpacked files are in /tmp, which is RAM, at the same time
room_ram() {
    [ "${1:-0}" -gt 0 ] 2>/dev/null || return 0
    _rr=$(( $1 / 1000 * 22 / 10 + 4000 ))
    _rm=$($BB awk '/^MemAvailable:/ { a = $2 } /^MemFree:/ { f = $2 } END { print (a == "" ? f : a) + 0 }' /proc/meminfo 2>/dev/null)
    [ "${_rm:-0}" -eq 0 ] || [ "$_rm" -ge "$_rr" ] || { log "install: $_rr kB of memory are needed, $_rm are free"; return 1; }
    [ "$(kb_total /tmp)" -eq 0 ] || [ "$(kb_free /tmp)" -ge "$_rr" ] || { log "install: $_rr kB are needed in /tmp, $(kb_free /tmp) are free"; return 1; }
    return 0
}
# place STAGE ID: 0 = all is ready beside the old files (PLACE=stage), or there is room to do it one by one (PLACE=each). 1 = too little flash.
# PLACE_DROP: old files that move_in removes before it writes the new ones. Until here the module runs and nothing of it was touched.
place() {
    _pt="$ROOT/.mod_stage.$2"; rm -rf "${_pt:?}"; PLACE_DROP=""
    _pn=$($BB du -sk "$1" | $BB awk '{ print $1 }'); _pf=$(kb_free "$ROOT")
    if [ "$_pf" -gt $((_pn + 1000)) ] && cp -a "$1" "$_pt" 2>>"$LOG"; then busybox sync 2>/dev/null; PLACE=stage; return 0; fi
    rm -rf "${_pt:?}"; busybox sync 2>/dev/null
    # not enough for a second copy of all: enough for what it grows, and a second copy of its biggest file?
    _po=$(cd "$1" && $BB find . -type f | while read -r _x; do [ -f "$ROOT/$_x" ] && $BB du -k "$ROOT/$_x"; done | $BB awk '{ s += $1 } END { print s + 0 }')
    _pb=$(cd "$1" && $BB find . -type f | while read -r _x; do $BB du -k "$_x"; done | $BB sort -rn | $BB awk 'NR == 1 { print $1 + 0 }')
    _pf=$(kb_free "$ROOT"); _pn=$((_pn > _po ? _pn - _po : 0)); PLACE=each; mkdir -p "$_pt"
    [ "$_pf" -gt $((_pn + _pb + 1000)) ] && return 0
    # Tailscale's two programs are nearly all of it, and it is stopped for an update: with the old ones gone first, no second copy is needed
    [ "$2" = tailscale ] && [ "$_pf" -gt $((_pn + 1000)) ] && { PLACE_DROP="tailscale/tailscaled-small tailscale/tailscale-small"; return 0; }
    rm -rf "${_pt:?}"; log "install: $((_pn + _pb + 1000)) kB of flash are needed, $_pf are free"; return 1
}
# move_in STAGE ID: every file is replaced by a rename, so there is an old or a new one, never a half one
move_in() {
    _mt="$ROOT/.mod_stage.$2"; [ "$PLACE" = stage ] && _ms="$_mt" || _ms="$1"
    (cd "$_ms" && $BB find . -type d) | while read -r _x; do mkdir -p "$ROOT/$_x" || echo x; done | $BB grep -q x && return 1
    # Only a file that the package has again. A power cut from here on leaves it missing until the next update, which the old version number asks for
    for _x in $PLACE_DROP; do [ ! -f "$1/$_x" ] || rm -f "$ROOT/${_x:?}"; done
    [ -z "$PLACE_DROP" ] || busybox sync 2>/dev/null
    _mb=$( (cd "$_ms" && $BB find . ! -type d) | while read -r _x; do
        # onto a link to a folder (hotspot/custom, the owner's portal) mv would put the file INTO that folder
        [ -L "$ROOT/$_x" ] && rm -f "$ROOT/${_x:?}"
        if [ "$PLACE" = stage ]; then mv "$_ms/$_x" "$ROOT/$_x"
        else cp -a "$_ms/$_x" "$ROOT/$_x.mod_new" && mv "$ROOT/$_x.mod_new" "$ROOT/$_x" || { rm -f "$ROOT/${_x:?}.mod_new"; false; }; fi 2>>"$LOG" || { echo "$_x"; break; }
    done)
    rm -rf "${_mt:?}"; busybox sync 2>/dev/null
    [ -z "$_mb" ] || { log "install: could not write $_mb"; return 1; }
}

do_reconcile() {
    for _id in $MODULES; do
        # The install lock is on ubifs, so one orphaned by a power cut outlives
        # the reboot: sweep it if its owner is gone, and leave a module alone
        # while an install is genuinely running (reconcile is also called by
        # ota.sh after a base OTA — it used to delete files mid-install).
        if [ -d "$(lock_dir_for "$_id")" ]; then
            if install_lock_live "$_id"; then continue; fi
            rm -rf "$(lock_dir_for "$_id")" 2>/dev/null
            log "reconcile: cleared stale install lock for $_id"
        fi
        gc_legacy_assets "$_id"
        # what an update that a power cut ended left behind
        if [ -d "$ROOT/.mod_stage.$_id" ]; then
            rm -rf "${ROOT:?}/.mod_stage.${_id:?}"
            $BB find "$ROOT" -name '*.mod_new' -type f | while read -r _x; do rm -f "${_x:?}"; done
        fi
        _st=$(state_of "$_id")
        # a removal that a power cut ended before it had begun: the owner's pictures and sounds are only in the copy
        if [ -e "$ROOT/hotspot_data/$_id.assets/.moving" ]; then
            if [ "$_st" = installed ]; then restore_assets "$_id"; rm -rf "${ROOT:?}/hotspot_data/${_id:?}.assets"; log "reconcile: the removal of $_id was cut short, pictures and sounds are back"
            else rm -f "$ROOT/hotspot_data/$_id.assets/.moving"; fi
        fi
        # an empty state file (a power cut), but the program and its version are there: it was installed
        if [ -z "$_st" ] && [ -f "$MODDIR/$_id.state" ] && files_present "$_id" && [ -n "$(version_of "$_id")" ]; then _st=installed; set_state "$_id" installed; fi
        [ "$_id" = tailscale ] && [ "$_st" = installed ] && heal_ts_boot
        if [ -z "$_st" ]; then
            if migrate_installed "$_id"; then
                _st="installed"; set_state "$_id" installed
                [ -f "$ROOT/VERSION" ] && set_version "$_id" "$($BB tr -d ' \t\r\n' < "$ROOT/VERSION")"
                log "reconcile: $_id migrated -> installed"
            else
                _st="uninstalled"; set_state "$_id" uninstalled
                log "reconcile: $_id -> uninstalled (default)"
            fi
        fi
        if [ "$_st" = "uninstalled" ]; then
            if files_present "$_id"; then
                log "reconcile: removing $_id files (state=uninstalled)"
                mod_prestop "$_id" remove
                mod_preremove "$_id"
                remove_files "$_id"
                mod_postremove "$_id"
            else
                # An uninstall cut short by power loss can leave leftovers once
                # the sentinel is gone; remove_files is idempotent, finish it.
                # The post-remove half (HOTSPOT_ENABLED back to 0, hardware NAT
                # restored) belongs to the same uninstall: run it too when files
                # were left or it is still undone. Both are read BEFORE
                # remove_files, and a clean boot (nothing left, nothing undone)
                # runs mod_postremove not at all, so it writes nothing.
                _left=""; [ -n "$(files_left "$_id")" ] && _left=1
                remove_files "$_id"
                if [ -n "$_left" ] || postremove_pending "$_id"; then
                    log "reconcile: finishing the removal of $_id (an uninstall was cut short)"
                    mod_postremove "$_id"
                fi
            fi
        fi
    done
}

do_install() {
    _id="$1"; _reqver="$2"
    case " $MODULES " in *" $_id "*) : ;; *) echo '{"ok":false,"error":"unknown_module"}'; return 1 ;; esac

    if ! acquire_install_lock "$_id"; then
        [ -d "$(lock_dir_for "$_id")" ] || { log "install: cannot write to the flash"; echo '{"ok":false,"error":"no_space"}'; return 1; }
        log "install: $_id already has an install in progress — refusing to start a second one"
        echo '{"ok":false,"error":"install_in_progress"}'; return 1
    fi

    # Per-module download dir, wiped clean on every attempt. Previously this
    # all lived directly under $DL, which do_list()/do_status() also read
    # into ("$DL/modules.txt") and which do_auto_update()'s cron loop writes
    # into via this same do_install() — so loading/refreshing the Modules
    # page, or the 6-hour auto-update tick, while an install was running
    # could overwrite the very file this function was mid-read on, or (via
    # fetch_large's `-c` resume) let a later attempt splice new download
    # bytes onto a stale/foreign leftover from a previous extract_failed or
    # bad_module_payload run — either of which reliably shows up to the user
    # as "checksum_mismatch" and clears up on a later, uncontended retry.
    # Namespacing by $_id and starting from a clean directory every time
    # removes both the cross-process collision and the -c resume hazard.
    _DL="$DL/$_id"
    rm -rf "$_DL"; mkdir -p "$_DL"; : > "$LOG"

    set_mod_status "fetching_registry"
    if ! fetch "$(modules_url)" "$_DL/modules.txt"; then
        release_install_lock "$_id"; echo '{"ok":false,"error":"registry_fetch_failed"}'; return 1
    fi
    _ver=$(reg_field "$_DL/modules.txt" "$_id" version)
    _url=$(reg_field "$_DL/modules.txt" "$_id" url)
    _sum=$(reg_field "$_DL/modules.txt" "$_id" sha256)
    _size=$(reg_field "$_DL/modules.txt" "$_id" size | $BB tr -cd '0-9')
    set_mod_size "${_size:-0}"
    [ -n "$_reqver" ] && log "install: requested $_reqver, registry has $_ver"
    if [ -z "$_url" ] || [ -z "$_sum" ]; then
        release_install_lock "$_id"; echo '{"ok":false,"error":"registry_incomplete"}'; return 1
    fi
    case "$_url" in
        "https://github.com/$OTA_REPO/releases/download/"*) : ;;
        "https://cdn.jsdelivr.net/gh/$OTA_REPO@"*) : ;;
        *) release_install_lock "$_id"; echo '{"ok":false,"error":"url_outside_repo"}'; return 1 ;;
    esac

    if ! room_ram "${_size:-0}"; then
        rm -rf "${_DL:?}"; release_install_lock "$_id"; echo '{"ok":false,"error":"no_ram"}'; return 1
    fi
    # fetch_large_retry sets its own "downloading"/"download_retry_N" status
    # as it goes — see its definition above for why a single stall no longer
    # means giving up immediately.
    if ! fetch_large_retry "$_url" "$_DL/mod.tar.gz"; then
        release_install_lock "$_id"; echo '{"ok":false,"error":"download_failed"}'; return 1
    fi
    set_mod_status "verifying"
    _got=$(sha256sum "$_DL/mod.tar.gz" 2>/dev/null | $BB awk '{print $1}')
    if [ -z "$_got" ] || [ "$_got" != "$_sum" ]; then
        rm -rf "$_DL"
        release_install_lock "$_id"; echo '{"ok":false,"error":"checksum_mismatch"}'; return 1
    fi

    set_mod_status "extracting"
    rm -rf "$_DL/stage"; mkdir -p "$_DL/stage"
    if ! tar -xzf "$_DL/mod.tar.gz" -C "$_DL/stage" 2>>"$LOG"; then
        rm -rf "$_DL"
        release_install_lock "$_id"; echo '{"ok":false,"error":"extract_failed"}'; return 1
    fi
    _sent=$(module_sentinel "$_id")
    _base="$_DL/stage"
    if [ ! -e "$_base/$_sent" ]; then
        _inner=$(find "$_DL/stage" -maxdepth 3 -path "*/$_sent" 2>/dev/null | head -1)
        [ -n "$_inner" ] && _base=$(printf '%s' "$_inner" | $BB sed "s#/$_sent\$##")
    fi
    if [ ! -e "$_base/$_sent" ]; then
        rm -rf "$_DL"
        release_install_lock "$_id"; echo '{"ok":false,"error":"bad_module_payload"}'; return 1
    fi

    _was=$(state_of "$_id")
    # An update must not start a hotspot that the admin switched off on Hotspot > Controls. A new install (or one after an uninstall) starts it.
    _run=""
    [ "$_id" = hotspot ] && [ "$_was" = installed ] && $BB grep -Eq '^HOTSPOT_ENABLED="?0"?[[:space:]]*$' "$GLOBALS" 2>/dev/null && _run=stopped
    [ "$_id" = tailscale ] && [ "$_was" != installed ] && _run=fresh
    set_mod_status "applying"
    [ "$_id" = hotspot ] && [ "$_was" = installed ] && keep_uploads "$_base"
    if ! place "$_base" "$_id"; then
        rm -rf "${_DL:?}"; release_install_lock "$_id"; echo '{"ok":false,"error":"no_space"}'; return 1
    fi
    mod_prestop "$_id" 2>/dev/null
    if ! move_in "$_base" "$_id"; then
        log "install: $_id apply FAILED — state/version left unchanged"
        rm -rf "${_DL:?}"
        if [ "$_was" = installed ]; then
            mod_postinstall "$_id" "$_run"      # upgrade: best effort to bring the service back
        else
            remove_files "$_id"         # fresh install: leave no partial module behind
        fi
        release_install_lock "$_id"
        echo '{"ok":false,"error":"apply_failed"}'; return 1
    fi
    chmod +x "$ROOT"/www2/cgi-bin/* 2>/dev/null
    [ "$_id" = hotspot ]   && { chmod +x "$ROOT/lmehspt.sh" "$ROOT"/hotspot/cgi-bin/*.sh 2>/dev/null
                                # back from a removal. After an update a copy that an older version of this script had made is only old
                                if [ "$_was" = installed ]; then rm -rf "${ROOT:?}/hotspot_data/hotspot.assets"; else restore_assets hotspot; fi; }
    [ "$_id" = tailscale ] && chmod +x "$ROOT"/tailscale/* 2>/dev/null
    [ "$_id" = doom ]      && chmod +x "$ROOT"/doom/doomlme 2>/dev/null
    rm -rf "$_DL"

    set_state "$_id" installed
    set_version "$_id" "${_ver:-unknown}"
    mod_postinstall "$_id" "$_run"
    release_install_lock "$_id"
    log "install: $_id $_ver installed"
    printf '{"ok":true,"version":"%s"}\n' "$(json_esc "$_ver")"
}

do_uninstall() {
    _id="$1"
    case " $MODULES " in *" $_id "*) : ;; *) echo '{"ok":false,"error":"unknown_module"}'; return 1 ;; esac
    if install_lock_live "$_id"; then
        echo '{"ok":false,"error":"install_in_progress"}'; return 1
    fi
    # Order matters. mod_prestop must run first: preserve_assets only snapshots
    # while the saved state is still "installed". Then flip the state BEFORE
    # deleting anything, so a power cut mid-removal leaves "uninstalled" and the
    # next boot's reconcile finishes the job (it used to leave "installed" with
    # half the files gone, which nothing ever repaired).
    mod_prestop "$_id" remove
    mod_preremove "$_id"
    # The Telegram bot is not part of the module (www2/sh/notify.sh): a boot line written by an older release still names the module's copy.
    if [ "$_id" = hotspot ] && $BB grep -q '^( /lmepisowifi/hotspot/notify.sh --bot-autostart ) &' "$ROOT/www2/sh/startup.sh" 2>/dev/null; then
        $BB sed -i 's#^( /lmepisowifi/hotspot/notify.sh --bot-autostart ) &#( sh /lmepisowifi/www2/sh/notify.sh --bot-autostart ) \&#' "$ROOT/www2/sh/startup.sh"
    fi
    set_state "$_id" uninstalled
    rm -f "$MODDIR/$_id.version" "$ROOT/hotspot_data/$_id.assets/.moving" 2>/dev/null
    remove_files "$_id"
    mod_postremove "$_id"
    log "uninstall: $_id removed (data/config kept)"
    echo '{"ok":true}'
}

emit_status() { # emit_status <id> [regfile]
    _id="$1"; _reg="$2"
    _st=$(state_of "$_id"); [ -z "$_st" ] && { migrate_installed "$_id" && _st=installed || _st=uninstalled; }
    _inst="false"; [ "$_st" = "installed" ] && _inst="true"
    _iv=$(version_of "$_id"); _av=""; _desc=""; _sz=""
    if [ -n "$_reg" ] && [ -f "$_reg" ]; then
        _av=$(reg_field "$_reg" "$_id" version); _desc=$(reg_field "$_reg" "$_id" description)
        _sz=$(reg_field "$_reg" "$_id" size | $BB tr -cd '0-9')
        # a channel with a lower version has no update for this router
        if [ "$_inst" = true ] && [ -n "$_av" ] && mod_newer "$_iv" "$_av"; then _av=$_iv; fi
    fi
    # "size" = download size in bytes from the registry (0 when unknown / offline)
    printf '{"id":"%s","name":"%s","installed":%s,"version":"%s","available":"%s","description":"%s","size":%s}' \
        "$(json_esc "$_id")" "$(json_esc "$(module_name "$_id")")" "$_inst" \
        "$(json_esc "$_iv")" "$(json_esc "$_av")" "$(json_esc "$_desc")" "${_sz:-0}"
}

# do_list [local] / do_status <id> [local]
# Both normally download the module registry (modules.txt) so they can report
# "available" and "description". With "local" that download is skipped:
# "installed" and "version" come from on-device state, so the result is
# instant even with no internet. The web UI's navbar and dashboard only need
# "installed", so they pass local — otherwise every page load blocked behind
# a wget that stalls for a minute or more when the device has no uplink.
do_list() {
    mkdir -p "$DL"; _reg=""
    if [ "$1" != "local" ] && fetch "$(modules_url)" "$DL/modules.$$.txt" 2>/dev/null; then
        _reg="$DL/modules.$$.txt"
    fi
    printf '{"ok":true,"modules":['
    _sep=""
    for _id in $MODULES; do printf '%s' "$_sep"; emit_status "$_id" "$_reg"; _sep=","; done
    printf ']}\n'
    rm -f "$DL/modules.$$.txt" 2>/dev/null
}

do_status() {
    mkdir -p "$DL"; _reg=""
    if [ "$2" != "local" ] && fetch "$(modules_url)" "$DL/modules.$$.txt" 2>/dev/null; then
        _reg="$DL/modules.$$.txt"
    fi
    printf '{"ok":true,"module":'; emit_status "$1" "$_reg"; printf '}\n'
    rm -f "$DL/modules.$$.txt" 2>/dev/null
}

# ── Module auto-update ──────────────────────────────────────────────────────
# Called by ota.sh do_cron() on every 6-hour tick.  Fetches the registry once
# and installs any module whose registry version is higher than the installed one. Not "another one": after a change to a channel with a
# lower version the web interface stays as it is, and an older hotspot does not belong under it.
# Controlled by MOD_AUTO_UPDATE in ota.env (default "1" = enabled; "0" = off).
# True while coin work is in flight. A hotspot module upgrade takes the portal
# away for some seconds; the coin session itself survives that (coin_state_tidy
# in lmehspt.sh), but the customer should not see it.
# Only recently-touched files count (-mmin -10) so a stray leftover can never
# block updates forever; a stuck mirror is still replayed at the next boot.
coin_busy() {
    [ -n "$($BB find /tmp/coin_sessions "$ROOT/hotspot_data/coin_pending" -type f ! -name '*.tmp' -mmin -10 2>/dev/null | $BB head -n 1)" ]
}

do_auto_update() {
    [ "$MOD_AUTO_UPDATE" = "0" ] && { log "auto_update: disabled (MOD_AUTO_UPDATE=0)"; return 0; }
    log "auto_update: checking installed modules"
    mkdir -p "$DL"
    if ! fetch "$(modules_url)" "$DL/modules_au.txt"; then
        log "auto_update: could not fetch registry — skipping"; return 1
    fi
    for _id in $MODULES; do
        [ "$(state_of "$_id")" = "installed" ] || continue
        _iv=$(version_of "$_id")
        _av=$(reg_field "$DL/modules_au.txt" "$_id" version)
        [ -z "$_av" ] && continue
        if [ "$_av" != "$_iv" ] && ! mod_newer "$_av" "$_iv"; then
            log "auto_update: $_id $_iv is newer than the $_av of this channel — left alone"
        elif [ "$_av" != "$_iv" ] && [ "$_id" = hotspot ] && coin_busy; then
            log "auto_update: hotspot $_iv -> $_av deferred — coin session in flight (retry next tick)"
        elif [ "$_av" != "$_iv" ]; then
            log "auto_update: updating $_id from ${_iv:-<unknown>} to $_av"
            do_install "$_id" >/dev/null   # silence JSON; log() captures progress
        else
            log "auto_update: $_id already at $_av — nothing to do"
        fi
    done
    rm -f "$DL/modules_au.txt" 2>/dev/null
}

do_get_mod_auto() { [ "$MOD_AUTO_UPDATE" = "0" ] && echo 0 || echo 1; }

do_set_mod_auto() {
    case "$1" in 1) _v=1 ;; *) _v=0 ;; esac
    if [ -f "$ENV_FILE" ] && $BB grep -q '^MOD_AUTO_UPDATE=' "$ENV_FILE" 2>/dev/null; then
        # Temp file in the SAME directory: mv is then an atomic rename. From
        # /tmp (tmpfs) to ubifs it was copy+delete, and a power cut mid-copy
        # could leave a truncated ota.env.
        _tmp="$ENV_FILE.tmp.$$"
        $BB sed "s/^MOD_AUTO_UPDATE=.*/MOD_AUTO_UPDATE=\"$_v\"/" "$ENV_FILE" > "$_tmp" && mv "$_tmp" "$ENV_FILE" || rm -f "$_tmp"
    else
        ensure_nl "$ENV_FILE"
        printf 'MOD_AUTO_UPDATE="%s"\n' "$_v" >> "$ENV_FILE"
    fi
    busybox sync 2>/dev/null
    echo "$_v"
}

case "$1" in
    reconcile)   do_reconcile ;;
    is-active)   [ "$(state_of "${2:-hotspot}")" = "installed" ] ;;
    install)     do_install   "$2" "$3" ;;
    uninstall)   do_uninstall "$2" ;;
    list)        do_list "$2" ;;
    status)      do_status "${2:-hotspot}" "$3" ;;
    auto_update) do_auto_update ;;
    get_auto)    do_get_mod_auto ;;
    set_auto)    do_set_mod_auto "$2" ;;
    *) echo "usage: $0 {reconcile|is-active|install|uninstall|list [local]|status [id] [local]|auto_update|get_auto|set_auto} [id]" >&2; exit 2 ;;
esac
