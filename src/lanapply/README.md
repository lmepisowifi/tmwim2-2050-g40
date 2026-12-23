# lanapply

Switches **spanning tree** and **loop detection** of the LAN ports on and off the way the vendor's own pages do.

`brctl stp br0 on` alone is not enough on this SoC: the switch chip keeps the spanning tree frames of the LAN ports to itself until
`rtk_fc_stp_setup()` has told it to hand them to the kernel. Loop detection is started and stopped by `setupLBD()`. Both live in the
stock `libmib.so`; `lanapply` calls them with `dlopen`/`dlsym`, like `wlanapply`, so it contains no vendor code and works on any build.

```
lanapply check        # which of the functions this firmware has; changes nothing
lanapply stp on|off
lanapply loop         # reads the LBD_* settings; run `mib set` first
```

Exit: 0 ok, 2 usage, 3 not in this firmware, 8 the vendor function failed.

Build: `ROOT=/path/to/an/unpacked/stock/rootfs ./lanapply_build.sh` with a big-endian MIPS gcc (`gcc-mips-linux-gnu`), then copy
`lanapply` to `www2/tool/`. Used by `lme.cgi` (LAN > Bridging, LAN > Loop Detection).
