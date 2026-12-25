#!/usr/bin/env python3
# The page Access Points, with the real server (built from src/acs) and simulated access points behind it: what is typed on the page arrives in
# the access point, for the older and the newer kind of TR-069; and what cannot be right is not sent.
# timeout: 300
import sys, os; sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'lib')); from pages import *
import subprocess, tempfile, shutil, time, urllib.request, urllib.error, signal, socket
if not shutil.which('go'): print('  FAIL the Go compiler is not there'); sys.exit(1)
T = tempfile.mkdtemp(); env = dict(os.environ, GOTOOLCHAIN='local', GOFLAGS='-buildvcs=false'); procs = []
for out, pkg in (('acsd', '.'), ('cpesim', './cmd/cpesim')): subprocess.run(['go', 'build', '-o', f'{T}/{out}', pkg], cwd=REPO + '/src/acs', env=env, check=True)
def port():
    s = socket.socket(); s.bind(('127.0.0.1', 0)); p = s.getsockname()[1]; s.close(); return p
CW, AP = port(), port()
def run(*a, **e): procs.append(subprocess.Popen(a, env=dict(env, **e), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)); return procs[-1]
run(T + '/acsd', '-data', T + '/data', ACS_TOKEN='t', ACS_CWMP_LISTEN=f'127.0.0.1:{CW}', ACS_API_LISTEN=f'127.0.0.1:{AP}', ACS_CPE_PASS='pw')
def ask(m, p, body=None, q=''):
    r = urllib.request.Request(f'http://127.0.0.1:{AP}/api/{p}' + (f'?q={urllib.parse.quote(q)}' if q else ''), method=m, data=json.dumps(body or {}).encode() if m != 'GET' else None, headers={'X-Token': 't', 'Content-Type': 'application/json'})
    try: return json.load(urllib.request.urlopen(r, timeout=30))
    except urllib.error.HTTPError as e: return json.load(e)
def until(f, s=30):
    end = time.time() + s
    while time.time() < end:
        try:
            if f(): return True
        except Exception: pass
        time.sleep(.2)
    return False
until(lambda: ask('GET', 'config'))
for i, x in ((1, []), (2, ['-tr181'])): run(T + '/cpesim', '-acs', f'http://127.0.0.1:{CW}/acs', '-pass', 'pw', '-serial', f'SER{i}', '-cr-listen', f'127.0.0.1:{port()}', *x)
DEV = {i: f'00E04C-AP-1-SER{i}' for i in (1, 2)}
ck('two access points', until(lambda: sorted((d['discovered'], d['crPassSet'], d['pending'] + d['running']) for d in ask('GET', 'devices')) == [(True, True, 0)] * 2))
ST = dict(ok=True, enabled=True, running=True, mem_kb=13000, error='', port=7557, lan_ip='192.168.1.1', hotspot_ip='10.0.0.1', allow=[{'mac': '02:00:00:00:00:99', 'name': 'Terrace <b>'}])
def real(m, p, role, i=0):
    v = ask('GET', f'devices/{DEV[m]}/view/{p}')['instances']
    return next((f['value'] for f in v[i]['fields'] if f.get('role') == role), None) if i < len(v) else None
try:
    with chrome() as b:
        t = Admin(b, 'acs.html', {'acs/status': {'ok': False, 'error': 'module_not_installed'}}, h=1200); p = t.p; P = p.locator; ck('no module: said, nothing to press', (P('#sw').is_disabled(), P('#c-how').is_visible()), (True, False))
        t.answers.update({'acs/status': lambda f: ST, 'acs/api': lambda f: ask(t.query['m'], t.query['p'], f, t.query.get('q', '')), 'acs/set_enabled': lambda f: (ST.update(enabled=f['enabled'] == '1', running=f['enabled'] == '1'), {'ok': True})[1],
            'acs/allow_add': lambda f: (ST['allow'].append({'mac': f['mac'].lower(), 'name': f['name']}), {'ok': True})[1], 'acs/allow_del': lambda f: (ST.update(allow=[a for a in ST['allow'] if a['mac'] != f['mac']]), {'ok': True})[1],
            'modules/list': {'ok': True, 'modules': [{'id': 'hotspot', 'installed': True}, {'id': 'acs', 'installed': True}]}}); t.open('acs.html')
        p.evaluate('FRESH = 1e9')       # the page asks for new values by itself: not in the middle of the checks below
        def said(): x = t.said(); t.hush(); return x
        ck('what to type into the access point', all(x in t.text('#login') for x in ('http://192.168.1.1:7557/acs', 'http://10.0.0.1:7557/acs', 'acs', 'pw')))
        ck('a name with < and > is text', 'Terrace <b>' in t.text('#allow')); ck('both are listed', P('#devs button').count(), 2); ck('Online', t.text('#devs').count('Online'), 2)
        ck('the menu has it', p.locator('#navbarNav a[href="/acs.html"]').count(), 1)
        # the list
        p.fill('#a-mac', '02:00:00'); t.hush(); t.posts.clear(); p.click('#a-add'); t.quiet(); ck('half a MAC address is not sent', t.posts, []); ck('and said', 'MAC address' in said())
        p.fill('#a-mac', '0200000000AA'); p.fill('#a-name', 'Garden & "bar"'); p.click('#a-add'); t.quiet(); ck('MAC without : and a name', ('acs/allow_add', {'mac': '02:00:00:00:00:AA', 'name': 'Garden & "bar"'}) in t.posts); ck('it is shown', 'Garden & "bar"' in t.text('#allow'))
        P('#allow button').first.click(); t.yes(); t.quiet(); ck('removed', 'Terrace' in t.text('#allow'), False)
        # opened later: old values are shown at once, then those of now; what somebody types is left alone
        P('#devs button', has_text='SER1').click(); t.quiet(); p.evaluate('FRESH = 0'); t.posts.clear(); P('#tabs [data-tab="wifi"]').click(); p.wait_for_function("document.querySelector('[data-role=read]') && /just now\\.$/.test(document.querySelector('[data-role=read]').textContent) && !/Asking/.test(document.querySelector('[data-role=read]').textContent)", timeout=30000); t.quiet()
        ck('the values of now are asked for, once', [f.get('group') for k, f in t.posts], ['wifi']); P('#tabs [data-tab="wifi"]').click(); P('#tab .part [data-role="ssid"]').first.fill('typing'); p.wait_for_selector('[data-role=read] button', timeout=30000); ck('typing meanwhile: nothing is replaced', P('#tab .part [data-role="ssid"]').first.input_value(), 'typing')
        P('[data-role=read] button').click(); t.quiet(); ck('until it is wanted', P('#tab .part [data-role="ssid"]').first.input_value() != 'typing'); ck('only one line in the history', sum(x['title'] == 'Refresh values' for x in ask('GET', f'devices/{DEV[1]}/tasks')), 1); p.evaluate('FRESH = 1e9'); p.click('#b-back'); t.quiet(); t.hush(); t.posts.clear()
        for m in (1, 2):
            n = {1: 'TR-098', 2: 'TR-181'}[m]; part = lambda i: P('#tab .part').nth(i); fld = lambda i, r: part(i).locator(f'[data-role="{r}"]')
            def tab(x): p.click(f'#tabs [data-tab="{x}"]'); t.quiet()
            def save(i=0, yes=False, word='Save'):
                t.hush(); t.posts.clear(); part(i).get_by_role('button', name=word, exact=True).click()
                if yes: t.yes()
                t.quiet(300)
                for _ in range(40):
                    if not P('#overlay.visible').count(): break
                    p.wait_for_timeout(300)
                t.quiet(); return said()
            P('#devs button', has_text=f'SER{m}').click(); t.quiet(); ck(f'{n}: two WiFis', P('#tab .part').count(), 2); ck(f'{n}: the bands', [part(i).locator('.part-head').inner_text() for i in (0, 1)], ['2.4 GHz', '5 GHz'])
            name = "Aling Nena's <i>WiFi</i> é"; fld(1, 'ssid').fill(name); fld(1, 'channel').fill('40'); r = save(1); ck(f'{n}: saved', 'Saved on the access point' in r); ck(f'{n}: name and channel arrive, as typed', (real(m, 'wifi', 'ssid', 1), real(m, 'wifi', 'channel', 1)), (name, '40'))
            ck(f'{n}: only what was changed is sent', [len(f['params']) for k, f in t.posts], [2]); ck(f'{n}: the page shows it', fld(1, 'ssid').input_value(), name)
            save(1); ck(f'{n}: Save without a change sends nothing', t.posts, [])
            for r_, v, w in (('ssid', '', '1 to 32'), ('ssid', 'é' * 17, '1 to 32'), ('channel', 'six', 'number')):
                old = fld(0, r_).input_value(); fld(0, r_).fill(v); ck(f'{n}: {r_} "{v}" is refused', (w in save(0), t.posts), (True, [])); fld(0, r_).fill(old)
            fld(0, 'auto').click(); ck(f'{n}: with the automatic channel there is none to type', fld(0, 'channel').is_disabled()); fld(0, 'auto').click()
            fld(0, 'password').fill('short'); ck(f'{n}: a short password is not sent', ('8 to 63' in save(0), t.posts), (True, []))
            fld(0, 'password').fill('p&ss=wörd1'); ck(f'{n}: nor one that phones write in different ways', ('8 to 63' in save(0), t.posts), (True, []))
            fld(0, 'password').fill('p&ss = <word>'); ck(f'{n}: a password', 'Saved' in save(0)); ck(f'{n}: it arrives', real(m, 'wifi', 'password', 0), 'p&ss = <word>')
            t.pick(f'#tab .part:nth-child(2) [data-role="security"]', 'open'); ck(f'{n}: an open WiFi asks first', 'Saved' in save(0, yes=True)); ck(f'{n}: it is open', ask('GET', f'devices/{DEV[m]}/view/wifi')['instances'][0]['security']['mode'], 'open')
            fld(0, 'enabled').click(); save(0); ck(f'{n}: switched off', real(m, 'wifi', 'enabled', 0), '0')
            if m == 2: ck('TR-181: the kinds of security that it has', part(1).locator('[data-role="security"] option').all_inner_texts(), ['Open, no password', 'WPA2', 'WPA3', 'WPA2 and WPA3'])
            tab('ethernet'); ck(f'{n}: its ports', P('#tab .part').count(), 4 if m == 1 else 3); t.pick('#tab .part:nth-child(3) [data-role="speed"]', '100'); ck(f'{n}: speed of a port', ('Saved' in save(1, yes=True), real(m, 'ethernet', 'speed', 1)), (True, '100'))
            tab('wan'); ck(f'{n}: one WAN profile', (part(0).locator('.part-head').inner_text().replace('\n', ' ').lower()), 'internet dhcp')
            if m == 1: ck('an address from the provider cannot be typed', fld(0, 'ip').count(), 0)
            N = lambda k: P(f'[data-role="new-{k}"]'); P('#tab > details > summary').click(); ck(f'{n}: only the fields of the kind', (N('username').is_visible(), N('ip').is_visible()), (False, False)); t.pick('[data-role="new-type"]', 'pppoe'); ck(f'{n}: PPPoE has a login', (N('username').is_visible(), N('ip').is_visible()), (True, False))
            t.posts.clear(); t.hush(); N('save').click(); t.quiet(); ck(f'{n}: no name, no profile', (t.posts, 'name' in said()), ([], True)); N('name').fill('isp 2'); N('save').click(); t.quiet(); ck(f'{n}: no login, no profile', (t.posts, 'username' in said()), ([], True))
            N('username').fill('me@isp'); N('password').fill('a b&c'); N('vlan').fill('100'); N('save').click(); ck(f'{n}: made', until(lambda: (p.wait_for_timeout(200), len(ask('GET', f'devices/{DEV[m]}/view/wan')['instances']) == 2 and not P('#overlay.visible').count())[1])); t.quiet(400)
            i = [k for k in (0, 1) if real(m, 'wan', 'name', k) == 'isp 2'][0]; ck(f'{n}: as typed', [real(m, 'wan', k, i) for k in ('username', 'password', 'vlan', 'enabled')], ['me@isp', 'a b&c', '100', '1'])
            ck(f'{n}: deleted', ('Deleted' in save(i, yes=True, word='Delete'), len(ask('GET', f'devices/{DEV[m]}/view/wan')['instances'])), (True, 1))
            tab('device'); ck(f'{n}: about it', all(x in t.text('#tab') for x in ('Example', 'AP-1', f'SER{m}', n))); t.hush(); t.posts.clear(); p.fill('[data-role="fw"]', 'file:///x') if P('[data-role="fw"]').is_visible() else (P('#tab details summary').click(), p.fill('[data-role="fw"]', 'file:///x')); P('#tab').get_by_role('button', name='Install').click(); t.quiet(); ck(f'{n}: a firmware address that cannot be one', (t.posts, 'must begin' in said()), ([], True))
            P('#tab').get_by_role('button', name='Restart').click(); t.yes(); t.quiet(1500); ck(f'{n}: restart', until(lambda: any(k['title'] == 'Reboot' and k['state'] == 'done' for k in ask('GET', f'devices/{DEV[m]}/tasks')))); t.quiet(600)
            for _ in range(20):
                if not P('#overlay.visible').count(): break
                p.wait_for_timeout(300)
            tab('params'); p.fill('#tab input[type=search]', 'ssid'); t.quiet(700); L = P('#tab .row-line'); ck(f'{n}: search', L.count() >= 2 and all('ssid' in x.lower() or 'nena' in x.lower() for x in L.all_inner_texts()))
            tab('tasks'); ck(f'{n}: the history', all(x in t.text('#tab') for x in ('Create WAN profile isp 2 (pppoe)', 'Done'))); ck(f'{n}: no password in it', 'a b&c' in t.text('#tab'), False)
            for w in (360, 1000): p.set_viewport_size({'width': w, 'height': 900}); ck(f'{n}: fits {w} px', t.wide(), 0)
            p.click('#b-back'); t.quiet()
        # refused by the access point, and one that does not answer
        P('#devs button', has_text='SER1').click(); t.quiet(); P('#tab .part').nth(1).locator('[data-role="channel"]').fill('999'); t.hush(); P('#tab .part').nth(1).get_by_role('button', name='Save').click(); p.wait_for_function("()=>window._said.join().includes('refused')", timeout=20000); ck('refused: the reason in words', 'a value is not allowed' in said())
        procs[1].send_signal(signal.SIGKILL); P('#tab .part').nth(1).locator('[data-role="channel"]').fill('44'); P('#tab .part').nth(1).get_by_role('button', name='Save').click(); p.wait_for_function("()=>window._said.join().includes('reports the next time')", timeout=30000); ck('one that is not there gets it later, and the page says so', True)
        p.click('#b-back'); t.quiet(); t.hush(); p.click('#sw'); t.yes(); t.quiet(); ck('switched off: nothing else on the page', (t.text('#run'), P('#c-devs').is_visible(), P('#c-how').is_visible()), ('Off', False, False))
        ck('no script error', t.errors, []); ck('nothing from outside', t.outside, [])
finally:
    for x in procs: x.kill()
    shutil.rmtree(T, ignore_errors=True)
finish()
