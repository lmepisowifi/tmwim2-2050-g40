# WLAN Advanced: supported and basic rates are read, checked and stored per band.
. "$(dirname "$0")/../lib/env.sh" || exit 1
router; login; mkdir -p /tmp/mib
echo 4080 > /tmp/mib/SUPPORTED_RATES; echo 496 > /tmp/mib/BASIC_RATES; echo 4095 > /tmp/mib/WLAN1_SUPPORTED_RATES; echo 15 > /tmp/mib/WLAN1_BASIC_RATES
call() { printf '%s' "$3" | HTTP_COOKIE="session=$SID" REMOTE_ADDR=192.168.1.2 QUERY_STRING="band=$2&$4" REQUEST_METHOD=$1 CONTENT_LENGTH=${#3} sh $L/www2/cgi-bin/wlanadvanced.cgi 2>/tmp/stderr; }
has "2.4 GHz rates are reported" "$(call GET 24 '' action=adv_status)" '"rates_supported":4095,"rates_basic":15,'
has "5 GHz rates are reported" "$(call GET 5 '' action=adv_status)" '"rates_supported":4080,"rates_basic":496,'
has "2.4 GHz without 1 and 2 Mbps is taken" "$(call POST 24 'supported=4092&basic=12' action=save_rates)" OK
ck "and stored" "$(cat /tmp/mib/WLAN1_SUPPORTED_RATES) $(cat /tmp/mib/WLAN1_BASIC_RATES)" "4092 12"
ck "5 GHz is left alone" "$(cat /tmp/mib/SUPPORTED_RATES) $(cat /tmp/mib/BASIC_RATES)" "4080 496"
has "the same again changes nothing" "$(call POST 24 'supported=4092&basic=12' action=save_rates)" NOCHANGE
has "a legacy rate on 5 GHz is refused" "$(call POST 5 'supported=4095&basic=16' action=save_rates)" "400 Bad Request"
has "a basic rate that is not supported is refused" "$(call POST 24 'supported=12&basic=1' action=save_rates)" "400 Bad Request"
has "no basic rate is refused" "$(call POST 24 'supported=4095&basic=0' action=save_rates)" "400 Bad Request"
has "only 54 Mbps as basic is refused" "$(call POST 24 'supported=4095&basic=2048' action=save_rates)" "400 Bad Request"
has "2.4 GHz with no 1 to 11 Mbps basic is refused" "$(call POST 24 'supported=4080&basic=336' action=save_rates)" "400 Bad Request"
ck "nothing refused was stored" "$(cat /tmp/mib/WLAN1_SUPPORTED_RATES) $(cat /tmp/mib/WLAN1_BASIC_RATES)" "4092 12"
finish
