#!/usr/bin/env python3
# TMWI > Software Update: what the page says is what happened, also when the router restarts in the middle, does not answer, or an old result is still there.
import sys, os; sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'lib')); from pages import *
NEW = {'current': '1.6.1', 'latest': '1.6.2', 'update_available': True, 'notes': '', 'channel': 'stable'}
with chrome() as b:
    def page(state, **more):
        t = Admin(b, 'ota.html', dict({'ota/status': {'status': state, 'version': '1.6.1'}, 'ota/check': NEW, 'ota/apply': 'OK', 'ota/rollback': 'OK'}, **more)); t.badge = lambda: t.text('#ota-badge-txt').strip(); return t
    for s, w in (('idle', None), ('success', None), ('current', None), ('failed', 'Last update failed'), ('rolledback', 'Rolled back')):
        t = page(s); t.p.wait_for_timeout(2500); ck(f'opened with an old "{s}": no news', (t.said(), t.p.locator('#ota-log').is_visible()), ('', False)); w and ck(f'{s}: the badge', t.badge(), w); t.close()
    t = page('downloading'); t.p.wait_for_timeout(2500); ck('opened during an update: it is followed', t.badge(), 'Working: downloading'); t.close()
    def run(button, states, say, badge=None, not_=()):
        t = page('idle'); t.p.get_by_role('button', name='Check for updates').click(); t.quiet(); t.hush(); L = list(states)
        t.answers['ota/status'] = lambda f: (lambda s: FAIL if s is FAIL else {'status': s, 'version': '1.6.1'})(L.pop(0) if len(L) > 1 else L[0])
        t.p.clock.install(); t.p.get_by_role('button', name=button).first.click(); t.yes()
        for _ in range(12):
            if any(x in t.said() for x in say): break
            t.p.clock.run_for(2000); t.p.wait_for_timeout(60)
        ck(f'{button}, {[x if x is not FAIL else "no answer" for x in states]}: said', any(x in t.said() for x in say)); ck(f'{button}: nothing wrong is said', [x for x in not_ if x in t.said()], []); badge and ck(f'{button}: badge', t.badge(), badge); ck('no script error', t.errors, []); t.close()
    run('Update now' if 'Update now' in open(W + '/ota.html', encoding='utf-8').read() else 'Update', ['downloading', FAIL, FAIL, 'applying', 'success'], ['Update complete'], not_=['previous version is back'])
    U = 'Update now' if 'Update now' in open(W + '/ota.html', encoding='utf-8').read() else 'Update'
    run(U, ['checking', 'current'], ['installed already'], not_=['Update complete'])
    run(U, ['downloading', 'failed'], ['keeps the version that it has'], 'Failed', ['was restored', 'is back'])
    run(U, ['applying', 'rolledback'], ['The previous one is back'], 'Rolled back')
    run(U, ['downloading', 'idle'], ['probably restarted'], 'Stopped')
    run('Roll back', ['restarting', 'success'], ['The previous version is back'], not_=['Update complete'])
    run('Roll back', ['failed'], ['could not go back'], not_=['Update did not', 'new version did not work'])
    t = page('success', **{'ota/apply': 'Another update is still being finished. Try again in a few minutes.', 'ota/rollback': 'Another update is still being finished. Try again in a few minutes.'}); t.p.get_by_role('button', name='Check for updates').click(); t.quiet()
    for x in (U, 'Roll back'): t.hush(); t.p.get_by_role('button', name=x).first.click(); t.yes(); t.quiet(); ck(f'{x} while another job is being finished', ('still being finished' in t.said(), t.badge()), (True, 'Not started'))
    t.answers['ota/setauto'] = {'error': 'could not save the setting'}; t.hush(); t.p.click('#auto-toggle'); t.quiet(); ck('the switch that could not be saved', 'Could not save' in t.said()); t.close()
finish()
