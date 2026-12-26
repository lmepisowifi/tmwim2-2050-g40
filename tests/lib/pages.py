# pages.py - for the *.test.py files in pages/, on top of page.py:   from pages import *
#   ANSWERS       what a router in use answers to every page (sessions, vouchers, coin slots, WiFi names ...); answers(**more) is a fresh copy.
#   Admin(b, 'ota.html', {...})   a Tab with those answers; some more helpers for typing and for the messages of a page
#   Portal(b, router)             the customers' page (hotspot/index.html) with a router that counts coins and time
import copy, contextlib, mimetypes, os, urllib.parse, json, re
from page import *
MAC = lambda i: 'aa:bb:cc:00:00:%02x' % i
_wif = lambda i, **k: dict(dict(idx=i, type='ap' if i == 0 else 'vxd' if i == 5 else 'vap', ssid=('Home & <b>Shop</b>', 'Piso WiFi', '', '', '', '')[i], disabled=0 if i < 2 else 1, wlanMode=0, wlanBand=11, encrypt=4, unicastCipher=2, wpa2UnicastCipher=2,
    psk='made-up-password', wep=1, wepKeyType=0, wepDefaultKey=0, wepKey='', authType=0, lockedBssid='', radius=0, rsRun=-1, rsOk=0, rs2Ok=0, rsIp='', rsPort=1812, rsKey='', rs2Ip='', rs2Port=1812, rs2Key=''), **k)
_card = lambda b: dict(channel=6 if b == '24' else 36, autoChannel=1, curChannel=6 if b == '24' else 36, curBw=20 if b == '24' else 80, stas=[2, 1, -1, -1, -1], ifaces=[dict(idx=i, ssid=_wif(i)['ssid'], disabled=_wif(i)['disabled'], encrypt=4) for i in range(6)])
def wan(i, name, cmode, dgw, enable, ip, ifname):
    return dict(index=i, ifindex=i, name=name, cmode=cmode, dgw=dgw, enable=enable, live_ip=ip, ifname=ifname, status='up' if enable else 'disabled', app=2, vlan=1, vid=100 + i, vprio=0, mvid=0, napt=1, qos=0, igmp=0, mld=0, itfgroup=0, addrtype=1, ipproto=1, ip='', gw='', mask='', dnsmode=1,
        dns1='', dns2='', bridge='br0' if cmode == 0 else '', mtu=1492 if cmode == 2 else 1500, pppuser='', pppauth=0, pppac='', pppsvc='', pppctype=0, pppidle=0, pppass_set=False, mac='020000000001', has_qos=True, has_igmp=True, has_mld=True, has_ipproto=True, has_mvid=True, has_name=True)
def _wps(b): return dict(band=b, iface='wlan1' if b == '24' else 'wlan0', present=True, enabled=True, configured=True, radioOn=True, ssid='Home', encrypt=4, running=False, left=0, kind='', blockers=[], warnings=[])
def _page_list():      # the list of pages that Accounts offers, from the router's own list
    out = []
    for l in open(REPO + '/www2/sh/user_perms.txt', encoding='utf-8'):
        if l[0] == '@': x = l.strip()[1:].split('|'); out.append(dict(id=x[0], label=x[1], group=x[2], max=x[3], level=''))
    return out
def _own_texts(name):       # the shipped Telegram texts, from the router's own file
    return {k.lower(): v.replace("'\\''", "'") for k, v in re.findall(r"^DEFAULT_TPL_(\w+)='(.*)'$", open(REPO + '/www2/sh/notify_templates.sh', encoding='utf-8').read(), re.M) if k.startswith('CMD_') == (name == 'bot')}
_day = '2026-03-15'
ANSWERS = {
    'check_auth/': 'authenticated', 'check_lockout/': {'locked': False, 'remaining': 0}, 'webuser/me': {'ok': True, 'role': 'admin'}, 'ai/state': {'ok': True, 'enabled': False},
    'ai/config_get': {'ok': True, 'enabled': False, 'key_set': False, 'key_hint': '', 'model': 'model-a', 'default_model': 'model-a', 'thinking': 'medium', 'max_instructions': 4000, 'instructions': ''},
    'modules/list': {'ok': True, 'modules': [{'id': 'hotspot', 'name': 'Hotspot / Piso-Wifi', 'installed': True, 'version': '1.6.1', 'available': '1.6.2', 'description': 'Coins and vouchers', 'size': 500000}, {'id': 'tailscale', 'name': 'Tailscale VPN', 'installed': True, 'version': '1.0', 'available': '1.0', 'description': 'VPN', 'size': 9000000}]},
    'modules/status': {'ok': True, 'module': {'id': 'hotspot', 'name': 'Hotspot / Piso-Wifi', 'installed': True, 'version': '1.6.1', 'available': '', 'description': '', 'size': 0}}, 'modules/get_auto': {'auto': '1'},
    'lme/system_status': {'hw_serial_no': 'TEST-000001', 'mac': '02:00:00:00:00:01', 'pon_mode': 1, 'pon_auto': 0, 'wan_phy_port': 5, 'device_name': 'shop'},
    'lme/account_status': {'suser_name': 'operator', 'default_password': True, 'default_coin_psk': True}, 'lme/timezone_status': {'tz': 'CST-8'},
    'lme/static': {'hostname': 'shop', 'sw_version': 'V1.0', 'kernel': '4.4.140', 'arch': 'mips', 'gpon_sn': 'TEST12345678', 'mac': '02:00:00:00:00:01', 'hw_serial_no': 'TEST-000001'},
    'lme/dynamic': {'date': 'Sun Mar 15 18:00:00 PST 2026', 'uptime': '3d 4h 5m', 'load1': '0.93', 'load5': '0.70', 'load15': '0.36', 'cpu_pct': 12, 'mem_used_mb': 90, 'mem_total_mb': 120, 'mem_pct': 75, 'disk_used_mb': 19, 'disk_avail_mb': 21, 'disk_total_mb': 40, 'disk_pct': 47, 'ct_count': 1200, 'ct_max': 8192, 'ct_pct': 14, 'load_ignored': 0, 'load_raw': '0.93 0.70 0.36'},
    'lme/sysinfo': {'ok': True, 'tmwi': '1.6.1', 'threads': '4', 'cores': '2', 'ram_kb': '120000', 'data_kb': '40000', 'data_used_kb': '19812', 'kernel': '4.4.140', 'busybox': 'v1.36.1', 'uptime': '486000'},
    'lme/get_layout': [{'id': i, 'visible': i != 'wan'} for i in ('hotspot', 'system', 'lan', 'network', 'pon', 'wlan', 'wan')],
    'lme/pon_transceiver': {'bias_current': '12.1 mA', 'rx_power': '-21.3 dBm', 'tx_power': '2.1 dBm', 'temperature': '48 C', 'voltage': '3.3 V'},
    'lme/lan_link_status': {f'port{i}': {'status': 'Up' if i == 0 else 'Down', 'speed': '1000M' if i == 0 else '-', 'duplex': 'Full' if i == 0 else '-', 'iface': f'eth0.{i + 2}', 'rx': 123456, 'tx': 654321} for i in range(PORTS)},
    'lme/lan_status': dict({f'port{i + 1}_pwr': 'enabled' for i in range(PORTS)}, **{f'port{i + 1}_speed': 'auto' for i in range(PORTS)}, pending=False, remaining=0),
    'lme/lan_ip_status': {'ip': '192.168.1.1', 'subnet': '255.255.255.0'}, 'lme/lan_opts': {'ok': True, 'igmp': 1, 'block': 0},
    'lme/dhcp_status': {'enabled': True, 'pool_start': '192.168.1.33', 'pool_end': '192.168.1.200', 'mask': '255.255.255.0', 'gateway': '192.168.1.1', 'lease': 86400, 'domain': 'bbrouter', 'dns_opt': 0, 'dns1': '', 'dns2': '', 'dns3': '', 'pending': False, 'remaining': 0, 'mode': 2, 'relay_server': '', 'br0_ip': '192.168.1.1', 'br0_mask': '255.255.255.0'},
    'lme/lan_leases': {'ok': True, 'mode': 2, 'running': True, 'supported': True, 'leases': [{'mac': MAC(i), 'ip': f'192.168.1.{40 + i}', 'name': 'a-phone-with-a-rather-long-name-<b>', 'remaining': 3600 * i, 'wifi': i % 2 == 0} for i in range(1, 5)]},
    'lme/arp_table': {'ok': True, 'entries': [{'ip': f'10.0.0.{9 + i}', 'mac': MAC(i), 'dev': 'br1' if i % 2 else 'br0', 'state': s} for i, s in enumerate(('REACHABLE', 'STALE', 'FAILED', 'PERMANENT'))]},
    'lme/bridge_get': {'ok': True, 'age': 300, 'stp': 0, 'live_age': 300, 'live_stp': 0}, 'lme/bridge_macs': {'ok': True, 'entries': [{'mac': MAC(i), 'port': p, 'br': 'br1', 'local': i == 0, 'age': i * 7} for i, p in enumerate(('wlan0', 'wlan1-vap0', 'eth0.3.0'))]},
    'lme/gpon_status': {'gpon_sn': 'TEST12345678', 'loid': 'user', 'loid_passwd': 'made-up', 'ploam_passwd': '', 'pon_mode': 1, 'pon_auto': 0},
    'lme/epon_status': {'loid': 'user', 'loid_passwd': 'made-up', 'llids': [{'idx': 0, 'llid': 1, 'valid': 1, 'mac': '020000000001'}], 'pon_mode': 2, 'pon_auto': 0},
    'lme/omci_cfg_get': dict({'pon_mode': 1, 'pon_auto': 0, 'omci_running': True}, **{k: {'ok': True, 'v': '0'} for k in 'dbg_level logfile logfile_mask dual_mgmt veip_slot sw_ver1 sw_ver2 vpc tm_opt custom_bdp custom_rdp custom_mcast custom_me vlan_cfg_type vlan_manu_mode vlan_manu_vid vlan_manu_pri'.split()}),
    'lme/omci_status': {'pon_mode': 1, 'pon_auto': 0, 'omci_running': True, 'omcicli': True, 'onu_state': 'O5', 'onu_state_raw': '5', 'device_type': '1', 'dual_mgmt': '0', 'veip_slot': '0', 'dbg_level': '0', 'loid_auth': '1', 'auth_uptime': '100', 'olt_g': '', 'ont_g': '', 'ont2_g': '', 'sw_image': ''},
    'lme/reboot_sched_get': {'mode': 'time', 'uptime_secs': 86400, 'tod_time': '04:30', 'days': [0, 3]}, 'lme/syslog_get': {'ok': True, 'on': True, 'size_kb': 64, 'level': 7, 'mode': 1, 'running': True, 'off': ''},
    'lme/syslog_lines': 'Mar 15 18:00:00 shop user.notice hotspot: a coin <b>of 5</b>\nMar 15 18:00:01 shop user.err ota: made up\n',
    'lme/wan_profile_status': [{'ifname': 'nas0_0', 'status': 'up', 'ipaddr': '100.64.3.7', 'subnetmask': '255.255.255.0', 'rx_mb': '134.41', 'tx_mb': '17.34'}], 'lme/wlan_card': {'ok': True, '5': _card('5'), '24': _card('24')},
    'lme/sitesurvey_load': {'iface': 'wlan1', 'scan': 'ok', 'aps': [{'mac': '0200000000aa', 'channel': 6, 'ssid': 'Neighbour <i>', 'rssi': 60, 'encryption': 'WPA2-AES', 'network': 'BGN', 'bandwidth': '20MHz'}], 'channels': [{'ch': c, 'load': 60 - 4 * c, 'free': 60, 'inter': 10, 'noise': -90} for c in (1, 6, 11)], 'host': {'enabled': True, 'auto': True, 'ssid': 'Home', 'channel': 1, 'bandwidth': 20, 'offset': ''}},
    'lme/devicelimit': {'maxsta': 32}, 'lme/loop_get': {'ok': True, 'on': 1, 'every': 5, 'retry': 300, 'type': 'FFFA', 'vlans': '0', 'running': True, 'ports': [0, 1]},
    'services/list': {'services': [{'service': s, 'label': s.upper(), 'level': i % 4, 'proto': 'tcp', 'port': 20 + i} for i, s in enumerate(('telnet', 'ftp', 'web', 'ssh'))]},
    'bootpart/trial': {'ok': True, 'trial': False, 'active': '0', 'commit': '0', 'installer': False},
    'bootpart/status': {'supported': True, 'active': '0', 'commit': '0', 'tryactive': '', 'updater': 'ok', 'running_version': 'V1.0', 'state': 'idle', 'message': '', 'busy': False, 'staged': None, 'slots': [{'id': i, 'version': f'V1.{i}', 'present': True, 'kernel_cap': 6000000, 'rootfs_cap': 40000000} for i in (0, 1)]},
    'domainblk/list': {'ok': True, 'capability': 1, 'domains': [{'idx': 0, 'domain': 'example.com'}, {'idx': 1, 'domain': 'a-rather-long-name-of-a-website.example.org'}]},
    'mibconfig/list': {'ok': True, 'files': dict({k: {'exists': False} for k in ('hs', 'default', 'hsbak')}, **{k: {'exists': True, 'size': 90000, 'mtime': 1770000000} for k in ('current', 'currentbak', 'wanbak', 'quickbak')})},
    'ota/status': {'status': 'idle', 'version': '1.6.1'}, 'ota/config': {'auto': '1', 'insecure_tls': '0', 'channel': 'stable'}, 'ota/changelog': '# Changelog\n## Unreleased\n- **A made-up line.** Text\n', 'ota/check': {'current': '1.6.1', 'latest': '1.6.2', 'update_available': True, 'ahead': False, 'channel': 'stable', 'notes': 'Release 1.6.2'}, 'ota/log': '',
    'pwreset/cfg': {'ok': True, 'on': True, 'lights': False}, 'pwreset/info': {'ok': True, 'usable': True, 'power': True}, 'webuser/cfg': {'ok': True, 'on': False, 'name': '', 'has_password': False, 'pages': _page_list()},
    'tailscale/status': {'ok': True, 'running': True, 'enabled': True, 'ssh': False, 'exit_node': False, 'accept_routes': False, 'accept_dns': False, 'routes': '192.168.1.0/24', 'hostname': 'shop', 'tags': '', 'ip': '100.64.0.9', 'ipv6': '', 'backend': 'Running', 'login_url': '', 'email': 'owner@example.com', 'username': 'owner', 'profile_pic_url': '', 'device_hostname': 'shop', 'dns_name': 'shop.example.', 'relay': '', 'key_expiry': '', 'version': '1.0', 'tun_mode': '', 'tun_note': '', 'starting': False, 'start_error': '', 'health': []},
    'acs/status': {'ok': True, 'enabled': True, 'running': True, 'mem_kb': 13000, 'error': '', 'port': 7557, 'lan_ip': '192.168.1.1', 'hotspot_ip': '10.0.0.1', 'allow': [{'mac': MAC(7), 'name': 'An access point with a rather long name <b>'}]}, 'acs/api': {'port': '7557', 'cpeUser': 'acs', 'cpePass': 'made-up-password'},
    'telegram/currency_get': {'ok': True, 'currency': '₱'}, 'telegram/notify_templates_get': {'templates': _own_texts('alerts')}, 'telegram/bot_templates_get': {'templates': _own_texts('bot')},
    'telegram/notify_get': {'hotspot': True, 'enabled': True, 'tg_enabled': True, 'discord_enabled': False, 'tg_bot_token': '1:made-up', 'tg_chat_id': '-100200300', 'discord_webhook': '', 'dedup_window': 30, 'events': {k: True for k in 'new_sale coins_inserted anti_troll session_expired session_paused session_resumed voucher_redeemed daily_report monthly_report yearly_report coin_errors'.split()}},
    'telegram/telegram_cmds_get': {'ok': True, 'installed': True, 'hotspot': True, 'running': True, 'commands': [{'name': n, 'needs_hotspot': h, 'description': n + ' and more', 'enabled': n != 'reboot'} for n, h in (('status', False), ('reboot', False), ('users', True), ('kick', True))]},
    'tr069/status': {'ok': True, 'installed': True, 'running': False, 'pid': 0, 'autoexec': 0, 'cwmp_enabled': 1, 'url': 'http://acs.example/', 'username': 'u', 'password': 'made-up', 'inform': 0, 'interval': 43200, 'conreq_name': '', 'conreq_pw': '', 'conreq_path': '', 'conreq_port': 7547, 'acl_enable': 0},
    'wan-profile/list': {'ok': True, 'total': 4, 'applying': False, 'live_apply': True, 'wan_port': -1, 'profiles': [wan(0, 'internet', 1, 1, 1, '100.64.3.7', 'nas0_0'), wan(1, 'iptv', 0, 0, 1, '', 'nas0_1'), wan(2, '<b>pppoe', 2, 0, 1, '10.9.8.7', 'ppp0'), wan(3, 'old', 1, 0, 0, '', 'nas0_3')]},
    'wan-repurpose/iface_list': {'interfaces': [{'iface': 'eth0.2.0', 'ip': '', 'gateway': '', 'default_route': False, 'watchdog_running': False, 'udhcpc_running': False, 'in_br0': True, 'iface_up': True}]},
    'wlanadvanced/adv_status': lambda f: {'band': '24', 'wlan_if': 'wlan1', 'shortgi': 1, 'band_steering': 0, 'regdomain_5': 1, 'regdomain_24': 1, 'unified_ssid': 0, 'rssi_supported': 1, 'rssi_prefer': -75, 'rssi_nonprefer': -60, 'ifaces': [{'idx': i, 'type': _wif(i)['type'], 'disabled': _wif(i)['disabled'], 'mimo': 0, 'txbf': 0, 'mc2u_disable': 1, 'tx_restrict': 0, 'rx_restrict': 0, 'pmf': 0, 'sha256': 0, 'rate_adaptive': 1, 'fixed_rate': 0} for i in range(6)], 'pending': False, 'remaining': 0},
    'wlanbasic/merge_status': {'enabled': 0, 'iface24': 0, 'iface5': 0, 'ifaces24': [{k: _wif(i)[k] for k in ('idx', 'type', 'ssid', 'disabled')} for i in range(6)], 'ifaces5': [{k: _wif(i)[k] for k in ('idx', 'type', 'ssid', 'disabled')} for i in range(6)]},
    'wlanbasic/nodemcu_status': {'coinEnabled': 0, 'units': []}, 'wlanbasic/rb_get': {'ok': True, 'supported': True, 'on': 0, 'ssid': '', 'ownPass': 0, 'rep5': False, 'ssid5': '', 'state': 'stopped', 'since': 0, 'wan': False},
    'wlanbasic/status': {'band': '24', 'channel': 6, 'autoChannel': 0, 'channels': list(range(1, 12)), 'channelwidth': 0, 'controlband': 0, 'txpower': 0, 'curChannel': 6, 'curBw': 20, 'stas': [2, 1, -1, -1, -1], 'ifaces': [_wif(i) for i in range(6)], 'bssidLockSupported': True, 'pending': False, 'remaining': 0},
    'wlanmac/status': {'band24': {'mode': 0, 'macs': [MAC(1)], 'disabled': 0}, 'band5': {'mode': 1, 'macs': [], 'disabled': 0}},
    'wlansta/status': {'stations': [{'iface': w, 'mac': MAC(i), 'macraw': MAC(i).replace(':', ''), 'aid': i, 'rssi': 60, 'sq': 90, 'snr': 40, 'txrate': '866', 'rxrate': '433', 'bw': '80M', 'mode': 'AC', 'linktime': 4000, 'txbytes': 123456789, 'rxbytes': 1234567, 'bf': 1} for i, w in enumerate(('wlan0', 'wlan1-vap0'))]},
    'wlanwps/status': {'wscdBin': True, 'wps2': True, 'pin': '12345670', 'pinValid': True, 'walkTime': 120, 'bands': [_wps('24'), _wps('5')]},
    'hotspot/currency_get': {'ok': True, 'currency': '₱'}, 'hotspot/hotspot_status': {'ok': True, 'running': True}, 'hotspot/income': {'daily': 137, 'monthly': 4200, 'yearly': 9000, 'total': 9000, 'day': _day, 'month': '2026-03', 'year': '2026', 'synced': True, 'est_month': 8000},
    'hotspot/income_days': {'ok': True, 'today': _day, 'first': '2026-02-20', 'days': {f'2026-03-{d:02}': 100 + d for d in range(1, 16)}, 'hours': [0, 5] * 12}, 'hotspot/hotspot_stats': {'running': True, 'sessions': 3, 'income': {'daily': 137, 'monthly': 4200, 'yearly': 9000, 'total': 9000, 'day': _day, 'month': '2026-03', 'year': '2026', 'synced': True, 'est_month': 8000}, 'currency': '₱'},
    'hotspot/config_get': {'ok': True, 'global_rate': '50mbit', 'per_user_rate': '1.5mbit', 'per_user_burst': '10k', 'unauth_rate': '1000kbit', 'inactivity_timeout': '300', 'auto_pause_enabled': True, 'auto_resume_enabled': False, 'reload_after_time_added': True, 'equal_sharing_enabled': False, 'qos_qdisc': 'auto', 'qos_qdisc_active': 'fq_codel', 'qos_qdisc_note': '', 'coin_enabled': '1', 'coin_on': True, 'voucher_on': True,
        'nodemcu_ip': '10.0.0.2', 'nodemcu_mac': '', 'nodemcu_port': '8080', 'nodemcu_1_title': 'Coin Slot', 'nodemcu_1_enabled': True, 'coin_timeout': '30', 'coin_rates': '1:15 5:90 10:210:1440', 'data_rates': '5:500 10:1500:1440', 'time_enabled': True, 'data_enabled': True, 'auto_switch': False, 'coin_psk': '', 'coin_strike_threshold': '3', 'coin_cooldown': '60', 'coin_strike_enabled': True, 'coin_queue_enabled': True,
        'portal_ip': '10.0.0.1', 'portal_port': '80', 'hotspot_br': 'br1', 'hotspot_interfaces': 'eth0.2.0 wlan0 wlan1', 'anti_tether': True, 'lan_isolate': True, 'mac_randomization_fix': True, 'hotspot_isolate': True, 'block_telnet': True, 'block_ssh': True, 'block_ftp': True, 'pause_on_boot': True, 'coin_require_internet': False, 'voucher_require_internet': False, 'voucher_strike_enabled': True, 'voucher_strike_threshold': '3', 'voucher_cooldown': '60',
        'free_wifi_enabled': True, 'free_wifi_minutes': '10', 'free_wifi_cooldown': '1440', 'free_wifi_require_internet': True, 'free_wifi_expiry_mode': 'none', 'free_wifi_expiry_minutes': '60', 'free_wifi_claims': 2, 'hwnat_state': '', 'internet_up': True, 'hotspot_running': True, 'hotspot_starting': False},
    'hotspot/sessions': [dict(mac=MAC(1), ip='10.0.0.11', remaining=3600, total=7200, used=3600, paused=False, available_coins=0, mode='time', data_remaining=0, data_total=0, data_used=0, data_paused=False), dict(mac=MAC(2), ip='10.0.0.12', remaining=0, total=0, used=0, paused=False, available_coins=3, mode='data', data_remaining=400000000, data_total=500000000, data_used=100000000, data_paused=False),
        dict(mac=MAC(3), ip='?', remaining=900, total=900, used=0, paused=True, available_coins=0, mode='none', data_remaining=0, data_total=0, data_used=0, data_paused=False), dict(mac=MAC(4), ip='?', remaining=0, total=0, used=0, paused=True, available_coins=2, coins_only=True, mode='none', data_remaining=0, data_total=0, data_used=0, data_paused=False)],
    'hotspot/vouchers_get': {'ok': True, 'vouchers': [dict(code='WIFI1234', duration=5400, type='time'), dict(code='2345E678', duration=3600, type='time'), dict(code='01234567', duration=3600, type='time'), dict(code='DATA0001', duration=0, type='data', amount_mb=1500, validity_min=1440), dict(code='BROKEN', duration=0, bad='amount')]},
    'hotspot/voucher_print_info': {'ok': True, 'title': "Aling Nena's <Net> & Co", 'currency': '₱', 'ssids': ['Piso WiFi', 'Piso WiFi 5G']}, 'hotspot/whitelist_get': {'ok': True, 'list': [MAC(9), MAC(10)]},
    'hotspot/dhcp_get': {'ok': True, 'gateway': '10.0.0.1', 'bits': 24, 'dhcp_start': '10.0.0.5', 'dhcp_end': '10.0.0.254', 'dns': '1.1.1.1', 'nodemcu_pool': ['10.0.0.2', '10.0.0.3', '10.0.0.4'], 'max_nodemcus': 3, 'nodemcu_count': 1}, 'hotspot/dhcp_leases': {'ok': True, 'supported': True, 'leases': [{'mac': MAC(i), 'ip': f'10.0.0.{9 + i}', 'remaining': 3600 * i, 'expired': i == 0} for i in range(3)]},
    'hotspot/ifaces_get': {'ok': True, 'hotspot_br': 'br1', 'hotspot_interfaces': 'eth0.2.0 wlan1', 'portal_ip': '10.0.0.1', 'portal_port': '80', 'hotspot_running': True, 'hotspot_starting': False, 'wan_port_iface': '', 'bridge_members': ['eth0.2.0', 'wlan1'], 'interfaces': [{'name': n, 'mac': MAC(i), 'type': y, 'up': i < 2, 'in_bridge': i < 2, 'wan_port': False} for i, (n, y) in enumerate((('eth0.2.0', 'lan'), ('wlan1', 'wlan'), ('wlan0-vap0', 'wlan')))]},
    'hotspot/nodemcus_get': {'ok': True, 'max_nodemcus': 3, 'auto_iface': False, 'iface_detect': True, 'ports': ['wlan0', 'wlan1', 'eth0.3'], 'nodemcus': [{'id': i, 'title': n, 'ip': f'10.0.0.{i + 1}', 'mac': f'02000000000{i}', 'port': '80', 'psk': 'made-up', 'enabled': i == 1, 'primary': i == 1, 'iface': 'wlan1', 'group': ''} for i, n in ((1, 'Coin Slot'), (2, '<b>Store</b> & "gate" with a rather long name'))]},
    'hotspot/nodemcu_status': {'ok': True, 'fw': '1.4.1', 'cpu_mhz': 80}, 'hotspot/own_info': {'ok': True, 'on': False, 'free': 9000000, 'files': []}, 'hotspot/portal_css_info': {'ok': True, 'has_css': 0, 'enabled': 1, 'has_prev': 0, 'bytes': 0, 'max_bytes': 24576}, 'hotspot/portal_css_get': '', 'hotspot/portal_css_draft': {'ok': True, 'bytes': 0},
    'hotspot/portal_disk_space': {'ok': True, 'size_bytes': 40000000, 'used_bytes': 20000000, 'avail_bytes': 20000000, 'usable_bytes': 17000000, 'reserve_bytes': 3145728},
    'hotspot/portal_get': {'ok': True, 'title': 'My Shop', 'brand': 'beta', 'logo': '/img/favicon.ico', 'promos': [], 'bg_music': '', 'coin_sound': '/audio/coin_sound.mp3', 'insert_bg_music': '/audio/insert_bg_music.mp3', 'footer': 'Vouchers are single-use.', 'currency': '₱'},
    'hotspot/portal_theme_list': {'ok': True, 'current': 'default', 'themes': [{'id': i, 'name': i.title(), 'description': 'A look', 'author': 'lmepisowifi', 'license': 'AGPL-3.0-or-later', 'swatch': ['#18181c', '#f59e0b', '#3b82f6', '#ffffff']} for i in ('default', 'other')]},
    'portal_img/': '', 'portal_audio/': '',
}
def answers(more=None): return dict(copy.deepcopy(ANSWERS), **(more or {}))
def html_pages(): return sorted(f for f in os.listdir(W) if f.endswith('.html'))
class Always(dict):
    """every request gets the same answer, except those named"""
    def __init__(s, value, **k): super().__init__(k.pop('but', {})); s.value = value
    def get(s, k, d=None): return super().get(k, s.value)
class Admin(Tab):
    """a Tab with ANSWERS. every=FAIL or 500: all requests get that. commit=True: comes back at once, for opening several pages at a time"""
    def __init__(t, b, page, more=None, every=None, but=None, commit=False, clock=False, **k):
        t._every, t._but, t._commit, t._clock = every, but or {}, commit, clock
        k['init'] = k.get('init', '') + ";window._said=[];new MutationObserver(L=>L.forEach(m=>m.addedNodes.forEach(n=>{if(n.classList&&n.classList.contains('toast'))_said.push(n.textContent)}))).observe(document,{subtree:true,childList:true})"
        super().__init__(b, page, answers(more), **k)
    def open(t, page, wait=True):
        if t._every is not None: t.answers = Always(t._every, but=t._but)
        if t._clock: t._clock = False; t.p.clock.install()
        if t._commit: t.p.goto(HOST + '/' + page, wait_until='commit')
        else: super().open(page, wait)
class Page(Admin):
    """for many pages at a time: the router answers after the page and its scripts are there. several(b, names, ...) opens them in groups; an option may be a function of the name"""
    def __init__(t, *a, **k): t.held = []; super().__init__(*a, commit=True, wait=False, **k)
    def _route(t, r):
        if t.held is not None and '/cgi-bin/' in r.request.url: t.held.append(r)
        else: super()._route(r)
    def go(t):
        t.p.wait_for_load_state('load'); h, t.held = t.held, None
        for r in h: super()._route(r)
    def left(t): return '' if t.p.url.split('?')[0].split('#')[0] == HOST + '/' + t.name else t.p.url
def calm(T, ms=200):
    """until none of these pages made a request for ms"""
    k = None
    while k != [len(t.log) for t in T]: k = [len(t.log) for t in T]; T[0].p.wait_for_timeout(ms)
def several(b, names, at_once=10, **k):
    for i in range(0, len(names), at_once):
        T = []
        for f in names[i:i + at_once]: t = Page(b, f, **{x: (v(f) if callable(v) else v) for x, v in k.items()}); t.name = f; T.append(t)
        for t in T: t.go()
        yield T
        for t in T: t.close()
SPECIAL = {'login.html': {'check_auth/': 'anonymous'}, 'resetpw.html': {'check_auth/': 'anonymous'}}      # with a login they send you on to the dashboard
def _said(t):
    """what the page said in its small messages since the last t.hush()"""
    return ' | '.join(t.p.evaluate("()=>[...(window._said||[]),...[...document.querySelectorAll('.toast')].map(e=>e.textContent)]"))
def _hush(t): t.p.evaluate('()=>{window._said=[]}')
def _pick(t, sel, value):
    """choose in a list: the pages draw their own list over the browser's"""
    t.p.evaluate("([s,v])=>{const e=document.querySelector(s);e.value=v;for(const x of ['input','change'])e.dispatchEvent(new Event(x,{bubbles:true}))}", [sel, value])
def _open(t):
    """until no waiting screen covers the page"""
    t.p.wait_for_function("()=>{const o=document.getElementById('overlay');return !o||!o.checkVisibility({visibilityProperty:true,opacityProperty:true})}")
def _unfold(t):
    """open the folded cards"""
    if t.p.evaluate("()=>{const L=document.querySelectorAll('.card.collapsed .card-header.collapsible');L.forEach(e=>e.click());return L.length}"): t.p.wait_for_timeout(400)
def _fields(t, fill):
    t.unfold()
    if callable(fill): fill(); return
    for s, v in fill.items():
        if t.p.locator(s).evaluate('e=>e.tagName') == 'SELECT': t.pick(s, v)
        else:
            t.p.fill(s, v)
            if t.p.input_value(s) != v: t.p.fill(s, v)
def _save(t, name, fill, button, key, want, refusal=None, still=None, only=False, double=True, confirm=False):
    """type (fill: {field: value} or a function), press, and check: the refusal is shown and the values stay; then a (double) click sends key once, with the fields of want (only: and no others)"""
    press = lambda two: (t.p.dblclick if two else t.p.click)(button); good = t.answers.get(key); ask = lambda: confirm and t.yes()
    mine = lambda: [f for k, f in t.posts if k == key]; part = lambda f: f if only else {k: f.get(k) for k in want}
    if refusal is not None:
        t.hush(); t.open_(); t.fields(fill); t.answers[key] = refusal; press(False); ask(); t.quiet(120); t.open_()
        ck(f'{name}: the router refused, and the page says nothing', t.said() != '', True)
        ck(f'{name}: the router refused, and what was typed is gone', still() if still else {s: t.p.input_value(s) for s in fill}, True if still else fill); t.answers[key] = good if good is not None else {'ok': True}
    t.open_(); t.fields(fill); t.posts.clear(); press(double); ask(); t.quiet(120); ck(f'{name}: {"a double click" if double else "Save"} sends it once, as typed', [part(f) for f in mine()], [want]); t.open_()
@contextlib.contextmanager
def part(name):
    """one page of a longer test: when something is missing on it, that is said, and the test goes on with the next one"""
    try: yield
    except Exception as e: ck(f'{name}: something that this test needs is not there or cannot be pressed', ' '.join(str(e).split())[:400], '')
Tab.said, Tab.hush, Tab.pick, Tab.open_, Tab.unfold, Tab.fields, Tab.save = _said, _hush, _pick, _open, _unfold, _fields, _save
# ── the customers' page ──
class Shop:
    """the router behind the portal: it counts coins and keeps one customer's time and data, and answers as status.sh, coin.sh, login.sh and logout.sh do.
    A test puts coins in with shop.coins += 5, and looks at shop.asked: every request (program, action or fields)"""
    def __init__(s, rates='5:90 10:210', data='', **k):
        s.rates, s.data, s.coins, s.bank, s.time, s.mb, s.run, s.sid, s.done, s.window = rates, data, 0, 0, 0, 0, '', '', False, 30; s.vouchers = {}; s.queue = 0; s.slot = 'ok'; s.on = s.voucher_on = True; s.asked = []; s.down = False; s.more = {}; s.__dict__.update(k)
    def buys(s, rates, pesos):
        n = 0
        for a, b in sorted(([int(y) for y in x.split(':')[:2]] for x in rates.split()), reverse=True): n += pesos // a * b; pesos %= a
        return n, pesos
    def both(s): return bool(s.rates and s.data)
    def kinds(s): return dict(time_enabled=bool(s.rates), data_enabled=True) if s.data else {}
    def worth(s, n): return dict(amount=n, minutes=s.buys(s.rates, n)[0], **({'data_bytes': s.buys(s.data, n)[0] * 10**6} if s.data else {}))
    def status(s, f):
        o = dict(logged_in=bool(s.run), mac=MAC(1), ip='10.0.0.11', connection='WLAN', wlan_iface='Piso WiFi', band='5 GHz', rssi=60, snr=30, reload_after_time_added=False, **s.kinds(), **s.more)
        if s.bank: o['available_coins'] = s.bank
        if s.run or s.time or s.mb: o.update(remaining=s.time, total=max(s.time, 1), used=0, expiring_remaining=0, expiring_deadline_secs=0)
        if s.mb: o.update(data_remaining=s.mb * 10**6, data_total=s.mb * 10**6, data_used=0, data_expiring_remaining=0, data_expiring_deadline_secs=0)
        if s.run: o.update({'mode': s.run} if s.data else {})
        elif s.time or s.mb: o.update(has_paused=True, auto_resume=False, **({'resume_mode': 'time' if s.time else 'data'} if s.data else {}))
        return o
    def finish(s):
        n, s.sid = s.bank + s.coins, ''; w = s.worth(n); s.coins = s.bank = 0; w['status'] = 'complete'
        if s.both(): s.bank = n; return dict(w, choose=True, preview_minutes=w['minutes'], preview_data_bytes=w['data_bytes'])
        if s.rates: got, s.bank = s.buys(s.rates, n); s.time += got * 60; s.run = 'time' if got else s.run
        else: got, s.bank = s.buys(s.data, n); s.mb += got; s.run = 'data' if got else s.run
        return w
    def coin(s, q):
        a = q.get('action')
        if a == 'config': return dict(enabled=s.on, timeout=s.window, rates=s.rates, data_rates=s.data, resume=False, resume_nodemcu=1, pending=False, suspended=False, cooldown_remaining=0, nodemcus=[dict(id=1, title='Coin Slot')], voucher_enabled=s.voucher_on, **s.kinds())
        if a == 'start':
            if s.queue: return dict(queued=True, position=s.queue)
            if s.slot == 'gone': return dict(error='Coinslot Unavailable')
            s.sid, s.done = 'abcdef0123456789', False; return dict(sid=s.sid, timeout=s.window, **s.worth(s.bank))
        if a == 'poll':
            if s.done: s.last = s.finish() if s.sid else s.last; return s.last
            return dict(status='reconnecting' if s.slot == 'lost' else 'active', remaining=s.window, **s.worth(s.bank + s.coins))
        if a == 'cancel':
            if s.worth(s.bank + s.coins)['minutes'] or s.data and s.worth(s.bank + s.coins)['data_bytes']: s.done = True
            else: s.bank += s.coins; s.coins = 0; s.sid = ''
            return dict(ok=True)
        if a == 'convert':
            n = int(q.get('amount') or s.bank); got, left = s.buys(s.data if q['to'] == 'data' else s.rates, n); s.bank += left - n
            if q['to'] == 'data': s.mb += got
            else: s.time += got * 60
            s.run = s.run or q['to']; return dict(ok=True, to=q['to'], minutes=0 if q['to'] == 'data' else got, data_bytes=got * 10**6 if q['to'] == 'data' else 0, banked=s.bank, resumed=s.run == q['to'], mode=s.run)
    def login(s, f):
        if 'voucher' in f:
            if f['voucher'] not in s.vouchers: return dict(ok=False, error='invalid')
            had, s.time, s.run = bool(s.time), s.time + s.vouchers.pop(f['voucher']) * 60, 'time'; return dict(ok=True, stacked=had, remaining=s.time, total=s.time, duration=s.time, mac=MAC(1))
        if 'free' in f: s.time, s.run = 600, 'time'; return dict(ok=True, stacked=False, remaining=600, total=600, duration=600, mac=MAC(1))
        s.run = f.get('mode', 'time'); return dict(ok=True, stacked=False, remaining=s.time, total=s.time, duration=0, mac=MAC(1), **({'mode': s.run} if s.data else {}))
    def logout(s, f): s.run = ''; return dict(ok=True, mac=MAC(1))
class Portal(Tab):
    """the customers' page, with a Shop behind it: t.shop"""
    def __init__(t, b, shop=None, page='index.html', **k):
        t.shop = shop or Shop(); k['init'] = k.get('init', '') + ";window._said=[];new MutationObserver(L=>L.forEach(m=>m.addedNodes.forEach(n=>{if(n.classList&&n.classList.contains('toast'))_said.push(n.textContent)}))).observe(document,{subtree:true,childList:true})"
        k.setdefault('w', 360); super().__init__(b, page, wait=False, **k)
    def _route(t, r):
        q = r.request; u = urllib.parse.urlsplit(q.url); S = t.shop; n = os.path.basename(u.path)
        if u.scheme + '://' + u.netloc != HOST: t.outside.append(q.url); return r.abort()
        if '/cgi-bin/' not in u.path:
            f = REPO + '/hotspot' + urllib.parse.unquote(u.path); return r.fulfill(body=open(f, 'rb').read(), content_type=mimetypes.guess_type(f)[0] or 'text/plain') if os.path.isfile(f) else r.fulfill(status=404, body='')
        Q = dict(urllib.parse.parse_qsl(u.query)); F = dict(urllib.parse.parse_qsl(q.post_data or '', keep_blank_values=True)); t.log.append((n, q.method, Q or F))
        if n in ('portal_theme.sh', 'portal_css.sh'): return r.fulfill(body='', content_type='text/css')
        if S.down: return r.abort()
        if n == 'portal_config.sh': return r.fulfill(json=dict(title="Aling Nena's <Net>", brand='beta', logo='/img/favicon.ico', promos=[], bg_music='', coin_sound='', insert_bg_music='', footer='Ask at the store.', theme='default', currency='₱'))
        S.asked.append((n, Q.get('action') if n == 'coin.sh' else F)); return r.fulfill(json=S.status(F) if n == 'status.sh' else S.coin(Q) if n == 'coin.sh' else S.login(F) if n == 'login.sh' else S.logout(F))
    def see(t, name, js, secs=12):
        """wait until js is true on the page; a check that fails when it never is"""
        try: t.p.wait_for_function('()=>{const $=i=>document.getElementById(i), T=i=>$(i).textContent.trim(), V=i=>$(i).checkVisibility();return !!(' + js + ')}', timeout=secs * 1000); ck(name, True)
        except Exception: ck(name, 'on the page: ' + ' '.join(t.text().split())[:400] + ' | messages: ' + t.said(), js)
    def sent(t, n, a=None): return [x for k, x in t.shop.asked if k == n and (a is None or x == a)]
