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
# session_clock.sh - read by the CGIs' login check, with LAST (time of the last request) and NOW, when LAST is a time before 2001.
# Until the router has set its clock it counts from 1970, so LAST is about the uptime at that moment. When the clock is set, NOW
# jumps by more than 50 years and everybody who was logged in was logged out. The real idle time is the uptime minus LAST.
if [ "$NOW" -ge 1000000000 ] && read -r _SC_UP _SC_REST < /proc/uptime; then
    _SC_IDLE=$((${_SC_UP%%.*} - LAST))
    [ "$_SC_IDLE" -ge -120 ] && [ "$_SC_IDLE" -le 600 ] && LAST=$NOW
fi
