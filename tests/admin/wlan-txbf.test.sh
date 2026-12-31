# WLAN Advanced: TX Beamforming is never written into the running driver (it can crash it). A change restarts the radio,
# and on the way back after an unconfirmed change too.
. "$(dirname "$0")/../lib/env.sh" || exit 1
router; C=$L/www2/cgi-bin; sed -i 's/^ADV_TIMEOUT=90/ADV_TIMEOUT=2/' $C/wlanadvanced.cgi
stub wlanapply 'echo "wlanapply $*" >> /tmp/calls; exit 0'; cp /tmp/b/wlanapply $L/www2/tool/wlanapply
stub iwpriv 'echo "iwpriv $*" >> /tmp/calls; exit 0'; stub wlan_apply 'echo "wlan_apply $*" >> /tmp/calls; exit 0'
export WL_NETSYS=/tmp/net; mkdir -p /tmp/net/wlan0
T=WLAN_MBSSIB_TBL.0
# fresh BEAMFORMING: main 5 GHz WiFi on, guard interval 1
fresh() { rm -rf /tmp/mib /tmp/advwlan*; for kv in wlanDisabled=0 txbf=$1 txbf_mu=0 mc2u_disable=1 tx_restrict=0 rx_restrict=0 dotIEEE80211W=0 sha256=0 rateAdaptiveEnabled=1 fixedTxRate=0; do mib_set $T.${kv%%=*} ${kv#*=}; done; mib_set WLAN_SHORTGI 1; : > /tmp/calls; }
# save BEAMFORMING GUARD
save() { cgi wlanadvanced.cgi "save&band=5&idx=0" "mimo=0&txbf=$1&mc2u_disable=1&tx_restrict=0&rx_restrict=0&pmf=0&sha256=0&rate_adaptive=1&shortgi=$2&live=1"; }
poked() { grep -c 'iwpriv .*txbf' /tmp/calls; }; restarts() { grep -c '^wlanapply restart 5g all$' /tmp/calls; }

fresh 1; save 1 0
ck "guard interval only: written live" "$(grep -c 'shortGI20M=0' /tmp/calls | sed 's/^[1-9].*/yes/') $(restarts)" "yes 0"
ck "guard interval only: beamforming is not written" "$(poked)" 0
for v in "0 1" "1 0"; do set -- $v
    fresh $2; save $1 1
    ck "beamforming $2 to $1: not written into the driver" "$(poked)" 0
    ck "beamforming $2 to $1: the radio restarts" "$(restarts)" 1
    cgi wlanadvanced.cgi "adv_confirm&band=5"; sleep 3; ck "confirmed: it stays" "$(mib_get $T.txbf) $(restarts)" "$1 1"
    fresh $2; save $1 1; sleep 3
    ck "not confirmed: back to $2, with another restart of the radio" "$(mib_get $T.txbf) $(restarts) $(poked)" "$2 2 0"
done
finish
