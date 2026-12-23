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
# data_flush_reboot.sh — save running data customers' balances before a reboot.
#
# Data-based rates (spec 3.7 reboot row, 7.4.2 R5): a data customer's balance is counted in RAM and reaches flash only every few
# minutes, so a reboot that does not save it loses that much usage. Call it from the reboot sites as
#     ( sleep N; [ -f /lmepisowifi/www2/sh/data_flush_reboot.sh ] && sh /lmepisowifi/www2/sh/data_flush_reboot.sh; sync; reboot ) &
# RUN it (sh file), do not source it: it keeps datalib.sh's many globals out of the caller. It does data_flush_all (the live balances
# into hotspot_data/data_balances.txt; nobody is paused) and nothing else.
#
# Always exits 0 and prints nothing: the reboot goes on whatever happens here. Bounded: the library's own wait for DATA_LOCK is about
# 5 s, this script gives the whole job RS_DATA_WAIT seconds (default 8), then kills it and logs it (D-38). Does nothing, at once, when
# the library is missing (no hotspot module, or an older one) or no data session is running. www2/sh/reboot_sched.sh keeps its own
# copy of this logic (data_flush_before_reboot), accepted earlier.

# System > System Log (does nothing while the log is off)
[ -f /lmepisowifi/www2/sh/syslog.sh ] && . /lmepisowifi/www2/sh/syslog.sh || { log_to() { :; }; log_on() { return 1; }; }

[ -f /lmepisowifi/hotspot/datalib.sh ] || exit 0
[ -s "${DATA_ACTIVE_FILE:-/tmp/data_active.txt}" ] || exit 0
(
    [ -f /tmp/coin_config.env ] && . /tmp/coin_config.env
    . /lmepisowifi/hotspot/datalib.sh || exit 1
    type data_flush_all >/dev/null 2>&1 || exit 1
    _data_self_pid                          # a background subshell must name its own PID in DATA_LOCK ($$ is this script)
    DATA_LOCK_POLLS=50                      # tenth-seconds
    data_flush_all
) >/dev/null 2>&1 &
_dfp=$!; _dfi=0
while kill -0 "$_dfp" 2>/dev/null && [ "$_dfi" -lt "${RS_DATA_WAIT:-8}" ]; do sleep 1; _dfi=$((_dfi + 1)); done
if kill -0 "$_dfp" 2>/dev/null; then
    kill "$_dfp" 2>/dev/null
    logger -t data_flush_reboot "data flush still running after ${_dfi}s, rebooting anyway" 2>/dev/null
fi
exit 0
