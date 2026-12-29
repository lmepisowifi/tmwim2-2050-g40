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


# System > System Log (does nothing while the log is off)
[ -f /lmepisowifi/www2/sh/syslog.sh ] && . /lmepisowifi/www2/sh/syslog.sh || { log_to() { :; }; log_on() { return 1; }; }

export GOMIPS=softfloat
export GOGC=20
export GOMEMLIMIT=1MiB
export GOMAXPROCS=2
export XDG_CACHE_HOME=/tmp

# ============================================================
# tailscale_ctl.sh — Tailscale lifecycle for lmepisowifi (kernel TUN when
# available, userspace-networking otherwise)
# ============================================================

ROOT="/lmepisowifi"
TS_DIR="$ROOT/tailscale"
DAEMON="$TS_DIR/tailscaled-small"
CLI="$TS_DIR/tailscale-small"

CFG_DIR="/config/tailscale"
CFG="$CFG_DIR/config.env"
STATE_DIR="/config/tailscale-state"

SOCK="/tmp/tailscaled.sock"
PIDF="/tmp/tailscaled.pid"
UPPIDF="/tmp/tailscale_up.pid"
LOGIN_URL_FILE="/tmp/tailscale_login_url"
DAEMON_LOG="/tmp/tailscaled.log"
UP_LOG="/tmp/tailscale_up.log"
STATUS_CACHE="/tmp/tailscale_status_cache.json"

STARTUP="$ROOT/www2/sh/startup.sh"
BB="busybox"

LOCKDIR="/tmp/tailscale_ctl.lock"
STATLOCK="/tmp/tailscale_status.lock"  # one status query at a time (see fetch_status)
ERR_FILE="/tmp/tailscale_start_error"  # why the last start failed

# Kernel TUN support (added): tun.ko ships next to the daemon. When
# /dev/net/tun isn't usable, start_daemon() insmods it and, if that works,
# runs tailscaled on a real kernel interface instead of userspace-networking.
# Anything that goes wrong along the way just means userspace-networking, i.e.
# the behaviour this script always had.
TUN_KO="$TS_DIR/tun.ko"
# tun.ko is built for ONE kernel. A module has no other check than the version
# 4.4.140, and one built with other settings loads fine and then crashes the
# kernel when /dev/net/tun is opened. So it is only loaded on this build.
TUN_KERNEL="#9 SMP Mon Jan 15 08:38:01 EST 2024"
KVER_FILE="/proc/sys/kernel/version"
TUN_MODULES="/proc/modules"
TUN_SYS="/sys/class/misc/tun"
TUN_OURS="/tmp/tailscale_tun_ours"     # the loaded tun module is $TUN_KO
TUN_DEV="/dev/net/tun"
TUN_IFACE="tailscale0"
MODE_FILE="/tmp/tailscale_tun_mode"    # "tun" | "userspace": mode the running daemon was started in
NOTE_FILE="/tmp/tailscale_tun_note"    # why userspace is in use (absent while TUN is active)

TS_ENABLED=0
TS_ROUTES=""
TS_SSH=0
TS_EXIT_NODE=0
TS_ACCEPT_ROUTES=0
TS_ACCEPT_DNS=0
TS_HOSTNAME=""
TS_TAGS=""

[ -f "$CFG" ] && . "$CFG"

json_esc() {
    printf '%s' "$1" | $BB sed 's/\\/\\\\/g; s/"/\\"/g'
}

ensure_exec() {
    # Fresh copies/extracts of this folder (tar, scp, sdcard image, etc.)
    # don't reliably preserve the executable bit, which otherwise shows
    # up as a silent {"ok":false} on start with nothing written to /tmp.
    # Self-heal it here so every subcommand below can assume both
    # binaries are runnable. The -x check in launch_daemon_once() stays
    # in place as a fallback for cases chmod can't fix (e.g. a noexec
    # mount).
    [ -x "$DAEMON" ] || chmod +x "$DAEMON" 2>/dev/null
    [ -x "$CLI" ] || chmod +x "$CLI" 2>/dev/null
}

save_cfg() {
    mkdir -p "$CFG_DIR" 2>/dev/null
    {
        echo "TS_ENABLED=\"$TS_ENABLED\""
        echo "TS_ROUTES=\"$TS_ROUTES\""
        echo "TS_SSH=\"$TS_SSH\""
        echo "TS_EXIT_NODE=\"$TS_EXIT_NODE\""
        echo "TS_ACCEPT_ROUTES=\"$TS_ACCEPT_ROUTES\""
        echo "TS_ACCEPT_DNS=\"$TS_ACCEPT_DNS\""
        echo "TS_HOSTNAME=\"$TS_HOSTNAME\""
        echo "TS_TAGS=\"$TS_TAGS\""
    } > "$CFG"
    busybox sync 2>/dev/null
}

LOCKED=0
lock_owner() {   # prints the pid of the running job that has the lock, nothing if there is none
    _lo="$(cat "$LOCKDIR/pid" 2>/dev/null)"
    case "$_lo" in ''|*[!0-9]*) return 1 ;; esac
    $BB grep -q 'tailscale_ctl' "/proc/$_lo/cmdline" 2>/dev/null || return 1
    printf '%s' "$_lo"
}

lock() {
    _i=0
    while ! mkdir "$LOCKDIR" 2>/dev/null; do
        # left by a job that was killed (3 s: a new one may not have written its pid yet)
        if [ "$_i" -ge 3 ] && ! lock_owner >/dev/null; then rm -rf "$LOCKDIR" 2>/dev/null; continue; fi
        _i=$((_i + 1))
        if [ "$_i" -gt 30 ]; then
            echo '{"ok":false,"error":"Tailscale is busy, try again in a minute"}'
            exit 1
        fi
        sleep 1
    done
    LOCKED=1
    echo $$ > "$LOCKDIR/pid" 2>/dev/null
}

# Only the job that has the lock may remove it. One that gave up waiting used to do it as well, and the next job then killed the
# daemon that the first one was still starting.
unlock() {
    [ "$LOCKED" = 1 ] || return 0
    LOCKED=0
    rm -rf "$LOCKDIR" 2>/dev/null
}

# Switching off must not wait for a start that takes minutes: end it. stop_daemon removes what it started.
preempt() {
    _po="$(lock_owner)" || return 0
    kill -9 "$_po" 2>/dev/null
    rm -rf "$LOCKDIR" 2>/dev/null
}

# The start goes on in the background: it can take minutes, and neither a page nor the installation of the module should wait for it.
start_later() {
    rm -f "$ERR_FILE"
    unlock
    "$0" boot </dev/null >/dev/null 2>&1 &
}

trap unlock EXIT
trap 'exit 1' INT TERM

daemon_pid() {
    [ -f "$PIDF" ] || return 1
    cat "$PIDF" 2>/dev/null
}

up_pid() {
    [ -f "$UPPIDF" ] || return 1
    cat "$UPPIDF" 2>/dev/null
}

daemon_running() {
    _pid="$(daemon_pid)"
    [ -n "$_pid" ] || return 1
    [ -d "/proc/$_pid" ] || return 1
    $BB grep -q 'tailscaled-small' "/proc/$_pid/cmdline" 2>/dev/null || return 1
    [ -e "$SOCK" ] || return 1
    return 0
}

up_running() {
    $BB ps 2>/dev/null | $BB awk '
        /tailscale-small/ && / up( |$)/ { found=1 }
        END { exit !found }
    '
}

query_status_json() {
    $BB timeout 6 "$CLI" --socket="$SOCK" status --json 2>/dev/null
}

# fetch_status — puts the daemon's status into $_blob: a fresh one, or the last one that worked. The command-line tool unpacks itself into
# almost 60 MB of RAM each time, so only one runs at a time, however many pages are open.
fetch_status() {
    _blob=""
    [ -d "$STATLOCK" ] && [ -n "$($BB find "$STATLOCK" -maxdepth 0 -mmin +1 2>/dev/null)" ] && rm -rf "$STATLOCK"
    if mkdir "$STATLOCK" 2>/dev/null; then
        _json="$(query_status_json)"
        rm -rf "$STATLOCK"
        if [ -n "$_json" ]; then
            _blob="$_json"
            printf '%s' "$_json" > "$STATUS_CACHE.$$" 2>/dev/null && $BB mv "$STATUS_CACHE.$$" "$STATUS_CACHE"
            return
        fi
    fi
    _blob="$(cat "$STATUS_CACHE" 2>/dev/null)"
}

cleanup_stray_daemons() {
    _pid="$(daemon_pid)"
    [ -n "$_pid" ] && kill -9 "$_pid" 2>/dev/null

    _upid="$(up_pid)"
    [ -n "$_upid" ] && kill -9 "$_upid" 2>/dev/null

    for _p in $($BB ps 2>/dev/null | $BB awk '
        /tailscaled-small/ || (/tailscale-small/ && / up( |$)/) { print $1 }
    '); do
        kill -9 "$_p" 2>/dev/null
    done

    rm -f "$PIDF" "$UPPIDF" "$SOCK" "$LOGIN_URL_FILE" "$DAEMON_LOG" "$UP_LOG" "$STATUS_CACHE" "$MODE_FILE"
}

# ── kernel TUN ──────────────────────────────────────────────────────────────

# 0 if the tun driver is present (built into the kernel or module loaded)
_tun_resident() {
    [ -d "$TUN_SYS" ] && return 0
    _tun_module
}
_tun_module() { $BB grep -q '^tun ' "$TUN_MODULES" 2>/dev/null; }

# 0 if $TUN_DEV is a char device that can actually be opened, i.e. the driver
# is there AND the node has the right major/minor
_tun_openable() {
    [ -c "$TUN_DEV" ] || return 1
    ( exec 3<>"$TUN_DEV" ) 2>/dev/null
}

# Create $TUN_DEV when the driver is up but nothing (devtmpfs/mdev) made the
# node. tun is a misc device; take major:minor from sysfs, 10:200 otherwise.
_tun_make_node() {
    [ -c "$TUN_DEV" ] && return 0
    _mm="$(cat /sys/class/misc/tun/dev 2>/dev/null)"
    case "$_mm" in
        [0-9]*:[0-9]*) _maj="${_mm%%:*}"; _min="${_mm##*:}" ;;
        *)             _maj=10; _min=200 ;;
    esac
    mkdir -p "$($BB dirname "$TUN_DEV")" 2>/dev/null
    $BB mknod "$TUN_DEV" c "$_maj" "$_min" 2>/dev/null
    [ -c "$TUN_DEV" ]
}

# 0 if kernel TUN is usable, loading $TUN_KO first when it isn't. TUN built into
# the kernel is used as it is. A tun MODULE that this script did not load (the
# firmware has its own copy in /lib/modules) is taken out and replaced BEFORE
# anything opens it. On failure the reason is left in $_TUN_WHY.
tun_ready() {
    _TUN_WHY=""
    if _tun_module || ! _tun_resident; then
        if [ "$(cat "$KVER_FILE" 2>/dev/null)" != "$TUN_KERNEL" ]; then
            _TUN_WHY="tun.ko is not made for this kernel"
            return 1
        fi
        if ! _tun_module || [ ! -e "$TUN_OURS" ]; then
            if [ ! -f "$TUN_KO" ]; then
                _TUN_WHY="$TUN_KO not found"
                return 1
            fi
            if _tun_module; then
                if type rmmod >/dev/null 2>&1; then rmmod tun >/dev/null 2>&1; else $BB rmmod tun >/dev/null 2>&1; fi
                if _tun_module; then
                    _TUN_WHY="another tun driver is loaded and in use; restart the router"
                    return 1
                fi
            fi
            if type insmod >/dev/null 2>&1; then _ins="insmod"; else _ins="$BB insmod"; fi
            _err="$($_ins "$TUN_KO" 2>&1)"
            if ! _tun_module; then
                # keep just the reason ("Invalid module format", ...)
                _err="$(printf '%s\n' "$_err" | $BB head -n 1 | $BB sed 's/^.*: //' | $BB tr -d '\r"\\' | $BB cut -c1-80)"
                _TUN_WHY="could not load tun.ko${_err:+ ($_err)}"
                return 1
            fi
            : > "$TUN_OURS"
            logger -t tailscale "loaded $TUN_KO" 2>/dev/null
        fi
    fi

    _tun_make_node
    _tun_openable && return 0
    _TUN_WHY="tun driver is present but $TUN_DEV cannot be opened"
    return 1
}

# $1 = tun | userspace
launch_daemon_once() {
    [ -x "$DAEMON" ] || return 1
    mkdir -p "$STATE_DIR" 2>/dev/null
    rm -f "$DAEMON_LOG" "$PIDF"

    if [ "$1" = "tun" ]; then
        # Real kernel interface: local programs reach the tailnet through the
        # routing table, so the SOCKS5/HTTP proxy listeners userspace mode
        # needs are not started.
        _net_args="--tun=$TUN_IFACE"
    else
        _net_args="--tun=userspace-networking --socks5-server=127.0.0.1:1055 --outbound-http-proxy-listen=127.0.0.1:1055"
    fi

    "$DAEMON" \
        --statedir="$STATE_DIR" \
        --socket="$SOCK" \
        $_net_args \
        < /dev/null >"$DAEMON_LOG" 2>&1 &
    _pid=$!
    echo "$_pid" > "$PIDF"
    sleep 1

    kill -0 "$_pid" 2>/dev/null || return 1
    return 0
}

wait_for_daemon_ready() {
    _i=0
    while [ "$_i" -lt 15 ]; do
        # daemon already exited (e.g. refused to create the TUN device):
        # don't sit out the full timeout before the caller can fall back
        _dp="$(daemon_pid)"
        if [ -n "$_dp" ] && ! kill -0 "$_dp" 2>/dev/null; then
            return 1
        fi

        if ! [ -e "$SOCK" ]; then
            sleep 1
            _i=$((_i + 1))
            continue
        fi

        _json="$(query_status_json)"
        if [ -n "$_json" ]; then
            return 0
        fi

        if $BB grep -qi 'segmentation fault\|panic\|fatal' "$DAEMON_LOG" 2>/dev/null; then
            return 1
        fi

        sleep 1
        _i=$((_i + 1))
    done
    return 1
}

start_daemon() {
    daemon_running && return 0

    cleanup_stray_daemons
    rm -f "$NOTE_FILE"

    # Two attempts, as before. With a usable TUN the first one runs on the
    # kernel interface and the second falls back to userspace-networking, so a
    # TUN that loads but doesn't actually work can never leave the node down.
    _modes="userspace userspace"
    if tun_ready; then
        _modes="tun userspace"
    else
        printf 'userspace-networking: %s\n' "$_TUN_WHY" > "$NOTE_FILE"
        logger -t tailscale "kernel TUN unavailable ($_TUN_WHY); using userspace-networking" 2>/dev/null
    fi

    for _m in $_modes; do
        if launch_daemon_once "$_m" && wait_for_daemon_ready; then
            printf '%s\n' "$_m" > "$MODE_FILE"
            return 0
        fi

        echo "tailscaled ($_m mode) crashed or hung during startup. Attempting recovery..." >&2
        if [ "$_m" = "tun" ]; then
            printf 'userspace-networking: tailscaled would not start on %s\n' "$TUN_DEV" > "$NOTE_FILE"
            logger -t tailscale "tailscaled failed to start on kernel TUN; falling back to userspace-networking" 2>/dev/null
        fi
        cleanup_stray_daemons
    done

    return 1
}

apply_settings() {
    daemon_running || return 1

    _upid="$(up_pid)"
    if [ -n "$_upid" ] && kill -0 "$_upid" 2>/dev/null; then
        kill -9 "$_upid" 2>/dev/null
    fi

    # If the backend is already fully Running, reconfigure in place with
    # `tailscale set` instead of a down/up cycle. `set` applies
    # advertise-routes/accept-routes/accept-dns/ssh/exit-node/tags changes
    # to the already-registered node without dropping and re-establishing
    # the session, so existing connections/routes aren't interrupted.
    # Explicit "=false"/"" forms are used for every toggle so unsetting a
    # previously-enabled option is applied, not just left alone. Hostname
    # is the one exception: it's only passed when non-blank, since an
    # empty --hostname value isn't a documented way to reset it and could
    # abort the whole `set` call -- see the field hint in tailscale.html.
    _json="$(query_status_json)"
    _backend="$(_parse_status_field "$_json" BackendState)"

    if [ "$_backend" = "Running" ]; then
        _set_args="--socket=$SOCK set"
        if [ -n "$TS_ROUTES" ]; then
            _set_args="$_set_args --advertise-routes=$TS_ROUTES"
        else
            _set_args="$_set_args --advertise-routes="
        fi
        if [ "$TS_SSH" = "1" ]; then
            _set_args="$_set_args --ssh"
        else
            _set_args="$_set_args --ssh=false"
        fi
        if [ "$TS_EXIT_NODE" = "1" ]; then
            _set_args="$_set_args --advertise-exit-node"
        else
            _set_args="$_set_args --advertise-exit-node=false"
        fi
        if [ "$TS_ACCEPT_ROUTES" = "1" ]; then
            _set_args="$_set_args --accept-routes"
        else
            _set_args="$_set_args --accept-routes=false"
        fi
        if [ "$TS_ACCEPT_DNS" = "1" ]; then
            _set_args="$_set_args --accept-dns=true"
        else
            _set_args="$_set_args --accept-dns=false"
        fi
        _set_args="$_set_args --advertise-tags=$TS_TAGS"
        [ -n "$TS_HOSTNAME" ] && _set_args="$_set_args --hostname=$TS_HOSTNAME"

        rm -f "$UP_LOG" "$UPPIDF"
        $BB timeout 15 "$CLI" $_set_args >"$UP_LOG" 2>&1
        return 0
    fi

    # Backend isn't fully up yet (e.g. NeedsLogin, Starting) -- `set`
    # can't be relied on to register these changes with the control
    # server in that state, so fall back to a full down/up cycle to
    # (re)establish everything cleanly. `--reset` already zeroes out
    # anything not listed below, so toggles only need to be added when on.
    $BB timeout 5 "$CLI" --socket="$SOCK" down >/dev/null 2>&1

    _args="--socket=$SOCK up --reset"
    [ -n "$TS_ROUTES" ] && _args="$_args --advertise-routes=$TS_ROUTES"
    [ "$TS_SSH" = "1" ] && _args="$_args --ssh"
    [ "$TS_EXIT_NODE" = "1" ] && _args="$_args --advertise-exit-node"
    [ "$TS_ACCEPT_ROUTES" = "1" ] && _args="$_args --accept-routes"
    if [ "$TS_ACCEPT_DNS" = "1" ]; then
        _args="$_args --accept-dns=true"
    else
        _args="$_args --accept-dns=false"
    fi
    [ -n "$TS_TAGS" ] && _args="$_args --advertise-tags=$TS_TAGS"
    [ -n "$TS_HOSTNAME" ] && _args="$_args --hostname=$TS_HOSTNAME"

    rm -f "$UP_LOG" "$UPPIDF"
    $BB timeout 30 "$CLI" $_args >"$UP_LOG" 2>&1 &
    _upid=$!
    echo "$_upid" > "$UPPIDF"

    _i=0
    while [ "$_i" -lt 10 ]; do
        $BB grep -qi 'Success\|already logged in\|logged in' "$UP_LOG" 2>/dev/null && break
        kill -0 "$_upid" 2>/dev/null || break
        sleep 1
        _i=$((_i + 1))
    done
    return 0
}

stop_daemon() {
    if daemon_running; then
        $BB timeout 3 "$CLI" --socket="$SOCK" down >/dev/null 2>&1
    fi
    cleanup_stray_daemons
    rm -f "$NOTE_FILE" "$ERR_FILE"
}

ts_up() {
    daemon_running || start_daemon || return 1

    if up_running; then
        return 0
    fi

    _args="--socket=$SOCK up --reset"
    [ -n "$TS_ROUTES" ] && _args="$_args --advertise-routes=$TS_ROUTES"
    [ "$TS_SSH" = "1" ] && _args="$_args --ssh"
    [ "$TS_EXIT_NODE" = "1" ] && _args="$_args --advertise-exit-node"
    [ "$TS_ACCEPT_ROUTES" = "1" ] && _args="$_args --accept-routes"
    if [ "$TS_ACCEPT_DNS" = "1" ]; then
        _args="$_args --accept-dns=true"
    else
        _args="$_args --accept-dns=false"
    fi
    [ -n "$TS_TAGS" ] && _args="$_args --advertise-tags=$TS_TAGS"
    [ -n "$TS_HOSTNAME" ] && _args="$_args --hostname=$TS_HOSTNAME"

    rm -f "$LOGIN_URL_FILE" "$UP_LOG" "$UPPIDF"

    $BB timeout 30 "$CLI" $_args >"$UP_LOG" 2>&1 &
    _upid=$!
    echo "$_upid" > "$UPPIDF"

    _i=0
    while [ "$_i" -lt 20 ]; do
        _u=$($BB grep -o 'https://login\.tailscale\.com/[A-Za-z0-9/._-]*' "$UP_LOG" 2>/dev/null | $BB head -1)
        if [ -n "$_u" ]; then
            printf '%s\n' "$_u" > "$LOGIN_URL_FILE"
            break
        fi

        if $BB grep -qi 'Success\|already logged in\|logged in' "$UP_LOG" 2>/dev/null; then
            break
        fi

        if ! kill -0 "$_upid" 2>/dev/null; then
            break
        fi

        sleep 1
        _i=$((_i + 1))
    done

    return 0
}

_has_anchors() {
    $BB grep -q 'BEGIN_TAILSCALE' "$STARTUP" 2>/dev/null
}

_set_marker() {
    [ -f "$STARTUP" ] || return 0

    $BB awk -v line="$1" '
        BEGIN { inblk = 0 }
        /BEGIN_TAILSCALE/ {
            print
            if (line != "") print line
            inblk = 1
            next
        }
        /END_TAILSCALE/ {
            inblk = 0
            print
            next
        }
        inblk { next }
        { print }
    ' "$STARTUP" > "$STARTUP.tmp" 2>/dev/null && $BB mv "$STARTUP.tmp" "$STARTUP"
    busybox sync 2>/dev/null
}

add_boot_marker() {
    [ -f "$STARTUP" ] || return 0
    if _has_anchors; then
        _set_marker '( /lmepisowifi/tailscale/tailscale_ctl.sh boot ) &'
    else
        printf '\n# --- BEGIN_TAILSCALE ---\n( /lmepisowifi/tailscale/tailscale_ctl.sh boot ) &\n# --- END_TAILSCALE ---\n' >> "$STARTUP"
        busybox sync 2>/dev/null
    fi
}

remove_boot_marker() {
    [ -f "$STARTUP" ] || return 0
    _has_anchors || return 0
    _set_marker ''
}

_parse_status_field() {
    # $1 = json blob, $2 = field name
    # tailscaled pretty-prints --json output, so a key and its value (or,
    # for arrays like TailscaleIPs, the opening bracket and first element)
    # can land on separate lines. Flatten to one line first so the sed
    # pattern below -- which only matches within a single line -- works
    # regardless of how the JSON happens to be formatted.
    printf '%s' "$1" | $BB tr -d '\n' | $BB sed -n "s/.*\"$2\":[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" | $BB head -1
}

_parse_first_ip() {
    printf '%s' "$1" | $BB tr -d '\n' | $BB sed -n 's/.*"TailscaleIPs":[[:space:]]*\[[[:space:]]*"\([^"]*\)".*/\1/p' | $BB head -1
}

_parse_second_ip() {
    # Second element of the same TailscaleIPs array -- the IPv6 (ULA) address
    # that sits alongside the IPv4 one _parse_first_ip already grabs.
    printf '%s' "$1" | $BB tr -d '\n' | $BB sed -n 's/.*"TailscaleIPs":[[:space:]]*\[[[:space:]]*"[^"]*"[[:space:]]*,[[:space:]]*"\([^"]*\)".*/\1/p' | $BB head -1
}

_parse_health_array() {
    # Health is a flat array of plain strings that tailscaled has already
    # JSON-escaped, so the captured contents can be spliced straight into
    # our own output array without re-escaping (re-escaping would double
    # up any backslashes). Empty/absent Health (null, [], or missing)
    # simply fails to match and yields "", which the caller renders as [].
    printf '%s' "$1" | $BB tr -d '\n' | $BB sed -n 's/.*"Health":[[:space:]]*\[\([^]]*\)\].*/\1/p' | $BB head -1
}

emit_status() {
    _run="false"
    _en="false"
    _ssh="false"
    _exit_node="false"
    _accept_routes="false"
    _accept_dns="false"
    _ip=""
    _ipv6=""
    _backend=""
    _authurl=""
    _login=""
    _email=""
    _username=""
    _profile_pic=""
    _device_hostname=""
    _dns_name=""
    _relay=""
    _key_expiry=""
    _version=""
    _health=""
    _tun_mode=""
    _tun_note="$(cat "$NOTE_FILE" 2>/dev/null)"

    [ "$TS_ENABLED" = "1" ] && _en="true"
    [ "$TS_SSH" = "1" ] && _ssh="true"
    [ "$TS_EXIT_NODE" = "1" ] && _exit_node="true"
    [ "$TS_ACCEPT_ROUTES" = "1" ] && _accept_routes="true"
    [ "$TS_ACCEPT_DNS" = "1" ] && _accept_dns="true"

    _starting="false"
    _start_error="$(cat "$ERR_FILE" 2>/dev/null)"
    # While it starts there is nothing to ask yet, and asking takes the RAM that the start needs
    if [ "$TS_ENABLED" = "1" ] && [ ! -s "$MODE_FILE" ] && lock_owner >/dev/null; then
        _starting="true"; _start_error=""
    elif daemon_running; then
        _tun_mode="$(cat "$MODE_FILE" 2>/dev/null)"
        fetch_status

        if [ -n "$_blob" ]; then
            _backend="$(_parse_status_field "$_blob" BackendState)"
            _authurl="$(_parse_status_field "$_blob" AuthURL | $BB sed 's#\\/#/#g')"
            _email="$(_parse_status_field "$_blob" LoginName)"
            _username="$(_parse_status_field "$_blob" DisplayName)"
            _profile_pic="$(_parse_status_field "$_blob" ProfilePicURL | $BB sed 's#\\/#/#g')"
            _version="$(_parse_status_field "$_blob" Version)"
            _health="$(_parse_health_array "$_blob")"
            # HostName, DNSName, Relay, TailscaleIPs all appear inside
            # every Peer entry too. The sed patterns use greedy .* so they
            # land on the LAST occurrence -- which is the last peer, not
            # Self. Strip the Peer section (and everything after it) first
            # so the greedy match always resolves to Self's own values.
            # LoginName/DisplayName/ProfilePicURL/Version/Health are parsed
            # from the full blob above because LoginName, DisplayName, and
            # ProfilePicURL all live in the User section (after Peer) and
            # Version/Health are unambiguous at the top level.
            _self_blob="$(printf '%s' "$_blob" | $BB tr -d '\n' | $BB sed 's/"Peer":[[:space:]]*{.*//')"
            _ip="$(_parse_first_ip "$_self_blob")"
            _ipv6="$(_parse_second_ip "$_self_blob")"
            _device_hostname="$(_parse_status_field "$_self_blob" HostName)"
            _dns_name="$(_parse_status_field "$_self_blob" DNSName | $BB sed 's/\.$//')"
            _relay="$(_parse_status_field "$_self_blob" Relay)"
            _key_expiry="$(_parse_status_field "$_self_blob" KeyExpiry)"
        fi

        # Derive "running" from the actual backend state, not just from
        # the process being alive -- otherwise the badge can say "Running"
        # while the backend text next to it says "Stopped" (e.g. mid
        # down/up cycle, or want=false persisted but process not yet
        # reaped).
        case "$_backend" in
            Running|Starting) _run="true" ;;
            *) _run="false" ;;
        esac
    fi

    _login="$_authurl"
    [ -z "$_login" ] && _login=$(cat "$LOGIN_URL_FILE" 2>/dev/null)

    if [ "$_backend" = "Running" ]; then
        _login=""
    fi

    printf '{"ok":true,"running":%s,"enabled":%s,"ssh":%s,"exit_node":%s,"accept_routes":%s,"accept_dns":%s,"routes":"%s","hostname":"%s","tags":"%s","ip":"%s","ipv6":"%s","backend":"%s","login_url":"%s","email":"%s","username":"%s","profile_pic_url":"%s","device_hostname":"%s","dns_name":"%s","relay":"%s","key_expiry":"%s","version":"%s","tun_mode":"%s","tun_note":"%s","starting":%s,"start_error":"%s","health":[%s]}\n' \
        "$_run" "$_en" "$_ssh" "$_exit_node" "$_accept_routes" "$_accept_dns" \
        "$(json_esc "$TS_ROUTES")" "$(json_esc "$TS_HOSTNAME")" "$(json_esc "$TS_TAGS")" \
        "$(json_esc "$_ip")" "$(json_esc "$_ipv6")" "$(json_esc "$_backend")" "$(json_esc "$_login")" \
        "$(json_esc "$_email")" "$(json_esc "$_username")" "$(json_esc "$_profile_pic")" "$(json_esc "$_device_hostname")" "$(json_esc "$_dns_name")" \
        "$(json_esc "$_relay")" "$(json_esc "$_key_expiry")" "$(json_esc "$_version")" "$(json_esc "$_tun_mode")" "$(json_esc "$_tun_note")" "$_starting" "$(json_esc "$_start_error")" "$_health"
}

do_start() {
    TS_ENABLED=1
    save_cfg
    add_boot_marker
    start_daemon || return 1
    ts_up || return 1
    return 0
}

do_stop() {
    TS_ENABLED=0
    save_cfg
    remove_boot_marker
    stop_daemon
    return 0
}

# Signs the node fully out of the tailnet -- distinct from `stop`, which
# just disconnects but keeps the same node identity/key so it silently
# reconnects later. `logout` invalidates the node key with the control
# server, so the device drops off the tailnet's node list and any future
# `up` needs a fresh interactive login. This is an RPC over the daemon's
# socket, so it requires the daemon to already be running; TS_ENABLED is
# left untouched since being logged in/out is orthogonal to whether the
# service is meant to run at boot.
do_logout() {
    daemon_running || return 1
    $BB timeout 10 "$CLI" --socket="$SOCK" logout >/dev/null 2>&1 || return 1

    # The old Self/User identity (email, username, avatar, hostname...)
    # cached below is now stale. Drop it, then immediately call ts_up so
    # a fresh AuthURL is generated right away instead of leaving the
    # admin panel with a blank "not logged in" state until the next
    # separate "up" call.
    rm -f "$LOGIN_URL_FILE" "$UP_LOG" "$UPPIDF" "$STATUS_CACHE"
    ts_up
    return 0
}

start_failed() {
    _mt=$($BB awk '/^MemTotal:/ { print int($2 / 1024) }' /proc/meminfo 2>/dev/null)
    _ma=$($BB awk '/^MemAvailable:/ { print int($2 / 1024) }' /proc/meminfo 2>/dev/null)
    printf 'Tailscale did not start. The usual reason is too little free RAM: this device has %s MB, of which %s MB are free now.' \
        "${_mt:-?}" "${_ma:-?}" > "$ERR_FILE"
    log_to tailscale err "did not start (${_ma:-?} of ${_mt:-?} MB RAM free)"
}

do_boot() {
    [ "$TS_ENABLED" = "1" ] || return 0
    [ -x "$DAEMON" ] || return 0
    rm -f "$ERR_FILE"
    start_daemon || { start_failed; return 1; }
    ts_up || return 1
    return 0
}

do_set_config() {
    TS_ROUTES="$2"
    [ "$3" = "1" ] && TS_SSH=1 || TS_SSH=0
    [ "$4" = "1" ] && TS_EXIT_NODE=1 || TS_EXIT_NODE=0
    [ "$5" = "1" ] && TS_ACCEPT_ROUTES=1 || TS_ACCEPT_ROUTES=0
    [ "$6" = "1" ] && TS_ACCEPT_DNS=1 || TS_ACCEPT_DNS=0
    TS_HOSTNAME="$7"
    TS_TAGS="$8"
    save_cfg
    daemon_running && apply_settings
    return 0
}

do_set_enabled() {
    if [ "$2" = "1" ]; then
        TS_ENABLED=1
        save_cfg
        add_boot_marker
        [ -x "$DAEMON" ] || return 1
        start_later
    else
        TS_ENABLED=0
        save_cfg
        remove_boot_marker
        stop_daemon
    fi
    return 0
}

do_postinstall() {   # $2 = fresh: a new installation, not an update. It starts switched off, whatever an earlier installation had.
    [ "$2" = fresh ] && { TS_ENABLED=0; remove_boot_marker; }
    mkdir -p "$CFG_DIR" "$STATE_DIR" 2>/dev/null
    { [ -f "$CFG" ] && [ "$2" != fresh ]; } || save_cfg
    chmod +x "$DAEMON" "$CLI" 2>/dev/null
    if [ "$TS_ENABLED" = "1" ]; then
        add_boot_marker
        start_later
    fi
    return 0
}

do_preuninstall() {
    remove_boot_marker
    stop_daemon
    return 0
}

ensure_exec

case "$1" in
    start)
        lock
        do_start && echo '{"ok":true}' || echo '{"ok":false}'
        ;;
    stop)
        preempt
        lock
        do_stop && echo '{"ok":true}' || echo '{"ok":false}'
        ;;
    boot)
        lock
        do_boot >/dev/null 2>&1
        ;;
    up)
        lock
        ts_up && echo '{"ok":true}' || echo '{"ok":false}'
        ;;
    logout)
        lock
        do_logout && echo '{"ok":true}' || echo '{"ok":false}'
        ;;
    set-config)
        lock
        do_set_config "$@" && echo '{"ok":true}' || echo '{"ok":false}'
        ;;
    set-enabled)
        [ "$2" = 1 ] || preempt
        lock
        do_set_enabled "$@" && echo '{"ok":true}' || echo '{"ok":false}'
        ;;
    status)
        emit_status
        ;;
    postinstall)
        lock
        do_postinstall "$@" && echo '{"ok":true}' || echo '{"ok":false}'
        ;;
    preuninstall)
        preempt
        lock
        do_preuninstall && echo '{"ok":true}' || echo '{"ok":false}'
        ;;
    *)
        echo "usage: $0 {start|stop|boot|up|logout|status|set-config <routes> <ssh01> <exit01> <accept_routes01> <accept_dns01> <hostname> <tags>|set-enabled <01>|postinstall|preuninstall}" >&2
        exit 2
        ;;
esac
