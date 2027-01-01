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
# lmehspt.sh — Piso Wifi Hotspot Controller
# RTL9607C ONT | BusyBox | iptables captive portal
# ============================================================

BB="busybox"
HOTSPOT_INTERFACES="eth0.2.0 wlan0 wlan1"
HOTSPOT_BR="br1"
PORTAL_IP="10.0.0.1"
PORTAL_PORT="80"
PORTAL_BITS="24"    # network size: 24 = 254 addresses, 23 = 510, 22 = 1022 (see portal_geom)
DHCP_START="5"      # dynamic DHCP pool: first position in the hotspot's network (/24: the last octet)
DHCP_END="254"      # dynamic DHCP pool: last position
DHCP_DNS="1.1.1.1"  # space-separated DNS servers pushed to clients (udhcpd "option dns")
WWW2_PORT="8080"   # busybox httpd -h /lmepisowifi/www2 -p 8080 (admin UI). /admin on the portal redirects here.
SESSION_FILE="/tmp/active_sessions.txt"
USERS_FILE="/lmepisowifi/hotspot_data/users.txt"
# One MAC per line: whoever's CURRENT paused entry in USERS_FILE was paused
# by check_inactivity()'s watchdog (system/automatic), as opposed to a
# customer's own Pause Time tap or an admin Kick (both manual). Consulted
# by status.sh so AUTO_RESUME_ENABLED only ever auto-resumes a session the
# system itself paused - see pause_session()'s reason param below, and the
# "manual pause" write sites in logout.sh / hotspot.cgi (kick, users_import)
# that clear a MAC's line here instead of adding one.
AUTO_PAUSED_FILE="/lmepisowifi/hotspot_data/auto_paused.txt"
# Two alternating backup generations (refreshed every 5 min, see
# backup_users_file) rather than one — so a crash mid-write to one
# generation still leaves the other, already-durable, copy intact.
USERS_BACKUP_A="${USERS_FILE}_backup_a"
USERS_BACKUP_B="${USERS_FILE}_backup_b"
USERS_BACKUP_GEN="${USERS_FILE}_backup_gen"   # tiny marker: which of A/B was written last
INCOME_FILE="/lmepisowifi/hotspot_data/income.env"
INCOME_BACKUP_A="${INCOME_FILE}_backup_a"
INCOME_BACKUP_B="${INCOME_FILE}_backup_b"
INCOME_BACKUP_GEN="${INCOME_FILE}_backup_gen"
WHITELIST_FILE="/lmepisowifi/hotspot_data/whitelist.txt"
# Data-based rates (spec DATA_RATES_SPEC.md 1.1, 1.7, 8.1 row 1). With DATA_RATES empty and no data balance on file the box behaves exactly as
# before (A-12): nothing below is started, read or written. The values are overridden by defaults.env / globals.env / coin_config.env.
DATA_RATES=""
AUTO_SWITCH="0"
DATA_FILE="${DATA_FILE:-/lmepisowifi/hotspot_data/data_balances.txt}"
DATA_BACKUP_A="${DATA_BACKUP_A:-${DATA_FILE}_backup_a}"
DATA_BACKUP_B="${DATA_BACKUP_B:-${DATA_FILE}_backup_b}"
DATA_BACKUP_GEN="${DATA_BACKUP_GEN:-${DATA_FILE}_backup_gen}"
DATA_ACTIVE_FILE="${DATA_ACTIVE_FILE:-/tmp/data_active.txt}"
DATA_LOCK="${DATA_LOCK:-/tmp/hotspot_data.lock}"
# Tlock (spec D-35, 3.4 step 1): how long, in 0.1 s polls, the exhaustion cut-off waits for _lock before it cuts the client without it. Assumed
# 1 s, never measured: raise it to wait longer (a larger overshoot while another path holds _lock), lower it to cut sooner.
DATA_TLOCK="${DATA_TLOCK:-10}"
# Additional NodeMCU coin acceptors beyond the primary (#1, configured via
# NODEMCU_IP/MAC/PORT/COIN_PSK above). One line per unit:
#   ID|TITLE|IP|MAC|PORT|PSK|ENABLED
# Absent or empty on any existing install — the box simply behaves as a
# single-NodeMCU system, unchanged, until an admin adds a unit via the UI.
NODEMCU_EXTRA_FILE="/lmepisowifi/hotspot_data/nodemcus_extra.txt"
# Pick the coin slot by the customer's interface - see defaults.env. This line
# only has to exist so set_lmehspt_var has something to rewrite.
NODEMCU_AUTO_IFACE="0"

WAN_INT_DEFAULT="br0"
WAN_INT="br0"

# Netdev the UPLOAD shaper (root HTB 1:) is attached to. Not always WAN_INT: see
# set_qos_wan_int(). QOS_WAN_SHARED=1 means that netdev is a vendor WAN profile
# that also carries traffic which is not the hotspot's. setup_qos() publishes
# both to QOS_WAN_FILE so scripts that source this file with --lib (hotspot.cgi
# -> pause_session -> del_user_qos) address the same netdev as the watchdog.
QOS_WAN_INT="$WAN_INT_DEFAULT"
QOS_WAN_SHARED=0
QOS_WAN_FILE="/tmp/hotspot_qos_wan_int"
if [ -f "$QOS_WAN_FILE" ]; then
    read -r _qw _qs < "$QOS_WAN_FILE"
    [ -n "$_qw" ] && QOS_WAN_INT="$_qw"
    [ "$_qs" = "1" ] && QOS_WAN_SHARED=1
fi
BR0_GATEWAY="192.168.18.1"   # FALLBACK only. The live gateway is auto-detected from br0's
                             # current IP (see resolve_br0_gateway); this value is used only
                             # if br0 has no IPv4 address yet.
GLOBAL_RATE="20mbit"
INACTIVITY_TIMEOUT="300"
AUTO_PAUSE_ENABLED="1"
# Off by default: existing deployments keep today's manual "Resume Time"
# tap unless the admin opts in via www2. When on, status.sh flags paused
# sessions as auto-resumable and the portal page (index.html) fires the
# same resume=1 request the button would, the moment the device's next
# status poll lands after it reconnects — no tap needed.
AUTO_RESUME_ENABLED="0"
# Off by default — see defaults.env for the full rationale. When on,
# index.html forces a full page reload right after a coin top-up finishes
# ("Done" closing the Insert Coin modal with time added) or a paused
# session is resumed, instead of just re-polling status.sh in place. Some
# devices' captive-portal UI otherwise never notices it already has
# internet access until the page itself reloads and the OS re-probes.
RELOAD_AFTER_TIME_ADDED_ENABLED="0"
# "1": coins are saved and the customer taps Convert, also with only one type (see defaults.env)
ASK_CONVERT="0"
BOOT_MARKER="/tmp/hotspot_boot.mark"
ACTIVITY_FILE="/tmp/hotspot_activity.txt"
PER_USER_RATE="5mbit"
PER_USER_BURST="100k"
UNAUTH_RATE="1000kbit"
# Band 1 (realtime lane) tuning for add_user_qos()'s per-user leaf classes.
# QOS_VIP_CEIL_PCT caps how much of GLOBAL_RATE Band 1 can ever reach for a
# single user - Band 1 is a real rate-limited HTB child now, not an
# unbounded strict-priority band, so a sustained gaming/call stream can no
# longer starve that same user's own bulk downloads. QOS_VIP_FLOOR_PCT is
# the slice of the user's own guaranteed floor rate reserved for Band 1 so
# it still gets served promptly under contention.
QOS_VIP_CEIL_PCT="40"
QOS_VIP_FLOOR_PCT="20"
# Target max self-queueing delay (ms), used by _qos_sfq_limit() to size each
# band's SFQ packet limit to the rate actually assigned instead of the old
# fixed limit 32/64 - that pair only holds ~80ms around 5mbit and balloons
# past 500ms well under 1mbit (e.g. slower LTE backhaul).
QOS_VIP_TARGET_MS="40"
QOS_BULK_TARGET_MS="80"
# Queue discipline under every per-user Band 1 / Band 2 HTB class (see
# _qos_add_leaf()). Set from www2 > Hotspot > Bandwidth & QoS.
#   auto     - cake when it can be used (already in the kernel, else insmod'ed
#              from QOS_CAKE_KO), else fq_codel when it can use it, else sfq
#              (default)
#   cake     - always cake. If it cannot be used the leaves are left on the
#              kernel's plain FIFO (NO fq_codel / sfq substitution) and the
#              admin page says so - forcing means forcing.
#   fq_codel - always fq_codel. If it cannot be used the leaves are left on the
#              kernel's plain FIFO (NO sfq substitution) and the admin page
#              says so - forcing means forcing.
#   sfq      - always sfq (how it worked before this option existed)
# fq_codel is a loadable module on this platform; qos_qdisc_resolve() insmods
# QOS_FQ_CODEL_KO on demand. The unauthenticated-client buckets (990:, 299:)
# stay on sfq (tiny hard limit + "flow hash" per-IP emulation, not AQM) UNLESS
# cake is the active qdisc: then they become cake too, because triple-isolate
# already does the per-host fairness that emulation was faking.
QOS_QDISC="auto"
QOS_FQ_CODEL_KO="/lmepisowifi/sch/sch_fq_codel.ko"
# Options for cake when it is the active leaf qdisc (auto or forced cake). cake sits
# UNDER the HTB classes, which do all the rate shaping, so it runs "unlimited"
# and only does queue management. triple-isolate = per-flow fairness inside
# per-host fairness; nat = resolve the real inside address via conntrack (WAN
# egress is post-MASQUERADE, so without it every client looks like the WAN IP).
# Retune here, e.g. append "besteffort".
QOS_CAKE_ARGS="unlimited triple-isolate nat"
# cake is a loadable module on this platform too: qos_qdisc_resolve() insmods
# QOS_CAKE_KO if the kernel does not already have cake. The firmware's own tc
# may predate cake (it then fails to parse "cake" or its options even with the
# module loaded), so a newer tc is bundled next to the module. It is used ONLY
# for the cake qdisc adds - and only when the system tc cannot do them; every
# other tc call keeps using the system tc.
QOS_CAKE_KO="/lmepisowifi/sch/sch_cake.ko"
QOS_CAKE_TC_BUNDLED="/lmepisowifi/sch/tc"
# The tc that cake qdisc adds run through; set by _qos_cake_ready().
QOS_CAKE_TC="tc"
# Anti-tether's TTL pieces are loadable modules here too. setup_anti_tether()
# insmods them on demand (see _at_ko_ready) and, if that fails for ANY reason,
# drops to the next tier - the original mark+choke / tc / TOS chain.
#   xt_HL.ko - the `-j TTL` TARGET: tier 0, MikroTik-style TTL clamp
#   xt_hl.ko - the `-m ttl` MATCH:  tier 1, mark tethered TTLs + 1kbit choke
ANTITETHER_HL_KO="/lmepisowifi/iptables/xt_HL.ko"
ANTITETHER_TTL_KO="/lmepisowifi/iptables/xt_hl.ko"
QOS_QDISC_STATUS="/tmp/hotspot_qdisc_status"
QOS_QDISC_EFFECTIVE=""
# New installations have it on (defaults.env); this value counts only without
# that file, and existing deployments keep what they have. When on, each online
# session's guaranteed HTB "rate" is recomputed as GLOBAL_RATE divided by
# however many sessions are currently online (PER_USER_RATE is ignored),
# while "ceil" always stays pinned to GLOBAL_RATE — so HTB's normal
# borrowing still lets a single active client burst up to the full global
# rate whenever everyone else is idle. See _qos_equal_share_kbit() /
# qos_rebalance_equal_share().
EQUAL_SHARING_ENABLED="0"
# Auto Rate (see defaults.env); empty speeds follow the Global Cap.
AUTORATE_ENABLED="0"
AUTORATE_DL_MIN=""
AUTORATE_DL_RATE=""
AUTORATE_DL_MAX=""
AUTORATE_UL_MIN=""
AUTORATE_UL_RATE=""
AUTORATE_UL_MAX=""
IP_MAP_FILE="/tmp/hotspot_ip_map.txt"

HOTSPOT_ENABLED="1"
ANTI_TETHER="1"
LAN_ISOLATE="1"
MAC_RANDOMIZATION_FIX="1"
# See defaults.env for the full rationale — blocks client-to-client traffic
# on the hotspot bridge so one customer's session (or its cookie) can't be
# sniffed/replayed by another. Applied by apply_hotspot_isolate() below.
HOTSPOT_ISOLATE="1"
# See defaults.env for the full rationale. On (default): the one-time boot
# sync (sync_to_persistent_db call inside the BOOT_MARKER block) converts
# any users.txt row still "active" from before the reboot to "paused",
# preserving its last-known remaining time. Off: skip that call, leaving
# such rows "active" untouched.
PAUSE_ON_BOOT="1"
# Any address in these ranges is private (RFC1918) and, by definition, can
# only ever be a LAN device — ours, or someone else's upstream gateway in a
# chained/double-NAT setup (e.g. a repurposed-WAN uplink whose own gateway
# is itself behind another private hop). Blocking hotspot clients from all
# three ranges (rather than just the one subnet directly attached to br0 or
# to the repurposed WAN) closes off every hop in a private chain at once,
# no matter how many layers deep, while leaving real public-internet
# destinations untouched.
LAN_ISOLATE_PRIVATE_NETS="10.0.0.0/8 172.16.0.0/12 192.168.0.0/16"
COIN_ENABLED="1"
NODEMCU_IP=""
NODEMCU_MAC=""
NODEMCU_PORT="8080"
COIN_PSK=""
NODEMCU_1_TITLE="Coin Slot"
NODEMCU_1_ENABLED="1"
COIN_TIMEOUT="30"
COIN_RATES="1:15 5:90 10:210 15:360 20:720 25:1080 30:2160 35:2880 40:3600 45:4320 50:5040 55:5760"
# Anti-griefing strike system: repeated empty coin sessions (coin slot
# entered but no coins dropped) temporarily suspend that device from
# inserting more. On by default (matches the system's original always-on
# behavior); COIN_STRIKE_ENABLED="0" turns it off while keeping the coin
# acceptor itself on, for locations where a flaky coin mech legitimately
# produces empty sessions that shouldn't count against a paying customer.
COIN_STRIKE_ENABLED="1"
COIN_STRIKE_THRESHOLD="3"
COIN_COOLDOWN="60"
# When "1" (default), a client who hits Insert Coin while the slot is
# already in use by someone else is placed in a waiting line and notified
# when it becomes their turn (see coin.sh's "start" action). Set to "0" to
# turn the queue off entirely — a client finding the slot busy is refused
# immediately with "Coin slot is in use, try again later." instead.
COIN_QUEUE_ENABLED="1"
# Seconds the portal keeps a mid-insert coin session alive while the NodeMCU is
# unreachable (reporting "reconnecting", coins preserved, countdown frozen)
# before giving up. Keep equal to the firmware's MAX_PAUSE_MS (300s).
COIN_RECONNECT_GRACE="300"
# When "1": coin.sh's "start" action refuses to open a new coin session while
# INTERNET_UP_FILE (checked ~every 15s by the watchdog loop below) says the
# router has no internet. Sessions already active are never interrupted by
# this - only new coin insertions.
COIN_REQUIRE_INTERNET="0"
# Same idea for voucher redemption: when "1", login.sh rejects a voucher code
# (error "no_internet") submitted while there is no internet, instead of
# burning it.
VOUCHER_REQUIRE_INTERNET="0"
# Wrong-voucher anti-troll strike system (mirrors COIN_STRIKE_THRESHOLD /
# COIN_COOLDOWN above, but for repeated incorrect voucher code submissions
# instead of empty coin sessions). When VOUCHER_STRIKE_ENABLED is "1",
# login.sh temporarily blocks further voucher attempts from a device once it
# has submitted VOUCHER_STRIKE_THRESHOLD wrong codes in a row, for
# VOUCHER_COOLDOWN seconds. Opt-in and off by default so existing installs
# keep today's unlimited-attempts behavior until the admin turns it on.
VOUCHER_STRIKE_ENABLED="0"
VOUCHER_STRIKE_THRESHOLD="3"
VOUCHER_COOLDOWN="60"
# Master switch for voucher code redemption, same shape as COIN_ENABLED above.
# When "0", login.sh refuses all new voucher-code submissions (error
# "voucher_disabled") while leaving coin insertion and resuming an
# already-paused session untouched. On by default (matches the system's
# original always-available behavior).
VOUCHER_ENABLED="1"
# Free WiFi one-tap access - see defaults.env for the full rationale. Read by
# login.sh (the claim) and status.sh (button visibility) via coin_config.env.
FREE_WIFI_ENABLED="0"
FREE_WIFI_MINUTES="10"
FREE_WIFI_COOLDOWN="1440"
FREE_WIFI_REQUIRE_INTERNET="1"
FREE_WIFI_EXPIRY_MODE="none"
FREE_WIFI_EXPIRY_MINUTES="60"
# Flag file: present = internet reachable as of the last check, absent = not
# reachable. Written by the watchdog loop's internet-check tick; read by
# coin.sh and login.sh. A plain existence check keeps those per-request reads
# essentially free instead of pinging on every login/coin-start.
INTERNET_UP_FILE="/tmp/internet_up"

# NTP servers used by busybox ntpd to discipline the system clock over the WAN.
NTP_SERVERS="pool.ntp.org time.google.com time.cloudflare.com"
NTP_EVENT="/lmepisowifi/hotspot/ntp_event.sh"

# ── Defaults + persistent globals ─────────────────────────────────────────────
# Layering (later overrides earlier):
#   1. built-in defaults hardcoded above (ultimate fallback),
#   2. /lmepisowifi/defaults.env  — canonical defaults, SHIPPED/REPLACED by OTA,
#   3. /lmepisowifi/globals.env   — user settings (PRESERVED across OTA), written
#                                   by www2/cgi-bin/hotspot.cgi when settings are
#                                   saved in the admin UI.
#
# seed_globals() copies any key present in defaults.env but MISSING from
# globals.env into globals.env, so when an OTA introduces a new tunable, old
# devices automatically gain it (with its default) in their preserved
# globals.env and it shows up pre-filled in the admin UI. It never overwrites a
# key the user already set, and is idempotent (safe to run on every boot).
#
# Exception — primary NodeMCU identity (NODEMCU_IP/NODEMCU_MAC/COIN_PSK): on a
# box that already has a globals.env (i.e. this isn't its very first-ever
# boot), these three being ABSENT means "no primary configured" just as much
# as hotspot.cgi's nodemcu_del explicitly blanking them to "" does (see
# NID=1 handling in hotspot.cgi) — it's simply a box that never had a primary
# set up (e.g. a hotspot-only/Orange Pi build using only extra units) rather
# than one that had it deleted. Auto-seeding defaults.env's placeholder IP/MAC/
# PSK into globals.env in that case silently manufactures a primary the admin
# never configured, and it comes back on every OTA even after being deleted
# via the old (pre-blanking) delete behavior. So these three are only ever
# seeded on a device's true first boot, when globals.env doesn't exist yet and
# the defaults really do represent factory-shipped values.
# The shipped values are empty now: a new router has no coin slot until one is
# added, also when its first update comes before its first hotspot start.
seed_globals() {
    _def="/lmepisowifi/defaults.env"
    _glob="/lmepisowifi/globals.env"
    [ -f "$_def" ] || return 0
    if [ -f "$_glob" ]; then
        _glob_is_new=0
    else
        _glob_is_new=1
        : > "$_glob"   # create empty file if it doesn't exist yet
    fi
    while IFS= read -r _line || [ -n "$_line" ]; do
        case "$_line" in
            ''|\#*) continue ;;               # skip blank lines and comments
        esac
        _key=${_line%%=*}
        case "$_key" in
            ''|*[!A-Za-z0-9_]*) continue ;;   # skip lines that aren't KEY=value
        esac
        if [ "$_glob_is_new" != "1" ]; then
            case "$_key" in
                NODEMCU_IP|NODEMCU_MAC|COIN_PSK) continue ;;
            esac
        fi
        # append only if globals.env has no assignment for this key yet
        grep -q "^${_key}=" "$_glob" 2>/dev/null || printf '%s\n' "$_line" >> "$_glob"
    done < "$_def"
}

# Up to 1.6.8 (PGN6401V) and 1.6.4 (M2-2050-G40) the defaults had a coin slot of their own. A router whose globals.env has no coin slot keys at
# all used that one. If it has ever sold something it can be a real coin slot: take it over from the defaults.env that the update has replaced.
keep_shipped_slot() {
    _glob="/lmepisowifi/globals.env"; _old="/lmepisowifi/defaults.env.ota_old"
    [ -f "$_glob" ] && [ -f "$_old" ] || return 0
    grep -q '^NODEMCU_MAC=' "$_glob" && return 0
    grep -q '^NODEMCU_MAC="[0-9a-fA-F]' "$_old" || return 0
    grep -q '^INCOME_TOTAL="[1-9]' /lmepisowifi/hotspot_data/income.env 2>/dev/null || return 0
    for _key in NODEMCU_IP NODEMCU_MAC COIN_PSK; do
        grep -q "^${_key}=" "$_glob" || grep "^${_key}=" "$_old" >> "$_glob"
    done
}

[ -f /lmepisowifi/defaults.env ] && . /lmepisowifi/defaults.env
keep_shipped_slot
seed_globals
[ -f /lmepisowifi/globals.env ] && . /lmepisowifi/globals.env
# ─────────────────────────────────────────────────────────────────────────────

# Customizable Telegram/Discord message templates
[ -f /lmepisowifi/hotspot/notify_templates.sh ] && . /lmepisowifi/hotspot/notify_templates.sh

# Data-based rates library (datalib.sh: paths, DATA_LOCK, one metering pass, flush, grant_data). Sourced BEFORE ratevalidity.sh, never after it
# (spec 5.3 S5-5: ratevalidity.sh sources datalib.sh itself). A box that has this script but not that file (a half-finished update) keeps
# DATA_LIB_OK=0 and every data step below is skipped, so it still behaves as before.
DATA_LIB_OK=0
[ -f /lmepisowifi/hotspot/datalib.sh ] && . /lmepisowifi/hotspot/datalib.sh
type data_tick >/dev/null 2>&1 && DATA_LIB_OK=1

# WiFi Rates expiry/validity bucket tracking (see ratevalidity.sh) - shared
# with coin_result.sh/login.sh/logout.sh/status.sh/hotspot.cgi/notify.sh,
# all of which touch the same per-MAC expiring-time side files.
[ -f /lmepisowifi/hotspot/ratevalidity.sh ] && . /lmepisowifi/hotspot/ratevalidity.sh

# --lib mode: source this file to get all functions without running the main
# boot sequence. Used by hotspot.cgi's hotspot_stop to call cleanup_old_hotspot
# with the exact same logic the script itself trusts.
[ "$1" = "--lib" ] && LMEHSPT_LIB_ONLY=1

# ============================================================
# UTILITY
# ============================================================
_unlock() { rm -f /tmp/hotspot_session.lock/pid 2>/dev/null; rmdir /tmp/hotspot_session.lock 2>/dev/null; }
_lock() {
    local i=0
    while ! mkdir /tmp/hotspot_session.lock 2>/dev/null; do
        # Only steal the lock once its holder is provably dead (PID recorded
        # below no longer exists) - never just because THIS waiter got tired
        # of polling. login.sh/logout.sh/status.sh/coin_result.sh all poll
        # this same lock roughly once a second from every connected client,
        # so a busy box can legitimately queue past a few seconds. The old
        # flat "5s and I grab it" rule force-removed a lock a still-running
        # holder was mid-write on, letting two writers stomp the same *.tmp
        # file at once and blackhole USERS_FILE for every user, not just
        # whoever triggered the second writer.
        if [ "$((i % 10))" -eq 0 ] && [ "$i" -gt 0 ]; then
            if [ "$i" -ge 300 ]; then
                # Absolute last-resort failsafe (~30s) in case PID tracking
                # itself is ever unreliable - don't wedge forever.
                $BB rm -f /tmp/hotspot_session.lock/pid 2>/dev/null
                rmdir /tmp/hotspot_session.lock 2>/dev/null
            else
                _HPID=$($BB cat /tmp/hotspot_session.lock/pid 2>/dev/null)
                if [ -z "$_HPID" ] || ! kill -0 "$_HPID" 2>/dev/null; then
                    $BB rm -f /tmp/hotspot_session.lock/pid 2>/dev/null
                    rmdir /tmp/hotspot_session.lock 2>/dev/null
                fi
            fi
        fi
        $BB sleep 0.1 2>/dev/null || sleep 0.1 2>/dev/null || sleep 1
        i=$((i + 1))
    done
    # The REAL PID, not $$: the watchdog is a background subshell, where $$ is the script that started it and has ended long ago, so a
    # waiter saw a "dead" holder and took the lock from the running watchdog after 1 s.
    read -r _LPID _LREST < /proc/self/stat
    { echo "${_LPID:-$$}" > /tmp/hotspot_session.lock/pid; } 2>/dev/null
}
# _lock_try N: _lock with a bound. Gives up (return 1) after N polls of 0.1 s and NEVER steals, so a holder that is merely slow keeps its lock.
# It records the caller's real PID, as _lock does. The metering loop (a background subshell) is the only caller (spec 3.3, 3.4 step 1, D-35).
_lock_try() {
    local _lti=0 _ltp _ltx
    while ! mkdir /tmp/hotspot_session.lock 2>/dev/null; do
        [ "$_lti" -ge "${1:-0}" ] && return 1
        $BB sleep 0.1 2>/dev/null || sleep 0.1 2>/dev/null || sleep 1
        _lti=$((_lti + 1))
    done
    read -r _ltp _ltx < /proc/self/stat
    { echo "$_ltp" > /tmp/hotspot_session.lock/pid; } 2>/dev/null
    return 0
}

# Rewrites USERS_FILE with every line except the one starting "$1 ", but
# refuses to commit if grep couldn't actually read USERS_FILE in the first
# place. `grep -v` exit status: 0 = some lines kept, 1 = every line was a
# genuine match (also what a truly-empty file returns - normal when the
# last user is being removed), 2+ = read/access error. Without this check,
# a single transient flash read glitch produces an empty tmp file that then
# gets moved over USERS_FILE unconditionally, wiping every user's balance
# in one request - no concurrency needed at all. Call this INSIDE _lock.

# Stages "${USERS_FILE}.tmp" with every line except the one starting "$1 ",
# WITHOUT committing it - callers that need to append a replacement line
# (pause_session, the expiry watchdog's replace-with-nothing case, etc.) can
# do so into the .tmp file before calling _users_file_commit. Refuses
# (returns 1, tmp file removed) if grep couldn't actually read USERS_FILE in
# the first place. `grep -v` exit status: 0 = some lines kept, 1 = every
# line was a genuine match (also what a truly-empty file returns - normal
# when the last user is being removed), 2+ = read/access error. Without this
# check, a single transient flash read glitch produces an empty tmp file
# that then gets committed over USERS_FILE unconditionally, wiping every
# user's balance in one request - no concurrency needed at all. Call this
# INSIDE _lock.
_users_file_stage_excl() {
    local mac="$1" existed=0 rc=0
    ! type _flash_room >/dev/null 2>&1 || _flash_room || return 1
    [ -e "$USERS_FILE" ] && existed=1
    $BB grep -v "^${mac} " "$USERS_FILE" > "${USERS_FILE}.tmp" 2>/dev/null || rc=$?
    if [ "$existed" -eq 1 ] && [ "$rc" -gt 1 ]; then
        rm -f "${USERS_FILE}.tmp" 2>/dev/null
        logger -t lmehspt "users.txt: refused overwrite after read error (rc=$rc) - kept existing file" 2>/dev/null
        return 1
    fi
    return 0
}
# Commits a staged "${USERS_FILE}.tmp" (see _users_file_stage_excl above) -
# whatever the caller appended to it, exclusion and replacement together,
# lands in USERS_FILE via a single atomic mv. This is what makes the
# empty-expected marker below trustworthy: it's evaluated exactly once,
# against the file's true final content for this operation, never against
# a transient mid-operation state that a separate later append could still
# change out from under it.
_users_file_commit() {
    $BB mv "${USERS_FILE}.tmp" "$USERS_FILE"
    # Rename is atomic/crash-consistent on ubifs, but that only guarantees
    # you never see a half-written file - it says nothing about whether
    # this specific write has actually reached the NAND yet vs. still
    # sitting dirty in the page cache. Force it out now so a power-cut
    # moments after an inactivity pause or expiry can't silently roll
    # this update back.
    busybox sync 2>/dev/null
    # Record whether this guarded commit legitimately left USERS_FILE
    # empty (e.g. the sole remaining user just expired/logged out/got
    # removed) vs non-empty. The runtime self-heal below (search
    # restore_users_file_from_backup) uses this to tell "correctly zero
    # active users right now" apart from "file went empty some other
    # way" - without it, the self-heal can't distinguish the two and
    # resurrects an already-expired user from the last backup snapshot
    # on its very next ~1s tick. /tmp is tmpfs, so this costs no flash
    # writes and is naturally cleared on reboot (when we DO want the
    # boot-time restore to run its normal crash-recovery logic).
    if [ -s "$USERS_FILE" ]; then rm -f /lmepisowifi/hotspot_data/.users_empty 2>/dev/null; else : > /lmepisowifi/hotspot_data/.users_empty 2>/dev/null; busybox sync 2>/dev/null; fi
}
# Pure-removal convenience wrapper for callers with no replacement line to
# append (e.g. the expiry watchdog below, which just drops the mac
# entirely). Stage+commit in one call, still fails closed on a read error.
_users_file_replace_excl() {
    if _users_file_stage_excl "$1"; then
        _users_file_commit
        return 0
    fi
    return 1
}
_fmt_secs() {
    # 1. If s is empty, default it to 0
    local s="${1:-0}"
    
    # 2. Strip any negative sign if present
    s="${s#-}"
    
    # 3. If s contains any non-digit characters, force it to 0
    case "$s" in
        ""|*[!0-9]*) s=0 ;;
    esac

    # 4. Now perform the math safely
    local d=$(( s / 86400 ))
    local h=$(( (s % 86400) / 3600 ))
    local m=$(( (s % 3600) / 60 ))

    if [ "$d" -gt 0 ]; then 
        printf '%dd %dh %dm' "$d" "$h" "$m"
    elif [ "$h" -gt 0 ]; then 
        printf '%dh %dm' "$h" "$m"
    else 
        printf '%dm' "$m"
    fi
}
sync_to_persistent_db() {
    local USERS_TMP="${USERS_FILE}.tmp"
    ! type _flash_room >/dev/null 2>&1 || _flash_room || return 1
    local NOW
    NOW=$($BB awk '{print int($1)}' /proc/uptime)

    # Guard: this function merges SESSION_FILE + USERS_FILE into USERS_TMP via
    # plain `while read` loops below and then, unlike every other USERS_FILE
    # writer in this codebase, used to `mv` the result over USERS_FILE
    # unconditionally. A `while read < file` loop doesn't surface a mid-read
    # I/O error the way `grep`'s exit status does elsewhere - a transient
    # flash read glitch on USERS_FILE just looks like early EOF, silently
    # truncating the merge, and this function runs on an unattended 5-minute
    # timer plus once at every boot. Probe both sources with `cat` first,
    # whose exit status DOES reflect a real read failure, and skip the sync
    # entirely (leaving the existing USERS_FILE untouched) if either a
    # non-empty SESSION_FILE or a non-empty USERS_FILE can't actually be
    # read back right now. Call this INSIDE _lock, same as the other
    # USERS_FILE writers.
    if [ -s "$SESSION_FILE" ] && ! $BB cat "$SESSION_FILE" >/dev/null 2>&1; then
        logger -t lmehspt "sync_to_persistent_db: active_sessions.txt unreadable (I/O error) - skipped sync, kept existing users.txt" 2>/dev/null
        return 1
    fi
    if [ -s "$USERS_FILE" ] && ! $BB cat "$USERS_FILE" >/dev/null 2>&1; then
        logger -t lmehspt "sync_to_persistent_db: users.txt unreadable (I/O error) - skipped sync, kept existing file" 2>/dev/null
        return 1
    fi

    > "$USERS_TMP"
    if [ -f "$SESSION_FILE" ]; then
        while read -r mac expiry total; do
            [ -n "$mac" ] && [ -n "$expiry" ] || continue
            local remaining=$(( expiry - NOW ))
            [ "$remaining" -le 0 ] && continue
            [ -z "$total" ] && total=$remaining
            echo "$mac active $remaining $total $(_fmt_secs "$remaining")" >> "$USERS_TMP"
        done < "$SESSION_FILE"
    fi
    if [ -f "$USERS_FILE" ]; then
        while read -r mac status remaining total fmt; do
            [ -n "$mac" ] && [ -n "$status" ] || continue
            if [ -f "$SESSION_FILE" ] && $BB grep -q "^$mac " "$SESSION_FILE" 2>/dev/null; then continue; fi
            [ "$status" = "active" ] && status="paused"
            [ "$remaining" -le 0 ] && continue
            [ -z "$total" ] && total=$remaining
            echo "$mac $status $remaining $total $(_fmt_secs "$remaining")" >> "$USERS_TMP"
        done < "$USERS_FILE"
    fi
    $BB mv "$USERS_TMP" "$USERS_FILE"
    if [ -s "$USERS_FILE" ]; then rm -f /lmepisowifi/hotspot_data/.users_empty 2>/dev/null; else : > /lmepisowifi/hotspot_data/.users_empty 2>/dev/null; busybox sync 2>/dev/null; fi
}

# ── users.txt / income.env crash-safety: 2-generation backup + validated restore ──
# Refreshed every 5 min (see LAST_SNAPSHOT in the main loop), right after
# sync_to_persistent_db, and also once right after boot. Alternates between
# the "_backup_a"/"_backup_b" generations (tracked by a tiny "_backup_gen"
# marker) so a crash mid-write to one generation still leaves the other,
# already-durable, copy intact. Skipped when the source is empty so a
# genuinely empty hotspot (or a bad read) never overwrites a good backup
# with nothing. Callers are expected to run `sync` right after this so the
# new generation is actually durable, not just renamed in the page cache.
_backup_rotate() {
    # $1=source $2=backup_a $3=backup_b $4=gen_marker
    local src="$1" a="$2" b="$3" genf="$4" gen target
    ! type _flash_room >/dev/null 2>&1 || _flash_room || return 1
    [ -s "$src" ] || return 0
    gen=$($BB cat "$genf" 2>/dev/null)
    if [ "$gen" = "a" ]; then target="$b"; gen="b"; else target="$a"; gen="a"; fi
    $BB cp "$src" "${target}.tmp" 2>/dev/null \
        && $BB mv "${target}.tmp" "$target" 2>/dev/null \
        && printf '%s' "$gen" > "$genf" 2>/dev/null
}
backup_users_file()  { _backup_rotate "$USERS_FILE"  "$USERS_BACKUP_A"  "$USERS_BACKUP_B"  "$USERS_BACKUP_GEN"; }
backup_income_file() { _backup_rotate "$INCOME_FILE" "$INCOME_BACKUP_A" "$INCOME_BACKUP_B" "$INCOME_BACKUP_GEN"; }

# Validates and restores one users.txt backup candidate. Only lines that
# look like genuine entries (real MAC, active/paused status, numeric
# remaining/total with remaining > 0) are kept — a half-written or
# otherwise mangled backup can't graft garbage sessions onto a fresh boot.
_restore_users_candidate() {
    local candidate="$1" tmp valid=0 mac status remaining total fmt
    [ -s "$candidate" ] || return 1
    tmp="${USERS_FILE}.restore_tmp"
    > "$tmp"
    while read -r mac status remaining total fmt; do
        [ -n "$mac" ] || continue
        printf '%s' "$mac" | $BB grep -qE '^[0-9a-f:]{17}$' || continue
        case "$status" in active|paused) ;; *) continue ;; esac
        printf '%s' "$remaining" | $BB grep -qE '^[0-9]+$' || continue
        printf '%s' "$total"     | $BB grep -qE '^[0-9]+$' || continue
        [ "$remaining" -gt 0 ] || continue
        echo "$mac $status $remaining $total $fmt" >> "$tmp"
        valid=1
    done < "$candidate"
    if [ "$valid" = "1" ]; then
        $BB mv "$tmp" "$USERS_FILE" 2>/dev/null && return 0
    fi
    $BB rm -f "$tmp" 2>/dev/null
    return 1
}

# Validates and restores one income.env backup candidate — must contain a
# genuine INCOME_TOTAL assignment to be trusted.
_restore_income_candidate() {
    local candidate="$1"
    [ -s "$candidate" ] || return 1
    $BB grep -qE '^INCOME_TOTAL=' "$candidate" 2>/dev/null || return 1
    $BB cp "$candidate" "$INCOME_FILE" 2>/dev/null
}

# Boot-time safety net: if users.txt/income.env is missing or 0 bytes but a
# backup generation has valid data, restore it before anything else reads
# the file, so paused/active sessions and income totals resume normally
# instead of every user/every counter starting over at zero. Tries the
# most-recently-written generation first, falls back to the other one if
# that one is missing or fails validation.
_restore_from_backup() {
    # $1=label $2=live_file $3=backup_a $4=backup_b $5=gen_marker $6=validate_fn
    local label="$1" live="$2" a="$3" b="$4" genf="$5" validate="$6" gen first second
    [ -s "$live" ] && return 0
    gen=$($BB cat "$genf" 2>/dev/null)
    if [ "$gen" = "a" ]; then first="$a"; second="$b"; else first="$b"; second="$a"; fi
    if "$validate" "$first"; then
        logger -t lmehspt "$label restored from backup ($first) after empty/missing file at boot" 2>/dev/null
        return 0
    fi
    if "$validate" "$second"; then
        logger -t lmehspt "$label restored from backup ($second) after empty/missing file at boot" 2>/dev/null
        return 0
    fi
    logger -t lmehspt "$label empty/missing at boot and no valid backup found" 2>/dev/null
    return 1
}
restore_users_file_from_backup()  {
    # If the last guarded write to USERS_FILE deliberately left it empty
    # (see the marker comment in _users_file_replace_excl above) and it's
    # still empty now, that's the expected "no active/paused users right
    # now" state - e.g. the sole remaining user just ran out of time. Don't
    # restore over it: backup_users_file() only refreshes the backup every
    # 5 minutes (skipping entirely while the source is empty, by design -
    # see _backup_rotate), so for up to that whole window the backup still
    # holds the user's last non-empty snapshot (say "3 minutes remaining").
    # Without this check, this function - called every ~1s - would restore
    # that stale snapshot right back, making an already-expired user's time
    # appear to come back.
    # The marker is next to users.txt, so it also counts after a reboot: used-up time does not come back then either. A commit that leaves
    # somebody in the file removes it. (/tmp: the marker of the version before, right after an update.)
    if [ ! -s "$USERS_FILE" ]; then { [ -e /lmepisowifi/hotspot_data/.users_empty ] || [ -e /tmp/hotspot_users_empty_expected ]; } && return 0; fi
    _restore_from_backup "users.txt"   "$USERS_FILE"  "$USERS_BACKUP_A"  "$USERS_BACKUP_B"  "$USERS_BACKUP_GEN"  _restore_users_candidate
}
restore_income_file_from_backup() { _restore_from_backup "income.env"  "$INCOME_FILE" "$INCOME_BACKUP_A" "$INCOME_BACKUP_B" "$INCOME_BACKUP_GEN" _restore_income_candidate; }

# data_balances.txt (data-based rates, spec 3.8, 8.1 row 4; the writer side, backup_data_file, is in datalib.sh). Rows: MAC REMAIN TOTAL LASTMODE.
# Keeps only a real MAC, a numeric REMAIN > 0 and a numeric TOTAL (raised to REMAIN if lower); a LASTMODE other than time|data is written as data.
_restore_data_candidate() {
    local candidate="$1" tmp
    [ -s "$candidate" ] || return 1
    tmp="${DATA_FILE}.restore_tmp"
    $BB awk '
        length($1) == 17 && $1 ~ /^[0-9a-f:]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ && ($2 + 0) > 0 {
            t = $3; if (($3 + 0) < ($2 + 0)) t = $2
            lm = ($4 == "time" || $4 == "data") ? $4 : "data"
            print $1 " " $2 " " t " " lm
        }' "$candidate" > "$tmp" 2>/dev/null
    if [ -s "$tmp" ] && $BB mv "$tmp" "$DATA_FILE" 2>/dev/null; then
        $BB chmod 600 "$DATA_FILE" 2>/dev/null
        return 0
    fi
    $BB rm -f "$tmp" 2>/dev/null
    return 1
}
# Same marker rule as restore_users_file_from_backup: a data file the last guarded write left empty on purpose (the last balance ran out) is not
# restored over. A box that never had a data balance has no backup file and nothing happens here, not even a log line (A-12). The restore runs
# under DATA_LOCK (bounded) so it cannot race a grant that is creating the file; the lock is DATA_LOCK only, never _lock.
restore_data_file_from_backup() {
    [ "$DATA_LIB_OK" = "1" ] || return 0
    [ -s "$DATA_FILE" ] && return 0
    [ -f "$DATA_BACKUP_A" ] || [ -f "$DATA_BACKUP_B" ] || return 0
    [ -e "$DATA_EMPTY_MARK" ] && return 0
    local _tk=0
    _data_lock_held || { data_lock 20 || return 0; _tk=1; }       # D-38: taken unless this process already holds it
    _restore_from_backup "data_balances.txt" "$DATA_FILE" "$DATA_BACKUP_A" "$DATA_BACKUP_B" "$DATA_BACKUP_GEN" _restore_data_candidate
    _data_unlock_if "$_tk"
    return 0
}

# ============================================================

# Normalise a tc rate string to always use bit-based units understood by tc.
# Handles: bare m/k/g → mbit/kbit/gbit; mbps/kbps/gbps → *bit (*8);
# already-correct forms (mbit, kbit, gbit, bit) pass through unchanged.
_norm_rate() {
    local r="$1"
    case "$r" in
        # Already correct
        *bit|*bit) echo "$r"; return ;;
        # Bytes-per-second variants → convert to bits
        *[Mm][Bb][Pp][Ss]) r="${r%????}"; r="$(( r * 8 ))mbit" ;;
        *[Kk][Bb][Pp][Ss]) r="${r%????}"; r="$(( r * 8 ))kbit" ;;
        *[Gg][Bb][Pp][Ss]) r="${r%????}"; r="$(( r * 8 ))gbit" ;;
        # Bare suffix shortcuts
        *[Mm]) r="${r%?}mbit" ;;
        *[Kk]) r="${r%?}kbit" ;;
        *[Gg]) r="${r%?}gbit" ;;
    esac
    echo "$r"
}

# The hotspot's network, from PORTAL_IP (or $1) and PORTAL_BITS. Sets PG_BITS, PG_MASK, PG_SIZE, PG_AB (first two octets), PG_BASE (last two
# octets of the network address as one number) and PG_NET ("10.0.0.0/24"). A client is counted by its position in the network, 1 .. PG_SIZE-2.
# Only 22 to 24 exist, so everything happens in the last two octets (and in numbers that every shell can handle).
portal_geom() {
    local _a _b _c _d
    IFS=. read -r _a _b _c _d <<EOT
${1:-$PORTAL_IP}
EOT
    case "$PORTAL_BITS" in
        22) PG_BITS=22; PG_MASK=255.255.252.0; PG_SIZE=1024 ;;
        23) PG_BITS=23; PG_MASK=255.255.254.0; PG_SIZE=512 ;;
        *)  PG_BITS=24; PG_MASK=255.255.255.0; PG_SIZE=256 ;;
    esac
    PG_AB="$_a.$_b"
    PG_BASE=$(( (${_c:-0} * 256 + ${_d:-0}) / PG_SIZE * PG_SIZE ))
    PG_NET="$PG_AB.$(( PG_BASE / 256 )).$(( PG_BASE % 256 ))/$PG_BITS"
}
# Address at a position (after portal_geom)
portal_ip_at() { printf '%s.%s.%s' "$PG_AB" "$(( (PG_BASE + $1) / 256 ))" "$(( (PG_BASE + $1) % 256 ))"; }

# A primary coin slot with a MAC but without an address (a shipped entry that was edited before the hotspot's first start) cannot be used: the
# portal says "Selected coin slot is unavailable". Gives it the lowest free address between the gateway and the DHCP range, and saves it.
nodemcu_fix_ip() {
    [ -n "$NODEMCU_MAC" ] && [ -z "$NODEMCU_IP" ] || return 0
    local _used=" " _p _a _b _c _d _f
    portal_geom
    IFS=. read -r _a _b _c _d <<EOT
$PORTAL_IP
EOT
    [ -f "$NODEMCU_EXTRA_FILE" ] && _used=" $($BB awk -F'|' '$3 != "" { printf "%s ", $3 }' "$NODEMCU_EXTRA_FILE")"
    _p=$(( ${_c:-0} * 256 + ${_d:-0} - PG_BASE + 1 ))
    while [ "$_p" -lt "${DHCP_START:-5}" ]; do
        _a=$(portal_ip_at "$_p"); _p=$((_p + 1))
        case "$_used" in *" $_a "*) continue ;; esac
        NODEMCU_IP=$_a; break
    done
    [ -n "$NODEMCU_IP" ] || return 0
    for _f in /lmepisowifi/globals.env /tmp/coin_config.env; do
        [ -f "$_f" ] || continue
        { $BB grep -v '^NODEMCU_IP=' "$_f"; printf 'NODEMCU_IP="%s"\n' "$NODEMCU_IP"; } > "$_f.tmp" 2>/dev/null && $BB mv "$_f.tmp" "$_f"
    done
    logger -t lmehspt "coin slot 1 had no address: it is $NODEMCU_IP now" 2>/dev/null
}

format_mac() {
    printf '%s' "$1" | tr -d ':' | tr 'A-F' 'a-f' | \
        sed 's/\(..\)\(..\)\(..\)\(..\)\(..\)\(..\)/\1:\2:\3:\4:\5:\6/'
}
iface_in_bridge() {
    [ -e "/sys/class/net/$HOTSPOT_BR/brif/$1" ]      # no program: this runs every second for every interface
}
is_whitelisted() {
    [ -f "$WHITELIST_FILE" ] || return 1
    local raw
    raw=$(printf '%s' "$1" | tr -d ':' | tr 'A-F' 'a-f')
    $BB grep -qi "^${raw}$" "$WHITELIST_FILE"
}

# DNS watchdog: monitors and recovers name resolution when loopback resolver fails
# In the background and one at a time: without internet each nslookup waits 10 s (2 minutes with the vendor's busybox). The hotspot's loop called it
# every minute and stood still for that time: nobody whose time was over was cut off, and coins were not counted. A process of its own name, so that
# nothing takes it for a second hotspot.
check_and_fix_dns() {
    local _dcp=""; { read -r _dcp < /tmp/hotspot_dnscheck.pid; } 2>/dev/null
    [ -n "$_dcp" ] && kill -0 "$_dcp" 2>/dev/null && return 0
    $BB ash -c '
        "$0" nslookup google.com >/dev/null 2>&1 || "$0" nslookup pool.ntp.org >/dev/null 2>&1 || {
            # Not resolving. Use public DNS servers first and keep loopback as fallback, unless that was done already
            "$0" grep -q "1.1.1.1" /etc/resolv.conf 2>/dev/null || {
                [ -f /etc/resolv.conf.bak ] || cp /etc/resolv.conf /etc/resolv.conf.bak
                printf "nameserver 1.1.1.1\nnameserver 8.8.8.8\nnameserver 127.0.0.1\nnameserver ::1\n" > /etc/resolv.conf
            }
        }' "$BB" >/dev/null 2>&1 </dev/null &
    echo $! > /tmp/hotspot_dnscheck.pid
}



# ── WAN port safety check ────────────────────────────────────────────────────
# PON_MODE=0 (RJ45 Ethernet WAN) puts the vendor WAN on one of the RJ45 LAN
# ports, picked by WAN_PHY_PORT:
#     WAN_PHY_PORT 0 = ge1 (LAN1, eth0.2.0)    1 = ge2 (LAN2, eth0.3.0)
#                  2 = ge3 (LAN3, eth0.4.0)    3 = ge4 (LAN4, eth0.5.0)
# GPON / EPON / Fiber-Ethernet (PON_MODE 1/2/3) use WAN_PHY_PORT=5 (the PON
# port), so no LAN port is claimed there.
#
# A claimed port belongs to the vendor WAN stack. Binding it into the hotspot
# bridge, "releasing" it back to br0, or counting it as "missing from the
# bridge" in the watchdog makes this script and the system fight over it
# forever. Everything that binds / releases / waits on HOTSPOT_INTERFACES goes
# through hotspot_ifaces() so the claimed port is skipped. The configured
# HOTSPOT_INTERFACES list itself is never rewritten: the port rejoins the
# hotspot by itself if the WAN is moved back to fiber.
#
# Assumes the vendor's default identity PORT_REMAPPING (phy port N == LAN(N+1)).
# Keep wan_claimed_lan_iface() in sync with the copy in www2/cgi-bin/hotspot.cgi.
WAN_CLAIM_IF=""
WAN_CLAIM_TS=-1000

_wan_mib_val() {
    # `mib get X` prints "X=v" on some builds and a padded "X      = v" on
    # others — keep what follows the first '=' and drop all whitespace.
    mib get "$1" 2>/dev/null | $BB grep '=' | $BB head -1 | $BB cut -d= -f2- | $BB tr -d ' \t\r\n'
}

# Prints the LAN-port netdev (eth0.N.0) the vendor WAN has claimed, or nothing.
wan_claimed_lan_iface() {
    local _pm _pp
    _pm=$(_wan_mib_val PON_MODE)
    [ "$_pm" = "0" ] || return 0
    _pp=$(_wan_mib_val WAN_PHY_PORT)
    case "$_pp" in
        0|1|2|3) echo "eth0.$((_pp + 2)).0" ;;
    esac
    return 0
}

# Re-evaluates WAN_CLAIM_IF. `mib get` forks, so this is throttled to once per
# 15s unless called with "force". Must run in the calling shell (NOT inside a
# $(...)) for the cached value to stick.
refresh_wan_claim() {
    local _up _now _new
    read -r _up _ < /proc/uptime 2>/dev/null
    _now=${_up%%.*}
    case "$_now" in ''|*[!0-9]*) _now=0 ;; esac
    if [ "$1" != "force" ] && [ $((_now - WAN_CLAIM_TS)) -ge 0 ] && [ $((_now - WAN_CLAIM_TS)) -lt 15 ]; then
        return 0
    fi
    WAN_CLAIM_TS=$_now
    _new=$(wan_claimed_lan_iface)
    if [ "$_new" != "$WAN_CLAIM_IF" ]; then
        if [ -n "$_new" ]; then
            logger -t lmehspt "WAN runs on RJ45 port $_new (PON_MODE=0) - leaving it out of the hotspot bridge" 2>/dev/null
        elif [ -n "$WAN_CLAIM_IF" ]; then
            logger -t lmehspt "$WAN_CLAIM_IF is no longer the WAN port - hotspot may bind it again" 2>/dev/null
        fi
        WAN_CLAIM_IF="$_new"
    fi
}

# HOTSPOT_INTERFACES minus the port the vendor WAN has claimed (pure; reads the
# cached WAN_CLAIM_IF only).
hotspot_ifaces() {
    local _i _out=""
    for _i in $HOTSPOT_INTERFACES; do
        [ -n "$WAN_CLAIM_IF" ] && [ "$_i" = "$WAN_CLAIM_IF" ] && continue
        _out="$_out $_i"
    done
    echo $_out
}

# ── WAN-profile default route ────────────────────────────────────────────────
# Prints the vendor WAN-profile netdev (nas0_N / pppN — what ATM_VC_TBL brings
# up) that currently carries a default route, or nothing. While one does, it
# owns the default route and the br0 fallback below must not touch it.
wanprofile_default_iface() {
    local _dev
    _dev=$(ip route show default 2>/dev/null \
        | $BB awk '{ for (i = 1; i < NF; i++) if ($i == "dev") print $(i + 1) }' \
        | $BB grep -E '^(nas|ppp)[0-9]' | $BB head -1)
    [ -n "$_dev" ] && echo "$_dev"
    return 0
}

# ── SDK startup gate ─────────────────────────────────────────────────────────
# The Realtek SDK's `startup` program ("startup&", launched from
# /etc/init.d/rc22 or rc32 — i.e. BEFORE rc35, where this project's boot
# scripts are invoked) is what applies the MIB at boot. It runs strictly in
# sequence: LAN ports (eth0.N.0) -> WAN -> each radio (iwpriv set_mib for
# SSID/auth/crypto, `ifconfig wlanX up`, then `brctl addif br0 wlanX`) ->
# everything else (firewall, daemons, IPv6, ...), and its main() ends with
# pthread_exit(), so the process is gone exactly when ALL of that is done.
# Because the SDK itself is what puts the LAN ports and radios into br0, moving
# anything between bridges while it is still running races it: it can
# re-enslave a port we just moved, or we move a radio that is about to be
# configured. That is why we wait on the process itself — not on a proxy such
# as "is X in br0 yet", "has monitord started" or "has wlan0-vap0 appeared",
# each of which turns true well before the setup is really finished.
#
# If `startup` is not running (already finished, or never present) this is a
# no-op, so a runtime hotspot restart never waits.
#
# NOTE: www2/sh/repurposeaswan.sh carries its own copy of this gate (it is a
# standalone daemon and cannot source this file) — keep the two in sync.
SDK_STARTUP_WAIT_MAX=300   # hard cap in seconds; we proceed anyway after this
SDK_STARTUP_WAITED=0       # seconds the last wait_for_sdk_startup() spent waiting

sdk_startup_running() {
    $BB pidof startup >/dev/null 2>&1
}

# Returns 0 once `startup` is not running (it already was, or it finished while
# we waited); 1 if it was still running when the cap expired — we then proceed
# anyway rather than leave the hotspot dead behind a hung SDK.
wait_for_sdk_startup() {
    SDK_STARTUP_WAITED=0
    sdk_startup_running || return 0
    logger -t lmehspt "SDK startup (MIB + interface setup) still running - waiting before touching bridge membership" 2>/dev/null
    while sdk_startup_running; do
        if [ "$SDK_STARTUP_WAITED" -ge "$SDK_STARTUP_WAIT_MAX" ]; then
            logger -t lmehspt "SDK startup still running after ${SDK_STARTUP_WAIT_MAX}s - continuing anyway" 2>/dev/null
            return 1
        fi
        sleep 1
        SDK_STARTUP_WAITED=$((SDK_STARTUP_WAITED + 1))
    done
    logger -t lmehspt "SDK startup finished after ${SDK_STARTUP_WAITED}s" 2>/dev/null
    return 0
}

# True while <iface> is a real, administratively-UP netdev that has not been
# enslaved yet: i.e. the SDK is somewhere between `ifconfig X up` and
# `brctl addif br0 X`. Deliberately NOT "awaiting": an interface already in br0
# or in the hotspot bridge, one that is down (a disabled radio/SSID never joins
# br0), one that does not exist, and a port repurposeaswan.sh has taken out of
# br0 as a routed WAN.
iface_awaiting_bridge() {
    local _if="$1" _fl
    [ -d "/sys/class/net/$_if" ] || return 1
    [ -d "/sys/class/net/br0/brif/$_if" ] && return 1
    [ -d "/sys/class/net/$HOTSPOT_BR/brif/$_if" ] && return 1
    read -r _fl < "/sys/class/net/$_if/flags" 2>/dev/null || return 1
    [ $((_fl & 1)) -eq 1 ] || return 1      # IFF_UP
    $BB grep -qx "$_if" /tmp/repurpose_active 2>/dev/null && return 1
    return 0
}

wait_for_wlan_ready() {
    local max_wait waited=0 pending=0 _if

    # 1. Wait for the SDK to finish applying the MIB and setting up every
    #    interface. Everything below (and everything after this function —
    #    cleanup_old_hotspot / setup_network move ports between br0 and the
    #    hotspot bridge) only runs once that is true.
    if wait_for_sdk_startup; then
        max_wait=20
    else
        max_wait=90     # SDK hung past the cap: give stragglers longer
    fi

    # 2. Read the vendor-WAN port claim only now: PON_MODE / WAN_PHY_PORT are
    #    MIB values that decide which port is left out of the hotspot bridge.
    refresh_wan_claim force

    # No interfaces configured (or every one is the vendor's RJ45 WAN port) —
    # nothing to wait for.
    [ -z "$(hotspot_ifaces)" ] && return

    # 3. Belt and braces, only if we actually had to wait on the SDK (so its
    #    interface setup JUST ended): confirm each hotspot interface that came
    #    up has landed in a bridge, bounded so a port that never joins can't
    #    stall boot. When startup was already done before we looked there is
    #    nothing to race, so this is skipped.
    if [ "$SDK_STARTUP_WAITED" -gt 0 ]; then
        while [ "$waited" -lt "$max_wait" ]; do
            pending=0
            for _if in $(hotspot_ifaces); do
                if iface_awaiting_bridge "$_if"; then
                    pending=1
                    break
                fi
            done
            [ "$pending" -eq 0 ] && break
            sleep 1
            waited=$((waited + 1))
        done
        if [ "$pending" -eq 1 ]; then
            logger -t lmehspt "hotspot interface(s) still not in br0 ${max_wait}s after SDK startup ended - continuing" 2>/dev/null
        fi
    fi

    # Settle: VAP MIBs and ebtables portmapping rules finish shortly
    # after the radios join br0 (~1-2s on both firmwares).
    sleep 2

    # Only seed the br0 fallback default route when no vendor WAN profile
    # (nas0_N / pppN) already carries one — otherwise this steals the default
    # route from the real uplink.
    if [ -z "$(wanprofile_default_iface)" ]; then
        ip route add default via "$(resolve_br0_gateway)" dev br0 2>/dev/null
    fi
}

# ── Primary NodeMCU (#1) firewall isolation ────────────────────────────────
# Same re-entrant mark-file idea as apply_extra_nodemcu_fw below, for the
# primary. Without it the primary's FORWARD DROP was inserted once by
# setup_firewall and only ever removed by address, so a primary whose IP moved
# (DHCP pool re-pack, gateway change) or was deleted left its old rule behind
# and a re-pack never covered the new address until the next full restart.
NODEMCU_PRIMARY_FW_MARK="/tmp/hotspot_nodemcu_primary.mark"
apply_primary_nodemcu_fw() {
    if [ -f "$NODEMCU_PRIMARY_FW_MARK" ]; then
        while IFS= read -r _old_ip; do
            [ -n "$_old_ip" ] && iptables -t filter -D FORWARD -d "$_old_ip" -j DROP 2>/dev/null
        done < "$NODEMCU_PRIMARY_FW_MARK"
    fi
    : > "$NODEMCU_PRIMARY_FW_MARK"
    [ -n "$NODEMCU_IP" ] || return 0
    # Also sweep any untracked copy (inserted by a version without the mark
    # file) so exactly one rule is left for the current address.
    while iptables -t filter -D FORWARD -d "$NODEMCU_IP" -j DROP 2>/dev/null; do :; done
    iptables -t filter -I FORWARD -d "$NODEMCU_IP" -j DROP 2>/dev/null \
        && printf '%s\n' "$NODEMCU_IP" >> "$NODEMCU_PRIMARY_FW_MARK"
}

# Drop the kernel's cached ARP entry for every NodeMCU address. coin_result.sh's
# Guard 2 trusts /proc/net/arp, so an entry cached for an address that now
# belongs to a different unit would reject that unit's coin POSTs with "MAC
# mismatch" until it aged out.
flush_nodemcu_arp() {
    _fl_ips="$NODEMCU_IP"
    if [ -f "$NODEMCU_EXTRA_FILE" ]; then
        _fl_ips="$_fl_ips $($BB awk -F'|' '$1 ~ /^[0-9]+$/ && $3 != "" {printf "%s ", $3}' "$NODEMCU_EXTRA_FILE")"
    fi
    for _fl_ip in $_fl_ips; do
        ip neigh del "$_fl_ip" dev "$HOTSPOT_BR" 2>/dev/null
        $BB arp -d "$_fl_ip" 2>/dev/null
    done
}

# Run after anything that may have changed a NodeMCU address (DHCP range save,
# gateway move): re-point the DROP isolation at the CURRENT addresses, flush
# stale ARP, then kick ONLY the units whose address actually moved (hotspot.cgi's
# _dhcp_renormalize_ips lists their MACs in NODEMCU_MOVED_FILE). Units that kept
# their IP are left alone, so a DNS-only save no longer bounces every coin slot.
NODEMCU_MOVED_FILE="/tmp/hotspot_nodemcu_moved"
# Exists = hotspot/nodemcu_portal.sh must check which portal address every NodeMCU has (.todo: units that still wait).
NODEMCU_PORTAL_FLAG="/tmp/hotspot_nodemcu_portal.flag"
nodemcu_apply_moves() {
    apply_primary_nodemcu_fw
    apply_extra_nodemcu_fw
    flush_nodemcu_arp
    [ -f "$NODEMCU_MOVED_FILE" ] || return 0
    while IFS= read -r _mv_mac; do
        [ -n "$_mv_mac" ] && kick_sta_mac "$_mv_mac"
    done < "$NODEMCU_MOVED_FILE"
    rm -f "$NODEMCU_MOVED_FILE"
}

# ── Extra NodeMCU coin-acceptor firewall isolation ─────────────────────────
# Applies the same "unreachable except via the router's own proxy scripts"
# FORWARD DROP the primary NodeMCU gets (see setup_firewall/cleanup_old_hotspot
# below) to every additional unit in NODEMCU_EXTRA_FILE. Re-entrant: always
# tears down whatever it applied last time (via the .mark file, same idea as
# hotspot_lan_isolate.mark below) before re-reading the current file, so
# edits/removals take effect cleanly on re-run without orphaned rules. Called
# both from setup_firewall and from the watchdog's hot-reload tick.
NODEMCU_EXTRA_FW_MARK="/tmp/hotspot_nodemcu_extra.mark"
apply_extra_nodemcu_fw() {
    if [ -f "$NODEMCU_EXTRA_FW_MARK" ]; then
        while IFS= read -r _old_ip; do
            [ -n "$_old_ip" ] && iptables -t filter -D FORWARD -d "$_old_ip" -j DROP 2>/dev/null
        done < "$NODEMCU_EXTRA_FW_MARK"
    fi
    : > "$NODEMCU_EXTRA_FW_MARK"
    [ -f "$NODEMCU_EXTRA_FILE" ] || return 0
    while IFS='|' read -r _nid _ntitle _nip _nmac _nport _npsk _nen; do
        case "$_nid" in ''|*[!0-9]*) continue ;; esac
        [ "${_nen:-1}" = "1" ] || continue
        [ -n "$_nip" ] || continue
        iptables -t filter -I FORWARD -d "$_nip" -j DROP 2>/dev/null
        printf '%s\n' "$_nip" >> "$NODEMCU_EXTRA_FW_MARK"
    done < "$NODEMCU_EXTRA_FILE"
}

# ── Hotspot client isolation ────────────────────────────────────────────────
# Blocks client-to-client traffic within the hotspot bridge (see
# HOTSPOT_ISOLATE in defaults.env for the full rationale) without touching
# client → router or client → WAN traffic, which never goes port-to-port
# within this bridge in the first place. Re-entrant like
# apply_extra_nodemcu_fw above: always tears down whatever it applied last
# time (via the mark file) before deciding whether to re-apply, so a
# changed HOTSPOT_BR or toggled-off state never leaves orphaned rules.
HOTSPOT_ISOLATE_FW_MARK="/tmp/hotspot_isolate.mark"

teardown_hotspot_isolate() {
    if [ -f "$HOTSPOT_ISOLATE_FW_MARK" ]; then
        while IFS='|' read -r _tool _a _b; do
            [ -n "$_tool" ] || continue
            case "$_tool" in
                ebtables) ebtables -D FORWARD --logical-in "$_a" --logical-out "$_a" -j DROP 2>/dev/null ;;
                physdev)  iptables -t filter -D FORWARD -m physdev --physdev-in "$_a" --physdev-out "$_b" -j DROP 2>/dev/null ;;
            esac
        done < "$HOTSPOT_ISOLATE_FW_MARK"
    fi
    : > "$HOTSPOT_ISOLATE_FW_MARK"
}

apply_hotspot_isolate() {
    teardown_hotspot_isolate
    case "${HOTSPOT_ISOLATE:-1}" in
        1|yes|true) ;;
        *) return 0 ;;
    esac
    if (ebtables --version >/dev/null 2>&1 || $BB ebtables --version >/dev/null 2>&1) \
        && ebtables -I FORWARD 1 --logical-in $HOTSPOT_BR --logical-out $HOTSPOT_BR -j DROP 2>/dev/null \
        && ebtables -L FORWARD 2>/dev/null | $BB grep -q "$HOTSPOT_BR"; then
        # Inserted at position 1, not appended: this chain also carries
        # several vendor jump-targets (wlan_block, ISOLATION_MAP, etc.)
        # that are empty today but, if ever populated, could ACCEPT a
        # frame before it reaches an appended rule — ebtables (like
        # iptables) stops evaluating a chain the moment something gives a
        # terminating verdict. Confirmed via -L, not just a clean exit
        # code — some ebtables ports parse --version fine but silently
        # reject or no-op --logical-in/--logical-out.
        printf 'ebtables|%s|\n' "$HOTSPOT_BR" >> "$HOTSPOT_ISOLATE_FW_MARK"
        return 0
    fi
    # ebtables missing, or present but this build doesn't actually honor
    # --logical-in/--logical-out — fall back to enumerating the bridge's
    # current member ports (same /sys/class/net/*/brif walk
    # cleanup_old_hotspot uses below) and blocking every ordered pair via
    # physdev. O(n^2) rules, but n is a handful of wifi/eth ports, never more.
    _hi_ports=""
    for ifpath in /sys/class/net/"$HOTSPOT_BR"/brif/*; do
        [ -e "$ifpath" ] || continue
        _hi_ports="$_hi_ports $($BB basename "$ifpath")"
    done
    for _hi_a in $_hi_ports; do
        for _hi_b in $_hi_ports; do
            [ "$_hi_a" = "$_hi_b" ] && continue
            iptables -t filter -I FORWARD 1 -m physdev --physdev-in "$_hi_a" --physdev-out "$_hi_b" -j DROP 2>/dev/null \
                && printf 'physdev|%s|%s\n' "$_hi_a" "$_hi_b" >> "$HOTSPOT_ISOLATE_FW_MARK"
        done
    done
}

cleanup_old_hotspot() {
    # Data-based rates (spec 3.7, 8.1 rows 14 and 16; part 7 R1, R2c, R4): before any rule or class is removed, hold, snapshot every running data
    # session, flush, and stop the metering loop (so a second one never runs beside the next start's). DATA_ACTIVE_FILE is KEPT: the sessions
    # resume with the hotspot (restore_fw_sessions / restore_qos_sessions re-create their rules and classes at start). Bounded waits, no _lock
    # (a caller such as hotspot.cgi may hold it). Nothing happens on a box with no running data session and no meter.
    if [ "$DATA_LIB_OK" = "1" ] && { [ -s "$DATA_ACTIVE_FILE" ] || [ -f "$DATA_METER_PID" ]; }; then
        data_stop_prepare
    fi
    refresh_wan_claim
    _qos_del_upload_roots
    $BB rm -f "$QOS_WAN_FILE" 2>/dev/null
    for iface in $(hotspot_ifaces); do
        tc qdisc del dev "$iface" root 2>/dev/null
    done
    teardown_anti_tether 2>/dev/null
    _qos_catchall_mark_del
    [ -f /tmp/hotspot_watchdog.pid ] && { kill -9 "$(cat /tmp/hotspot_watchdog.pid)" 2>/dev/null; rm -f /tmp/hotspot_watchdog.pid; }
    _qos_user_marks_del             # after the watchdog is gone, which puts marks back
    MY_PID=$$
    for pid in $($BB ps ww | $BB grep "run_test.sh" | $BB grep -v grep | $BB awk '{print $1}'); do
        [ "$pid" -ne "$MY_PID" ] && kill -9 "$pid" 2>/dev/null
    done
    [ -f /tmp/hotspot_dhcp.pid ] && { kill -9 "$(cat /tmp/hotspot_dhcp.pid)" 2>/dev/null; rm -f /tmp/hotspot_dhcp.pid; }
    for pid in $($BB ps ww | $BB grep "hotspot_dhcp.conf" | $BB grep -v grep | $BB awk '{print $1}'); do kill -9 "$pid" 2>/dev/null; done
    for pid in $($BB ps ww| $BB grep "httpd" | $BB grep -v grep | $BB grep -F "$PORTAL_IP:$PORTAL_PORT" | $BB awk '{print $1}'); do kill -9 "$pid" 2>/dev/null; done
    
    # Kill any spawned ntpd instances for this hotspot to prevent orphaned processes
    for pid in $($BB ps ww | $BB grep "ntpd -S" | $BB grep -v grep | $BB awk '{print $1}'); do
        kill -9 "$pid" 2>/dev/null
    done

    iptables -t filter -D FORWARD -i $HOTSPOT_BR -j HOTSPOT_FWD 2>/dev/null
    iptables -t filter -F HOTSPOT_FWD 2>/dev/null
    iptables -t filter -X HOTSPOT_FWD 2>/dev/null
    iptables -t nat -D PREROUTING -i $HOTSPOT_BR -j HOTSPOT 2>/dev/null
    _cleanup_subnet=$(cat /tmp/hotspot_subnet.mark 2>/dev/null)
    [ -z "$_cleanup_subnet" ] && { portal_geom "${PORTAL_IP:-192.168.99.1}"; _cleanup_subnet="$PG_NET"; }
    iptables -t nat -D POSTROUTING -s "$_cleanup_subnet" -j MASQUERADE 2>/dev/null
    rm -f /tmp/hotspot_subnet.mark
    iptables -t nat -F HOTSPOT 2>/dev/null
    iptables -t nat -X HOTSPOT 2>/dev/null
    iptables -t filter -D FORWARD -d $NODEMCU_IP -j DROP 2>/dev/null
    if [ -f "$NODEMCU_PRIMARY_FW_MARK" ]; then
        while IFS= read -r _old_ip; do
            [ -n "$_old_ip" ] && iptables -t filter -D FORWARD -d "$_old_ip" -j DROP 2>/dev/null
        done < "$NODEMCU_PRIMARY_FW_MARK"
        : > "$NODEMCU_PRIMARY_FW_MARK"
    fi
    if [ -f "$NODEMCU_EXTRA_FW_MARK" ]; then
        while IFS= read -r _old_ip; do
            [ -n "$_old_ip" ] && iptables -t filter -D FORWARD -d "$_old_ip" -j DROP 2>/dev/null
        done < "$NODEMCU_EXTRA_FW_MARK"
    fi
    iptables -t filter -D INPUT -p tcp --dport $PORTAL_PORT -m state --state NEW -m comment --comment "lmehspt_ratelimit" -j DROP 2>/dev/null
    iptables -t filter -D INPUT -p tcp --dport $PORTAL_PORT -m state --state NEW -j DROP 2>/dev/null
    iptables -t filter -D INPUT -p tcp --dport $PORTAL_PORT -m state --state NEW -m limit --limit 20/sec --limit-burst 40 -m comment --comment "lmehspt_ratelimit" -j ACCEPT 2>/dev/null
    iptables -t filter -D INPUT -p tcp --dport $PORTAL_PORT -m state --state NEW -m limit --limit 20/sec --limit-burst 40 -j ACCEPT 2>/dev/null
    _lan_isolate=$(cat /tmp/hotspot_lan_isolate.mark 2>/dev/null)
    [ -n "$_lan_isolate" ] && iptables -t filter -D FORWARD -i $HOTSPOT_BR -d "$_lan_isolate" -j DROP 2>/dev/null
    rm -f /tmp/hotspot_lan_isolate.mark
    for _priv_net in $LAN_ISOLATE_PRIVATE_NETS; do
        iptables -t filter -D FORWARD -i $HOTSPOT_BR -d "$_priv_net" -j DROP 2>/dev/null
    done
    teardown_hotspot_isolate
    iptables -t filter -D INPUT -i $HOTSPOT_BR -j HOTSPOT_SVC 2>/dev/null
    ip6tables -t filter -D INPUT -i $HOTSPOT_BR -j HOTSPOT_SVC 2>/dev/null
    iptables -t filter -D INPUT -i $HOTSPOT_BR -p tcp --dport $WWW2_PORT -j ACCEPT 2>/dev/null
    # Return hotspot-enslaved interfaces to br0 (the LAN bridge) BEFORE tearing
    # down the hotspot bridge. Without this, disabling the hotspot leaves the
    # wlan/eth ports orphaned in the (now removed) bridge and offline. We walk
    # the live bridge members so it works even if HOTSPOT_INTERFACES changed.
    refresh_wan_claim
    for ifpath in /sys/class/net/"$HOTSPOT_BR"/brif/*; do
        [ -e "$ifpath" ] || continue
        bm=$($BB basename "$ifpath")
        $BB brctl delif "$HOTSPOT_BR" "$bm" 2>/dev/null
        # The vendor's RJ45 WAN port must not be handed to br0 either.
        [ -n "$WAN_CLAIM_IF" ] && [ "$bm" = "$WAN_CLAIM_IF" ] && continue
        $BB brctl addif br0 "$bm" 2>/dev/null
        ifconfig "$bm" 0.0.0.0 up 2>/dev/null
    done
    # Belt-and-suspenders: also rebind anything still listed in the config.
    for iface in $(hotspot_ifaces); do
        $BB brctl delif "$HOTSPOT_BR" "$iface" 2>/dev/null
        $BB brctl addif br0 "$iface" 2>/dev/null
        ifconfig "$iface" 0.0.0.0 up 2>/dev/null
    done
    ifconfig $HOTSPOT_BR down 2>/dev/null
    $BB brctl delbr $HOTSPOT_BR 2>/dev/null
    rm -f /tmp/hotspot_dhcp.conf /tmp/udhcpd.leases

    # Restore original system DNS configuration if a backup exists
    [ -f /etc/resolv.conf.bak ] && { mv /etc/resolv.conf.bak /etc/resolv.conf 2>/dev/null; }
}

# Returns the interface to use as the hotspot upstream (upload direction).
# /tmp/repurpose_active is a shared registry (one interface per line) since
# multiple interfaces can be repurposed as DHCP-client WAN at once — but
# only ONE of them can meaningfully carry the real default route, so this
# picks whichever configured interface has its default-route flag set
# (/tmp/repurpose_defroute_<iface>; missing file = "1", which matches the
# old pre-multi-interface behaviour where the single repurposed WAN was
# always the default route). Falls back to br0 if none is flagged.
resolve_wan_int() {
    local rif flag
    if [ -f /tmp/repurpose_active ]; then
        while IFS= read -r rif; do
            [ -z "$rif" ] && continue
            flag=$($BB tr -d '\r\n' < "/tmp/repurpose_defroute_${rif}" 2>/dev/null)
            flag="${flag:-1}"
            if [ "$flag" = "1" ] && ip link show "$rif" >/dev/null 2>&1; then
                echo "$rif"; return
            fi
        done < /tmp/repurpose_active
    fi
    echo "$WAN_INT_DEFAULT"
}

# True when the root qdisc of $1 is ours (htb 1:), the implicit kernel default
# (handle 0:), or the stock vendor prio qdisc, i.e. attaching or replacing our
# shaper there clobbers nothing another component configured. False for a
# missing netdev and for anything else (a foreign htb/tbf/..., a prio with
# filters or a non-default priomap).
#
# The vendor stock prio: the Realtek WAN setup (libmib) puts "prio 1:" with 3
# bands on the WAN profile netdev (nas0_N). On the RTL9607C unit this was
# measured with NO filters, the default priomap, and it was not re-created
# within 120 s of deleting it. Without filters the band comes only from the
# packet priority (TOS), so replacing it loses strict priority for
# TOS-interactive packets and nothing else.
_qos_root_free() {
    local _q _n
    _q=$(tc qdisc show dev "$1" 2>/dev/null | $BB head -n 1)
    case "$_q" in
        *"qdisc htb 1: root"*|*" 0: root"*) return 0 ;;
    esac
    _n=$(echo $_q)    # unquoted: collapses the double spaces tc prints
    case "$_n" in
        "qdisc prio 1: root "*"bands 3 priomap 1 2 2 2 1 2 0 0 1 1 1 1 1 1 1 1"*)
            [ -z "$(tc filter show dev "$1" 2>/dev/null | $BB head -n 1)" ] && return 0
            ;;
    esac
    return 1
}

# Picks the netdev the upload shaper goes on. resolve_wan_int() answers the
# ROUTING question (repurposed WAN vs br0) and is unchanged; the shaper has to
# sit on the netdev the packets really LEAVE through. On a vendor WAN profile
# (nas0_N / pppN carrying the default route) that is the profile, not br0: on
# br0 the per-user upload class never matched and uploads ran unshaped.
#   repurposed WAN      -> that interface, as before (dedicated to the hotspot)
#   vendor WAN profile  -> that interface, SHARED (it also carries the router's
#                          own and non-hotspot traffic; setup_qos shapes only
#                          hotspot-marked packets there)
#   anything else       -> br0, as before
# A momentary loss of the default route (PON / PPP reconnect) keeps the current
# shared interface while it still exists, so a blip does not rebuild the whole
# QoS tree twice. Sets QOS_WAN_INT / QOS_WAN_SHARED in the caller's shell, so
# do not call it from inside $( ).
set_qos_wan_int() {
    local _w _v _pi _ps
    _pi="$QOS_WAN_INT"; _ps="$QOS_WAN_SHARED"
    QOS_WAN_SHARED=0
    _w=$(resolve_wan_int)
    if [ "$_w" != "$WAN_INT_DEFAULT" ]; then
        QOS_WAN_INT="$_w"
        return 0
    fi
    _v=$(wanprofile_default_iface)
    if [ -z "$_v" ] && [ "$_ps" = "1" ] && ip link show "$_pi" >/dev/null 2>&1; then
        _v="$_pi"
    fi
    if [ -n "$_v" ] && ip link show "$_v" >/dev/null 2>&1 && _qos_root_free "$_v"; then
        QOS_WAN_INT="$_v"
        QOS_WAN_SHARED=1
        return 0
    fi
    QOS_WAN_INT="$WAN_INT_DEFAULT"
    return 0
}

# Removes every upload-side root HTB (handle 1:) wherever an earlier version or
# interface choice left one, plus the two interfaces this version may use. The
# download tree on HOTSPOT_BR is handle 2: and is not touched here.
_qos_del_upload_roots() {
    local _i
    for _i in $(tc qdisc show 2>/dev/null | $BB awk '/^qdisc htb 1: dev [^ ]+ root/ {print $5}') "$QOS_WAN_INT" "$WAN_INT"; do
        [ "$_i" = "$HOTSPOT_BR" ] && continue
        tc qdisc del dev "$_i" root 2>/dev/null
    done
    return 0
}

# Returns the upstream default-route gateway for br0, detected dynamically
# from br0's own IPv4 address (assumes the gateway is the .1 host of br0's
# /24 subnet, e.g. br0=192.168.18.42 -> gateway 192.168.18.1). Falls back to
# the configured BR0_GATEWAY only when br0 has no IPv4 address yet.
resolve_br0_gateway() {
    local _ip _gw
    # Prefer `ip`; parse the first IPv4 assigned to br0.
    _ip=$(ip -4 addr show br0 2>/dev/null | $BB grep -o 'inet [0-9.]*' | $BB awk '{print $2}' | head -1)
    # Fallback to ifconfig output (older busybox "inet addr:x.x.x.x" format too).
    if [ -z "$_ip" ]; then
        _ip=$(ifconfig br0 2>/dev/null | $BB grep -o 'inet \(addr:\)\?[0-9.]*' | $BB grep -o '[0-9.]*' | head -1)
    fi
    if [ -n "$_ip" ]; then
        _gw=$(printf '%s' "$_ip" | $BB sed 's/\.[^.]*$/.1/')
        [ -n "$_gw" ] && { echo "$_gw"; return; }
    fi
    echo "$BR0_GATEWAY"
}

# Deauthenticate every station currently associated to a wlan* netdev so it
# re-associates and pulls a fresh DHCP lease. Called right after an interface
# is enslaved into HOTSPOT_BR: any STA that connected while the radio was still
# on br0 is holding a br0 LAN IP and will bypass the captive portal entirely.
# Kicking forces a reconnect → new udhcpd lease from the portal subnet on br1.
#
# Station MACs are read from /proc/<iface>/sta_info (same source wlansta.cgi
# parses) and kicked with `iwpriv <iface> del_sta <hexmac>` (12-hex-digit form,
# exactly what wlansta.cgi's disconnect action uses). Non-wlan (e.g. ethernet)
# interfaces have no sta_info and are skipped automatically.
kick_iface_stas() {
    local _if="$1" _sf _mac _hx
    case "$_if" in wlan*) ;; *) return ;; esac
    _sf="/proc/${_if}/sta_info"
    [ -f "$_sf" ] || return
    for _mac in $($BB grep -i '^[ \t]*hwaddr:' "$_sf" 2>/dev/null \
                    | $BB sed 's/^[^:]*:[ \t]*//'); do
        _hx=$(printf '%s' "$_mac" | $BB tr 'A-Z' 'a-z' | $BB sed 's/[^0-9a-f]//g')
        [ ${#_hx} -eq 12 ] || continue
        logger -t lmehspt "kick STA $_hx on $_if: ${2:-bound to $HOTSPOT_BR, was on br0}" 2>/dev/null
        iwpriv "$_if" del_sta "$_hx" >/dev/null 2>&1
    done
}

# Deauthenticate ONE specific station by MAC, on whichever hotspot wlan
# interface it's currently associated to — unlike kick_iface_stas above,
# every OTHER connected station (customers included) is left untouched.
#
# Used right after (re)writing a NodeMCU's static DHCP lease (coin.sh's
# NodeMCU config add/edit, and the primary's config_set path in hotspot.cgi).
# Bouncing udhcpd alone only changes what the *server* will offer next; it
# does nothing to a station that already holds a lease and has no reason to
# ask again. Forcing a deauth here makes the device re-associate and issue a
# fresh DHCPDISCOVER immediately, so it actually picks up the newly-assigned
# static IP instead of silently sitting on whatever address it already had
# until its own lease renewal timer (or a manual power-cycle) comes around.
kick_sta_mac() {
    local _target _hx _if
    _target=$(printf '%s' "$1" | $BB tr 'A-Z' 'a-z' | $BB sed 's/[^0-9a-f]//g')
    [ ${#_target} -eq 12 ] || return 1
    for _if in $HOTSPOT_INTERFACES; do
        case "$_if" in wlan*) ;; *) continue ;; esac
        [ -f "/proc/${_if}/sta_info" ] || continue
        iwpriv "$_if" del_sta "$_target" >/dev/null 2>&1
    done
}

# After a change of the DHCP range: disconnect the clients whose address is outside the new range, so they get one from it.
# (Below the start is the NodeMCUs' part: a phone that stays there would clash with the next NodeMCU that is added.)
kick_out_of_range() {
    local _ko_ip _ko_mac _ko_keep
    _ko_keep=" $NODEMCU_IP $($BB awk -F'|' '$1 ~ /^[0-9]+$/ { printf "%s ", $3 }' "$NODEMCU_EXTRA_FILE" 2>/dev/null) "
    ip -f inet neigh show dev "$HOTSPOT_BR" 2>/dev/null | $BB awk -v g="$PORTAL_IP" -v b="${PORTAL_BITS:-24}" -v s="${DHCP_START:-5}" -v e="${DHCP_END:-254}" '
        BEGIN { split(g, a, "."); z = (b == 22) ? 1024 : (b == 23) ? 512 : 256; net = int((a[3] * 256 + a[4]) / z) }
        { hw = ""; for (i = 2; i < NF; i++) if ($i == "lladdr") hw = $(i + 1)
          n = split($1, o, "."); if (hw == "" || n != 4 || o[1] != a[1] || o[2] != a[2] || int((o[3] * 256 + o[4]) / z) != net) next
          h = (o[3] * 256 + o[4]) % z
          if (h < s + 0 || h > e + 0) print $1, hw }' \
    | while read -r _ko_ip _ko_mac; do
        case "$_ko_keep" in *" $_ko_ip "*) continue ;; esac
        ip neigh del "$_ko_ip" dev "$HOTSPOT_BR" 2>/dev/null
        kick_sta_mac "$_ko_mac"
    done
}

# The kernel remembers at most gc_thresh3 (1024 by default, for all interfaces together) neighbours: make room for a bigger network.
portal_neigh_room() {
    local _nr _nv _nd=/proc/sys/net/ipv4/neigh/default
    [ "$PG_BITS" = "24" ] && return 0
    for _nr in gc_thresh3:4096 gc_thresh2:2048 gc_thresh1:1024; do
        _nv=$($BB cat "$_nd/${_nr%:*}" 2>/dev/null)
        [ -n "$_nv" ] && [ "$_nv" -lt "${_nr#*:}" ] && echo "${_nr#*:}" > "$_nd/${_nr%:*}" 2>/dev/null
    done
    return 0
}

setup_network() {
    refresh_wan_claim
    $BB brctl addbr $HOTSPOT_BR 2>/dev/null
    # Release any interface still enslaved in HOTSPOT_BR that is no longer
    # listed in HOTSPOT_INTERFACES (the admin unbound it) back to br0 first.
    # Without this, an unbound interface just sits orphaned in the hotspot
    # bridge — off the LAN and unusable — until a full hotspot restart.
    for ifpath in /sys/class/net/"$HOTSPOT_BR"/brif/*; do
        [ -e "$ifpath" ] || continue
        bm=$($BB basename "$ifpath")
        # Hands off the port the vendor WAN has claimed (PON_MODE=0).
        [ -n "$WAN_CLAIM_IF" ] && [ "$bm" = "$WAN_CLAIM_IF" ] && continue
        case " $HOTSPOT_INTERFACES " in
            *" $bm "*) ;;  # still wanted — leave enslaved
            *)
                $BB brctl delif "$HOTSPOT_BR" "$bm" 2>/dev/null
                $BB brctl addif br0 "$bm" 2>/dev/null
                ifconfig "$bm" 0.0.0.0 up 2>/dev/null
                ;;
        esac
    done
    for iface in $(hotspot_ifaces); do
        $BB brctl delif br0 $iface 2>/dev/null
        $BB brctl addif $HOTSPOT_BR $iface 2>/dev/null
        ifconfig $iface 0.0.0.0 up
    done
    portal_geom
    ifconfig $HOTSPOT_BR $PORTAL_IP netmask $PG_MASK up
    portal_neigh_room

    # Bounce every station now that the wlan interfaces are enslaved to the
    # portal bridge. Anything that associated while the radio was still part of
    # br0 already grabbed a LAN IP and would otherwise never see the captive
    # portal; kicking forces a reconnect and a fresh DHCP lease on br1. This
    # runs on the first boot-time setup_network AND whenever the watchdog
    # re-binds after an Interfaces-tab change, covering both requested cases.
    for iface in $(hotspot_ifaces); do
        kick_iface_stas "$iface"
    done
}

setup_firewall() {
    iptables -t nat -N HOTSPOT 2>/dev/null
    iptables -t nat -F HOTSPOT
    iptables -t nat -A HOTSPOT -d $PORTAL_IP -j RETURN
    iptables -t nat -A HOTSPOT -p tcp --dport 80 -j DNAT --to-destination $PORTAL_IP:$PORTAL_PORT
    iptables -t nat -A HOTSPOT -p tcp --dport 443 -j DNAT --to-destination $PORTAL_IP:$PORTAL_PORT
    iptables -t nat -D PREROUTING -i $HOTSPOT_BR -j HOTSPOT 2>/dev/null
    iptables -t nat -I PREROUTING -i $HOTSPOT_BR -j HOTSPOT
    portal_geom; _portal_subnet="$PG_NET"
    printf '%s\n' "$_portal_subnet" > /tmp/hotspot_subnet.mark
    iptables -t nat -D POSTROUTING -s "$_portal_subnet" -j MASQUERADE 2>/dev/null
    iptables -t nat -A POSTROUTING -s "$_portal_subnet" -j MASQUERADE
    iptables -t filter -N HOTSPOT_FWD 2>/dev/null
    iptables -t filter -F HOTSPOT_FWD
    iptables -t filter -A HOTSPOT_FWD -m state --state ESTABLISHED,RELATED -o $HOTSPOT_BR -j ACCEPT
    hotspot_dns_rules
    iptables -t filter -A HOTSPOT_FWD -d $PORTAL_IP -j ACCEPT
    iptables -t filter -A HOTSPOT_FWD -j DROP
    iptables -t filter -D FORWARD -i $HOTSPOT_BR -j HOTSPOT_FWD 2>/dev/null
    iptables -t filter -I FORWARD -i $HOTSPOT_BR -j HOTSPOT_FWD
    apply_primary_nodemcu_fw
    apply_extra_nodemcu_fw
    # ── LAN isolation ──────────────────────────────────────────────────────────
    case "${LAN_ISOLATE:-1}" in
    1|yes|true)
        # Block hotspot clients (including authenticated sessions) from reaching
        # any LAN device on br0. Inserted at position 1 in FORWARD so it fires
        # before the HOTSPOT_FWD jump, overriding the per-MAC session ACCEPT rules.
        # www2 ($PORTAL_IP:$WWW2_PORT) is served locally and reached via INPUT —
        # not FORWARD — so no exception is needed here.
        _old_lan=$(cat /tmp/hotspot_lan_isolate.mark 2>/dev/null)
        [ -n "$_old_lan" ] && iptables -t filter -D FORWARD -i $HOTSPOT_BR -d "$_old_lan" -j DROP 2>/dev/null
        _lan_gw=$(resolve_br0_gateway)
        _lan_subnet=$(printf '%s' "$_lan_gw" | $BB sed 's/\.[^.]*$/.0\/24/')
        iptables -t filter -I FORWARD 1 -i $HOTSPOT_BR -d "$_lan_subnet" -j DROP
        printf '%s\n' "$_lan_subnet" > /tmp/hotspot_lan_isolate.mark
        # Blanket-block every RFC1918 private range too, not just br0's own
        # subnet. A repurposed-WAN uplink's own gateway (e.g. 192.168.69.1)
        # may itself be double/triple-NATed behind further private hops
        # (e.g. 192.168.7.1) that we can't enumerate in advance — since those
        # are still private addresses, this catches them at any depth without
        # needing to know the chain. Public internet destinations, which is
        # everything hotspot clients actually need, are never in these ranges.
        for _priv_net in $LAN_ISOLATE_PRIVATE_NETS; do
            iptables -t filter -D FORWARD -i $HOTSPOT_BR -d "$_priv_net" -j DROP 2>/dev/null
            iptables -t filter -I FORWARD 1 -i $HOTSPOT_BR -d "$_priv_net" -j DROP
        done
        # Guarantee www2 is reachable from the hotspot bridge even if another rule
        # in INPUT would otherwise block it.
        iptables -t filter -D INPUT -i $HOTSPOT_BR -p tcp --dport $WWW2_PORT -j ACCEPT 2>/dev/null
        iptables -t filter -I INPUT 1 -i $HOTSPOT_BR -p tcp --dport $WWW2_PORT -j ACCEPT
        ;;
    *)
        # Isolation disabled — clean up any rule left from a prior enabled state.
        _old_lan=$(cat /tmp/hotspot_lan_isolate.mark 2>/dev/null)
        [ -n "$_old_lan" ] && iptables -t filter -D FORWARD -i $HOTSPOT_BR -d "$_old_lan" -j DROP 2>/dev/null
        rm -f /tmp/hotspot_lan_isolate.mark
        for _priv_net in $LAN_ISOLATE_PRIVATE_NETS; do
            iptables -t filter -D FORWARD -i $HOTSPOT_BR -d "$_priv_net" -j DROP 2>/dev/null
        done
        iptables -t filter -D INPUT -i $HOTSPOT_BR -p tcp --dport $WWW2_PORT -j ACCEPT 2>/dev/null
        ;;
    esac
    # Telnet, SSH and the like for customers (ipacl.sh)
    [ -f /lmepisowifi/www2/sh/ipacl.sh ] && ( sh /lmepisowifi/www2/sh/ipacl.sh hotspot "$HOTSPOT_BR" >/dev/null 2>&1 </dev/null & )
    # ── Hotspot client isolation ────────────────────────────────────────────────
    apply_hotspot_isolate
    # ──────────────────────────────────────────────────────────────────────────
    # Tag with a comment so the port-80 watchdog can tell these apart from
    # vendor-added rules later. Not every embedded iptables build has the
    # comment match module compiled in, so fall back to untagged rules
    # rather than let a missing module silently drop the rate-limit
    # protection entirely.
    iptables -t filter -I INPUT -p tcp --dport $PORTAL_PORT -m state --state NEW -m comment --comment "lmehspt_ratelimit" -j DROP 2>/dev/null \
        || iptables -t filter -I INPUT -p tcp --dport $PORTAL_PORT -m state --state NEW -j DROP 2>/dev/null
    iptables -t filter -I INPUT -p tcp --dport $PORTAL_PORT -m state --state NEW -m limit --limit 20/sec --limit-burst 40 -m comment --comment "lmehspt_ratelimit" -j ACCEPT 2>/dev/null \
        || iptables -t filter -I INPUT -p tcp --dport $PORTAL_PORT -m state --state NEW -m limit --limit 20/sec --limit-burst 40 -j ACCEPT 2>/dev/null
    # ------------------------------------------------------------
    # OPTIMIZATION: TCP MSS Clamping to prevent MTU blackholes/packet loss
    # ------------------------------------------------------------
    iptables -t mangle -D FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null
    iptables -t mangle -I FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null

    echo 1 > /proc/sys/net/ipv4/ip_forward
    # Apply anti-tethering if enabled
    case "${ANTI_TETHER:-0}" in 1|yes|true) setup_anti_tether ;; esac
}

# ============================================================
# PORT 80 WATCHDOG — only does anything while PORTAL_PORT="80"
# The vendor firmware's own "boa" httpd binds port 80 for the router's
# stock admin UI, which collides with our BusyBox httpd trying to bind
# $PORTAL_IP:80, and some vendor init scripts add their own INPUT/
# FORWARD firewall rules reserving port 80 for it. Both fights are
# only worth having if the admin has explicitly chosen port 80 for the
# portal (instead of the default 808) — e.g. for client devices whose
# captive-portal detection only follows a redirect to plain port 80.
# ============================================================
PORT80_LOG="/tmp/portal80_watchdog.log"

ensure_port80_clear() {
    [ "$PORTAL_PORT" = "80" ] || return 0

    # 1. Kill boa. A vendor process monitor may respawn it, so this is
    #    meant to be called repeatedly (from the main watchdog loop),
    #    not just once.
    if $BB pidof boa >/dev/null 2>&1; then
        $BB killall boa 2>/dev/null
        $BB pidof boa >/dev/null 2>&1 && $BB killall -9 boa 2>/dev/null
        printf '[%s] portal80: killed boa\n' "$($BB date)" >> "$PORT80_LOG"
    fi

    # 2. Remove any DROP/REJECT rule targeting dport 80 in INPUT/FORWARD
    #    that isn't our own "lmehspt_ratelimit"-tagged rule. Vendor
    #    firmware sometimes reserves port 80 for boa at the firewall
    #    level too, which would silently blackhole the portal even with
    #    boa's process dead. Skipped entirely on builds whose iptables
    #    doesn't support -S (rule dump) — nothing to safely act on then.
    for _chain in INPUT FORWARD; do
        iptables -S "$_chain" 2>/dev/null | while read -r _rule; do
            case "$_rule" in
                *"--dport 80"*"-j DROP"*|*"--dport 80"*"-j REJECT"*)
                    case "$_rule" in
                        *"lmehspt_ratelimit"*) continue ;;  # ours — keep
                    esac
                    _spec=$(printf '%s' "$_rule" | $BB sed "s/^-A $_chain //")
                    if iptables -D "$_chain" $_spec 2>/dev/null; then
                        printf '[%s] portal80: removed blocking rule from %s: %s\n' \
                            "$($BB date)" "$_chain" "$_rule" >> "$PORT80_LOG"
                    fi
                    ;;
            esac
        done
    done
}

# Also run by the WAN pages, beside the running watchdog: under the session lock and only what is missing, because a second copy of a rule
# stays when the session ends (one is deleted) and the phone stays online.
restore_fw_sessions() {
    [ -f "$SESSION_FILE" ] || [ -s "$DATA_ACTIVE_FILE" ] || return
    _lock
    restore_missing_rules quiet
    _unlock
}

# The phones that have a time session with time left, or a running data session with data left (a row at 0 was cut off, D-35).
session_macs() {                        # $1 = 0: the time sessions only
    local NOW _u
    read -r NOW _u < /proc/uptime; NOW=${NOW%%.*}
    [ -s "$SESSION_FILE" ] && $BB awk -v n="$NOW" 'NF >= 2 && $2 + 0 > n + 0 { print $1 }' "$SESSION_FILE"
    [ "${1:-1}" = 1 ] && [ -s "$DATA_ACTIVE_FILE" ] && $BB awk 'NF >= 5 && $5 != "0" { print $1 }' "$DATA_ACTIVE_FILE"
}
# 0 = a session lacks one of its two rules. An insert can fail without a word (see whitelist_short), and the phone was then past the portal and
# its traffic dropped, or the other way round, until the session ended. One listing of each table, however many sessions there are.
sessions_short() {
    [ -s "$SESSION_FILE" ] || [ -s "$DATA_ACTIVE_FILE" ] || return 1
    local macs
    macs=$(session_macs)
    [ -n "$macs" ] || return 1
    { printf '%s\n' "$macs"; echo "#nat"; iptables -t nat -S HOTSPOT 2>/dev/null; echo "#fw"; iptables -t filter -S HOTSPOT_FWD 2>/dev/null; } | $BB awk '
        $1 == "#nat" { t = "n"; next }
        $1 == "#fw" { t = "f"; next }
        t == "" { want[tolower($1)] = 1; next }
        / -i / { next }                                                  # the whitelist rules name the bridge
        { for (i = 1; i < NF; i++) if ($i == "--mac-source") have[t, tolower($(i + 1))] = 1 }
        END { for (m in want) if (!(("n", m) in have) || !(("f", m) in have)) exit 0; exit 1 }'
}
# Caller holds _lock. The data lock too, because a data session is paused under that one: without it a rule could come back for a paused phone,
# so with that lock busy only the time sessions are done now. iptables -C answering 4 means it could not look: then nothing is inserted.
restore_missing_rules() {               # $1 = quiet: after a rebuild every rule is missing, which is nothing to report
    local mac _tk=0 _data=1
    if [ "$DATA_LIB_OK" = "1" ] && ! _data_lock_held; then
        if data_lock 20; then _tk=1; else _data=0; fi
    fi
    session_macs $_data | while read -r mac; do
        iptables -t nat -C HOTSPOT -m mac --mac-source "$mac" -j RETURN 2>/dev/null
        case $? in 0|4) ;; *) iptables -t nat -I HOTSPOT 1 -m mac --mac-source "$mac" -j RETURN 2>/dev/null ;; esac
        iptables -t filter -C HOTSPOT_FWD -m mac --mac-source "$mac" -j ACCEPT 2>/dev/null
        case $? in 0|4) continue ;; esac
        iptables -t filter -I HOTSPOT_FWD 1 -m mac --mac-source "$mac" -j ACCEPT 2>/dev/null \
            && [ -z "$1" ] && logger -t lmehspt "put back the missing firewall rule of $mac" 2>/dev/null
    done
    [ "$_tk" = 1 ] && data_unlock
    return 0
}

# The whitelist's rules name the hotspot's bridge, so they are not the same rules as a session's ("-m mac ... -j RETURN"): a session that ends, is
# paused or moves to another address takes its own away and can never take these. Same form in wl_rules of www2/cgi-bin/hotspot.cgi.
# Every MAC once, however often and in whatever form it is in the file.
whitelist_macs() {
    $BB awk '{ gsub(/[: \t\r-]/, ""); m = tolower($0); if (length(m) == 12 && m !~ /[^0-9a-f]/ && !(m in s)) { s[m] = 1; print m } }' "$WHITELIST_FILE"
}
# Adds only what is not there, so it can run at any time.
setup_whitelist() {
    [ -f "$WHITELIST_FILE" ] || return
    local mac
    whitelist_macs | while read -r mac; do
        mac=$(format_mac "$mac")
        iptables -t nat -C HOTSPOT -i $HOTSPOT_BR -m mac --mac-source "$mac" -j RETURN 2>/dev/null \
            || iptables -t nat -I HOTSPOT 1 -i $HOTSPOT_BR -m mac --mac-source "$mac" -j RETURN 2>/dev/null
        iptables -t filter -C HOTSPOT_FWD -i $HOTSPOT_BR -m mac --mac-source "$mac" -j ACCEPT 2>/dev/null \
            || iptables -t filter -I HOTSPOT_FWD 1 -i $HOTSPOT_BR -m mac --mac-source "$mac" -j ACCEPT 2>/dev/null
    done
}
# 0 = a rule of a device on the list is missing. An insert can fail without a word, for example while the vendor's programs write the firewall
# during a WAN reconnect, and nothing else would put it back.
whitelist_short() {
    [ -s "$WHITELIST_FILE" ] || return 1
    local want
    want=$(whitelist_macs | $BB wc -l)
    [ "$(iptables -t nat -S HOTSPOT 2>/dev/null | $BB grep -c -- "-i $HOTSPOT_BR -m mac ")" -lt "$want" ] \
        || [ "$(iptables -t filter -S HOTSPOT_FWD 2>/dev/null | $BB grep -c -- "-i $HOTSPOT_BR -m mac ")" -lt "$want" ]
}

ip_to_cid() {
    # The position in the network (portal_geom) plus 400; above 254 plus 1400, which steps over the numbers that are taken: 666 and 97 to 99
    # (classes), 970, 980, 990 (qdiscs), 1638 = 0x666 (mark). Same rule in hotspot/datalib.sh (_data_ip_to_cid) and hotspot/data_meter.awk.
    printf '%s' "$1" | $BB awk -F. -v g="$PORTAL_IP" -v b="${PORTAL_BITS:-24}" '
        BEGIN { split(g, a, "."); s = (b == 22) ? 1024 : (b == 23) ? 512 : 256; n = int((a[3] * 256 + a[4]) / s) }
        NF == 4 && $1 == a[1] && $2 == a[2] && int(($3 * 256 + $4) / s) == n {
            h = ($3 * 256 + $4) % s
            if (h >= 5 && h <= s - 2) print (h <= 254) ? h + 400 : h + 1400 }'
}
save_ip_map() {
    local mac=$1 ip=$2
    # One line per client and one per address: a client that left must not keep an address another client has now.
    $BB awk -v m="$mac" -v i="$ip" 'tolower($1) != tolower(m) && $2 != i' "$IP_MAP_FILE" > /tmp/ip_map.tmp 2>/dev/null
    echo "$mac $ip" >> /tmp/ip_map.tmp
    $BB mv /tmp/ip_map.tmp "$IP_MAP_FILE"
}
get_ip_for_mac() {
    local mac=$1 ip
    # Scope this to $HOTSPOT_BR only. A bare "arp -n | grep mac" can match a
    # stale/unrelated neighbor entry for the same MAC on a different
    # interface (e.g. wlan0-vxd) whose IP isn't even on the portal subnet -
    # ip_to_cid() then silently returns empty for it, which skips QoS class
    # creation, zeroes out download packet counting in check_inactivity(),
    # and sends the liveness ping to the wrong address, all at once. Filter
    # out FAILED entries too; STALE/DELAY are still usable mappings.
    # After an address change the kernel keeps the old entry (STALE) next to the new one, in no useful order. The entry in use wins
    # (REACHABLE, then DELAY/PROBE); between two unused ones the address known before stays. Once the new address is in use, the unused
    # old entry is deleted, so everything else that reads the table (data meter, admin page, login) sees the new address too.
    local _gi_known _gi_old
    _gi_known=$($BB grep -i "^$mac " "$IP_MAP_FILE" 2>/dev/null | $BB awk '{print $2; exit}')
    ip=$(ip -f inet neigh show dev "$HOTSPOT_BR" 2>/dev/null | $BB awk -v m="$mac" -v k="$_gi_known" '
        { hw = ""; for (i = 2; i < NF; i++) if ($i == "lladdr") hw = tolower($(i + 1))
          if (hw != tolower(m) || $NF == "FAILED" || $1 !~ /^[0-9.]+$/) next
          st = ($NF == "REACHABLE" || $NF == "PERMANENT") ? 3 : ($NF == "DELAY" || $NF == "PROBE") ? 2 : 1
          n++; a[n] = $1; r[n] = st; sc = st * 2 + ($1 == k)
          if (sc > best) { best = sc; b = n } }
        END { if (!n) exit
              o = a[b]; if (r[b] > 1) for (i = 1; i <= n; i++) if (r[i] == 1) o = o " " a[i]
              print o }')
    if [ -n "$ip" ]; then
        for _gi_old in ${ip#"${ip%% *}"}; do ip neigh del "$_gi_old" dev "$HOTSPOT_BR" 2>/dev/null; done
        ip=${ip%% *}
        save_ip_map "$mac" "$ip"
        echo "$ip"
        return
    fi
    $BB grep -i "^$mac " "$IP_MAP_FILE" 2>/dev/null | $BB awk '{print $2}' | head -1
}

# Convert a tc-normalised rate string (mbit/kbit/gbit/bit — see _norm_rate)
# into an integer kbit value, for arithmetic like the equal-share divide
# below. Unrecognised input yields 0.
_rate_to_kbit() {      # awk: the shell cannot count with "12.5"
    $BB awk -v r="$1" 'BEGIN { n = r + 0; k = 0
        if (r ~ /gbit$/) k = n * 1000000; else if (r ~ /mbit$/) k = n * 1000; else if (r ~ /kbit$/) k = n; else if (r ~ /bit$/) k = n / 1000
        printf "%.0f\n", k }'
}

# Cached result of the tc -batch capability probe below (empty = not yet
# checked, "1" = supported, "0" = not supported).
_TC_BATCH_SUPPORTED=""

# True if this tc build accepts "-batch -" (bulk rule application from
# stdin). Probed once per daemon lifetime and cached, since
# qos_rebalance_equal_share() may hit this on every join/pause/expiry while
# Equal Bandwidth Sharing is on.
_tc_batch_ok() {
    if [ -z "$_TC_BATCH_SUPPORTED" ]; then
        if printf '' | tc -batch - >/dev/null 2>&1; then
            _TC_BATCH_SUPPORTED=1
        else
            _TC_BATCH_SUPPORTED=0
        fi
    fi
    [ "$_TC_BATCH_SUPPORTED" = "1" ]
}

# SFQ packet limit sized to hold roughly $2 milliseconds of queueing at the
# rate $1 (kbit) actually assigned to a class, assuming ~1000B average
# packets, clamped to [4, $3]. Keeps worst-case self-queueing delay roughly
# constant across fast and slow deployments instead of a fixed count.
_qos_sfq_limit() {
    local rate_kbit=$1 target_ms=$2 cap=$3 n
    n=$(( target_ms * rate_kbit / 8000 ))
    [ "$n" -lt 4 ] && n=4
    [ "$n" -gt "$cap" ] && n=$cap
    echo "$n"
}

# ------------------------------------------------------------------
# Leaf qdisc selection - QOS_QDISC = auto | cake | fq_codel | sfq
# ------------------------------------------------------------------
_QOS_FQ_WHY=""

# Can a fq_codel qdisc with the SAME option shape the leaves use be created
# right now? Attach one to lo and remove it again. Using the real options
# means a tc binary that can't parse fq_codel's parameters fails here, once,
# instead of on every client's queue.
_qos_fq_codel_probe() {
    tc qdisc add dev lo root fq_codel limit 64 flows 16 target 5ms interval 100ms 2>/dev/null || return 1
    tc qdisc del dev lo root 2>/dev/null
    return 0
}

# 0 if fq_codel is usable (loading the module first if needed), else 1 with
# the reason in $_QOS_FQ_WHY. Checks BEFORE insmod so a kernel with fq_codel
# built in, or a module that is already loaded, never touches the .ko.
_qos_fq_codel_ready() {
    local err="" ins nofile=0
    _QOS_FQ_WHY=""
    _qos_fq_codel_probe && return 0
    if [ -f "$QOS_FQ_CODEL_KO" ]; then
        # One insmod, chosen up front: a failing insmod must not be retried
        # through busybox (that only repeats the same error).
        if type insmod >/dev/null 2>&1; then ins="insmod"; else ins="$BB insmod"; fi
        err=$($ins "$QOS_FQ_CODEL_KO" 2>&1)
        if _qos_fq_codel_probe; then
            logger -t lmehspt "qos: loaded $QOS_FQ_CODEL_KO" 2>/dev/null
            return 0
        fi
    else
        nofile=1
    fi
    # Still no: tell "kernel can't" apart from "tc can't drive it". A bare
    # fq_codel (no options) needs no userspace support, so if that works the
    # kernel side is fine and it's an old iproute2.
    if tc qdisc add dev lo root fq_codel 2>/dev/null; then
        tc qdisc del dev lo root 2>/dev/null
        _QOS_FQ_WHY="tc cannot set fq_codel options - iproute2 too old"
    elif [ "$nofile" = "1" ]; then
        _QOS_FQ_WHY="kernel has no fq_codel - $QOS_FQ_CODEL_KO not found"
    else
        # Keep just the reason ("Invalid module format", "No such file"...):
        # last "...: <reason>" of insmod's first line, stripped of anything
        # that could upset the status file or the JSON built from it.
        err=$(printf '%s\n' "$err" | $BB head -n 1 | $BB sed 's/^.*: //' | $BB tr -d '\r"|\\$\140' | $BB cut -c1-80)
        _QOS_FQ_WHY="kernel has no fq_codel${err:+ - insmod: $err}"
    fi
    return 1
}

_QOS_CAKE_WHY=""

# Can a cake qdisc with the exact option string the leaves use be created right
# now, using the tc binary $1? Same attach-to-lo-and-remove trick as
# _qos_fq_codel_probe(). It fails for either reason: the kernel has no cake, or
# that tc cannot parse "cake" / its options.
_qos_cake_probe() {
    # $QOS_CAKE_ARGS is deliberately unquoted: it is several tc words.
    "$1" qdisc add dev lo root cake $QOS_CAKE_ARGS 2>/dev/null || return 1
    "$1" qdisc del dev lo root 2>/dev/null
    return 0
}

# Find a tc that can create cake, trying the system tc first and the bundled
# one second, and record it in $QOS_CAKE_TC. 0 if one works, else 1.
_qos_cake_pick_tc() {
    if _qos_cake_probe tc; then
        QOS_CAKE_TC="tc"
        return 0
    fi
    if [ -f "$QOS_CAKE_TC_BUNDLED" ]; then
        # OTA/tar extraction normally keeps the mode, but don't depend on it.
        [ -x "$QOS_CAKE_TC_BUNDLED" ] || chmod +x "$QOS_CAKE_TC_BUNDLED" 2>/dev/null
        if _qos_cake_probe "$QOS_CAKE_TC_BUNDLED"; then
            QOS_CAKE_TC="$QOS_CAKE_TC_BUNDLED"
            return 0
        fi
    fi
    QOS_CAKE_TC="tc"
    return 1
}

# 0 if cake is usable right now (with $QOS_CAKE_TC set to the tc that can drive
# it), else 1 with the reason in $_QOS_CAKE_WHY. Same shape as
# _qos_fq_codel_ready(): checks BEFORE insmod, so a kernel with cake built in,
# or a module that is already loaded, never touches the .ko; and one insmod,
# never retried.
#   1. cake already in the kernel + system tc can drive it  -> system tc
#   2. cake already in the kernel + only the bundled tc can  -> bundled tc
#   3. cake not in the kernel -> insmod QOS_CAKE_KO, then 1/2 again
_qos_cake_ready() {
    local err="" ins nofile=0
    _QOS_CAKE_WHY=""
    if _qos_cake_pick_tc; then
        [ "$QOS_CAKE_TC" = "tc" ] || logger -t lmehspt "qos: system tc cannot drive cake - using $QOS_CAKE_TC" 2>/dev/null
        return 0
    fi
    # A module that is already loaded is not insmod'ed again (it would only
    # fail with "File exists"); then the only thing left to blame is tc.
    if ! $BB grep -q '^sch_cake ' /proc/modules 2>/dev/null; then
        if [ -f "$QOS_CAKE_KO" ]; then
            # Same insmod choice as _qos_fq_codel_ready(): a failing insmod must
            # not be retried through busybox (that only repeats the same error).
            if type insmod >/dev/null 2>&1; then ins="insmod"; else ins="$BB insmod"; fi
            err=$($ins "$QOS_CAKE_KO" 2>&1)
            if _qos_cake_pick_tc; then
                logger -t lmehspt "qos: loaded $QOS_CAKE_KO" 2>/dev/null
                [ "$QOS_CAKE_TC" = "tc" ] || logger -t lmehspt "qos: system tc cannot drive cake - using $QOS_CAKE_TC" 2>/dev/null
                return 0
            fi
        else
            nofile=1
        fi
    fi
    # Still no. If sch_cake is in the kernel the module is fine and it is a tc /
    # option problem; otherwise the kernel can't have it.
    if $BB grep -q '^sch_cake ' /proc/modules 2>/dev/null; then
        _QOS_CAKE_WHY="sch_cake is loaded but no tc can create it with the configured options (QOS_CAKE_ARGS invalid, or $QOS_CAKE_TC_BUNDLED missing/unusable)"
    elif [ "$nofile" = "1" ]; then
        _QOS_CAKE_WHY="cake unavailable - $QOS_CAKE_KO not found"
    else
        # Keep just the reason ("Invalid module format", "No such file"...), the
        # same sanitising as fq_codel's: it ends up in the status file / JSON.
        err=$(printf '%s\n' "$err" | $BB head -n 1 | $BB sed 's/^.*: //' | $BB tr -d '\r"|\\$\140' | $BB cut -c1-80)
        _QOS_CAKE_WHY="kernel has no cake${err:+ - insmod: $err}"
    fi
    return 1
}

# Decide which qdisc add_user_qos() will use and publish it for the admin page.
# Runs at the top of setup_qos(), i.e. at boot and on every QoS rebuild, so a
# change of the dropdown takes effect on the next Save & Apply.
#   QOS_QDISC_EFFECTIVE = cake | fq_codel | sfq | none (forced cake / fq_codel, unusable)
# A forced cake / fq_codel / sfq is honoured as is: a forced cake or fq_codel that
# cannot be used is NOT replaced by another qdisc (the leaves stay plain FIFO and
# the admin page says why). Only auto falls back: cake -> fq_codel -> sfq.
qos_qdisc_resolve() {
    local want="${QOS_QDISC:-auto}" note="" tmp="${QOS_QDISC_STATUS}.tmp"
    _QOS_CAKE_WHY=""
    case "$want" in
        auto|cake|fq_codel|sfq) ;;
        *) note="unknown QOS_QDISC value, treated as auto"; want=auto ;;
    esac
    case "$want" in
        sfq)
            QOS_QDISC_EFFECTIVE="sfq" ;;
        cake)
            if _qos_cake_ready; then
                # No note - the admin page renders any note as a warning.
                QOS_QDISC_EFFECTIVE="cake"
            else
                QOS_QDISC_EFFECTIVE="none"
                note="cake is forced but unusable ($_QOS_CAKE_WHY) - client queues are plain FIFO; choose Auto, fq_codel or sfq"
                logger -t lmehspt "qos: $note" 2>/dev/null
            fi ;;
        *)
            if [ "$want" = "auto" ] && _qos_cake_ready; then
                # cake replaces fq_codel/sfq (not stacked on them). No note -
                # the admin page renders any note as a warning.
                QOS_QDISC_EFFECTIVE="cake"
            elif _qos_fq_codel_ready; then
                QOS_QDISC_EFFECTIVE="fq_codel"
                if [ -n "$_QOS_CAKE_WHY" ]; then
                    note="$_QOS_CAKE_WHY - using fq_codel"
                    logger -t lmehspt "qos: $note" 2>/dev/null
                fi
            elif [ "$want" = "fq_codel" ]; then
                QOS_QDISC_EFFECTIVE="none"
                note="fq_codel is forced but unusable ($_QOS_FQ_WHY) - client queues are plain FIFO; choose Auto or sfq"
                logger -t lmehspt "qos: $note" 2>/dev/null
            else
                QOS_QDISC_EFFECTIVE="sfq"
                note="fq_codel unavailable, using sfq ($_QOS_FQ_WHY)${_QOS_CAKE_WHY:+; $_QOS_CAKE_WHY}"
                logger -t lmehspt "qos: $note" 2>/dev/null
            fi ;;
    esac
    { printf 'requested=%s\n' "$want"
      printf 'active=%s\n'    "$QOS_QDISC_EFFECTIVE"
      printf 'note=%s\n'      "$note"
    } > "$tmp" 2>/dev/null && $BB mv "$tmp" "$QOS_QDISC_STATUS" 2>/dev/null
}

# fq_codel options for a leaf class whose guaranteed rate is $1 kbit.
# $2 = flow buckets (kept small: every instance allocates them up front and
# each client gets four), $3 = cap for the packet limit.
_qos_fq_codel_args() {
    local rate=$1 flows=$2 cap=$3 lim tgt itv
    [ "$rate" -lt 1 ] && rate=1
    # "limit" is only a memory backstop here (~200 ms of ~1000 B packets);
    # CoDel itself holds the standing queue near "target", which sfq's blunt
    # fixed limit could not.
    lim=$(( 200 * rate / 8000 ))
    [ "$lim" -lt 32 ] && lim=32
    [ "$lim" -gt "$cap" ] && lim=$cap
    # CoDel's target must exceed ~1.5 MTU of serialisation time or it reads a
    # single packet's own transmit time as a standing queue and drops needlessly:
    # ms = 1.5 * 12112 bit / (rate in kbit/s), rounded up, never below 5 ms.
    tgt=$(( (18168 + rate - 1) / rate ))
    [ "$tgt" -lt 5 ]   && tgt=5
    [ "$tgt" -gt 500 ] && tgt=500
    itv=$(( 100 + 2 * tgt ))
    echo "limit $lim flows $flows target ${tgt}ms interval ${itv}ms"
}

# Attach one leaf queue.  $1 dev  $2 parent  $3 handle  $4 sfq limit  $5 fq_codel options
# (cake needs neither: it takes $QOS_CAKE_ARGS and does its own sizing.)
_qos_add_leaf() {
    [ -n "$QOS_QDISC_EFFECTIVE" ] || qos_qdisc_resolve
    case "$QOS_QDISC_EFFECTIVE" in
        none) return 0 ;;
        cake)
            # $QOS_CAKE_ARGS is deliberately unquoted: it is several tc words.
            "$QOS_CAKE_TC" qdisc add dev "$1" parent "$2" handle "$3" cake $QOS_CAKE_ARGS 2>/dev/null && return 0
            # Forced cake never substitutes another qdisc.
            if [ "${QOS_QDISC:-auto}" = "cake" ]; then
                logger -t lmehspt "qos: cake add failed on $1 parent $2 - forced, no fallback" 2>/dev/null
                return 1
            fi
            # Auto mode: a per-queue failure (e.g. out of memory) degrades to
            # sfq like fq_codel's does.
            logger -t lmehspt "qos: cake add failed on $1 parent $2 - using sfq for this queue" 2>/dev/null
            ;;
        fq_codel)
            # $5 is deliberately unquoted: it is several tc words.
            tc qdisc add dev "$1" parent "$2" handle "$3" fq_codel $5 2>/dev/null && return 0
            # Forced fq_codel never substitutes another qdisc.
            if [ "${QOS_QDISC:-auto}" = "fq_codel" ]; then
                logger -t lmehspt "qos: fq_codel add failed on $1 parent $2 - forced, no fallback" 2>/dev/null
                return 1
            fi
            logger -t lmehspt "qos: fq_codel add failed on $1 parent $2 - using sfq for this queue" 2>/dev/null
            ;;
    esac
    tc qdisc add dev "$1" parent "$2" handle "$3" sfq perturb 10 limit "$4" 2>/dev/null
}

# Each online (non-expired) session's fair-share guaranteed rate, in kbit,
# when Equal Bandwidth Sharing is on: GLOBAL_RATE split evenly across
# however many sessions are currently online. Callers always keep "ceil"
# pinned to GLOBAL_RATE, so this only changes the GUARANTEED floor — HTB's
# normal borrowing still lets a lone active client reach the full global
# rate whenever the other shares are idle.
_qos_equal_share_kbit() {
    local n=0 global_kbit share NOW mac expiry _rest _dcid _dul _ddl _drem
    if [ -f "$SESSION_FILE" ]; then
        NOW=$($BB awk '{print int($1)}' /proc/uptime)
        while read -r mac expiry _rest; do
            [ -n "$mac" ] && [ -n "$expiry" ] || continue
            [ "$expiry" -gt "$NOW" ] || continue
            n=$(( n + 1 ))
        done < "$SESSION_FILE"
    fi
    # Running data sessions count too (spec 8.1 row 6). A MAC is never in both files, so nothing is counted twice; an exhausted row (REMAIN 0) is cut.
    if [ -s "$DATA_ACTIVE_FILE" ]; then
        while read -r mac _dcid _dul _ddl _drem _rest; do
            [ -n "$mac" ] && [ -n "$_drem" ] || continue
            [ "$_drem" = "0" ] && continue
            n=$(( n + 1 ))
        done < "$DATA_ACTIVE_FILE"
    fi
    [ "$n" -lt 1 ] && n=1
    global_kbit=$(_rate_to_kbit "$(_norm_rate "$GLOBAL_RATE")")
    # Auto Rate: guarantees hold even when the total is cut, so they divide the lowest total it can go to
    if qos_autorate_on; then _ar_limits; global_kbit=$AR_DMIN; [ "$AR_UMIN" -lt "$global_kbit" ] && global_kbit=$AR_UMIN; fi
    share=$(( global_kbit / n ))
    # Floor so tc never gets handed an invalid 0kbit rate when a lot of
    # clients are online at once.
    [ "$share" -lt 8 ] && share=8
    echo "$share"
}

# Re-spread GLOBAL_RATE across every currently-online session's already-
# created HTB class. Called whenever the number of online sessions changes
# (a session joins, expires, or is paused) so every client's guaranteed
# floor stays equal, not just whatever it was when its class was created.
# No-op unless Equal Bandwidth Sharing is enabled.
qos_rebalance_equal_share() {
    case "${EQUAL_SHARING_ENABLED:-0}" in 1|yes|true) ;; *) qos_autorate_on || return ;; esac
    if qos_autorate_on; then local AR_GLOBAL="${AR_GLOBAL:-$GLOBAL_RATE}"; local GLOBAL_RATE="$(_ar_ceil_kbit)kbit"; fi
    [ -f "$SESSION_FILE" ] || [ -s "$DATA_ACTIVE_FILE" ] || return
    local NOW mac _rest cid share batch="" use_batch=0 _dul _ddl _drem
    share="$(_qos_equal_share_kbit)kbit"
    read -r NOW _rest < /proc/uptime; NOW=${NOW%%.*}
    _tc_batch_ok && use_batch=1
    while read -r mac cid; do
        [ -n "$cid" ] || continue
        if [ "$use_batch" = "1" ]; then
            batch="${batch}class change dev $QOS_WAN_INT classid 1:$cid htb rate $share ceil $GLOBAL_RATE burst $PER_USER_BURST quantum 1500
class change dev $HOTSPOT_BR classid 2:$cid htb rate $share ceil $GLOBAL_RATE burst $PER_USER_BURST quantum 1500
"
        else
            tc class change dev $QOS_WAN_INT    classid 1:$cid htb rate $share ceil $GLOBAL_RATE burst $PER_USER_BURST quantum 1500 2>/dev/null
            tc class change dev $HOTSPOT_BR classid 2:$cid htb rate $share ceil $GLOBAL_RATE burst $PER_USER_BURST quantum 1500 2>/dev/null
        fi
    done <<EOT
$(_running_cids "$NOW")
EOT
    # Running data sessions (spec 8.1 row 6). The class id is field 2 of the row (the meter keeps it current), so no ip lookup is needed.
    if [ -s "$DATA_ACTIVE_FILE" ]; then
        while read -r mac cid _dul _ddl _drem _rest; do
            [ -n "$mac" ] && [ -n "$cid" ] && [ -n "$_drem" ] || continue
            [ "$_drem" = "0" ] && continue
            if [ "$use_batch" = "1" ]; then
                batch="${batch}class change dev $QOS_WAN_INT classid 1:$cid htb rate $share ceil $GLOBAL_RATE burst $PER_USER_BURST quantum 1500
class change dev $HOTSPOT_BR classid 2:$cid htb rate $share ceil $GLOBAL_RATE burst $PER_USER_BURST quantum 1500
"
            else
                tc class change dev $QOS_WAN_INT    classid 1:$cid htb rate $share ceil $GLOBAL_RATE burst $PER_USER_BURST quantum 1500 2>/dev/null
                tc class change dev $HOTSPOT_BR classid 2:$cid htb rate $share ceil $GLOBAL_RATE burst $PER_USER_BURST quantum 1500 2>/dev/null
            fi
        done < "$DATA_ACTIVE_FILE"
    fi
    # One tc invocation for every online session instead of two forks per
    # session - avoids CPU spikes during connect/disconnect churn on a busy
    # box. Falls back to the per-call loop above if this tc build (or a
    # future BusyBox-tc swap) doesn't support -batch.
    [ "$use_batch" = "1" ] && [ -n "$batch" ] && printf '%s' "$batch" | tc -batch - 2>/dev/null
}

# Removes per-client upload marks (the rules add_user_qos puts at the top of mangle FORWARD): all of them, or only those of one MAC.
# Every copy goes, whatever class id it carries. The kernel applies each matching MARK rule in turn and the LAST one wins, so an old
# rule that stays below a new one decides the class: after a restart a client whose IP had changed was still counted in the class of
# its old IP, which may by now be another client's. The rules are read back from the table, because the class id a client had
# before is not known any more. With an iptables without -S nothing is listed, and the single -D of the callers is all there is.
_qos_user_marks_del() {   # [MAC]
    local _um_spec
    iptables -t mangle -S FORWARD 2>/dev/null | $BB awk -v br="$HOTSPOT_BR" -v mac="$1" '
        $1 == "-A" && $3 == "-i" && $4 == br && $5 == "-m" && $6 == "mac" && $7 == "--mac-source" && $9 == "-j" && $10 == "MARK" \
            && (mac == "" || toupper($8) == toupper(mac)) { sub(/^-A FORWARD /, ""); print }' \
    | while read -r _um_spec; do
        iptables -t mangle -D FORWARD $_um_spec 2>/dev/null
    done
    return 0
}

# Lists the per-client upload marks as "|mac=class||mac=class|" (lower case, class id in decimal). Returns 1 when the table cannot be listed
# (an iptables without -S); the callers then do what they did before.
_qos_marks() {
    local _ml _mm _mv _mo="" _mr=1
    _ml=$(iptables -t mangle -S FORWARD 2>/dev/null | $BB awk -v br="$HOTSPOT_BR" '
        $1 == "-P" { print "P" }
        $1 == "-A" && $3 == "-i" && $4 == br && $5 == "-m" && $6 == "mac" && $7 == "--mac-source" && $9 == "-j" && $10 == "MARK" { print tolower($8), $12 }')
    while read -r _mm _mv; do
        [ "$_mm" = "P" ] && _mr=0
        _mv=${_mv%%/*}
        case "$_mv" in ''|*[!0-9a-fA-Fx]*) continue ;; esac
        _mo="$_mo|$_mm=$(( _mv ))|"
    done <<EOT
$_ml
EOT
    printf '%s' "$_mo"
    return $_mr
}
# True when the only mark of the client is the one of this class.
_qos_mark_ok() {   # MARKS MAC CID
    local _ko="${1#*"|$2="}"
    [ "$_ko" != "$1" ] || return 1
    case "$_ko" in *"|$2="*) return 1 ;; "$3|"*) return 0 ;; esac
    return 1
}
# True when another client's mark carries this class.
_qos_class_shared() {   # MARKS MAC CID
    printf '%s' "$1" | $BB tr '|' '\n' | $BB grep -v "^$2=" | $BB grep -q "=$3\$"
}
_qos_class_del() {   # CID
    tc filter del dev $QOS_WAN_INT parent 1:0 prio $1 2>/dev/null
    tc qdisc  del dev $QOS_WAN_INT parent 1:$1 2>/dev/null
    tc class  del dev $QOS_WAN_INT classid 1:$1 2>/dev/null
    tc filter del dev $HOTSPOT_BR protocol ip parent 2:0 prio $1 2>/dev/null
    tc qdisc  del dev $HOTSPOT_BR parent 2:$1 2>/dev/null
    tc class  del dev $HOTSPOT_BR classid 2:$1 2>/dev/null
}
# Removes the classes a client was in, as its marks tell (its address may have changed since), except KEEP and any class that another client has now.
_qos_class_free() {   # MARKS MAC [KEEP]
    local _fr="$1" _fc
    while :; do
        case "$_fr" in *"|$2="*) ;; *) break ;; esac
        _fr=${_fr#*"|$2="}; _fc=${_fr%%"|"*}
        [ "$_fc" = "${3:-}" ] && continue
        _qos_class_shared "$1" "$2" "$_fc" || _qos_class_del "$_fc"
    done
}
# Puts the client's upload mark right: the one of this class and no other. The class of an earlier address goes, unless another client has it now.
_qos_mark_set() {   # MAC CID
    local _sm
    _sm=$(_qos_marks) && _qos_class_free "$_sm" "$1" "$2"
    _qos_user_marks_del "$1"        # a mark from an earlier IP or an earlier start must not stay below the new one
    iptables -t mangle -I FORWARD 1 -i $HOTSPOT_BR -m mac --mac-source "$1" -j MARK --set-mark $2 2>/dev/null
}

add_user_qos() {
    local mac=$1 ip cid _rate
    ip=$(get_ip_for_mac "$mac")
    [ -z "$ip" ] && return
    cid=$(ip_to_cid "$ip")
    [ -z "$cid" ] && return

    if qos_autorate_on; then local AR_GLOBAL="${AR_GLOBAL:-$GLOBAL_RATE}"; local GLOBAL_RATE="$(_ar_ceil_kbit)kbit"; fi
    # Normalise rate strings (handles bare m/k/g and mbps/kbps suffixes)
    GLOBAL_RATE=$(_norm_rate "$GLOBAL_RATE")
    PER_USER_RATE=$(_norm_rate "$PER_USER_RATE")

    # Equal Bandwidth Sharing: use GLOBAL_RATE divided by the number of
    # online sessions as the guaranteed floor instead of the fixed
    # PER_USER_RATE. ceil stays GLOBAL_RATE either way (below), so a lone
    # active client can still borrow up to the full pipe when idle.
    case "${EQUAL_SHARING_ENABLED:-0}" in
        1|yes|true) _rate="$(_qos_equal_share_kbit)kbit" ;;
        *)          _rate="$PER_USER_RATE" ;;
    esac
    qos_autorate_on && _rate="$(_qos_equal_share_kbit)kbit"

    # Split this user's own guaranteed rate/ceil between two real HTB child
    # classes instead of an unbounded strict-priority prio qdisc: Band 1
    # (realtime) gets a small guaranteed floor and a ceil capped at
    # QOS_VIP_CEIL_PCT of GLOBAL_RATE; Band 2 (bulk) gets the rest of the
    # floor and can still borrow up to GLOBAL_RATE when Band 1 is idle. A
    # sustained realtime stream (games, calls) can no longer fully starve
    # this same user's own downloads the way the old plain prio qdisc could.
    local _rate_kbit _global_kbit _vip_rate _vip_ceil _bulk_rate _vip_limit _bulk_limit
    _rate_kbit=$(_rate_to_kbit "$_rate")
    _global_kbit=$(_rate_to_kbit "$GLOBAL_RATE")
    _vip_rate=$(( _rate_kbit * ${QOS_VIP_FLOOR_PCT:-20} / 100 ))
    [ "$_vip_rate" -lt 4 ] && _vip_rate=4
    _bulk_rate=$(( _rate_kbit - _vip_rate ))
    [ "$_bulk_rate" -lt 4 ] && _bulk_rate=4
    _vip_ceil=$(( _global_kbit * ${QOS_VIP_CEIL_PCT:-40} / 100 ))
    [ "$_vip_ceil" -lt "$_vip_rate" ] && _vip_ceil=$_vip_rate
    # OPTIMIZATION: SFQ limits sized to the rate actually assigned instead of
    # a fixed count, so worst-case self-queueing delay stays roughly constant
    # instead of ballooning on slower (e.g. LTE) links. When fq_codel is the
    # active qdisc (QOS_QDISC, resolved by qos_qdisc_resolve() in setup_qos)
    # its options are scaled to the same rate instead - see _qos_fq_codel_args().
    # cake needs neither: it uses QOS_CAKE_ARGS and sizes itself (see _qos_add_leaf()).
    [ -n "$QOS_QDISC_EFFECTIVE" ] || qos_qdisc_resolve
    local _vip_fq="" _bulk_fq=""
    _vip_limit=$(_qos_sfq_limit "$_rate_kbit" "${QOS_VIP_TARGET_MS:-40}" 32)
    _bulk_limit=$(_qos_sfq_limit "$_rate_kbit" "${QOS_BULK_TARGET_MS:-80}" 64)
    if [ "$QOS_QDISC_EFFECTIVE" = "fq_codel" ]; then
        _vip_fq=$(_qos_fq_codel_args "$_rate_kbit" 32 128)
        _bulk_fq=$(_qos_fq_codel_args "$_rate_kbit" 128 256)
    fi

    _qos_mark_set "$mac" "$cid"

    # Qdisc handles must be unique per interface, also between clients: the class id is 405..654 or 1655..2422 (ip_to_cid), the offsets
    # 0, 2100, 4200 (upload) and 500, 3100, 5200 (download) keep the six groups apart.
    # ============================================================
    # UPLOAD (WAN) Leaf QoS - Gaming Prioritization
    # ============================================================
    tc class add dev $QOS_WAN_INT parent 1:1 classid 1:$cid htb rate $_rate ceil $GLOBAL_RATE burst $PER_USER_BURST quantum 1500 2>/dev/null
    
    # Band 1 (Gaming/VIP) and Band 2 (Bulk) as real rate-limited HTB
    # children - see comment above on why this replaced the old unbounded
    # prio qdisc. Unmatched traffic defaults to Band 2 ("default 2").
    # The two bands MUST hang off an inner root class ($cid:1), not sit
    # directly under the qdisc: an HTB class whose parent is the qdisc itself
    # has nobody to borrow from, so "ceil" is ignored and it is hard-capped at
    # its "rate" (frozen at creation time from the then-current session count,
    # never touched by qos_rebalance_equal_share). Hanging them under $cid:1
    # (rate=ceil=GLOBAL_RATE) lets Band 2 really borrow up to GLOBAL_RATE; the
    # outer class 1:$cid is what enforces this user's share/ceil.
    # Minors are hex: $cid:1 inner root, $cid:10 Band 1, $cid:20 Band 2.
    tc qdisc add dev $QOS_WAN_INT parent 1:$cid handle ${cid}: htb default 20 r2q 1 2>/dev/null
    tc class add dev $QOS_WAN_INT parent ${cid}: classid $cid:1 htb rate $GLOBAL_RATE ceil $GLOBAL_RATE burst $PER_USER_BURST 2>/dev/null
    tc class add dev $QOS_WAN_INT parent ${cid}:1 classid $cid:10 htb rate ${_vip_rate}kbit ceil ${_vip_ceil}kbit burst 4k quantum 1500 prio 0 2>/dev/null
    tc class add dev $QOS_WAN_INT parent ${cid}:1 classid $cid:20 htb rate ${_bulk_rate}kbit ceil $GLOBAL_RATE burst $PER_USER_BURST quantum 1500 prio 1 2>/dev/null

    _qos_add_leaf $QOS_WAN_INT ${cid}:10 $((cid+2100)): "$_vip_limit" "$_vip_fq"
    _qos_add_leaf $QOS_WAN_INT ${cid}:20 $((cid+4200)): "$_bulk_limit" "$_bulk_fq"
    
    tc filter add dev $QOS_WAN_INT parent 1:0 prio $cid handle $cid fw flowid 1:$cid 2>/dev/null
    
    # Band 1 Filters: Route Games (UDP < 512B), Ping (ICMP), DNS, and small TCP ACKs (< 128B) into the VIP Lane
    tc filter add dev $QOS_WAN_INT parent ${cid}:0 protocol ip prio 1 u32 match ip protocol 17 0xff match u16 0x0000 0xfe00 at 2 flowid ${cid}:10 2>/dev/null
    tc filter add dev $QOS_WAN_INT parent ${cid}:0 protocol ip prio 2 u32 match ip protocol 1 0xff flowid ${cid}:10 2>/dev/null
    tc filter add dev $QOS_WAN_INT parent ${cid}:0 protocol ip prio 3 u32 match ip protocol 6 0xff match u16 0x0000 0xff80 at 2 flowid ${cid}:10 2>/dev/null
    # OPTIMIZATION: Catch outbound DNS (UDP 53) for fast domain resolution
    tc filter add dev $QOS_WAN_INT parent ${cid}:0 protocol ip prio 4 u32 match ip protocol 17 0xff match ip dport 53 0xffff flowid ${cid}:10 2>/dev/null
    # DSCP EF (VoIP/video, e.g. Zoom/Meet/Messenger RTP - typically
    # ~1000-1200B, misses the <512B rule above) and AF41. DSCP is the top 6
    # bits of the TOS byte, so match the shifted byte value with the bottom
    # 2 ECN bits masked off: EF=0x2e<<2=0xb8, AF41=0x22<<2=0x88. Only catches
    # traffic actually marked - many Android/browser WebRTC stacks don't set
    # DSCP at all, so this is a partial win on top of the size-based rules.
    tc filter add dev $QOS_WAN_INT parent ${cid}:0 protocol ip prio 5 u32 match ip tos 0xb8 0xfc flowid ${cid}:10 2>/dev/null
    tc filter add dev $QOS_WAN_INT parent ${cid}:0 protocol ip prio 6 u32 match ip tos 0x88 0xfc flowid ${cid}:10 2>/dev/null

    # ============================================================
    # DOWNLOAD (LAN Bridge) Leaf QoS - Gaming Prioritization
    # ============================================================
    tc class add dev $HOTSPOT_BR parent 2:1 classid 2:$cid htb rate $_rate ceil $GLOBAL_RATE burst $PER_USER_BURST quantum 1500 2>/dev/null
    
    # Same inner-root layout as the upload side above (see comment there).
    tc qdisc add dev $HOTSPOT_BR parent 2:$cid handle $((cid+500)): htb default 20 r2q 1 2>/dev/null
    tc class add dev $HOTSPOT_BR parent $((cid+500)): classid $((cid+500)):1 htb rate $GLOBAL_RATE ceil $GLOBAL_RATE burst $PER_USER_BURST 2>/dev/null
    tc class add dev $HOTSPOT_BR parent $((cid+500)):1 classid $((cid+500)):10 htb rate ${_vip_rate}kbit ceil ${_vip_ceil}kbit burst 4k quantum 1500 prio 0 2>/dev/null
    tc class add dev $HOTSPOT_BR parent $((cid+500)):1 classid $((cid+500)):20 htb rate ${_bulk_rate}kbit ceil $GLOBAL_RATE burst $PER_USER_BURST quantum 1500 prio 1 2>/dev/null
    
    # OPTIMIZATION: Same rate-scaled limits for download (Bridge)
    _qos_add_leaf $HOTSPOT_BR $((cid+500)):10 $((cid+3100)): "$_vip_limit" "$_vip_fq"
    _qos_add_leaf $HOTSPOT_BR $((cid+500)):20 $((cid+5200)): "$_bulk_limit" "$_bulk_fq"

    tc filter add dev $HOTSPOT_BR protocol ip parent 2:0 prio $cid u32 match ip dst $ip/32 flowid 2:$cid 2>/dev/null
    
    # Band 1 Filters for Download
    tc filter add dev $HOTSPOT_BR parent $((cid+500)):0 protocol ip prio 1 u32 match ip protocol 17 0xff match u16 0x0000 0xfe00 at 2 flowid $((cid+500)):10 2>/dev/null
    tc filter add dev $HOTSPOT_BR parent $((cid+500)):0 protocol ip prio 2 u32 match ip protocol 1 0xff flowid $((cid+500)):10 2>/dev/null
    tc filter add dev $HOTSPOT_BR parent $((cid+500)):0 protocol ip prio 3 u32 match ip protocol 6 0xff match u16 0x0000 0xff80 at 2 flowid $((cid+500)):10 2>/dev/null
    # OPTIMIZATION: Catch inbound DNS replies (UDP 53)
    tc filter add dev $HOTSPOT_BR parent $((cid+500)):0 protocol ip prio 4 u32 match ip protocol 17 0xff match ip sport 53 0xffff flowid $((cid+500)):10 2>/dev/null
    # DSCP: same EF/AF41 rationale as the upload side above.
    tc filter add dev $HOTSPOT_BR parent $((cid+500)):0 protocol ip prio 5 u32 match ip tos 0xb8 0xfc flowid $((cid+500)):10 2>/dev/null
    tc filter add dev $HOTSPOT_BR parent $((cid+500)):0 protocol ip prio 6 u32 match ip tos 0x88 0xfc flowid $((cid+500)):10 2>/dev/null
}




del_user_qos() {
    local mac=$1 ip cid _dm
    # by the marks first: this needs no IP, and it finds the class of an earlier address too
    _dm=$(_qos_marks) && _qos_class_free "$_dm" "$mac"
    _qos_user_marks_del "$mac"
    ip=$(get_ip_for_mac "$mac")
    [ -z "$ip" ] && ip=$($BB grep -i "^$mac " "$IP_MAP_FILE" 2>/dev/null | $BB awk '{print $2}')
    [ -z "$ip" ] && return
    cid=$(ip_to_cid "$ip")
    [ -z "$cid" ] && return
    iptables -t mangle -D FORWARD -i $HOTSPOT_BR -m mac --mac-source "$mac" -j MARK --set-mark $cid 2>/dev/null
    _qos_class_shared "$_dm" "$mac" "$cid" || _qos_class_del "$cid"     # another client may have this address by now
    $BB grep -vi "^$mac " "$IP_MAP_FILE" > /tmp/ip_map_del.tmp 2>/dev/null
    $BB mv /tmp/ip_map_del.tmp "$IP_MAP_FILE"
}

# One client of restore_qos_sessions. Its class exists: that is not enough, the class may be one that an earlier client of the same address left
# behind, and then this client has no upload mark, or still the mark of its own earlier address. The class itself is the same for
# everyone and its download filter goes by address, so it is kept and only the mark is put right. Uses and refreshes _qm / _qm_ok.
_qos_restore_one() {   # MAC CID
    if tc class show dev $QOS_WAN_INT parent 1: classid 1:$2 2>/dev/null | $BB grep -q ":"; then
        [ "$_qm_ok" = "1" ] || return 0
        _qos_mark_ok "$_qm" "$1" "$2" && return 0
        _qos_mark_set "$1" "$2"
    else
        add_user_qos "$1"
    fi
    _qm=$(_qos_marks) && _qm_ok=1 || _qm_ok=0
}

# ── All customers in one go ─────────────────────────────────────────────────
# The checks that look at every customer used about 15 programs for each one, every second. These do the same with one awk for all of them.
# Awk functions for that. Input: `t=map "$IP_MAP_FILE" t=nb -` (the output of `ip neigh show dev`), then the caller's own parts; -v g= and b= are
# the portal's address and PORTAL_BITS. addr(MAC) gives the address as get_ip_for_mac does and sets FIX=1 when get_ip_for_mac has something to put
# right (an unused old entry, another address in the map); cid(IP) is ip_to_cid.
_HS_AWK='
    function addr(m,   i) {
        m = tolower(m); FIX = 0
        if (!(m in nip)) return (m in known) ? known[m] : ""
        if (!(m in known) || known[m] != nip[m] || lines[m] > 1 || owners[nip[m]] > 1) FIX = 1
        if (ntop[m] > 1) for (i = 1; i <= ncnt[m]; i++) if (nst[m, i] == 1) FIX = 1
        return nip[m]
    }
    function cid(ip,   p, h) {
        if (split(ip, p, ".") != 4 || p[1] != ga[1] || p[2] != ga[2] || int((p[3] * 256 + p[4]) / gs) != gn) return ""
        h = (p[3] * 256 + p[4]) % gs
        return (h < 5 || h > gs - 2) ? "" : (h <= 254) ? h + 400 : h + 1400
    }
    BEGIN { split(g, ga, "."); gs = (b == 22) ? 1024 : (b == 23) ? 512 : 256; gn = int((ga[3] * 256 + ga[4]) / gs) }
    t == "map" { if ($2 != "") { k = tolower($1); lines[k]++; owners[$2]++; if (!(k in known)) known[k] = $2 } next }
    t == "nb" && $1 !~ /^#/ {
        hw = ""; for (i = 2; i < NF; i++) if ($i == "lladdr") hw = tolower($(i + 1))
        if (hw == "" || $NF == "FAILED" || $1 !~ /^[0-9.]+$/) next
        st = ($NF == "REACHABLE" || $NF == "PERMANENT") ? 3 : ($NF == "DELAY" || $NF == "PROBE") ? 2 : 1
        at[$1] = hw; nst[hw, ++ncnt[hw]] = st; sc = st * 2 + ((hw in known) && $1 == known[hw])
        if (sc > nbest[hw]) { nbest[hw] = sc; nip[hw] = $1; ntop[hw] = st }
        next
    }
    (t == "nb" || t ~ /^#/) && $1 ~ /^#/ { t = $1; next }     # "#tc" and the like: the next part of the same input
'
_hs_file() { if [ -f "$1" ]; then _HSF="$1"; else _HSF=/dev/null; fi; }     # sets _HSF: awk stops at a file that is not there

# "MAC CID" of every running time session
_running_cids() {   # NOW
    local _rm _rs
    _hs_file "$IP_MAP_FILE"; _rm=$_HSF; _hs_file "$SESSION_FILE"; _rs=$_HSF
    ip -f inet neigh show dev "$HOTSPOT_BR" 2>/dev/null | $BB awk -v g="$PORTAL_IP" -v b="${PORTAL_BITS:-24}" -v now="$1" "$_HS_AWK"'
        t == "ses" && $2 + 0 > now { c = cid(addr($1)); if (c != "") print $1, c }' t=map "$_rm" t=nb - t=ses "$_rs"
}

# The running sessions (time and data) whose class or upload mark is missing or wrong, or whose address needs a look: one MAC per line
_qos_sessions_to_fix() {   # NOW MARKS MARKS_OK
    local _rm _rs _rd
    _hs_file "$IP_MAP_FILE"; _rm=$_HSF; _hs_file "$SESSION_FILE"; _rs=$_HSF; _hs_file "$DATA_ACTIVE_FILE"; _rd=$_HSF
    { ip -f inet neigh show dev "$HOTSPOT_BR" 2>/dev/null; echo "#tc"; tc class show dev $QOS_WAN_INT parent 1: 2>/dev/null; } \
        | $BB awk -v g="$PORTAL_IP" -v b="${PORTAL_BITS:-24}" -v now="$1" -v marks="$2" -v mok="$3" "$_HS_AWK"'
        function look(m,   c) {
            c = cid(addr(m)); if (c == "" || (m in done)) return
            if (FIX || !(("1:" c) in cls) || (mok == 1 && (mn[tolower(m)] != 1 || mv[tolower(m)] != c))) { done[m] = 1; print m }
        }
        BEGIN { n = split(marks, q, "|"); for (i = 1; i <= n; i++) if (split(q[i], x, "=") == 2) { mn[x[1]]++; mv[x[1]] = x[2] } }
        t == "#tc" { if ($1 == "class") cls[$3] = 1; next }
        t == "ses" { if ($2 + 0 > now) look($1); next }
        t == "data" { if ($5 != "" && $5 != "0") look($1) }' t=map "$_rm" t=nb - t=ses "$_rs" t=data "$_rd"
}

restore_qos_sessions() {
    [ -f "$SESSION_FILE" ] || [ -s "$DATA_ACTIVE_FILE" ] || return
    local NOW mac ip cid _qm _qm_ok=1 _fixl _dx
    _qm=$(_qos_marks) || _qm_ok=0
    read -r NOW _dx < /proc/uptime; NOW=${NOW%%.*}
    # Running data sessions too (spec 8.1 row 5, A-8: a data session never runs without its class, or its download would be free). A row at REMAIN 0
    # is skipped: its class was removed by the cut-off (D-35) and must not come back (this runs every 30 s from the watchdog, under _lock).
    # "parent 1:" there scopes the kernel-side dump to the root HTB (see the note in check_inactivity).
    _fixl=$(_qos_sessions_to_fix "$NOW" "$_qm" "$_qm_ok")
    for mac in $_fixl; do
        ip=$(get_ip_for_mac "$mac")
        [ -z "$ip" ] && continue
        cid=$(ip_to_cid "$ip")
        [ -z "$cid" ] && continue
        _qos_restore_one "$mac" "$cid"
    done
    # A newly (re)created class above changes how many sessions are online,
    # so re-spread the equal share across everyone once, in a single pass,
    # rather than after each individual add_user_qos call.
    qos_rebalance_equal_share
}

start_dhcp() {
    local _ds="${DHCP_START:-5}" _de="${DHCP_END:-254}"
    portal_geom
    [ "$_de" -gt $(( PG_SIZE - 2 )) ] 2>/dev/null && _de=$(( PG_SIZE - 2 ))
    $BB touch /tmp/udhcpd.leases
    $BB cat > /tmp/hotspot_dhcp.conf << EOF
start           $(portal_ip_at "$_ds")
end             $(portal_ip_at "$_de")
max_leases      $(( _de - _ds + 1 ))
interface       $HOTSPOT_BR
option subnet   $PG_MASK
option router   $PORTAL_IP
option dns      ${DHCP_DNS:-1.1.1.1}
lease_file      /tmp/udhcpd.leases
pidfile         /tmp/hotspot_dhcp.pid
EOF
    if [ "$COIN_ENABLED" = "1" ] && [ -n "$NODEMCU_MAC" ] && [ "${NODEMCU_1_ENABLED:-1}" = "1" ]; then
        printf 'static_lease    %s %s\n' "$(format_mac "$NODEMCU_MAC")" "$NODEMCU_IP" >> /tmp/hotspot_dhcp.conf
    fi
    # Additional coin acceptor units (#2+), each pinned to its own IP the same
    # way the primary is above. A malformed/blank row is skipped rather than
    # aborting the whole lease file.
    if [ "$COIN_ENABLED" = "1" ] && [ -f "$NODEMCU_EXTRA_FILE" ]; then
        while IFS='|' read -r _nid _ntitle _nip _nmac _nport _npsk _nen; do
            case "$_nid" in ''|*[!0-9]*) continue ;; esac
            [ "${_nen:-1}" = "1" ] || continue
            [ -n "$_nmac" ] && [ -n "$_nip" ] || continue
            printf 'static_lease    %s %s\n' "$(format_mac "$_nmac")" "$_nip" >> /tmp/hotspot_dhcp.conf
        done < "$NODEMCU_EXTRA_FILE"
    fi
    $BB udhcpd /tmp/hotspot_dhcp.conf
}

# ============================================================
# ANTI-TETHERING
# Marks tethered packets (TTL=62 Android/Linux, TTL=126 Windows) via iptables
# mangle FORWARD *before* MASQUERADE rewrites the source IP, scoped to the
# hotspot bridge (-i $HOTSPOT_BR) so br0 LAN devices are never affected.
# The netfilter mark (0x666) survives NAT and is read by a fw classifier on
# WAN egress — the same mark+fw mechanism already used by per-user QoS.
# Two layers, BOTH active whenever they can be set up:
#
# Layer 1 - TTL clamp (downstream), MikroTik-style. Every packet leaving toward
# the hotspot bridge gets TTL=1 (iptables -t mangle -A POSTROUTING -o
# $HOTSPOT_BR -j TTL --ttl-set 1, the same as RouterOS "change-ttl
# new-ttl=set:1 out-interface=br1"). A client that is the packet's final
# destination accepts TTL=1 fine; a phone/router that tries to forward it onward
# to a tethered device decrements it to 0 and drops it, so tethering gets no
# replies. xt_HL.ko is sideloaded from $ANTITETHER_HL_KO when the kernel/iptables
# can't already do `-j TTL`.
#
# Layer 2 - TTL detection (upstream), the mark+choke described above. It is kept
# alongside the clamp, not replaced by it: a client that defeats the clamp by
# rewriting inbound TTLs on its own phone still sends its tethered device's
# packets one hop lower, and this layer catches them - so both ends have to be
# defeated. xt_hl.ko is sideloaded from $ANTITETHER_TTL_KO for the `-m ttl`
# match. If that (or the rules) fail, the original fallbacks apply: bare tc u32
# TTL match on the hotspot bridge ingress, then TOS+u32 at WAN egress. In those
# modes the choke still works but cannot distinguish br0 LAN devices
# that happen to arrive with TTL=62/126 (secondary-router scenario).
#
# The layers are independent: either can be unavailable without affecting the
# other, and with neither the hotspot just runs without anti-tether.
# ============================================================
#supported iptables modules:
# string state physdev mac limit conntrack conntrack
# conntrack connlabel comment set connmark2 connmark mark2 mark icmp weburl tcpmss
# iprange tos dscp dns set set set set set udplite udp tcp
# Capability probes. Each adds a rule that can never match real traffic (a
# never-existing interface / lo) and removes it again. A probe fails if the
# kernel lacks the match/target OR the userspace iptables lacks the matching
# extension - either way the real rules would fail too. iptables' complaint is
# left in $_AT_ERR.
_at_probe_ttl_target() {    # is `-j TTL` usable?
    _AT_ERR=$(iptables -t mangle -A POSTROUTING -o lmeprobe0 -j TTL --ttl-set 1 2>&1) || return 1
    iptables -t mangle -D POSTROUTING -o lmeprobe0 -j TTL --ttl-set 1 2>/dev/null
    return 0
}
_at_probe_ttl_match() {     # is `-m ttl` usable?
    _AT_ERR=$(iptables -t mangle -A FORWARD -i lo -m ttl --ttl-eq 62 -j RETURN 2>&1) || return 1
    iptables -t mangle -D FORWARD -i lo -m ttl --ttl-eq 62 -j RETURN 2>/dev/null
    return 0
}

# Log why a tier's sideload didn't pan out - once per tier per process,
# setup_anti_tether() runs on every hotspot (re)start and shouldn't spam syslog.
_at_note() {
    case "$_AT_NOTED" in *" $1 "*) return 0 ;; esac
    _AT_NOTED="$_AT_NOTED $1 "
    logger -t lmehspt "anti-tether: $2" 2>/dev/null
}

# _at_ko_ready <tier> <ko> <module> <probe-fn>
# 0 if <probe-fn> passes, insmod'ing <ko> first when it doesn't. Checks BEFORE
# insmod, so a kernel with the feature built in (or the module already loaded)
# never touches the .ko. Never fatal by itself: the caller decides what to do
# without it, so a missing, incompatible or unusable .ko just means that layer
# is skipped (or, for the match, the original fallbacks are used).
_at_ko_ready() {
    local tier="$1" ko="$2" mod="$3" probe="$4" ins err
    $probe && return 0
    if [ ! -f "$ko" ]; then
        _at_note "$tier" "$ko not found"
        return 1
    fi
    # Already resident yet iptables still can't use it: re-insmod can't help
    # (typically the userspace iptables has no matching extension).
    if grep -q "^$mod " /proc/modules 2>/dev/null; then
        err=$(printf '%s\n' "$_AT_ERR" | $BB head -n 1 | $BB cut -c1-100)
        _at_note "$tier" "$mod loaded but iptables can't use it${err:+ ($err)}"
        return 1
    fi
    if type insmod >/dev/null 2>&1; then ins="insmod"; else ins="$BB insmod"; fi
    err=$($ins "$ko" 2>&1)
    if $probe; then
        logger -t lmehspt "anti-tether: loaded $ko" 2>/dev/null
        return 0
    fi
    # Prefer insmod's own reason ("Invalid module format"...); else iptables'.
    [ -n "$err" ] || err="$_AT_ERR"
    err=$(printf '%s\n' "$err" | $BB head -n 1 | $BB sed 's/^.*: //' | $BB cut -c1-100)
    _at_note "$tier" "could not sideload $mod${err:+ ($err)}"
    return 1
}

# Remove EVERY copy of the anti-tether TTL marks (all variants: 63/127 are what
# older releases used, 62/61/126/125 what setup_anti_tether adds now). Needed
# because setup_anti_tether is reached from three places (firewall setup, the end
# of setup_qos, the watchdog hot-toggle) and appends with -A: on a router that had
# been started and rebuilt, one set per call piled up (12 rules counted), and the
# teardown's single -D per value left 8 of them behind with no 1:666 filter or
# class to catch them. Bounded loop like _qos_catchall_mark_del; -D fails once
# no copy is left (or when `-m ttl` is unusable), which ends the loop.
_at_marks_del() {
    local _t _i
    for _t in 63 62 61 127 126 125; do
        _i=0
        while [ "$_i" -lt 32 ] && iptables -t mangle -D FORWARD -i "$HOTSPOT_BR" -m ttl --ttl-eq "$_t" -j MARK --set-mark 0x666 2>/dev/null; do
            _i=$((_i + 1))
        done
    done
    return 0
}

setup_anti_tether() {
    local wan_if
    wan_if="$QOS_WAN_INT"

    # Layer 1: clamp TTL to 1 on everything leaving toward the hotspot
    # (MikroTik-style, see header). Delete-then-add keeps it to exactly one
    # rule however often setup runs. If the target can't be sideloaded or the
    # rule is refused this layer is simply skipped - it does NOT end setup, so
    # layer 2 below always gets its turn.
    if _at_ko_ready "ttl-target" "$ANTITETHER_HL_KO" xt_HL _at_probe_ttl_target; then
        iptables -t mangle -D POSTROUTING -o "$HOTSPOT_BR" -j TTL --ttl-set 1 2>/dev/null
        if iptables -t mangle -A POSTROUTING -o "$HOTSPOT_BR" -j TTL --ttl-set 1 2>/dev/null; then
            logger -t lmehspt "anti-tether: TTL clamp active on $HOTSPOT_BR (-j TTL --ttl-set 1)" 2>/dev/null
        else
            _at_note "ttl-rule" "TTL target loaded but the POSTROUTING rule was refused - no TTL clamp"
        fi
    fi

    # Layer 2: upstream TTL detection.
    # 1. Add the Choke Class to the active WAN interface (1kbit ≈ 0 speed)
    tc class add dev "$wan_if" parent 1:1 classid 1:666 htb rate 1kbit ceil 1kbit burst 1k 2>/dev/null

    # 1b. Sideload xt_hl.ko if `-m ttl` isn't usable yet. Result deliberately
    # ignored: if it didn't work, step 2 fails exactly as it always did and the
    # original fallbacks below take over.
    _at_ko_ready "ttl-match" "$ANTITETHER_TTL_KO" xt_hl _at_probe_ttl_match

    # 1c. Start from no marks: the set below is appended, so a second call (or a
    # rebuild after a start) would otherwise stack another copy.
    _at_marks_del

    # 2. Preferred path: mark tethered packets at FORWARD stage using xt_ttl
    # Note: Linux routes the packet (decrementing TTL by 1) BEFORE traversing the FORWARD chain.
    # Therefore, a normal device (TTL 64 or 128) will have a TTL of 63 or 127 in FORWARD.
    # A tethered device (TTL 63 or 127) will have a TTL of 62 or 126 in FORWARD.
    # We must match 62, 61, 126, and 125 here to avoid falsely blocking normal users.
    if iptables -t mangle -A FORWARD -i "$HOTSPOT_BR" -m ttl --ttl-eq 62  -j MARK --set-mark 0x666 2>/dev/null \
    && iptables -t mangle -A FORWARD -i "$HOTSPOT_BR" -m ttl --ttl-eq 61  -j MARK --set-mark 0x666 2>/dev/null \
    && iptables -t mangle -A FORWARD -i "$HOTSPOT_BR" -m ttl --ttl-eq 126 -j MARK --set-mark 0x666 2>/dev/null \
    && iptables -t mangle -A FORWARD -i "$HOTSPOT_BR" -m ttl --ttl-eq 125 -j MARK --set-mark 0x666 2>/dev/null; then
        tc filter add dev "$wan_if" parent 1:0 prio 1 handle 0x666 fw flowid 1:666 2>/dev/null
        return
    fi

    # Clean up partial state if xt_ttl failed
    _at_marks_del

    # Fallback A: Try Ingress filtering directly on the Hotspot Bridge.
    # This is 100% safe as it physically acts on br1 and cannot touch br0.
    # Note: Ingress runs before routing. The TTL has NOT been decremented yet.
    # Checking for 63, 62, 127, 126 here is STILL CORRECT.
    if tc qdisc add dev "$HOTSPOT_BR" handle ffff: ingress 2>/dev/null; then
        # Add each TTL rule independently; u32 entries under the same prio coexist
        _at_ok=0
        tc filter add dev "$HOTSPOT_BR" parent ffff: protocol ip prio 1 u32 match u8 63  0xff at 8 police rate 1kbit burst 1k drop 2>/dev/null && _at_ok=1
        tc filter add dev "$HOTSPOT_BR" parent ffff: protocol ip prio 1 u32 match u8 62  0xff at 8 police rate 1kbit burst 1k drop 2>/dev/null && _at_ok=1
        tc filter add dev "$HOTSPOT_BR" parent ffff: protocol ip prio 1 u32 match u8 127 0xff at 8 police rate 1kbit burst 1k drop 2>/dev/null && _at_ok=1
        tc filter add dev "$HOTSPOT_BR" parent ffff: protocol ip prio 1 u32 match u8 126 0xff at 8 police rate 1kbit burst 1k drop 2>/dev/null && _at_ok=1
        [ "$_at_ok" = "1" ] && return
        tc qdisc del dev "$HOTSPOT_BR" ingress 2>/dev/null
    fi

    # Fallback B: Try iptables TOS injection (older, highly compatible target)
    iptables -t mangle -D FORWARD -i "$HOTSPOT_BR" -j TOS --set-tos 0x10 2>/dev/null
    if iptables -t mangle -A FORWARD -i "$HOTSPOT_BR" -j TOS --set-tos 0x10 2>/dev/null; then
        # This matches packets on the WAN egress, so routing has already decremented the TTL.
        # Like the Preferred path, we must match 62, 61, 126, 125 here.
        tc filter add dev "$wan_if" parent 1:0 protocol ip prio 1 u32 match u8 62  0xff at 8 match u8 0x10 0xff at 1 flowid 1:666 2>/dev/null
        tc filter add dev "$wan_if" parent 1:0 protocol ip prio 1 u32 match u8 61  0xff at 8 match u8 0x10 0xff at 1 flowid 1:666 2>/dev/null
        tc filter add dev "$wan_if" parent 1:0 protocol ip prio 1 u32 match u8 126 0xff at 8 match u8 0x10 0xff at 1 flowid 1:666 2>/dev/null
        tc filter add dev "$wan_if" parent 1:0 protocol ip prio 1 u32 match u8 125 0xff at 8 match u8 0x10 0xff at 1 flowid 1:666 2>/dev/null
        return
    fi
}

teardown_anti_tether() {
    local wan_if
    wan_if="$QOS_WAN_INT"

    # Tier 0 TTL clamp (see setup_anti_tether)
    iptables -t mangle -D POSTROUTING -o "$HOTSPOT_BR" -j TTL --ttl-set 1 2>/dev/null

    # Remove direct ingress filters (this also removes all tc filters under ffff:)
    tc qdisc del dev "$HOTSPOT_BR" ingress 2>/dev/null

    # Remove iptables mangle marks (single-hop and double-hop, all TTL variants,
    # every copy; the old buggy values 63/127 are still covered, see _at_marks_del)
    _at_marks_del
    iptables -t mangle -D FORWARD -i "$HOTSPOT_BR" -j TOS --set-tos 0x10 2>/dev/null

    # Remove prio 1 tc filters (fw classifier + u32 Fallback B rules)
    tc filter del dev "$wan_if" parent 1:0 prio 1 2>/dev/null

    # Remove the choke class
    tc class  del dev "$wan_if" classid 1:666 2>/dev/null
}
# Leaf under the shared unauthenticated-client class.  $1 dev  $2 parent
# $3 handle  $4 flow-hash key (src for upload, dst for download)
#   cake active -> cake: triple-isolate gives every unauth client its own fair
#                  share (and nat sees past the WAN-side MASQUERADE), so the
#                  PCQ emulation below is not needed. NO flow-hash filter is
#                  attached: a tc filter on cake overrides cake's own flow
#                  hashing and would collapse each host into a single flow.
#   otherwise   -> SFQ with a low packet limit (12) to drop early and trigger
#                  TCP backoff, plus PCQ emulation: a flow classifier forcing
#                  SFQ to hash strictly by $4 (per-IP, not per-connection).
# If cake cannot be attached it falls through to the SFQ path (also when cake is
# forced: this is the shared unauthenticated bucket, not a client queue, and it
# must never be left unshaped).
_qos_add_unauth_leaf() {
    if [ "$QOS_QDISC_EFFECTIVE" = "cake" ] && \
       "$QOS_CAKE_TC" qdisc add dev "$1" parent "$2" handle "$3" cake $QOS_CAKE_ARGS 2>/dev/null; then
        return 0
    fi
    tc qdisc add dev "$1" parent "$2" handle "$3" sfq perturb 10 limit 12
    tc filter add dev "$1" parent "$3" protocol ip prio 1 flow hash keys "$4" perturb 10 divisor 1024 2>/dev/null
}

# Burst (plain bytes) for the shared upload root class 1:1: one timer tick of
# credit at the class rate, plus one MTU. HTB wakes a throttled class from a
# kernel timer. On a HZ=100 kernel without high-resolution timers (the RTL9607C
# build: 10 ms) the wake-up lands on a 10 ms tick, and credit above the bucket is
# lost, so a bucket smaller than rate/100 holds the class below its own rate.
# Measured on that router at 50mbit: burst 15k gave about 37 Mbit/s, 32k 46.6,
# 64k 48.4 (the payload ceiling), 100k 48.0; ping under load unchanged (6 to 7 ms).
# 64100 at 50mbit is also what tc itself picks when no burst is given. HZ=100 is
# assumed on purpose: a faster kernel only gets more credit than it needs.
# Never below the earlier fixed 15k; an unparsable rate keeps 15k.
# ── Auto Rate ─────────────────────────────────────────────────────────────
# The idea of cake-autorate on the two HTB totals: 1:1 (upload) and 2:1 (download). A ping answering late while the hotspot is using the line
# means a queue at the provider: the total drops below what gets through. A busy line with normal pings raises it; an idle one drifts back to normal.
AUTORATE_STATE="/tmp/hotspot_autorate"          # "download_kbit upload_kbit ping_ms delay_ms"
AUTORATE_PID="/tmp/hotspot_autorate.pid"
AUTORATE_SYS="${AUTORATE_SYS:-/sys/class/net}"

qos_autorate_on() { case "${AUTORATE_ENABLED:-0}" in 1|yes|true) return 0 ;; esac; return 1; }

_ar_kbit() {                            # $1 = a rate setting, $2 = kbit when it is empty or nothing
    local k=""
    [ -n "$1" ] && k=$(_rate_to_kbit "$(_norm_rate "$1")")
    case "$k" in ''|0|*[!0-9]*) k=$2 ;; esac
    echo "$k"
}

# AR_{D,U}{MIN,BASE,MAX} in kbit. AR_GLOBAL: the Global Cap where GLOBAL_RATE is shadowed by the ceiling (qos_autorate_shadow).
_ar_limits() {
    local g d p
    g=$(_ar_kbit "${AR_GLOBAL:-$GLOBAL_RATE}" 20000)
    for d in D U; do
        if [ "$d" = D ]; then p=$(_ar_kbit "$AUTORATE_DL_RATE" "$g"); AR_DMAX=$(_ar_kbit "$AUTORATE_DL_MAX" "$p"); AR_DMIN=$(_ar_kbit "$AUTORATE_DL_MIN" $((p / 4)))
        else p=$(_ar_kbit "$AUTORATE_UL_RATE" "$g"); AR_UMAX=$(_ar_kbit "$AUTORATE_UL_MAX" "$p"); AR_UMIN=$(_ar_kbit "$AUTORATE_UL_MIN" $((p / 4))); fi
        eval "[ \$AR_${d}MIN -gt \$AR_${d}MAX ] && AR_${d}MIN=\$AR_${d}MAX"
        eval "[ $p -lt \$AR_${d}MIN ] && p=\$AR_${d}MIN; [ $p -gt \$AR_${d}MAX ] && p=\$AR_${d}MAX; AR_${d}BASE=\$p"
    done
}

# AR_D / AR_U: the totals in force now, inside the limits. Needs _ar_limits.
_ar_now() {
    local d="" u="" _r
    { read -r d u _r < "$AUTORATE_STATE"; } 2>/dev/null
    case "$d" in ''|*[!0-9]*) d=$AR_DBASE ;; esac
    case "$u" in ''|*[!0-9]*) u=$AR_UBASE ;; esac
    [ "$d" -lt "$AR_DMIN" ] && d=$AR_DMIN; [ "$d" -gt "$AR_DMAX" ] && d=$AR_DMAX
    [ "$u" -lt "$AR_UMIN" ] && u=$AR_UMIN; [ "$u" -gt "$AR_UMAX" ] && u=$AR_UMAX
    AR_D=$d; AR_U=$u
}

# $1 = total now, $2 = kbit getting through, $3 $4 $5 = minimum, normal, maximum, $6 = 1: the ping is late. Prints the new total.
_ar_next() {
    local r=$1 a=$2 new=$1
    if [ "$6" = 1 ]; then
        if [ $((a * 2)) -gt "$r" ]; then        # this direction is in use: go below what gets through
            new=$((a * 90 / 100)); [ "$new" -gt $((r * 95 / 100)) ] && new=$((r * 95 / 100))
        fi
    elif [ $((a * 4)) -gt $((r * 3)) ]; then new=$((r * 104 / 100))
    elif [ $((a * 2)) -lt "$r" ]; then
        if [ "$r" -gt "$4" ]; then new=$((r - (r - $4 + 19) / 20)); else new=$((r + ($4 - r + 19) / 20)); fi
    fi
    [ "$new" -lt "$3" ] && new=$3; [ "$new" -gt "$5" ] && new=$5
    echo "$new"
}

_ar_apply() {                           # the two totals into the running classes
    tc class change dev $QOS_WAN_INT parent 1: classid 1:1 htb rate ${AR_D2U}kbit burst $(_qos_root_burst "${AR_D2U}kbit") 2>/dev/null
    tc class change dev $HOTSPOT_BR parent 2: classid 2:1 htb rate ${AR_D2D}kbit burst 15k 2>/dev/null
}

# One round: one ping, the bytes since the last round, new totals. Its memory is in AR_* variables of the calling shell.
qos_autorate_tick() {
    local host n=0 rtt base late=0 now tx rx rates adl aul d u h
    _ar_limits
    if [ "$AR_DMIN $AR_DBASE $AR_DMAX $AR_UMIN $AR_UBASE $AR_UMAX" != "${AR_SEEN:-}" ]; then   # new settings: from normal again
        AR_SEEN="$AR_DMIN $AR_DBASE $AR_DMAX $AR_UMIN $AR_UBASE $AR_UMAX"
        rm -f "$AUTORATE_STATE"; AR_T=""; AR_HOLD=0; AR_ROUND=0; AR_HIST=""; AR_APPLIED=""
    fi
    _ar_now; d=$AR_D; u=$AR_U
    # one of the ping hosts in turn; each has its own normal time (in hundredths of ms): down at once, up very slowly
    AR_ROUND=$((AR_ROUND + 1))
    set -- ${AUTORATE_PING_HOSTS:-1.1.1.1 8.8.8.8 9.9.9.9}
    n=$((AR_ROUND % $# + 1)); eval "host=\${$n}"
    rtt=$(ping -c 1 -W 1 "$host" 2>/dev/null | $BB awk -F'time=' 'NF > 1 { printf "%.0f", ($2 + 0) * 100; exit }')
    if [ -n "$rtt" ]; then
        eval "base=\${AR_RTT$n:-0}"
        if [ "$base" = 0 ] || [ "$rtt" -lt "$base" ]; then base=$rtt; else base=$((base + (rtt - base) / 200)); fi
        eval "AR_RTT$n=$base"
        [ $((rtt - base)) -gt $(( ${AUTORATE_DELAY_MS:-30} * 100 )) ] && late=1
        set -- $AR_HIST; AR_HIST="$late ${1:-0} ${2:-0} ${3:-0}"        # late = two of the last four pings
        AR_PING=$((rtt / 100)); AR_LATE=$(((rtt - base) / 100))
    fi
    set -- $AR_HIST; late=0; [ $((${1:-0} + ${2:-0} + ${3:-0} + ${4:-0})) -ge 2 ] && late=1
    # what got through since the last round, on the hotspot bridge: sent to the customers = download
    read -r now h < /proc/uptime
    read -r tx < "$AUTORATE_SYS/$HOTSPOT_BR/statistics/tx_bytes" || return 0
    read -r rx < "$AUTORATE_SYS/$HOTSPOT_BR/statistics/rx_bytes" || return 0
    if [ -n "$AR_T" ]; then
        rates=$($BB awk -v t="$now" -v t0="$AR_T" -v a="$tx" -v a0="$AR_TX" -v b="$rx" -v b0="$AR_RX" 'BEGIN { s = t - t0; if (s <= 0) s = 1
            x = (a - a0) * 8 / 1000 / s; y = (b - b0) * 8 / 1000 / s; if (x < 0) x = 0; if (y < 0) y = 0; printf "%.0f %.0f", x, y }')
        adl=${rates% *}; aul=${rates#* }
        if [ "$AR_HOLD" -gt 0 ]; then AR_HOLD=$((AR_HOLD - 1))         # after a cut the queue needs a moment to empty
        else
            d=$(_ar_next "$d" "$adl" "$AR_DMIN" "$AR_DBASE" "$AR_DMAX" "$late")
            u=$(_ar_next "$u" "$aul" "$AR_UMIN" "$AR_UBASE" "$AR_UMAX" "$late")
            [ "$late" = 1 ] && { [ "$d" -lt "$AR_D" ] || [ "$u" -lt "$AR_U" ]; } && AR_HOLD=3
        fi
    fi
    AR_T=$now; AR_TX=$tx; AR_RX=$rx
    echo "$d $u ${AR_PING:-0} ${AR_LATE:-0}" > "$AUTORATE_STATE.tmp" && $BB mv "$AUTORATE_STATE.tmp" "$AUTORATE_STATE"
    AR_D2D=$d; AR_D2U=$u
    # again every 30 rounds: a QoS rebuild can have run in between
    if [ "$d $u" != "$AR_APPLIED" ] || [ $((AR_ROUND % 30)) = 0 ]; then AR_APPLIED="$d $u"; _ar_apply; fi
}

# A background loop like the data meter: ends by itself with the watchdog that started it, or when the setting is off.
qos_autorate_loop() {
    local _w="" _w0="" AR_SEEN=""
    { read -r _w0 < /tmp/hotspot_watchdog.pid; } 2>/dev/null
    while :; do
        _w=""; { read -r _w < /tmp/hotspot_watchdog.pid; } 2>/dev/null
        [ -n "$_w" ] && [ "$_w" = "$_w0" ] && kill -0 "$_w" 2>/dev/null || return 0
        [ -f /tmp/coin_config.env ] && . /tmp/coin_config.env
        qos_autorate_on || return 0
        _data_qos_refresh
        qos_autorate_tick
        $BB sleep 1
    done
}

qos_autorate_ensure() {                 # once per watchdog tick
    local p=""
    qos_autorate_on || { [ -f "$AUTORATE_STATE" ] && rm -f "$AUTORATE_STATE"; return 0; }
    { read -r p < "$AUTORATE_PID"; } 2>/dev/null
    [ -n "$p" ] && kill -0 "$p" 2>/dev/null && return 0
    ( qos_autorate_loop ) &
    echo $! > "$AUTORATE_PID"
}

# With Auto Rate on, the callers (they declare "local GLOBAL_RATE") build the classes with the highest total as ceiling: 1:1 and 2:1 limit them.
_ar_ceil_kbit() { _ar_limits; if [ "$AR_DMAX" -gt "$AR_UMAX" ]; then echo "$AR_DMAX"; else echo "$AR_UMAX"; fi; }

_qos_root_burst() {
    local _k _b
    _k=$(_rate_to_kbit "$1" 2>/dev/null)
    case "$_k" in ''|*[!0-9]*) echo 15k; return ;; esac
    _b=$(( _k * 5 / 4 + 1600 ))
    [ "$_b" -lt 15360 ] && _b=15360
    echo "$_b"
}

# D-20: catch-all upload mark. On the shared vendor WAN, a hotspot client without
# a per-user mark (a whitelisted MAC: only add_user_qos sets that mark) would
# leave through the pass-through class 1:98 and be uncapped, while its download
# is already capped by 2:99. Mark such packets 0x97 so they share class 1:97, built
# like 2:99. It only matches mark 0, so it never overrides a per-user mark, and the
# anti-tether rules still overwrite it with 0x666. FORWARD from the hotspot bridge
# only: the router's own traffic and non-hotspot clients keep using 1:98.
# Removes every copy (bounded loop); not part of teardown_anti_tether, which also
# runs when only the anti-tether setting changes.
_qos_catchall_mark_del() {
    local _i=0
    while [ "$_i" -lt 8 ] && iptables -t mangle -D FORWARD -i "$HOTSPOT_BR" -m mark --mark 0 -j MARK --set-mark 0x97 2>/dev/null; do
        _i=$((_i + 1))
    done
    return 0
}

setup_qos() {
    # Normalise rate strings (handles bare m/k/g and mbps/kbps suffixes)
    GLOBAL_RATE=$(_norm_rate "$GLOBAL_RATE")
    UNAUTH_RATE=$(_norm_rate "$UNAUTH_RATE")
    local _up="$GLOBAL_RATE" _down="$GLOBAL_RATE"
    if qos_autorate_on; then
        _ar_limits; _ar_now; _up="${AR_U}kbit"; _down="${AR_D}kbit"
        local AR_GLOBAL="${AR_GLOBAL:-$GLOBAL_RATE}"; local GLOBAL_RATE="$(_ar_ceil_kbit)kbit"
    fi

    # Pick the per-user leaf qdisc (cake / fq_codel / sfq) for this rebuild. Done
    # before the trees are torn down: it may insmod the module and probes on lo,
    # neither of which touches the hotspot interfaces.
    qos_qdisc_resolve

    # Settle which netdev carries the upload shaper and publish it for --lib
    # callers, then clear every upload-side root left by an earlier version or
    # interface choice.
    set_qos_wan_int
    printf '%s %s\n' "$QOS_WAN_INT" "$QOS_WAN_SHARED" > "${QOS_WAN_FILE}.tmp" 2>/dev/null \
        && $BB mv "${QOS_WAN_FILE}.tmp" "$QOS_WAN_FILE" 2>/dev/null
    _qos_del_upload_roots
    tc qdisc del dev $HOTSPOT_BR root 2>/dev/null
    
    # ------------------------------------------------------------
    # UPLOAD (WAN) CONFIGURATION
    # ------------------------------------------------------------
    # Root HTB with r2q 1 prevents incorrect automatic quantum calculations at low speeds
    if [ "$QOS_WAN_SHARED" = "1" ]; then
        # Shared vendor WAN: the router's own traffic and any non-hotspot clients
        # leave through this netdev too. They must NOT fall into the unauth class
        # (UNAUTH_RATE, 12-packet leaf), so unmarked traffic goes to a pass-through
        # class (default 98) far above any link rate with a deep FIFO. Only
        # packets carrying a per-user mark (fw filters, add_user_qos) are shaped,
        # plus the hotspot catch-all mark further below (D-20).
        tc qdisc add dev $QOS_WAN_INT root handle 1: htb default 98 r2q 1
        tc class add dev $QOS_WAN_INT parent 1: classid 1:98 htb rate 10gbit ceil 10gbit burst 512k cburst 512k quantum 1500
        tc qdisc add dev $QOS_WAN_INT parent 1:98 handle 980: pfifo limit 1000
    else
        tc qdisc add dev $QOS_WAN_INT root handle 1: htb default 99 r2q 1
    fi
    # The root burst was lowered from 32k to 15k to avoid dumping too many packets
    # into the modem's hardware queues (ping spikes). On a HZ=100 kernel 15k is
    # below one timer tick of credit and cost a third of the upload rate; it now
    # follows the rate, see _qos_root_burst().
    tc class add dev $QOS_WAN_INT parent 1:  classid 1:1  htb rate $_up  burst $(_qos_root_burst "$_up")
    
    # Default unauth class with precise quantum
    if [ "$QOS_WAN_SHARED" != "1" ]; then
        tc class add dev $QOS_WAN_INT parent 1:1 classid 1:99 htb rate $UNAUTH_RATE  ceil $GLOBAL_RATE burst 4k quantum 1500
        # cake (when active) or SFQ with a low packet limit (12) - see _qos_add_unauth_leaf()
        _qos_add_unauth_leaf $QOS_WAN_INT 1:99 990: src
    fi

    # Auto Rate's own pings must not wait behind unpaid phones in 1:99, or the line looks congested. On a shared WAN they pass in 1:98.
    if qos_autorate_on && [ "$QOS_WAN_SHARED" != "1" ]; then
        tc class add dev $QOS_WAN_INT parent 1:1 classid 1:96 htb rate 64kbit ceil 256kbit burst 4k quantum 1500 prio 0
        tc qdisc add dev $QOS_WAN_INT parent 1:96 handle 960: pfifo limit 20
        for _h in ${AUTORATE_PING_HOSTS:-1.1.1.1 8.8.8.8 9.9.9.9}; do
            tc filter add dev $QOS_WAN_INT parent 1:0 protocol ip prio 1 u32 match ip protocol 1 0xff match ip dst $_h/32 flowid 1:96 2>/dev/null
        done
    fi

    # D-20: on the shared vendor WAN, br1 traffic without a per-user mark (whitelisted
    # MACs, walled-garden traffic of unauthenticated clients) is capped like its
    # download: mark 0x97 -> class 1:97 (same numbers and leaf as 2:99 below).
    # Cleared first so a rebuild never stacks a second rule. If the mark rule cannot
    # be added (no mark match), nothing else is created and 1:98 stays the default.
    _qos_catchall_mark_del
    _qos_user_marks_del             # every class is new from here: restore_qos_sessions sets the marks again
    if [ "$QOS_WAN_SHARED" = "1" ] \
       && iptables -t mangle -A FORWARD -i "$HOTSPOT_BR" -m mark --mark 0 -j MARK --set-mark 0x97 2>/dev/null; then
        tc class add dev $QOS_WAN_INT parent 1:1 classid 1:97 htb rate $UNAUTH_RATE  ceil $GLOBAL_RATE burst 4k quantum 1500
        _qos_add_unauth_leaf $QOS_WAN_INT 1:97 970: src
        tc filter add dev $QOS_WAN_INT parent 1:0 prio 3 handle 0x97 fw flowid 1:97 2>/dev/null
    fi

    # ------------------------------------------------------------
    # DOWNLOAD (LAN Bridge) CONFIGURATION
    # ------------------------------------------------------------
    tc qdisc add dev $HOTSPOT_BR root handle 2: htb default 99 r2q 1
    # OPTIMIZATION: Lowered root burst from 32k to 15k to prevent Wi-Fi MAC layer bufferbloat
    tc class add dev $HOTSPOT_BR parent 2:  classid 2:1  htb rate $_down  burst 15k
    
    # Default unauth class with precise quantum
    tc class add dev $HOTSPOT_BR parent 2:1 classid 2:99 htb rate $UNAUTH_RATE  ceil $GLOBAL_RATE burst 4k quantum 1500
    # cake (when active) or SFQ with low packet limit (12)
    _qos_add_unauth_leaf $HOTSPOT_BR 2:99 299: dst

    # Apply anti-tethering filters after QoS resets
    case "${ANTI_TETHER:-0}" in 1|yes|true) setup_anti_tether ;; esac
}
# ============================================================
# SESSION MANAGEMENT (3-COLUMN AWARE)
# ============================================================

# Name lookups before the payment: only to the hotspot's own DNS server, whatever server the phone asks. With port 53 open to everybody, a VPN server
# that listens there gave free internet.
hotspot_dns_rules() {
    local _d _r=""
    for _d in $DHCP_DNS 1.1.1.1; do case "$_d" in *[!0-9.]*|'') ;; *.*.*.*) break ;; esac; done
    read -r _r 2>/dev/null < /tmp/hotspot_dns.mark
    if [ -n "$_r" ]; then
        while iptables -t nat -D HOTSPOT -p udp --dport 53 -j DNAT --to-destination "$_r" 2>/dev/null; do :; done
        while iptables -t filter -D HOTSPOT_FWD -p udp --dport 53 -d "$_r" -j ACCEPT 2>/dev/null; do :; done
    fi
    iptables -t nat -A HOTSPOT -p udp --dport 53 -j DNAT --to-destination "$_d"
    iptables -t filter -I HOTSPOT_FWD 1 -p udp --dport 53 -d "$_d" -j ACCEPT
    printf '%s\n' "$_d" > /tmp/hotspot_dns.mark
}

pause_session() {
    local mac=$1 expiry=$2 now=$3 total=$4 reason=${5:-Automatically}
    local remaining=$(( expiry - now )) _p_exp
    [ "$remaining" -le 0 ] && return
    [ -z "$total" ] && total=$remaining

    _lock
    # A coin or a voucher credited since the caller read the row counts too: take what the row says now. No row any more: the phone changed its address
    # (macfix.sh moved the time to the new one), or it ended. Paused from the old numbers, the customer had the time twice.
    _p_exp=$($BB awk -v m="$mac" '$1 == m { print $2; exit }' "$SESSION_FILE" 2>/dev/null)
    case "$_p_exp" in ''|*[!0-9]*) _unlock; return ;; esac
    total=$(( total + _p_exp - expiry )); remaining=$(( _p_exp - now ))
    # First the place where the paused time goes. Without it (flash full or unreadable) the session goes on.
    _users_file_stage_excl "$mac" || { _unlock; return; }

    iptables -t nat -D HOTSPOT -m mac --mac-source "$mac" -j RETURN 2>/dev/null
    iptables -t filter -D HOTSPOT_FWD -m mac --mac-source "$mac" -j ACCEPT 2>/dev/null

    # Release this session's HTB class + mangle MARK rule too - otherwise a
    # paused (not expired) session's QoS class lingers forever under its
    # current IP. cid is derived from that (dynamically-leased) IP, so a
    # different device later handed the same IP computes the same cid,
    # collides with the stale class, and gets silently skipped by
    # restore_qos_sessions' cid-exists check - its uplink then never gets
    # marked and falls through to the unauth bucket. Resuming re-adds this
    # mac cleanly via the next restore_qos_sessions pass.
    del_user_qos "$mac"

    # Freeze this MAC's expiring (rate-validity) bucket, if it has one, so
    # its deadline keeps ticking while paused instead of being silently
    # dropped or left stale in "live" (uptime-boundary) form for a later
    # read to misinterpret. No-op for a purely no-expiry balance.
    rv_freeze "$mac" "$now" "$remaining"

    $BB grep -v "^$mac " "$SESSION_FILE" > "${SESSION_FILE}.tmp" 2>/dev/null
    $BB mv "${SESSION_FILE}.tmp" "$SESSION_FILE"

    if [ -f "${USERS_FILE}.tmp" ]; then
        echo "$mac paused $remaining $total $(_fmt_secs "$remaining")" >> "${USERS_FILE}.tmp"
        _users_file_commit
        # Only check_inactivity() ever calls pause_session() without a
        # $reason, so this is the sole "the system paused this, not the
        # customer/admin" call site - see AUTO_PAUSED_FILE's declaration.
        if [ "$reason" = "Automatically" ]; then
            touch "$AUTO_PAUSED_FILE"
            $BB grep -vx "$mac" "$AUTO_PAUSED_FILE" > "${AUTO_PAUSED_FILE}.tmp" 2>/dev/null
            echo "$mac" >> "${AUTO_PAUSED_FILE}.tmp"
            $BB mv "${AUTO_PAUSED_FILE}.tmp" "$AUTO_PAUSED_FILE"
        fi
    fi
    _unlock

    # This mac just dropped out of SESSION_FILE (no longer "online"), so
    # re-spread the equal share across whoever's left. No-op unless Equal
    # Bandwidth Sharing is enabled.
    qos_rebalance_equal_share

    $BB grep -v "^$mac " "$ACTIVITY_FILE" > /tmp/activity_pause.tmp 2>/dev/null
    $BB mv /tmp/activity_pause.tmp "$ACTIVITY_FILE"

    # Fire the "session paused" alert. Fire-and-forget (same pattern as the
    # expiry alert) so the watchdog never blocks on a network call. The
    # session_paused event key lets the admin mute just this alert from the
    # www2 UI. reason defaults to "Automatically" (inactivity timeout).
    #
    # Re-source templates right before rendering: this whole script (and its
    # TPL_* variables) is sourced ONCE when the watchdog forks at boot and
    # then lives for days in the background loop below. If the admin edits
    # a template in the www2 UI later, that only rewrites
    # notify_templates.env on disk — it doesn't touch this already-running
    # process's memory. Without this re-source, the daemon keeps using
    # whatever TPL_SESSION_PAUSED value it had at startup (a stale custom
    # value, or the built-in default) no matter what's saved afterward.
    [ -f /lmepisowifi/hotspot/notify_templates.sh ] && . /lmepisowifi/hotspot/notify_templates.sh
    _P_ACTIVE=$($BB grep -c '.' "$SESSION_FILE" 2>/dev/null)
    [ -n "$_P_ACTIVE" ] || _P_ACTIVE=0
    _data_row_count; _P_ACTIVE=$(( _P_ACTIVE + _DRC ))     # running data sessions are online users too (spec 8.1 row 15)
    _P_MSG=$(tpl_render "$TPL_SESSION_PAUSED" \
        reason "$reason" \
        remainingtime "$(_fmt_secs "$remaining")" \
        totaltime "$(_fmt_secs "$total")" \
        mac "$mac" \
        activeusrcount "${_P_ACTIVE:-0}")
    ( /lmepisowifi/hotspot/notify.sh "$_P_MSG" "" session_paused "$mac" >/dev/null 2>&1 </dev/null & )
}

# ============================================================
# DATA-BASED RATES, daemon side (spec DATA_RATES_SPEC.md 3.4, 3.7, 8.1 rows 8, 9, 11, 14, 15, 16; issue #19 T1)
# ------------------------------------------------------------
# The metering pass, the locks, the flush and grant_data are in hotspot/datalib.sh. This block is what only the daemon can do: the metering loop,
# the exhaustion transition, both auto-switch directions, the pause of a session whose counters cannot be read, the planned-rebuild bracket and
# the watchdog duties. With DATA_RATES empty and no data balance on file nothing here starts, forks or writes (A-12). Lock order is always
# _lock, then DATA_LOCK, never the reverse.
# ============================================================
DATA_RELOAD="${DATA_RELOAD:-/tmp/hotspot_data_reload}"   # touched by data_bracket_end: the meter re-reads coin_config.env (new rate, new portal /24)

# True when a rate list ("PESO:MB[:MIN]" or "PESO:SECS" tokens) has a token whose peso part is > 0 (spec 1.7: time_enabled / data_enabled). Builtins only.
_rates_have_peso() {
    local _rt _rp
    for _rt in $1; do
        _rp=${_rt%%:*}
        case "$_rp" in ''|*[!0-9.]*) continue ;; esac
        case "$_rp" in *[1-9]*) return 0 ;; esac
    done
    return 1
}

# Number of running data sessions into _DRC (a fork only when the file has rows).
_data_row_count() {
    _DRC=0
    [ -s "$DATA_ACTIVE_FILE" ] || return 0
    _DRC=$($BB grep -c '.' "$DATA_ACTIVE_FILE" 2>/dev/null)
    [ -n "$_DRC" ] || _DRC=0
}

# Data is in use: a running row, a balance on file, or a data rate configured. The metering loop is only kept alive then.
_data_in_use() {
    [ -s "$DATA_ACTIVE_FILE" ] || [ -s "$DATA_FILE" ] || _rates_have_peso "$DATA_RATES"
}

# The metering loop is a background subshell that inherited QOS_WAN_INT when it was spawned; setup_qos publishes the current one in QOS_WAN_FILE.
# Re-read it before any QoS call made from that subshell, so a shaper-netdev change is not missed.
_data_qos_refresh() {
    local _qw _qs
    [ -f "$QOS_WAN_FILE" ] || return 0
    { read -r _qw _qs < "$QOS_WAN_FILE"; } 2>/dev/null
    [ -n "$_qw" ] && QOS_WAN_INT="$_qw"
    QOS_WAN_SHARED=0
    [ "$_qs" = "1" ] && QOS_WAN_SHARED=1
}

# Pick up what the watchdog's per-tick re-source gives it (rates, portal /24, shaper netdev).
_data_meter_refresh() {
    [ -f /tmp/coin_config.env ] && . /tmp/coin_config.env
    GLOBAL_RATE=$(_norm_rate "$GLOBAL_RATE")
    PER_USER_RATE=$(_norm_rate "$PER_USER_RATE")
    UNAUTH_RATE=$(_norm_rate "$UNAUTH_RATE")
    _data_qos_refresh
    data_env_init
}

# Alert helper: re-source the templates (see pause_session), render, fire and forget. $1 = template name suffix, $2 = event key,
# then key/value pairs. TPL_DATA_<suffix> falls back to the time template of the same name until notify_templates.sh has the data ones (spec 8.7).
_data_notify() {
    local _nt="$1" _nev="$2" _nmsg _nd _nf
    shift 2
    [ -f /lmepisowifi/hotspot/notify_templates.sh ] && . /lmepisowifi/hotspot/notify_templates.sh
    eval "_nd=\${TPL_DATA_$_nt:-}; _nf=\${TPL_$_nt:-}"
    _nmsg=$(tpl_render "${_nd:-$_nf}" "$@")
    ( /lmepisowifi/hotspot/notify.sh "$_nmsg" "" "$_nev" >/dev/null 2>&1 </dev/null & )
}

# Pause one running data session from the daemon (the stale-TS duty below). The twin of pause_session (spec 8.1 row 8): snapshot, flush, remove the two
# rules and the row (data_pause_mac), then the class (del_user_qos: a stale class would collide with another device handed the same IP, see
# pause_session). Does not touch SESSION_FILE or users.txt, does not set AUTO_PAUSED_FILE. $2 = reason shown in the alert.
pause_data_session() {
    local _pm="$1" _pr="${2:-Automatically}" _prem _ptot _pa
    [ "$DATA_LIB_OK" = "1" ] && [ -n "$_pm" ] || return 0
    _lock
    if ! data_pause_mac "$_pm"; then _unlock; return 1; fi
    _prem="$DATA_PAUSED_REMAIN"
    del_user_qos "$_pm"
    _unlock
    qos_rebalance_equal_share
    _ptot=$($BB grep "^${_pm} " "$DATA_FILE" 2>/dev/null | $BB awk '{ printf "%.0f", $3 }')
    _pa=$($BB grep -c '.' "$SESSION_FILE" 2>/dev/null); [ -n "$_pa" ] || _pa=0
    _data_row_count; _pa=$(( _pa + _DRC ))
    _data_notify SESSION_PAUSED session_paused \
        reason "$_pr" remainingdata "$(_fmt_bytes "$_prem")" totaldata "$(_fmt_bytes "${_ptot:-0}")" \
        remainingtime "$(_fmt_bytes "$_prem")" totaltime "$(_fmt_bytes "${_ptot:-0}")" mac "$_pm" activeusrcount "$_pa"
    return 0
}

# The cut of D-35: what del_user_qos and the two iptables -D do, but from the row's own class id, so it neither looks the IP up nor rewrites
# IP_MAP_FILE (a lock-free write must not touch shared files). Rules first: they are what stops the traffic. Keep the tc lines in step with del_user_qos.
_data_cut_nolock() {   # $1 = MAC, $2 = CID
    _data_rules_del "$1"
    _qos_user_marks_del "$1"
    [ -n "$2" ] || return 0
    iptables -t mangle -D FORWARD -i $HOTSPOT_BR -m mac --mac-source "$1" -j MARK --set-mark $2 2>/dev/null
    tc filter del dev $QOS_WAN_INT parent 1:0 prio $2 2>/dev/null
    tc qdisc  del dev $QOS_WAN_INT parent 1:$2 2>/dev/null
    tc class  del dev $QOS_WAN_INT classid 1:$2 2>/dev/null
    tc filter del dev $HOTSPOT_BR protocol ip parent 2:0 prio $2 2>/dev/null
    tc qdisc  del dev $HOTSPOT_BR parent 2:$2 2>/dev/null
    tc class  del dev $HOTSPOT_BR classid 2:$2 2>/dev/null
}

# Under DATA_LOCK: delete the DATA_FILE row, then the active row. 1 = lock busy or a write failed: the row stays at REMAIN 0 and the meter prints
# EXHAUST for it on every pass (3.2 rule 5), so this is retried until it works. A DATA_FILE row is never left behind with its old balance.
_data_exh_finish() {
    local _tk=0 _rc=1
    _data_lock_held || { data_lock "${DATA_EXH_POLLS:-30}" || return 1; _tk=1; }       # D-38: taken unless this process already holds it
    if _data_file_replace_excl "$1" && _data_active_drop "$1"; then _rc=0; fi
    _data_unlock_if "$_tk"
    return $_rc
}

# Auto-switch data -> time (spec 3.4 step 3, part 4 4.7). $1 = MAC. The caller holds _lock. 0 = a time session now runs on the MAC's rules and class.
# 1 = no switch (nothing was removed; if a frozen time bucket was judged and part of it forfeited, the paused row is reduced by that part, exactly as
# login.sh does on a resume). The rules and the class are KEPT; if the timeout cut of step 1 removed them they are re-created first.
_data_switch_to_time() {
    local _tm="$1" _tcid="$2" _tu _ta _ts _tr _tt _trest _tf _tn _ttot _tnow _tux _tip _tc
    _tu=$($BB grep "^${_tm} paused " "$USERS_FILE" 2>/dev/null | $BB head -n 1)
    [ -n "$_tu" ] || return 1
    read -r _ta _ts _tr _tt _trest <<EOT
$_tu
EOT
    case "$_tr$_tt" in ''|*[!0-9]*) return 1 ;; esac
    [ "$_tr" -gt 0 ] 2>/dev/null || return 1
    type rv_apply_resume >/dev/null 2>&1 || return 1
    read -r _tnow _tux < /proc/uptime; _tnow=${_tnow%%.*}
    RV_FORFEITED=0
    rv_apply_resume "$_tm" "$_tnow"
    _tf="${RV_FORFEITED:-0}"; case "$_tf" in ''|*[!0-9]*) _tf=0 ;; esac
    _tn=$(( _tr - _tf )); _ttot=$(( _tt - _tf ))
    [ "$_tn" -lt 0 ] && _tn=0
    [ "$_ttot" -lt "$_tn" ] && _ttot=$_tn
    if [ "$_tf" -gt 0 ]; then
        if [ "$_tn" -le 0 ]; then
            _users_file_replace_excl "$_tm"
        elif _users_file_stage_excl "$_tm"; then
            echo "$_tm paused $_tn $_ttot $(_fmt_secs "$_tn")" >> "${USERS_FILE}.tmp"
            _users_file_commit
        fi
    fi
    [ "$_tn" -gt 0 ] || return 1
    _data_rules_add "$_tm" || return 1                        # no-op while the rules are there; re-creates them after a cut
    _tip=$(get_ip_for_mac "$_tm"); _tc=""
    [ -n "$_tip" ] && _tc=$(ip_to_cid "$_tip")
    if [ -n "$_tc" ] && ! tc class show dev $QOS_WAN_INT parent 1: classid 1:$_tc 2>/dev/null | $BB grep -q ":"; then
        add_user_qos "$_tm"
    fi
    $BB grep -v "^${_tm} " "$SESSION_FILE" > "${SESSION_FILE}.tmp" 2>/dev/null
    $BB mv "${SESSION_FILE}.tmp" "$SESSION_FILE"
    echo "$_tm $(( _tnow + _tn )) $_ttot" >> "$SESSION_FILE"
    $BB chmod 600 "$SESSION_FILE" 2>/dev/null
    if _users_file_stage_excl "$_tm"; then
        echo "$_tm active $_tn $_ttot $(_fmt_secs "$_tn")" >> "${USERS_FILE}.tmp"
        _users_file_commit
    fi
    [ -f "$AUTO_PAUSED_FILE" ] && { $BB grep -vx "$_tm" "$AUTO_PAUSED_FILE" > "${AUTO_PAUSED_FILE}.tmp" 2>/dev/null; $BB mv "${AUTO_PAUSED_FILE}.tmp" "$AUTO_PAUSED_FILE"; }
    $BB grep -v "^${_tm} " "$ACTIVITY_FILE" > /tmp/activity_sw.tmp 2>/dev/null
    $BB mv /tmp/activity_sw.tmp "$ACTIVITY_FILE" 2>/dev/null
    return 0
}

# The exhaustion transition (spec 3.4, "Exhaustion transition", D-35). $1 = MAC whose active row reached REMAIN 0. Runs in the metering loop's process.
# Step 1: _lock for at most Tlock (DATA_TLOCK polls of 0.1 s); if it is not there, CUT the client now without it and leave the rest to a later pass.
# Every step after a cut is re-entrant: the meter prints EXHAUST for a REMAIN 0 row on every pass until the row is gone.
data_exhaust_mac() {
    local _xm="$1" _xrow _xa _xc _xul _xdl _xr _xrest _xtot _xsw=0 _xpa
    [ "$DATA_LIB_OK" = "1" ] && [ -n "$_xm" ] || return 0
    _xrow=$($BB grep "^${_xm} " "$DATA_ACTIVE_FILE" 2>/dev/null | $BB head -n 1)
    read -r _xa _xc _xul _xdl _xr _xrest <<EOT
$_xrow
EOT
    [ -n "$_xa" ] && [ "$_xr" = "0" ] || return 0               # gone, or a top-up landed after the event: nothing to do
    _data_qos_refresh
    if ! _lock_try "${DATA_TLOCK:-10}"; then                      # step 1, D-35
        _data_cut_nolock "$_xm" "$_xc"
        logger -t datameter "$_xm: cut without _lock after ${DATA_TLOCK:-10} polls (D-35), transition left to the next pass" 2>/dev/null
        return 0
    fi
    # step 2: re-validate under _lock (a writer needs _lock to top the row up, so what we read now holds until _unlock)
    _xrow=$($BB grep "^${_xm} " "$DATA_ACTIVE_FILE" 2>/dev/null | $BB head -n 1)
    read -r _xa _xc _xul _xdl _xr _xrest <<EOT
$_xrow
EOT
    if [ -z "$_xa" ] || [ "$_xr" != "0" ]; then _unlock; return 0; fi
    _xtot=$($BB grep "^${_xm} " "$DATA_FILE" 2>/dev/null | $BB awk '{ printf "%.0f", $3 }')
    # step 3: auto-switch. Effective only when both types are enabled (O4-2). A time row already running for this MAC means an earlier pass switched
    # it and only the bookkeeping failed: finish that, never cut a running time session.
    if $BB grep -q "^${_xm} " "$SESSION_FILE" 2>/dev/null; then
        _xsw=1
    elif [ "${AUTO_SWITCH:-0}" = "1" ] && _rates_have_peso "$COIN_RATES" && _rates_have_peso "$DATA_RATES"; then
        _data_switch_to_time "$_xm" "$_xc" && _xsw=1
    fi
    if [ "$_xsw" = "1" ]; then
        if _data_exh_finish "$_xm"; then
            type rvd_clear >/dev/null 2>&1 && rvd_clear "$_xm"
            logger -t autoswitch "$_xm data -> time" 2>/dev/null
        fi
        _unlock
        return 0                                                  # a switch sends no alert (4.7.7)
    fi
    # step 4: out of data and nothing to switch to: rules first (they stop the traffic), then the rows and the class
    _data_rules_del "$_xm"
    if ! _data_exh_finish "$_xm"; then _data_cut_nolock "$_xm" "$_xc"; _unlock; return 0; fi
    type rvd_clear >/dev/null 2>&1 && rvd_clear "$_xm"
    del_user_qos "$_xm"
    _unlock                                                       # step 5 (DATA_LOCK was released by _data_exh_finish)
    qos_rebalance_equal_share
    _xpa=$($BB grep -c '.' "$SESSION_FILE" 2>/dev/null); [ -n "$_xpa" ] || _xpa=0
    _data_row_count; _xpa=$(( _xpa + _DRC ))
    _data_notify SESSION_EXPIRED session_expired \
        mac "$_xm" activeusrcount "$_xpa" totaldata "$(_fmt_bytes "${_xtot:-0}")" totaltime "$(_fmt_bytes "${_xtot:-0}")"
    return 0
}

# The MISSING repair (spec 3.4 events table, A-8): the rule or the class of a running row is gone, so its counters cannot be read and nothing is
# charged. Re-create what is missing under a bounded _lock, after re-checking that the row still exists and has balance (a CGI may have paused it
# while we waited). Guarded rule insert (_data_rules_add), not a blind -I: no duplicate rule, so no doubled count. A client with no address
# (gone) is left alone; its row's TS goes stale and the watchdog pauses it after 10 s.
data_repair_mac() {   # $1 = MAC, $2 = 1 if its upload rule is there, $3 = 1 if its download class is there
    local _rm="$1" _ru="$2" _rd="$3" _rrow _ra _rc _rul _rdl _rr _rrest
    _data_qos_refresh
    _lock_try "${DATA_TLOCK:-10}" || return 0
    _rrow=$($BB grep "^${_rm} " "$DATA_ACTIVE_FILE" 2>/dev/null | $BB head -n 1)
    read -r _ra _rc _rul _rdl _rr _rrest <<EOT
$_rrow
EOT
    if [ -n "$_ra" ] && [ "$_rr" != "0" ] && [ -n "$(get_ip_for_mac "$_rm")" ]; then
        [ "$_ru" = "0" ] && _data_rules_add "$_rm"
        [ "$_rd" = "0" ] && add_user_qos "$_rm"
    fi
    _unlock
    return 0
}

# One metering pass's events (outside DATA_LOCK). $1 = the event lines.
data_handle_events() {
    local _he _hm _h1 _h2 _h3
    while read -r _he _hm _h1 _h2 _h3; do
        case "$_he" in
            EXHAUST) data_exhaust_mac "$_hm" ;;
            MISSING) data_repair_mac "$_hm" "$_h1" "$_h2" ;;
            CIDCHG)  logger -t datameter "$_hm: class $_h1 -> $_h2 (new IP)" 2>/dev/null ;;
        esac
    done <<EOT
$1
EOT
}

# Auto-switch time -> data (spec 3.4 step 3, part 4 4.7.4): the hook at the top of the expired branch of the expiry sweep, which holds _lock and has
# not yet touched the row, its rules or its class. 0 = the MAC now runs data (the sweep skips its normal expiry); 1 = no switch, normal expiry.
# Must not touch SESSION_FILE (the sweep rewrites it and simply leaves this row out). The pre-check is data_start_mac's: nothing is removed unless
# the data side can start.
data_autoswitch_from_time() {
    local _am="$1"
    [ "$DATA_LIB_OK" = "1" ] && [ "${AUTO_SWITCH:-0}" = "1" ] || return 1
    _rates_have_peso "$COIN_RATES" && _rates_have_peso "$DATA_RATES" || return 1
    $BB grep -q "^${_am} " "$DATA_FILE" 2>/dev/null || return 1
    type rvd_apply_resume >/dev/null 2>&1 || return 1
    if ! data_start_mac "$_am"; then
        logger -t autoswitch "$_am time -> data not possible (${DATA_GRANT_REASON:-?}): normal expiry" 2>/dev/null
        return 1
    fi
    _users_file_replace_excl "$_am"
    rv_clear "$_am"
    $BB grep -v "^${_am} " "$ACTIVITY_FILE" > /tmp/activity_sw.tmp 2>/dev/null
    $BB mv /tmp/activity_sw.tmp "$ACTIVITY_FILE" 2>/dev/null
    logger -t autoswitch "$_am time -> data" 2>/dev/null
    return 0
}

# The metering loop (spec 3.4): a second background subshell next to the watchdog, so the watchdog's pings cannot slow its cadence. A tick with no
# row costs one [ -s ] and one sleep (A-12). It exits by itself when /tmp/hotspot_watchdog.pid is gone or names another process (part 7, R2b), so an
# orphan left by a kill -9 of the watchdog is harmless.
data_meter_loop() {
    local _dn=0 _dup _dx _dwp _dwp0=""
    _data_self_pid                                  # the real PID of this subshell: DATA_LOCK records it (spec 3.3)
    data_env_init
    DATA_LOCK_POLLS="${DATA_METER_POLLS:-50}"       # never wait longer than the 10 s heartbeat limit for the lock
    { read -r _dwp0 < /tmp/hotspot_watchdog.pid; } 2>/dev/null
    while :; do
        read -r _dup _dx < /proc/uptime; echo "${_dup%%.*}" > "$DATA_BEAT"      # heartbeat, no fork
        { read -r _dwp < /tmp/hotspot_watchdog.pid; } 2>/dev/null
        if [ -z "$_dwp" ] || [ "$_dwp" != "$_dwp0" ] || ! kill -0 "$_dwp" 2>/dev/null; then return 0; fi
        _dn=$((_dn + 1))
        if [ $((_dn % 30)) -eq 0 ] || [ -f "$DATA_RELOAD" ]; then
            [ -f "$DATA_RELOAD" ] && $BB rm -f "$DATA_RELOAD" 2>/dev/null
            _data_meter_refresh                      # a changed GLOBAL_RATE, AUTO_SWITCH, DATA_RATES or portal /24
        fi
        if data_tick; then
            [ -n "$DATA_EVENTS" ] && data_handle_events "$DATA_EVENTS"
        else
            DATA_NEXT=1
        fi
        $BB sleep "${DATA_NEXT:-1}" 2>/dev/null || $BB sleep 1                  # fractional sleep: spec 3.14
    done
}

# Start the loop; kills a previous one first so two never run at once (they would charge every byte twice; part 7, R2c).
data_meter_start() {
    local _dup _dx
    [ "$DATA_LIB_OK" = "1" ] || return 0
    data_meter_stop
    read -r _dup _dx < /proc/uptime; echo "${_dup%%.*}" > "$DATA_BEAT"           # a fresh beat, so the watchdog does not judge the new loop by an old one
    ( data_meter_loop ) &
    echo $! > "$DATA_METER_PID"
}

# Watchdog duties (spec 3.4), once per tick: builtins only unless something is wrong. 1 liveness, 2 a hung loop, 3 rows whose counters cannot be read.
data_watchdog_duties() {
    local _dm="" _db="" _du _dx _dmac _dcid _dul _ddl _drem _dex _ddead _dts _dstale=""
    [ "$DATA_LIB_OK" = "1" ] || return 0
    if ! _data_in_use; then
        [ -f "$DATA_METER_PID" ] && data_meter_stop        # data switched off and nothing left: do not keep a loop for nothing
        return 0
    fi
    { read -r _dm < "$DATA_METER_PID"; } 2>/dev/null
    if [ -z "$_dm" ] || ! kill -0 "$_dm" 2>/dev/null; then
        data_meter_start
        return 0
    fi
    { read -r _db < "$DATA_BEAT"; } 2>/dev/null; read -r _du _dx < /proc/uptime; _du=${_du%%.*}
    case "$_db" in ''|*[!0-9]*) _db="" ;; esac
    if [ -n "$_db" ] && [ $(( _du - _db )) -gt 10 ]; then
        logger -t datameter "metering loop silent for $(( _du - _db )) s: restarting it" 2>/dev/null
        data_meter_start
        return 0
    fi
    if [ -s "$DATA_ACTIVE_FILE" ] && ! _data_held; then
        while read -r _dmac _dcid _dul _ddl _drem _dex _ddead _dts; do
            case "$_dts" in ''|*[!0-9]*) continue ;; esac
            [ -n "$_dmac" ] && [ "$_drem" != "0" ] || continue
            [ $(( _du - _dts )) -gt 10 ] && _dstale="$_dstale $_dmac"
        done < "$DATA_ACTIVE_FILE"
        for _dmac in $_dstale; do
            is_whitelisted "$_dmac" && continue            # never metered, so its TS is never refreshed: leave it alone
            logger -t datameter "$_dmac: counters unreadable for over 10 s, pausing the data session" 2>/dev/null
            pause_data_session "$_dmac"
        done
    fi
}

# Planned counter-destroying rebuilds (spec 3.7): hold, exact snapshot, flush ... the destructive step ... selective rebase, release. A bracket only
# exists while a data session is running; the waits are bounded (DATA_BRACKET_POLLS, default 50 = 5 s) and a busy lock skips that step instead of
# stalling the watchdog. A hold left behind by a daemon that died is ignored after 30 s.
data_bracket_begin() {
    local _dsave
    [ "$DATA_LIB_OK" = "1" ] || return 0
    [ -s "$DATA_ACTIVE_FILE" ] || return 0
    _dsave="$DATA_LOCK_POLLS"
    data_hold
    DATA_LOCK_POLLS="${DATA_BRACKET_POLLS:-50}"
    _lock
    data_snapshot_all
    data_flush_all
    _unlock
    DATA_LOCK_POLLS="$_dsave"
}
data_bracket_end() {   # $1 = ul | dl | all: which counters the rebuild destroyed
    local _dsave
    [ "$DATA_LIB_OK" = "1" ] || return 0
    [ -f "$DATA_HOLD" ] || return 0
    _dsave="$DATA_LOCK_POLLS"
    DATA_LOCK_POLLS="${DATA_BRACKET_POLLS:-50}"
    data_rebase_all "$1"
    DATA_LOCK_POLLS="$_dsave"
    data_release
    : > "$DATA_RELOAD"                                     # the meter re-reads the rates and the portal /24 on its next tick
}

check_inactivity() {
    # The crash seen here with cake leaves (SIGSEGV in tc, then "Kernel panic -
    # Aiee, killing interrupt handler!") was an issue in cake, not tc: on
    # kernels < 4.8 sch_cake's ->dump_stats() / ->dump_class_stats() returned
    # with the root qdisc lock held (BH disabled) when the netlink dump skb ran
    # out of room inside cake's own attribute writes. Fixed in sch/sch_cake.ko.
    # The dump below is ALSO scoped to the root HTB ("parent 2:") so it never
    # walks the per-flow classes of every cake leaf - that is what made it hit
    # the bug so often (and it is far cheaper).
    [ "${AUTO_PAUSE_ENABLED:-1}" = "1" ] || return
    [ -z "$INACTIVITY_TIMEOUT" ] && return
    [ "$INACTIVITY_TIMEOUT" -le 0 ] 2>/dev/null && return
    [ -s "$SESSION_FILE" ] || return

    local NOW _dx _raw=/tmp/activity_raw.tmp _new=/tmp/activity_upd.tmp _ev _w _m _e _t _p _ip _cand="" _pids="" _n=0 _alive=/tmp/activity_alive.tmp _fm _fw _fa
    read -r NOW _dx < /proc/uptime; NOW=${NOW%%.*}

    # One look at everything, for all customers: addresses, download classes, upload rules.
    # Upload-direction packets: HOTSPOT_FWD only sees traffic entering FORWARD *from* the hotspot bridge (client -> WAN), so this counts genuine
    # uploads plus whatever ACKs a download happens to generate - but a client that's purely downloading (e.g. a one-way UDP stream, or just a
    # download quiet enough that no ACK is there) can sit at a constant count while still very much active. So the per-client download class's
    # packets (add_user_qos() on $HOTSPOT_BR, classid 2:$cid) are added: one inbound packet moves the total just as one outbound does.
    # -x: exact numbers. Without it iptables rounds from 100000 packets on ("123K"), and a client that sent less than the last digit looked idle.
    {
        ip -f inet neigh show dev "$HOTSPOT_BR" 2>/dev/null
        echo "#tc"; tc -s class show dev $HOTSPOT_BR parent 2: 2>/dev/null
        echo "#fw"; iptables -t filter -L HOTSPOT_FWD -v -n -x 2>/dev/null
    } > "$_raw"

    _lock
    _hs_file "$IP_MAP_FILE"; _fm=$_HSF; _hs_file "$WHITELIST_FILE"; _fw=$_HSF; _hs_file "$ACTIVITY_FILE"; _fa=$_HSF
    _ev=$($BB awk -v g="$PORTAL_IP" -v b="${PORTAL_BITS:-24}" -v now="$NOW" -v lim="$INACTIVITY_TIMEOUT" -v out="$_new" "$_HS_AWK"'
        t == "#tc" { if ($1 == "class") c = $3; else if ($1 == "Sent" && !(c in dl)) dl[c] = $4 + 0; next }
        t == "#fw" { for (i = 2; i < NF; i++) if ($i == "MAC") { m = tolower($(i + 1)); if (!(m in ul)) ul[m] = $1 + 0 } next }
        t == "wl" { wl[tolower($1)] = 1; next }
        t == "act" { if ($1 != "") { if (!($1 in row)) ord[++no] = $1; row[$1] = $0; lp[$1] = $2; la[$1] = $3 } next }
        t == "ses" {
            m = tolower($1); r = m; gsub(/:/, "", r)
            if ($2 == "" || $2 + 0 <= now || (r in wl) || !(m in ul)) next
            a = addr(m); if (FIX) print "FIX", $1, "-"
            if (!(m in nip) && (a in at) && at[a] != m) a = ""      # gone, and another phone has that address: its answer and traffic are not his
            c = cid(a); p = sprintf("%.0f", ul[m] + ((c != "" && ("2:" c) in dl) ? dl["2:" c] : 0))
            if (($1 in row) && lp[$1] "" == p) {
                if (now - (la[$1] == "" ? now : la[$1]) >= lim) print "IDLE", $1, $2, ($3 == "" ? $2 - now : $3), p, (a == "" ? "-" : a)
                next
            }
            if (!($1 in row)) ord[++no] = $1
            row[$1] = $1 " " p " " now; w = 1
        }
        END { if (w) { for (i = 1; i <= no; i++) print row[ord[i]] > out; close(out); print "WRITE - -" } }' \
        t=map "$_fm" t=nb "$_raw" t=wl "$_fw" t=act "$_fa" t=ses "$SESSION_FILE")
    while read -r _w _m _e _t _p _ip; do
        case "$_w" in
            WRITE) $BB mv "$_new" "$ACTIVITY_FILE" ;;
            FIX)   get_ip_for_mac "$_m" >/dev/null ;;
            IDLE)  _cand="$_cand $_m|$_e|$_t|$_ip" ;;
        esac
    done <<EOT
$_ev
EOT
    _unlock
    [ -n "$_cand" ] || return

    # No upload OR download packets for a full timeout window, BUT that only proves the client isn't running any data-hungry app right now (phone
    # screen off, doze mode, etc.) - it does NOT prove the client actually walked away / disconnected. Before pausing, do a direct LAN-side
    # liveness probe (ICMP ping, and the ARP before it) to the client's own IP. This checks the device's network stack directly, which answers
    # instantly even when no app is generating traffic, so a device that is genuinely still connected won't get falsely paused.
    # Ten at a time, and without the lock: logins and coins used to wait up to a second for every client that had left.
    : > "$_alive"
    for _e in $_cand; do
        _ip=${_e##*"|"}; [ "$_ip" != "-" ] || continue
        ( $BB ping -c 1 -W 1 "$_ip" >/dev/null 2>&1 && echo "${_e%%"|"*}" >> "$_alive" ) &
        _pids="$_pids $!"; _n=$((_n + 1))
        [ $((_n % 10)) -eq 0 ] && { wait $_pids; _pids=""; }
    done
    [ -n "$_pids" ] && wait $_pids
    if [ -s "$_alive" ]; then
        # Still reachable on the LAN -> treat as active: only the time moves up.
        _lock
        $BB awk -v now="$NOW" 'NR == FNR { a[$1] = 1; next } ($1 in a) { $3 = now } { print }' "$_alive" "$ACTIVITY_FILE" > "$_new" 2>/dev/null \
            && $BB mv "$_new" "$ACTIVITY_FILE"
        _unlock
    fi
    for _e in $_cand; do
        _m=${_e%%"|"*}; _t=${_e#*"|"}; _p=${_t%%"|"*}; _t=${_t#*"|"}; _t=${_t%%"|"*}
        $BB grep -q "^$_m\$" "$_alive" && continue
        # paused, extended or logged out while we pinged: not this session any more
        $BB grep -q "^$_m $_p" "$SESSION_FILE" 2>/dev/null || continue
        pause_session "$_m" "$_p" "$NOW" "$_t"
    done
}

# /tmp is empty after a reboot, so coin sessions found here belong to customers who are inserting coins while the hotspot restarts (an update, a
# module update, a new gateway). They stay: the customer goes on where they were. The .result files stay too: they say "these coins are credited
# already"; without them a NodeMCU that repeats its report (it got no answer) was credited a second time. A NodeMCU repeats for up to 10 minutes
# (RESULT_MAX_AGE_MS), so only older files go, and slot locks whose session is gone.
coin_state_tidy() {
    local _cl _cs
    mkdir -p /tmp/coin_sessions
    $BB find /tmp/coin_sessions -type f -mmin +15 2>/dev/null | while read -r _cs; do rm -f "$_cs"; done
    rm -f /tmp/coin_lock 2>/dev/null
    for _cl in /tmp/coin_lock_*; do
        [ -f "$_cl" ] || continue
        _cs=$($BB awk 'NR == 1 { print $1 }' "$_cl" 2>/dev/null)
        { [ -n "$_cs" ] && [ -f "/tmp/coin_sessions/$_cs" ]; } || rm -f "$_cl"
    done
}

# One writer at a time for the settings files. Two saves at once (a double tap, two admin pages) shared one temp file: the live
# settings could end up with a single line, or one of the two saves was lost. Same rule for a dead holder as _lock.
_cfg_lock() {
    local i=0 p
    while ! mkdir /tmp/hotspot_cfg.lock 2>/dev/null; do
        if [ $((i % 10)) -eq 9 ]; then
            p=""; read -r p 2>/dev/null < /tmp/hotspot_cfg.lock/pid
            if [ "$i" -ge 100 ] || [ -z "$p" ] || ! kill -0 "$p" 2>/dev/null; then rm -f /tmp/hotspot_cfg.lock/pid; rmdir /tmp/hotspot_cfg.lock 2>/dev/null; fi
        fi
        $BB sleep 0.1 2>/dev/null || sleep 1
        i=$((i + 1))
    done
    read -r p i < /proc/self/stat
    { echo "$p" > /tmp/hotspot_cfg.lock/pid; } 2>/dev/null
}
_cfg_unlock() { rm -f /tmp/hotspot_cfg.lock/pid 2>/dev/null; rmdir /tmp/hotspot_cfg.lock 2>/dev/null; }

write_coin_config() {
    coin_state_tidy
    _cfg_lock
    rm -f /tmp/coin_strikes.txt /tmp/coin_queue.txt /tmp/coin_queue_*.txt 2>/dev/null
    # Always write coin_config.env regardless of COIN_ENABLED so hotspot.cgi
    # can read and update all vars at runtime without restarting the script.
    {
        printf 'NODEMCU_IP="%s"\n'          "$NODEMCU_IP"
        printf 'NODEMCU_MAC="%s"\n'         "$NODEMCU_MAC"
        printf 'NODEMCU_PORT="%s"\n'        "$NODEMCU_PORT"
        printf 'COIN_PSK="%s"\n'            "$COIN_PSK"
        printf 'NODEMCU_1_TITLE="%s"\n'     "$NODEMCU_1_TITLE"
        printf 'NODEMCU_1_ENABLED="%s"\n'   "$NODEMCU_1_ENABLED"
        printf 'NODEMCU_EXTRA_FILE="%s"\n'  "$NODEMCU_EXTRA_FILE"
        printf 'NODEMCU_AUTO_IFACE="%s"\n'  "${NODEMCU_AUTO_IFACE:-0}"
        printf 'COIN_TIMEOUT="%s"\n'        "$COIN_TIMEOUT"
        printf 'COIN_RATES="%s"\n'          "$COIN_RATES"
        # without it, a restart of the hotspot switched the lockout on again
        printf 'COIN_STRIKE_ENABLED="%s"\n' "${COIN_STRIKE_ENABLED:-1}"
        printf 'COIN_STRIKE_THRESHOLD="%s"\n' "$COIN_STRIKE_THRESHOLD"
        printf 'COIN_COOLDOWN="%s"\n'       "$COIN_COOLDOWN"
        # Without this line, every write_coin_config() call (hotspot
        # start/restart, NodeMCU IP change, boot) regenerates coin_config.env
        # from this exact list and silently drops whatever the admin toggled
        # via hotspot.cgi's coin_queue_set action — coin.sh only sources this
        # cache file (never globals.env directly), so it would then see
        # COIN_QUEUE_ENABLED as unset and fall back to the default (queue on).
        printf 'COIN_QUEUE_ENABLED="%s"\n'  "${COIN_QUEUE_ENABLED:-1}"
        printf 'COIN_RECONNECT_GRACE="%s"\n' "$COIN_RECONNECT_GRACE"
        printf 'COIN_ENABLED="%s"\n'        "$COIN_ENABLED"
        printf 'COIN_REQUIRE_INTERNET="%s"\n' "${COIN_REQUIRE_INTERNET:-0}"
        printf 'VOUCHER_REQUIRE_INTERNET="%s"\n' "${VOUCHER_REQUIRE_INTERNET:-0}"
        # Wrong-voucher anti-troll strike system (see login.sh). Without
        # these, every write_coin_config() call (hotspot start/restart,
        # NodeMCU IP change, boot) regenerates /tmp/coin_config.env from
        # this exact list and silently drops whatever the admin toggled via
        # hotspot.cgi's voucher_strike_set action — login.sh only sources
        # this cache file (never globals.env directly), so it would then
        # see VOUCHER_STRIKE_ENABLED as unset and fall back to disabled.
        printf 'VOUCHER_STRIKE_ENABLED="%s"\n' "${VOUCHER_STRIKE_ENABLED:-0}"
        printf 'VOUCHER_STRIKE_THRESHOLD="%s"\n' "${VOUCHER_STRIKE_THRESHOLD:-3}"
        printf 'VOUCHER_COOLDOWN="%s"\n'    "${VOUCHER_COOLDOWN:-60}"
        printf 'VOUCHER_ENABLED="%s"\n'     "${VOUCHER_ENABLED:-1}"
        # Same "without this line" reasoning as VOUCHER_STRIKE_* above: login.sh
        # and status.sh only ever see these via this cache file, so leaving
        # them out would reset the admin's Free WiFi settings (back to off)
        # on every write_coin_config() call - hotspot restart, boot, etc.
        printf 'FREE_WIFI_ENABLED="%s"\n'   "${FREE_WIFI_ENABLED:-0}"
        printf 'FREE_WIFI_MINUTES="%s"\n'   "${FREE_WIFI_MINUTES:-10}"
        printf 'FREE_WIFI_COOLDOWN="%s"\n'  "${FREE_WIFI_COOLDOWN:-1440}"
        printf 'FREE_WIFI_REQUIRE_INTERNET="%s"\n' "${FREE_WIFI_REQUIRE_INTERNET:-1}"
        printf 'FREE_WIFI_EXPIRY_MODE="%s"\n'    "${FREE_WIFI_EXPIRY_MODE:-none}"
        printf 'FREE_WIFI_EXPIRY_MINUTES="%s"\n' "${FREE_WIFI_EXPIRY_MINUTES:-60}"
        printf 'INTERNET_UP_FILE="%s"\n'    "${INTERNET_UP_FILE:-/tmp/internet_up}"
        printf 'HOTSPOT_BR="%s"\n'          "$HOTSPOT_BR"
        printf 'SESSION_FILE="%s"\n'        "$SESSION_FILE"
        printf 'PAUSED_FILE="%s"\n'         "$PAUSED_FILE"
        printf 'BB="%s"\n'                  "$BB"
        # QoS vars — also written so hotspot.cgi can update them live
        printf 'GLOBAL_RATE="%s"\n'         "$GLOBAL_RATE"
        printf 'PER_USER_RATE="%s"\n'       "$PER_USER_RATE"
        printf 'PER_USER_BURST="%s"\n'      "$PER_USER_BURST"
        printf 'UNAUTH_RATE="%s"\n'         "$UNAUTH_RATE"
        # Same "without this line" reasoning as AUTO_RESUME_ENABLED just
        # below: add_user_qos()/qos_rebalance_equal_share() only ever see
        # this var via a re-source of coin_config.env each watchdog tick
        # (never globals.env directly), so without dumping it here every
        # write_coin_config() call would silently drop the admin's Equal
        # Sharing toggle back to unset/off.
        printf 'EQUAL_SHARING_ENABLED="%s"\n' "${EQUAL_SHARING_ENABLED:-0}"
        # Same reasoning: setup_qos() only sees QOS_QDISC through the per-tick
        # re-source of this file, so leaving it out would reset the admin's
        # choice to the inline default on every write_coin_config() call.
        printf 'QOS_QDISC="%s"\n'           "${QOS_QDISC:-auto}"
        printf 'AUTORATE_ENABLED="%s"\n' "$AUTORATE_ENABLED"
        printf 'AUTORATE_DL_MIN="%s"\n' "$AUTORATE_DL_MIN"
        printf 'AUTORATE_DL_RATE="%s"\n' "$AUTORATE_DL_RATE"
        printf 'AUTORATE_DL_MAX="%s"\n' "$AUTORATE_DL_MAX"
        printf 'AUTORATE_UL_MIN="%s"\n' "$AUTORATE_UL_MIN"
        printf 'AUTORATE_UL_RATE="%s"\n' "$AUTORATE_UL_RATE"
        printf 'AUTORATE_UL_MAX="%s"\n' "$AUTORATE_UL_MAX"
        printf 'INACTIVITY_TIMEOUT="%s"\n'  "$INACTIVITY_TIMEOUT"
        printf 'AUTO_PAUSE_ENABLED="%s"\n'  "${AUTO_PAUSE_ENABLED:-1}"
        # Without this line, every write_coin_config() call (hotspot
        # start/restart, NodeMCU IP change, boot) regenerates
        # coin_config.env from this exact list and silently drops whatever
        # the admin toggled via hotspot.cgi's config_set action — status.sh
        # only sources this cache file (never globals.env directly), so it
        # would then see AUTO_RESUME_ENABLED as unset and fall back to off.
        printf 'AUTO_RESUME_ENABLED="%s"\n' "${AUTO_RESUME_ENABLED:-0}"
        # Same "without this line" reasoning as AUTO_RESUME_ENABLED above —
        # status.sh only ever sees this var via coin_config.env.
        printf 'RELOAD_AFTER_TIME_ADDED_ENABLED="%s"\n' "${RELOAD_AFTER_TIME_ADDED_ENABLED:-0}"
        printf 'ASK_CONVERT="%s"\n' "${ASK_CONVERT:-0}"
        printf 'PORTAL_IP="%s"\n'           "$PORTAL_IP"
        printf 'PORTAL_PORT="%s"\n'         "$PORTAL_PORT"
        printf 'PORTAL_BITS="%s"\n'         "${PORTAL_BITS:-24}"
        printf 'DHCP_START="%s"\n'          "$DHCP_START"
        printf 'DHCP_END="%s"\n'            "$DHCP_END"
        printf 'DHCP_DNS="%s"\n'            "$DHCP_DNS"
        printf 'ANTI_TETHER="%s"\n'         "${ANTI_TETHER:-0}"
        printf 'LAN_ISOLATE="%s"\n'         "${LAN_ISOLATE:-1}"
        printf 'MAC_RANDOMIZATION_FIX="%s"\n' "${MAC_RANDOMIZATION_FIX:-1}"
        printf 'HOTSPOT_ISOLATE="%s"\n'     "${HOTSPOT_ISOLATE:-1}"
        # Same "without this line..." reasoning as MAC_RANDOMIZATION_FIX just
        # above — PAUSE_ON_BOOT is only actually consulted once, at the
        # BOOT_MARKER gate near the bottom of this file, but that check reads
        # whatever this function last wrote here (coin_config.env, sourced
        # after globals.env), so leaving it out would silently reset the
        # admin's toggle back to the "1" inline default on every
        # write_coin_config() call (hotspot restart, NodeMCU IP change, etc.)
        # before the box next actually reboots.
        printf 'PAUSE_ON_BOOT="%s"\n'       "${PAUSE_ON_BOOT:-1}"
        # Data-based rates (spec 1.7, 8.1 row 12). Same "without this line" reasoning as every line above: the CGIs only ever see these through
        # this cache file, so leaving them out would reset the admin's data rates and auto-switch on every write_coin_config() call.
        printf 'DATA_RATES="%s"\n'         "$DATA_RATES"
        printf 'AUTO_SWITCH="%s"\n'        "${AUTO_SWITCH:-0}"
        printf 'DATA_FILE="%s"\n'          "$DATA_FILE"
        printf 'DATA_ACTIVE_FILE="%s"\n'   "$DATA_ACTIVE_FILE"
        printf 'DATA_LOCK="%s"\n'          "$DATA_LOCK"
    } > /tmp/coin_config.env.tmp && $BB mv /tmp/coin_config.env.tmp /tmp/coin_config.env    # atomic (O7-3, 8.1 row 12): a reader never sees it half-written
    _cfg_unlock
    if [ "$COIN_ENABLED" = "1" ]; then
        touch /tmp/coin_enabled
    else
        rm -f /tmp/coin_enabled
    fi
}

# ============================================================
# redirect.sh (captive-portal 302 CGI) — SINGLE source of truth
# ------------------------------------------------------------
# Previously this file was generated in TWO places (initial startup and
# apply_portal_ip_change), which meant any hand-edited redirect.sh was
# clobbered on every boot / IP change. This helper is the only generator.
#
# The emitted script resolves the portal IP DYNAMICALLY at request time and,
# critically, NEVER produces an empty host: an empty Location host makes the
# browser re-request the same URL, causing ERR_TOO_MANY_REDIRECTS. The current
# PORTAL_IP/PORTAL_PORT/WWW2_PORT are baked in as the guaranteed last-resort
# fallback so the target is always a reachable portal address.
# ============================================================
write_redirect_cgi() {
    $BB mkdir -p /lmepisowifi/hotspot/cgi-bin
    # NB: unquoted heredoc — ${PORTAL_IP}/${PORTAL_PORT}/${WWW2_PORT} expand NOW
    # (baked defaults); every runtime CGI var is escaped as \$VAR.
    cat > /lmepisowifi/hotspot/cgi-bin/redirect.sh <<EOF
#!/bin/sh
# 404 handler + captive-portal redirector (dynamic IP, host-agnostic).
BB="busybox"
[ -f /tmp/coin_config.env ] && . /tmp/coin_config.env

# 1. patched httpd exports the local socket addr the client actually hit
_srv_ip="\$SERVER_ADDR"
_srv_port="\$SERVER_PORT"

# 2. fallback: ask the kernel which local IP faces this client
if [ -z "\$_srv_ip" ] && [ -n "\$REMOTE_ADDR" ]; then
    _srv_ip=\$(ip -4 route get "\$REMOTE_ADDR" 2>/dev/null \\
        | \$BB awk '{for(i=1;i<=NF;i++) if(\$i=="src"){print \$(i+1); exit}}')
fi

# 3. config override, then the baked-in portal IP
[ -z "\$_srv_ip" ] && _srv_ip="\${PORTAL_IP:-${PORTAL_IP}}"

# 4. HARD guarantee: never allow an empty host (empty host => redirect loop)
_srv_ip="\${_srv_ip:-${PORTAL_IP}}"
_srv_port="\${_srv_port:-\${PORTAL_PORT:-${PORTAL_PORT}}}"

case "\${REQUEST_URI%%\\?*}" in
    /admin|/admin/|/admin/*)
        _loc="http://\${_srv_ip}:${WWW2_PORT}/"
        ;;
    *)
        _cb="\$(\$BB date +%s)"
        # the operator's own page (Hotspot > Portal > Your Own Page) when it is switched on and there
        _page=index.html; [ -f /lmepisowifi/hotspot_data/custom_portal.on ] && [ -s /lmepisowifi/hotspot/custom/index.html ] && _page=custom/index.html
        _loc="http://\${_srv_ip}:\${_srv_port}/\${_page}?v=\${_cb}"
        ;;
esac

echo "Status: 302 Found"
echo "Location: \${_loc}"
echo "Content-Type: text/html"
echo "Cache-Control: no-cache, no-store"
echo "Pragma: no-cache"
echo "Connection: close"
echo ""
echo "<!DOCTYPE html><html><head>"
echo "<meta http-equiv=\\"refresh\\" content=\\"0;url=\${_loc}\\">"
echo "</head><body>"
echo "Redirecting to <a href=\\"\${_loc}\\">\${_loc}</a>..."
echo "</body></html>"
EOF
    $BB chmod +x /lmepisowifi/hotspot/cgi-bin/redirect.sh 2>/dev/null
}

# ============================================================
# PORTAL IP CHANGE — live apply without hotspot restart
# Called by the watchdog when /tmp/hotspot_portal_ip_reload appears.
# Rebuilds the bridge IP, firewall, DHCP, httpd, and redirect.sh
# to match the new PORTAL_IP (and optionally PORTAL_PORT).
# ============================================================
apply_portal_ip_change() {
    local new_ip="$1" new_port="${2:-$PORTAL_PORT}"
    # old_ip/old_port are passed explicitly by the caller (3rd/4th args) when
    # available. Do NOT fall back to reading $PORTAL_IP/$PORTAL_PORT here as
    # the "current" value — the watchdog loop re-sources /tmp/coin_config.env
    # every tick (which hotspot.cgi's save_coin_env_var already updated to
    # the NEW port before this function runs), so by the time we get here
    # those globals may already equal new_ip/new_port. Trusting them for
    # "old" would make the old-httpd kill below a no-op and leak a stray
    # busybox httpd bound to the previous port forever.
    local old_ip="${3:-$PORTAL_IP}" old_port="${4:-$PORTAL_PORT}"
    local old_subnet new_subnet _pb

    # Data-based rates (spec 3.7): steps 4 to 6 flush HOTSPOT_FWD, which destroys every per-MAC upload counter. Hold, snapshot and flush first.
    data_bracket_begin

    old_subnet=$(cat /tmp/hotspot_subnet.mark 2>/dev/null)
    [ -z "$old_subnet" ] && { portal_geom "$old_ip"; old_subnet="$PG_NET"; }
    portal_geom "$new_ip"; new_subnet="$PG_NET"      # PORTAL_BITS is the new one already (coin_config.env, re-read every tick)

    # 1. Update in-memory variables (watchdog will use them immediately)
    PORTAL_IP="$new_ip"
    PORTAL_PORT="$new_port"

    # 2. Reconfigure the bridge interface to the new gateway IP
    ifconfig "$HOTSPOT_BR" "$PORTAL_IP" netmask "$PG_MASK" up 2>/dev/null
    portal_neigh_room

    # 3. Tear down old firewall INPUT rate-limit rules (port-specific)
    iptables -t filter -D INPUT -p tcp --dport "$old_port" \
        -m state --state NEW -m comment --comment "lmehspt_ratelimit" -j DROP 2>/dev/null
    iptables -t filter -D INPUT -p tcp --dport "$old_port" \
        -m state --state NEW -j DROP 2>/dev/null
    iptables -t filter -D INPUT -p tcp --dport "$old_port" \
        -m state --state NEW -m limit --limit 20/sec --limit-burst 40 -m comment --comment "lmehspt_ratelimit" -j ACCEPT 2>/dev/null
    iptables -t filter -D INPUT -p tcp --dport "$old_port" \
        -m state --state NEW -m limit --limit 20/sec --limit-burst 40 -j ACCEPT 2>/dev/null

    # 4. Tear down old NAT chains (flush + delete so setup_firewall can recreate)
    iptables -t nat -D PREROUTING -i "$HOTSPOT_BR" -j HOTSPOT 2>/dev/null
    iptables -t nat -F HOTSPOT 2>/dev/null
    iptables -t nat -X HOTSPOT 2>/dev/null
    iptables -t nat -D POSTROUTING -s "$old_subnet" -j MASQUERADE 2>/dev/null

    # 5. Tear down old filter chain
    iptables -t filter -D FORWARD -i "$HOTSPOT_BR" -j HOTSPOT_FWD 2>/dev/null
    iptables -t filter -F HOTSPOT_FWD 2>/dev/null
    iptables -t filter -X HOTSPOT_FWD 2>/dev/null

    # 6. Rebuild firewall for new IP/port (writes new subnet marker)
    setup_firewall
    restore_fw_sessions
    setup_whitelist

    # 7. Restart DHCP with new pool.
    #    Only wipe the lease file when the pool itself changed (new_subnet
    #    != old_subnet). A port-only change -- or any change that leaves
    #    the network the same -- means every lease already in that file is
    #    still valid; deleting it would forget currently-connected clients
    #    and let the fresh udhcpd hand their in-use IP to someone else.
    [ -f /tmp/hotspot_dhcp.pid ] && { kill -9 "$(cat /tmp/hotspot_dhcp.pid)" 2>/dev/null; rm -f /tmp/hotspot_dhcp.pid; }
    for _pid in $($BB ps ww | $BB grep "hotspot_dhcp.conf" | $BB grep -v grep | $BB awk '{print $1}'); do
        kill -9 "$_pid" 2>/dev/null
    done
    [ "$new_subnet" != "$old_subnet" ] && rm -f /tmp/udhcpd.leases
    start_dhcp
    # NodeMCUs were re-addressed into the new pool by hotspot.cgi; make sure the
    # DROP rules, ARP cache and associations follow (setup_firewall above ran
    # before this point, so this is a no-op re-apply for the rules themselves).
    nodemcu_apply_moves

    # 8. Restart captive-portal httpd on new IP:port
    # Match on the hotspot's httpd.conf rather than just "$old_ip:$old_port" —
    # that string can be stale (see comment above old_ip/old_port) and would
    # silently fail to match, leaving the previous instance running forever.
    # Killing every hotspot-portal httpd NOT bound to the new address is
    # self-healing: it also mops up any stray instance left behind by a
    # prior occurrence of that bug, without needing a reboot.
    for _pid in $($BB ps ww | $BB grep httpd | $BB grep -v grep | $BB grep -F "hotspot/httpd.conf" | $BB grep -v -F "$PORTAL_IP:$PORTAL_PORT" | $BB awk '{print $1}'); do
        kill -9 "$_pid" 2>/dev/null
    done
    ensure_port80_clear
    $BB httpd -p "$PORTAL_IP:$PORTAL_PORT" -h /lmepisowifi/hotspot \
        -c /lmepisowifi/hotspot/httpd.conf 2>/dev/null
    $BB chmod +x /lmepisowifi/hotspot/cgi-bin/*.sh 2>/dev/null

    # 9. Regenerate redirect.sh with the new portal URL (single source of truth)
    write_redirect_cgi

    # 10. Refresh coin_config.env so coin.sh picks up new IP
    write_coin_config

    # Data-based rates: restore_fw_sessions above re-inserted the rules of the running data sessions; only the upload counters restarted.
    # The meter re-reads the new portal /24 from the config just written (the bracket's end asks it to).
    data_bracket_end ul

    # 11. A client only asks for a new address when it reconnects. Until then it keeps the old address and the old
    #     gateway, so it has no internet and no portal: disconnect everyone now that DHCP and the portal are ready.
    if [ "$new_ip" != "$old_ip" ] || [ "$new_subnet" != "$old_subnet" ]; then
        for _pb in $HOTSPOT_INTERFACES; do kick_iface_stas "$_pb" "the gateway is now $PORTAL_IP"; done
    fi

    # 12. The NodeMCUs keep their own copy of the portal's address: have it corrected.
    : > "$NODEMCU_PORTAL_FLAG"
}


# Runs busybox ntpd as a CLIENT daemon. Its -S handler maintains
# /tmp/ntp_synced so income.sh can tell when the clock is genuinely
# synchronized before trusting the date for period resets.
# Client mode routes out the WAN default route (br0) automatically — we
# deliberately do NOT pass -I (that would turn ntpd into a SERVER bound
# to the interface and listen on UDP/123).
# ============================================================
start_ntp() {
    # NTP must only run while the hotspot is enabled. The watchdog that calls
    # this only exists when HOTSPOT_ENABLED=1, but re-check here so a runtime
    # toggle to 0 (written into coin_config.env and re-sourced each tick) stops
    # us from reviving ntpd for a disabled hotspot.
    [ "${HOTSPOT_ENABLED:-1}" = "1" ] || return 0

    # Ensure DNS resolution is healthy before starting or checking ntpd
    check_and_fix_dns

    # Don't spawn a second instance (avoids two daemons fighting over the clock).
    # We use ps | grep here because BusyBox pidof fails to find ntpd when run via the multicall binary.
    $BB ps ww | $BB grep "ntpd -S" | $BB grep -v grep >/dev/null 2>&1 && return 0
    [ -x "$NTP_EVENT" ] || $BB chmod +x "$NTP_EVENT" 2>/dev/null
    NTP_PEERS=""
    for s in $NTP_SERVERS; do NTP_PEERS="$NTP_PEERS -p $s"; done
    [ -n "$NTP_PEERS" ] || return 0

    # NOTE: we deliberately do NOT pass -N. On this RTL9607C busybox build the
    # high-priority -N flag needs CAP_SYS_NICE; without it ntpd aborts at launch
    # and no daemon is left running (the reported `ps | grep ntp` showed none).
    # No -n  -> ntpd daemonizes itself; no -I -> client mode (routes out the WAN
    # default route, never binds UDP/123 as a server). -S handler maintains the
    # /tmp/ntp_synced marker income.sh relies on. We still background + disown
    # the call and confirm a pid appeared, retrying once, so a transient failure
    # to fork doesn't silently leave income resets paused forever.
    _try=0
    while [ "$_try" -lt 2 ]; do
        ( $BB ntpd -S "$NTP_EVENT" $NTP_PEERS >/dev/null 2>&1 & )
        $BB sleep 1
        $BB ps ww | $BB grep "ntpd -S" | $BB grep -v grep >/dev/null 2>&1 && return 0
        _try=$(( _try + 1 ))
    done
    return 1
}

# ============================================================
# Hardware NAT control (D-17).
# The Realtek flow cache forwards an established long flow past netfilter and
# tc, so the per-MAC counters and the shaper never see it. While the hotspot is
# enabled the daemon keeps it off: hwnat_off runs once per start, right after
# cleanup_old_hotspot. It goes back on only when the hotspot is really disabled
# (hwnat_restore: admin stop in hotspot.cgi, hotspot uninstall in module_ctl.sh).
# Never from cleanup_old_hotspot (it runs at every start), and not on a restart,
# a reboot or an OTA.
# /proc/fc/ctrl/hwnat is write-only and every write prints a kernel banner, so
# the state is read from trap_to_ps ("Trap to PS mode enabled" = flag 0 =
# hardware NAT off) and a write happens only when it is needed. A router without
# trap_to_ps has nothing to read it from: 0 is written at every start, and "off"
# then means the write was accepted.
#   /tmp/hotspot_hwnat_off    marker: this daemon wrote the 0 (tmpfs, so a reboot
#                             resets it together with the flag)
#   /tmp/hotspot_hwnat_state  one word: off | kept-off | failed | n/a | config-off
#                             (removed by hwnat_restore; a missing file means
#                             "the hotspot is not running, no state to show")
# Defined above the --lib guard, so hotspot.cgi can call hwnat_restore after
# sourcing this file with --lib.
# ============================================================
HWNAT_CTRL="${HWNAT_CTRL:-/proc/fc/ctrl/hwnat}"
HWNAT_TRAP="${HWNAT_TRAP:-/proc/fc/ctrl/trap_to_ps}"
HWNAT_MARK="${HWNAT_MARK:-/tmp/hotspot_hwnat_off}"
HWNAT_STATE="${HWNAT_STATE:-/tmp/hotspot_hwnat_state}"

_hwnat_is_off() {
    $BB grep -q 'Trap to PS mode enabled' "$HWNAT_TRAP" 2>/dev/null
}

hwnat_off() {
    if [ "${DISABLE_HWNAT:-1}" != "1" ]; then
        echo "config-off" > "$HWNAT_STATE" 2>/dev/null
        return 0
    fi
    if [ ! -e "$HWNAT_CTRL" ]; then
        echo "n/a" > "$HWNAT_STATE" 2>/dev/null
        return 0
    fi
    if [ ! -e "$HWNAT_TRAP" ]; then
        if { echo 0 > "$HWNAT_CTRL"; } 2>/dev/null; then
            : > "$HWNAT_MARK" 2>/dev/null
            echo "off" > "$HWNAT_STATE" 2>/dev/null
        else
            echo "failed" > "$HWNAT_STATE" 2>/dev/null
            logger -t lmehspt "hwnat: could not write 0 to $HWNAT_CTRL - hardware NAT may still bypass the counters and the shaper" 2>/dev/null
        fi
        return 0
    fi
    if _hwnat_is_off; then
        # Already 0: write nothing (a restart stays silent). Ours if an earlier
        # start left the marker, somebody else's if not.
        if [ -e "$HWNAT_MARK" ]; then
            echo "off" > "$HWNAT_STATE" 2>/dev/null
        else
            echo "kept-off" > "$HWNAT_STATE" 2>/dev/null
        fi
        return 0
    fi
    echo 0 > "$HWNAT_CTRL" 2>/dev/null
    # Read the state back. The driver is expected to apply the write at once, so
    # the first read succeeds; the short retry only covers a driver that applies
    # it a moment later, which would otherwise be reported as "failed".
    local _hn=0
    while [ "$_hn" -lt 3 ] && ! _hwnat_is_off; do
        $BB sleep 0.1 2>/dev/null || $BB sleep 1
        _hn=$((_hn + 1))
    done
    if _hwnat_is_off; then
        : > "$HWNAT_MARK" 2>/dev/null
        echo "off" > "$HWNAT_STATE" 2>/dev/null
    else
        echo "failed" > "$HWNAT_STATE" 2>/dev/null
        logger -t lmehspt "hwnat: wrote 0 to $HWNAT_CTRL but $HWNAT_TRAP does not read 'Trap to PS mode enabled' - hardware NAT may still bypass the counters and the shaper" 2>/dev/null
    fi
    return 0
}

hwnat_restore() {
    # Only for a real disable. Undo our own write and nothing else.
    if [ -e "$HWNAT_MARK" ]; then
        [ -e "$HWNAT_CTRL" ] && echo 1 > "$HWNAT_CTRL" 2>/dev/null
        $BB rm -f "$HWNAT_MARK" 2>/dev/null
    fi
    # The state describes a running hotspot; after a real disable any word would be stale.
    $BB rm -f "$HWNAT_STATE" 2>/dev/null
    return 0
}

# R4 (spec DATA_RATES_SPEC.md 7.8 item 3, 8.1 row 16, A-38): restart the Telegram bot when its code changed. The bot is a long-lived process that read
# notify.sh, ratevalidity.sh and datalib.sh once, at its start, so after an update it keeps running the OLD code (an old /kick would cut a data customer's
# rules without a snapshot, an old /addtime would start a second live time session). notify.sh writes /tmp/telegram_bot.sum (sha256sum of those three files)
# when the bot starts, from either launcher. Here that marker is compared with the files now on disk; a RUNNING bot whose marker is missing or different is
# killed and started again. The check itself is `notify.sh --bot-refresh` (www2/sh), which ota.sh calls too. A checksum, not the version string: a hotspot
# module update changes these files without changing VERSION. A bot that is not running, or a box without sha256sum, is left alone.
restart_stale_bot() {
    [ -f /lmepisowifi/www2/sh/notify.sh ] || return 0
    sh /lmepisowifi/www2/sh/notify.sh --bot-refresh >/dev/null 2>&1
    return 0
}

# Guard: if the admin UI stopped the hotspot, exit without starting.
# Default is "1" (missing var → start normally) so the very first run,
# before the admin page has ever saved anything, still works.
# --force too: only ota.sh uses it, and the ota.sh of 1.6.4 (M2) starts a hotspot that the admin switched off
if [ "${HOTSPOT_ENABLED:-1}" != "1" ] && [ -z "$LMEHSPT_LIB_ONLY" ]; then
    exit 0
fi

if [ -z "$LMEHSPT_LIB_ONLY" ]; then
# One start at a time. At boot this script waits up to minutes for the vendor's start-up; the page said "Stopped", Start then ran a second hotspot beside
# this one, and Stop ended only one of the two. The marker says "starting" to the page, and a Stop meanwhile ends the start.
STARTING=/tmp/lmehspt.starting
if ! mkdir $STARTING 2>/dev/null; then
    _sp=""; read -r _sp 2>/dev/null < $STARTING/pid
    [ -n "$_sp" ] || { $BB sleep 1; read -r _sp 2>/dev/null < $STARTING/pid; }
    if [ -n "$_sp" ] && [ "$_sp" != "$$" ] && $BB grep -q lmehspt "/proc/$_sp/cmdline" 2>/dev/null; then exit 0; fi
    mkdir -p $STARTING
fi
echo $$ > $STARTING/pid
trap 'rm -f $STARTING/pid; rmdir $STARTING 2>/dev/null' EXIT
_stopped_meanwhile() { $BB grep -Eq '^HOTSPOT_ENABLED="?0"?[[:space:]]*$' /lmepisowifi/globals.env 2>/dev/null; }
nodemcu_fix_ip
wait_for_wlan_ready
_stopped_meanwhile "$1" && exit 0
restart_stale_bot  # R4: a bot that started before this update must not keep running the old code
cleanup_old_hotspot
hwnat_off          # D-17: keep hardware NAT off while the hotspot runs (silent if it already is)


# The data folder must exist before anything below reads or writes it (a new volume has none; startup.sh makes it too,
# this covers a hotspot started by hand, by ota.sh or by module_ctl.sh).
$BB mkdir -p "${USERS_FILE%/*}" 2>/dev/null
# parts of an upload (Hotspot > Portal > Your Own Page) that a power cut left behind
rm -f /lmepisowifi/hotspot_data/custom_portal/.up.* 2>/dev/null

# Paused time with a "Valid" limit, saved by an older version: note which boot it belongs to, while the uptime can still tell
if type rv_stamp_boot >/dev/null 2>&1; then _lock; rv_stamp_boot "$($BB awk '{print int($1)}' /proc/uptime)"; _unlock; fi

if [ ! -f "$BOOT_MARKER" ]; then
    touch "$SESSION_FILE" 2>/dev/null
    _lock
    restore_users_file_from_backup
    restore_income_file_from_backup
    restore_data_file_from_backup
    # SESSION_FILE (tmpfs) is gone after a real reboot, so every users.txt
    # row still marked "active" from before it has no live firewall rule
    # backing it anymore. This one-time call folds those into "paused" (see
    # PAUSE_ON_BOOT in defaults.env for the full rationale) — off leaves
    # them "active" as-is, though the periodic 5-minute
    # sync_to_persistent_db call further down still catches and pauses any
    # that are still stale then, same as it would for any other
    # USERS_FILE/SESSION_FILE desync, boot-related or not.
    [ "${PAUSE_ON_BOOT:-1}" = "1" ] && sync_to_persistent_db
    busybox sync 2>/dev/null
    backup_users_file
    backup_income_file
    [ "$DATA_LIB_OK" = "1" ] && backup_data_file
    busybox sync 2>/dev/null
    _unlock
    touch "$BOOT_MARKER"
fi

(
    cd /lmepisowifi/hotspot

    # OS captive-portal probe paths must be served by busybox httpd.
    # BusyBox httpd only executes CGI when the URL path starts with /cgi-bin/
    # or matches a file-extension interpreter mapping in httpd.conf.
    # Probe paths like /generate_204, /ncsi.txt, /hotspot-detect.html have
    # fixed names dictated by each OS — we cannot make busybox execute them
    # as CGI.  Symlinks to index.html are the correct approach: unauthenticated
    # probe requests hit the captive portal page (which causes the OS popup);
    # authenticated MACs have an iptables nat RETURN rule that bypasses DNAT
    # entirely, so their probes go directly to the real internet and get the
    # correct 204/Success response there. detect.sh (an earlier, MAC/session-aware
    # take on this same redirect) was removed — 404to302 + redirect.sh below
    # is the actual, simpler path every unauthenticated probe hits in production.

    # The operator's own portal page is in hotspot_data (an update does not touch it) and is served as /custom/.
    [ -d /lmepisowifi/hotspot_data/custom_portal ] && [ ! -e custom ] && ln -s ../hotspot_data/custom_portal custom 2>/dev/null

    # Create the 302 redirect CGI script (single source of truth). This is the
    # magic that reliably triggers the "Sign in to network" prompt for any
    # arbitrary OS probe path by returning a standard HTTP 302 Found status code.
    write_redirect_cgi

    # Create httpd.conf.
    #
    # Primary path (custom "404to302" directive, added via our httpd.c patch):
    # for ANY unknown/not-found URL the patched httpd emits a real "302 Found"
    # with "Location: /cgi-bin/redirect.sh" directly from send_headers(), before
    # it would ever try to serve an error-page body. The browser then makes an
    # ordinary (non-error) GET to /cgi-bin/redirect.sh, which BusyBox executes as
    # CGI and which resolves the real portal IP (SERVER_ADDR) and answers with the
    # final 302 to the splash page. A relative "/cgi-bin/redirect.sh" is used on
    # purpose so nothing here is tied to PORTAL_IP/port (no regeneration on IP
    # change); redirect.sh itself supplies the absolute, host-correct target.
    #
    # Fallback path (E404): on an UNPATCHED busybox build the 404to302 line is an
    # unknown directive and is simply ignored, so E404 still serves the tiny
    # static redirect.html (whose meta-refresh/JS hits the same CGI). E404 must
    # point at a static file, not a CGI, because an unpatched build would serve a
    # CGI error target as raw source. On a patched build E404 stays dormant
    # because the 404 is turned into a 302 before any error page is considered.
cat > httpd.conf <<'EOF'
404to302:cgi-bin/redirect.sh
CacheControl:no-cache
EOF


    # Static E404 target referenced above. Kept host-agnostic (relative URL,
    # no embedded PORTAL_IP/port) so it never needs regenerating on a live
    # portal IP/port change (see apply_portal_ip_change). The meta-refresh +
    # JS both fire an ordinary (non-error) GET to /cgi-bin/redirect.sh, which
    # BusyBox executes as CGI and answers with the real 302 Found.

    # /admin -> www2 admin UI. Served as a real static page (not a 404), so it

    # /admin -> www2 admin UI. Served as a real static page (not a 404), so it
    # works even on busybox builds that don't run the E404 CGI. The target host
    # is resolved client-side from the address the visitor actually used
    # (location.hostname), so the portal IP is never hardcoded here; only the
    # www2 port (${WWW2_PORT}) is baked in. A meta-refresh + link fallback (using
    # the configured PORTAL_IP) covers the rare no-JavaScript case.
    $BB mkdir -p admin
    cat > admin/index.html <<EOF
<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Admin</title>
<script>
(function(){
  var h = location.hostname || "${PORTAL_IP}";
  location.replace(location.protocol + "//" + h + ":${WWW2_PORT}/");
})();
</script>
<meta http-equiv="refresh" content="1;url=http://${PORTAL_IP}:${WWW2_PORT}/">
</head>
<body style="font-family:sans-serif;text-align:center;margin-top:3em">
Redirecting to the admin dashboard&hellip;
<p><a id="l" href="http://${PORTAL_IP}:${WWW2_PORT}/">Continue</a></p>
<script>
(function(){
  var h = location.hostname || "${PORTAL_IP}";
  document.getElementById("l").href = location.protocol + "//" + h + ":${WWW2_PORT}/";
})();
</script>
</body>
</html>
EOF
)

setup_network
setup_firewall
restore_fw_sessions
setup_whitelist
start_dhcp
WAN_INT=$(resolve_wan_int)
setup_qos
# This script read the settings when it started, up to some minutes ago (it waits for the WiFi). Read them again, or a setting saved on the
# admin page since then is undone in the live copy. In a subshell: the network above was made with the old values, and the
# watchdog must still see a changed portal address as a change.
(
    [ -f /lmepisowifi/globals.env ] && . /lmepisowifi/globals.env
    [ -f /tmp/coin_config.env ] && . /tmp/coin_config.env
    write_coin_config
)
# Data-based rates: sessions that were running when the hotspot stopped come back with their rules (restore_fw_sessions above) and now their
# classes; every counter restarted at 0, so re-base all of them, then end the hold that cleanup_old_hotspot started (spec 3.7, part 7 R1).
if [ "$DATA_LIB_OK" = "1" ]; then
    if [ -s "$DATA_ACTIVE_FILE" ]; then
        restore_qos_sessions
        data_rebase_all all
    fi
    [ -f "$DATA_HOLD" ] && data_release
fi
check_and_fix_dns
start_ntp

if ! $BB ps ww | $BB grep "httpd" | $BB grep -v grep | $BB grep -q -F "$PORTAL_IP:$PORTAL_PORT"; then
    ensure_port80_clear
    $BB httpd -p $PORTAL_IP:$PORTAL_PORT -h /lmepisowifi/hotspot -c /lmepisowifi/hotspot/httpd.conf
    $BB chmod +x /lmepisowifi/hotspot/cgi-bin/*.sh
fi

( 
    LAST_SNAPSHOT=0
    LAST_QOS_SYNC=0
    LAST_NM_PORTAL=0
    : > "$NODEMCU_PORTAL_FLAG"      # once per start: the address may have been changed while the hotspot was off
    LAST_INCOME=0
    LAST_PORT80_SCAN=0
    LAST_INETCHECK=0
    LAST_ACTIVITY=0
    _round=0
    trap - EXIT
    read -r _wd_self _wd_x < /proc/self/stat
    [ "$DATA_LIB_OK" = "1" ] && _data_self_pid     # this subshell's real PID, for DATA_LOCK (spec 3.3): $$ here is the dead parent script
    while true; do
        # Another hotspot's watchdog has the pid file: this one is a leftover (a start beside a start). The parent needs a moment to write the file.
        if [ "$_round" -ge 5 ]; then
            _wd_x=""; read -r _wd_x 2>/dev/null < /tmp/hotspot_watchdog.pid
            [ -z "$_wd_x" ] || [ "$_wd_x" = "$_wd_self" ] || exit 0
        fi
        # Re-source the runtime config every tick so config_set / qos_apply
        # changes take effect without a hotspot restart.
        # INACTIVITY_TIMEOUT is read by check_inactivity() each call.
        # Rate vars (GLOBAL_RATE etc.) are used by setup_qos on the next
        # self-heal trigger, which fires within 1s of the root qdisc being removed.
        [ -f /tmp/coin_config.env ] && . /tmp/coin_config.env

        # QoS reload requested by hotspot.cgi (qos_apply action).
        # This is safer than letting the CGI delete qdiscs directly because
        # the watchdog knows the correct WAN_INT (may differ from br0 if
        # the repurpose-as-WAN feature is active).
        if [ -f /tmp/hotspot_qos_reload ]; then
            rm -f /tmp/hotspot_qos_reload
            data_bracket_begin      # spec 3.7: every 2:CID class is rebuilt, so download counters restart
            setup_qos
            restore_qos_sessions
            data_bracket_end dl
        fi

        # Portal IP/port change requested by hotspot.cgi (ifaces_set action).
        # apply_portal_ip_change() rebuilds bridge IP, firewall, DHCP, httpd,
        # and redirect.sh atomically without requiring a full hotspot restart.
        if [ -f /tmp/hotspot_portal_ip_reload ]; then
            rm -f /tmp/hotspot_portal_ip_reload
            _new_pip=$(cat /tmp/hotspot_portal_ip_new 2>/dev/null)
            _new_ppt=$(cat /tmp/hotspot_portal_port_new 2>/dev/null)
            _old_pip=$(cat /tmp/hotspot_portal_ip_old 2>/dev/null)
            _old_ppt=$(cat /tmp/hotspot_portal_port_old 2>/dev/null)
            rm -f /tmp/hotspot_portal_ip_new /tmp/hotspot_portal_port_new \
                  /tmp/hotspot_portal_ip_old /tmp/hotspot_portal_port_old
            [ -n "$_new_pip" ] && apply_portal_ip_change "$_new_pip" "${_new_ppt:-$PORTAL_PORT}" "$_old_pip" "$_old_ppt"
        fi

        # DHCP range / DNS change requested by hotspot.cgi (dhcp_set action)
        # that did NOT move the gateway (a gateway move goes through the
        # portal_ip_reload path above, which restarts DHCP itself). Rebuild the
        # lease pool in place: DHCP_START/DHCP_END/DHCP_DNS were already
        # re-sourced from coin_config.env at the top of this tick. The lease DB
        # is wiped because the pool boundaries moved - keeping stale leases could
        # hand an in-pool address to a client now outside it, or collide with a
        # NodeMCU static lease.
        if [ -f /tmp/hotspot_dhcp_reload ]; then
            rm -f /tmp/hotspot_dhcp_reload
            [ -f /tmp/hotspot_dhcp.pid ] && { kill -9 "$(cat /tmp/hotspot_dhcp.pid)" 2>/dev/null; rm -f /tmp/hotspot_dhcp.pid; }
            for _pid in $($BB ps ww | $BB grep "hotspot_dhcp.conf" | $BB grep -v grep | $BB awk '{print $1}'); do
                kill -9 "$_pid" 2>/dev/null
            done
            rm -f /tmp/udhcpd.leases
            start_dhcp
            hotspot_dns_rules
            # A save can re-pack NodeMCU addresses (hotspot.cgi's
            # _dhcp_renormalize_ips): re-point the FORWARD DROP isolation at
            # the current IPs, flush stale ARP, and nudge ONLY the units that
            # actually moved to re-DHCP so the new static IP takes effect now
            # instead of at their next lease renewal.
            nodemcu_apply_moves
            kick_out_of_range
        fi

        # Anti-tether hot-toggle: if ANTI_TETHER changed since last tick, apply.
        _at_want="${ANTI_TETHER:-0}"
        if [ "${_at_last:-}" != "$_at_want" ]; then
            _at_last="$_at_want"
            teardown_anti_tether 2>/dev/null
            case "$_at_want" in 1|yes|true) setup_anti_tether ;; esac
        fi

        # LAN isolation hot-toggle: if LAN_ISOLATE changed since last tick, apply.
        _li_want="${LAN_ISOLATE:-1}"
        if [ "${_li_last:-unset}" != "$_li_want" ]; then
            _li_last="$_li_want"
            # Tear down first (clean slate regardless of new state)
            _old_lan=$(cat /tmp/hotspot_lan_isolate.mark 2>/dev/null)
            [ -n "$_old_lan" ] && iptables -t filter -D FORWARD -i $HOTSPOT_BR -d "$_old_lan" -j DROP 2>/dev/null
            rm -f /tmp/hotspot_lan_isolate.mark
            for _priv_net in $LAN_ISOLATE_PRIVATE_NETS; do
                iptables -t filter -D FORWARD -i $HOTSPOT_BR -d "$_priv_net" -j DROP 2>/dev/null
            done
            iptables -t filter -D INPUT -i $HOTSPOT_BR -p tcp --dport $WWW2_PORT -j ACCEPT 2>/dev/null
            case "$_li_want" in
            1|yes|true)
                _lan_gw=$(resolve_br0_gateway)
                _lan_subnet=$(printf '%s' "$_lan_gw" | $BB sed 's/\.[^.]*$/.0\/24/')
                iptables -t filter -I FORWARD 1 -i $HOTSPOT_BR -d "$_lan_subnet" -j DROP
                printf '%s\n' "$_lan_subnet" > /tmp/hotspot_lan_isolate.mark
                for _priv_net in $LAN_ISOLATE_PRIVATE_NETS; do
                    iptables -t filter -I FORWARD 1 -i $HOTSPOT_BR -d "$_priv_net" -j DROP
                done
                iptables -t filter -I INPUT 1 -i $HOTSPOT_BR -p tcp --dport $WWW2_PORT -j ACCEPT
                ;;
            esac
        fi

        # Hotspot client isolation hot-toggle: if HOTSPOT_ISOLATE changed
        # since last tick, re-apply (apply_hotspot_isolate tears down its
        # own prior state first regardless of the new value).
        _hi_want="${HOTSPOT_ISOLATE:-1}"
        if [ "${_hi_last:-unset}" != "$_hi_want" ]; then
            _hi_last="$_hi_want"
            apply_hotspot_isolate
        fi

        # Checks that repair what something else (mostly the vendor's own programs) took away start a dozen programs, so they run every 5th round
        # (_slow=1). Time that runs out, the bridge and everything asked for by the web pages stay at every round.
        _round=$((_round + 1)); _slow=0
        # The markers of finished coin sessions are needed for minutes, but nothing removed them until the next start. Every half hour the ones that are
        # older than the last time go. Compared with a file and not with the clock, which jumps when the time is set.
        if [ $((_round % 1800)) -eq 0 ]; then
            [ ! -f /tmp/coin_sessions/.old ] || $BB find /tmp/coin_sessions -name '*.result' ! -newer /tmp/coin_sessions/.old 2>/dev/null | while read -r _x; do rm -f "$_x"; done
            : > /tmp/coin_sessions/.old
        fi
        [ $((_round % 5)) -eq 1 ] && _slow=1

        # Re-evaluate upstream interface (repurpose may have been toggled)
        _new_wan="$WAN_INT"
        [ "$_slow" = "1" ] && _new_wan=$(resolve_wan_int)
        if [ "$_new_wan" != "$WAN_INT" ]; then
            data_bracket_begin      # spec 3.7: before the first destructive line
            tc qdisc del dev "$WAN_INT" root 2>/dev/null
            WAN_INT="$_new_wan"
            setup_qos
            restore_qos_sessions
            data_bracket_end dl
        fi

        # Upload shaper interface: a vendor WAN profile can come up, go away or
        # move (PON reconnect, WAN-profile edit) while the hotspot runs. Checked
        # every ~5 ticks rather than every tick (it forks ip/tc/awk); a vanished
        # interface is also caught at once by the qdisc self-heal check below.
        if [ "$_slow" = "1" ]; then
            _qos_prev="$QOS_WAN_INT:$QOS_WAN_SHARED"
            set_qos_wan_int
            if [ "$QOS_WAN_INT:$QOS_WAN_SHARED" != "$_qos_prev" ]; then
                data_bracket_begin  # spec 3.7: the whole QoS tree is rebuilt, and this needs no admin action
                setup_qos
                restore_qos_sessions
                data_bracket_end dl
            fi
        fi

        # Normalise rate variables (handles bare m/k/g and mbps/kbps suffixes)
        case "$GLOBAL_RATE"   in *bit) ;; *) GLOBAL_RATE=$(_norm_rate "$GLOBAL_RATE") ;; esac
        case "$PER_USER_RATE" in *bit) ;; *) PER_USER_RATE=$(_norm_rate "$PER_USER_RATE") ;; esac
        case "$UNAUTH_RATE"   in *bit) ;; *) UNAUTH_RATE=$(_norm_rate "$UNAUTH_RATE") ;; esac

        need_setup=0
        # Re-check which RJ45 port (if any) the vendor WAN has claimed — the
        # claimed port is never expected in the bridge (see hotspot_ifaces()).
        refresh_wan_claim
        for iface in $HOTSPOT_INTERFACES; do
            [ "$iface" = "$WAN_CLAIM_IF" ] && continue
            iface_in_bridge "$iface" || need_setup=1
        done
        # Reverse check: an interface still enslaved in HOTSPOT_BR that was
        # removed from HOTSPOT_INTERFACES (unbound). The loop above only
        # ever catches interfaces missing FROM the bridge, so a pure removal
        # would otherwise never trigger setup_network at all.
        for ifpath in /sys/class/net/"$HOTSPOT_BR"/brif/*; do
            [ -e "$ifpath" ] || continue
            bm=${ifpath##*/}
            [ -n "$WAN_CLAIM_IF" ] && [ "$bm" = "$WAN_CLAIM_IF" ] && continue
            case " $HOTSPOT_INTERFACES " in
                *" $bm "*) ;;
                *) need_setup=1 ;;
            esac
        done
        [ "$need_setup" = "1" ] && setup_network

        # The vendor's firewall is rebuilt as a whole, so one rule tells it; every round, because without it nobody pays and data sessions,
        # whose counters are in that chain, are paused after 10 s. The rule that leads INTO the chain is what counts: the vendor's WAN restart
        # empties FORWARD and PREROUTING (iptables -F), the hotspot's chains stay, and everybody was online without paying.
        if ! iptables -C FORWARD -i $HOTSPOT_BR -j HOTSPOT_FWD 2>/dev/null || { [ "$_slow" = "1" ] && ! iptables -t nat -C PREROUTING -i $HOTSPOT_BR -j HOTSPOT 2>/dev/null; }; then
            setup_firewall
            restore_fw_sessions
            setup_whitelist
        fi
        # Under the lock: the Whitelist page changes the file and the rules under it too.
        if [ "$_slow" = "1" ] && whitelist_short; then _lock; setup_whitelist; _unlock; fi
        if [ "$_slow" = "1" ] && sessions_short; then _lock; restore_missing_rules; _unlock; fi

        # Its own pid file tells whether the DHCP server runs, without a program; the list of processes is read when it says no, and once a minute.
        _dpid=""; { read -r _dpid < /tmp/hotspot_dhcp.pid; } 2>/dev/null
        if [ $((_round % 60)) -eq 1 ] || [ -z "$_dpid" ] || ! kill -0 "$_dpid" 2>/dev/null; then
            if ! $BB ps ww | $BB grep -v grep | $BB grep -q "hotspot_dhcp.conf"; then start_dhcp; fi
        fi
        if [ "$_slow" = "1" ] && ! tc qdisc show dev $QOS_WAN_INT 2>/dev/null | $BB grep -q "sfq\|htb"; then
            setup_qos
            restore_qos_sessions   # immediately re-add per-user classes so active
                                   # sessions aren't stuck in the unauth bucket
        fi

        # Runtime self-heal: if users.txt was ever found empty/missing (e.g.
        # a lock race let two writers stomp its .tmp file), restore it from
        # the last good generation immediately instead of leaving every
        # paused/active entry lost until the box is next rebooted (the boot
        # sequence above only ever runs this once, at startup). Safe to call
        # every ~1s loop tick: _restore_from_backup's very first check is
        # `[ -s "$live" ] && return 0`, so this is a no-op on the healthy path.
        # The conditions of both are looked at here first: without the lock, whose three programs would start every second.
        _rst=0
        [ ! -s "$USERS_FILE" ] && { [ -s "$USERS_BACKUP_A" ] || [ -s "$USERS_BACKUP_B" ]; } \
            && [ ! -e /lmepisowifi/hotspot_data/.users_empty ] && [ ! -e /tmp/hotspot_users_empty_expected ] && _rst=1
        [ "$DATA_LIB_OK" = "1" ] && [ ! -s "$DATA_FILE" ] && { [ -f "$DATA_BACKUP_A" ] || [ -f "$DATA_BACKUP_B" ]; } && [ ! -e "$DATA_EMPTY_MARK" ] && _rst=1
        if [ "$_rst" = "1" ]; then
            _lock
            restore_users_file_from_backup
            restore_data_file_from_backup      # same idea for data_balances.txt
            _unlock
        fi

        # Data-based rates (spec 3.4 watchdog duties): keep the metering loop alive and honest. Before the expiry sweep, whose auto-switch
        # hook needs a running meter. Builtins only; nothing happens when data is not in use (A-12).
        data_watchdog_duties
        qos_autorate_ensure

        # Has a session run out? Read first, without the lock and without a program; the file is rewritten only when there is something to change
        # (or a row lacks a field, which the rewrite puts right).
        read -r NOW _upx < /proc/uptime; NOW=${NOW%%.*}
        _sweep=0
        if [ -s "$SESSION_FILE" ]; then
            while read -r mac expiry total || [ -n "$mac" ]; do      # || : a last line without its newline
                if [ -z "$total" ] || [ "$NOW" -gt "$expiry" ] 2>/dev/null; then _sweep=1; break; fi
            done < "$SESSION_FILE"
        fi
        if [ "$_sweep" = "1" ]; then
            _SES_TMP="${SESSION_FILE}.tmp"
            _expired_this_tick=0

            _lock
            > "$_SES_TMP"      # under the lock: login.sh and the coin scripts use the same file, and emptying it while one of them writes lost every session
            while read -r mac expiry total || [ -n "$mac" ]; do
                if [ -n "$mac" ] && [ -n "$expiry" ]; then
                    if [ "$NOW" -gt "$expiry" ]; then
                        # Auto-switch time -> data (spec 3.4 step 3): before anything of this client is removed. On a switch the row is simply
                        # left out of the rewritten SESSION_FILE; the rules and the class stay and no alert is sent.
                        if [ "$DATA_LIB_OK" = "1" ] && [ "${AUTO_SWITCH:-0}" = "1" ] && data_autoswitch_from_time "$mac"; then
                            continue
                        fi
                        iptables -t nat -D HOTSPOT -m mac --mac-source "$mac" -j RETURN 2>/dev/null
                        iptables -t filter -D HOTSPOT_FWD -m mac --mac-source "$mac" -j ACCEPT 2>/dev/null
                        $BB grep -v "^$mac " "$ACTIVITY_FILE" > /tmp/activity_exp.tmp 2>/dev/null
                        $BB mv /tmp/activity_exp.tmp "$ACTIVITY_FILE" 2>/dev/null
                        del_user_qos "$mac"
                        _expired_this_tick=1
                        
                        _users_file_replace_excl "$mac"
                        rv_clear "$mac"
                        
                        # See pause_session()'s identical comment: re-source
                        # so this long-running watchdog picks up template
                        # edits made via the www2 UI after it started.
                        [ -f /lmepisowifi/hotspot/notify_templates.sh ] && . /lmepisowifi/hotspot/notify_templates.sh
                        _exp_active=$($BB grep -c '.' "$SESSION_FILE" 2>/dev/null)
                        [ -n "$_exp_active" ] || _exp_active=0
                        _data_row_count; _exp_active=$(( _exp_active + _DRC ))
                        _exp_msg=$(tpl_render "$TPL_SESSION_EXPIRED" \
                            mac "$mac" \
                            activeusrcount "$_exp_active")
                        ( /lmepisowifi/hotspot/notify.sh "$_exp_msg" "" session_expired >/dev/null 2>&1 </dev/null & )
                    else
                        [ -z "$total" ] && total=$(( expiry - NOW ))
                        echo "$mac $expiry $total" >> "$_SES_TMP"
                    fi
                fi
            done < "$SESSION_FILE"
            $BB mv "$_SES_TMP" "$SESSION_FILE"
            _unlock

            # One or more sessions just expired (fewer users online now) —
            # re-spread the equal share across whoever's left. No-op unless
            # Equal Bandwidth Sharing is enabled.
            [ "$_expired_this_tick" = "1" ] && qos_rebalance_equal_share
        fi

        # Every 5 s is enough for a limit of minutes; a limit below one minute is still checked every round.
        read -r NOW _upx < /proc/uptime; NOW=${NOW%%.*}
        if [ $((NOW - LAST_ACTIVITY)) -ge 5 ] || [ "${INACTIVITY_TIMEOUT:-300}" -lt 60 ] 2>/dev/null; then
            LAST_ACTIVITY=$NOW
            check_inactivity
            read -r NOW _upx < /proc/uptime; NOW=${NOW%%.*}
        fi
        if [ $((NOW - LAST_SNAPSHOT)) -ge 300 ]; then
            _lock
            sync_to_persistent_db
            # See ratevalidity.sh: RV_LIVE_FILE is tmpfs with no reboot
            # survival of its own, unlike SESSION_FILE just above. This
            # gives every currently-live expiring bucket a persistent
            # shadow copy on the same cadence, so a reboot mid-active-
            # session forfeits the same way a paused reboot already does,
            # instead of silently losing the validity constraint outright.
            rv_snapshot_live "$NOW"
            # Data balances: fold every running session's REMAIN into data_balances.txt (spec 3.8). With no running row this writes nothing.
            DATA_FLUSH_WROTE=0
            if [ "$DATA_LIB_OK" = "1" ]; then
                DATA_LOCK_POLLS=50
                data_flush_all
                DATA_LOCK_POLLS=""
            fi
            busybox sync 2>/dev/null
            backup_users_file
            backup_income_file
            [ "$DATA_FLUSH_WROTE" = "1" ] && backup_data_file     # only when the flush changed the file
            # The log of the coin requests is in memory and every poll adds to it
            _cl=""; [ -f /tmp/coinsh.log ] && _cl=$($BB wc -c < /tmp/coinsh.log 2>/dev/null)
            [ "${_cl:-0}" -gt 262144 ] 2>/dev/null && $BB tail -n 800 /tmp/coinsh.log > /tmp/coinsh.log.tmp 2>/dev/null && $BB mv /tmp/coinsh.log.tmp /tmp/coinsh.log
            busybox sync 2>/dev/null
            _unlock
            LAST_SNAPSHOT=$NOW
        fi

        if [ $((NOW - LAST_QOS_SYNC)) -ge 30 ]; then
            _lock
            restore_qos_sessions
            _unlock
            LAST_QOS_SYNC=$NOW
        fi

        # A NodeMCU may still have an old portal address (gateway or port changed): in the background, it waits for answers.
        if [ $((NOW - LAST_NM_PORTAL)) -ge 10 ] && { [ -f "$NODEMCU_PORTAL_FLAG" ] || [ -f "${NODEMCU_PORTAL_FLAG%.flag}.todo" ]; }; then
            LAST_NM_PORTAL=$NOW
            ( sh /lmepisowifi/hotspot/nodemcu_portal.sh run >/dev/null 2>&1 </dev/null & )
        fi

        # Every 60s, keep the NTP client alive and poke income.sh so the
        # daily/monthly/yearly buckets roll over (and rollover reports fire)
        # at the period boundary even with no coin activity. income.sh only
        # writes flash when something changes, and only resets once NTP has
        # genuinely synced the clock.
        if [ $((NOW - LAST_INCOME)) -ge 60 ]; then
            start_ntp
            /lmepisowifi/hotspot/income.sh get >/dev/null 2>&1
            # Drain queued notifications now that we have a periodic internet check
            ( /lmepisowifi/hotspot/notify.sh --drain >/dev/null 2>&1 </dev/null & )
            LAST_INCOME=$NOW
        fi

        # Internet connectivity check — cheap flag file for coin.sh/login.sh to
        # gate coin insertion / voucher redemption on (COIN_REQUIRE_INTERNET /
        # VOUCHER_REQUIRE_INTERNET) without either of those synchronous,
        # customer-facing CGI requests having to block on a live ping itself.
        # ~15s cadence: fast enough that the "no internet" state clears soon
        # after the WAN comes back, but not so frequent it floods pings.
        # Same two-target fallback as notify.sh's _internet_up().
        if [ $((NOW - LAST_INETCHECK)) -ge 15 ]; then
            # In the background: without internet the two pings take 6 s, and everything in this loop waited for them.
            ( (
                if $BB ping -c 1 -W 3 8.8.8.8 || $BB ping -c 1 -W 3 1.1.1.1; then
                    touch "${INTERNET_UP_FILE:-/tmp/internet_up}"
                else
                    rm -f "${INTERNET_UP_FILE:-/tmp/internet_up}"
                fi
            ) >/dev/null 2>&1 </dev/null & )
            LAST_INETCHECK=$NOW
        fi

        # Port 80 watchdog — only relevant while PORTAL_PORT="80". Throttled
        # like the other periodic maintenance above since it's a safety net
        # (the real-time triggers are the explicit calls at hotspot startup
        # and on a live portal-port change); boa respawning mid-session is
        # an edge case, not something that needs sub-second reaction time.
        if [ "$PORTAL_PORT" = "80" ] && [ $((NOW - LAST_PORT80_SCAN)) -ge 10 ]; then
            ensure_port80_clear
            LAST_PORT80_SCAN=$NOW
        fi

        # Default route watchdog: if something steals the default route from
        # the hotspot's upstream, restore it so hotspot clients keep internet
        # access. A vendor WAN profile (nas0_N / pppN from ATM_VC_TBL) that
        # carries the default route IS the upstream when nothing is repurposed
        # as WAN — in that case the route is left alone instead of being
        # forced back onto br0.
        _ww_gw=""
        if [ "$_slow" != "1" ]; then
            :
        elif _ww=$(resolve_wan_int); [ "$_ww" != "$WAN_INT_DEFAULT" ]; then
            # Repurpose mode: use the gateway learned by udhcpc
            _ww_gw_f="/tmp/repurpose_gw_${_ww}"
            [ -f "$_ww_gw_f" ] && _ww_gw=$($BB tr -d '\r\n' < "$_ww_gw_f" 2>/dev/null)
        elif [ -z "$(wanprofile_default_iface)" ]; then
            # No repurposed WAN and no WAN profile owning the default route:
            # br0's upstream router is the fallback gateway.
            _ww_gw="$(resolve_br0_gateway)"
        fi
        if [ -n "$_ww_gw" ]; then
            _cur_def=$(ip route show default 2>/dev/null | head -1)
            case "$_cur_def" in
                *"dev $_ww"*) ;; # correct interface — leave it alone
                *)
                    ip route del default 2>/dev/null
                    ip route add default via "$_ww_gw" dev "$_ww" 2>/dev/null
                    ;;
            esac
        fi

        $BB sleep 1
    done
) &
echo $! > /tmp/hotspot_watchdog.pid
# Data-based rates: the metering loop, a second background subshell (spec 3.4). Started only when data is in use; the watchdog starts it later if a
# data rate is configured or a data session begins while it is not running.
if [ "$DATA_LIB_OK" = "1" ] && _data_in_use; then
    data_meter_start
fi
rm -f $STARTING/pid; rmdir $STARTING 2>/dev/null
# Stop was pressed while this was starting: it found nothing to stop.
if _stopped_meanwhile "$1"; then cleanup_old_hotspot; rm -f /tmp/hotspot_watchdog.pid; fi
fi # end LMEHSPT_LIB_ONLY guard — nothing below this line runs in --lib moded
