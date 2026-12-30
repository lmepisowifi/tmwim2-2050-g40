# A large upload is stored byte for byte, and quickly: + / = arrive url-encoded.
. "$(dirname "$0")/../lib/env.sh" || exit 1
router; I=$L/hotspot/img; mkdir -p $I
head -c 1500000 /dev/urandom > /tmp/pic; b=$(base64 -w0 /tmp/pic | sed 's/+/%2B/g; s,/,%2F,g; s/=/%3D/g')
{ printf 'img_slot=promo1&img_ext=jpg&img_data='; printf %s "$b"; } > /tmp/body
login; t=$(date +%s)
HTTP_COOKIE="session=$SID" REMOTE_ADDR=192.168.1.2 QUERY_STRING=action=portal_upload REQUEST_METHOD=POST CONTENT_LENGTH=$(wc -c < /tmp/body) sh $L/www2/cgi-bin/hotspot.cgi < /tmp/body > /tmp/answer 2>/tmp/stderr
has "a 1.5 MB picture is taken" "$(cat /tmp/answer)" '"ok":true'
ck "and stored as it was sent" "$(md5sum < $I/promo1.jpg)" "$(md5sum < /tmp/pic)"
ck "in well under a minute" "$([ $(($(date +%s) - t)) -lt 40 ] && echo yes)" yes
finish
