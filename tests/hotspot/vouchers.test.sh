#!/bin/bash
# A voucher works once, for what it was sold for, and a wrong one gives nothing. The owner can make one or many; a full flash or a bad request loses none.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/hotspot.sh"
X=10.0.0.11; Y=10.0.0.12; V=$D/vouchers.txt
new_shop; open_shop
left() { grep -c . $V 2>/dev/null; }
many() { python3 -Ic "print(','.join('$1%05d'%i for i in range($2)))"; }          # PREFIX NUMBER

sect "a customer uses one"
admin voucher_add "code=test1&duration=3600"; ck "the owner makes one" "$(js 'd["ok"], d["code"]')" "True TEST1"; admin voucher_add "code=SECOND&duration=600"
signin $X voucher=WRONG1; ck "a wrong code" "$(f ok) $(f error) $(online $A) $(allowed $A)" "false invalid  0"; signin $X voucher=TEST; ck "a part of a code" "$(f error)" invalid; signin $X "voucher=.%2A"; ck "a code of signs" "$(f ok) $(left)" "false 2"
signin $X voucher=test1; ck "the right code, in small letters" "$(f ok) $(online $A) $(allowed $A)" "true 60 1"; signin $X voucher=TEST1; ck "a second time: used" "$(f error) $(online $A) $(left)" "invalid 60 1"; signin $Y voucher=TEST1; ck "and used for others too" "$(f error) $(allowed $B)" "invalid 0"
signin $X voucher=SECOND; ck "another one is added to the running time" "$(online $A) $(allowed $A) $(left)" "70 1 0"; pause $X; admin voucher_add "code=T3&duration=1200"; signin $X voucher=T3; ck "with paused time: all of it runs" "$(online $A) $(paused $A) $(allowed $A)" "90  1"; ck "vouchers are not coin income" "$(income)" 0
admin voucher_add "code=RACE&duration=3600"; admin remove_user "mac=$A"; rm -f /tmp/hs_rate_*; for x in "$X v1" "$Y v2"; do (printf 'voucher=RACE' | REMOTE_ADDR=${x% *} REQUEST_METHOD=POST CONTENT_LENGTH=12 sh $H/cgi-bin/login.sh > $T/${x#* } 2>/dev/null) & W="$W $!"; done; wait $W
ck "two customers with the same code at the same moment: one gets it" "$(cat $T/v1 $T/v2 | grep -c '"ok":true') $(($(allowed $A) + $(allowed $B)))" "1 1"

sect "limits"
new_shop; open_shop; at '2026-05-10 12:00'; e=$(cat $T/date); printf 'OLD1 3600 %s\nNEW1 3600 %s\n' $((e - 60)) $((e + 60)) > $V; signin $X voucher=OLD1; ck "expired" "$(f error) $(online $A)" "expired "; signin $X voucher=NEW1; ck "not expired yet" "$(online $A)" 60
unset_date; echo "OLD2 3600 $((e - 60))" > $V; signin $Y voucher=OLD2; ck "after a power cut the date is unknown: not accepted, not lost" "$(f error) $(left)" "clock_not_ready 1"; today
admin voucher_add "code=VAL1&duration=3600&validity=120"; signin $Y voucher=VAL1; ck "use within 2 hours" "$(online $B)" 60; pause $Y; later 7300; signin $Y resume=1; ck "too late" "$(f ok) $(online $B)" "false "
admin voucher_add "code=DATA1&type=data&amount=500"; admin remove_user "mac=$A"; signin $X voucher=DATA1; ck "a data voucher" "$(f ok) $(running $A) $(allowed $A) $(left)" "true 500 1 1"; signin $X voucher=DATA1; ck "used too" "$(f error) $(running $A)" "invalid 500"
shop_set VOUCHER_STRIKE_ENABLED 1 VOUCHER_STRIKE_THRESHOLD 3 VOUCHER_COOLDOWN 60; shop_reload; echo "GOOD 600" > $V; for i in 1 2 3; do signin $Y voucher=BAD$i; done; signin $Y voucher=GOOD; ck "guessing is stopped after three wrong codes" "$(f error) $(left)" "voucher_suspended 1"; later 61; signin $Y voucher=GOOD; ck "a minute later the real one works" "$(f ok)" true
echo "OFF1 600" > $V; shop_set VOUCHER_ENABLED 0; shop_reload; signin $Y voucher=OFF1; ck "switched off by the owner: refused, not used up" "$(f ok) $(left)" "false 1"; shop_set VOUCHER_ENABLED 1 VOUCHER_REQUIRE_INTERNET 1; shop_reload; rm -f /tmp/internet_up; signin $Y voucher=OFF1; ck "without internet: kept for later" "$(f error) $(left)" "no_internet 1"

sect "many at once"
new_shop; open_shop; admin voucher_bulk "n=3&duration=3600&codes=AAA1,bbb2,CCC3"; ck "three" "$(js 'd["ok"], d["added"]') $(tr '\n' ';' < $V)" "True 3 AAA1 3600;BBB2 3600;CCC3 3600;"; admin voucher_bulk "n=2&type=data&amount=500&validity=1440&codes=DDD1%2CDDD2"; ck "two with data" "$(left)" 5; signin $X voucher=DDD2; ck "one of them works" "$(running $A)" 500
s=$(md5sum < $V); for x in "n=2&duration=60&codes=NEW1,AAA1|exists" "n=3&duration=60&codes=X1,X2|bad_codes" "n=2&duration=60&codes=X1,X1|bad_codes" "n=1&duration=60&codes=X_1|bad_codes" "n=0&duration=60&codes=|bad_codes" "n=1&codes=X1|missing_duration" "n=1&type=data&amount=1.5&codes=X1|bad_amount" "n=1&type=x&codes=X1|bad_type" "n=1&duration=60&validity=a&codes=X1|bad_validity"; do admin voucher_bulk "${x%|*}"; ck "refused, and nothing changed: ${x%|*}" "$(f error) $(md5sum < $V)" "${x#*|} $s"; done
printf 'HAND1 600' >> $V; admin voucher_bulk "n=1&duration=60&codes=LAST1"; ck "a file edited by hand, without an end of line: both work" "$(grep -c '^HAND1 600$' $V) $(grep -c '^LAST1 60$' $V)" "1 1"
admin vouchers_get; ck "the list" "$(js 'sorted(v["code"] for v in d["vouchers"])')" "['AAA1', 'BBB2', 'CCC3', 'DDD1', 'HAND1', 'LAST1']"; admin vouchers_delete "n=3&codes=AAA1,DDD1,GONE9"; ck "deleting some" "$(f deleted) $(left)" "2 4"; admin voucher_del "code=BBB2"; ck "deleting one" "$(left) $(grep -c BBB2 $V)" "3 0"
admin voucher_bulk "n=500&duration=3600&codes=$(many Q 500)"; ck "500 at once" "$(f added) $(left)" "500 503"

sect "the flash is full"
new_shop; mount -t tmpfs -o size=300k t $D; open_shop; seq -f 'V%05g 3600' 100 > $V; dd if=/dev/zero of=$D/fill bs=1k count=400 2>/dev/null
admin voucher_bulk "n=1&duration=60&codes=ZZ1"; ck "making more is refused, and none is lost" "$(f ok) $(left)" "false 100"; admin voucher_add "code=ZZ2&duration=60"; ck "one is refused as well" "$(f ok) $(left)" "false 100"
signin $X voucher=V00001; ck "a customer's voucher is not lost: used and online, or kept" "$(left) $(online $A)" "$([ "$(left)" = 100 ] && echo '100 ' || echo '99 60')"; rm $D/fill; signin $X voucher=V00002; ck "with room again it works" "$(f ok)" true; umount $D
finish
