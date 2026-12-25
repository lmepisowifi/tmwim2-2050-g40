#!/bin/bash
# Every script can be read by the shells that run it, and no script uses a command that a router does not have.
cd "$(dirname "$0")" && REPO=$(cd "${REPO:-../..}" && pwd); B=${LME_BB:-$HOME/.cache/lme-tests}; n=0; bad=0; no() { bad=$((bad + 1)); echo "  FAIL $*"; }
cd "$REPO" || exit 1; R=$(find startup.sh ota.sh lmehspt.sh module_ctl.sh hotspot www2/cgi-bin www2/sh tailscale acs -type f \( -name '*.sh' -o -name '*.cgi' \) 2>/dev/null)
for f in $R; do for v in old new; do n=$((n + 1)); cp "$B/$v/busybox" /tmp/sh.$$ 2>/dev/null; e=$("$B/$v/busybox" ash -n "$f" 2>&1) || no "$f ($v shell): $e"; done; done; rm -f /tmp/sh.$$
for f in release.sh .github/*.sh; do n=$((n + 1)); e=$(bash -n "$f" 2>&1) || no "$f: $e"; done
for f in $(find www2 hotspot -name '*.awk'); do n=$((n + 1)); e=$("$B/old/busybox" awk -f "$f" /dev/null 2>&1 < /dev/null | grep -i 'syntax\|unexpected' ) && no "$f: $e"; done
# "sync" and "dirname" are not there as commands, "command" is not in the 1.22 shell. Use: busybox sync 2>/dev/null, ${f%/*}, type
python3 -I - "$REPO" $R <<'P' || bad=$((bad + 1))
import re, sys
R = sys.argv[1]; bad = 0; at = r'(?:^\s*|[;&|({]\s*|\b(?:then|do|else|if|while|until)\s+|\$\(\s*|`\s*|!\s+)'
for f in sys.argv[2:]:
    for i, l in enumerate(open(f, encoding='utf-8', errors='replace').read().split('\n'), 1):
        c = re.sub(r"'[^']*'", "''", re.sub(r'(^|\s)#.*', r'\1', l))
        for w in ('sync', 'dirname', 'command', 'mktemp -p', 'realpath', 'stat', 'timeout', 'base64', 'sha1sum'):
            if re.search(at + re.escape(w) + r'(?=\s|$|;|\))', c): bad += 1; print(f'  FAIL {f}:{i} uses "{w}", which not every router has: {l.strip()[:110]}')
sys.exit(bad > 0)
P
n=$((n + 1)); echo "RESULT $((n - bad)) ok, $bad failed"; [ $bad = 0 ]
