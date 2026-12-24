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

printf '%s\n' "1 root 1 S uclient-fetch --header=Authorization: Basic SECRET http://x" "2 root 1 S openssl enc -K SECRET -iv 0" \
	"3 root 1 S openssl dgst -macopt hexkey:SECRET" "4 root 1 S pppd user x password SECRET" "5 root 1 S /usr/sbin/dnsmasq -C /var/etc/dnsmasq.conf" |
	be7000_ps_without_secrets > "$T/ps"
grep SECRET "$T/ps" && fail "a secret is in the list of programs"
grep -q "dnsmasq -C /var/etc" "$T/ps" || fail "the list of programs is damaged"
echo "boot log without secrets: OK"
