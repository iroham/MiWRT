#!/bin/sh
# The boot log is meant to be posted in an issue: no password, key or login may be in it, also not
# one that runs over several lines, and what helps to find a fault has to stay. Needs OpenWrt's uci.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
command -v uci >/dev/null || { echo "uci is not installed" >&2; exit 2; }
T=$(mktemp -d "${TMPDIR:-/tmp}/bootlog.XXXXXX")
trap 'rm -rf "$T"' EXIT HUP INT TERM
fail() { echo "FAIL: $*" >&2; exit 1; }
. "$ROOT/overlay-files/lib/functions/be7000-bootlog.sh"

cat > "$T/wireless" <<'W'
config wifi-iface 'a'
	option ssid 'Name'
	option encryption 'sae'
	option wpa_group_rekey '0'
	option key 'SECRET \'
	option disabled '0'
	option sae_password 'SECRET'\''s'
	list r0kh '02:00:00:00:00:01,nas,SECRET'
	list r1kh '02:00:00:00:00:01,02:00:00:00:00:02,SECRET'
	option priv_key_pwd 'SECRET'
	list hostapd_bss_options 'wpa_passphrase=SECRET'
	option auth_secret 'SECRET'
	option hidden '1'
W
cat > "$T/network" <<'W'
config interface 'wan'
	option proto 'pppoe'
	option username 'SECRET@isp'
	option password 'SECRET
SECRET second line
	option proto '\''SECRET'\''
SECRET last'
	option mtu '1492'
	option pppd_options 'debug password SECRET'
	option clientid 'SECRET'
	option sendopts '61:SECRET'
	option updatekey 'SECRET'
	option password2 'SECRET'
	option okey 'SECRET'
	option pincode 'SECRET'

config interface 'wg'
	option private_key 'SECRET='
	option listen_port '51820'
	option note 'two
lines'
	option metric '5'
W
for f in wireless network; do uci -c "$T" -q export $f; done | be7000_uci_without_secrets > "$T/out"
grep -n SECRET "$T/out" && fail "a secret is in the log"
for k in "ssid 'Name'" "encryption 'sae'" "wpa_group_rekey '0'" "disabled '0'" "hidden '1'" "proto 'pppoe'" "mtu '1492'" "listen_port '51820'" "note 'two" "metric '5'"; do
	grep -qF "$k" "$T/out" || fail "missing from the log: $k"
done
grep -q "option key <removed>" "$T/out" || fail "it does not show that there is a key"
[ "$(grep -c "^config " "$T/out")" = 3 ] || fail "sections are missing"

cat > "$T/psin" <<'W'
    1 root      1 S    uclient-fetch --header=Authorization: Basic SECRET http://x
    2 root      1 S    openssl enc -K SECRET -iv 0
    3 root      1 S    openssl dgst -macopt hexkey:SECRET
    4 root      1 S    pppd nodetach user SECRET@isp password SECRET
    5 root      1 S    /usr/sbin/dnsmasq -C /var/etc/dnsmasq.conf -k -x /var/run/dnsmasq/dnsmasq.pid
    6 root      1 S    tailscale up --authkey=tskey-SECRET
    7 root      1 S    tailscale up --auth-key tskey-SECRET --accept-dns=false
    8 root      1 S    openconnect --token-secret=SECRET vpn.example
    9 root      1 S    curl -H Authorization: Bearer SECRET https://x
   10 root      1 S    curl -s https://name:SECRET@host.example/list
   11 root      1 S    wget https://host.example/get?token=SECRET&x=1
   12 root      1 S    wget https://host.example/hook/0123456789abcdef0123456789abcdef0123SECRET
   13 root      1 S    mosquitto_pub -u name -P x --psk SECRET
   14 root      1 S    prog --client-secret SECRET
   15 root      1 S    prog -apikey SECRET
   16 root      1 S    prog API_KEY=SECRET run
   17 root      1 S    prog --Password=SECRET
   18 root      1 S    /usr/sbin/hostapd -s -g /var/run/hostapd/global
   19 root      1 S    /sbin/udhcpc -p /var/run/udhcpc-wan.pid -s /lib/netifd/dhcp.script -f -t 0 -i wan
   20 root      1 S    /usr/sbin/odhcpd
   21 root      1 S    curl -s -o /tmp/x https://sub.example.net/link/SECRETtokenAbCdEf012345
   22 root      1 S    curl -s https://sub.example.net/s/SECRET12-3f6a-4c1d-9b7e-0123456789ab
   23 root      1 S    curl -s https://sub.example.net?t=SECRETshort
   24 root      1 S    curl -s -u admin:SECRETpw http://192.168.1.2:3000/control/status
   25 root      1 S    curl -s -uadmin:SECRETpw http://192.168.1.2:3000/
   26 root      1 S    curl -sS -4su admin:SECRETpw http://192.168.1.2:3000/x
   27 root      1 S    /usr/sbin/uhttpd -f -h /www -r router -x /cgi-bin -u /ubus -p 0.0.0.0:80
W
be7000_lines_without_secrets < "$T/psin" > "$T/ps"
grep SECRET "$T/ps" && fail "a secret is in the list of programs"
for k in "dnsmasq -C /var/etc/dnsmasq.conf -k -x /var/run/dnsmasq/dnsmasq.pid" "hostapd -s -g /var/run/hostapd/global" \
	"udhcpc -p /var/run/udhcpc-wan.pid -s /lib/netifd/dhcp.script -f -t 0 -i wan" "/usr/sbin/odhcpd" "tailscale up" \
	"openconnect" "@host.example/" "mosquitto_pub" "://sub.example.net/" "http://192.168.1.2:3000/" "uhttpd -f -h /www -r router -x /cgi-bin -u /ubus -p 0.0.0.0:80"; do
	grep -qF -- "$k" "$T/ps" || fail "the list of programs is damaged: $k"
done
[ "$(wc -l < "$T/ps")" = 27 ] || fail "lines of the list of programs are lost"

# the system log goes through the same filter, and keeps what a fault is found with
cat > "$T/login" <<'W'
Sat Dec 26 10:00:01 2026 daemon.info tailscaled[900]: logged in with authkey=tskey-SECRET
Sat Dec 26 10:00:02 2026 daemon.err uclient-fetch[901]: cannot fetch https://name:SECRET@host.example/x
Sat Dec 26 10:00:03 2026 user.notice prog: started with --token SECRET
Sat Dec 26 10:00:04 2026 daemon.notice prog: session 0123456789abcdef0123456789abcdef0123456789SECRET opened
Sat Dec 26 10:00:05 2026 daemon.info hostapd: phy0-ap0: STA 02:00:00:00:00:01 IEEE 802.11: authenticated
Sat Dec 26 10:00:06 2026 daemon.info hostapd: phy0-ap0: STA 02:00:00:00:00:01 WPA: pairwise key handshake completed (RSN)
Sat Dec 26 10:00:07 2026 daemon.info dnsmasq-dhcp[1]: DHCPACK(br-lan) 192.168.1.20 02:00:00:00:00:01 phone
Sat Dec 26 10:00:08 2026 kern.info kernel: [   12.345678] br-lan: port 1(lan1) entered forwarding state
Sat Dec 26 10:00:09 2026 user.notice bigoverlay: settings partition is ready, rebooting to switch /overlay over
Sat Dec 26 10:00:10 2026 daemon.notice netifd: Interface 'wan' is now up
Sat Dec 26 10:00:11 2026 authpriv.info dropbear[950]: Child connection from 192.168.1.20:50000
W
be7000_lines_without_secrets < "$T/login" > "$T/log"
grep SECRET "$T/log" && fail "a secret is in the system log part"
tail -n 7 "$T/login" > "$T/want"; tail -n 7 "$T/log" > "$T/got"
cmp -s "$T/want" "$T/got" || fail "ordinary log lines were changed: $(grep -vxFf "$T/want" "$T/got" | head -3)"
[ "$(wc -l < "$T/log")" = 11 ] || fail "log lines are lost"
# both places the log is copied from use it
[ "$(grep -c 'logread .*|' "$ROOT/overlay-files/lib/functions/be7000-bootlog.sh")" = 2 ] || fail "test setup: the log copies moved"
n=$(awk '/logread 2>\/dev\/null/ { on = 1 } on && /be7000_lines_without_secrets/ { c++; on = 0 } END { print c + 0 }' "$ROOT/overlay-files/lib/functions/be7000-bootlog.sh")
[ "$n" = 2 ] || fail "a copy of the system log is written unfiltered"
echo "boot log without secrets: OK"
