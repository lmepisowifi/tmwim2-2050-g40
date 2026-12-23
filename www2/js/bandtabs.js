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
// bandtabs.js: shows a <select data-band-tabs> (2.4 GHz / 5 GHz / ...) as a tab bar like Time | Data on Internet Rates.
// The select stays in the page, hidden, and stays the place where the page's own code reads and sets the band, enables and
// disables the choice and listens for a change. Include this right after the select, so that the list never shows first.
//   data-band-tabs="CSS"     what to hide: the nearest parent that matches, or only the select and its label when empty
//   data-band-before="CSS"   where the tabs go: before the nearest parent that matches (default: before what is hidden)
(function () {
    var st = document.getElementById('band-tabs-css');
    if (!st) {
        st = document.createElement('style'); st.id = 'band-tabs-css';
        st.textContent =
            '.band-tabs{display:flex;margin-bottom:14px;border-bottom:1px solid var(--border-color);}' +
            '.band-tab{flex:1 1 0;min-width:0;min-height:42px;margin:0;padding:0 12px;background:none;border:0;border-bottom:3px solid transparent;' +
                'border-radius:0;color:var(--text-secondary);font-family:inherit;font-size:13px;font-weight:700;letter-spacing:.06em;' +
                'cursor:pointer;transition:color .15s,border-color .15s;}' +
            '.band-tab:hover:not(:disabled){color:var(--text-primary);}' +
            '.band-tab[aria-selected="true"]{color:var(--text-primary);border-bottom-color:var(--accent-color);}' +
            '.band-tab:focus-visible{outline:2px solid var(--accent-color);outline-offset:-3px;}' +
            '.band-tab:disabled{opacity:.55;cursor:default;}';
        document.head.appendChild(st);
    }
    Array.prototype.forEach.call(document.querySelectorAll('select[data-band-tabs]'), function (sel) {
        if (sel.bandTabs) return;
        var bar = document.createElement('div'), part = sel.dataset.bandTabs ? sel.closest(sel.dataset.bandTabs) : null;
        var before = (sel.dataset.bandBefore && sel.closest(sel.dataset.bandBefore)) || part || sel;
        var native = Object.getOwnPropertyDescriptor(HTMLSelectElement.prototype, 'value');
        bar.className = 'band-tabs'; bar.setAttribute('role', 'tablist'); bar.setAttribute('aria-label', 'WiFi band');
        var tabs = Array.prototype.map.call(sel.options, function (o) {
            var b = document.createElement('button');
            b.type = 'button'; b.className = 'band-tab'; b.setAttribute('role', 'tab'); b.dataset.value = o.value;
            b.textContent = o.dataset.tab || o.text;
            b.addEventListener('click', function () { choose(o.value); });
            bar.appendChild(b);
            return b;
        });
        function sync() {
            var v = native.get.call(sel);
            tabs.forEach(function (b, i) {
                var on = b.dataset.value === v;
                b.setAttribute('aria-selected', on ? 'true' : 'false'); b.tabIndex = on ? 0 : -1; b.disabled = sel.disabled || sel.options[i].disabled;
            });
        }
        function choose(v) {
            if (sel.disabled || native.get.call(sel) === v) return;
            sel.value = v;
            sel.dispatchEvent(new Event('change', { bubbles: true }));
        }
        // the page's code sets sel.value and sel.disabled: the tabs follow
        Object.defineProperty(sel, 'value', { configurable: true, get: function () { return native.get.call(sel); },
            set: function (v) { native.set.call(sel, v); sync(); } });
        new MutationObserver(sync).observe(sel, { attributes: true, attributeFilter: ['disabled'], subtree: true });      // subtree: a single band can be disabled too
        sel.addEventListener('change', sync);
        bar.addEventListener('keydown', function (e) {
            var i = tabs.indexOf(document.activeElement), n = tabs.length;
            var to = e.key === 'ArrowRight' ? (i + 1) % n : e.key === 'ArrowLeft' ? (i + n - 1) % n : e.key === 'Home' ? 0 : e.key === 'End' ? n - 1 : -1;
            if (to < 0 || i < 0 || tabs[to].disabled) return;
            e.preventDefault(); choose(tabs[to].dataset.value); tabs[to].focus();
        });
        before.parentNode.insertBefore(bar, before);
        if (part) part.style.display = 'none';
        else {
            sel.style.display = 'none';
            var l = sel.previousElementSibling; if (l && l.tagName === 'LABEL') l.style.display = 'none';
        }
        sel.bandTabs = bar; sync();
    });
}());
