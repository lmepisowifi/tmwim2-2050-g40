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

# telegram.cgi - TMWI > Telegram: Telegram / Discord alerts, the Telegram router bot and their texts. Part of the base, so the page
# works with the Hotspot module uninstalled. The settings stay where they always were (hotspot_data/, kept on uninstall and update).

SESSION_TIMEOUT=600

# ---------------------------------------------------------------
# Auth gate — same pattern as lme.cgi
# ---------------------------------------------------------------
BROWSER_SESSION=$(echo "$HTTP_COOKIE" | busybox sed -n 's/.*session=\([^;]*\).*/\1/p' | busybox tr -d '\r\n')
# Sanitize: session IDs are sha256 hex. Strip anything else to block
# path traversal (e.g. Cookie: session=../../config/foo) into rm/mv/cat.
BROWSER_SESSION=$(echo "$BROWSER_SESSION" | busybox tr -cd 'a-fA-F0-9')
SESSION_FILE="/tmp/sessions/$BROWSER_SESSION"

if [ -z "$BROWSER_SESSION" ] || [ ! -f "$SESSION_FILE" ]; then
    printf "Status: 302 Found\r\n"
    printf "Location: /login.html\r\n\r\n"
    exit 0
fi

LAST=$(cat "$SESSION_FILE" 2>/dev/null | busybox tr -d '\r\n')
NOW=$(date +%s)
[ -z "$LAST" ] && LAST=$NOW

[ "${LAST:-0}" -lt 1000000000 ] 2>/dev/null && [ -f /lmepisowifi/www2/sh/session_clock.sh ] && . /lmepisowifi/www2/sh/session_clock.sh
if [ $((NOW - LAST)) -gt $SESSION_TIMEOUT ]; then
    rm -f "$SESSION_FILE"
    printf "Status: 302 Found\r\n"
    printf "Location: /login.html\r\n\r\n"
    exit 0
fi

_SESS_TMP=$(mktemp /tmp/sessions/.tmp.XXXXXX)
echo "$NOW" > "$_SESS_TMP"
busybox mv "$_SESS_TMP" "$SESSION_FILE"
[ -f /lmepisowifi/www2/sh/syslog.sh ] && . /lmepisowifi/www2/sh/syslog.sh && log_request

# Clamp body size once for every action below: reject non-numeric and cap
# to 64KB so a malicious Content-Length can't force an oversized read (DoS).
case "${CONTENT_LENGTH:-0}" in *[!0-9]*|"") CONTENT_LENGTH=0 ;; esac
[ "$CONTENT_LENGTH" -gt 65536 ] && CONTENT_LENGTH=65536
BB="busybox"
HDATA="/lmepisowifi/hotspot_data"

ok_json()  { printf "Status: 200 OK\r\nContent-Type: application/json\r\n\r\n%s" "$1"; exit 0; }
err_json() { printf "Status: 200 OK\r\nContent-Type: application/json\r\n\r\n{\"ok\":false,\"error\":\"%s\"}" "$1"; exit 0; }
esc_json() { printf '%s' "$1" | $BB tr '\001-\037\177' ' ' | $BB sed 's/\\/\\\\/g; s/"/\\"/g'; }

# Refuses what would break out of an env file that a root shell sources later (same rule as hotspot.cgi).
env_val_safe() {
    case "$1" in *'"'*|*'$'*|*'`'*|*'\'*|*'|'*) return 1 ;; esac
    # Map control chars to '#' and compare: any difference = a control char was
    # present. (Deleting them and testing for empty would be defeated by
    # $(...) stripping a trailing newline.)
    [ "$(printf '%s' "$1" | $BB tr '\000-\037\177' '#')" = "$1" ]
}

urldecode() {
    $BB awk '
    BEGIN {
        for (i = 0; i <= 255; i++) hx[sprintf("%02x", i)] = sprintf("%c", i)
        for (i = 0; i <= 255; i++) hx[sprintf("%02X", i)] = sprintf("%c", i)
    }
    {
        s = $0
        gsub(/\+/, " ", s)
        n = split(s, a, "%")
        out = a[1]
        for (i = 2; i <= n; i++) {
            h = substr(a[i], 1, 2)
            if (length(a[i]) >= 2 && (h in hx)) {
                out = out hx[h] substr(a[i], 3)
            } else {
                out = out "%" a[i]
            }
        }
        print out
    }'
}

# Is the interactive Telegram router bot (notify.sh --bot) running?
bot_running() {
    [ -s /tmp/telegram_bot.pid ] || return 1
    local pid; pid=$(cat /tmp/telegram_bot.pid)
    $BB kill -0 "$pid" 2>/dev/null
}
# The bot reads its settings only when it starts. $1 = the file as it was before the save, $2 = the file now: when they differ and the bot
# runs, it is restarted. Prints true or false for the answer.
bot_reload() {
    local _ch=true
    $BB cmp -s "$1" "$2" 2>/dev/null && _ch=false
    rm -f "$1"
    [ "$_ch" = true ] && bot_running && [ -f /lmepisowifi/www2/sh/notify.sh ] || { printf false; return; }
    ( sh /lmepisowifi/www2/sh/notify.sh --bot-restart >/dev/null 2>&1 </dev/null & )
    printf true
}
_bot_before() { ( umask 077; $BB cat "$1" > /tmp/tgbot_before.$$ ) 2>/dev/null; }   # holds the bot token
hotspot_here() { if [ -f /lmepisowifi/lmehspt.sh ] && [ -d /lmepisowifi/hotspot ]; then printf true; else printf false; fi; }

QS="$QUERY_STRING"

cur_get() {
    _cg=""
    [ -f "$HDATA/portal_currency" ] && _cg=$($BB head -n1 "$HDATA/portal_currency" 2>/dev/null | $BB tr -d '\001-\037')
    [ -n "$_cg" ] || _cg="₱"
    printf '%s' "$_cg"
}
if echo "$QS" | $BB grep -q "action=currency_get"; then
    ok_json "{\"ok\":true,\"currency\":\"$(esc_json "$(cur_get)")\"}"
fi

# ================================================================
# GET ?action=notify_get   -> current Telegram/Discord alert config
# ================================================================
if echo "$QS" | $BB grep -q "action=notify_get"; then
    NF="$HDATA/notify.env"
    NOTIFY_ENABLED=0
    TG_BOT_TOKEN=""; TG_CHAT_ID=""; DISCORD_WEBHOOK=""
    NOTIFY_TG_ENABLED=""; NOTIFY_DISCORD_ENABLED=""
    # Per-event flags default to enabled (unset -> "1") so existing configs
    # keep every alert firing until the admin explicitly mutes one.
    NOTIFY_EVT_NEW_SALE=1; NOTIFY_EVT_COINS_INSERTED=1; NOTIFY_EVT_ANTI_TROLL=1
    NOTIFY_EVT_SESSION_EXPIRED=1; NOTIFY_EVT_SESSION_PAUSED=1; NOTIFY_EVT_SESSION_RESUMED=1
    NOTIFY_EVT_VOUCHER_REDEEMED=1; NOTIFY_EVT_DAILY_REPORT=1
    NOTIFY_EVT_MONTHLY_REPORT=1; NOTIFY_EVT_YEARLY_REPORT=1; NOTIFY_EVT_COIN_ERRORS=1
    NOTIFY_DEDUP_WINDOW=30
    [ -f "$NF" ] && . "$NF" 2>/dev/null
    EN_STR="false"; [ "${NOTIFY_ENABLED:-0}" = "1" ] && EN_STR="true"
    # A provider is "enabled" (and, per notify.sh, actually fires) when its
    # own flag is explicitly set, OR — if it was never explicitly set —
    # when its required fields are already filled in. Telegram and Discord
    # are independent: both can report true and both will send together.
    case "${NOTIFY_TG_ENABLED:-}" in
        0) TG_EN="false" ;;
        1) TG_EN="true" ;;
        *) if [ -n "$TG_BOT_TOKEN" ] && [ -n "$TG_CHAT_ID" ]; then TG_EN="true"; else TG_EN="false"; fi ;;
    esac
    case "${NOTIFY_DISCORD_ENABLED:-}" in
        0) DC_EN="false" ;;
        1) DC_EN="true" ;;
        *) if [ -n "$DISCORD_WEBHOOK" ]; then DC_EN="true"; else DC_EN="false"; fi ;;
    esac
    case "${NOTIFY_DEDUP_WINDOW:-30}" in ''|*[!0-9]*) DDW=30 ;; *) DDW="$NOTIFY_DEDUP_WINDOW" ;; esac
    # Emit each event flag as a JSON boolean ("1" -> true, anything else -> false)
    _evb() { [ "${1:-1}" = "1" ] && printf 'true' || printf 'false'; }
    ok_json "{\"hotspot\":$(hotspot_here),\"enabled\":$EN_STR,\"tg_enabled\":$TG_EN,\"discord_enabled\":$DC_EN,\"tg_bot_token\":\"$(esc_json "$TG_BOT_TOKEN")\",\"tg_chat_id\":\"$(esc_json "$TG_CHAT_ID")\",\"discord_webhook\":\"$(esc_json "$DISCORD_WEBHOOK")\",\"dedup_window\":$DDW,\"events\":{\
\"new_sale\":$(_evb "$NOTIFY_EVT_NEW_SALE"),\
\"coins_inserted\":$(_evb "$NOTIFY_EVT_COINS_INSERTED"),\
\"anti_troll\":$(_evb "$NOTIFY_EVT_ANTI_TROLL"),\
\"session_expired\":$(_evb "$NOTIFY_EVT_SESSION_EXPIRED"),\
\"session_paused\":$(_evb "$NOTIFY_EVT_SESSION_PAUSED"),\
\"session_resumed\":$(_evb "$NOTIFY_EVT_SESSION_RESUMED"),\
\"voucher_redeemed\":$(_evb "$NOTIFY_EVT_VOUCHER_REDEEMED"),\
\"daily_report\":$(_evb "$NOTIFY_EVT_DAILY_REPORT"),\
\"monthly_report\":$(_evb "$NOTIFY_EVT_MONTHLY_REPORT"),\
\"yearly_report\":$(_evb "$NOTIFY_EVT_YEARLY_REPORT"),\
\"coin_errors\":$(_evb "$NOTIFY_EVT_COIN_ERRORS")}}"
fi

# ================================================================
# POST ?action=notify_set   (form-encoded) -> save alert config
# ================================================================
if echo "$QS" | $BB grep -q "action=notify_set"; then
    read -n "$CONTENT_LENGTH" POST_DATA

    fget() {
        printf '%s' "$POST_DATA" \
            | $BB tr '&' '\n' \
            | $BB grep "^$1=" \
            | $BB sed 's/^[^=]*=//' \
            | urldecode \
            | head -1
    }
    # Strip chars that could break the sourced env file / inject commands.
    san() { printf '%s' "$1" | $BB tr -d '\r\n"\\$\140'; }

    EN=$(fget enabled)
    TGEN=$(fget tg_enabled); DCEN=$(fget discord_enabled)
    TGT=$(san "$(fget tg_bot_token)")
    TGC=$(san "$(fget tg_chat_id)")
    DWH=$(san "$(fget discord_webhook)")

    case "$EN"   in 1|true|on|yes) EN=1 ;; *) EN=0 ;; esac
    # Explicit per-provider switches - always written as a definite 1/0 from
    # here on (never left blank/"auto"), since the admin panel always sends
    # both fields. A pre-dual-provider notify.env with neither key set yet
    # stays in "auto" mode (see notify.sh/notify_get) only until the first
    # Save through this action.
    case "$TGEN" in 1|true|on|yes) TGEN=1 ;; *) TGEN=0 ;; esac
    case "$DCEN" in 1|true|on|yes) DCEN=1 ;; *) DCEN=0 ;; esac

    # Anti-spam cooldown window (seconds). Non-numeric -> default 30;
    # clamp to a sane 0..3600 so a typo can't wedge notifications for hours.
    DDW=$(fget dedup_window | $BB tr -cd '0-9')
    [ -z "$DDW" ] && DDW=30
    [ "$DDW" -gt 3600 ] 2>/dev/null && DDW=3600

    # Per-event mute flags. A missing field defaults to enabled ("1") so a
    # form that doesn't send them (older UI) never accidentally mutes events.
    evt_flag() { case "$(fget "$1")" in 0|false|off|no) printf 0 ;; *) printf 1 ;; esac; }
    EVT_NEW_SALE=$(evt_flag evt_new_sale)
    EVT_COINS_INSERTED=$(evt_flag evt_coins_inserted)
    EVT_ANTI_TROLL=$(evt_flag evt_anti_troll)
    EVT_SESSION_EXPIRED=$(evt_flag evt_session_expired)
    EVT_SESSION_PAUSED=$(evt_flag evt_session_paused)
    EVT_SESSION_RESUMED=$(evt_flag evt_session_resumed)
    EVT_VOUCHER_REDEEMED=$(evt_flag evt_voucher_redeemed)
    EVT_DAILY_REPORT=$(evt_flag evt_daily_report)
    EVT_MONTHLY_REPORT=$(evt_flag evt_monthly_report)
    EVT_YEARLY_REPORT=$(evt_flag evt_yearly_report)
    EVT_COIN_ERRORS=$(evt_flag evt_coin_errors)

    mkdir -p "$HDATA"
    {
        echo "NOTIFY_ENABLED=\"$EN\""
        echo "NOTIFY_TG_ENABLED=\"$TGEN\""
        echo "NOTIFY_DISCORD_ENABLED=\"$DCEN\""
        echo "TG_BOT_TOKEN=\"$TGT\""
        echo "TG_CHAT_ID=\"$TGC\""
        echo "DISCORD_WEBHOOK=\"$DWH\""
        echo "NOTIFY_DEDUP_WINDOW=\"$DDW\""
        echo "NOTIFY_EVT_NEW_SALE=\"$EVT_NEW_SALE\""
        echo "NOTIFY_EVT_COINS_INSERTED=\"$EVT_COINS_INSERTED\""
        echo "NOTIFY_EVT_ANTI_TROLL=\"$EVT_ANTI_TROLL\""
        echo "NOTIFY_EVT_SESSION_EXPIRED=\"$EVT_SESSION_EXPIRED\""
        echo "NOTIFY_EVT_SESSION_PAUSED=\"$EVT_SESSION_PAUSED\""
        echo "NOTIFY_EVT_SESSION_RESUMED=\"$EVT_SESSION_RESUMED\""
        echo "NOTIFY_EVT_VOUCHER_REDEEMED=\"$EVT_VOUCHER_REDEEMED\""
        echo "NOTIFY_EVT_DAILY_REPORT=\"$EVT_DAILY_REPORT\""
        echo "NOTIFY_EVT_MONTHLY_REPORT=\"$EVT_MONTHLY_REPORT\""
        echo "NOTIFY_EVT_YEARLY_REPORT=\"$EVT_YEARLY_REPORT\""
        echo "NOTIFY_EVT_COIN_ERRORS=\"$EVT_COIN_ERRORS\""
    } > "$HDATA/notify.env.tmp"
    # of this file the bot uses the token and the chat id
    ( umask 077
      $BB grep -E '^TG_(BOT_TOKEN|CHAT_ID)=' "$HDATA/notify.env" > /tmp/tgbot_before.$$
      $BB grep -E '^TG_(BOT_TOKEN|CHAT_ID)=' "$HDATA/notify.env.tmp" > /tmp/tgbot_now.$$ ) 2>/dev/null
    $BB mv "$HDATA/notify.env.tmp" "$HDATA/notify.env"
    BOT_RE=$(bot_reload /tmp/tgbot_before.$$ /tmp/tgbot_now.$$); rm -f /tmp/tgbot_now.$$
    ok_json "{\"ok\":true,\"bot_restarted\":$BOT_RE}"
fi

# ================================================================
# POST ?action=notify_test   -> send a test alert with saved config
# ================================================================
if echo "$QS" | $BB grep -q "action=notify_test"; then
    [ -f "$HDATA/notify.env" ] || err_json "not_configured"
    . /lmepisowifi/www2/sh/notify_templates.sh
    ( sh /lmepisowifi/www2/sh/notify.sh "$(tpl_render "$TPL_TEST_ALERT")" force >/dev/null 2>&1 </dev/null & )
    ok_json "{\"ok\":true}"
fi

# ================================================================
# GET ?action=notify_templates_get  -> current message templates
# (falls back to built-in defaults for anything not customized)
# ================================================================
if echo "$QS" | $BB grep -q "action=notify_templates_get"; then
    . /lmepisowifi/www2/sh/notify_templates.sh
    ok_json "{\"templates\":{\
\"new_sale\":\"$(esc_json "$TPL_NEW_SALE")\",\
\"coins_inserted\":\"$(esc_json "$TPL_COINS_INSERTED")\",\
\"anti_troll\":\"$(esc_json "$TPL_ANTI_TROLL")\",\
\"voucher_anti_troll\":\"$(esc_json "$TPL_VOUCHER_ANTI_TROLL")\",\
\"session_expired\":\"$(esc_json "$TPL_SESSION_EXPIRED")\",\
\"session_paused\":\"$(esc_json "$TPL_SESSION_PAUSED")\",\
\"session_resumed\":\"$(esc_json "$TPL_SESSION_RESUMED")\",\
\"voucher_redeemed\":\"$(esc_json "$TPL_VOUCHER_REDEEMED")\",\
\"data_new_sale\":\"$(esc_json "$TPL_DATA_NEW_SALE")\",\
\"data_session_expired\":\"$(esc_json "$TPL_DATA_SESSION_EXPIRED")\",\
\"data_session_paused\":\"$(esc_json "$TPL_DATA_SESSION_PAUSED")\",\
\"data_session_resumed\":\"$(esc_json "$TPL_DATA_SESSION_RESUMED")\",\
\"data_voucher_redeemed\":\"$(esc_json "$TPL_DATA_VOUCHER_REDEEMED")\",\
\"daily_report\":\"$(esc_json "$TPL_DAILY_REPORT")\",\
\"monthly_report\":\"$(esc_json "$TPL_MONTHLY_REPORT")\",\
\"yearly_report\":\"$(esc_json "$TPL_YEARLY_REPORT")\",\
\"test_alert\":\"$(esc_json "$TPL_TEST_ALERT")\"\
}}"
fi

# ================================================================
# POST ?action=notify_templates_set  (form-encoded) -> save customized
# message templates. Any field left blank reverts that event to its
# built-in default (handled by notify_templates.sh at render time).
# ================================================================
if echo "$QS" | $BB grep -q "action=notify_templates_set"; then
    read -n "$CONTENT_LENGTH" POST_DATA

    fget() {
        printf '%s' "$POST_DATA" \
            | $BB tr '&' '\n' \
            | $BB grep "^$1=" \
            | $BB sed 's/^[^=]*=//' \
            | urldecode \
            | head -1
    }
    # Strip CR/LF, quotes, backslashes, $ and backticks so the saved value
    # can't break out of the sourced env file or inject shell commands.
    # Templates still support multi-line layout via the %0A token.
    san() { printf '%s' "$1" | $BB tr -d '\r\n"\\$\140'; }

    mkdir -p "$HDATA"
    {
        echo "TPL_NEW_SALE=\"$(san "$(fget new_sale)")\""
        echo "TPL_COINS_INSERTED=\"$(san "$(fget coins_inserted)")\""
        echo "TPL_ANTI_TROLL=\"$(san "$(fget anti_troll)")\""
        # A page from before this field existed does not send it: keep what is there.
        if printf '&%s' "$POST_DATA" | $BB grep -q '&voucher_anti_troll='; then
            echo "TPL_VOUCHER_ANTI_TROLL=\"$(san "$(fget voucher_anti_troll)")\""
        else
            $BB grep '^TPL_VOUCHER_ANTI_TROLL=' "$HDATA/notify_templates.env" 2>/dev/null | $BB tail -n 1
        fi
        echo "TPL_SESSION_EXPIRED=\"$(san "$(fget session_expired)")\""
        echo "TPL_SESSION_PAUSED=\"$(san "$(fget session_paused)")\""
        echo "TPL_SESSION_RESUMED=\"$(san "$(fget session_resumed)")\""
        echo "TPL_VOUCHER_REDEEMED=\"$(san "$(fget voucher_redeemed)")\""
        echo "TPL_DATA_NEW_SALE=\"$(san "$(fget data_new_sale)")\""
        echo "TPL_DATA_SESSION_EXPIRED=\"$(san "$(fget data_session_expired)")\""
        echo "TPL_DATA_SESSION_PAUSED=\"$(san "$(fget data_session_paused)")\""
        echo "TPL_DATA_SESSION_RESUMED=\"$(san "$(fget data_session_resumed)")\""
        echo "TPL_DATA_VOUCHER_REDEEMED=\"$(san "$(fget data_voucher_redeemed)")\""
        echo "TPL_DAILY_REPORT=\"$(san "$(fget daily_report)")\""
        echo "TPL_MONTHLY_REPORT=\"$(san "$(fget monthly_report)")\""
        echo "TPL_YEARLY_REPORT=\"$(san "$(fget yearly_report)")\""
        echo "TPL_TEST_ALERT=\"$(san "$(fget test_alert)")\""
    } > "$HDATA/notify_templates.env.tmp"
    $BB mv "$HDATA/notify_templates.env.tmp" "$HDATA/notify_templates.env"
    ok_json "{\"ok\":true}"
fi

# ================================================================
# POST ?action=notify_templates_reset  -> restore all templates to
# their built-in defaults (deletes the override file)
# ================================================================
if echo "$QS" | $BB grep -q "action=notify_templates_reset"; then
    rm -f "$HDATA/notify_templates.env"
    ok_json "{\"ok\":true}"
fi

# ================================================================
# GET ?action=bot_templates_get  -> current router-bot command-response
# templates (falls back to built-in defaults for anything not customized).
# Separate file/action from notify_templates_* above -- saving the "Bot
# Command Responses" card can never clobber the "Message Templates" card
# or vice versa.
# ================================================================
if echo "$QS" | $BB grep -q "action=bot_templates_get"; then
    . /lmepisowifi/www2/sh/notify_templates.sh
    ok_json "{\"templates\":{\
\"cmd_status\":\"$(esc_json "$TPL_CMD_STATUS")\",\
\"cmd_reboot\":\"$(esc_json "$TPL_CMD_REBOOT")\",\
\"cmd_hotspotstats_notinstalled\":\"$(esc_json "$TPL_CMD_HOTSPOTSTATS_NOTINSTALLED")\",\
\"cmd_hotspotstats\":\"$(esc_json "$TPL_CMD_HOTSPOTSTATS")\",\
\"cmd_activeusers_empty\":\"$(esc_json "$TPL_CMD_ACTIVEUSERS_EMPTY")\",\
\"cmd_users_empty\":\"$(esc_json "$TPL_CMD_USERS_EMPTY")\",\
\"cmd_kick_usage\":\"$(esc_json "$TPL_CMD_KICK_USAGE")\",\
\"cmd_kick_ok\":\"$(esc_json "$TPL_CMD_KICK_OK")\",\
\"cmd_kick_none\":\"$(esc_json "$TPL_CMD_KICK_NONE")\",\
\"cmd_addtime_usage\":\"$(esc_json "$TPL_CMD_ADDTIME_USAGE")\",\
\"cmd_addtime_created\":\"$(esc_json "$TPL_CMD_ADDTIME_CREATED")\",\
\"cmd_addtime_ok\":\"$(esc_json "$TPL_CMD_ADDTIME_OK")\",\
\"cmd_removetime_usage\":\"$(esc_json "$TPL_CMD_REMOVETIME_USAGE")\",\
\"cmd_removetime_none\":\"$(esc_json "$TPL_CMD_REMOVETIME_NONE")\",\
\"cmd_removetime_ok\":\"$(esc_json "$TPL_CMD_REMOVETIME_OK")\",\
\"cmd_badmac\":\"$(esc_json "$TPL_CMD_BADMAC")\",\
\"cmd_badminutes\":\"$(esc_json "$TPL_CMD_BADMINUTES")\",\
\"cmd_unknown\":\"$(esc_json "$TPL_CMD_UNKNOWN")\",\
\"cmd_unauthorized\":\"$(esc_json "$TPL_CMD_UNAUTHORIZED")\"\
}}"
fi

# ================================================================
# POST ?action=bot_templates_set  (form-encoded) -> save customized
# router-bot command responses. Any field left blank reverts that
# response to its built-in default (handled by notify_templates.sh at
# render time). Takes effect the next time the bot is (re)started --
# same as any other telegram_bot.env-adjacent change.
# ================================================================
if echo "$QS" | $BB grep -q "action=bot_templates_set"; then
    read -n "$CONTENT_LENGTH" POST_DATA

    fget() {
        printf '%s' "$POST_DATA" \
            | $BB tr '&' '\n' \
            | $BB grep "^$1=" \
            | $BB sed 's/^[^=]*=//' \
            | urldecode \
            | head -1
    }
    # Same sanitizer as notify_templates_set -- strips CR/LF, quotes,
    # backslashes, $ and backticks so a saved value can't break out of the
    # sourced env file or inject shell commands. Still supports multi-line
    # layout via the %0A token.
    san() { printf '%s' "$1" | $BB tr -d '\r\n"\\$\140'; }

    mkdir -p "$HDATA"
    {
        echo "TPL_CMD_STATUS=\"$(san "$(fget cmd_status)")\""
        echo "TPL_CMD_REBOOT=\"$(san "$(fget cmd_reboot)")\""
        echo "TPL_CMD_HOTSPOTSTATS_NOTINSTALLED=\"$(san "$(fget cmd_hotspotstats_notinstalled)")\""
        echo "TPL_CMD_HOTSPOTSTATS=\"$(san "$(fget cmd_hotspotstats)")\""
        echo "TPL_CMD_ACTIVEUSERS_EMPTY=\"$(san "$(fget cmd_activeusers_empty)")\""
        echo "TPL_CMD_USERS_EMPTY=\"$(san "$(fget cmd_users_empty)")\""
        echo "TPL_CMD_KICK_USAGE=\"$(san "$(fget cmd_kick_usage)")\""
        echo "TPL_CMD_KICK_OK=\"$(san "$(fget cmd_kick_ok)")\""
        echo "TPL_CMD_KICK_NONE=\"$(san "$(fget cmd_kick_none)")\""
        echo "TPL_CMD_ADDTIME_USAGE=\"$(san "$(fget cmd_addtime_usage)")\""
        echo "TPL_CMD_ADDTIME_CREATED=\"$(san "$(fget cmd_addtime_created)")\""
        echo "TPL_CMD_ADDTIME_OK=\"$(san "$(fget cmd_addtime_ok)")\""
        echo "TPL_CMD_REMOVETIME_USAGE=\"$(san "$(fget cmd_removetime_usage)")\""
        echo "TPL_CMD_REMOVETIME_NONE=\"$(san "$(fget cmd_removetime_none)")\""
        echo "TPL_CMD_REMOVETIME_OK=\"$(san "$(fget cmd_removetime_ok)")\""
        echo "TPL_CMD_BADMAC=\"$(san "$(fget cmd_badmac)")\""
        echo "TPL_CMD_BADMINUTES=\"$(san "$(fget cmd_badminutes)")\""
        echo "TPL_CMD_UNKNOWN=\"$(san "$(fget cmd_unknown)")\""
        echo "TPL_CMD_UNAUTHORIZED=\"$(san "$(fget cmd_unauthorized)")\""
    } > "$HDATA/bot_templates.env.tmp"
    _bot_before "$HDATA/bot_templates.env"
    $BB mv "$HDATA/bot_templates.env.tmp" "$HDATA/bot_templates.env"
    BOT_RE=$(bot_reload /tmp/tgbot_before.$$ "$HDATA/bot_templates.env")
    ok_json "{\"ok\":true,\"bot_restarted\":$BOT_RE}"
fi

# ================================================================
# POST ?action=bot_templates_reset  -> restore all router-bot command
# responses to their built-in defaults (deletes the override file)
# ================================================================
if echo "$QS" | $BB grep -q "action=bot_templates_reset"; then
    BOT_RE=false
    if [ -f "$HDATA/bot_templates.env" ]; then
        _bot_before "$HDATA/bot_templates.env"
        rm -f "$HDATA/bot_templates.env"
        BOT_RE=$(bot_reload /tmp/tgbot_before.$$ /dev/null)
    fi
    ok_json "{\"ok\":true,\"bot_restarted\":$BOT_RE}"
fi

# Where the router-bot code lives on this device: notify.sh
# (run as `notify.sh --bot`) rather than a standalone script — kept as
# one constant used by both actions below, update here if that changes.
TGBOT_SCRIPT="/lmepisowifi/www2/sh/notify.sh"
TGBOT_ENV="$HDATA/telegram_bot.env"
TGBOT_STARTUP="/lmepisowifi/www2/sh/startup.sh"

# Write / update a key in telegram_bot.env. Adds the key if absent,
# replaces it if present; creates the file if it doesn't exist yet (e.g.
# the bot has never been started, so notify.sh's own first-run heredoc
# hasn't fired). Same add-or-replace pattern as set_globals_var above,
# just pointed at $TGBOT_ENV.
set_tgbot_var() {
    local var="$1" val="$2"
    local esc
    env_val_safe "$val" || return 1
    mkdir -p "$HDATA" 2>/dev/null
    touch "$TGBOT_ENV" 2>/dev/null
    esc=$(printf '%s' "$val" | $BB sed 's/[\\/&]/\\&/g')
    if $BB grep -q "^${var}=" "$TGBOT_ENV" 2>/dev/null; then
        $BB sed -i "s|^${var}=.*|${var}=\"${esc}\"|" "$TGBOT_ENV"
    else
        printf '%s="%s"\n' "$var" "$val" >> "$TGBOT_ENV"
    fi
}

# Boot-marker plumbing for the router-bot switch, so it survives a
# reboot -- same BEGIN_X/END_X convention www2/sh/startup.sh already uses
# for Tailscale/WAN-repurpose/IP-ACL (see tailscale_ctl.sh's
# add_boot_marker/remove_boot_marker). ota.sh's merge_startup_markers()
# discovers any BEGIN_/END_ pair automatically, so this survives an OTA
# update too without needing to be registered anywhere else.
_tgbot_has_marker() {
    [ -f "$TGBOT_STARTUP" ] && $BB grep -q 'BEGIN_TELEGRAM_BOT' "$TGBOT_STARTUP"
}

_tgbot_set_marker() {
    [ -f "$TGBOT_STARTUP" ] || return 0
    $BB awk -v line="$1" '
        /BEGIN_TELEGRAM_BOT/ { print; if (line != "") print line; inblk = 1; next }
        /END_TELEGRAM_BOT/   { inblk = 0; print; next }
        inblk { next }
        { print }
    ' "$TGBOT_STARTUP" > "$TGBOT_STARTUP.tmp" 2>/dev/null && [ -s "$TGBOT_STARTUP.tmp" ] && $BB chmod 755 "$TGBOT_STARTUP.tmp" && { busybox sync 2>/dev/null; true; } && $BB mv "$TGBOT_STARTUP.tmp" "$TGBOT_STARTUP"
}

add_tgbot_boot_marker() {
    [ -f "$TGBOT_STARTUP" ] || return 0
    if _tgbot_has_marker; then
        _tgbot_set_marker '( sh /lmepisowifi/www2/sh/notify.sh --bot-autostart ) &'
    else
        printf '\n# --- BEGIN_TELEGRAM_BOT ---\n( sh /lmepisowifi/www2/sh/notify.sh --bot-autostart ) &\n# --- END_TELEGRAM_BOT ---\n' >> "$TGBOT_STARTUP"
    fi
}

remove_tgbot_boot_marker() {
    _tgbot_has_marker || return 0
    _tgbot_set_marker ''
}

# Pull the raw "name|description|handler" lines out of CMD_REGISTRY in
# the bot script itself (not hand-duplicated here), so this list can
# never drift from what the bot actually runs.
_tgbot_registry() {
    $BB sed -n '/^CMD_REGISTRY="/,/"[[:space:]]*$/p' "$TGBOT_SCRIPT" \
        | $BB sed '1s/^CMD_REGISTRY="//; $s/"[[:space:]]*$//'
}

# ================================================================
# GET ?action=telegram_cmds_get  -> router-bot command list + enabled
# state. A command's enabled state comes from telegram_bot.env's
# CMD_ENABLED_* flags -- unset/missing defaults to enabled, same
# convention as NOTIFY_EVT_* above, so a config predating a newly
# added command still runs it.
# ================================================================
if echo "$QS" | $BB grep -q "action=telegram_cmds_get"; then
    if [ ! -f "$TGBOT_SCRIPT" ]; then
        ok_json "{\"installed\":false,\"running\":false,\"commands\":[]}"
    fi

    [ -f "$TGBOT_ENV" ] && . "$TGBOT_ENV" 2>/dev/null

    _cmd_en() {
        local key flag
        key=$(echo "$1" | $BB tr 'a-z' 'A-Z' | $BB tr -cd 'A-Z0-9_')
        eval "flag=\"\${CMD_ENABLED_${key}:-1}\""
        [ "$flag" = "0" ] && printf 'false' || printf 'true'
    }

    # which commands need the Hotspot module: read from the bot script, like the list itself
    _HSC=$($BB sed -n 's/^HOTSPOT_CMDS="\(.*\)"$/\1/p' "$TGBOT_SCRIPT")
    OUT="" FIRST=1
    while IFS='|' read -r NAME DESC HANDLER; do
        [ -z "$NAME" ] && continue
        if [ "$FIRST" = "1" ]; then FIRST=0; else OUT="${OUT},"; fi
        _NH="false"; case " $_HSC " in *" $NAME "*) _NH="true" ;; esac
        OUT="${OUT}{\"name\":\"$(esc_json "$NAME")\",\"needs_hotspot\":$_NH,\"description\":\"$(esc_json "$DESC")\",\"enabled\":$(_cmd_en "$NAME")}"
    done <<EOF
$(_tgbot_registry)
EOF
    RUNNING="false"; bot_running && RUNNING="true"
    ok_json "{\"installed\":true,\"hotspot\":$(hotspot_here),\"running\":$RUNNING,\"commands\":[$OUT]}"
fi

# ================================================================
# POST ?action=telegram_bot_toggle   body: enabled=1|0
# Starts/stops the interactive Telegram command-router bot in the
# background (`notify.sh --bot`), tracked via /tmp/telegram_bot.pid —
# same pidfile pattern as hotspot_start/hotspot_stop above. Also persists
# the switch (BOT_AUTOSTART in telegram_bot.env) and adds/removes a boot
# marker in www2/sh/startup.sh that calls `notify.sh --bot-autostart` —
# same mechanism the Tailscale switch uses — so a device that reboots
# with the bot on comes back up with it running instead of needing a
# manual re-toggle.
# ================================================================
if echo "$QS" | $BB grep -q "action=telegram_bot_toggle"; then
    read -n "$CONTENT_LENGTH" POST_DATA
    VAL=$($BB echo "$POST_DATA" | $BB sed -n 's/.*enabled=\([^&]*\).*/\1/p')

    if [ "$VAL" = "1" ]; then
        [ -f "$TGBOT_SCRIPT" ] || err_json "bot_not_installed"
        set_tgbot_var "BOT_AUTOSTART" "1"
        add_tgbot_boot_marker
        if bot_running; then
            ok_json "{\"ok\":true,\"running\":true,\"msg\":\"already running\"}"
        fi
        sh "$TGBOT_SCRIPT" --bot </dev/null >/tmp/telegram_bot_start.log 2>&1 &
        echo $! > /tmp/telegram_bot.pid
        $BB sleep 1
        RUNNING="false"; bot_running && RUNNING="true"
        ok_json "{\"ok\":true,\"running\":$RUNNING}"
    elif [ "$VAL" = "0" ]; then
        set_tgbot_var "BOT_AUTOSTART" "0"
        remove_tgbot_boot_marker
        if [ -f /tmp/telegram_bot.pid ]; then
            kill -9 "$(cat /tmp/telegram_bot.pid)" 2>/dev/null
            rm -f /tmp/telegram_bot.pid
        fi
        ok_json "{\"ok\":true,\"running\":false}"
    else
        err_json "bad_value"
    fi
fi

# ================================================================
# POST ?action=telegram_cmds_set  (form-encoded) -> save which router-
# bot commands are enabled. Expects cmd_enabled_<name>=1|0 per command.
# Only ever writes CMD_ENABLED_* -- the BOT_TOKEN / ALLOWED_USER_IDS
# lines already in telegram_bot.env are read back and re-written
# unchanged, since this page doesn't manage bot credentials.
# ================================================================
if echo "$QS" | $BB grep -q "action=telegram_cmds_set"; then
    [ -f "$TGBOT_SCRIPT" ] || err_json "bot_not_installed"
    read -n "$CONTENT_LENGTH" POST_DATA

    fget() {
        printf '%s' "$POST_DATA" \
            | $BB tr '&' '\n' \
            | $BB grep "^$1=" \
            | $BB sed 's/^[^=]*=//' \
            | urldecode \
            | head -1
    }

    BOT_TOKEN=""; ALLOWED_USER_IDS=""; BOT_AUTOSTART="0"
    [ -f "$TGBOT_ENV" ] && . "$TGBOT_ENV" 2>/dev/null

    mkdir -p "$HDATA"
    {
        echo "BOT_TOKEN=\"$BOT_TOKEN\""
        echo "ALLOWED_USER_IDS=\"$ALLOWED_USER_IDS\""
        echo "BOT_AUTOSTART=\"$BOT_AUTOSTART\""
        while IFS='|' read -r NAME DESC HANDLER; do
            [ -z "$NAME" ] && continue
            KEY=$(echo "$NAME" | $BB tr 'a-z' 'A-Z' | $BB tr -cd 'A-Z0-9_')
            [ -n "$KEY" ] || continue
            case "$(fget "cmd_enabled_${NAME}")" in
                0|false|off|no) VAL=0 ;;
                *) VAL=1 ;;
            esac
            echo "CMD_ENABLED_${KEY}=\"$VAL\""
        done <<EOF
$(_tgbot_registry)
EOF
    } > "$TGBOT_ENV.tmp"
    _bot_before "$TGBOT_ENV"
    $BB mv "$TGBOT_ENV.tmp" "$TGBOT_ENV"
    BOT_RE=$(bot_reload /tmp/tgbot_before.$$ "$TGBOT_ENV")
    ok_json "{\"ok\":true,\"bot_restarted\":$BOT_RE}"
fi

err_json "unknown_action"
