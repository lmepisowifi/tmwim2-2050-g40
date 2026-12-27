#!/bin/bash
# An update of the Tailscale module when the flash has too little room for the old and the new programs at once
# (the router has 30 MB, 25 are used). The new programs are random bytes of the size of the real ones.
. "$(dirname "$0")/../lib/env.sh" || exit 1; . "$LIB/updates.sh"
fast_sleep '4|5'
T=$L/tailscale; D_=6449940; C_=5309372
pkg() { # VERSION DAEMON_BYTES CLI_BYTES - puts that release on the "server"
    rm -rf /tmp/p; mkdir -p /tmp/p/tailscale /tmp/p/www2/cgi-bin "$SRV/main" "$SRV/rel/v$1"
    cp "$REPO"/tailscale/{tailscale_ctl.sh,tun.ko,LICENSE,BUILDINFO,UPSTREAM_VERSION} /tmp/p/tailscale/
    head -c $2 /dev/urandom > /tmp/p/tailscale/tailscaled-small; head -c $3 /dev/urandom > /tmp/p/tailscale/tailscale-small; chmod 755 /tmp/p/tailscale/*small
    cp "$REPO/www2/tailscale.html" /tmp/p/www2/; cp "$REPO/www2/cgi-bin/tailscale.cgi" /tmp/p/www2/cgi-bin/
    local f=$SRV/rel/v$1/t.tar.gz; tar -czf $f -C /tmp/p tailscale www2
    printf 'id=tailscale\nname=Tailscale VPN\nversion=%s\nurl=%s\nsha256=%s\nsize=%s\ndescription=d\n' $1 "$GHREL/v$1/t.tar.gz" "$(sha $f)" $(stat -c %s $f) > "$SRV/main/modules.txt"
}
fresh() { mount -o remount,size=300m $L; router; mkdir -p $L/modules; echo installed > $L/modules/tailscale.state; echo 1.0.0 > $L/modules/tailscale.version; }   # the real programs are in the repository
room() { busybox sync; mount -o remount,size=$(($(du -sk $L | cut -f1) + $1))k $L; }       # KB free
mc() { sh $L/module_ctl.sh "$@"; }
sums() { sha256sum < $T/tailscaled-small; sha256sum < $T/tailscale-small; }
same_as_new() { cmp -s $T/tailscaled-small /tmp/p/tailscale/tailscaled-small && cmp -s $T/tailscale-small /tmp/p/tailscale/tailscale-small && echo new || echo "not new"; }
left() { find $L -name '*.mod_new' -o -name '.mod_stage.*' | wc -l; }
ver_() { cat $L/modules/tailscale.version; }

sect "5 MB free: the update goes through"
fresh; pkg 1.0.1 $((D_ + 100000)) $((C_ + 50000)); room 5120
OUT=$(mc install tailscale); ck "answer" "$OUT" '{"ok":true,"version":"1.0.1"}'; ck "version" "$(ver_)" 1.0.1; ck "programs" "$(same_as_new)" new; ck "can be run" "$([ -x $T/tailscaled-small ] && [ -x $T/tailscale-small ] && echo yes)" yes
ck "nothing left behind" "$(left)" 0

sect "1 MB free and new programs of the same size"
fresh; pkg 1.0.1 $D_ $C_; room 1100; OUT=$(mc install tailscale); ck "answer" "$OUT" '{"ok":true,"version":"1.0.1"}'; ck "programs" "$(same_as_new)" new

sect "it grows by more than what is free: refused, the old one is not touched"
fresh; pkg 1.0.1 $((D_ + 6000000)) $C_; room 5120; before=$(sums)
OUT=$(mc install tailscale); ck "answer" "$OUT" '{"ok":false,"error":"no_space"}'; ck "old programs as before" "$(sums)" "$before"; ck "version" "$(ver_)" 1.0.0; ck "nothing left behind" "$(left)" 0

sect "a power cut after the old programs were removed: the next check puts them back"
fresh; pkg 1.0.1 $D_ $C_; room 5120; rm $T/tailscaled-small $T/tailscale-small
mc auto_update; ck "version" "$(ver_)" 1.0.1; ck "programs" "$(same_as_new)" new
sect "... and after the first of the two new ones was written"
fresh; pkg 1.0.1 $D_ $C_; room 5120; rm $T/tailscaled-small $T/tailscale-small; cp /tmp/p/tailscale/tailscaled-small $T/; mkdir -p $L/.mod_stage.tailscale
mc reconcile; mc auto_update; ck "version" "$(ver_)" 1.0.1; ck "programs" "$(same_as_new)" new; ck "nothing left behind" "$(left)" 0

sect "a new installation has no old programs to remove: refused as before"
fresh; rm -rf $T $L/www2/tailscale.html $L/www2/cgi-bin/tailscale.cgi; echo uninstalled > $L/modules/tailscale.state; rm $L/modules/tailscale.version; pkg 1.0.1 $D_ $C_; room 5120
OUT=$(mc install tailscale); ck "answer" "$OUT" '{"ok":false,"error":"no_space"}'; ck "no program on the flash" "$(ls $T 2>/dev/null | wc -l)" 0; ck "nothing left behind" "$(left)" 0

sect "with enough room nothing is removed first"
fresh; pkg 1.0.1 $D_ $C_; room 40000; OUT=$(mc install tailscale); ck "answer" "$OUT" '{"ok":true,"version":"1.0.1"}'; ck "programs" "$(same_as_new)" new
finish
