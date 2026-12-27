#!/usr/bin/env python3
# The regular user's rules fit the programs; no action hides in the name of another one; nothing secret is in the repository; the files of a release are there.
import os, re, sys, subprocess
R = os.path.abspath(os.environ.get('REPO') or os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..')); W = R + '/www2'; ok = bad = 0
def ck(c, m):
    global ok, bad
    if c: ok += 1
    else: bad += 1; print('  FAIL', m)
rd = lambda p: open(R + '/' + p, encoding='utf-8', errors='replace').read(); cg = {f[:-4]: rd('www2/cgi-bin/' + f) for f in os.listdir(W + '/cgi-bin') if f.endswith('.cgi')}
pages = {'common'}
for i, l in enumerate(rd('www2/sh/user_perms.txt').split('\n'), 1):
    if not l or l[0] == '#': continue
    x = l.split('|')
    if l[0] == '@': pages.add(x[0][1:]); ck(len(x) == 4 and x[3] in ('r', 'rw') and (os.path.isfile(f'{W}/{x[0][1:]}.html') or x[0] == '@index'), f'user_perms.txt {i}: page "{l}"'); continue
    ck(len(x) in (5, 6) and x[0] in pages and x[1] in 'rw' and x[3] in ('GET', 'POST') and x[2] in cg, f'user_perms.txt {i}: "{l}"')
    if len(x) > 4 and x[2] in cg and x[4] != '-': ck(re.search(r'(?<![a-z_])' + re.escape(x[4]) + r'(?![a-z_0-9])', cg[x[2]]), f'user_perms.txt {i}: {x[2]}.cgi has no action "{x[4]}"')
never = {'accounts', 'terminal', 'assistant', 'telegram', 'mibconfig', 'modules', 'ota', 'fwupload', 'bootpart', 'tailscale', 'acs', 'doom', 'tr069', 'services', 'gpon', 'omci', 'epon', 'wan-profile', 'wan-repurpose', 'dashboard-layout', 'about'}; ck(not pages & never, f'the regular user must never get {pages & never}')
# qs_has looks for a part of the query: when "x_del" is asked before "x_delete" ... the first one answers for both. The longer name has to come first.
for c, s in cg.items():
    if not re.search(r'^\s*qs_has\(\)', s, re.M): continue
    A = [(m.start(), m[1]) for m in re.finditer(r'^if (?:.*\|\| )?qs_has "action=([a-z_0-9]+)"', s, re.M)]
    for p, a in A:
        for q, b in A: ck(not (a != b and b.startswith(a) and p < q), f'{c}.cgi: "{a}" stands before "{b}" and answers for it')
F = subprocess.run(['git', '-C', R, 'ls-files', '-co', '--exclude-standard'], capture_output=True, text=True).stdout.split('\n')
for f in F:
    p = R + '/' + f
    if not f or f.startswith('tests/') or not os.path.isfile(p) or os.path.getsize(p) > 3000000: continue
    s = open(p, 'rb').read()
    if b'\0' in s[:4000]: continue
    m = re.search(rb'github_pat_[A-Za-z0-9_]{20}|gh[pousr]_[A-Za-z0-9]{30}|\bAIza[0-9A-Za-z_-]{35}|\b[0-9]{8,10}:AA[A-Za-z0-9_-]{33}\b|-----BEGIN [A-Z ]*PRIVATE KEY|\btskey-[a-z]+-[A-Za-z0-9]{10}', s); ck(not m, f'{f}: this looks like a password or token: {m and m[0][:14]}...')
    ck(not re.search(rb'^(<<<<<<< |>>>>>>> )', s, re.M), f'{f}: a merge that is not finished')
Y = rd('.github/workflows/release.yml'); T = re.search(r'startup\.sh hotspot www2 [^\n]*', Y); ck(T, 'release.yml: the list of files was not found')
for x in (T[0].split() if T else []): ck(os.path.exists(R + '/' + x), f'release.yml packs {x}, which is not there')
for x in ('ota.sh', 'module_ctl.sh', 'startup.sh', 'defaults.env', 'defaults.ota.env', 'www2/httpd.conf', 'hotspot/nodemcucodeholder', 'www2/tool/wanapply', 'www2/tool/wlanapply'): ck(os.path.isfile(R + '/' + x), x + ' is not there')
ck('tests' not in (T[0].split() if T else ['tests']), 'tests/ must not be packed for the routers'); ck(re.search(r'^/data:nobody', rd('www2/httpd.conf'), re.M), 'httpd.conf: www2/data is open to everybody')
E1 = rd('defaults.env'); 
for k in set(re.findall(r'^([A-Z_]+)=', E1, re.M)): ck(len(re.findall(rf'^{k}=', E1, re.M)) == 1, f'defaults.env has {k} twice')
print(f'RESULT {ok} ok, {bad} failed'); sys.exit(bad > 0)
