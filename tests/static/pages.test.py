#!/usr/bin/env python3
# Every page and script can be read by a browser, every link of the menu exists, every file that a page loads is there.
import os, re, sys, subprocess, tempfile, html
R = os.path.abspath(os.environ.get('REPO') or os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..')); W = R + '/www2'; ok = bad = 0
def ck(c, m):
    global ok, bad
    if c: ok += 1
    else: bad += 1; print('  FAIL', m)
def js(code, name, module=False):
    with tempfile.NamedTemporaryFile('w', suffix='.mjs' if module else '.cjs', delete=False, encoding='utf-8') as f: f.write(code)
    r = subprocess.run(['node', '--check', f.name], capture_output=True, text=True); os.unlink(f.name); ck(r.returncode == 0, f'{name}: ' + ' '.join(r.stderr.split('\n')[1:5])[:300])
P = [(W, x) for x in sorted(os.listdir(W)) if x.endswith('.html')] + [(R + '/hotspot', x) for x in sorted(os.listdir(R + '/hotspot')) if x.endswith('.html')]
for d, f in P:
    s = open(d + '/' + f, encoding='utf-8').read(); s2 = re.sub(r'<!--.*?-->', '', s, flags=re.S)
    for i, m in enumerate(re.finditer(r'<script([^>]*)>(.*?)</script>', s, re.S | re.I)):
        if 'src=' in m[1]:
            p = html.unescape(re.search(r'src="([^"?]+)', m[1])[1])
            if p.startswith('/') and d == W: ck(os.path.isfile(W + p), f'{f} loads {p}, which is not there')
        elif m[2].strip() and 'json' not in m[1]: js(m[2], f'{f}, script {i + 1}', 'module' in m[1])
    if d == W:
        for p in re.findall(r'<link[^>]*href="(/[^"?]+)', s2): ck(os.path.isfile(W + p), f'{f} loads {p}, which is not there')
        ids = re.findall(r'\sid="([^"$+\'{]+)"', re.sub(r'<script.*?</script>', '', s2, flags=re.S | re.I)); two = sorted({x for x in ids if ids.count(x) > 1}); ck(not two, f'{f}: the id {two} is there twice')
for d, _, F in os.walk(W + '/js'):
    for f in F:
        if f.endswith('.js') and '.min.' not in f: js(open(os.path.join(d, f), encoding='utf-8').read(), f)
nav = open(W + '/js/nav.js', encoding='utf-8').read()
for m in re.finditer(r"label: '([^']+)',\s*href: '/([^'#?]+)[^}]*", nav): ck(os.path.isfile(W + '/' + m[2]) or 'module' in m[0], f'menu "{m[1]}": {m[2]} is not there')
# what a page asks for is there: its program, and in it that action
cgis = {f: open(f'{W}/cgi-bin/{f}', encoding='utf-8', errors='replace').read() for f in os.listdir(W + '/cgi-bin')}
for d, f in P:
    if d != W: continue
    for c, a in set(re.findall(r"/cgi-bin/([a-z_-]+\.cgi)\?action=([a-z_0-9]+)(?=['\"&`])", open(d + '/' + f, encoding='utf-8').read())):
        ck(c in cgis and re.search(r'(?<![a-z_])' + a + r'(?![a-z_0-9])', cgis.get(c, '')), f'{f} asks {c} for "{a}", which it does not know')
print(f'RESULT {ok} ok, {bad} failed'); sys.exit(bad > 0)
