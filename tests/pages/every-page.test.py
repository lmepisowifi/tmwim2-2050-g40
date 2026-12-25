#!/usr/bin/env python3
# Every page of www2 (new ones too, by themselves) opens without a script error, fits a computer and a phone in dark and light, loads nothing from outside, and has a menu that opens.
# timeout: 300
import sys, os; sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'lib')); from pages import *
# The exceptions, each with its reason
NO_MENU = {'login.html': 'nobody is logged in yet', 'resetpw.html': 'for an owner who cannot log in'}
OUTSIDE = {'hotspot-portal.html': 'http://10.0.0.1/'}                       # its preview is the customers' page of the router itself, at the address in ANSWERS
WIDEST = "()=>{const w=innerWidth;let m='';for(const e of document.querySelectorAll('body *')){const r=e.getBoundingClientRect();if(r.width&&r.right>w+1){m=(e.id?'#'+e.id:e.tagName+'.'+e.className)+' ends at '+Math.round(r.right);break}}return m}"
def outside(t): return [u for u in t.outside if not (t.name in OUTSIDE and u.startswith(OUTSIDE[t.name]))]
P = html_pages(); no_menu = 0; ck('pages found', len(P) > 40)
with chrome() as b:
    for w, first, then in ((1000, 'dark', 'light'), (360, 'light', 'dark')):
        for T in several(b, P, more=lambda f: SPECIAL.get(f), w=w, theme=first):
            calm(T); M = [t for t in T if t.name not in NO_MENU]
            for t in T:
                n = f'{t.name} at {w} px'; ck(f'{n}: it stays on this page', t.left(), ''); ck(f'{n}, {first}: nothing to push sideways', t.wide() and t.p.evaluate(WIDEST), 0)
                t.p.evaluate("t=>document.documentElement.setAttribute('data-bs-theme',t)", then); ck(f'{n}, {then}: nothing to push sideways', t.wide() and t.p.evaluate(WIDEST), 0)
            if w == 1000: M = []                                               # the menu is the same button at both sizes: the phone is enough
            for t in list(M):                                                  # first all buttons, so that the menus unfold at the same time
                try: t.p.locator('.navbar-toggler').click(timeout=8000)
                except Exception as e: M.remove(t); ck(f'{t.name}: the menu button can be pressed', str(e).split('\n')[0], '')
            for t in list(M):
                ms = 8000 if no_menu < 3 else 500                              # when it is broken everywhere, do not wait on every page
                try: t.p.locator('#navbarNav.show:not(.collapsing)').wait_for(timeout=ms); t.p.locator('#navbarNav .dropdown-toggle', has_text='Hotspot').first.click(timeout=ms); t.p.locator('#navbarNav .dropdown-menu.show a[href="/hotspot-sessions.html"]').wait_for(state='visible', timeout=ms); ck('menu', True)
                except Exception as e: no_menu += 1; M.remove(t); ck(f'{t.name}: the menu opens and lists Hotspot > Sessions', str(e).split('\n')[0], '')
            for t in M: ck(f'{t.name} at {w} px: the open menu fits', t.wide() and t.p.evaluate(WIDEST), 0)
            for t in T: ck(f'{t.name} at {w} px: no script error', t.errors, []); ck(f'{t.name}: nothing is loaded from outside the router', outside(t), [])
finish()
