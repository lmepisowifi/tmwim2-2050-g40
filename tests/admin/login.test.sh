# The login of the admin pages: right and wrong passwords, the wait after five wrong ones, logout, the 10 minutes, changing the admin's name and
# password, and the regular user of System > Accounts (made, changed, switched off).
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/admin.sh"
router; mib_set SUSER_NAME admin; mib_set SUSER_PASSWORD 'pa=ss&1'; mib_set USER_NAME User; mib_set USER_PASSWORD User; web_up
who() { web $1 /cgi-bin/check_auth.cgi; echo "$OUT"; }; free() { rm -f /tmp/login_lockout; }; now() { date +%s; }

sect "admin"
ck "without a login nobody is logged in" "$(who adm)" anonymous
web adm '/cgi-bin/lme.cgi?action=system_status'; ck "without a login a page's program sends to the login page" "$CODE" 302
web_login adm admin 'pa=ss&1'; ck "the right password leads to the Home page (it has a = and a & in it)" "$WENT" /index.html; ck "the browser is logged in" "$(who adm)" authenticated
web adm '/cgi-bin/lme.cgi?action=system_status'; ck "now the pages' programs answer" "$CODE" 200
web_login two admin 'pa=ss'; has "half of the password is refused" "$WENT" "error=1"; web_login two admin ''; has "an empty password is refused" "$WENT" "error=1"; web_login two boss 'pa=ss&1'; has "another name is refused" "$WENT" "error=1"
ck "a wrong password logs nobody in" "$(who two)" anonymous
web_login two admin 'pa=ss&1 '; ck "a space typed after the password does no harm" "$WENT" /index.html; free
S=$(web_id two); web two /cgi-bin/logout.cgi; ck "Logout ends the session, also on the router" "$(who two) $(ls /tmp/sessions | grep -c "$S")" "anonymous 0"; ck "Logout in one browser leaves the other one logged in" "$(who adm)" authenticated

mv /tmp/b/mib /tmp/b/mib.plain; stub mib '/tmp/b/mib.plain "$@" | sed "s/=\\(.*\\)/ = \\1 /"'; web_login two admin 'pa=ss&1'; ck "the same when the router prints its settings with spaces around the value" "$WENT" /index.html; mv /tmp/b/mib.plain /tmp/b/mib; web two /cgi-bin/logout.cgi

sect "five wrong passwords"
for i in 1 2 3 4; do web_login two admin wrong$i; done; has "the fourth wrong one says that one try is left" "$WENT" "remaining=1"
web_login two admin 'pa=ss&1'; web_login two admin wrong; has "the admin's right password starts the count again" "$WENT" "remaining=4"
for i in 1 2 3 4; do web_login two admin wrong$i; done; has "the fifth wrong one closes the login" "$WENT" "locked=1"
web_login two admin 'pa=ss&1'; has "while it is closed the right password waits too" "$WENT" "locked=1"; ck "whoever is logged in already is not disturbed" "$(who adm)" authenticated
echo "5 $(($(now) - 1))" > /tmp/login_lockout; web_login two admin 'pa=ss&1'; ck "after the minute it opens again" "$WENT" /index.html; free
for i in $(seq 20); do (web_login m$i admin wrong$i; echo "$WENT" > /tmp/went.$i) & P="$P $!"; done; wait $P
ck "20 wrong ones at the same moment: only 4 are compared, then it is closed" "$(cat /tmp/went.* | grep -c remaining=) $(cat /tmp/went.* | grep -c locked=1)" "4 16"; free
mkdir -p /tmp/login.lock; echo 999999 > /tmp/login.lock/pid; web_login two admin 'pa=ss&1'; ck "a login that was killed half way does not block the next one" "$WENT" /index.html

sect "10 minutes without a request"
S=/tmp/sessions/$(web_id adm); echo $(($(now) - 500)) > $S; ck "after 8 minutes still logged in" "$(who adm)" authenticated; ck "and the 10 minutes start again" "$(($(now) - $(cat $S) < 60))" 1
echo $(($(now) - 500)) > $S; web adm '/cgi-bin/lme.cgi?action=system_status'; ck "a page's request starts them again too" "$(($(now) - $(cat $S) < 60))" 1
echo $(($(now) - 610)) > $S; web adm '/cgi-bin/lme.cgi?action=system_status'; ck "after 10 minutes the page's programs refuse" "$CODE" 302; ck "and the login is over" "$(who adm)" anonymous
web_login adm admin 'pa=ss&1'; S=/tmp/sessions/$(web_id adm); : > $S; ck "a session file that is being written at this moment does not end the login" "$(who adm)" authenticated
cut -d. -f1 /proc/uptime > $S; ck "a login from before the router set its clock (1970) goes on" "$(who adm)" authenticated

sect "the admin's own name and password (System > Accounts)"
acc() { web adm '/cgi-bin/lme.cgi?action=account_settings' --data-urlencode "suser_name=$1" --data-urlencode "suser_passwd=$2" --data-urlencode "cur_passwd=$3"; }
web_login two admin 'pa=ss&1'; acc admin newpass1 wrong; ck "refused without the present password" "$CODE $(mib_get SUSER_PASSWORD)" "403 pa=ss&1"
for p in abc 123456789012345678901234567890 'ab cd'; do acc admin "$p" 'pa=ss&1'; ck "the password '$p' is refused: too short, over 29 characters, or a space" "$CODE $(mib_get SUSER_PASSWORD)" "400 pa=ss&1"; done
acc 'a b' newpass1 'pa=ss&1'; ck "a name with a space is refused" "$CODE $(mib_get SUSER_NAME)" "400 admin"
acc boss newpass1 'pa=ss&1'; ck "a new name and password are saved" "$OUT $(mib_get SUSER_NAME) $(mib_get SUSER_PASSWORD) $(grep -c 'mib commit' /tmp/calls | sed 's/[1-9][0-9]*/stored/')" "OK boss newpass1 stored"
ck "this browser stays logged in, every other one is out" "$(who adm) $(who two)" "authenticated anonymous"
web_login two admin 'pa=ss&1'; has "the old password does not work any more" "$WENT" "error=1"; web_login two boss newpass1; ck "the new one does" "$WENT" /index.html; free

sect "the regular user"
save() { web adm '/cgi-bin/webuser.cgi?action=save' --data-urlencode "on=$1" --data-urlencode "name=$2" --data-urlencode "password=$3" --data-urlencode "perm=$4"; }; C=$L/webuser.conf
save 1 staff '' arp:r; hasnt "without a password it can't be switched on" "$OUT" '"ok":true'; save 1 staff secret1 ''; hasnt "without a page neither" "$OUT" '"ok":true'
save 1 BOSS secret1 arp:r; hasnt "the admin's name is refused, also in capitals" "$OUT" '"ok":true'; save 1 'a b' secret1 arp:r; hasnt "a name with a space is refused" "$OUT" '"ok":true'
save 1 staff secret1 accounts:w; hasnt "a page that is only for the admin can't be given" "$OUT" '"ok":true'; save 1 staff secret1 arp:w; hasnt "a page that only shows things can't be given for changes" "$OUT" '"ok":true'; ck "nothing was stored by all these" "$(ls $C 2>/dev/null)" ""
PW='Sári&+%1'; save 1 staff "$PW" hotspot-sessions:w,arp:r; ck "saved" "$(err)" True; ck "only root can read the file, and the password is not in it" "$(stat -c %a $C) $(grep -c 'ri&' $C)" "600 0"
web_login usr staff "$PW"; ck "the login leads to the first page that this user has" "$WENT" "/$(sed -n 's/^@\(hotspot-sessions\|arp\)|.*/\1/p' $L/www2/sh/user_perms.txt | head -n 1).html"; ck "the pages know that it is not the admin" "$(who usr)" user
web usr '/cgi-bin/webuser.cgi?action=me'; ck "the menu gets name and pages" "$(js 'd["role"],d["name"],sorted(d["pages"].items())')" "user staff [('arp', 'r'), ('hotspot-sessions', 'w')]"
web usr '/cgi-bin/webuser.cgi?action=cfg'; ck "the settings of System > Accounts are only for the admin" "$CODE" 403; web usr '/cgi-bin/webuser.cgi?action=save' -d 'on=1&name=staff&perm=lan:w'; ck "and only the admin changes them" "$CODE $(grep -c lan:w $C)" "403 0"
web_login x staff wrong; has "a wrong password of the regular user is refused" "$WENT" "error=1"; web_login x STAFF "$PW"; has "the name in capitals too" "$WENT" "error=1"; web_login x boss "$PW"; has "the admin's name with this password too" "$WENT" "error=1"
free; web_login x staff wrong; web_login x staff "$PW"; web_login x boss wrong; has "the regular user's login does not start the count of wrong ones again" "$WENT" "remaining=3"; free
S=/tmp/sessions_user/$(web_id usr); echo $(($(now) - 610)) > $S; ck "the 10 minutes hold for this user too" "$(who usr)" anonymous
web_login usr staff "$PW"; S=$(web_id usr); web usr /cgi-bin/logout.cgi; ck "and so does Logout" "$(who usr) $(ls /tmp/sessions_user | grep -c "$S")" "anonymous 0"
web_login usr staff "$PW"; S=/tmp/sessions_user/$(web_id usr); web_login usr boss newpass1; ck "the admin after the regular user in one browser" "$(who usr) $([ -f "$S" ] && echo still there)" "authenticated "
web_login usr staff "$PW"; web_login u2 staff "$PW"; save 1 staff '' arp:r; ck "other pages, password left empty: saved" "$(err)" True; ck "every login of this user ends with a save" "$(who usr) $(who u2)" "anonymous anonymous"
web_login usr staff "$PW"; ck "the old password was kept" "$WENT" /arp.html; acc staff '' newpass1; ck "the admin can't take the regular user's name" "$CODE $(mib_get SUSER_NAME)" "400 boss"
save 0 staff '' arp:r; ck "switched off: out at once" "$(err) $(who usr)" "True anonymous"; web_login usr staff "$PW"; has "and no new login" "$WENT" "error=1"; free
save 1 staff '' arp:r; web_login usr staff "$PW"; ck "switched on again with the old password" "$WENT" /arp.html
head -c 60 $C > /tmp/half; cat /tmp/half > $C; ck "a settings file that a power cut left half written lets nobody in" "$(who usr)" anonymous; web_login usr staff "$PW"; has "also not with the password" "$WENT" "error=1"; free
ck "the vendor's second account got a random password" "$(wait_for '[ "$(mib_get USER_PASSWORD | wc -c)" -ge 20 ]' 30; mib_get USER_PASSWORD | wc -c)" 29
finish
