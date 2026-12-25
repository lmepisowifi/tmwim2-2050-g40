#!/bin/bash
# Making a release: release.sh, the real steps of release.yml and promote.yml, and promote.sh, against a private copy of the repository.
# A release goes to Dev only, the customers' routers get exactly the same files when it is given to Stable, and nothing goes back by mistake.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/updates.sh"
gh_copy || { cat "$S/log"; ck "a copy of the repository" no yes; finish; }
B=$BASE; V1=$NEXT; V2=${V1%.*}.$((${V1##*.} + 1)); V3=${V1%.*}.$((${V1##*.} + 2)); export PATH=$S/bin:$PATH
all() { echo "$(main_ver channels/dev/manifest.txt) $(main_ver manifest.txt) $(main_ver channels/lts/manifest.txt)"; }; latest() { basename "$(dirname "$S"/rel/*/.latest)"; }; new() { echo "$2" >> "$S/w/$1"; gh_push "$2"; }
newinstall() { git -C "$S/o.git" show main:dist/lmepisowifi-default.tar.gz | tar -xzO VERSION; }; list() { tar -tzf "$S/rel/v$1/$2" | sed 's,^\./,,;s,/$,,'; }
rel() { local c; c=$(gh_release "$1"); [ "$c" = 0 ] || tail -n 15 "$S/log" >&2; echo "$c"; }
refused() { local w=$1 b; b=$(all); shift; ck "$w: refused, nothing changes" "$(gh_promote "$@") $(all)" "1 $b"; }

sect "release $V1"
ck "at first all channels are at $B" "$(all)" "$B $B $B"; M=$(main_file manifest.txt | md5sum); mkdir -p "$S/w/tests"; echo x > "$S/w/tests/only-for-tests"; echo "# changed" >> "$S/w/src/acs/README.md"; new CHANGELOG.md "- in $V1"
ck "release.yml" "$(rel "$V1")" 0; ck "only Dev has it" "$(all)" "$V1 $B $B"; ck "the file that the customers' routers read did not change" "$(main_file manifest.txt | md5sum)" "$M"; ck "a pre-release; new installs still get $B" "$([ -e "$S/rel/v$V1/.pre" ] && echo pre) $(latest)" "pre v$B"
f=lmepisowifi-$V1.tar.gz; ck "Dev names the file that is on GitHub, with its checksum" "$(main_ver channels/dev/manifest.txt url) $(main_ver channels/dev/manifest.txt sha256)" "$GHREL/v$V1/$f $(sha "$S/rel/v$V1/$f")"
ck "and the one for new installs" "$(main_ver channels/dev/manifest.txt default_url) $(main_ver channels/dev/manifest.txt default_sha256)" "$GHREL/v$V1/lmepisowifi-default.tar.gz $(sha "$S/rel/v$V1/lmepisowifi-default.tar.gz")"
COMP=$(sed -n 's/^COMPONENTS="\(.*\)"/\1/p' "$S/w/ota.sh"); ck "the package has all parts that ota.sh exchanges, and nothing else" "$(list "$V1" $f | cut -d/ -f1 | sort -u | tr '\n' ' ')" "$(printf '%s\n' $COMP | sort | tr '\n' ' ')"
ck "the package for new installs has no module, and a version" "$(list "$V1" lmepisowifi-default.tar.gz | grep -cE '^(hotspot|sch|iptables|tailscale|lmehspt.sh)|hotspot.*html|tailscale.html') $(tar -xzOf "$S/rel/v$V1/lmepisowifi-default.tar.gz" VERSION)" "0 $V1"
ck "tests and settings are in no package" "$(for x in "$S/rel/v$V1"/*.gz; do tar -tzf "$x"; done | grep -E 'tests/|globals.env|(^|/)ota.env|hotspot_data')" ""
ck "the NodeMCU firmware in the package is the one that is announced" "$(main_ver channels/dev/manifest.txt nodemcu_md5)" "$(tar -xzOf "$S/rel/v$V1/$f" hotspot/firmware/coin_nodemcu.bin | md5sum | cut -d' ' -f1)"

sect "modules"
h=$(mod_ver channels/dev/modules.txt hotspot); new lmehspt.sh "# changed"; ck "release $V2, the Hotspot module changed" "$(rel "$V2")" 0; ck "it has a new version in Dev, not in Stable" "$(mod_ver channels/dev/modules.txt hotspot) $(mod_ver modules.txt hotspot | grep -c "$V2")" "$V2 0"
m=lmepisowifi-hotspot-$V2.tar.gz; ck "its package has the files that module_ctl.sh removes at an uninstall" "$(for x in hotspot lmehspt.sh sch iptables www2/cgi-bin/hotspot.cgi www2/hotspot.html; do list "$V2" $m | grep -qx "$x" || echo "no $x"; done)" ""
t=$(mod_ver channels/dev/modules.txt tailscale); new www2/index.html "<!-- changed -->"; ck "release $V3, only an admin page changed" "$(rel "$V3")" 0; ck "the modules stay as they are, no router loads them again" "$(mod_ver channels/dev/modules.txt hotspot) $(mod_ver channels/dev/modules.txt tailscale) $(mod_ver channels/dev/modules.txt acs) $(ls "$S/rel/v$V3" | grep -c 'hotspot\|tailscale\|acs')" "$V2 $t $V1 0"

a=lmepisowifi-acs-$V1.tar.gz; ck "Access Points has a package of its own, made once, and is in no other one" "$(mod_ver channels/dev/modules.txt acs) $(list "$V1" $a | grep -xE 'acs/acsd|acs/acs_ctl.sh|acs/LICENSE|www2/acs.html|www2/cgi-bin/acs.cgi' | wc -l) $(for x in $f lmepisowifi-default.tar.gz; do list "$V1" $x | grep -cE '^acs/|acs.(html|cgi)|^src/'; done | tr '\n' ' ')" "$V1 5 0 0 "
sect "to Stable"
refused "a version to Long-term that Stable never had" lts "$V1"; refused "a version that does not exist" stable 99.9.9; refused "nonsense" stable '1.6;id'; refused "a channel that does not exist" beta "$V1"
p=$S/rel/v$V2/lmepisowifi-$V2.tar.gz; cp "$p" "$S/keep"; echo x >> "$p"; refused "a file that is not the one that Dev had" stable "$V2"; rm "$p"; refused "a file that is gone" stable "$V2"; cp "$S/keep" "$p"
ck "$V1 to Stable" "$(gh_promote stable "$V1")" 0; ck "Stable has it, Long-term goes along" "$(all)" "$V3 $V1 $V1"; ck "the same file as in Dev" "$(main_ver manifest.txt sha256)" "$(sha "$S/rel/v$V1/$f")"; ck "new installs get it" "$(latest) $(newinstall) $([ -e "$S/rel/v$V1/.pre" ] && echo pre)" "v$V1 $V1 "
ck "the version of the module is the one of that release" "$(mod_ver modules.txt hotspot)" "$h"; H=$(git -C "$S/o.git" rev-parse main); ck "a second time nothing happens" "$(gh_promote stable "$V1") $(git -C "$S/o.git" rev-parse main)" "0 $H"
ck "Long-term gets a version of its own" "$(gh_promote lts "$V1") $(main_ver channels/lts/manifest.txt follows)" "0 "; ck "Stable without a number: the newest of Dev" "$(gh_promote stable) $(all)" "0 $V3 $V3 $V1"
has "the list of changes of Stable" "$(main_file channels/stable/CHANGELOG.md)" "- in $V1"; refused "back to a lower version" stable "$V1"; ck "only with force" "$(gh_promote stable "$V1" true) $(all) $(latest) $(newinstall)" "0 $V3 $V1 $V1 v$V1 $V1"
# somebody pushes to main while it runs
cat > "$S/bin/git" <<A
#!/bin/bash
[ "\$1" != push ] || [ -e $S/raced ] || { touch $S/raced; cd $S/w; $(command -v git) pull -q --rebase origin main; echo r >> README.md; $(command -v git) commit -qam race; $(command -v git) push -q origin HEAD:main; cd - > /dev/null; }
exec $(command -v git) "\$@"
A
chmod 755 "$S/bin/git"; hash -r; ck "a push to main meanwhile: both are there" "$(gh_promote stable "$V3") $(all) $(git -C "$S/o.git" log --format=%s -5 main | grep -cx race)" "0 $V3 $V3 $V1 1"
rm "$S/raced"; NEXT=${V1%.*}.$((${V1##*.} + 3)); ck "a push to main while release.yml runs: Dev gets the release all the same (exit code, version in Dev)" "$(gh_release "$NEXT") $(main_ver channels/dev/manifest.txt)" "0 $NEXT"
ck "and the push is still there" "$(git -C "$S/o.git" log --format=%s -6 main | grep -cx race)" 2; rm "$S/bin/git"; hash -r; ck "the workflow run again for the same release" "$(rel "$NEXT") $(main_ver channels/dev/manifest.txt)" "0 $NEXT"

sect "a run that is started again"
x=$S/rel/v$NEXT/lmepisowifi-$NEXT.tar.gz; h=$(sha "$x"); H=$(git -C "$S/o.git" rev-parse main); new www2/index.html "<!-- later -->"; H=$(git -C "$S/o.git" rev-parse main)
ck "of a version that is out: its files stay as the routers know them" "$(rel "$NEXT") $(sha "$x") $(git -C "$S/o.git" rev-parse main)" "0 $h $H"; ck "of an older one: refused, Dev does not go back" "$(gh_release "$V2") $(all | cut -d' ' -f1) $(git -C "$S/o.git" rev-parse main)" "1 $NEXT $H"
T=${V1%.*}.$((${V1##*.} + 9)); g fetch -q origin; g tag "v$T" origin/main; g push -q origin "v$T"; new www2/login.html "<!-- not tested -->"; ck "code that came to main after the tag was tested is not released" "$(gh_release "$T") $(all | cut -d' ' -f1) $(ls "$S/rel" | grep -c "v$T")" "1 $NEXT 0"; git -C "$S/o.git" tag -d "v$T" > /dev/null; g tag -d "v$T" > /dev/null
sect "the copy at jsDelivr"
D=$(git -C "$S/o.git" ls-tree --name-only main dist/); ck "only the newest three and those of the channels are kept" "$(echo "$D" | sed -n 's,^dist/lmepisowifi-\([0-9.]*\)\.tar.gz,\1,p' | sort -V | tr '\n' ' ')" "$( { printf '%s\n' $V2 $V3 $NEXT; all | tr ' ' '\n'; } | sort -uV | tr '\n' ' ')"
ck "all files together stay below what it takes" "$([ "$(git -C "$S/o.git" ls-tree -r -l main | awk '{s+=$4} END{print int(s/1e6)}')" -lt 45 ] && echo yes)" yes

sect "release.sh"
cd "$S/w"; git fetch -q --tags; git reset -q --hard origin/main; V=${V1%.*}.$((${V1##*.} + 4)); r() { local a=$1; shift; echo "$a" | bash ./release.sh "$@" > "$S/out" 2>&1; echo $?; }; tag() { git -C "$S/o.git" rev-parse -q --verify "refs/tags/$1^{commit}"; }
ck "release.sh channels" "$(bash ./release.sh channels | sed -n 's/^ *\([A-Z][a-z-]*\) *: \([0-9.]*\).*/\1 \2/p' | tr '\n' ' ')" "Dev $NEXT Stable $V3 Long-term $V1 "
echo "- new" >> CHANGELOG.md; r n "a change" > /dev/null; ck "answer no: nothing is sent" "$(tag "v$V") $(git -C "$S/o.git" log -1 --format=%s main | grep -c 'a change')" " 0"
ck "answer yes" "$(r y "a change")" 0; ck "the next number, a tag on the new commit, which is on main" "$(tag "v$V") $(git log -1 --format=%s)" "$(git -C "$S/o.git" rev-parse main) a change"; ck "the tag does not ask to skip the tests" "$(git -C "$S/o.git" tag -l --format='%(contents)' "v$V" | grep -cF '[skip-checks]')" 0
r y "forced" 99.0.0 > /dev/null; ck "a number of your own" "$([ -n "$(tag v99.0.0)" ] && echo yes)" yes; git -C "$S/o.git" tag -d v99.0.0 > /dev/null; git tag -d v99.0.0 > /dev/null
ck "without a message: only the usage" "$(r y) $(git -C "$S/o.git" tag -l | grep -c "v${V%.*}.$((${V##*.} + 1))$")" "1 0"
if grep -q -- --skip-checks release.sh; then
    W=${V%.*}.$((${V##*.} + 1)); echo "- urgent" >> CHANGELOG.md; ck "--skip-checks" "$(r y --skip-checks "an emergency")" 0; ck "the next number, and the message" "$([ -n "$(tag "v$W")" ] && echo yes) $(git -C "$S/o.git" log -1 --format=%s main)" "yes an emergency"
    # GitHub reads it like this, see .github/workflows/checks.yml
    ck "its tag says that the tests are to be skipped" "$(git -C "$S/o.git" cat-file -t "v$W") $(git -C "$S/o.git" tag -l --format='%(contents)' "v$W" | grep -cF '[skip-checks]')" "tag 1"
    ck "release.yml still works with such a tag" "$(gh_release "$W") $(main_ver channels/dev/manifest.txt)" "0 $W"; NEXT=$W; cd "$S/w"; V=$W
fi
git fetch -q; n=$(git tag -l 'stable-*' | wc -l); r n promote stable > /dev/null; ck "promote, answer no" "$(git -C "$S/o.git" tag -l 'stable-*' | wc -l)" "$n"; r y promote stable > /dev/null; ck "promote, answer yes: the tag that starts promote.yml, on the newest commit" "$(tag "stable-$NEXT")" "$(git -C "$S/o.git" rev-parse main)"
up_step .github/workflows/promote.yml Give > "$S/step.sh"; ck "promote.yml understands that tag" "$(GITHUB_EVENT_NAME=push GITHUB_REF_NAME=stable-$NEXT IN_CHANNEL= IN_VERSION= IN_FORCE= gh_run "$S/step.sh") $(all)" "0 $NEXT $NEXT $V1"
cd "$S/w"; r y promote long-term > /dev/null; ck "long-term gets what Stable has" "$([ -n "$(tag "lts-$NEXT")" ] && echo yes)" yes; ck "a wrong channel" "$(r y promote beta)" 1; git fetch -q --tags; echo x >> README.md; r y "after a promote" > /dev/null; ck "the tags of the channels do not disturb the next number" "$([ -n "$(tag "v${V%.*}.$((${V##*.} + 1))")" ] && echo yes)" yes
git checkout -q --detach; b=$(git -C "$S/o.git" tag -l | wc -l); echo x >> README.md; ck "in the middle of a rebase it stops" "$(r y "not now") $(git -C "$S/o.git" tag -l | wc -l)" "1 $b"
finish
