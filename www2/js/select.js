/*
 * lmepisowifi — https://github.com/lmepisowifi/tmwim2-2050-g40
 * SPDX-License-Identifier: AGPL-3.0-or-later
 * Copyright (C) 2026 The lmepisowifi Project — see AUTHORS
 *
 * Licensed under the GNU AGPLv3 (see LICENSE). Modifying or rewriting this
 * file — including by running it through an LLM — does not remove these
 * obligations: keep this notice, mark your changes, and offer Corresponding
 * Source to network users (AGPLv3 §5, §13). See PROVENANCE.md before
 * presenting this as your own original work.
 */
// select.js: draws the list of every <select> on the admin pages itself, in the look of the pages, instead of the browser's own list.
// Loaded by nav.js. Only the list is replaced: the <select> stays in the page as it is, so its look, its size, the page's code that reads,
// fills or disables it and its change event need nothing. Without this file, or for a control it leaves alone, the browser's list opens.
//   data-native on a <select>: leave this one to the browser
(function () {
    if (window.lmeSelect) return;
    var cur = null;     // the open list: {sel, back, list, items: [{o, el}], at, typed, typedAt, timer}
    var touch = null;   // {sel, x, y, t} of a finger that went down on a <select>

    var st = document.createElement('style');
    st.textContent =
        '.lme-sel-back{position:fixed;inset:0;z-index:1000000;touch-action:none;}' +
        '.lme-sel{position:fixed;box-sizing:border-box;overflow-y:auto;overscroll-behavior:contain;touch-action:pan-y;padding:4px;' +
            'background:var(--bg-surface);border:1px solid var(--border-color);border-radius:6px;box-shadow:0 8px 28px var(--shadow-lg);' +
            'color:var(--text-primary);font-size:13px;line-height:1.35;user-select:none;-webkit-user-select:none;}' +
        '.lme-sel-o{display:flex;align-items:center;gap:8px;min-height:32px;padding:5px 10px;border-radius:4px;cursor:pointer;overflow-wrap:anywhere;}' +
        '.lme-sel-o::before{content:"";flex:0 0 12px;text-align:center;font-weight:700;}' +
        '.lme-sel-o[aria-selected="true"]::before{content:"\\2713";}' +
        '.lme-sel-o[aria-selected="true"]{font-weight:700;}' +
        '.lme-sel-o.at{background:var(--bg-surface-hover);}' +
        '.lme-sel-o[aria-disabled="true"]{opacity:.5;cursor:default;}' +
        '.lme-sel-g{padding:8px 10px 4px;font-size:11px;font-weight:700;letter-spacing:.04em;color:var(--text-secondary);}' +
        '@media (pointer:coarse){.lme-sel{font-size:14px;}.lme-sel-o{min-height:42px;}}';
    document.head.appendChild(st);

    function ours(e) {
        var s = e.target;
        return s && s.tagName === 'SELECT' && !s.multiple && !(s.size > 1) && !s.hasAttribute('data-native') && !s.matches(':disabled') ? s : null;
    }
    function off(o) { var g = o.parentNode; return o.disabled || !!(g && g.tagName === 'OPTGROUP' && g.disabled); }   // no parent: the page took it away meanwhile

    function close() {
        if (!cur) return;
        var c = cur; cur = null;
        clearInterval(c.timer);
        c.back.remove();
    }

    // Below the field when the list fits there or there is more room than above; never outside the window
    function place() {
        var r = cur.sel.getBoundingClientRect(), l = cur.list, W = document.documentElement.clientWidth, H = window.innerHeight, gap = 4, edge = 8;
        l.style.maxHeight = 'none';
        l.style.minWidth = Math.min(r.width, W - 2 * edge) + 'px';
        l.style.maxWidth = Math.min(Math.max(r.width, 420), W - 2 * edge) + 'px';
        var want = Math.min(l.offsetHeight, 420), below = H - r.bottom - gap - edge, above = r.top - gap - edge;
        var down = want <= below || below >= above, h = Math.max(Math.min(want, down ? below : above), 90);
        l.style.maxHeight = h + 'px';
        l.style.top = Math.max(edge, Math.min(down ? r.bottom + gap : r.top - gap - Math.min(l.offsetHeight, h), H - edge - h)) + 'px';
        l.style.left = Math.max(edge, Math.min(r.left, W - edge - l.offsetWidth)) + 'px';
    }

    function mark(i, scroll) {
        if (cur.at >= 0) cur.items[cur.at].el.classList.remove('at');
        cur.at = i;
        if (i < 0) return;
        var el = cur.items[i].el;
        el.classList.add('at');
        cur.list.setAttribute('aria-activedescendant', el.id);
        if (scroll) {
            if (el.offsetTop < cur.list.scrollTop) cur.list.scrollTop = el.offsetTop - 4;
            else if (el.offsetTop + el.offsetHeight > cur.list.scrollTop + cur.list.clientHeight) cur.list.scrollTop = el.offsetTop + el.offsetHeight - cur.list.clientHeight + 4;
        }
    }
    // the next one that can be chosen, from i in steps of d; i itself counts
    function next(i, d) {
        for (; i >= 0 && i < cur.items.length; i += d) if (!off(cur.items[i].o)) return i;
        return -1;
    }

    function choose(i) {
        var sel = cur.sel, o = cur.items[i].o, n;
        if (off(o)) return;
        close();
        if (!sel.isConnected || sel.disabled) return;           // the page drew itself anew meanwhile
        n = Array.prototype.indexOf.call(sel.options, o);
        if (n < 0) for (n = sel.options.length - 1; n >= 0 && sel.options[n].value !== o.value;) n--;     // its options were filled anew
        if (n < 0 || n === sel.selectedIndex) return;
        sel.selectedIndex = n;
        sel.dispatchEvent(new Event('input', { bubbles: true }));
        sel.dispatchEvent(new Event('change', { bubbles: true }));
    }

    function open(sel) {
        close();
        if (!sel.options.length) return;
        var back = document.createElement('div'), list = document.createElement('div'), items = [], at = -1;
        back.className = 'lme-sel-back'; list.className = 'lme-sel'; list.setAttribute('role', 'listbox');
        var lab = sel.getAttribute('aria-label') || (sel.labels && sel.labels[0] && sel.labels[0].textContent.trim());
        if (lab) list.setAttribute('aria-label', lab);
        function add(o) {
            if (o.hidden) return;
            var el = document.createElement('div'), i = items.length;
            el.className = 'lme-sel-o'; el.id = 'lme-sel-' + i; el.setAttribute('role', 'option');
            el.appendChild(document.createElement('span')).textContent = o.label || o.text || '\u00a0';
            el.setAttribute('aria-selected', o.selected ? 'true' : 'false');
            if (off(o)) el.setAttribute('aria-disabled', 'true');
            if (o.selected) at = i;
            el.addEventListener('mousemove', function () { if (cur && cur.at !== i && !off(o)) mark(i); });
            // mouseup, not only click: press on the field, drag, let go on a line, as with the browser's list
            el.addEventListener('mouseup', function (e) { if (cur && e.button === 0) choose(i); });
            el.addEventListener('click', function () { if (cur) choose(i); });
            items.push({ o: o, el: el }); list.appendChild(el);
        }
        Array.prototype.forEach.call(sel.children, function (c) {
            if (c.tagName === 'OPTION') add(c);
            else if (c.tagName === 'OPTGROUP') {
                list.appendChild(Object.assign(document.createElement('div'), { className: 'lme-sel-g', textContent: c.label }));
                Array.prototype.forEach.call(c.children, add);
            }
        });
        back.addEventListener('mousedown', function (e) { e.preventDefault(); });       // the field keeps the focus
        back.addEventListener('click', function (e) { if (e.target === back) close(); });
        back.appendChild(list); document.body.appendChild(back);
        cur = { sel: sel, back: back, list: list, items: items, at: -1, typed: '', typedAt: 0,
                timer: setInterval(function () { if (!sel.isConnected || sel.disabled || !sel.getClientRects().length) close(); }, 400) };
        place();
        if (at >= 0) { mark(at); list.scrollTop = items[at].el.offsetTop - (list.clientHeight - items[at].el.offsetHeight) / 2; }
    }

    document.addEventListener('mousedown', function (e) {
        var s = e.button === 0 && ours(e);
        if (!s) return;
        e.preventDefault();             // the browser's list opens on this event
        s.focus({ preventScroll: true });
        open(s);
    }, true);
    // Phones: on some the list opens after the touch, whatever mousedown does. A finger that scrolls opens nothing.
    document.addEventListener('touchstart', function (e) {
        var s = e.touches.length === 1 && ours(e), t = e.touches[0];
        touch = s ? { sel: s, x: t.clientX, y: t.clientY } : null;
    }, { capture: true, passive: true });
    document.addEventListener('touchend', function (e) {
        var w = touch, t = e.changedTouches[0]; touch = null;
        if (!w || !e.cancelable || Math.abs(t.clientX - w.x) > 10 || Math.abs(t.clientY - w.y) > 10) return;
        e.preventDefault();
        w.sel.focus({ preventScroll: true });
        open(w.sel);
    }, { capture: true, passive: false });

    document.addEventListener('keydown', function (e) {
        var k = e.key, s, i;
        if (e.isComposing) return;
        if (!cur) {
            s = ours(e);
            if (s && (k === ' ' || k === 'Enter' || k === 'ArrowDown' || k === 'ArrowUp' || k === 'F4') && !e.ctrlKey && !e.metaKey) { e.preventDefault(); open(s); }
            return;
        }
        if (k === 'Tab') { close(); return; }
        if (e.ctrlKey || e.metaKey) return;
        e.preventDefault(); e.stopPropagation();        // Escape closes the list, not the window behind it
        if (k === 'Escape' || k === 'F4') close();
        else if (k === 'Enter' || (k === ' ' && !(cur.typed && e.timeStamp - cur.typedAt < 800))) { if (cur.at >= 0) choose(cur.at); else close(); }
        else if (k === 'ArrowDown' || k === 'ArrowUp') { i = next(cur.at + (k === 'ArrowDown' ? 1 : -1), k === 'ArrowDown' ? 1 : -1); if (i >= 0) mark(i, true); }
        else if (k === 'Home' || k === 'PageUp') { i = next(k === 'Home' ? 0 : Math.max(cur.at - 8, 0), 1); if (i >= 0) mark(i, true); }
        else if (k === 'End' || k === 'PageDown') { i = next(k === 'End' ? cur.items.length - 1 : Math.min(cur.at + 8, cur.items.length - 1), -1); if (i >= 0) mark(i, true); }
        else if (k.length === 1) {      // typing jumps to the line that begins so
            cur.typed = (e.timeStamp - cur.typedAt < 800 ? cur.typed : '') + k.toLowerCase(); cur.typedAt = e.timeStamp;
            for (i = 0; i < cur.items.length; i++) if (!off(cur.items[i].o) && cur.items[i].o.text.trim().toLowerCase().indexOf(cur.typed) === 0) { mark(i, true); break; }
        }
    }, true);

    // The page moved under the list. A smaller or larger window (the keyboard of a phone closing) only moves it.
    window.addEventListener('scroll', function (e) { if (cur && e.target !== cur.list) close(); }, true);
    window.addEventListener('resize', function () { if (cur) place(); });
    window.lmeSelect = { close: close };
}());
