#!/usr/bin/env python3
# What an owner types arrives at the router as typed: WiFi Basic, Security, WAN Profiles (default route), Reboot, Software Update with its channels, System Settings, Accounts, Telegram.
# A refusal is shown and what was typed stays; a double click sends once.
import sys, os; sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'lib')); from pages import *
ODD = 'Más "Net" & Co = 100% + \\ <b>'; PW = 'a+b&c=d%20 "é'                       # what form fields like to break
vis = lambda t, s: t.p.locator(s).is_visible()
with chrome() as b:
    # ── WiFi Basic: the main name, a second one, and the 5 GHz tab saves for 5 GHz ──
    with part('WiFi Basic'):
        t = Admin(b, 'wlanbasic.html', {'wlanbasic/save_ap': 'OK', 'wlanbasic/save_iface': lambda f: (where.append(t.query['idx']), 'OK')[1]}); p = t.p; band = []; where = []
        t.answers['wlanbasic/save_ap'] = lambda f: (band.append(t.query['band']), 'OK')[1]
        t.save('WiFi Basic, main name', {'#ap-ssid': ODD}, '#save-ap-btn', 'wlanbasic/save_ap', dict(ssid=ODD, disabled='0', channel='6', autoChannel='0'), 409)
        ck('WiFi Basic: the name of 2.4 GHz goes to 2.4 GHz', set(band), {'24'})
        t.save('WiFi Basic, second name', {'#iface-1-ssid': ODD}, '#save-iface-1-btn', 'wlanbasic/save_iface', dict(ssid=ODD, disabled='0'), 409); ck('WiFi Basic: the second name goes to the second network', where, ['1'])
        band.clear(); p.locator('.band-tab').nth(1).click(); t.quiet(120); t.open_(); t.save('WiFi Basic, 5 GHz', {'#ap-ssid': 'Five'}, '#save-ap-btn', 'wlanbasic/save_ap', dict(ssid='Five')); ck('WiFi Basic: the name of 5 GHz goes to 5 GHz', set(band), {'5'})
        ck('WiFi Basic: no script error', t.errors, []); t.close()

    # ── Security ──
    with part('Security'):
        t = Admin(b, 'wlansecurity.html', {'wlanbasic/save_security': 'OK'}); p = t.p; save = 'button[onclick="saveSecurity(0)"]'
        t.save('Security, password', {'#sec-0-psk': PW}, save, 'wlanbasic/save_security', dict(encrypt='4', psk=PW), 409)
        t.unfold(); t.posts.clear(); p.fill('#sec-0-psk', 'short'); p.click(save); t.quiet(120); ck('Security: a password of 5 characters is not sent', t.posts, []); p.locator('.lme-dlg-foot button').last.click()
        t.unfold(); t.pick('#sec-0-encrypt', 'wep'); p.fill('#sec-0-wepkey', 'abcde'); t.posts.clear(); p.click(save); t.quiet(120); F = t.posts[0][1] if t.posts else {}; ck('Security, WEP: sent as WEP with its key, never as an open network', (F.get('encrypt'), F.get('wepKey', '').lower()), ('1', '6162636465')); t.open_()
        ck('Security: no script error', t.errors, []); t.close()

    # ── WAN Profiles: the default route ──
    with part('WAN Profiles'):
        W4 = answers()['wan-profile/list']['profiles']; no = []
        def dgw(f):
            if no: return dict(ok=False, error='stop_failed', detail='could not stop it')
            for x in W4: x['dgw'] = int(str(x['index']) == f['idx'])
            return dict(ok=True, changed=1, applied='live', applying=False)
        t = Admin(b, 'wan-profile.html', {'wan-profile/list': lambda f: dict(ANSWERS['wan-profile/list'], profiles=W4), 'wan-profile/set_dgw': dgw}); p = t.p; now = lambda: p.input_value('#dgw-sel'); t.open_()
        ck('WAN: the list shows the present default route, and there is nothing to apply', (now(), p.is_disabled('#dgw-save')), ('0', True)); ck('WAN: a bridge is not offered, a disabled profile cannot be chosen', p.evaluate("[...document.getElementById('dgw-sel').options].filter(o=>+o.value>=0).map(o=>[o.value,o.disabled])"), [['0', False], ['2', False], ['3', True]])
        t.pick('#dgw-sel', '2'); p.click('#dgw-save'); t.quiet(120); ck('WAN: it asks before the internet is moved', (t.posts, '<b>pppoe' in t.text('.lme-dlg-body')), ([], True)); t.yes(); t.open_(); ck('WAN: the default route is sent once', t.posts, [('wan-profile/set_dgw', {'idx': '2'})]); ck('WAN: and shown', now(), '2')
        t.hush(); no.append(1); t.pick('#dgw-sel', '0'); p.click('#dgw-save'); t.yes(); t.open_(); ck('WAN: refused: said, and the list shows what the router has', ('could not stop it' in t.said(), now()), (True, '2')); 
        t.answers['wan-profile/list'] = lambda f: dict(ANSWERS['wan-profile/list'], profiles=W4, other_wan='eth0.3.0'); t.open('wan-profile.html'); ck('WAN: a LAN port is the WAN: shown, and a profile cannot be chosen', (p.evaluate("document.getElementById('dgw-sel').selectedOptions[0].text"), p.is_disabled('#dgw-sel'), p.is_disabled('#dgw-save'), 'DHCP Client' in t.text('#dgw-hint')), ('eth0.3.0', True, True, True))
        ck('WAN: no script error', t.errors, []); t.close()

    # ── Reboot ──
    with part('Reboot'):
        t = Admin(b, 'reboot.html', {'lme/reboot_sched_set': 'OK', 'lme/reboot': 'OK'}); p = t.p; t.open_(); tab = lambda n: p.locator(f'[onclick="setSchedTab(\'{n}\')"]').click()
        tab('time'); ck('Reboot: the stored time is shown', p.input_value('#tod-time'), '04:30'); t.save('Reboot, at a time', {'#tod-time': '05:45'}, '#sched-save-btn', 'lme/reboot_sched_set', dict(mode='time', tod_time='05:45'), 'the router says no')
        tab('uptime'); t.save('Reboot, after some days', {'#uptime-days': '2', '#uptime-hours': '3', '#uptime-mins': '4'}, '#sched-save-btn', 'lme/reboot_sched_set', dict(mode='uptime', uptime_secs=str(2 * 86400 + 3 * 3600 + 240)))
        t.p.wait_for_timeout(400); t.posts.clear(); p.click('#reboot-btn'); t.quiet(120); ck('Reboot now: it asks first', t.posts, []); p.locator('.lme-dlg-foot button').first.click(); t.quiet(120); ck('Reboot now, Cancel: nothing is sent', t.posts, []); p.click('#reboot-btn'); t.yes(); ck('Reboot now: sent once', [k for k, _ in t.posts], ['lme/reboot'])
        ck('Reboot: no script error', t.errors, []); t.close()

    # ── Software Update and its channels ──
    with part('Software Update and its channels'):
        NEW = dict(stable='1.6.1', dev='1.6.4', lts='1.5.9'); st = dict(ch='stable', no=False, run='idle')
        def channel(f):
            if st['no']: return dict(error='could not save the channel')
            st['ch'] = f['channel']; return dict(channel=st['ch'])
        num = lambda v: [int(x) for x in v.split('.')]
        t = Admin(b, 'ota.html', {'ota/config': lambda f: dict(auto='1', insecure_tls='0', channel=st['ch']), 'ota/setchannel': channel, 'ota/status': lambda f: dict(status=st['run'], version='1.6.1'), 'ota/apply': 'OK', 'ota/setauto': 500, 'ota/log': 'made up',
            'ota/check': lambda f: dict(current='1.6.1', latest=NEW[st['ch']], channel=st['ch'], update_available=num(NEW[st['ch']]) > [1, 6, 1], ahead=num(NEW[st['ch']]) < [1, 6, 1], notes='')}); p = t.p
        t.pick('#ch-sel', 'dev'); t.quiet(120); ck('Update: Dev asks first', t.posts, []); p.locator('.lme-dlg-foot button').first.click(); t.quiet(120); ck('Update, Dev, Cancel: nothing is sent, the list goes back', (t.posts, p.input_value('#ch-sel')), ([], 'stable'))
        t.hush(); st['no'] = True; t.pick('#ch-sel', 'lts'); t.quiet(120); ck('Update, channel refused: said, the list goes back', ('could not save' in t.said().lower(), p.input_value('#ch-sel')), (True, 'stable')); st['no'] = False
        t.posts.clear(); t.pick('#ch-sel', 'dev'); t.yes(); ck('Update, Dev: saved, and its newest version is offered at once', (t.posts, '1.6.4' in t.text('#lat-ver'), vis(t, '#update-btn')), ([('ota/setchannel', {'channel': 'dev'})], True, True))
        t.posts.clear(); p.click('#update-btn'); t.quiet(120); ck('Update now: it asks first', t.posts, []); st['run'] = 'failed'; t.yes(); ck('Update now: sent once', [k for k, _ in t.posts], ['ota/apply'])
        p.wait_for_function("()=>!document.getElementById('update-btn').disabled", timeout=8000); ck('Update: after one that failed it can be tried again', vis(t, '#update-btn'), True)
        t.pick('#ch-sel', 'lts'); t.quiet(); ck('Update, a channel with an older version: nothing is offered', vis(t, '#update-btn'), False)
        was = p.evaluate("()=>document.getElementById('auto-toggle').classList.contains('on')"); p.click('#auto-toggle'); t.quiet(120); ck('Update, automatic updates not saved: the switch shows the old state', p.evaluate("()=>document.getElementById('auto-toggle').classList.contains('on')"), was)
        ck('Update: no script error', t.errors, []); t.close()

    # ── System Settings ──
    with part('System Settings'):
        t = Admin(b, 'system.html', {'lme/system_settings': 'OK'}); p = t.p
        t.save('System Settings', {'#device-name': 'my-shop-2'}, '#apply-btn', 'lme/system_settings', dict(device_name='my-shop-2', mac='020000000001', hw_serial='TEST-000001', pon_auto='0', pon_mode='1'), 409)
        t.p.wait_for_timeout(400); t.posts.clear(); p.fill('#sys-mac', '02:00:00'); p.click('#apply-btn'); t.quiet(120); ck('System Settings: half a MAC address is not sent', t.posts, []); ck('System Settings: no script error', t.errors, []); t.close()

    # ── Accounts: the regular user ──
    with part('Accounts'):
        t = Admin(b, 'accounts.html', {'webuser/save': {'ok': True}}); p = t.p; seg = lambda who, what: p.locator(f'.ru-seg[aria-label="{who}"] button', has_text=what).click(); t.open_()
        p.click('#ru-toggle'); p.click('#ru-save'); t.quiet(120); ck('Regular user without a name, a password and a page: nothing is sent', t.posts, [])
        def user():
            p.fill('#ru-name', 'staff'); p.fill('#ru-pw', 'a+b&c=d%'); p.fill('#ru-pw2', 'a+b&c=d%'); seg('Hotspot', 'View')
            if not vis(t, '.ru-seg[aria-label="Sessions"]'): p.locator('button.ru-name', has_text='Hotspot').click()
            seg('Sessions', 'Change')
        t.hush(); t.answers['webuser/save'] = {'ok': False, 'error': 'This is the name of the admin.'}; user(); p.click('#ru-save'); t.quiet(120); t.open_(); ck('Regular user refused: the reason is shown, what was typed stays', ('name of the admin' in t.said(), p.input_value('#ru-name'), p.input_value('#ru-pw')), (True, 'staff', 'a+b&c=d%'))
        t.answers['webuser/save'] = {'ok': True}; t.posts.clear(); user(); p.dblclick('#ru-save'); t.quiet(120); t.open_(); F = t.posts[0][1] if t.posts else {}; R = dict(x.split(':') for x in F.get('perm', '').split(',') if x)
        ck('Regular user, double click: sent once, with name and password as typed', (len(t.posts), F.get('on'), F.get('name'), F.get('password')), (1, '1', 'staff', 'a+b&c=d%')); ck('Regular user: Sessions may be changed, the other Hotspot pages viewed, nothing else is open', (R.get('hotspot-sessions'), R.get('hotspot-rates'), [x for x in R if not x.startswith('hotspot')]), ('w', 'r', []))
        p.click('#ru-toggle'); t.posts.clear(); p.click('#ru-save'); t.quiet(120); ck('Regular user switched off: sent', [f.get('on') for _, f in t.posts], ['0'])
        # the admin's own login
        t.open_(); L = {'#suser-name': 'boss', '#cur-passwd': PW.replace(' ', ''), '#suser-passwd': 'x&y=z+1%', '#suser-passwd2': 'x&y=z+1%'}; t.p.wait_for_timeout(400); t.save("Accounts, the admin's login", L, '#apply-btn', 'lme/account_settings', dict(suser_name='boss', suser_passwd='x&y=z+1%', cur_passwd=PW.replace(' ', '')), 400)
        ck('Accounts: no script error', t.errors, []); t.close()

    # ── Telegram ──
    with part('Telegram'):
        t = Admin(b, 'telegram.html', {'telegram/' + a: {'ok': True} for a in ('notify_set', 'notify_templates_set', 'bot_templates_set', 'telegram_cmds_set')}); p = t.p; NO = {'ok': False, 'error': 'disk_full'}; go = lambda n: p.click('#tab-' + n)
        t.save('Telegram, token and chat', {'#nf-tg-token': '111:Another+Made/Up=Token&', '#nf-tg-chat': '-100999'}, '#nf-save', 'telegram/notify_set', dict(tg_bot_token='111:Another+Made/Up=Token&', tg_chat_id='-100999', enabled='1', tg_enabled='1', evt_new_sale='1', dedup_window='30'), NO)
        p.locator('#evt-toggles .hs-row', has_text='New Sale').first.locator('.wlan-toggle').click(); t.save('Telegram, one alert switched off', {'#nf-dedup': '45'}, '#evt-save', 'telegram/notify_set', dict(evt_new_sale='0', evt_session_expired='1', dedup_window='45', tg_chat_id='-100999'), double=False)      # this button has no lock: twice the same is harmless
        text = 'Más ₱5 & "x" = 100% + *amount*'
        for tab, pre, key, one, other in (('texts', 'tpl', 'notify_templates_set', 'new_sale', 'session_expired'), ('replies', 'btpl', 'bot_templates_set', 'cmd_badmac', 'cmd_unknown')):
            go(tab); p.click(f'#{pre}-row-{one} button'); t.save(f'Telegram, a text ({tab})', {f'#{pre}-text': text}, f'#{pre}-save', 'telegram/' + key, {one: text, other: answers()['telegram/' + ('notify' if tab == 'texts' else 'bot') + '_templates_get']['templates'][other]}, NO)
        go('commands'); p.locator('#tgcmd-toggles .hs-row', has=p.locator('.hs-t:text-is("/kick")')).locator('.wlan-toggle').click(); t.posts.clear(); p.dblclick('#tgcmd-save'); t.quiet(120); ck('Telegram, a command switched off, double click: sent once, the others stay as they were', t.posts, [('telegram/telegram_cmds_set', dict(cmd_enabled_status='1', cmd_enabled_reboot='0', cmd_enabled_users='1', cmd_enabled_kick='0'))])
        ck('Telegram: no script error', t.errors, []); t.close()
finish()
