# Hardware NAT is turned off while the hotspot runs, with and without trap_to_ps, and given back on a real disable.
. "$(dirname "$0")/../lib/env.sh" || exit 1
router; F=/tmp/fc; mkdir -p $F
# the functions run in the router's shell, against stand-in files
run() { sh -c 'LMEHSPT_LIB_ONLY=1; . /lmepisowifi/lmehspt.sh; F=/tmp/fc; HWNAT_CTRL=$F/hwnat HWNAT_TRAP=$F/trap HWNAT_MARK=$F/mark HWNAT_STATE=$F/state; DISABLE_HWNAT='"${2:-1}; $1" > /dev/null 2>&1; }
get() { cat "$F/$1" 2>/dev/null || echo -; }
fresh() { rm -f $F/*; for f; do echo 1 > "$F/$f"; done; }

sect "without trap_to_ps"
fresh hwnat; run hwnat_off; ck "turned off" "$(get hwnat) $(get state)" "0 off"
echo 1 > $F/hwnat; run hwnat_off; ck "written again at the next start" "$(get hwnat)" 0
run hwnat_restore; ck "a real disable gives it back" "$(get hwnat) $(get mark) $(get state)" "1 - -"
fresh; run hwnat_off; ck "no hwnat: not available, nothing made" "$(get hwnat) $(get state)" "- n/a"
fresh hwnat; run hwnat_off 0; ck "DISABLE_HWNAT=0 writes nothing" "$(get hwnat) $(get state)" "1 config-off"

sect "with trap_to_ps"
fresh hwnat; echo "Trap to PS mode enabled" > $F/trap; run hwnat_off; ck "already off: nothing written" "$(get hwnat) $(get state)" "1 kept-off"
finish
