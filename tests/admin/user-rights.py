# the requests of user-rights.test.sh
import sys, os, re, glob, socket, time, json, subprocess
L = sys.argv[1]; ok = bad = 0
ADMIN, USER = 'a1' * 32, 'b2' * 32
TABLE = [l.rstrip('\n') for l in open(L + '/www2/sh/user_perms.txt', encoding='utf-8')]
PAGES = {l[1:].split('|')[0]: l.split('|')[3] for l in TABLE if l[:1] == '@'}                       # page: r or rw
LINES = [(l.split('|') + [''])[:6] for l in TABLE if l and l[0] not in '#@' and l.count('|') >= 4]   # page, r or w, program, method, action, fields

def ck(name, got, want=True):
    global ok, bad
    if got == want: ok += 1
    else: bad += 1; print(f'  FAIL {name}\n       got  {got!r:.400}\n       want {want!r:.300}')
def put(p, t):
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, 'w', encoding='utf-8') as f: f.write(t)
def rd(p):
    try: return open(p, encoding='utf-8', errors='replace').read()
    except OSError: return ''

def send(cgi, qs='', method='GET', body=None, sid=USER, meanwhile=None):
    """a request to the web server: (number, header, answer). meanwhile(): runs when only the first part of the body is sent"""
    b = (body or '').encode(); h = f'{method} /cgi-bin/{cgi}.cgi{"?" + qs if qs else ""} HTTP/1.0\r\nHost: r\r\nCookie: session={sid}\r\n'
    if method == 'POST': h += f'Content-Length: {len(b)}\r\nContent-Type: application/x-www-form-urlencoded\r\n'
    s = socket.create_connection(('127.0.0.1', 8080), timeout=30); o = b''
    if meanwhile: s.sendall(h.encode() + b'\r\n' + b[:3]); waiting(); meanwhile(); s.sendall(b[3:])
    else: s.sendall(h.encode() + b'\r\n' + b)
    try:
        while True:
            d = s.recv(65536)
            if not d: break
            o += d
            if o.endswith(b'\r\n\r\nOK'): break      # complete, but the job that takes the change back later still holds the line
    except (TimeoutError, ConnectionResetError): o += b' <<no end of the answer>>'
    s.close(); o = o.decode('utf-8', 'replace'); head, _, text = o.partition('\r\n\r\n'); m = re.match(r'HTTP/1.\d (\d+)', head)
    return int(m.group(1)) if m else 0, head, text
def waiting():
    """until the program has asked who it is and waits for the rest of the body"""
    end = time.time() + 15; seen = 0
    while time.time() < end and seen < 3:
        n = 0
        for f in glob.glob('/proc/[0-9]*/cmdline'):
            c = rd(f); d = os.path.dirname(f)
            if re.search(r'(^|\0)(dd|head|cat)\0', c) or '.cgi' in c and ') S ' in rd(d + '/stat') and not rd(f'{d}/task/{os.path.basename(d)}/children').strip(): n = 1      # reads with a program, or by itself
        seen = seen + 1 if n else 0; time.sleep(.05)
def kind(r):
    code, head, text = r
    if code == 403 and '"not_allowed"' in text: return 'refused'
    if code == 302 and '/login.html' in head or code in (401, 403): return 'login'
    if code == 0 or code in (404, 500) and not text or '<<no end' in text: return f'broken {code} {text[:80]}'
    return 'yes'
def said_ok(r): return re.search(r'"ok": *true', r[2]) is not None
def logged_in(ago=0):
    now = int(time.time()); put('/tmp/sessions/' + ADMIN, f'{now}\n'); put('/tmp/sessions_user/' + USER, f'{now - ago}\n')
def may(pages, on=1, more=''):
    if isinstance(pages, str): pages = dict(p.split(':') for p in pages.split())
    put(L + '/webuser.conf', f'ENABLED={on}\nNAME=staff\nHASH=$6$x$y\nPERM={" ".join(k + ":" + v for k, v in pages.items())}\n{more}')
def mib(**k):
    for x, v in k.items(): put('/tmp/mib/' + x.replace('__', '.'), str(v))
def m(k): return rd('/tmp/mib/' + k)

# What a request needs besides its action. A new line in user_perms.txt works without an entry here, when its program answers something.
QS = {'wlanbasic': 'band=24&idx=1', 'wlanadvanced': 'band=5&idx=0', 'wlanmac': 'band=5', 'wlanwps': 'band=24', 'portal_img': 'file=logo.png', 'portal_audio': 'file=logo.wav'}
MAC = 'mac=02%3A11%3A22%3A33%3A44%3A55'
BODY = {'reboot': 'confirm=1', 'reboot_sched_set': 'mode=time&tod_time=4%3A00&days=1%2C2', 'portal_set': 'title=Shop&brand=x&footer=y', 'save_ap': 'ssid=Home&disabled=0&live=1', 'save_iface': 'ssid=Guest&disabled=1&live=1',
 'save_security': 'encrypt=4&psk=newpassword1&live=1', 'sta_connect': 'ssid=Up&encrypt=0', 'save_bssid_lock': 'bssid=', 'save_merge': 'enabled=0', 'rb_set': 'on=0', 'save_nodemcu_bind': 'id=1&enabled=0&band=24&iface=0', 'set_enabled': 'band=24&enabled=0',
 'set_pin': 'pin=12345670', 'pin_client': 'band=24&pin=12345670', 'save_bandsteer': 'band_steering=0', 'save_regdomain': 'regdomain=1', 'save_rates': 'supported=4095&basic=15', 'devicelimit': 'maxsta=20', 'setmode': 'band=5&mode=0', 'addmac': 'band=5&' + MAC, 'delmac': 'band=5&idx=0',
 'disconnect': 'iface=wlan0&' + MAC, 'lan_ip_save': 'ip=192.168.1.1&subnet=255.255.255.0', 'lan_opts_save': 'igmp=1', 'dhcp_mode_save': 'mode=2', 'bridge_save': 'age=300&stp=0', 'loop_save': 'on=0', 'set_cap': 'cap=1', 'add': 'domain=bad.example', 'del': 'idx=0',
 'dhcp_save': 'pool_start=192.168.1.10&pool_end=192.168.1.200&mask=255.255.255.0&gateway=192.168.1.1&lease=86400&domain=home&dns_opt=0', 'timezone_settings': 'tz=PST-8', 'kick': MAC, 'add_time': MAC + '&minutes=5', 'remove_time': MAC + '&minutes=1',
 'create_session': MAC + '&minutes=5', 'remove_user': MAC, 'add_data': MAC + '&mb=5', 'remove_data': MAC + '&mb=1', 'voucher_add': 'code=ABC123&duration=60', 'voucher_del': 'code=ABC123', 'whitelist_add': MAC, 'whitelist_del': MAC, 'income_reset': 'which=daily',
 'nodemcu_edit': 'title=Slot&mac=021122334499&psk=********&enabled=1&id=1', 'nodemcu_add': 'title=Two&mac=021122334488&psk=abcdef123&enabled=1', 'nodemcu_del': 'id=9', 'dhcp_set': 'gateway=10.0.0.1&dhcp_start=10.0.0.20&dhcp_end=10.0.0.250&dns=1.1.1.1&bits=24',
 'ifaces_set': 'hotspot_interfaces=wlan1&portal_port=80', 'portal_theme_set': 'theme=default'}
FIELD = {'coin_rates': '1%3A10', 'global_rate': '50mbit', 'port': '1', 'power': 'enable', 'speed': 'auto', 'confirm': '1', 'mode': 'none'}
def request(l):
    page, _, cgi, method, act, fields = l; q = '&'.join(x for x in ('' if act == '-' else 'action=' + act, QS.get(cgi, '')) if x)
    if method == 'GET': return cgi, q, method, None
    if fields and act not in BODY: return cgi, q, method, '&'.join(f'{f}={FIELD[f]}' for f in fields.split(',') if f in FIELD)
    return cgi, q, method, BODY.get(act, 'mimo=0&txbf=0&live=1' if cgi == 'wlanadvanced' else 'enabled=1')

W24, W5 = 'WLAN1_MBSSIB_TBL', 'WLAN_MBSSIB_TBL'
def seed():
    """the router's settings. Everything secret has the same word in it, so it can be found in an answer"""
    subprocess.run('rm -rf /tmp/mib /tmp/*pending* /tmp/*revert*', shell=True)
    mib(SUSER_NAME='bossadmin', SUSER_PASSWORD='S3CRETadmin', GPON_SN='S3CRETgpon', WSC_PIN='12345670', HW_SERIAL_NO='SN1', ELAN_MAC_ADDR='0011223344ff', LAN_IP_ADDR='192.168.1.1', LAN_SUBNET='255.255.255.0', DHCP_MODE=2,
        LAN_DHCP_POOL_START='192.168.1.10', LAN_DHCP_POOL_END='192.168.1.200', LAN_DHCP_GATEWAY='192.168.1.1', PON_MODE=1)
    for t in (W5, W24):
        for i in range(6): mib(**{f'{t}__{i}__{k}': v for k, v in dict(ssid=f'net{i}', wpaPSK='S3CRETwpa', wscPsk='S3CRETwpa', encrypt=4, wpaAuth=2, wep64Key1='S3CRETwep', rsPassword='S3CRETrad', rs2Password='S3CRETrad', rsIpAddr='1.2.3.4', wlanDisabled=0 if i == 0 else 1).items()})
    g = 'COIN_PSK="S3CRETcoin"\nNODEMCU_IP="10.0.0.2"\nNODEMCU_MAC="021122334499"\nNODEMCU_PORT="8080"\nNODEMCU_1_TITLE="Coin Slot"\nNODEMCU_1_ENABLED="1"\nPORTAL_IP="10.0.0.1"\nPORTAL_PORT="80"\nHOTSPOT_BR="br1"\nCOIN_RATES="1:10"\nDHCP_START="20"\nDHCP_END="250"\n'
    put(L + '/globals.env', g); put('/tmp/coin_config.env', g); hotspot('wlan1'); D = L + '/hotspot_data/'
    put(D + 'nodemcus_extra.txt', '2|Second|10.0.0.3|0211223344aa|8080|S3CRETextra|1\n'); put(D + 'users.txt', '02:11:22:33:44:55 paused 600 600 10m\n'); put(D + 'vouchers.txt', 'ABC999 60\n'); put('/tmp/active_sessions.txt', '')
    put(L + '/hotspot/img/logo.png', 'png'); put(L + '/hotspot/audio/logo.wav', 'x'); put(SYNC, '1|0|24|0\n')
    if os.path.exists(L + '/reboot_sched.conf'): os.unlink(L + '/reboot_sched.conf')
    logged_in()
SYNC = L + '/www2/data/nodemcu_ifaces.txt'
def hotspot(ifaces, enabled=1, running=1):
    for f in (L + '/globals.env', '/tmp/coin_config.env'): put(f, re.sub(r'(?m)^HOTSPOT_(INTERFACES|ENABLED)=.*\n', '', rd(f)) + f'HOTSPOT_INTERFACES="{ifaces}"\nHOTSPOT_ENABLED="{enabled}"\n')
    try: os.kill(int(rd('/tmp/hotspot_watchdog.pid')), 9)
    except (ValueError, OSError): pass
    if running: put('/tmp/hotspot_watchdog.pid', str(subprocess.Popen(['sleep', '900']).pid) + '\n')
    elif os.path.exists('/tmp/hotspot_watchdog.pid'): os.unlink('/tmp/hotspot_watchdog.pid')
ONLY_LOOKS = re.compile(r'(?m)^(nv|diag|logger|ip (-o|-s|addr|link)|arp|ebtables --version|wlanapply check|route -n|sysconf get).*\n')
def everything():
    r = {f: rd(f) for f in glob.glob('/tmp/mib/*') + glob.glob(L + '/hotspot_data/*') + [L + '/globals.env', '/tmp/coin_config.env', SYNC, L + '/reboot_sched.conf', L + '/www2/sh/startup.sh'] if os.path.isfile(f)}
    r['programs that were started'] = ONLY_LOOKS.sub('', rd('/tmp/calls')); return r
def nothing_changed(name, f):
    a = everything(); f(); b = everything(); ck(name, [k for k in {**a, **b} if a.get(k) != b.get(k)], [])

t0 = time.time(); seed(); put('/tmp/calls', '')
def step(t): print(f'- {t}' + (f' ({time.time() - t0:.0f} s)' if '-v' in sys.argv else ''))

step('every line of user_perms.txt: refused without the page, and with "view only" when it changes something')
ck('user_perms.txt has pages and lines', len(PAGES) > 20 and len(LINES) > 100)
why = ' '.join(l for l in TABLE if l[:1] == '#')      # "Not here on purpose": what a page asks and only the admin gets is named there
for page in PAGES:
    html = rd(f'{L}/www2/{page}.html'); mine = [l for l in LINES if l[0] == page]; have = {l[4] for l in LINES if l[0] in (page, 'common')}; asks = set(re.findall(r'[?&]action=([a-z_0-9]+)', html))
    for cgi in set(re.findall(r'/cgi-bin/(\w+)\.cgi', html)): asks |= {a for a in re.findall(r'action=([a-z0-9]+_[a-z_0-9]+)', rd(f'{L}/www2/cgi-bin/{cgi}.cgi')) if re.search(f"""['"=]{a}['"&]""", html)}
    ck(f'{page}.html asks something that user_perms.txt neither allows nor names under "Not here on purpose"', sorted(a for a in asks - have if not re.search(rf'\b{a}\b', why)), [])
    ck(f'user_perms.txt allows something for {page} that the page does not ask', [l[2:5] for l in mine if l[2] + '.cgi' not in html or l[4] != '-' and not re.search(rf'\b{l[4]}\b', html)], [])
    ck(f'user_perms.txt: a request of {page} that changes something needs w', [l[2:5] for l in mine if l[1] == 'r' and l[3] != 'GET'], [])
def refusals():
    asked = {}
    for l in LINES: asked.setdefault(tuple(l[2:5]), []).append(l)
    for key, who in asked.items():
        if any(l[0] == 'common' for l in who): continue
        rq = request(who[0]); name = ' '.join(key)
        # the user has every other page to change, and on the pages with this line only what is not enough for it
        p = {k: 'w' for k in PAGES}
        for l in who:
            if l[1] == 'w': p[l[0]] = 'r'
        for l in who:
            if l[1] == 'r': p.pop(l[0], None)
        may(p); ck(f'{name}: the user has every page but {", ".join(l[0] for l in who)} (or only to look at): has to be refused', kind(send(*rq)), 'refused')
nothing_changed('the refused requests must not change anything', refusals)

step('what is not in user_perms.txt is refused, with every page there is')
def rest():
    may({k: 'w' for k in PAGES}); given = {(l[2], l[4]) for l in LINES}; free = {'auth', 'check_auth', 'logout', 'check_lockout', 'webuser', 'pwreset'}; n = 0
    for f in sorted(os.listdir(L + '/www2/cgi-bin')):
        cgi = f[:-4]; s = rd(L + '/www2/cgi-bin/' + f)
        if cgi in free or not f.endswith('.cgi'): continue
        for a in [''] + sorted(set(re.findall(r'action=([a-z_0-9]+)', s))):
            if (cgi, a or '-') in given: continue
            for method in ('GET', 'POST'):
                r = send(cgi, 'action=' + a if a else '', method, 'on=0' if method == 'POST' else None); n += 1; ck(f'{cgi}.cgi {method} {a or "without an action"}: only the admin may do this', kind(r) in ('refused', 'login') and not said_ok(r))
    ck('programs that only the admin has were found', n > 60)
    ck('the switch of the password reset is the admin\'s', said_ok(send('pwreset', 'action=cfg_set', 'POST', 'on=0')), False)
nothing_changed('these requests must not change anything', rest)

step('every line: works with the page, tells no secret, and the 10 minutes start again')
SECRET = re.compile('S3CRET[a-z]*|bossadmin')
for l in LINES:
    if l[0] == 'common': continue
    page, lev, cgi, method, act, _ = l; name = f'{page}: {cgi} {method} {act}'; logged_in(300); may({page: lev}); r = send(*request(l)); ck(f'{name}: the user has this page, it has to work', kind(r), 'yes')
    if not cgi.startswith('portal_'): ck(f'{name}: a request keeps the login alive', int(rd('/tmp/sessions_user/' + USER) or 0) > time.time() - 100)
    if lev == 'r':
        ck(f'{name}: the answer has a password or key in it', sorted(set(SECRET.findall(r[2]))), [])
        if r[2][:1] in ('{', '['):
            try: json.loads(r[2])
            except ValueError as e: ck(f'{name}: the answer is not valid JSON', str(e), '')
seed()

step('switched off, logged out, new settings: at once')
def off(): may('domainblk:w', on=0)
may('domainblk:w'); ck('domain list', kind(send('domainblk', 'action=list')), 'yes'); off(); ck('switched off: to the login page', kind(send('domainblk', 'action=list')), 'login')
may('domainblk:w'); logged_in(700); ck('after 10 minutes: to the login page', kind(send('domainblk', 'action=list')), 'login'); logged_in(700); ck('the same when the page is not allowed', kind(send('lme', 'action=arp_table')), 'login')
logged_in(); may('domainblk:w', more='GEN=0123456789abcdef\n'); ck('a login from before the last change of the settings', kind(send('domainblk', 'action=list')), 'login'); may('domainblk:w', more=f'GEN={USER[:16]}\n'); ck('a login of now', kind(send('domainblk', 'action=list')), 'yes')
for cgi, q, p, b in (('domainblk', 'action=add', 'domainblk', 'domain=bad.example'), ('wlanbasic', 'action=save_ap&band=24', 'wlanbasic', 'ssid=net0&disabled=0&live=1'), ('hotspot', 'action=whitelist_add', 'hotspot-whitelist', MAC), ('lme', 'action=reboot_sched_set', 'reboot', 'mode=none')):
    logged_in(); may({p: 'w'}); ck(f'{cgi}.cgi {q}: switched off while the request is on its way', kind(send(cgi, q, 'POST', b, meanwhile=lambda: may({p: 'w'}, on=0))), 'refused')
logged_in(); may('domainblk:w'); ck('a slow request of a user who is still on works', kind(send('domainblk', 'action=add', 'POST', 'domain=slow.example', meanwhile=lambda: 0)), 'yes')

step('Controls, Internet Rates and Reboot: each page only its own settings')
seed(); may('hotspot:w'); P = lambda q, b, sid=USER: send('hotspot', 'action=' + q, 'POST', b, sid)
ck('Controls does not set the rates', kind(P('config_set', 'coin_rates=1:9999')), 'refused'); ck('nor the key of the coin slot', kind(P('config_set', 'coin_psk=mine12345')), 'refused'); ck('Telnet, SSH and FTP stay with the admin', kind(P('router_access_set', 'service=ssh&enabled=0')), 'refused')
may('hotspot-rates:w'); ck('Internet Rates does not set the speed', kind(P('config_set', 'global_rate=9mbit')), 'refused'); ck('Internet Rates sets the rates', (kind(P('config_set', 'coin_rates=1%3A11')), 'COIN_RATES="1:11"' in rd(L + '/globals.env')), ('yes', True))
may('hotspot:w hotspot-rates:w'); ck('with both pages both at once', kind(P('config_set', 'coin_rates=1%3A12&global_rate=40mbit')), 'yes')
may('reboot:w'); S = lambda v: send('lme', 'action=reboot_sched_set', 'POST', 'mode=uptime&uptime_secs=' + v)[0]; ck('a restart more often than every hour is refused', [S(v) for v in ('60', '3599', '0', '99999999999999999999')], [400] * 4); ck('every hour is fine', S('3600'), 200)
may('lan:w'); d = 'pool_start=192.168.1.10&pool_end=192.168.1.200&mask=255.255.255.0&gateway=192.168.1.1&lease=86400&dns_opt=0&domain='; ck('LAN domain: only letters, numbers, dots and dashes', [send('lme', 'action=dhcp_save', 'POST', d + x)[0] for x in ('a%24b', 'home.lan')], [400, 200])

step('what a page shows of the others')
def J(cgi, q, sid=USER): return json.loads(send(cgi, q, sid=sid)[2])
seed(); c = lambda sid=USER: J('hotspot', 'action=config_get', sid); a = c(ADMIN); ck('the admin sees the coin slot\'s key', a['coin_psk'], 'S3CRETcoin')
may('hotspot-vouchers:r'); ck('Vouchers gets no settings of other pages', [k for k in ('coin_rates', 'global_rate', 'nodemcu_ip', 'coin_psk', 'portal_ip') if c().get(k)], [])
may('hotspot:r'); u = c(); ck('Controls gets its settings, without the coin slot', ('global_rate' in u, u.get('coin_psk') or u.get('nodemcu_mac') or u.get('nodemcu_ip')), (True, ''))
may('wlansecurity:w'); ck('Security, to change: sees the WiFi password', 'S3CRETwpa' in send('wlanbasic', 'action=status&band=24')[2]); may('wlansecurity:r'); ck('Security, only to look at: does not', 'S3CRETwpa' in send('wlanbasic', 'action=status&band=24')[2], False)
may('wlanwps:r'); x = J('wlanwps', 'action=status&band=24')['pin']; may('wlanwps:w'); ck('WPS PIN: only for who may change it', (x, J('wlanwps', 'action=status&band=24')['pin']), ('', '12345670'))
may('index:r'); x = J('hotspot', 'action=hotspot_stats')['income']; may('index:r hotspot-income:r'); ck('income on Home only together with the Income page', (x, J('hotspot', 'action=hotspot_stats')['income'] is not None), (None, True))

step('NodeMCUs: the key stays hidden, and stays the same')
keys = lambda sid=USER: [n['psk'] for n in J('hotspot', 'action=nodemcus_get', sid)['nodemcus']]
may('hotspot-nodemcus:r'); ck('only to look at: no key', keys(), ['', '']); may('hotspot-nodemcus:w'); ck('to change: stars', keys(), ['********'] * 2)
for i, mac in ((1, '021122334499'), (2, '0211223344aa')): ck(f'unit {i}: saved with the stars', said_ok(P('nodemcu_edit', f'title=T{i}&mac={mac}&psk=********&enabled=1&id={i}')))
ck('the keys are the ones from before', keys(ADMIN), ['S3CRETcoin', 'S3CRETextra']); P('nodemcu_edit', 'title=a&mac=0211223344aa&psk=newkey123&enabled=1&id=2'); ck('a new key is stored', keys(ADMIN)[1], 'newkey123')
P('nodemcu_edit', 'title=%3Cb%3Ex%3C%2Fb%3E&mac=0211223344aa&psk=********&enabled=1&id=2'); ck('no HTML in the title that the admin sees', re.search('[<>]', J('hotspot', 'action=nodemcus_get', ADMIN)['nodemcus'][1]['title']), None)
sync = lambda: [l for l in rd(SYNC).splitlines() if l.startswith('1|')]; e = 'title=T&mac=%s&psk=********&enabled=1&id=1'
put(SYNC, '1|1|24|0\n'); P('nodemcu_edit', e % '021122334499'); ck('another title: the coin slot still gets a new WiFi password by itself', sync(), ['1|1|24|0']); P('nodemcu_edit', e % '02112233AA01'); ck('another board (MAC): it does not get the WiFi password by itself', sync(), ['1|0|24|0'])
put(SYNC, '1|1|24|0\n'); P('nodemcu_edit', e.replace('********', 'newkey12345') % '02112233AA03', ADMIN); ck('when the admin does it: it does', sync(), ['1|1|24|0'])

step('WiFi Basic without Security: no open WiFi in the home network, and the coin slot keeps its connection')
seed(); B = lambda q, b, sid=USER: send('wlanbasic', q, 'POST', b, sid)[0]; ap = lambda n='net0', mode=0, sid=USER, off=0: B('action=save_ap&band=24', f'ssid={n}&disabled={off}&live=1&wlanMode={mode}', sid); done = lambda sid=USER: send('wlanbasic', 'action=confirm&band=24', sid=sid)
mib(**{W24 + '__0__wlanMode': 0}); put(SYNC, '1|1|24|0\n'); may('wlanbasic:w'); ck('new name for the WiFi (with a password) that the coin slot uses: refused, the name stays', (ap('Other'), m(W24 + '.0.ssid')), (403, 'net0')); ck('the same name again is fine', ap(), 200); done()
ck('the coin slot can\'t be tied to another WiFi', (B('action=save_nodemcu_bind', 'id=1&enabled=1&band=5&iface=0'), rd(SYNC)), (403, '1|1|24|0\n')); put(SYNC, '1|0|24|0\n')
ck('a new name when no coin slot is concerned', (ap('Other'), m(W24 + '.0.ssid')), (200, 'Other')); done(); ck('repeater mode needs Security', (ap('Other', 1), m(W24 + '.0.wlanMode')), (403, '0')); ck('the admin can', ap('Other', 1, ADMIN), 200); done(ADMIN)
ck('Unified SSID copies the password: needs Security', B('action=save_merge', 'enabled=1&iface24=1&iface5=0'), 403); ck('switching it off does not', B('action=save_merge', 'enabled=0&iface24=0&iface5=0'), 200)
seed(); on = lambda i, sid=USER: B(f'action=save_iface&band=24&idx={i}', 'ssid=&disabled=0&live=1', sid); mib(**{W24 + '__1__encrypt': 0, W24 + '__2__encrypt': 0}); hotspot('wlan1-vap0')
ck('switch on an open WiFi of the home network: refused', (on(2), m(W24 + '.2.wlanDisabled')), (403, '1')); ck('one with a password works', on(3), 200); ck('the open WiFi of the hotspot works', on(1), 200)
mib(**{W24 + '__1__wlanDisabled': 1}); hotspot('wlan1-vap0', running=0); ck('while the hotspot does not run its open WiFi is refused', on(1), 403); hotspot('wlan1-vap0'); may('wlanbasic:w wlansecurity:w'); ck('with Security the open one works', on(2), 200)
for pages, left in (('wlanbasic:w', ['wsec24_pending']), ('wlansecurity:w', ['wbasic24_pending']), ('wlanbasic:w wlansecurity:w', [])):
    for f in ('wbasic24_pending', 'wsec24_pending'): put('/tmp/' + f, 'x')
    may(pages); done(); ck(f'"keep the change" with {pages}: only the change of an own page', [f for f in ('wbasic24_pending', 'wsec24_pending') if os.path.exists('/tmp/' + f)], left)

step('the hotspot\'s open WiFi can\'t become a free one')
seed(); G = L + '/globals.env'; mib(**{W24 + '__1__encrypt': 0, W24 + '__1__wlanDisabled': 0}); hotspot('wlan1-vap0 wlan1'); may('hotspot-ifaces:w'); I = lambda v, sid=USER: P('ifaces_set', 'hotspot_interfaces=' + v.replace(' ', '+') + '&portal_port=80', sid)
ck('taking it out of the hotspot needs Security', (said_ok(I('wlan1')), 'wlan1-vap0 wlan1' in rd(G)), (False, True)); ck('one with a password can go', said_ok(I('wlan1-vap0'))); hotspot('wlan1-vap0 wlan1'); ck('the admin can take it out', said_ok(I('wlan1', ADMIN)))
hotspot('wlan1-vap0 wlan1'); x = rd(G); ck('the internet port, the bridge or a name that does not exist can\'t be added', [said_ok(I('wlan1-vap0 wlan1 ' + n)) for n in ('nas0_0', 'br0', 'ppp0', 'nosuch9')] + [rd(G) == x], [False] * 4 + [True])
may('hotspot:w'); ck('stopping the hotspot with it needs Security', (said_ok(P('hotspot_stop', '')), 'HOTSPOT_ENABLED="1"' in rd(G)), (False, True)); mib(**{W24 + '__1__encrypt': 4}); ck('when all have a password it stops', said_ok(P('hotspot_stop', '')))
mib(**{W24 + '__1__encrypt': 0}); hotspot('wlan1-vap0'); may('hotspot:w wlansecurity:w'); ck('with Security it stops', said_ok(P('hotspot_stop', '')))

print(f'RESULT {ok} ok, {bad} failed'); sys.exit(bool(bad))
