# WLAN Advanced: beamforming is the main AP's, for every WiFi name of the radio; MU-MIMO only on 5 GHz.
. "$(dirname "$0")/../lib/env.sh" || exit 1
router; login; mkdir -p /tmp/mib
stub wlanapply 'echo "$*" >> /tmp/restarts'; cp /tmp/b/wlanapply $L/www2/tool/wlanapply; stub wlan_apply 'exit 0'; stub iwpriv 'exit 0'
A="mc2u_disable=1&tx_restrict=0&rx_restrict=0&pmf=0&sha256=0&rate_adaptive=1&shortgi=0&live=1"
for t in WLAN_MBSSIB_TBL WLAN1_MBSSIB_TBL; do for i in 0 1; do for kv in wlanDisabled=0 txbf=0 txbf_mu=0 mc2u_disable=1 tx_restrict=0 rx_restrict=0 dotIEEE80211W=0 sha256=0 rateAdaptiveEnabled=1; do printf %s "${kv#*=}" > /tmp/mib/$t.$i.${kv%%=*}; done; done; done
echo 0 > /tmp/mib/WLAN_SHORTGI; echo 0 > /tmp/mib/WLAN1_SHORTGI
save() { printf '%s' "$3" | HTTP_COOKIE="session=$SID" REMOTE_ADDR=192.168.1.2 QUERY_STRING="band=$1&action=save&idx=$2" REQUEST_METHOD=POST CONTENT_LENGTH=${#3} sh $L/www2/cgi-bin/wlanadvanced.cgi 2>/tmp/stderr; }
val() { cat /tmp/mib/$1; }
has "a save of a VAP is taken" "$(save 5 1 "txbf=1&mimo=1&$A")" OK
ck "its beamforming is not stored" "$(val WLAN_MBSSIB_TBL.1.txbf) $(val WLAN_MBSSIB_TBL.1.txbf_mu)" "0 0"
echo 1 > /tmp/mib/WLAN1_MBSSIB_TBL.0.txbf; rm -f /tmp/restarts
has "on 2.4 GHz" "$(save 24 0 "txbf=1&mimo=1&$A")" OK
ck "no MU-MIMO" "$(val WLAN1_MBSSIB_TBL.0.txbf) $(val WLAN1_MBSSIB_TBL.0.txbf_mu)" "1 0"
ck "asking for it on 2.4 GHz restarts nothing" "$(cat /tmp/restarts 2>/dev/null)" ""
finish
