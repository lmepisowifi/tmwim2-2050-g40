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

/*
 * Seasonal theme of the login page (login.html), with a button to turn it off.
 *
 * One valley all year, with rice terraces and a bahay kubo: night in dark mode, day in light mode. The season changes what happens in it.
 * All of it is drawn here from simple shapes, so there are no pictures to download.
 *
 * Only decoration: behind the login card, never clickable, and login.html works the same without this file.
 * To look at a season on any day: /login.html?season=NAME (the names are in CALENDAR).
 */
(function () {
    'use strict';

    var KEY  = 'lme_season';
    var root = document.documentElement;
    var stage = null;                   // the drawing, only there while the theme is on

    // ── Calendar ──
    // The date comes from the phone or computer: the router's clock starts at 1970 until it is online.
    // Each line is the LAST day (month * 100 + day) of a season.
    var CALENDAR = [
        [ 102, 'newyear'],
        [ 106, 'lights'],               // until Three Kings
        [ 209, 'cool'],                 // amihan: cool, misty mornings and the citrus harvest
        [ 215, 'valentine'],
        [ 229, 'cool'],
        [ 531, 'summer'],
        [1027, 'rainy'],
        [1102, 'undas'],
        [1215, 'lights'],               // Christmas starts early here: only the lights at first
        [1230, 'christmas'],            // from the first Simbang Gabi
        [1231, 'newyear']
    ];

    function seasonOf(date) {
        var day = (date.getMonth() + 1) * 100 + date.getDate(), i = 0;
        while (day > CALENDAR[i][0]) i++;
        return CALENDAR[i][1];
    }

    // ── Drawing helpers ──
    function svg(box, body, attr) {
        return '<svg viewBox="' + box + '" ' + (attr || '') + '>' + body + '</svg>';
    }
    function path(d, fill, more) { return '<path d="' + d + '" fill="' + (fill || 'none') + '" ' + (more || '') + '/>'; }
    function line(d, color, width, more) {
        return path(d, '', 'stroke="' + color + '" stroke-width="' + width + '" stroke-linecap="round" ' + (more || ''));
    }
    function dot(x, y, r, fill, more) { return '<circle cx="' + x + '" cy="' + y + '" r="' + r + '" fill="' + fill + '" ' + (more || '') + '/>'; }
    var WIRE = 'var(--wire)', K = 'var(--k)', FLIP = 'transform="scale(-1 1)"';
    function at(x, y, s, body) { return '<g transform="translate(' + x + ' ' + y + ') scale(' + s + ')">' + body + '</g>'; }

    // One moving part. x: 'left:N' or 'right:N' in %, y: % from the top or a CSS length, w: width in px.
    // ahead: seconds its animation is ahead, so that they do not all move alike. more: 'wide' = only on a wide screen
    function part(cls, x, y, w, ahead, more, body) {
        return '<div class="' + cls + ' ' + (more || '') + '" style="' + x + '%;top:' + (y + 0 === y ? y + '%' : y) + ';width:' + w +
            'px;animation-delay:-' + ahead + 's">' + body + '</div>';
    }

    // A line that hangs in arcs along the top edge. each(x, y) draws one thing on it. Things of one color share one path: 80 lamps are few elements.
    function garland(colors, each, glow) {
        var W = 210, N = 12, H = 7, d = [], wire = 'M0 0', i, k, out;
        for (i = 0; i < N; i++) {
            wire += 'q' + W / 2 + ' 60 ' + W + ' 0';
            for (k = 0; k < H; k++) {
                var t = (k + .5) / H, n = i * H + k, c = n % colors.length;
                d[c] = (d[c] || '') + each((i + t) * W, 120 * t * (1 - t));
            }
        }
        out = line(wire, WIRE, 1.5);
        for (i = 0; i < colors.length; i++) out += glow
            ? '<g class="blink" style="animation-delay:-' + i * .9 + 's">' + line(d[i], colors[i], 20, 'opacity=".16"') + line(d[i], colors[i], 7) + '</g>'
            : path(d[i], colors[i]);
        return '<div class="garland">' + svg('0 0 2520 70', out) + '</div>';
    }
    function lamps() {
        return garland(['#ff5d5d', '#ffc83d', '#3ecf8e', '#4da3ff'], function (x, y) { return 'M' + x.toFixed(1) + ' ' + (y + 7).toFixed(1) + 'v2'; }, true);
    }
    function flags() {
        return garland(['#e4572e', '#f3a712', '#2a9d8f', '#e87ea1', '#3d7ea6'], function (x, y) {
            return 'M' + (x - 9).toFixed(1) + ' ' + y.toFixed(1) + 'h18l-9 21z';
        });
    }

    // Star lantern (parol): every point has a light and a dark half, like folded paper
    function star(R, r, light, dark) {
        var i, p = function (a, q) { a *= Math.PI / 180; return (q * Math.sin(a)).toFixed(1) + ' ' + (-q * Math.cos(a)).toFixed(1); };
        var a = '', b = '';
        for (i = 0; i < 360; i += 72) {
            a += 'M0 0L' + p(i - 36, r) + 'L' + p(i, R) + 'z';
            b += 'M0 0L' + p(i, R) + 'L' + p(i + 36, r) + 'z';
        }
        return path(a, light) + path(b, dark);
    }
    function parolBody() {
        var tail = 'M0 0c-5 14 4 22-3 40M0 0c0 16 1 26 1 46M0 0c6 14-3 24 6 39';
        return '<circle r="47" fill="none" stroke="#2f9e6e" stroke-width="3"/>' +
            '<circle r="47" fill="none" stroke="#ffd75e" stroke-width="6" stroke-linecap="round" pathLength="20" stroke-dasharray="0 1"/>' +
            at(-27, 42, 1, line(tail, '#e5484d', 3)) + at(27, 42, 1, line(tail, '#e5484d', 3)) +
            star(46, 20, '#ff6b5e', '#c9303a') + star(27, 11.5, '#ffe08a', '#f2ae2e') + dot(0, 0, 4, '#fff6d8');
    }
    function parol(x, y, w, ahead, cls) {
        return part('parol', x, y, w, ahead, cls, '<i></i>' + svg('-60 -190 120 290', line('M0-190V-47', WIRE, 1.5) + parolBody()));
    }

    // Firework: rings of dashes and dots, each one is a single circle
    function burst(x, y, w, ahead, a, b, cls) {
        var ring = function (r, w, dash, c, turn) {
            return '<circle r="' + r + '" fill="none" stroke="var(--f' + c + ')" stroke-width="' + w + '" pathLength="18" stroke-dasharray="' + dash + '"' +
                (turn ? ' transform="rotate(10)"' : '') + (dash[0] === '0' ? ' stroke-linecap="round"' : '') + '/>';
        };
        return part('burst', x, y, w, ahead, cls, svg('-50 -50 100 100',
            ring(12, 9, '.1 .9', b) + ring(27, 15, '.055 .945', a) + ring(39, 3.2, '0 1', b) + ring(46, 2, '0 1', a, 1)));
    }

    function cloud(x, y, w, ahead, cls) {
        return part('drift', x, y, w, ahead, cls, svg('0 0 200 70', path('M30 66a22 22 0 0 1 2-44 34 34 0 0 1 62-8 28 28 0 0 1 46 12 20 20 0 0 1 30 40z', 'var(--cloud)')));
    }

    function bat(x, y, w, ahead, cls) {
        var half = 'M0-4L2-8L3.5-5C9-10 16-11 24-8C20-5 19-2 19 1C16 0 13 1 12 4C9 2 6 3 4 5L0 9Z';
        return part('fly flap', x, y, w, ahead, cls, svg('-25 -12 50 24', path(half, 'var(--bat)') + path(half, 'var(--bat)', FLIP)));
    }

    function heart(x, y, w, ahead, color, cls) {
        return part('rise', x, y, w, ahead, cls, svg('0 0 24 46', line('M12 21q-3 6 0 12t0 12', WIRE, .7) +
            path('M12 21.5C5 16 2 12 2 7.8A5.2 5.2 0 0 1 12 5.6 5.2 5.2 0 0 1 22 7.8C22 12 19 16 12 21.5z', color) + line('M5 8.5q0-3 2.5-3.5', '#fff', 1.2, 'opacity=".6"')));
    }

    function kite(x, y, w, ahead, a, b, cls) {
        return part('sway', x, y, w, ahead, cls, svg('0 0 120 300', line('M50 44Q58 170 118 300', WIRE, .8) +
            line('M50 84c-10 12 8 18-2 32s6 18-3 32', a, 2) +
            path('M50 4L22 38 50 84z', a) + path('M50 4L78 38 50 84z', b) + line('M50 4V84M22 38H78', 'rgba(0,0,0,.25)', 1)));
    }

    var MOON = '<div class="disc"></div>', SUN = '<div class="disc sun"></div>';

    // Small stars, only in dark mode. A fixed sequence, not Math.random(): the sky is the same after every reload
    function stars() {
        var d = ['', ''], i, n = 7;
        for (i = 0; i < 70; i++) {
            n = (n * 137 + 71) % 1999;
            d[i % 2] += 'M' + (n * 1.7 % 1600).toFixed(0) + ' ' + (n * 7.3 % 520).toFixed(0) + 'h0';
        }
        return svg('0 0 1600 560', line(d[0], '#fff', 1.6) + line(d[1], '#fff', 2.4), 'class="stars" preserveAspectRatio="xMidYMin slice"');
    }

    // ── The valley ──
    // near = what stands in the foreground in this season. The middle 580 units are what a phone shows.
    function valley(near) {
        var frond = 'M0 0Q14-14 30-4Q15-8 0 0Q8-22 24-22Q9-16 0 0Q18-4 24 12Q14 2 0 0';
        var edge = 'stroke="var(--edge)" stroke-width="2"', palm = function (x, y, h, s) {
            return at(x, y, s, line('M0 0Q3 ' + -h / 2 + ' 8 ' + -h, K, 3.5) + at(8, -h, 1, path(frond, K) + path(frond, K, FLIP)));
        };
        return svg('0 0 1200 320',
            path('M0 150C60 120 110 70 170 84S260 140 320 118 430 34 500 54 600 130 680 108 800 22 880 46 1010 128 1080 100 1170 70 1200 82V320H0z', 'var(--far)') +
            path('M0 196C120 140 220 150 330 186S560 214 680 176 920 126 1010 160 1140 200 1200 178V320H0z', 'var(--mid)') +
            // rice terraces: each step has a bright edge, where the water stands
            line('M790 176C860 156 930 150 1000 172M770 192C860 170 950 166 1040 188M740 210C850 186 970 184 1090 206M60 186C130 164 200 162 270 186M20 206C120 180 220 178 330 206', 'var(--edge)', 2, 'opacity=".55"') +
            path('M-9 236H0C200 204 380 212 560 234S900 254 1200 216H1209V330H-9z', 'var(--g1)', edge) +
            path('M-9 256H0C180 236 330 244 520 260S900 276 1200 244H1209V330H-9z', 'var(--g2)', edge) +
            palm(872, 262, 74, 1) + palm(896, 262, 52, .9) + palm(262, 252, 60, .9) +
            // the bahay kubo
            at(812, 268, 1, line('M-22-18V0M-7-18V0M8-18V0M23-18V0M30-16L38 0M35-6H29', K, 3) +
            path('M-27-46H27V-15H-27zM-42-42L-20-76H20L42-42Q0-36-42-42z', K) + path('M-17-36H-3V-23H-17zM6-36H18V-23H6z', 'var(--win)')) +
            path('M-9 284H0C220 266 420 278 640 288S1020 296 1200 276H1209V330H-9z', 'var(--g1)', edge) +
            (near || ''),
            'class="valley" preserveAspectRatio="xMidYMax slice"');
    }

    function candle(x, y, h) {
        return at(x, y, 1, '<g class="blink" style="animation-delay:-' + x % 7 / 5 + 's">' + dot(0, -h - 7, 17, '#ffb84d', 'opacity=".22"') +
            path('M0 ' + (-h - 16) + 'q6 9 0 14q-6-5 0-14z', '#ffcf6b') + '</g>' + path('M-4 0V' + -h + 'h8V0z', 'var(--wax)'));
    }
    function pumpkin(x, y, s) {
        return at(x, y, s, line('M0-32q1-8 7-9', '#5d7a3a', 4) + '<path d="M-12-32a14 16 0 0 0 0 32h24a14 16 0 0 0 0-32z" fill="#c9560f"/><ellipse cy="-16" rx="14" ry="17" fill="#e8751a"/>' + 
            path('M-13-19l5-7 5 7zM3-19l5-7 5 7zM-14-12q14 6 28 0q-4 9-14 9t-14-9z', '#ffd98a'));
    }
    function citrus(x, y, s) {
        return at(x, y, s, line('M0 0V-22', K, 5) + path('M-26-30a17 17 0 0 1 10-24 19 19 0 0 1 33 0 17 17 0 0 1 9 24 16 16 0 0 1-22 8 17 17 0 0 1-30-8z', 'var(--leaf)') +
            line('M-14-36h0M-3-50h0M9-42h0M16-30h0M0-30h0M-18-46h0M12-55h0', '#f59a23', 7));
    }

    // ── The seasons ──
    // night / day: sky top, horizon, far mountains, hills, terrace, terrace 2, terrace edge, house and trees (window)
    // Day skies stay very light and night skies dark: the logo and "Loading…" are read on them.
    var EAVE = at(772, 243, .24, line('M0-68V-46', WIRE, 5) + parolBody());        // a small lantern at the house
    var LOOKS = {
        lights: {
            label: 'Christmas',
            night: '10141c 27394a 1c2936 16202a 14211f 101a19 35524c 0a0e12', day: 'eef3f8 dbe7f0 c3d3df a9c0c8 b4cfb4 a3c2a6 e8f3e4 4f5f5c',
            draw: function () { return stars() + valley(EAVE) + lamps(); }
        },
        christmas: {
            label: 'Christmas',
            night: '0f1122 3d2f52 262340 1b1b30 16232a 111b21 3b5a56 0a0c14', day: 'f1f2f9 fbe3d3 d9cad6 b6b5c6 a9c7b0 98b9a2 e9f4e6 4f5160',
            draw: function () {
                return stars() + valley(EAVE) + lamps() + parol('left:10', '-10px', 132, 2, 'wide') + parol('left:25', '-104px', 84, 4, 'wide') + parol('right:9', '-4px', 150, 0);
            }
        },
        newyear: {
            label: 'New Year',
            night: '0c0d1c 35234f 211a3a 181630 171f2c 121823 44506e 090a14', day: 'f2f1fa e6dcf0 cdc3dc b3aec9 b0c4c0 a0b6b4 edf3f0 525068',
            draw: function () {
                return stars() + valley() +
                burst('left:7', 12, 210, 0, 1, 2, 'wide') + burst('right:5', 20, 250, 2.5, 3, 1, 'wide') +
                burst('left:19', 46, 130, 3.1, 2, 3, 'wide') + burst('right:24', 1, 124, 4, 2, 4) +
                burst('left:29', 3, 84, 1.5, 4, 1) + burst('left:-9', 58, 120, .8, 4, 2) +
                burst('right:-13', 46, 130, 3.4, 1, 3);
            }
        },
        cool: {
            label: 'Cool season',
            night: '10161b 34505c 263c47 1b2c34 1a2b24 15231e 41604f 0b1213', day: 'eef4f6 dcebee c5d9df aac6cb b3cfa9 a2c199 eaf4e0 4e635c',
            draw: function () {
                return stars() + MOON + valley(citrus(330, 300, 1) + citrus(400, 308, 1.15) + citrus(478, 306, .9) + citrus(150, 296, 1) + citrus(90, 300, 1.2)) +
                '<div class="drift fog"></div><div class="drift fog fog2"></div>' +
                part('fly slow', 'left:12', 13, 120, 0, '', svg('0 0 120 60', line('M4 40q5-6 9 0q4-6 9 0M24 28q5-6 9 0q4-6 9 0M44 16q5-6 9 0q4-6 9 0M66 25q5-6 9 0q4-6 9 0M88 34q5-6 9 0q4-6 9 0', WIRE, 1.8)));
            }
        },
        valentine: {
            label: "Valentine's",
            night: '180f17 5a2a42 3a1e31 2a1726 24202a 1c1921 5b4352 12090f', day: 'fbf1f4 f9dbe2 e8c3cf d3aabb bccdb4 abc0a6 f3f3e6 6b4a58',
            draw: function () {
                return stars() + valley() + heart('left:1', 42, 54, 0, '#e5486b') + heart('left:20', 12, 38, 5, '#f58aa3', 'wide') +
                heart('left:12', 62, 30, 9, '#c9304f', 'wide') + heart('right:1', 26, 46, 3, '#f58aa3') +
                heart('right:17', 44, 60, 11, '#d93a5c', 'wide') + heart('right:1.5', 66, 34, 1, '#e5486b') +
                heart('left:1.5', 74, 32, 12, '#f58aa3') + heart('right:9', 8, 28, 14, '#c9304f', 'wide');
            }
        },
        summer: {
            label: 'Summer',
            night: '19110f 8a3d1a 55281b 371c16 33251a 281d15 7a5a34 120a08', day: 'eef6fb fdecc8 e6d5b0 cfc193 d9cf8d c9bd78 f6efc6 6e5a3c',
            draw: function () {
                return SUN + valley() + flags() + kite('left:10', 22, 104, 0, '#e4572e', '#f3a712') +
                kite('right:12', 26, 78, 3, '#2a9d8f', '#e9c46a', 'wide');
            }
        },
        rainy: {
            label: 'Rainy season',
            night: '0f1517 2b4247 20343a 182a2e 183326 122a1f 4b8a72 0a1212', day: 'e9eef1 d3dfe3 b9cad0 9db5b9 9cc78f 86b67d e2f2ea 465a57',
            draw: function () {
                // one tile of drops that repeats and moves by exactly its own size (sn-rain): a whole shower for one moving part
                return valley() + '<svg class="rain"><defs><pattern id="sn-drops" width="240" height="240" patternUnits="userSpaceOnUse">' +
                line('M31 12l-7 35M118 58l-6 30M203 20l-7 35M74 118l-6 30M168 128l-7 35M226 176l-5 25M22 190l-6 30M130 200l-6 30', 'var(--rain)', 1.5) +
                line('M62 40l-3 15M150 92l-3 15M12 96l-3 15M190 88l-3 15M100 176l-3 15M56 222l-3 15M182 214l-3 15M88 8l-3 15', 'var(--rain)', 1) +
                '</pattern></defs><rect width="100%" height="100%" fill="url(#sn-drops)"/></svg>' +
                cloud('left:-4', '-14px', 250, 0) + cloud('left:24', '-34px', 190, 9, 'wide') +
                cloud('right:-6', '-6px', 290, 16) + cloud('right:27', '-44px', 210, 5);
            }
        },
        undas: {
            label: 'Undas',
            night: '120d1a 452a5c 2c1d42 1f1631 1c1a28 161420 4c3f63 0b0712 ffa53a', day: 'f3eff6 eadcea cdbcd6 b09fc0 b3b29f a2a18f ece8d8 453a55',
            draw: function () {
                return stars() + MOON + valley(candle(352, 303, 20) + candle(372, 307, 30) + candle(394, 306, 15) + candle(566, 312, 26) + candle(588, 313, 17) +
                    pumpkin(452, 312, 1) + pumpkin(500, 314, .72) + pumpkin(912, 306, .9) + candle(952, 304, 24) + candle(972, 303, 15) + candle(180, 300, 24) + candle(202, 302, 15)) +
                bat('left:11', 9, 66, 0) + bat('left:24', 30, 42, 3, 'wide') + bat('right:9', 36, 52, 5, 'wide') +
                bat('right:22', 9, 38, 2) + bat('left:2', 56, 34, 4);
            }
        }
    };
    var NAMES = ['top', 'low', 'far', 'mid', 'g1', 'g2', 'edge', 'k', 'win'];

    function vars(list) {
        return list.split(' ').map(function (c, i) { return '--' + NAMES[i] + ':#' + c; }).join(';') + ';';
    }

    // All in the list is inside #season. Without the animation it is the still picture for "reduced motion"
    var DAY = 'html[data-bs-theme=light] #season', CSS =
        '#season{position:fixed;top:0;right:0;bottom:0;left:0;z-index:0;overflow:hidden;background:linear-gradient(var(--top) 25%,var(--low) 82%);' +
            '--wire:rgba(255,255,255,.38);--cloud:#34464b;--rain:rgba(170,205,215,.4);--wax:#e9dfc8;--leaf:#2c5a3a;--bat:#7d5aa3;--fog:rgba(200,225,232,.2);--win:#ffc45a;' +
            '--f1:#ffd166;--f2:#ff6b7a;--f3:#6fd3ff;--f4:#8ce99a;--disc:#f4ecd2;--halo:rgba(244,236,210,.1);pointer-events:none}' +
        DAY + '{--wire:rgba(40,45,60,.42);--cloud:#fff;--rain:rgba(70,110,130,.36);--wax:#fffaf0;--leaf:#6fa06a;--bat:#5a4870;--fog:rgba(255,255,255,.85);--win:#ffe0a0;' +
            '--f1:#e09a00;--f2:#e0455a;--f3:#2b8fd0;--f4:#2fa35a;--disc:#fff;--halo:rgba(255,255,255,.5)}' + ['',
        '*{pointer-events:none}',
        'div,#season>svg{position:absolute}',
        'div svg{display:block;width:100%;height:auto;overflow:visible}',
        '.valley{left:0;bottom:0;width:100%;height:38%;min-height:200px;max-height:430px;overflow:visible}',
        '.stars{left:0;top:0;width:100%;height:62%;opacity:.5}',
        '.garland{top:0;left:50%;margin-left:-1260px;width:2520px}',
        '.parol,#season .sway,#season .drift,#season .fly,#season .flap svg{transform-origin:50% 0;animation:sn-swing 7s ease-in-out infinite alternate}',
        '.parol i{position:absolute;left:-40%;right:-40%;top:32%;bottom:0;background:radial-gradient(closest-side,rgba(255,190,90,.38),rgba(255,190,90,0))}',
        '.disc{right:11%;top:9%;width:110px;height:110px;border-radius:50%;background:var(--disc);box-shadow:0 0 0 20px var(--halo),0 0 0 46px var(--halo)}',
        '.sun{--disc:#ff9d42;--halo:rgba(255,157,66,.12);right:auto;left:14%;top:auto;bottom:16%;width:190px;height:190px}',
        '.fog{left:-20%;bottom:15%;width:90%;height:90px;background:radial-gradient(closest-side,var(--fog),rgba(200,225,232,0))}',
        '.fog2{left:30%;bottom:24%;animation-delay:-20s}',
        '.rain{left:-60px;top:-300px;width:calc(100% + 120px);height:calc(100% + 300px);animation:sn-rain 1.2s linear infinite}',
        '.drift{animation-name:sn-drift;animation-duration:38s}',
        '.sway{transform-origin:100% 100%}',
        '.rise{animation:sn-rise 16s linear infinite}',
        '.burst{animation:sn-burst 5s ease-out infinite}',
        '.fly{animation-name:sn-fly}',
        '.slow{animation-duration:40s}',
        '.flap svg{animation-name:sn-flap;animation-duration:.34s}',
        '.blink{animation:sn-blink 3.6s steps(1) infinite}'].join('#season ') +
        // save the battery: nothing moves in a tab nobody sees, or under the blurred "Loading…" cover
        '#season.rest *,#overlay.visible~#season *{animation-play-state:paused!important}' +
        DAY + ' .stars{display:none}' + DAY + ' .sun{--disc:#ffc93c;--halo:rgba(255,201,60,.22)}' +
        '@keyframes sn-swing{from{transform:rotate(-3deg)}to{transform:rotate(3deg)}}' +
        '@keyframes sn-rain{to{transform:translate(-48px,240px)}}' +
        '@keyframes sn-drift{to{transform:translateX(70px)}}' +
        '@keyframes sn-rise{0%{transform:translateY(40vh);opacity:0}15%,80%{opacity:1}100%{transform:translateY(-40vh);opacity:0}}' +
        '@keyframes sn-burst{0%{transform:scale(.1);opacity:0}6%{opacity:1}30%,45%{transform:none;opacity:1}72%,100%{transform:scale(1.08) translateY(6px);opacity:0}}' +
        '@keyframes sn-fly{0%{transform:translate(-20px,8px)}50%{transform:translate(25px,-16px)}100%{transform:translate(60px,10px)}}' +
        '@keyframes sn-flap{to{transform:scaleX(.62)}}' +
        '@keyframes sn-blink{0%,100%{opacity:1}30%{opacity:.75}50%{opacity:.5}75%{opacity:.85}}' +
        '@media (prefers-reduced-motion:reduce){#season *{animation:none!important}}' +
        // A narrow screen: only what fits beside the logo and the card
        '@media (max-width:819px){#season .wide{display:none}#season .valley{height:210px}#season .parol{right:6px!important;top:-84px!important;width:80px!important}' +
            '#season .disc{right:7%;top:14px;width:52px;height:52px}#season .sun{left:-34px;bottom:120px;right:auto;top:auto;width:150px;height:150px}' +
            '#season .sway{left:0!important;width:52px!important}#season .rise{width:30px!important}}@media (max-height:480px){#season .garland{display:none}}' +
        // the card stands in front of the valley
        '.season-on .login-wrap{background:none;position:relative;z-index:1}' +
        // The button: 40 px to touch, but its box is 32 px like the light/dark button. On a phone the notices do not cover it
        '.login-theme-slot{display:flex}.season-btn{width:40px;height:40px;margin:-4px 0 -4px 4px;padding:0;border:0;background:none;cursor:pointer}' +
        '.season-btn span{display:flex;align-items:center;justify-content:center;width:32px;height:32px;margin:4px;border:1px solid var(--border-color);border-radius:4px;color:var(--text-secondary)}' +
        '.season-btn:hover span{background:var(--bg-surface-hover)}.season-btn:focus{outline:0}.season-btn:focus-visible span{border-color:var(--accent-color);box-shadow:0 0 0 3px var(--focus-ring-color)}' +
        '.season-btn .no{display:none}.season-btn[aria-pressed=false] .no{display:inline}.season-btn[aria-pressed=false] .pic{filter:grayscale(1);opacity:.55}' +
        '.season-on .login-theme-slot .lme-theme-btn,.season-on .season-btn span{background:var(--bg-surface)}';

    // ── On, off and the button ──
    function icon(name) {
        var pic = {
            lights: star(11, 4.6, '#ff6b5e', '#c9303a') + star(6, 2.6, '#ffe08a', '#f2ae2e'),
            newyear: '<circle r="7.5" fill="none" stroke="#e5484d" stroke-width="6" pathLength="8" stroke-dasharray=".3 .7"/>' + dot(0, 0, 2.2, '#f2ae2e'),
            cool: citrus(0, 12, .4),
            valentine: path('M0 10C-7 4.5-10 .5-10-3.5A5.2 5.2 0 0 1 0-5.7 5.2 5.2 0 0 1 10-3.5C10 .5 7 4.5 0 10z', '#e5486b'),
            summer: dot(0, 0, 5, '#f3a712') + line('M0-8.5v-2M0 8.5v2M-8.5 0h-2M8.5 0h2M-6-6l-1.4-1.4M6-6l1.4-1.4M-6 6l-1.4 1.4M6 6l1.4 1.4', '#f3a712', 2),
            rainy: path('M-6 3a4.5 4.5 0 0 1 0-9 6.5 6.5 0 0 1 12 0 4.5 4.5 0 0 1 0 9z', '#7fa9b8') + line('M-5 6.5l-1 3M0 6.5l-1 3M5 6.5l-1 3', '#3d9bd0', 1.8),
            undas: pumpkin(0, 10.5, .45)
        };
        return '<span>' + svg('-12 -12 24 24', '<g class="pic" style="--leaf:#4c9a5b;--k:#7a5a3a">' + (pic[name] || pic.lights) + '</g>' +
            '<g class="no">' + line('M-10-10L10 10', 'var(--bg-body)', 5) + line('M-10-10L10 10', 'currentColor', 2) + '</g>', 'width="22" height="22" aria-hidden="true"') + '</span>';
    }

    function show(name) {
        var look = LOOKS[name];
        stage = document.createElement('div');
        stage.id = 'season';
        stage.className = name;
        stage.setAttribute('aria-hidden', 'true');
        stage.innerHTML = '<style>#season{' + vars(look.night) + '}html[data-bs-theme=light] #season{' + vars(look.day) + '}</style>' + look.draw();
        rest();
        document.body.appendChild(stage);           // after #overlay: see the rule for "Loading…" above
        root.classList.add('season-on');
    }

    function hide() {
        if (stage) stage.parentNode.removeChild(stage);
        stage = null;
        root.classList.remove('season-on');
    }

    function rest() { if (stage) stage.classList.toggle('rest', document.hidden); }

    function start() {
        var slot = document.getElementById('lme-theme-slot');
        if (!slot) return;          // no place for the button: show nothing that cannot be turned off

        var asked = /[?&]season=([a-z]+)/.exec(location.search);
        var name = asked && LOOKS.hasOwnProperty(asked[1]) ? asked[1] : seasonOf(new Date());
        var on = true;
        try { on = localStorage.getItem(KEY) !== 'off'; } catch (e) { /* private mode: always on at first */ }

        var style = document.createElement('style');
        style.textContent = CSS;
        document.head.appendChild(style);

        var b = document.createElement('button');
        b.type = 'button';
        b.className = 'season-btn';
        b.innerHTML = icon(name);
        b.setAttribute('aria-label', LOOKS[name].label + ' theme');

        function sync() {
            b.setAttribute('aria-pressed', on ? 'true' : 'false');
            b.title = LOOKS[name].label + ' theme is ' + (on ? 'on' : 'off') + '. Click to turn it ' + (on ? 'off.' : 'on.');
            if (on) show(name); else hide();
        }
        b.addEventListener('click', function () {
            on = !on;
            try { localStorage.setItem(KEY, on ? 'on' : 'off'); } catch (e) { /* only for this visit */ }
            sync();
        });
        document.addEventListener('visibilitychange', rest);
        slot.appendChild(b);
        sync();
    }

    window.lmeSeason = { seasonOf: seasonOf };      // for tests
    start();
})();
