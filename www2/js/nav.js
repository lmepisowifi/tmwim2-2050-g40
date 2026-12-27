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

// ================================================================
// DIALOGS — lmeConfirm() / lmeAlert(): themed replacements for the
// browser's confirm() / alert(). Both return a Promise, so callers use
// `await`:   if (!(await lmeConfirm('Reboot now?', { danger: true }))) return;
//   lmeConfirm(message, { title, okText, cancelText, danger }) -> true | false
//   lmeAlert(message, { title, okText })                       -> resolves on close
// The message is shown as plain text (newlines kept, never parsed as HTML).
// Esc / a click outside / Cancel all answer "no". With danger:true the
// Cancel button has focus first, so a stray Enter cannot confirm.
// ================================================================
(function () {
    'use strict';
    if (window.lmeConfirm) return;

    var CSS = ''
        + '.lme-dlg-backdrop{position:fixed;top:0;right:0;bottom:0;left:0;z-index:2000;display:flex;align-items:center;justify-content:center;padding:16px;background:rgba(0,0,0,.55);opacity:0;transition:opacity .12s ease}'
        + '.lme-dlg-backdrop.lme-in{opacity:1}'
        + '.lme-dlg{box-sizing:border-box;width:100%;max-width:420px;max-height:calc(100vh - 32px);max-height:calc(100dvh - 32px);display:flex;flex-direction:column;'
        +   'background:var(--lme-modal-bg,var(--bg-surface,#1e1e1e));color:var(--text-primary,#e0e0e0);border:1px solid var(--border-color,#333);border-radius:10px;'
        +   'box-shadow:0 12px 40px var(--shadow-lg,rgba(0,0,0,.5));transform:translateY(6px) scale(.98);transition:transform .12s ease;outline:none}'
        + '.lme-dlg-backdrop.lme-in .lme-dlg{transform:none}'
        + '.lme-dlg-head{padding:14px 16px 0;font-size:15px;font-weight:600}'
        + '.lme-dlg-body{padding:8px 16px 4px;font-size:14px;line-height:1.45;white-space:pre-line;overflow-wrap:anywhere;overflow-y:auto}'
        + '.lme-dlg-foot{display:flex;justify-content:flex-end;gap:8px;padding:12px 16px 14px}'
        + '@media (prefers-reduced-motion:reduce){.lme-dlg-backdrop,.lme-dlg{transition:none}}';

    var queue  = [];   // requests waiting for their turn (native dialogs also show one at a time)
    var active = null; // request on screen
    var open   = {};   // kind+message of every request on screen or queued
    var seq    = 0;

    function ensureStyle() {
        if (document.getElementById('lme-dlg-style')) return;
        var s = document.createElement('style');
        s.id = 'lme-dlg-style';
        s.textContent = CSS;
        (document.head || document.documentElement).appendChild(s);
    }

    function el(tag, cls, text) {
        var e = document.createElement(tag);
        if (cls) e.className = cls;
        if (text !== undefined) e.textContent = text;
        return e;
    }

    function button(cls, text) {
        var b = el('button', cls, text);
        b.type = 'button';
        return b;
    }

    function request(kind, message, opts) {
        message = (message === undefined || message === null) ? '' : String(message);
        var key = kind + '\u0000' + message;
        // A double-click on the button that opens a confirmation must not stack a second
        // copy (the native confirm() could not be re-entered), so a repeat counts as "no".
        if (open[key]) return Promise.resolve(false);
        open[key] = true;
        return new Promise(function (resolve) {
            queue.push({ kind: kind, message: message, opts: opts || {}, key: key, resolve: resolve });
            if (!active) next();
        });
    }

    function next() {
        active = queue.shift() || null;
        if (active) render(active);
    }

    function render(req) {
        ensureStyle();
        var isConfirm = req.kind === 'confirm';
        var o = req.opts;
        var id = 'lme-dlg-' + (++seq);

        // Inside an open Bootstrap modal the dialog has to live in that modal: its focus trap
        // pulls focus back from anything outside it, which would break the keyboard.
        var modals = document.querySelectorAll('.modal.show');
        var host = modals.length ? modals[modals.length - 1] : document.body;

        var backdrop = el('div', 'lme-dlg-backdrop');
        var box = el('div', 'lme-dlg');
        box.setAttribute('role', 'alertdialog');
        box.setAttribute('aria-modal', 'true');
        box.setAttribute('aria-labelledby', id + '-t');
        box.setAttribute('aria-describedby', id + '-b');
        box.tabIndex = -1;

        var head = el('div', 'lme-dlg-head', o.title || (isConfirm ? 'Please confirm' : 'Notice'));
        head.id = id + '-t';
        var body = el('div', 'lme-dlg-body', req.message);
        body.id = id + '-b';
        var foot = el('div', 'lme-dlg-foot');
        var cancelBtn = null;
        if (isConfirm) {
            cancelBtn = button('btn btn-sm btn-outline-secondary', o.cancelText || 'Cancel');
            foot.appendChild(cancelBtn);
        }
        var okBtn = button('btn btn-sm ' + (o.danger ? 'btn-danger' : 'btn-primary'), o.okText || 'OK');
        foot.appendChild(okBtn);
        box.appendChild(head); box.appendChild(body); box.appendChild(foot);
        backdrop.appendChild(box);

        var prevFocus = document.activeElement;
        var finished = false;
        var guard = null;

        function finish(result) {
            if (finished) return;
            finished = true;
            clearInterval(guard);
            document.removeEventListener('keydown', onKey, true);
            if (backdrop.parentNode) backdrop.parentNode.removeChild(backdrop);
            delete open[req.key];
            if (prevFocus && prevFocus.focus && document.documentElement.contains(prevFocus)) {
                try { prevFocus.focus(); } catch (e) {}
            }
            req.resolve(isConfirm ? result : undefined);
            next();
        }

        function onKey(e) {
            // A held key must never click the focused button for the person.
            if (e.repeat) { e.preventDefault(); e.stopPropagation(); return; }
            if (e.key === 'Escape' || e.key === 'Esc') {
                e.preventDefault(); e.stopPropagation();   // also keeps an open Bootstrap modal from closing
                finish(false);
            } else if (e.key === 'Tab') {
                var f = isConfirm ? [cancelBtn, okBtn] : [okBtn];
                var i = f.indexOf(document.activeElement);
                i = e.shiftKey ? (i <= 0 ? f.length - 1 : i - 1) : (i < 0 || i === f.length - 1 ? 0 : i + 1);
                e.preventDefault();
                f[i].focus();
            } else if (e.key === 'Enter' && !o.danger && !(document.activeElement && document.activeElement.tagName === 'BUTTON')) {
                e.preventDefault();
                finish(true);
            }
        }

        var downOnBackdrop = false;
        backdrop.addEventListener('mousedown', function (e) { downOnBackdrop = (e.target === backdrop); });
        backdrop.addEventListener('click', function (e) {
            if (downOnBackdrop && e.target === backdrop) finish(false);
            downOnBackdrop = false;
        });
        okBtn.addEventListener('click', function () { finish(true); });
        if (cancelBtn) cancelBtn.addEventListener('click', function () { finish(false); });

        host.appendChild(backdrop);
        document.addEventListener('keydown', onKey, true);
        // If the page removes the dialog's host, or hides it (a Bootstrap modal that closes stays in
        // the DOM, display:none), answer "no" instead of leaving the queue stuck behind a dialog
        // nobody can see.
        guard = setInterval(function () {
            if (!document.documentElement.contains(backdrop) || !backdrop.getClientRects().length) finish(false);
        }, 400);
        (isConfirm && o.danger ? cancelBtn : okBtn).focus();
        requestAnimationFrame(function () { backdrop.className += ' lme-in'; });
    }

    window.lmeConfirm = function (message, opts) { return request('confirm', message, opts); };
    window.lmeAlert   = function (message, opts) { return request('alert', message, opts).then(function () {}); };
}());

(function () {
    // ----------------------------------------------------------------
    // Auth — runs on every page that loads this file
    // Only the clear answer "anonymous" leads to the login page: a busy router can also give an empty answer or an error page.
    // The CGIs check the login themselves, so the page shows nothing without one.
    // ----------------------------------------------------------------
    // Who is it, the admin or a regular user (System > Accounts)? The cookie lme_role=user, set at the login, says it before
    // anything is asked, so the admin's menu waits for nothing. It is only a hint: the CGIs know the real answer from the
    // session. Without it this is the admin, also on a router whose scripts do not know regular users yet.
    var rawFetch = window.fetch.bind(window);
    function hint(user) { document.cookie = 'lme_role=' + (user ? 'user; path=/; SameSite=Strict' : '; path=/; max-age=0'); }
    function hinted()   { return /(?:^|;\s*)lme_role=user(?:;|$)/.test(document.cookie); }
    var isUser = hinted();

    // The answer of check_auth.cgi. true: the page is left.
    function onAuth(s) {
        s = s.trim();
        if (s === 'anonymous') { hint(false); window.location.href = '/login.html'; return true; }
        // The hint was wrong, for example because another account logged in with this browser: put it right, start again.
        if (s === 'user' && !isUser)          { hint(true);  if (hinted())  { window.location.reload(); return true; } }
        if (s === 'authenticated' && isUser)  { hint(false); if (!hinted()) { window.location.reload(); return true; } }
        return false;
    }
    // A regular user's page asks "me" instead, see startUser()
    if (!isUser) rawFetch('/cgi-bin/check_auth.cgi')
        .then(r => r.text())
        .then(onAuth)
        .catch(function () {});

    window.logout = function () { hint(false); window.location.href = '/cgi-bin/logout.cgi'; };

// Keepalive — ping check_auth every 1 minute to prevent session expiry
setInterval(function () {
    rawFetch('/cgi-bin/check_auth.cgi', { cache: 'no-store', keepalive: true })
        .then(r => r.text())
        .then(onAuth)
        .catch(function () {}); // ignore network errors silently
}, 1 * 60 * 1000); // 1 minute * 60 seconds * 1000 milliseconds

    // ================================================================
    // REGULAR USER — nothing of the page is shown, and nothing it asks for is sent, until it is known what is open to them.
    // window.lmeUser: a promise with the answer of webuser.cgi?action=me. It does not exist for the admin.
    // ================================================================
    var userReady, waitStyle, userLevel = '', muteUntil = 0, lastNote = 0, hiddenNoted = false;
    if (isUser) {
        waitStyle = document.createElement('style');
        waitStyle.textContent = 'body>*:not(#lme-wait){opacity:0!important;pointer-events:none!important}';
        document.head.appendChild(waitStyle);
        window.lmeUser = new Promise(function (resolve) { userReady = resolve; });

        window.fetch = function (input, init) {
            return window.lmeUser.then(function () {
                var url    = typeof input === 'string' ? input : (input && input.url) || String(input);
                var change = !/^(GET|HEAD)$/i.test((init && init.method) || (input && input.method) || 'GET');
                // "confirm" tells the router to keep a change; the pages send it by themselves while one is waiting
                if (userLevel === 'r' && /\/cgi-bin\//.test(url) && (change || /[?&]action=\w*confirm\b/.test(url))) {
                    if (change) refused('You can only view this page.');
                    // the same answer as from the router, so every page ends its waiting screen in the usual way
                    return new Response('{"ok":false,"error":"not_allowed"}', { status: 403, headers: { 'Content-Type': 'application/json' } });
                }
                return rawFetch(input, init).then(function (r) {
                    if (r.status !== 403) return r;
                    return r.clone().text().then(function (t) {
                        if (t.indexOf('not_allowed') < 0) return r;
                        if (change) refused('You are not allowed to do this.');
                        else if (!hiddenNoted) { hiddenNoted = true; refused('Some parts of this page are not open to you.'); }     // once: pages ask again and again
                        return r;
                    }, function () { return r; });
                });
            });
        };
    }

    // One message, in place of what the page itself would say about it a moment later ("Error: not_allowed", or even "Saved").
    function refused(msg) {
        var t = window.toastr, now = Date.now();
        muteUntil = now + 900;
        if (t && !t.lmeNote) {
            t.lmeNote = t.info;
            ['success', 'info', 'warning', 'error'].forEach(function (k) {
                var f = t[k];
                t[k] = function () { if (Date.now() >= muteUntil) return f.apply(t, arguments); };
            });
        }
        if (now - lastNote < 1500) return;
        lastNote = now;
        if (t) t.lmeNote(msg); else window.lmeAlert(msg);
    }

    // ================================================================
    // SITE META — singular favicon + title prefix for every page
    // ================================================================
    var SITE_TITLE  = 'M2-2050-G40';
    var FAVICON_URL = '/img/logo.png'; // change to .png if needed
    var REPO_URL    = 'https://github.com/lmepisowifi/tmwim2-2050-g40'; // AGPLv3 §13 source-offer link, see PROVENANCE.md

    // Inject or replace favicon
    (function () {
        var existing = document.querySelector('link[rel~="icon"]');
        if (!existing) {
            existing = document.createElement('link');
            existing.rel = 'icon';
            document.head.appendChild(existing);
        }
        existing.href = FAVICON_URL;
    })();

    // ================================================================
    // NAV STRUCTURE — edit here to update every page at once
    // ================================================================
    var NAV = [
        { label: 'Home',  href: '/index.html' },
        { label: 'WLAN',  children: [
            { label: 'WiFi Basic',    href: '/wlanbasic.html'     },
            { label: 'Security',      href: '/wlansecurity.html'  },
            { label: 'WPS',           href: '/wlanwps.html'       },
            { label: 'Advanced',      href: '/wlanadvanced.html'  },
            { label: 'Site Survey',   href: '/sitesurvey.html'    },
            { label: 'MAC Filter',    href: '/wlanmac.html'       },
            { label: 'Access Limit',  href: '/wlanlimit.html'     },
            { label: 'STA Info',  href: '/wlansta.html'     },
        ]},
        { label: 'LAN', children: [
            { label: 'LAN Settings', href: '/lan.html'        },
            { label: 'DHCP Leases',  href: '/lan-leases.html' },
            { label: 'ARP Table',    href: '/arp.html'        },
            { label: 'Bridging',     href: '/bridge.html'     },
            { label: 'Loop Detection', href: '/loopdetect.html' },
        ]},
        { label: 'Interfaces', children: [
            { label: 'WAN Profiles', href: '/wan-profile.html' },
            { label: 'DHCP Client', href: '/wan-repurpose.html' },
        ]},
        { label: 'Services',  href: '/services.html' },
        { label: 'Domain Blocking', href: '/domainblk.html' },
        { label: 'Hotspot', module: 'hotspot', children: [
            { label: 'Controls',        href: '/hotspot.html',           hotspot: 'always'  },
            { label: 'Interfaces',      href: '/hotspot-ifaces.html',    hotspot: 'always'  },
            { label: 'DHCP Settings',   href: '/hotspot-dhcp.html',      hotspot: 'always'  },
            { label: 'DHCP Leases',     href: '/hotspot-leases.html',    hotspot: 'enabled' },
            { label: 'Income',          href: '/hotspot-income.html',    hotspot: 'always'  },
            { label: 'Portal',          href: '/hotspot-portal.html',    hotspot: 'always'  },
            { label: 'Internet Rates',  href: '/hotspot-rates.html',     hotspot: 'enabled' },
            { label: 'NodeMCUs',        href: '/hotspot-nodemcus.html',  hotspot: 'enabled' },
            { label: 'Sessions',        href: '/hotspot-sessions.html',  hotspot: 'enabled' },
            { label: 'Vouchers',        href: '/hotspot-vouchers.html',  hotspot: 'enabled' },
            { label: 'Whitelist',       href: '/hotspot-whitelist.html', hotspot: 'enabled' },
        ]},
        { label: 'Terminal', href: '/terminal.html' },
        { label: 'System', children: [
            { label: 'System Information', href: '/sysinfo.html'     },
            { label: 'Settings',         href: '/system.html'        },
            { label: 'Accounts',         href: '/accounts.html'      },
            { label: 'GPON Settings',    href: '/gpon.html'          },
            { label: 'OMCI Settings',    href: '/omci.html'          },
            { label: 'EPON Settings',    href: '/epon.html'          },
            { label: 'Tailscale',        href: '/tailscale.html', module: 'tailscale' },
            { label: 'TR-069',           href: '/tr069.html'         },
            { label: 'Access Points',    href: '/acs.html',  module: 'acs' },
            { label: 'MIB Configuration', href: '/mibconfig.html'    },
            { label: 'System Log',       href: '/syslog.html'        },
            { label: 'Reboot',           href: '/reboot.html'        },
        ]},
        { label: 'Firmware', children: [
            { label: 'Boot Partitions',  href: '/bootpart.html'      },
            { label: 'Firmware Upload',  href: '/fwupload.html'      },
        ]},
        { label: 'TMWI', children: [
            { label: 'Dashboard Layout', href: '/dashboard-layout.html' },
            { label: 'Modules',          href: '/modules.html'       },
            { label: 'Assistant',        href: '/assistant.html'     },
            { label: 'Telegram',         href: '/telegram.html'      },
            { label: 'Doom',             href: '/doom.html', module: 'doom' },
            { label: 'Software Update',  href: '/ota.html'           },
            { label: 'About',            href: '/about.html'         },
        ]},
    ];
    // ================================================================

    var path = location.pathname;

    function isActive(href) {
        return path === href ||
               path === href.replace(/^\//, '') ||
               (href !== '/' && path.endsWith(href));
    }

    // Set page title: "Page Label — SITE_TITLE"
    (function () {
        function findLabel(items) {
            for (var i = 0; i < items.length; i++) {
                var item = items[i];
                if (item.href && isActive(item.href)) return item.label;
                if (item.children) {
                    var found = findLabel(item.children);
                    if (found) return found;
                }
            }
            return null;
        }
        var label = findLabel(NAV);
        document.title = label ? label + ' \u2014 ' + SITE_TITLE : SITE_TITLE;
    })();

    function esc(s) {
        return s.replace(/&/g,'&amp;').replace(/"/g,'&quot;').replace(/</g,'&lt;').replace(/>/g,'&gt;');
    }

    function buildItems(items, hotspotRunning) {
        return items.map(function (item) {
            if (item.children) {
                // Filter hotspot sub-items based on running state
                var visibleChildren = item.children.filter(function (c) {
                    if (!c.hotspot) return true;             // non-hotspot items always show
                    if (c.hotspot === 'always') return true; // always visible (controls, interfaces)
                    return hotspotRunning;                   // 'enabled' items only when running
                });
                if (visibleChildren.length === 0) return '';
                var childActive = visibleChildren.some(function (c) { return isActive(c.href); });
                var children = visibleChildren.map(function (c) {
                    return '<li><a class="dropdown-item' + (isActive(c.href) ? ' active' : '') +
                           '" href="' + esc(c.href) + '">' + esc(c.label) + '</a></li>';
                }).join('');
                return '<li class="nav-item dropdown">' +
                    '<a class="nav-link dropdown-toggle' + (childActive ? ' active' : '') +
                    '" href="#" role="button" data-bs-toggle="dropdown">' + esc(item.label) + '</a>' +
                    '<ul class="dropdown-menu">' + children + '</ul>' +
                    '</li>';
            }
            return '<li class="nav-item">' +
                '<a class="nav-link' + (isActive(item.href) ? ' active' : '') +
                '" href="' + esc(item.href) + '">' + esc(item.label) + '</a>' +
                '</li>';
        }).join('');
    }

    // Capture before any async so it stays valid inside .then() callbacks
    var _script = document.currentScript;

    function buildNavHtml(filteredNAV, hotspotRunning, aiOn, user) {      // user: the answer for a regular user, nothing for the admin
        return [
            '<nav class="navbar navbar-expand-xl bg-body-tertiary">',
            '  <div class="container-fluid">',
            '    <a class="navbar-brand d-flex align-items-center" href="' + esc(user ? '/' + (user.first || 'index') + '.html' : '/index.html') + '">',
            '      <img src="/img/logo.png" alt="Icon" class="header-icon">',
            '      <div class="header-divider"></div>',
            '      <span class="brand-text">M2-2050-G40</span>',
            '    </a>',
            (user && user.level === 'r' ? '    <span id="lme-viewonly" title="You can look at this page, but not change anything on it">View only</span>' : ''),
            '    <button class="navbar-toggler" type="button"',
            '            data-bs-toggle="collapse" data-bs-target="#navbarNav">',
            '      <span class="navbar-toggler-icon"></span>',
            '    </button>',
            '    <div class="collapse navbar-collapse" id="navbarNav">',
            '      <ul class="navbar-nav me-auto">',
                       buildItems(filteredNAV, hotspotRunning),
            '      </ul>',
            '      <div class="nav-actions">',
            '        <span id="lme-theme-slot"></span>',
            user ? '' : '        <button type="button" class="btn btn-outline-light" id="lme-ai-btn"' + (aiOn ? '' : ' style="display:none"') + '>Assistant</button>',
            user ? '' : '        <button type="button" class="btn btn-outline-light" id="lme-quicksetup-btn">Quick Setup</button>',
            '        <button class="btn btn-outline-danger" onclick="logout()">Logout</button>',
            '      </div>',
            '    </div>',
            '  </div>',
            '</nav>',
            '<div id="lme-source-notice" style="position:fixed;right:6px;bottom:4px;z-index:1050;' +
                'font-size:10px;line-height:1.4;opacity:.45;pointer-events:auto;">' +
                'lmepisowifi &middot; AGPLv3 &middot; ' +
                '<a href="' + esc(REPO_URL) + '" target="_blank" rel="noopener" ' +
                    'style="color:inherit;text-decoration:underline;">Source</a>' +
            '</div>',
        ].join('\n');
    }

    function renderNav(showGpon, showEpon, hotspotRunning, installedMap, aiOn) {
        aiOn = (aiOn === true);       // unknown (no answer yet or an error) counts as off: the Assistant is off by default
        function modOk(m){ return !m || (installedMap && installedMap[m]); }
        var filteredNAV = NAV
            // Hide whole groups (e.g. Hotspot) whose module isn't installed.
            .filter(function(item) { return modOk(item.module); })
            .map(function(item) {
                if (!item.children) return item;
                var fc = item.children.filter(function(c) {
                    if (!modOk(c.module)) return false;   // hide pages (e.g. Tailscale) whose module isn't installed
                    if (c.href === '/gpon.html' || c.href === '/omci.html') return showGpon;
                    if (c.href === '/epon.html') return showEpon;
                    return true;
                });
                return { label: item.label, href: item.href, module: item.module, children: fc };
            });
        mountNav(filteredNAV, hotspotRunning, aiOn);
    }

    function mountNav(filteredNAV, hotspotRunning, aiOn, user) {
        _script.insertAdjacentHTML('beforebegin', buildNavHtml(filteredNAV, hotspotRunning, aiOn, user));
        var qsBtn = document.getElementById('lme-quicksetup-btn');
        if (qsBtn) qsBtn.addEventListener('click', openQuickSetup);
        var aiBtn = document.getElementById('lme-ai-btn');
        if (aiBtn) aiBtn.addEventListener('click', openAI);

        // Light/dark toggle (js/theme.js is loaded from each page's <head>)
        var themeSlot = document.getElementById('lme-theme-slot');
        if (themeSlot && window.lmeTheme) themeSlot.appendChild(window.lmeTheme.createButton());
    }

    // The list of every <select>, in the look of the pages (js/select.js). It is not needed for anything else, so nothing waits for it.
    (function () {
        var s = document.createElement('script');
        s.src = '/js/select.js?v=1.0.0';
        document.head.appendChild(s);
    }());

    // Quick Setup wizard — js/quicksetup.js is only fetched the first time the
    // button is pressed, so it costs nothing on every other page load.
    function openQuickSetup() {
        if (window.lmeQuickSetup) { window.lmeQuickSetup.open(); return; }
        if (typeof bootstrap === 'undefined') { lmeAlert('Quick Setup needs the page to finish loading first. Try again in a moment.'); return; }
        var s = document.createElement('script');
        s.src = '/js/quicksetup.js';
        s.onload = function () { if (window.lmeQuickSetup) window.lmeQuickSetup.open(); };
        s.onerror = function () { lmeAlert('Could not load Quick Setup.'); };
        document.head.appendChild(s);
    }

    // The Assistant page (and js/ai.js) call this when the Assistant is switched on or off, so the
    // button follows without a reload. TMWI > Assistant (the page with the switch) is always listed.
    window.lmeNavAI = function (on) {
        var b = document.getElementById('lme-ai-btn');
        if (b) b.style.display = on ? '' : 'none';
    };

    // Assistant chat — js/ai.js is only fetched the first time the button is
    // pressed (same approach as Quick Setup), so other page loads stay as light as before.
    function openAI() {
        if (window.lmeAI) { window.lmeAI.open(); return; }
        if (typeof bootstrap === 'undefined') { lmeAlert('The assistant needs the page to finish loading first. Try again in a moment.'); return; }
        var s = document.createElement('script');
        s.src = '/js/ai.js';
        s.onload = function () { if (window.lmeAI) window.lmeAI.open(); };
        s.onerror = function () { lmeAlert('Could not load the assistant.'); };
        document.head.appendChild(s);
    }

    // Every request below is answered from the device itself and normally
    // returns in milliseconds, but the nav waits for all of them — so bound
    // each one. A hung or slow endpoint then falls back to the same safe
    // default as any other error instead of holding the whole navbar back.
    var NAV_FETCH_TIMEOUT_MS = 5000;
    function navFetchJson(url, fallback) {
        var ctl = (typeof AbortController !== 'undefined') ? new AbortController() : null;
        var timer = setTimeout(function () { if (ctl) ctl.abort(); }, NAV_FETCH_TIMEOUT_MS);
        var opts = { cache: 'no-store' };
        if (ctl) opts.signal = ctl.signal;
        return rawFetch(url, opts)
            .then(function (r) { return r.json(); })
            .catch(function () { return fallback; })
            .then(function (v) { clearTimeout(timer); return v; });
    }

    // Regular user: one question instead of the four below. The answer also says whether this page is open to them.
    function startUser(tries) {
        navFetchJson('/cgi-bin/webuser.cgi?action=me', null).then(function (d) {
            if (d && d.role === 'user')  return showUser(d);
            if (d && d.role === 'admin') return onAuth('authenticated');
            if (d && d.role === '')      return onAuth('anonymous');
            return rawFetch('/cgi-bin/check_auth.cgi', { cache: 'no-store' }).then(function (r) { return r.text(); }).catch(function () { return ''; }).then(function (s) {
                if (onAuth(s)) return;
                if (tries > 1) setTimeout(function () { startUser(tries - 1); }, 1500);
                else waitText('The router did not answer. Reload the page to try again.');
            });
        });
    }

    // The page stays empty, with one sentence
    function waitText(msg) {
        var d = document.createElement('div');
        d.id = 'lme-wait';
        d.style.cssText = 'position:fixed;left:0;right:0;top:35%;z-index:1900;padding:16px;text-align:center;font-size:14px;color:var(--text-primary)';
        d.textContent = msg + ' ';
        var b = document.createElement('button');
        b.type = 'button'; b.className = 'btn btn-sm btn-outline-secondary d-block mx-auto mt-3'; b.textContent = 'Logout'; b.onclick = window.logout;
        d.appendChild(b);
        document.body.appendChild(d);
    }

    function showUser(me) {
        me.pages = me.pages || {}; me.modules = me.modules || {};
        function id(href) { return href.replace(/^.*\//, '').replace(/\.html$/, '') || 'index'; }
        function open(x)  { return !!x.href && !!me.pages[id(x.href)]; }
        var menu = NAV.filter(function (g) { return !g.module || me.modules[g.module] !== false; }).map(function (g) {
            if (!g.children) return open(g) ? g : null;
            var c = g.children.filter(function (x) { return open(x) && (x.hotspot !== 'enabled' || me.hotspot === true); });
            return c.length ? { label: g.label, children: c } : null;
        }).filter(Boolean);
        me.page  = id(path);
        me.level = me.pages[me.page] || '';
        // the first page of the menu; with an empty menu (only pages that need the running hotspot) the first one at all
        me.first = menu.length ? id((menu[0].children || menu)[0].href) : Object.keys(me.pages)[0] || '';
        if (!me.level) {
            if (me.first) window.location.replace('/' + me.first + '.html');
            else waitText('No page is open to you. Ask the owner of the router.');
            return;
        }
        // Links in the pages: to a page that is not open to them, a button goes away and a link becomes plain text.
        var css = '@media (min-width:1200px){#lme-viewonly{margin-right:10px!important}}#lme-viewonly{margin-right:auto;padding:1px 8px;border:1px solid var(--lme-warn,#ffb74d);border-radius:999px;color:var(--lme-warn,#ffb74d);font-size:11px;line-height:18px;white-space:nowrap}';
        var closed = 'a[href^="/"][href$=".html"]' + Object.keys(me.pages).map(function (p) { return ':not([href="/' + p.replace(/[^\w-]/g, '') + '.html"])'; }).join('');
        css += closed + '{pointer-events:none!important;color:inherit!important;text-decoration:none!important}' + closed + '.btn{display:none!important}';
        waitStyle.textContent = css;

        userLevel = me.level;
        if (me.level === 'r') {       // do not ask "Really delete?" first and refuse afterwards
            window.lmeViewOnly = true;
            window.lmeConfirm = function () { refused('You can only view this page.'); return Promise.resolve(false); };
        }
        mountNav(menu, me.hotspot === true, false, me);
        userReady(me);
    }

    if (isUser) { startUser(3); return; }

    // ================================================================
    // TRIAL BOOT — the running firmware is not the default one: say so on every page of the admin, with the two ways out.
    // ================================================================
    function bootBanner() {
        navFetchJson('/cgi-bin/bootpart.cgi?action=trial', null).then(function (d) {
            if (!d || d.trial !== true || document.getElementById('lme-trial')) return;
            var bar = document.createElement('div'), text = document.createElement('div'), row = document.createElement('div');
            bar.id = 'lme-trial';
            bar.setAttribute('role', 'alert');
            bar.style.cssText = 'position:fixed;left:0;right:0;bottom:0;z-index:1030;padding:10px 12px;text-align:center;font-size:14px;background:#fff3cd;color:#664d03;border-top:2px solid #ffc107';
            text.textContent = (d.installer ? 'The installation is not finished. ' : '') +
                'This firmware (slot ' + d.active + ') is not permanent: a restart or power cut starts the one in slot ' + d.commit + '.';
            row.className = 'mt-2';
            function button(label, cls, act) {
                var b = document.createElement('button');
                b.type = 'button'; b.className = 'btn btn-sm mx-1 ' + cls; b.textContent = label; b.onclick = act;
                row.appendChild(b);
            }
            function send(action, done) {
                row.style.display = 'none';
                rawFetch('/cgi-bin/bootpart.cgi?action=' + action, { method: 'POST', cache: 'no-store' })
                    .then(function (r) { return r.json(); })
                    .then(function (j) {
                        if (!j || !j.ok) throw new Error((j && j.error) || 'no answer');
                        text.textContent = done;
                        if (action === 'keep') setTimeout(function () { window.location.reload(); }, 2500);
                    })
                    .catch(function (e) { text.textContent = 'That did not work: ' + e.message + '. Reload the page and try again.'; });
            }
            button('Make permanent', 'btn-warning', function () {
                window.lmeConfirm('Do Wi-Fi and the internet work? From now on every restart starts this firmware.', { title: 'Make permanent', okText: 'Make permanent' })
                    .then(function (yes) { if (yes) send('keep', 'This firmware is permanent now.'); });
            });
            button('Restart into slot ' + d.commit, 'btn-outline-dark', function () {
                window.lmeConfirm('Restart now and start the firmware in slot ' + d.commit + '? Everyone is disconnected while the router restarts.', { title: 'Restart', okText: 'Restart' })
                    .then(function (yes) { if (yes) send('reboot', 'Restarting. Wait a few minutes, then reload the page.'); });
            });
            bar.appendChild(text); bar.appendChild(row);
            document.body.appendChild(bar);
            document.body.style.paddingBottom = (bar.offsetHeight + 12) + 'px';
        });
    }

    // Fetch system_status (for GPON/EPON visibility), hotspot status (for Hotspot sub-items)
    // and the module list in parallel — render nav only after all resolve so items are
    // correct first paint.
    // modules.cgi gets local=1: the nav only needs each module's "installed" flag,
    // and without it the call downloads the module registry from the internet first,
    // which stalls for a minute or more when the device has no uplink.
    Promise.all([
        navFetchJson('/cgi-bin/lme.cgi?action=system_status', {}),
        navFetchJson('/cgi-bin/hotspot.cgi?action=config_get', {}),
        navFetchJson('/cgi-bin/modules.cgi?action=list&local=1', null),
        navFetchJson('/cgi-bin/ai.cgi?action=state', null)      // is the Assistant switched on? (no answer = off)
    ]).then(function(results) {
        var sys = results[0]; var hsp = results[1]; var mod = results[2]; var ai = results[3];
        var isGpon = (String(sys.pon_mode) === '1');
        var isEpon = (String(sys.pon_mode) === '2');
        var hotspotRunning = (hsp.hotspot_running === true);
        // Safe defaults: keep an existing hotspot visible on a transient error;
        // tailscale is opt-in so it stays hidden unless the registry confirms it.
        var installedMap = { hotspot: true, tailscale: false, acs: false, doom: false };
        if (mod && mod.ok && mod.modules) {
            installedMap = {};
            mod.modules.forEach(function(m){ installedMap[m.id] = (m.installed === true); });
        }
        renderNav(isGpon, isEpon, hotspotRunning, installedMap, !!(ai && ai.enabled === true));
        bootBanner();
    }).catch(function() { renderNav(true, false, false, { hotspot: true, tailscale: false, acs: false }); });
}());

