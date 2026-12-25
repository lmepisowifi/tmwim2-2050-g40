#!/usr/bin/env python3
# What an owner types on the Hotspot pages arrives at the router as typed: Controls, Internet Rates, Vouchers (also many at once, print, download), Sessions, Portal.
# A refusal is shown and what was typed stays; a double click sends once.
import sys, os; sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'lib')); from pages import *
NO = {'ok': False, 'error': 'made_up_refusal'}
with chrome() as b:
    # ── Hotspot Controls: the five Save buttons, the switches ──
    with part('Hotspot Controls'):
        t = Admin(b, 'hotspot.html', {'hotspot/config_set': {'ok': True}, 'hotspot/qos_apply': {'ok': True}}); p = t.p
        ck('Controls: a speed limit with a decimal point is shown as it is stored', p.input_value('#r-user-val'), '1.5')
        t.save('Controls, speed limits', {'#r-global-val': '80', '#r-user-val': '2.5'}, 'button[onclick="saveRates()"]', 'hotspot/config_set', dict(global_rate='80mbit', per_user_rate='2.5mbit', unauth_rate='1000kbit'), NO)
        t.save('Controls, sessions', {'#r-inactivity': '600'}, 'button[onclick="saveSessionSettings()"]', 'hotspot/config_set', dict(inactivity_timeout='600', auto_pause_enabled='1', auto_resume_enabled='0'), NO)
        t.save('Controls, coin slot', {'#c-coin-timeout': '45', '#c-strike-threshold': '5', '#c-cooldown': '90'}, 'button[onclick="saveCoin()"]', 'hotspot/config_set', dict(coin_timeout='45', coin_strike_threshold='5', coin_cooldown='90'), NO)
        t.save('Controls, vouchers', {'#v-strike-threshold': '4', '#v-cooldown': '30'}, 'button[onclick="saveVoucherStrike()"]', 'hotspot/config_set', dict(voucher_strike_threshold='4', voucher_cooldown='30'), NO)
        t.answers['hotspot/free_wifi_set'] = dict(ok=True, free_wifi_minutes='20', free_wifi_cooldown='1440', free_wifi_expiry_mode='none', free_wifi_expiry_minutes='60')
        t.save('Controls, Free WiFi', {'#fw-minutes': '20'}, 'button[onclick="saveFreeWifi()"]', 'hotspot/free_wifi_set', dict(minutes='20', cooldown='1440', expiry_mode='none'), dict(ok=False, error='bad_minutes'))
        for sw, act, field in (('coin-toggle', 'coin_toggle', 'coin_on'), ('voucher-toggle', 'voucher_toggle', 'voucher_on'), ('at-toggle', 'anti_tether_set', 'anti_tether'), ('pob-toggle', 'pause_on_boot_set', 'pause_on_boot')):
            on = lambda: p.evaluate('i=>document.getElementById(i).classList.contains("on")', sw); was = on(); t.posts.clear()
            t.answers['hotspot/' + act] = NO; p.click('#' + sw); t.quiet(120); ck(f'Controls, switch {sw}: refused by the router, so it shows the old state', on(), was)
            t.posts.clear(); t.answers['hotspot/' + act] = {'ok': True, field: not was}; p.click('#' + sw); t.quiet(120); ck(f'Controls, switch {sw}: sent once, and it shows the new state', ([k for k, _ in t.posts], on()), (['hotspot/' + act], not was))
        ck('Controls: no script error', t.errors, []); t.close()

    # ── Internet Rates: both kinds, one never touches the other ──
    with part('Internet Rates'):
        t = Admin(b, 'hotspot-rates.html', {'hotspot/config_set': {'ok': True}}); p = t.p; row = lambda s, i: p.locator(f'#{s}-rate-rows .coin-rate-entry').nth(i)
        ck('Rates: every stored rate has its row', (p.locator('#coin-rate-rows .coin-rate-entry').count(), p.locator('#data-rate-rows .coin-rate-entry').count()), (3, 2))
        def time_row(): row('coin', 0).locator('.cr-peso').fill('2'); row('coin', 0).locator('.cr-hours').fill('1'); row('coin', 0).locator('.cr-mins').fill('30')
        t.save('Rates, time', time_row, 'button[onclick="saveRates(\'time\')"]', 'hotspot/config_set', dict(coin_rates='2:90:0 5:90:0 10:210:1440'), NO, still=lambda: row('coin', 0).locator('.cr-peso').input_value() == '2', only=True)
        t.hush(); row('coin', 0).locator('.cr-hours').fill('1.5'); t.posts.clear(); p.click('button[onclick="saveRates(\'time\')"]'); t.quiet(120); ck('Rates: 1.5 hours is not a whole number: nothing is sent, and the page says why', (t.posts, 'whole' in t.said()), ([], True))
        p.click('#tab-data'); t.save('Rates, data', lambda: row('data', 0).locator('.cr-peso').fill('6'), 'button[onclick="saveRates(\'data\')"]', 'hotspot/config_set', dict(data_rates='6:500:0 10:1500:1440'), NO, still=lambda: row('data', 0).locator('.cr-peso').input_value() == '6', only=True)
        ck('Rates: no script error', t.errors, []); t.close()

    # ── Vouchers: the router keeps a list here ──
    with part('Vouchers'):
        V = answers()['hotspot/vouchers_get']['vouchers']; say = []
        def add(f, codes):
            if say: return dict(ok=False, error=say.pop(0))
            V.extend(dict(code=c, duration=int(f.get('duration') or 0), type=f.get('type', 'time'), **({'validity_min': int(f['validity'])} if 'validity' in f else {})) for c in codes); return dict(ok=True, added=len(codes), code=codes[0])
        def gone(f): n = len(V); V[:] = [v for v in V if v['code'] not in f['codes'].split(',')]; return dict(ok=True, deleted=n - len(V))
        t = Admin(b, 'hotspot-vouchers.html', {'hotspot/vouchers_get': lambda f: dict(ok=True, vouchers=V), 'hotspot/voucher_add': lambda f: add(f, [f['code']]), 'hotspot/voucher_bulk': lambda f: add(f, f['codes'].split(',')), 'hotspot/vouchers_delete': gone}, init='window.print=()=>{window.printed=(window.printed||0)+1}'); p = t.p
        items = lambda: p.locator('.v-item').count(); ck('Vouchers: the list', items(), 5)
        p.fill('#v-code', 'myown'); p.fill('#v-duration', '2'); p.dblclick('#v-add-btn'); t.quiet(); ck('Vouchers: an own code, double click: one voucher', t.posts, [('hotspot/voucher_add', {'code': 'MYOWN', 'duration': '120'})])
        t.posts.clear(); p.locator('#gen-time button').nth(1).dblclick(); t.quiet(); ck('Vouchers: double click on a quick amount: one voucher with a random code', [(k, f['duration'], bool(re.fullmatch('[A-Z0-9]{6,12}', f['code']))) for k, f in t.posts], [('hotspot/voucher_add', '1800', True)])
        t.hush(); say.append('exists'); p.fill('#v-code', 'TWICE'); p.fill('#v-duration', '7'); p.click('#v-add-btn'); t.quiet(); ck('Vouchers: a refusal is shown, what was typed stays', ('exist' in t.said(), p.input_value('#v-code').upper(), p.input_value('#v-duration')), (True, 'TWICE', '7'))
        n = len(V); t.posts.clear(); p.fill('#v-code', 'sari'); p.fill('#v-qty', '60'); p.fill('#v-duration', '30'); p.fill('#v-validity', '1440'); p.dblclick('#v-add-btn'); p.wait_for_selector('#v-out', state='visible'); t.quiet()
        F = t.posts[0][1] if t.posts else {}; C = F.get('codes', '').split(','); ck('Vouchers: 60 at once, double click: 60 different codes with the wanted beginning, time and limit', (len(t.posts), t.posts[0][0], len(set(C)), all(re.fullmatch('SARI[A-Z0-9]{4,12}', c) for c in C), F['n'], F['duration'], F['validity']), (1, 'hotspot/voucher_bulk', 60, True, '60', '1800', '1440'))
        ck('Vouchers: just the new ones are shown, ready to print', items(), 60); p.fill('#o-price', '5'); p.click('#o-print'); S = p.locator('#print-area .slip'); T = p.evaluate("document.querySelector('#print-area .slip').textContent")
        ck('Vouchers: printed once, one slip per voucher, with shop, code and price', (p.evaluate('window.printed'), S.count(), "Aling Nena's <Net> & Co" in T, C[0] in T, '₱5' in T), (1, 60, True, True, True))
        p.emulate_media(media='print'); ck('Vouchers: only the slips are on the paper', p.evaluate("[...document.body.children].filter(e=>getComputedStyle(e).display!='none'&&e.offsetHeight).map(e=>e.id)"), ['print-area']); p.emulate_media(media='screen')
        t.pick('#v-show', 'all'); got = {}
        for kind in ('csv', 'txt'):
            with p.expect_download() as d: p.click(f'button[onclick="download(\'{kind}\')"]')
            got[kind] = open(d.value.path(), encoding='utf-8', newline='').read()
        L = got['csv'].strip().split('\r\n'); ck('Vouchers, for Excel: a line for each usable voucher and a head, codes that look like a number stay a text, the name is whole', (len(L), '"=""2345E678"""' in got['csv'], '"=""01234567"""' in got['csv'], '"DATA0001","Data"' in got['csv'], 'BROKEN' in got['csv'], 'Piso WiFi or Piso WiFi 5G' in L[1]), (len(V), True, True, True, False, True))
        ck('Vouchers, as text: a line for each usable voucher', (len(got['txt'].strip().split('\r\n')), all(c in got['txt'] for c in C)), (len(V) - 1, True))
        t.pick('#v-show', 'new'); p.click('#v-delall'); t.yes(); ck('Vouchers: deleting what is shown leaves the rest', (len(V), items()), (n, n))
        for q, c in (('0', ''), ('501', ''), ('2.5', ''), ('5', 'TOOLONGX'), ('5', 'A-B')): t.posts.clear(); p.fill('#v-qty', q); p.fill('#v-code', c); p.fill('#v-duration', '5'); p.click('#v-add-btn'); t.quiet(60); ck(f'Vouchers: how many "{q}", beginning "{c}": nothing is sent', t.posts, [])
        p.fill('#v-code', ''); p.fill('#v-qty', '5'); t.hush(); say.append('too_many'); p.click('#v-add-btn'); t.quiet(); ck('Vouchers: many at once refused: said, what was typed stays', ('5,000' in t.said(), p.input_value('#v-qty'), p.input_value('#v-duration')), (True, '5', '5'))
        # the answer gets lost after the router has stored them
        p.fill('#v-qty', '3'); p.fill('#v-code', 'LOST'); p.fill('#v-duration', '5'); n = len(V); t.answers['hotspot/voucher_bulk'] = lambda f: (add(f, f['codes'].split(',')), FAIL)[1]; t.hush(); p.click('#v-add-btn'); t.quiet()
        ck('Vouchers: stored, but the answer is lost: it looks at the list, and nobody makes them twice', (len(V) - n, '3 vouchers added' in t.said(), items()), (3, True, 3)); t.answers['hotspot/voucher_bulk'] = lambda f: FAIL; p.fill('#v-qty', '3'); p.fill('#v-duration', '5'); t.hush(); p.click('#v-add-btn'); t.quiet(); ck('Vouchers: no answer, and nothing stored', ('did not answer' in t.said(), len(V) - n), (True, 3))
        V.extend([dict(code='BIG1', duration=0, type='data', amount_mb=1000), dict(code='BIG2', duration=0, type='data', amount_mb=1024), dict(code='BIG3', duration=0, type='data', amount_mb=1500)]); t.open('hotspot-vouchers.html'); K = p.locator('#v-show option').all_inner_texts()
        ck('Vouchers: 1000 MB and 1024 MB are two kinds', [any(k.startswith(x + ' data (1)') for k in K) for x in ('1 GB', '1024 MB', '1.5 GB')], [True, True, True])
        ck('Vouchers: no script error', t.errors, []); t.close()

    # ── Sessions ──
    with part('Sessions'):
        t = Admin(b, 'hotspot-sessions.html', {'hotspot/' + a: dict(ok=True, mac=MAC(1), added=60, removed=60) for a in ('add_time', 'remove_time', 'kick', 'remove_user', 'create_session', 'add_data', 'remove_data')}); p = t.p
        def menu(mac, item): p.locator('.sess-card', has_text=mac).locator('.sc-menu').click(); p.locator(f'#sess-menu [data-k="{item}"]').click()
        ck('Sessions: every customer is listed', p.locator('.sess-card').count(), 4)
        menu(MAC(1), 'addtime'); p.locator('#timeModal.show').wait_for(); p.fill('#tm-days', '0'); p.fill('#tm-hours', '1'); p.fill('#tm-minutes', '15'); t.hush(); t.answers['hotspot/add_time'] = NO; p.wait_for_timeout(350); t.posts.clear(); p.click('#tm-confirm'); t.quiet(120); ck('Sessions: more time refused by the router: said', t.said() != '', True)
        if not p.locator('#timeModal.show').count(): menu(MAC(1), 'addtime'); p.locator('#timeModal.show').wait_for(); p.wait_for_timeout(350); p.fill('#tm-hours', '1'); p.fill('#tm-minutes', '15')
        t.answers['hotspot/add_time'] = dict(ok=True, mac=MAC(1), added=4500); t.posts.clear(); p.dblclick('#tm-confirm'); t.quiet(); ck('Sessions: 1 h 15 min for one customer, double click: once, for the right one', [(k, f.get('mac'), sorted(v for x, v in f.items() if x != 'mac')) for k, f in t.posts], [('hotspot/add_time', MAC(1), ['75'])]); p.locator('#timeModal').wait_for(state='hidden')
        t.answers['hotspot/add_data'] = dict(ok=True, mac=MAC(2), added_bytes=250000000); menu(MAC(2), 'adddata'); p.locator('#dataModal.show').wait_for(); p.wait_for_timeout(350); p.fill('#dm-amount', '250'); t.posts.clear(); p.dblclick('#dm-confirm'); t.quiet(); ck('Sessions: 250 MB for one customer, double click: once', t.posts, [('hotspot/add_data', {'mac': MAC(2), 'mb': '250'})]); p.locator('#dataModal').wait_for(state='hidden')
        for item, act in (('kick', 'kick'), ('remove', 'remove')):
            key = 'hotspot/' + act; t.posts.clear(); menu(MAC(1), item); ck(f'Sessions, {item}: it asks before it sends', t.posts, []); t.yes(); ck(f'Sessions, {item}: sent for that customer only', [f.get('mac') for _, f in t.posts], [MAC(1)])
        p.click('#hdr-menu-btn'); p.locator('#sess-menu [data-k="add"]').click(); p.locator('#createModal.show').wait_for(); p.wait_for_timeout(350); p.fill('#cs-mac', 'AA-BB-CC-00-00-77'); p.fill('#cs-hours', '2'); t.hush(); t.answers['hotspot/create_session'] = dict(ok=False, error='session_exists'); p.click('#cs-confirm'); t.quiet(120); ck('Sessions, a new user refused: the page says why', 'already exists' in t.said() or 'already exists' in t.text('#createModal'), True)
        t.answers['hotspot/create_session'] = {'ok': True, 'mac': MAC(0x77)}
        if not p.locator('#createModal.show').count(): p.click('#hdr-menu-btn'); p.locator('#sess-menu [data-k="add"]').click(); p.locator('#createModal.show').wait_for(); p.wait_for_timeout(350); p.fill('#cs-mac', 'AA-BB-CC-00-00-77'); p.fill('#cs-hours', '2')
        t.posts.clear(); p.dblclick('#cs-confirm'); t.quiet(); ck('Sessions, a new user, double click: once, with the address as the router writes it and 120 minutes', [(k, f.get('mac'), '120' in f.values()) for k, f in t.posts], [('hotspot/create_session', MAC(0x77), True)])
        ck('Sessions: no script error', t.errors, []); t.close()

    # ── Portal ──
    with part('Portal'):
        odd = 'Más "Net" & Co = 100% + \\o/ <b>'
        t = Admin(b, 'hotspot-portal.html', {'hotspot/portal_set': {'ok': True, 'currency': '₱'}}); p = t.p
        t.save('Portal, branding', {'#r-title': odd, '#r-brand': 'a & b', '#r-footer': 'Line 1\nLine 2 + 50%', '#r-currency': '€'}, 'button[onclick="saveBranding()"]', 'hotspot/portal_set', dict(title=odd, brand='a & b', footer='Line 1 Line 2 + 50%', currency='€'), dict(ok=False, error='bad_currency'), double=False)      # this button has no lock: twice the same is harmless
        ck('Portal: no script error', t.errors, []); t.close()
finish()
