# ---------------------------------------------------------------------------
# lmepisowifi — https://github.com/lmepisowifi/tmwim2-2050-g40
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 The lmepisowifi Project — see AUTHORS
#
# Licensed under the GNU AGPLv3 (see LICENSE). Modifying or rewriting this
# file — including by running it through an LLM — does not remove these
# obligations: keep this notice, mark your changes, and offer Corresponding
# Source to network users (AGPLv3 §5, §13). See PROVENANCE.md before
# presenting this as your own original work.
# ---------------------------------------------------------------------------
# data_meter.awk - one metering pass. POSIX awk only (BusyBox-safe: no gensub, no length(arr), no delete arr).
# Input files, in this order:
#   1  iptables -t filter -L HOTSPOT_FWD -v -n -x     (upload bytes: ACCEPT rule per MAC)
#   2  tc -s class show dev $HOTSPOT_BR parent 2:     (download bytes: Sent of class 2:CID)
#   3  /proc/net/arp                                  (MAC -> IP, to follow a DHCP IP change)
#   4  whitelist file (12 hex digits per line, no colons; may be empty)
#   5  DATA_ACTIVE_FILE                               (MAC CID UL_BASE DL_BASE REMAIN EXP_REMAIN DEADLINE TS)
# -v f_ul= -v f_tc= -v f_arp= -v f_wl= -v f_act=  (the five paths, so an EMPTY input file cannot shift the dispatch)
# -v now=UPTIME_SECONDS  -v out=NEW_ACTIVE_FILE  -v only=MAC|""  -v br=BRIDGE  -v pfx=A.B.C
# -v rate=BYTES_PER_SEC_PER_DIRECTION  -v tmin=SECONDS  -v tmax=SECONDS
# -v rebase=""|ul|dl|all  after a planned rebuild: do not charge the side that was recreated, just re-read its base
# stdout events: EXHAUST mac over | MISSING mac ul dl | CIDCHG mac old new | NEXT seconds
BEGIN {
    rtot = 2 * rate; next_t = tmax; nrows = 0
    split(gw, ga, "."); nsize = (bits == 22) ? 1024 : (bits == 23) ? 512 : 256; nnet = int((ga[3] * 256 + ga[4]) / nsize)
}
# class of an address: position in the portal's network + 400, above 254 + 1400 (ip_to_cid in lmehspt.sh); "" outside it or for positions without one
function cidof(a,   o, h) {
    if (split(a, o, ".") != 4 || o[1] != ga[1] || o[2] != ga[2] || int((o[3] * 256 + o[4]) / nsize) != nnet) return ""
    h = (o[3] * 256 + o[4]) % nsize
    return (h < 5 || h > nsize - 2) ? "" : (h <= 254) ? h + 400 : h + 1400
}
FILENAME == f_ul {
    if ($3 == "ACCEPT")
        for (i = 9; i < NF; i++)
            if ($i == "MAC") { m = tolower($(i + 1)); ul[m] += $2; hasul[m] = 1 }
    next
}
FILENAME == f_tc {
    if ($1 == "class" && $2 == "htb") { split($3, a, ":"); cur = a[2]; next }
    if ($1 == "Sent" && cur != "") { dl[cur] = $2; hasdl[cur] = 1; cur = "" }
    next
}
FILENAME == f_arp {
    if (FNR > 1 && $6 == br && $3 != "0x0") { m = tolower($4); if (!(m in ip)) ip[m] = $1; k = cidof($1); if (k != "") own[k] = m }
    next
}
FILENAME == f_wl { w = tolower($1); gsub(/:/, "", w); if (w != "") wl[w] = 1; next }
FILENAME == f_act {
    mac = $1; cid = $2; ulb = $3; dlb = $4; rem = $5; ex = $6; dead = $7
    key = mac; gsub(/:/, "", key)
    if ((only != "" && mac != only) || (key in wl)) { print $0 > out; next }
    # follow an IP change: same rule as ip_to_cid in lmehspt.sh (position in the portal's network + 400, above 254 + 1400)
    ncid = cid
    if (mac in ip) {
        ncid = cidof(ip[mac])
        # An address without a class (positions 1 to 4, or a foreign network) is one the customer typed in: its downloads run through the class
        # of the unpaid, which nobody counts. The row keeps its old time, so the watchdog pauses it after 10 s, as when it cannot be metered.
        if (ncid == "") { print $0 > out; print "MISSING " mac " " (mac in hasul) " 0"; next }
    }
    if (!(mac in hasul) || !(cid in hasdl)) {          # cannot meter: keep the row, keep its old TS
        print $0 > out
        if (rem <= 0) print "EXHAUST " mac " 0"       # already at 0 and its rule was cut (D-35): finish the transition, never repair
        else print "MISSING " mac " " (mac in hasul) " " (cid in hasdl)
        next
    }
    u = ul[mac]; d = dl[cid]
    du = (u >= ulb) ? u - ulb : u                      # lower than last reading = rule recreated: count it all
    dd = (d >= dlb) ? d - dlb : d
    if (!(mac in ip) && (cid in own) && own[cid] != mac) dd = 0     # gone, and somebody else has the address now: his downloads
    if (rebase == "ul" || rebase == "all") du = 0       # upload rules were recreated: their counters restarted
    if (rebase == "dl" || rebase == "all") dd = 0       # download classes were recreated
    if (ncid != cid) {                                 # new class: charge the old one's delta, then re-base on the new one
        nd = (ncid in hasdl) ? dl[ncid] : 0
        print "CIDCHG " mac " " cid " " ncid
        cid = ncid; d = nd
    }
    used = du + dd; over = 0
    if (used > rem) { over = used - rem; used = rem }
    nrem = rem - used
    e = (used < ex) ? used : ex                        # expiring bytes are spent before no-expiry bytes
    nex = ex - e; if (nex > nrem) nex = nrem
    if (nex <= 0) { nex = 0; dead = 0 }                # an empty expiring pool has no deadline (part 5, 5.2 rule 1)
    printf "%s %s %.0f %.0f %.0f %.0f %s %d\n", mac, cid, u, d, nrem, nex, dead, now > out
    if (nrem <= 0) print "EXHAUST " mac " " sprintf("%.0f", over)
    t = nrem / rtot; if (t < tmin) t = tmin; if (t > tmax) t = tmax
    if (t < next_t) next_t = t
}
END { printf "NEXT %.3f\n", next_t }
