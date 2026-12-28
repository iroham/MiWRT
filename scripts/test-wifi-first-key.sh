#!/bin/sh
# The Wi-Fi network of a fresh install (be7000-wifi-defaults, miwrt-wifi-defaults on the Redmi AC2100):
# the serial number as password where it can be read, a random password where it cannot, never one
# that is published, and the random one is shown at login until it is changed. On the BE7000 a band
# whose stock network was not taken keeps this network. Needs OpenWrt's uci.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
command -v uci >/dev/null || { echo "uci is not installed" >&2; exit 2; }
T=$(mktemp -d "${TMPDIR:-/tmp}/wififirst.XXXXXX")
trap 'rm -rf "$T"' EXIT HUP INT TERM
fail() { echo "FAIL: $*" >&2; exit 1; }
BE="$ROOT/overlay-files/etc/init.d/be7000-wifi-defaults"
AC="$ROOT/overlay-ac2100/etc/init.d/miwrt-wifi-defaults"
NOTE="$ROOT/overlay-files/etc/profile.d/miwrt-wifi-key.sh"
IMPORT="$ROOT/overlay-files/usr/sbin/be7000-stock-import"

if grep -n 'be7000openwrt\|="\{0,1\}miwrt-ac2100\|FALLBACK' "$BE" "$AC"; then fail "a password that is the same on every router is still in the scripts"; fi

# the scripts work in the background; here they are waited for
FG='s#^\(\t) </dev/null >/dev/null 2>&1\) &$#\1#'
sed -e "s#/etc/#$T/etc/#g" -e "s#/usr/sbin/be7000-stock-import#stock_import#" -e "$FG" "$BE" > "$T/be"
sed -e "s#/etc/#$T/etc/#g" -e "$FG" "$AC" > "$T/ac"
! grep -q '2>&1 &$' "$T/be" && ! grep -q '2>&1 &$' "$T/ac" || fail "test setup: the scripts still work in the background"
sed -e "s#/etc/#$T/etc/#g" "$NOTE" > "$T/note"
sed -e '/^# the files made here hold passwords$/,$d' -e "s#/etc/\.be7000#$T/etc/.be7000#g" -e "s#/etc/be7000-#$T/etc/be7000-#g" \
	-e "s#/tmp/be7000-#$T/tmp/be7000-#g" "$IMPORT" > "$T/import"
grep -q "KEYFILE=$T/etc/miwrt-wifi-key" "$T/be" && grep -q "KEYFILE=$T/etc/miwrt-wifi-key" "$T/ac" && grep -q "f=$T/etc/miwrt-wifi-key" "$T/note" ||
	fail "test setup: the scripts do not agree on the file of the password"
grep -q 'stock_import wifi-pending' "$T/be" || fail "test setup: the import was not redirected"
mkdir -p "$T/tmp" "$T/uci-save"
cd "$T"

REAL_UCI=$(command -v uci)
uci() {
	# pending changes in a place of their own, not the one every uci shares
	case " $* " in *" -c "*) "$REAL_UCI" -t "$T/uci-save" "$@" ;; *) "$REAL_UCI" -t "$T/uci-save" -c "$T/cfg" "$@" ;; esac
}
get() { "$REAL_UCI" -t "$T/uci-save" -c "$T/cfg" -q get "$1" || true; }
logger() { shift 2; echo "$*" >> "$T/syslog"; }
wifi() { echo "wifi $*" >> "$T/calls"; }
sleep() { :; }
SERIAL=
fw_printenv() { [ -n "$SERIAL" ] && echo "$SERIAL"; }
strings() { return 1; }
stock_import() ( . "$T/import"; [ "$1" = wifi-pending ] && cmd_wifi_pending )

fresh() {
	rm -rf "${T:?}/cfg" "${T:?}/etc"; mkdir -p "$T/cfg" "$T/etc"; : > "$T/syslog"; : > "$T/calls"
	echo 'root:::0:99999:7:::' > "$T/etc/shadow"
	cat > "$T/cfg/wireless" <<'W'
config wifi-device 'radio0'
	option band '2g'
	option channel '1'
	option disabled '1'

config wifi-device 'radio1'
	option band '5g'
	option channel '36'
	option disabled '1'

config wifi-iface 'default_radio0'
	option device 'radio0'
	option mode 'ap'
	option ssid 'OpenWrt'
	option encryption 'none'
	option disabled '1'

config wifi-iface 'default_radio1'
	option device 'radio1'
	option mode 'ap'
	option ssid 'OpenWrt'
	option encryption 'none'
	option disabled '1'
W
	printf "config core 'main'\n\toption lang 'auto'\n" > "$T/cfg/luci"
}
# $1 the script, run to its end
first_boot() ( . "$1"; boot )
both() { [ "$(get wireless.default_radio0.$1)" = "$2" ] && [ "$(get wireless.default_radio1.$1)" = "$2" ]; }
login_note() ( . "$T/note" )

for dev in be ac; do
	[ $dev = be ] && { SSID=OpenWrt-BE7000; MARK="$T/etc/.be7000_secure_defaults"; } || { SSID=MiWRT; MARK="$T/etc/.miwrt_wifi_defaults"; }
	# the serial number can be read: it is the password, without the slash
	fresh; SERIAL=12345/A1B2C3D4E
	first_boot "$T/$dev"
	both ssid "$SSID" && both encryption psk2 && both key 12345A1B2C3D4E && both disabled 0 || fail "$dev: network of a fresh install with a serial number: $(uci show wireless | tr '\n' ' ')"
	[ -e "$MARK" ] || fail "$dev: the first boot is not marked as done"
	[ ! -e "$T/etc/miwrt-wifi-key" ] || fail "$dev: a serial number was written down as a random password"
	[ -z "$(login_note)" ] || fail "$dev: the login shows a password although the serial number is used"
	grep -q "serial number" "$T/syslog" || fail "$dev: the log does not say what the password is"

	# it cannot: a random password, different every time, in no log, shown at login
	fresh; SERIAL=
	first_boot "$T/$dev"
	K=$(get wireless.default_radio0.key)
	both ssid "$SSID" && both encryption psk2 && both key "$K" && both disabled 0 || fail "$dev: network of a fresh install without a serial number"
	[ "${#K}" = 16 ] || fail "$dev: the random password has ${#K} characters"
	case "$K" in *[!a-hjkmnp-z2-9]*) fail "$dev: the random password has characters that are easy to mix up: $K" ;; esac
	[ "$(cat "$T/etc/miwrt-wifi-key")" = "$K" ] || fail "$dev: the random password is not kept for the login note"
	case "$(ls -l "$T/etc/miwrt-wifi-key")" in -rw-------*) ;; *) fail "$dev: others can read the file of the password" ;; esac
	if grep -q "$K" "$T/syslog"; then fail "$dev: the random password is in the log"; fi
	grep -q "random password" "$T/syslog" || fail "$dev: the log does not say where the password is"
	[ -e "$MARK" ] || fail "$dev: the first boot without a serial number is not marked as done"
	login_note > "$T/shown"
	grep -q "Wi-Fi password of this router: $K\$" "$T/shown" || fail "$dev: the login does not show the password: $(cat "$T/shown")"
	fresh; first_boot "$T/$dev"
	[ "$(get wireless.default_radio0.key)" != "$K" ] || fail "$dev: the random password is the same twice"
	# once no network has it any more, the note and the file go
	K=$(get wireless.default_radio0.key)
	uci set wireless.default_radio0.key=owners-own-key; uci commit wireless
	login_note | grep -q "$K" || fail "$dev: the note went while one band still has the password"
	uci set wireless.default_radio1.key=owners-own-key; uci commit wireless
	[ -z "$(login_note)" ] || fail "$dev: the login shows a password no network has"
	[ ! -e "$T/etc/miwrt-wifi-key" ] || fail "$dev: the file of a password no network has stays"
	# a router that was set up is left alone, as before
	fresh; uci set wireless.default_radio0.encryption=sae; uci set wireless.default_radio0.key=owners-own-key; uci commit wireless
	first_boot "$T/$dev"
	[ "$(get wireless.default_radio0.key)" = owners-own-key ] && [ "$(get wireless.default_radio1.encryption)" = none ] || fail "$dev: a router that was set up had its Wi-Fi changed"
done
# the note follows the language of LuCI
fresh; SERIAL=; first_boot "$T/be"; uci set luci.main.lang=ru; uci commit luci
login_note | grep -q "Пароль Wi-Fi этого роутера: $(get wireless.default_radio0.key)" || fail "no Russian login note"

# BE7000: the networks stock had go over the default one, band by band. A band whose network was
# not taken (open, or no password WPA takes) keeps the default network with its password.
pending() {
	mkdir -p "$T/etc"
	{ echo plain=1; for l in "$@"; do echo "$l"; done; } > "$T/etc/be7000-stock-wifi.pending"
}
fresh; SERIAL=12345/A1B2C3D4E
pending "wifi_5G_ssid=Home 5G" wifi_5G_encryption=sae-mixed wifi_5G_hidden= "wifi_5G_key=stock password"
first_boot "$T/be"
[ "$(get wireless.default_radio1.ssid)" = 'Home 5G' ] && [ "$(get wireless.default_radio1.key)" = 'stock password' ] && [ "$(get wireless.default_radio1.encryption)" = sae-mixed ] ||
	fail "the 5 GHz network of stock was not put over the default one"
[ "$(get wireless.default_radio0.ssid)" = OpenWrt-BE7000 ] && [ "$(get wireless.default_radio0.encryption)" = psk2 ] && [ "$(get wireless.default_radio0.key)" = 12345A1B2C3D4E ] ||
	fail "the band without a stock network has no default network with a password: $(get wireless.default_radio0.ssid) $(get wireless.default_radio0.encryption)"
[ "$(get wireless.default_radio0.disabled)" = 0 ] && [ "$(get wireless.default_radio1.disabled)" != 1 ] &&
	[ "$(get wireless.radio0.disabled)" = 0 ] && [ "$(get wireless.radio1.disabled)" = 0 ] || fail "a band is off"
[ -e "$T/etc/.be7000_secure_defaults" ] && [ ! -e "$T/etc/be7000-stock-wifi.pending" ] || fail "first boot with stock networks not finished"
grep -q "^wifi reload" "$T/calls" || fail "Wi-Fi was not restarted"
# an open network that an older version left waiting is not taken either, and a random password that
# ends up on one band only is still shown
fresh; SERIAL=
printf '%s\n' "wifi_2G_ssid='Open'" "wifi_2G_encryption='none'" "wifi_2G_key=''" "wifi_5G_ssid='Home 5G'" "wifi_5G_encryption='psk2'" "wifi_5G_key='stock password'" > "$T/etc/be7000-stock-wifi.pending"
first_boot "$T/be"
K=$(get wireless.default_radio0.key)
[ "$(get wireless.default_radio0.ssid)" = OpenWrt-BE7000 ] && [ "$(get wireless.default_radio0.encryption)" = psk2 ] && [ "${#K}" = 16 ] || fail "an open stock network came up on the first boot"
[ "$(get wireless.default_radio1.key)" = 'stock password' ] || fail "the stock network with a password was not taken from the older file"
[ "$(cat "$T/etc/miwrt-wifi-key")" = "$K" ] || fail "the random password of the one band is not kept"
# both bands taken from stock: the default password is nowhere, so nothing is written down
fresh; SERIAL=
pending "wifi_2G_ssid=Home" wifi_2G_encryption=psk2 "wifi_2G_key=stock password" "wifi_5G_ssid=Home" wifi_5G_encryption=psk2 "wifi_5G_key=stock password"
first_boot "$T/be"
both ssid Home && both key 'stock password' || fail "both stock networks were not taken"
[ ! -e "$T/etc/miwrt-wifi-key" ] || fail "a password no network has was written down"
echo "first Wi-Fi password: OK"
