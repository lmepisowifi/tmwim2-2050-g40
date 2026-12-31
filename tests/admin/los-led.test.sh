# The LOS light (startup.sh): off with Ethernet WAN (PON_MODE 0), left alone with fiber and on a router without the pin.
. "$(dirname "$0")/../lib/env.sh"
router
T=/tmp/los; G=$T/gpio; P=$T/dt/LED_LOS
sed -n '/BEGIN_LOS_LED/,/END_LOS_LED/p' $L/startup.sh | sed "s#/sys/class/gpio#$G#g; s#/proc/device-tree/leds_gpio_number#$T/dt#g; s#sleep \"\$_wait\"#:#" > $T.sh
ck "the block is in startup.sh" "$(grep -c LOS_LED $T.sh)" 2
cp $T.sh /tmp/los-block
# go MODE [pin]: a fresh made-up router; gpio21 is there already, as the kernel would make it
go() { rm -rf /tmp/los; mkdir -p $G/gpio21 $P; [ -z "$2" ] || printf '%s\000' "$2" > $P/linux,led_gpio; mib_set PON_MODE "$1"; sh -c ". /tmp/los-block; wait"; cat $G/gpio21/direction 2>/dev/null; }
ck "Ethernet WAN: the light is switched off" "$(go 0 21)" high
for m in 1 2 3; do ck "PON_MODE $m: left alone" "$(go $m 21)" ""; done
ck "no LOS pin in the device tree: nothing happens" "$(go 0)" ""
finish
