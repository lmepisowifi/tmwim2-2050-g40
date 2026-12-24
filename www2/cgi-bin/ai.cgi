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

# ai.cgi — backend of the admin "Assistant" chat (www2/js/ai.js)
#
# The router does NOT run the conversation. The browser does (it holds the
# chat, runs the tool calls against the other admin CGIs and asks the admin to
# approve changes). This script only
#   * keeps the Google AI Studio API key, the model and the owner's custom
#     instructions, and
#   * forwards a request body, unchanged, to the Gemini API over verified HTTPS
#     and hands the answer back. It never parses the JSON in either direction.
#
# GET  ?action=state        {"ok":true,"enabled":true|false}   (tiny: the navbar asks this on every page)
# GET  ?action=config_get   {"ok":true,"enabled":..,"key_set":..,"key_hint":"<last 4>","model":..,
#                            "thinking":..,"instructions":..}   (the key itself is NEVER returned)
# POST ?action=config_set   body: JSON object whose string values are percent-encoded
#                            (encodeURIComponent), so a value can never contain a quote or
#                            backslash and plain sed can pick fields out safely:
#                              api_key (new key; leave out to keep), clear_key ("1" removes it),
#                              model, thinking (minimal|low|medium|high|default), instructions,
#                              enabled ("1" on, "0" off; off by default)
#                            Fields that are left out keep their saved value.
# GET  ?action=models       the Gemini model list (raw Google JSON)
# POST ?action=chat[&model=<id>]   body: a generateContent request (raw JSON)  -> Google's reply
#
# While the Assistant is switched off, models and chat answer DISABLED and never contact Google
# (that is the real off switch: the page cannot talk to Google any other way). The settings
# actions keep working so it can be switched on again.
#
# Every POST must be Content-Type: application/json. A cross-site form cannot send that
# type without a CORS preflight (which this server never answers), and the session
# cookie is SameSite=Strict as well.
#
# Files (hotspot_data survives OTA updates, like notify.env):
#   hotspot_data/ai.env               AI_API_KEY / AI_MODEL / AI_THINKING / AI_ENABLED   (mode 600)
#   hotspot_data/ai_instructions.txt  the owner's custom instructions       (mode 600)

SESSION_TIMEOUT=600
BB=busybox
HDATA="/lmepisowifi/hotspot_data"
AI_ENV="$HDATA/ai.env"
AI_INSTR="$HDATA/ai_instructions.txt"
CACERT="/lmepisowifi/www2/sh/cacert.pem"
API_BASE="https://generativelanguage.googleapis.com/v1beta"
DEFAULT_MODEL="gemini-3.5-flash-lite"
MAX_BODY=262144          # bytes of request relayed to Google (the page trims its history to fit)
MAX_INSTR=4000           # characters of custom instructions (counted as characters, like the page's maxlength)
MAX_PARALLEL=2           # simultaneous relays: each one is a TLS handshake on a small CPU
RUN_DIR=/tmp/ai_run

# ── Auth (same as the other admin CGIs) ───────────────────────────────────────
BROWSER_SESSION=$(echo "$HTTP_COOKIE" \
    | $BB sed -n 's/.*session=\([^;]*\).*/\1/p' \
    | $BB tr -d '\r\n')
BROWSER_SESSION=$(printf '%s' "$BROWSER_SESSION" \
    | $BB tr -cd 'a-fA-F0-9')
SESSION_FILE="/tmp/sessions/$BROWSER_SESSION"

if [ -z "$BROWSER_SESSION" ] || [ ! -f "$SESSION_FILE" ]; then
    printf "Status: 302 Found\r\nLocation: /login.html\r\n\r\n"
    exit 0
fi

LAST=$(cat "$SESSION_FILE" 2>/dev/null | $BB tr -d '\r\n')
NOW=$(date +%s)
[ -z "$LAST" ] && LAST=$NOW
[ "${LAST:-0}" -lt 1000000000 ] 2>/dev/null && [ -f /lmepisowifi/www2/sh/session_clock.sh ] && . /lmepisowifi/www2/sh/session_clock.sh
if [ $((NOW - LAST)) -gt $SESSION_TIMEOUT ]; then
    rm -f "$SESSION_FILE"
    printf "Status: 302 Found\r\nLocation: /login.html\r\n\r\n"
    exit 0
fi
_STMP=$(mktemp /tmp/sessions/.tmp.XXXXXX)
echo "$NOW" > "$_STMP"
$BB mv "$_STMP" "$SESSION_FILE"
[ -f /lmepisowifi/www2/sh/syslog.sh ] && . /lmepisowifi/www2/sh/syslog.sh && log_request

# ── Helpers ───────────────────────────────────────────────────────────────────
json_out() {
    printf 'Status: 200 OK\r\nContent-Type: application/json\r\nCache-Control: no-store\r\n\r\n%s' "$1"
    exit 0
}
# Same envelope Google uses for its own errors, so the page has one error path.
# $1 = short code, $2 = message (static text: no quotes or backslashes)
err_json() { json_out "{\"ok\":false,\"error\":{\"status\":\"$1\",\"message\":\"$2\"}}"; }

# Value of a key in ai.env, or "" (read with sed, never sourced).
cfg_get() {
    [ -f "$AI_ENV" ] || return 0
    $BB sed -n "s/^$1=\"\\(.*\\)\"\$/\\1/p" "$AI_ENV" | head -1
}

urldecode() {
    $BB awk '
    BEGIN {
        for (i = 0; i <= 255; i++) hx[sprintf("%02x", i)] = sprintf("%c", i)
        for (i = 0; i <= 255; i++) hx[sprintf("%02X", i)] = sprintf("%c", i)
    }
    {
        s = $0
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

# Query-string value (names are fixed here, so no regex escaping is needed).
qs_get() { printf '%s' "&$QUERY_STRING" | $BB sed -n "s/.*&$1=\\([^&]*\\).*/\\1/p" | head -1; }

valid_model() { printf '%s' "$1" | $BB grep -qE '^[A-Za-z0-9._-]{1,80}$'; }

# "0" = switched off. A missing file or line means on, so an existing install keeps working.
enabled_flag() { [ "$(cfg_get AI_ENABLED)" = "1" ] && echo 1 || echo 0; }   # off unless ai.env says AI_ENABLED="1"
refuse_if_off() {
    [ "$(enabled_flag)" = "1" ] || err_json "DISABLED" "The Assistant is turned off. Switch it on from the TMWI, Assistant page."
}

ACTION=$(qs_get action | $BB tr -cd 'a-z_')

need_post() {
    [ "$REQUEST_METHOD" = "POST" ] || err_json "METHOD" "This action needs a POST request."
    case "$CONTENT_TYPE" in
        application/json*) ;;
        *) err_json "BAD_REQUEST" "This action only accepts application/json." ;;
    esac
}

# ── Relay to the Gemini API ───────────────────────────────────────────────────
# relay <url> [request-body-file]   prints Google's JSON (or an error envelope) and exits
relay() {
    URL="$1"; REQ="$2"
    SLOT="$RUN_DIR/slot.$$"; RC_FILE="$RUN_DIR/rc.$$"; RESP="$RUN_DIR/resp.$$"
    # Whatever happens next (including the early errors below), nothing is left in /tmp.
    trap 'rm -f "$SLOT" "$RC_FILE" "$RESP" "$REQ"' EXIT
    KEY=$(cfg_get AI_API_KEY)
    [ -n "$KEY" ] || err_json "NO_KEY" "Add a Google AI Studio API key in the assistant settings first."

    # At most MAX_PARALLEL live relays; stale slot files (killed process) are swept.
    mkdir -p "$RUN_DIR"; chmod 700 "$RUN_DIR" 2>/dev/null
    _n=0
    for _f in "$RUN_DIR"/slot.*; do
        [ -f "$_f" ] || continue
        if kill -0 "$(cat "$_f" 2>/dev/null)" 2>/dev/null; then _n=$((_n + 1)); else rm -f "$_f"; fi
    done
    [ "$_n" -ge "$MAX_PARALLEL" ] && err_json "BUSY" "The assistant is already handling other requests. Try again in a moment."
    echo $$ > "$SLOT"

    # The key goes to wget through a private rc file, not argv, so it never shows up in `ps`.
    ( umask 077; printf 'header = x-goog-api-key: %s\n' "$KEY" > "$RC_FILE" )

    CAOPT=""; [ -f "$CACERT" ] && CAOPT="--ca-certificate=$CACERT"
    POSTOPT=""; [ -n "$REQ" ] && POSTOPT="--post-file=$REQ"
    COE="--content-on-error"

    # Certificates are ALWAYS verified here (never --no-check-certificate, whatever
    # the OTA "insecure TLS" switch says): this request carries the API key.
    _run() {
        : > "$RESP"
        WGETRC="$RC_FILE" wget -q -O "$RESP" -T 90 -t 1 --check-certificate $CAOPT \
            -U lmepisowifi-ai --header='Content-Type: application/json' $COE $POSTOPT "$URL"
    }
    _run; _rc=$?
    if [ "$_rc" = "2" ] && [ ! -s "$RESP" ]; then COE=""; _run; _rc=$?; fi   # wget too old for --content-on-error

    if [ -s "$RESP" ] && $BB grep -qE '^[[:space:]]*\{' "$RESP"; then
        # Google's answer, success or its own error JSON: pass it through untouched.
        printf 'Status: 200 OK\r\nContent-Type: application/json\r\nCache-Control: no-store\r\n\r\n'
        cat "$RESP"
        exit 0
    fi
    case "$_rc" in
        4) err_json "NO_ROUTE" "Could not reach Google. Check the router's internet connection and DNS." ;;
        5) err_json "TLS_FAILED" "The secure connection failed its certificate check. Check that the router's date and time are correct." ;;
        0) err_json "EMPTY" "Google sent an empty reply." ;;
        *) err_json "RELAY_FAILED" "The request to Google failed (wget exit code $_rc)." ;;
    esac
}

# ── Actions ───────────────────────────────────────────────────────────────────
case "$ACTION" in

state)
    if [ "$(enabled_flag)" = "1" ]; then json_out '{"ok":true,"enabled":true}'; else json_out '{"ok":true,"enabled":false}'; fi
    ;;

config_get)
    KEY=$(cfg_get AI_API_KEY)
    if [ "$(enabled_flag)" = "1" ]; then ENABLED=true; else ENABLED=false; fi
    MODEL=$(cfg_get AI_MODEL);       valid_model "$MODEL" || MODEL="$DEFAULT_MODEL"
    THINK=$(cfg_get AI_THINKING)
    case "$THINK" in minimal|low|medium|high|default) ;; *) THINK="medium" ;; esac
    KEY_SET=false; HINT=""
    if [ -n "$KEY" ]; then KEY_SET=true; HINT=${KEY#"${KEY%????}"}; fi
    HINT=$(printf '%s' "$HINT" | $BB tr -cd 'A-Za-z0-9._-')
    INSTR=""
    if [ -f "$AI_INSTR" ]; then
        # Escape with sed, not awk gsub: BusyBox awk eats the backslash in a gsub
        # replacement ("\\\\" -> "\", "\\\"" -> a bare quote, "\\t" -> "t"), which
        # left a lone quote or backslash in the JSON and broke the whole reply.
        # Only tab and newline survive the tr (CR and other control bytes are
        # illegal inside a JSON string); awk just joins the lines with a literal \n.
        INSTR=$($BB tr -d '\000-\010\013-\037\177' < "$AI_INSTR" \
            | $BB sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\t/\\t/g' \
            | $BB awk 'BEGIN { ORS = "" } { print sep $0; sep = "\\n" }')
    fi
    json_out "{\"ok\":true,\"enabled\":$ENABLED,\"key_set\":$KEY_SET,\"key_hint\":\"$HINT\",\"model\":\"$MODEL\",\"default_model\":\"$DEFAULT_MODEL\",\"thinking\":\"$THINK\",\"max_instructions\":$MAX_INSTR,\"instructions\":\"$INSTR\"}"
    ;;

config_set)
    need_post
    # 4000 characters can be 12 KB of UTF-8 and every byte travels as %XX: 36 KB. 64 KB leaves room for the other fields.
    [ "${CONTENT_LENGTH:-0}" -le 65536 ] 2>/dev/null || err_json "TOO_LARGE" "That request is too large."
    BODY=$(cat)
    jhas() { printf '%s' "$BODY" | $BB grep -q "\"$1\":\""; }
    jget() { printf '%s' "$BODY" | $BB sed -n "s/.*\"$1\":\"\\([^\"]*\\)\".*/\\1/p" | head -1 | urldecode; }

    KEY=$(cfg_get AI_API_KEY)
    MODEL=$(cfg_get AI_MODEL);  valid_model "$MODEL" || MODEL="$DEFAULT_MODEL"
    THINK=$(cfg_get AI_THINKING)
    case "$THINK" in minimal|low|medium|high|default) ;; *) THINK="medium" ;; esac
    ENABLED=$(enabled_flag)

    if jhas clear_key && [ "$(jget clear_key)" = "1" ]; then KEY=""; fi
    if jhas api_key; then
        NK=$(jget api_key | $BB tr -d '\r\n ')
        if [ -n "$NK" ]; then
            # Letters, digits, "_", "-" and "." (the newer AI Studio keys start with "AQ." and an older key
            # with "AIza"). 20 to 200 characters. Nothing that could break the rc file or the ai.env line.
            printf '%s' "$NK" | $BB grep -qE '^[A-Za-z0-9._-]{20,200}$' \
                || err_json "BAD_KEY" "That does not look like a Google AI Studio API key."
            KEY="$NK"
        fi
    fi
    if jhas model; then
        NM=$(jget model | $BB tr -d '\r\n ')
        valid_model "$NM" || err_json "BAD_MODEL" "Model names use letters, digits, dots, dashes and underscores only."
        MODEL="$NM"
    fi
    if jhas thinking; then
        NT=$(jget thinking | $BB tr -d '\r\n ')
        case "$NT" in minimal|low|medium|high|default) THINK="$NT" ;; *) err_json "BAD_THINKING" "Unknown thinking level." ;; esac
    fi

    if jhas enabled; then
        case "$(jget enabled | $BB tr -d '\r\n ')" in
            1) ENABLED=1 ;;
            0) ENABLED=0 ;;
            *) err_json "BAD_ENABLED" "The on/off setting must be 1 or 0." ;;
        esac
    fi

    umask 077
    mkdir -p "$HDATA"
    if jhas instructions; then
        NI=$(jget instructions | $BB tr -d '\000-\010\013\014\016-\037\r')
        # Characters, not bytes: a UTF-8 character is one lead byte plus 0 to 3 continuation bytes (0x80-0xBF),
        # so deleting the continuation bytes leaves one byte per character. (wc -m depends on how BusyBox was built.)
        [ "$(printf '%s' "$NI" | $BB tr -d '\200-\277' | $BB wc -c)" -le "$MAX_INSTR" ] \
            || err_json "TOO_LONG" "Custom instructions are limited to $MAX_INSTR characters."
        printf '%s\n' "$NI" > "$AI_INSTR.tmp" && $BB mv "$AI_INSTR.tmp" "$AI_INSTR" \
            || err_json "WRITE_FAILED" "Could not save the instructions."
        chmod 600 "$AI_INSTR" 2>/dev/null
    fi
    printf 'AI_API_KEY="%s"\nAI_MODEL="%s"\nAI_THINKING="%s"\nAI_ENABLED="%s"\n' "$KEY" "$MODEL" "$THINK" "$ENABLED" > "$AI_ENV.tmp" \
        && $BB mv "$AI_ENV.tmp" "$AI_ENV" \
        || { rm -f "$AI_ENV.tmp"; err_json "WRITE_FAILED" "Could not save the settings."; }
    chmod 600 "$AI_ENV" 2>/dev/null
    busybox sync 2>/dev/null
    json_out '{"ok":true}'
    ;;

models)
    refuse_if_off
    relay "$API_BASE/models?pageSize=200" ""
    ;;

chat)
    need_post
    refuse_if_off
    case "$CONTENT_LENGTH" in ''|*[!0-9]*) err_json "BAD_REQUEST" "Missing request length." ;; esac
    [ "$CONTENT_LENGTH" -le "$MAX_BODY" ] || err_json "TOO_LARGE" "The conversation is too large to send. Start a new chat."
    [ "$CONTENT_LENGTH" -gt 2 ] || err_json "BAD_REQUEST" "Empty request."
    MODEL=$(qs_get model)
    valid_model "$MODEL" || MODEL=$(cfg_get AI_MODEL)      # a missing or malformed ?model= falls back to the saved one
    valid_model "$MODEL" || MODEL="$DEFAULT_MODEL"
    mkdir -p "$RUN_DIR"; chmod 700 "$RUN_DIR" 2>/dev/null
    REQF="$RUN_DIR/req.$$"
    ( umask 077; cat > "$REQF" )
    if ! $BB grep -qE '^[[:space:]]*\{' "$REQF"; then rm -f "$REQF"; err_json "BAD_REQUEST" "The request body must be a JSON object."; fi
    relay "$API_BASE/models/$MODEL:generateContent" "$REQF"
    ;;

*)
    err_json "BAD_ACTION" "Unknown action."
    ;;
esac
