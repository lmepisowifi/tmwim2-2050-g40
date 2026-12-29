# Tailscale's tunnel driver: a tun module that the firmware loaded by itself may be built for another kernel, and opening it then crashes the
# router. So it is replaced before anything opens it, and our own tun.ko is only loaded on the kernel it was built for.
. "$(dirname "$0")/../lib/env.sh" || exit 1
S=$REPO/tailscale/tailscale_ctl.sh; BB=busybox
eval "$(grep -E '^TUN_KERNEL=' $S)"; eval "$(sed -n '/^_tun_resident()/,/^}/p; /^_tun_module()/p; /^tun_ready()/,/^}/p' $S)"
KVER_FILE=/tmp/kver; TUN_MODULES=/tmp/modules; TUN_SYS=/tmp/sys-tun; TUN_OURS=/tmp/tun-ours; TUN_KO=/tmp/tun.ko; TUN_DEV=/tmp/tundev
_tun_make_node() { :; }; _tun_openable() { echo open >> /tmp/tun-calls; }
stub insmod 'echo "insmod" >> /tmp/tun-calls; echo "tun 1 0 - Live" >> /tmp/modules'
stub rmmod 'echo "rmmod" >> /tmp/tun-calls; [ -e /tmp/busy ] || : > /tmp/modules'
run() { : > /tmp/tun-calls; if tun_ready; then r=ok; else r=no; fi; echo "$r $(tr '\n' ' ' < /tmp/tun-calls)"; }
reset() { rm -rf /tmp/tun-ours /tmp/busy /tmp/sys-tun; : > /tmp/modules; echo "$TUN_KERNEL" > /tmp/kver; echo x > /tmp/tun.ko; }

sect "Tailscale: the tunnel driver"
reset; ck "nothing loaded: ours is loaded, then opened" "$(run)" "ok insmod open "
ck "again: left as it is" "$(run)" "ok open "
reset; echo "tun 1 0 - Live" > /tmp/modules; ck "the firmware's copy: taken out before it is opened" "$(run)" "ok rmmod insmod open "
reset; echo "tun 1 0 - Live" > /tmp/modules; touch /tmp/busy; ck "in use: not opened" "$(run)" "no rmmod "
reset; echo "tun 1 0 - Live" > /tmp/modules; rm /tmp/tun.ko; ck "no tun.ko: the firmware's copy is not opened" "$(run)" "no "
reset; echo "#1 another build" > /tmp/kver; echo "tun 1 0 - Live" > /tmp/modules; ck "another kernel: nothing loaded, nothing opened" "$(run)" "no "
reset; mkdir /tmp/sys-tun; echo "#1 another build" > /tmp/kver; ck "built into the kernel: used as it is" "$(run)" "ok open "

finish
