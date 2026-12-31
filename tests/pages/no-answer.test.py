#!/usr/bin/env python3
# Every page of www2 (new ones too, by themselves) survives a router that does not answer or answers with an error: no script error, the page stays, and no waiting screen covers it without an end.
# timeout: 300
import sys, os; sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'lib')); from pages import *
WAITING = "()=>{const o=document.getElementById('overlay'); return o&&o.checkVisibility({visibilityProperty:true,opacityProperty:true})?(o.innerText||'').trim()||'an empty waiting screen':''}"
P = html_pages(); ck('pages found', len(P) > 40)
with chrome() as b:
    # time runs fast here, so a page that tries again a few times has done so
    for what, every, but in (('no connection', FAIL, {}), ('HTTP 500', 500, {'check_auth/': 'authenticated'})):
        for T in several(b, P, every=every, but=lambda f: SPECIAL.get(f, but), clock=True):
            for i in range(6):
                for t in T:
                    if not t.left(): t.p.clock.fast_forward(20000)
                T[0].p.wait_for_timeout(40)
            T[0].p.wait_for_timeout(450)                                       # the waiting screen fades out
            for t in T:
                n = f'{t.name}, {what}'; ck(f'{n}: it stays on this page', t.left(), ''); ck(f'{n}: no script error', t.errors, [])
                if not t.left():
                    for i in range(50):                                        # on a busy machine the fade ends late
                        if not t.p.evaluate(WAITING): break
                        t.p.wait_for_timeout(100)
                    ck(f'{n}: two minutes later no waiting screen covers the page', t.p.evaluate(WAITING), '')
finish()
