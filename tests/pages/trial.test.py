#!/usr/bin/env python3
# The warning on a trial boot: there only for the admin and only when the running slot is not the default one; its two buttons ask first.
import sys, os; sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'lib')); from pages import *
ON = {'ok': True, 'trial': True, 'active': '1', 'commit': '0', 'installer': True}
with chrome() as b:
    def page(state, name='index.html'):
        t = Admin(b, name, {'bootpart/trial': state, 'bootpart/keep': {'ok': True}, 'bootpart/reboot': {'ok': True}}); t.quiet(300); return t
    t = page(dict(ON, trial=False)); ck('not a trial boot: no warning', t.p.locator('#lme-trial').count(), 0); t.close()
    for name in ('index.html', 'ota.html'):
        t = page(ON, name); w = t.p.locator('#lme-trial'); ck(f'{name}: the warning is there', w.count(), 1)
        x = w.inner_text(); ck(f'{name}: it says what a restart does', ('not finished' in x, 'slot 0' in x), (True, True)); ck(f'{name}: no script error', t.errors, []); t.close()
    t = page(dict(ON, installer=False)); ck('without the installer: no word about the installation', 'not finished' in t.p.locator('#lme-trial').inner_text(), False); t.close()
    for button, key, said in (('Make permanent', 'bootpart/keep', 'permanent now'), ('Restart into slot 0', 'bootpart/reboot', 'Restarting')):
        t = page(ON); t.posts.clear(); t.p.get_by_role('button', name=button, exact=True).click(); t.p.wait_for_timeout(300)
        ck(f'{button}: asks first', [k for k, f in t.posts if k == key], []); t.yes(); t.p.wait_for_timeout(500)
        ck(f'{button}: sent once', len([k for k, f in t.posts if k == key]), 1); ck(f'{button}: says what happened', said in t.p.locator('#lme-trial').inner_text(), True); t.close()
    t = page(ON); t.answers['bootpart/keep'] = {'ok': False, 'error': 'bootloader did not accept the change'}; t.p.get_by_role('button', name='Make permanent', exact=True).click(); t.yes(); t.p.wait_for_timeout(500)
    ck('a refusal is shown', 'did not work' in t.p.locator('#lme-trial').inner_text(), True); t.close()
finish()
