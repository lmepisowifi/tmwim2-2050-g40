# page.py - for the *.test.py files in pages/. A page of www2 in Chrome; the router is a stand-in in Python. Nothing goes out to a network.
#   import sys, os; sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'lib')); from page import *
#   with chrome() as b:
#       t = Tab(b, 'hotspot-vouchers.html', {'hotspot/vouchers_get': {'ok': True, 'vouchers': []}, 'hotspot/voucher_add': lambda f: {'ok': True}})
#       t.p.click('#v-add-btn'); t.quiet(); ck('sent', t.posts[-1], ('hotspot/voucher_add', {'code': 'A', 'duration': '60'}))
#   finish()
# Keys are 'cgi/action'. A value is the answer (dict, list, text), a function of the form fields that returns one, FAIL (no network) or a number (HTTP status).
import os, re, sys, json, urllib.parse, mimetypes, contextlib
from playwright.sync_api import sync_playwright
HERE = os.path.dirname(os.path.abspath(__file__)); REPO = os.path.abspath(os.environ.get('REPO') or HERE + '/../..'); W = REPO + '/www2'
NAME = re.search(r'^OTA_REPO="lmepisowifi/([^"]*)"', open(REPO + '/defaults.ota.env', encoding='utf-8').read(), re.M)[1]; MODEL = 'pgn' if NAME == 'tmwipgn6401v' else 'm2'; PORTS = 4 if MODEL == 'pgn' else 2
FAIL = object(); HOST = 'http://router.test'; _n = [0, 0]
def ck(name, got, want=True):
    if got == want: _n[0] += 1
    else: _n[1] += 1; print(f'  FAIL {name}\n       got  {str(got)[:700]}\n       want {str(want)[:700]}')
def finish(): print(f'RESULT {_n[0]} ok, {_n[1]} failed'); sys.stdout.flush(); os._exit(0 if _n[0] and not _n[1] else 1)
@contextlib.contextmanager
def chrome():
    exe = next((x for x in (os.environ.get('CHROME'), '/usr/bin/google-chrome', '/usr/bin/chromium', '/usr/bin/chromium-browser') if x and os.path.exists(x)), None)
    with sync_playwright() as p:
        b = p.chromium.launch(executable_path=exe, args=['--no-sandbox', '--disable-dev-shm-usage'])
        try: yield b
        finally: b.close()
class Tab:
    """one page. t.p is playwright's page; t.log every request (cgi/action, method, fields); t.posts only the POSTs; t.errors the errors of its scripts"""
    BASE = {'check_auth/': 'authenticated', 'modules/': {'ok': True, 'modules': [{'id': 'hotspot', 'installed': True}, {'id': 'tailscale', 'installed': False}]}, 'hotspot/hotspot_status': {'ok': True, 'running': True}, 'webuser/me': {'ok': True}}
    def __init__(t, b, page, answers=None, w=1000, h=900, theme='dark', wait=True, init=''):
        t.answers = dict(t.BASE, **(answers or {})); t.log = []; t.posts = []; t.errors = []; t.unknown = []; t.outside = []; t.busy = 0
        t.c = b.new_context(viewport={'width': w, 'height': h}, accept_downloads=True); t.p = t.c.new_page(); t.p.set_default_timeout(15000)
        t.p.on('pageerror', lambda e: t.errors.append(str(e))); t.p.route('**/*', t._route)
        t.p.add_init_script(f"try{{localStorage.setItem('lme_theme','{theme}')}}catch(e){{}};" + init); t.open(page, wait)
    def open(t, page, wait=True):
        t.p.goto(HOST + '/' + page)
        if wait: t.quiet()
    def quiet(t, ms=250):
        """until no request was made for ms"""
        k = -1
        while k != len(t.log) or t.busy: k = len(t.log); t.p.wait_for_timeout(ms)
    def _route(t, r):
        q = r.request; u = urllib.parse.urlsplit(q.url)
        if u.scheme + '://' + u.netloc != HOST: t.outside.append(q.url); return r.abort()
        if '/cgi-bin/' not in u.path:
            f = W + urllib.parse.unquote(u.path)
            return r.fulfill(body=open(f, 'rb').read(), content_type=mimetypes.guess_type(f)[0] or 'text/plain') if os.path.isfile(f) else r.fulfill(status=404, body='')
        Q = dict(urllib.parse.parse_qsl(u.query, keep_blank_values=True)); key = os.path.basename(u.path)[:-4] + '/' + Q.get('action', ''); raw = (q.post_data_buffer or b'').decode('utf-8', 'replace')
        try: F = json.loads(raw) if raw[:1] in '[{' and raw else dict(urllib.parse.parse_qsl(raw, keep_blank_values=True))
        except ValueError: F = raw
        t.log.append((key, q.method, F)); t.query = Q
        if q.method == 'POST': t.posts.append((key, F))
        a = t.answers.get(key, t.answers.get(key.split('/')[0] + '/*'))
        if a is None: t.unknown.append(key); a = {'ok': True}
        if callable(a): a = a(F)
        if a is FAIL: return r.abort()
        if isinstance(a, int): return r.fulfill(status=a, body='busy')
        return r.fulfill(body=a if isinstance(a, str) else json.dumps(a), content_type='text/plain' if isinstance(a, str) else 'application/json')
    def text(t, sel='body'): return t.p.inner_text(sel)
    def wide(t):
        """how far the page can be pushed sideways: 0 is right"""
        return t.p.evaluate('Math.max(0, document.documentElement.scrollWidth - innerWidth)')
    def yes(t):
        """press the button that agrees in the page's own question"""
        t.p.locator('.lme-dlg-foot button').last.click(); t.quiet()
    def close(t): t.c.close()
