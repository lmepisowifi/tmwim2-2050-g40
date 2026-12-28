#!/bin/bash
# The Doom module: what a release packs for it; a new installation on April 1 only (by the date the page sends), an update on any
# day; keys reach the running game, one line each; a removal ends the game and leaves nothing. A script stands in for the game.
. "$(dirname "$0")/../lib/env.sh" || exit 1; . "$LIB/updates.sh"
fast_sleep '4|5'
mc() { sh $L/module_ctl.sh "$@"; }
ask() { # FILE QUERY [BODY] - the answer's last line
    printf '%s' "${3-}" | HTTP_COOKIE=session=abcdef QUERY_STRING=$2 CONTENT_LENGTH=$(printf '%s' "${3-}" | wc -c) sh $L/www2/cgi-bin/$1 | tail -n 1; }
job() { wait_for '[ "$(cat /tmp/module_status_doom 2>/dev/null)" = done ]' 60; cat /tmp/module_result_doom; }
pkg() { # VERSION - puts that release on the "server"; the program writes what arrives on the key pipe to /tmp/keys.log
    rm -rf /tmp/p; mkdir -p /tmp/p/doom /tmp/p/www2/cgi-bin "$SRV/main" "$SRV/rel/v$1"
    printf '#!/bin/sh\n# %s\nexec 3<>"$DOOM_KEYS"\nwhile read -r l <&3; do echo "$l" >> /tmp/keys.log; done\n' "$1" > /tmp/p/doom/doomlme
    echo wad > /tmp/p/doom/doom1.wad; cp "$REPO/doom/LICENSE" /tmp/p/doom/
    cp "$REPO/www2/doom.html" /tmp/p/www2/; cp "$REPO/www2/cgi-bin/doom.cgi" /tmp/p/www2/cgi-bin/; chmod 644 /tmp/p/doom/doomlme
    local f=$SRV/rel/v$1/d.tar.gz; tar -czf $f -C /tmp/p doom www2
    printf 'id=doom\nname=Doom\nversion=%s\nurl=%s\nsha256=%s\nsize=%s\ndescription=d\n' $1 "$GHREL/v$1/d.tar.gz" "$(sha $f)" $(stat -c %s $f) > "$SRV/main/modules.txt"
}
there() { (cd $L && ls doom/doomlme doom/doom1.wad www2/doom.html www2/cgi-bin/doom.cgi 2>/dev/null | wc -l); }

sect "what a release packs"
# a module is only packed again when its files changed since its last release, so change one first
gh_copy; echo >> "$S/w/www2/doom.html"; gh_push "a change to Doom"
ck "the release step" "$(gh_release $NEXT)" 0
f=$S/rel/v$NEXT/lmepisowifi-doom-$NEXT.tar.gz
ck "the module's files" "$(tar -tzf $f | grep -v '/$' | sort | tr '\n' ' ')" "doom/LICENSE doom/doom1.wad doom/doomlme www2/cgi-bin/doom.cgi www2/doom.html "
ck "none of them in the base package" "$(tar -tzf $S/rel/v$NEXT/lmepisowifi-$NEXT.tar.gz | grep -c '^doom/\|doom\.html\|doom\.cgi')" 0
ck "it is in the registry of Dev" "$(mod_ver channels/dev/modules.txt doom)" $NEXT

sect "a new installation: April 1 only"
router; mkdir -p $L/modules /tmp/sessions; date +%s > /tmp/sessions/abcdef; rm -rf $L/doom $L/www2/doom.html $L/www2/cgi-bin/doom.cgi /tmp/keys.log
pkg 1.0.1
ck "no date" "$(ask modules.cgi action=install id=doom)" '{"ok":false,"error":"april_only"}'
ck "another day" "$(ask modules.cgi 'action=install&today=0402' id=doom)" '{"ok":false,"error":"april_only"}'
ck "nothing was installed" "$(there)" 0
ck "April 1" "$(ask modules.cgi 'action=install&today=0401' id=doom)" '{"ok":true,"started":true}'
ck "answer" "$(job)" '{"ok":true,"version":"1.0.1"}'
ck "all files" "$(there)" 4; ck "can be run" "$([ -x $L/doom/doomlme ] && echo yes)" yes

sect "an update of the installed module: any day"
pkg 1.0.2; rm -f /tmp/module_status_doom
ck "December 26" "$(ask modules.cgi 'action=install&today=1226' id=doom)" '{"ok":true,"started":true}'
ck "answer" "$(job)" '{"ok":true,"version":"1.0.2"}'

sect "keys reach the game, the last one of a request too"
ck "no game yet" "$(ask doom.cgi action=key k=d13)" '{"ok":false,"error":"not_running"}'
ask doom.cgi action=stream > /dev/null 2>&1 < /dev/null &
wait_for 'grep -q doomlme /proc/$(cat /tmp/doom/pid 2>/dev/null)/cmdline 2>/dev/null' 10; p=$(cat /tmp/doom/pid)
ck "one key" "$(ask doom.cgi action=key k=d13)" '{"ok":true}'
ask doom.cgi action=key k=u13 > /dev/null; ask doom.cgi action=key k=d173,u173,x9,d9999 > /dev/null
wait_for '[ "$(wc -l < /tmp/keys.log 2>/dev/null)" = 4 ]' 10
ck "one line each, junk left out" "$(tr '\n' ';' < /tmp/keys.log)" 'd 13;u 13;d 173;u 173;'
ck "no session: nothing" "$(HTTP_COOKIE= QUERY_STRING=action=stop sh $L/www2/cgi-bin/doom.cgi | head -n 1 | tr -d '\r')" "Status: 302 Found"

sect "removal ends the game and leaves nothing"
ck "answer" "$(mc uninstall doom)" '{"ok":true}'
ck "the game has ended" "$(wait_for '! grep -q doomlme /proc/'$p'/cmdline 2>/dev/null' 5; grep -c doomlme /proc/$p/cmdline 2>/dev/null || echo 0)" 0
ck "no files" "$(there)" 0; ck "no folder" "$([ -e $L/doom ] && echo there || echo gone)" gone
finish
