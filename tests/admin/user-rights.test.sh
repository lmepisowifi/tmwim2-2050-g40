# The regular user (System > Accounts): what the admin ticked works, everything else is refused, and changes nothing. Every line of
# www2/sh/user_perms.txt is asked for real, through a web server. The requests are in user-rights.py.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/admin.sh"
router; own_dirs
# every program that changes something is only written down. "delete until there is none" has to come to an end
for x in iptables ip6tables ebtables iwpriv diag brctl ip tc wlan_apply sysconf reboot wget nv oamcli omcicli logger arp ping route startup klogd slogd notify; do
    stub $x 'echo "'$x' $*" >> /tmp/calls; case "'$x' $*" in wget*|ebtables*|*tables*" -D "*|*tables*" -C "*) exit 1 ;; esac; exit 0'; done
stub mib 'mkdir -p /tmp/mib; c=$1; shift; case $c in
get) for k; do case "$k" in *.NUM) echo "NUM=$(cat "/tmp/mib/$k" 2>/dev/null || echo 1)" ;; *) echo "${k##*.}=$(cat "/tmp/mib/$k" 2>/dev/null || echo 0)" ;; esac; done ;;
*) echo "mib $c $*" >> /tmp/calls; case $c in set) printf %s "$2" > "/tmp/mib/$1" ;; add) echo "NUM=2" ;; esac ;; esac; exit 0'
for x in wlanapply lanapply wanapply; do stub $x 'echo "'$x' $*" >> /tmp/calls; exit 0'; mv /tmp/b/$x $L/www2/tool/$x; done
for x in dhcp_control data_flush_reboot vendor_user; do printf '#!/bin/sh\necho "%s $*" >> /tmp/calls\n' $x > $L/www2/sh/$x.sh; done; printf '#!/bin/sh\n:\n' > $L/www2/sh/reboot_sched.sh
# lmehspt.sh would start the whole hotspot: here it has only its settings, and functions that do nothing
{ echo '#!/bin/sh'; grep -E '^[A-Z][A-Z_0-9]+=("[^"$`]*"|[0-9]+)( *#.*)?$' "$REPO/lmehspt.sh"
  echo 'start_dhcp() { :; }; kick_sta_mac() { :; }; apply_extra_nodemcu_fw() { :; }; apply_primary_nodemcu_fw() { :; }; cleanup_old_hotspot() { :; }'
  echo '[ "$LMEHSPT_LIB_ONLY" = 1 ] || { sleep 600 >/dev/null 2>&1 & echo $! > /tmp/hotspot_watchdog.pid; }'; } > $L/lmehspt.sh; chmod 755 $L/lmehspt.sh
web_up; python3 -B "$HERE/user-rights.py" $L $1; exit $?
