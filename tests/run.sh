#!/bin/bash
# run.sh [-j N] [GROUP|FILE ...] - runs the tests in this folder (all groups when none is given): static hotspot updates admin pages
# GitHub does this before each release (.github/workflows/checks.yml). On your own computer:   sudo tests/run.sh hotspot
# A test that fails runs once more: a slow machine is not a bug. It counts as failed when the second try fails too.
cd "$(dirname "$0")" || exit 2; T=$PWD; export REPO=${REPO:-$(cd .. && pwd)} LME_BB=${LME_BB:-$HOME/.cache/lme-tests}; J=1
[ "$1" = -j ] && { J=$2; shift 2; }; [ $# -gt 0 ] || set -- static hotspot updates admin pages
bash lib/busybox.sh > /tmp/lme-bb.$$ 2>&1 || { cat /tmp/lme-bb.$$; exit 2; }; rm -f /tmp/lme-bb.$$
F=(); for g; do if [ -d "$g" ]; then for f in "$g"/*.test.sh "$g"/*.test.py; do [ -f "$f" ] && F+=("$f"); done; elif [ -f "$g" ]; then F+=("$g"); else echo "No test or group: $g"; exit 2; fi; done
[ ${#F[@]} -gt 0 ] || { echo "No tests found"; exit 2; }
O=$(mktemp -d); trap 'rm -rf "$O"' EXIT
one() { # FILE
    local f=$1 n t0 lim c try; n=${f//\//_}; lim=$(sed -n '1,8s/^# timeout: *\([0-9]*\).*/\1/p' "$f" | head -n 1); lim=${lim:-180}; t0=$SECONDS
    for try in 1 2; do
        case $f in *.py) timeout -k 5 "$lim" python3 -B "$f" ;; *) timeout -k 5 "$lim" bash "$f" ;; esac > "$O/$n.log" 2>&1 < /dev/null; c=$?
        [ $c = 124 ] && echo "  FAIL took longer than $lim seconds" >> "$O/$n.log"; [ $c = 0 ] && break; [ $try = 1 ] && cp "$O/$n.log" "$O/$n.first"
    done
    if [ $c = 0 ]; then echo "ok $try" > "$O/$n.res"; else echo "bad $try" > "$O/$n.res"; fi
    echo "$((SECONDS - t0))" > "$O/$n.time"
    if [ $c = 0 ]; then printf '%-7s %-46s %4ss  %s%s\n' ok "$f" "$((SECONDS - t0))" "$(grep '^RESULT' "$O/$n.log" | tail -n 1 | cut -c8-60)" "$([ $try = 2 ] && echo '  (second try)')"
    else printf '%-7s %-46s %4ss\n' FAILED "$f" "$((SECONDS - t0))"; sed 's/^/    /' "$O/$n.log" | tail -n 60; fi
}
for f in "${F[@]}"; do while [ "$(jobs -rp | wc -l)" -ge "$J" ]; do wait -n; done; one "$f" & done; wait
bad=0; again=0; for f in "${F[@]}"; do read -r r t < "$O/${f//\//_}.res"; [ "$r" = ok ] || bad=$((bad + 1)); [ "$r$t" = ok2 ] && again=$((again + 1)); done
echo; echo "$((${#F[@]} - bad)) of ${#F[@]} tests passed$([ $again -gt 0 ] && echo ", $again of them at the second try")."
if [ -n "$GITHUB_STEP_SUMMARY" ]; then { echo "### $*: $((${#F[@]} - bad)) of ${#F[@]} passed"; for f in "${F[@]}"; do n=${f//\//_}; read -r r t < "$O/$n.res"
    [ "$r" = ok ] || { echo "- :x: **$f**"; echo '```'; grep -A2 'FAIL\|Error' "$O/$n.log" | head -n 20; echo '```'; }; [ "$r$t" = ok2 ] && echo "- $f passed at the second try"; done; } >> "$GITHUB_STEP_SUMMARY"; fi
[ $bad = 0 ]
