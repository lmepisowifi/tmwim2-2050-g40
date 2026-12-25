#!/usr/bin/env python3
# When the settings of a page did not load from the router, its Save button sends nothing: it would store empty or preset values over the owner's settings.
# All pages with a Save or Apply button are tried, new ones too, by themselves. When the router answers again, the same button loads and then saves.
# timeout: 300
import sys, os; sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'lib')); from pages import *
SAVES = 'hotspot hotspot-rates hotspot-portal hotspot-dhcp hotspot-ifaces telegram tailscale gpon reboot system syslog bridge'.split()      # with settings that did load these have to send something, or this test looks at nothing
# presses every Save and Apply that a person could press, also on the tabs that are not open; with a text it types that in the first empty field of the same card first
PRESS = """async typed=>{const see=e=>e.checkVisibility({visibilityProperty:true,opacityProperty:true}), wait=ms=>new Promise(f=>setTimeout(f,ms)), covered=()=>{const o=document.getElementById('overlay'); return o&&see(o)}; const out=[];
for(let i=0;i<20&&covered();i++) await wait(50); if(covered()) return out;
window.lmeConfirm=()=>Promise.resolve(true); for(const p of document.querySelectorAll('.po-panel,.tab-pane,[role=tabpanel]')){p.style.display='block';p.hidden=false;p.classList.add('active','show')}
const all=()=>[...document.querySelectorAll('button')].filter(e=>/^\\s*(save|apply)\\b/i.test(e.textContent)&&see(e)); for(let i=0;i<10&&all().length&&all().every(e=>e.disabled);i++) await wait(60);
for(const e of all()) if(!e.disabled&&see(e)){
  if(typed){const f=[...(e.closest('.card,form,.po-panel')||document).querySelectorAll('input')].find(x=>/^(text|number|password)$/.test(x.type)&&!x.value&&!x.disabled&&!x.readOnly&&see(x)); if(f){f.value=f.type=='number'?'600':'abcdefgh'; for(const v of ['input','change']) f.dispatchEvent(new Event(v,{bubbles:true}))}}
  out.push(e.textContent.trim()+' '+(e.id||e.getAttribute('onclick')||'')); e.click(); await wait(30); for(let i=0;i<20&&covered();i++) await wait(50)}
return out}"""
LEFT_OUT = {'hotspot_old.html': 'the page of before: no menu leads to it, and the router skips the empty fields that it sends'}
P = [f for f in html_pages() if f not in SPECIAL and f not in LEFT_OUT]; press = lambda t, typed=False: (t.posts.clear(), t.p.evaluate(PRESS, typed), t.quiet(120))[1]; sent = lambda t: [(k, f) for k, f in t.posts if k.split('/')[0] != 'hotspot' or 'draft' not in k]
found = set()
with chrome() as b:
    for T in several(b, P, every=500, but={'check_auth/': 'authenticated'}):
        calm(T, 150)
        for t in T:
            if t.left(): continue                                             # no-answer.test.py says that
            for typed in (False, True):
                B = press(t, typed)
                if B: found.add(t.name)
                ck(f'{t.name}: the settings did not load, Save was pressed{" after typing in one field" if typed else ""}, and it sent something', sent(t), [])
            if t.name[:-5] in SAVES and t.name[:-5] not in ('syslog', 'bridge', 'hotspot-dhcp', 'hotspot-ifaces'):      # these do not load again by themselves
                t.answers = answers(); press(t)
                for _ in range(3):
                    if not sent(t): press(t)
                ck(f'{t.name}: the router answers again, and Save works again', bool(sent(t)), True)
            if t.name == 'dashboard-layout.html':
                t.p.evaluate("()=>document.querySelectorAll('.card button, .card [role=switch], .card .wlan-toggle, .card input').forEach(e=>e.click())"); t.quiet(120); ck('dashboard-layout.html: the layout did not load, one card was switched, and it sent something', sent(t), [])
    for T in several(b, [x + '.html' for x in SAVES]):
        calm(T, 150)
        for t in T: B = press(t); ck(f'{t.name}: Save with settings that did load sends them', bool(B and sent(t)), True)
ck('pages with a Save button that show it without settings', len(found) >= 10, True)
finish()
