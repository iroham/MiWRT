#!/bin/sh
# be7000-stock-import: the settings of stock are text somebody else wrote. Nothing in them is ever run,
# a value with a line break stops the import, the first boot takes a Wi-Fi network only with a WPA
# password, and the import by itself happens once for the stock settings, not again after a factory
# reset. The stock container is a directory of uci files here; needs OpenWrt's uci.
set -eu
TOP=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
command -v uci >/dev/null || { echo "uci is not installed" >&2; exit 2; }
T=$(mktemp -d "${TMPDIR:-/tmp}/stockimport.XXXXXX")
trap 'rm -rf "$T"' EXIT HUP INT TERM
fail() { echo "FAIL: $*" >&2; exit 1; }
SRC="$TOP/overlay-files/usr/sbin/be7000-stock-import"

# the program without its last part, which runs the command, and with its files below $T
sed -e '/^# the files made here hold passwords$/,$d' -e "s#/etc/\.be7000#$T/etc/.be7000#g" -e "s#/etc/be7000-#$T/etc/be7000-#g" \
	-e "s#/tmp/be7000-#$T/tmp/be7000-#g" "$SRC" > "$T/import"
grep -q "^STAMP=$T/etc/.be7000_stock_imported" "$T/import" && grep -q "^WORK=$T/tmp/be7000-stock" "$T/import" ||
	fail "test setup: the files of the program were not moved"
! grep -q '^case "\$1" in' "$T/import" || fail "test setup: the command part is still there"
mkdir -p "$T/etc" "$T/tmp/be7000-stock" "$T/cfg" "$T/stock" "$T/vol/sec_cfg" "$T/uci-save"
cd "$T"
REAL_UCI=$(command -v uci)
# the router's own settings are $T/cfg; a call that names a directory (the stock ones) keeps it
uci() {
	# pending changes in a place of their own, not the one every uci shares
	case " $* " in *" -c "*) "$REAL_UCI" -t "$T/uci-save" "$@" ;; *) "$REAL_UCI" -t "$T/uci-save" -c "$T/cfg" "$@" ;; esac
}
logger() { shift 2; echo "$*" >> "$T/syslog"; }
sysupgrade() { : > "$T/backup-made"; }
sleep() { :; }
. "$T/import"
open_stock() { C="$T/stock"; }
cleanup() { :; }
stock_root() { ROOT_SEEN=1; ROOT="$T/vol"; VOLMNT=; [ -e "$T/vol/sec_cfg/data.vol" ]; }

router_fresh() {
	rm -rf "${T:?}/cfg" "${T:?}/etc"; mkdir -p "$T/cfg" "$T/etc"; : > "$T/syslog"; rm -f "$T/backup-made" "$T/tmp/be7000-overlay-switch"
	cat > "$T/cfg/network" <<'W'
config interface 'lan'
	option proto 'static'
	option ipaddr '192.168.1.1'
	option netmask '255.255.255.0'

config interface 'wan'
	option proto 'dhcp'
W
	cat > "$T/cfg/wireless" <<'W'
config wifi-device 'radio0'
	option band '2g'

config wifi-device 'radio1'
	option band '5g'

config wifi-iface 'default_radio0'
	option device 'radio0'
	option mode 'ap'
	option ssid 'OpenWrt-BE7000'
	option encryption 'psk2'
	option key 'DEFAULTKEY2G'

config wifi-iface 'default_radio1'
	option device 'radio1'
	option mode 'ap'
	option ssid 'OpenWrt-BE7000'
	option encryption 'psk2'
	option key 'DEFAULTKEY5G'
W
}
# $1 2G encryption, $2 2G key, $3 5G encryption, $4 5G key
stock() {
	rm -rf "${T:?}/stock"; mkdir -p "$T/stock"
	cat > "$T/stock/misc" <<'W'
config misc 'wireless'
	option ifname_2G 'wl1'
	option ifname_5G 'wl0'
W
	printf "config xiaoqiang 'common'\n\toption NETMODE 'router'\n" > "$T/stock/xiaoqiang"
	cat > "$T/stock/network" <<'W'
config interface 'lan'
	option ipaddr '192.168.31.1'
	option netmask '255.255.255.0'

config interface 'wan'
	option proto 'pppoe'
	option username 'login@isp'
	option password 'pppoe-pw'
W
	: > "$T/stock/wireless"
	"$REAL_UCI" -t "$T/uci-save" -c "$T/stock" -q batch <<W
set wireless.a=wifi-iface
set wireless.a.ifname='wl1'
set wireless.a.ssid='Home 2G'
set wireless.a.encryption='$1'
set wireless.a.key='$2'
set wireless.b=wifi-iface
set wireless.b.ifname='wl0'
set wireless.b.ssid='Home 5G'
set wireless.b.encryption='$3'
set wireless.b.key='$4'
commit wireless
W
}
get() { "$REAL_UCI" -t "$T/uci-save" -c "$T/cfg" -q get "$1" || true; }

# --- a value is copied, never run ---
router_fresh; stock psk2 goodpassword psk2 goodpassword
"$REAL_UCI" -t "$T/uci-save" -c "$T/stock" set wireless.a.ssid="\$(touch $T/RAN1)\`touch $T/RAN2\`'; touch $T/RAN3; '"
"$REAL_UCI" -t "$T/uci-save" -c "$T/stock" set network.wan.password="x'; touch $T/RAN4; echo '"
"$REAL_UCI" -t "$T/uci-save" -c "$T/stock" set network.wan.username='a b*c'
"$REAL_UCI" -t "$T/uci-save" -c "$T/stock" commit
(cmd_apply manual) > "$T/out" 2>&1 || fail "import of odd but plain values failed: $(cat "$T/out")"
ls "$T"/RAN* >/dev/null 2>&1 && fail "text from the stock settings was run: $(ls "$T"/RAN*)"
[ "$(get wireless.default_radio0.ssid)" = "\$(touch $T/RAN1)\`touch $T/RAN2\`'; touch $T/RAN3; '" ] || fail "the name was not copied as it is: $(get wireless.default_radio0.ssid)"
[ "$(get network.wan.password)" = "x'; touch $T/RAN4; echo '" ] || fail "the password was not copied as it is"
[ "$(get network.wan.username)" = 'a b*c' ] && [ "$(get network.wan.proto)" = pppoe ] || fail "the WAN login was not taken"
[ "$(get network.lan.ipaddr)" = 192.168.31.1 ] || fail "the LAN address was not taken"
[ "$(get wireless.default_radio1.key)" = goodpassword ] || fail "the 5 GHz password was not taken"
[ -e "$T/backup-made" ] || fail "no backup before the import"

# a line break in any value: nothing is taken, nothing runs (the old code ran the second line)
for opt in wireless.a.ssid wireless.b.key network.wan.username network.wan.password network.lan.ipaddr xiaoqiang.common.NETMODE; do
	router_fresh; stock psk2 goodpassword psk2 goodpassword
	"$REAL_UCI" -t "$T/uci-save" -c "$T/stock" set "$opt=Home
touch $T/PWNED #"
	"$REAL_UCI" -t "$T/uci-save" -c "$T/stock" commit
	cp "$T/cfg/network" "$T/net.before"; cp "$T/cfg/wireless" "$T/wifi.before"
	if (cmd_apply manual) > "$T/out" 2>&1; then fail "$opt with a line break: the import went through"; fi
	[ ! -e "$T/PWNED" ] || fail "$opt with a line break: its second line was run"
	grep -q "control character in $opt" "$T/out" || fail "$opt with a line break: the reason is not said: $(cat "$T/out")"
	cmp -s "$T/cfg/network" "$T/net.before" && cmp -s "$T/cfg/wireless" "$T/wifi.before" || fail "$opt with a line break: settings were changed"
	[ ! -e "$T/etc/.be7000_stock_imported" ] || fail "$opt with a line break: marked as imported"
	if (cmd_preview) > "$T/out" 2>&1; then fail "$opt with a line break: the preview went through"; fi
	if (cmd_apply auto) >/dev/null 2>&1; then fail "$opt with a line break: the first boot took it"; fi
	[ ! -e "$T/PWNED" ] && [ ! -e "$T/etc/be7000-stock-wifi.pending" ] || fail "$opt with a line break: the first boot ran or kept it"
done
# a tab is a control character too
router_fresh; stock psk2 goodpassword psk2 goodpassword
"$REAL_UCI" -t "$T/uci-save" -c "$T/stock" set wireless.a.key="good$(printf '\t')password"; "$REAL_UCI" -t "$T/uci-save" -c "$T/stock" commit
if (cmd_apply manual) >/dev/null 2>&1; then fail "a password with a tab was taken"; fi
# names in other alphabets are plain text
router_fresh; stock psk2 goodpassword psk2 goodpassword
"$REAL_UCI" -t "$T/uci-save" -c "$T/stock" set wireless.a.ssid='Дом 家'; "$REAL_UCI" -t "$T/uci-save" -c "$T/stock" commit
(cmd_apply manual) >/dev/null 2>&1 || fail "a name that is not ASCII stopped the import"
[ "$(get wireless.default_radio0.ssid)" = 'Дом 家' ] || fail "a name that is not ASCII was changed"
# the preview hides the secrets and is one JSON object
(cmd_preview) > "$T/out" 2>&1 || fail "preview failed"
grep -q '"wifi_2G_key":"set"' "$T/out" && grep -q '"wan_password":"set"' "$T/out" || fail "preview: $(cat "$T/out")"
if grep -q 'goodpassword\|pppoe-pw' "$T/out"; then fail "the preview shows a password"; fi
if grep -q 'bad' "$T/out"; then fail "the preview speaks of a bad value"; fi

# --- the first boot takes a band only with WPA and a password WPA takes ---
auto_case() {
	router_fresh; stock "$1" "$2" "$3" "$4"
	(cmd_apply auto) > "$T/out" 2>&1 || fail "first boot import failed ($*): $(cat "$T/out")"
	if [ -s "$T/etc/be7000-stock-wifi.pending" ]; then (cmd_wifi_pending) >> "$T/out" 2>&1 || fail "pending Wi-Fi not applied: $(cat "$T/out")"; fi
}
default2() { [ "$(get wireless.default_radio0.ssid)" = OpenWrt-BE7000 ] && [ "$(get wireless.default_radio0.encryption)" = psk2 ] && [ "$(get wireless.default_radio0.key)" = DEFAULTKEY2G ]; }
default5() { [ "$(get wireless.default_radio1.ssid)" = OpenWrt-BE7000 ] && [ "$(get wireless.default_radio1.encryption)" = psk2 ] && [ "$(get wireless.default_radio1.key)" = DEFAULTKEY5G ]; }
taken2() { [ "$(get wireless.default_radio0.ssid)" = 'Home 2G' ] && [ "$(get wireless.default_radio0.key)" = "$1" ] && [ "$(get wireless.default_radio0.encryption)" = "$2" ]; }
taken5() { [ "$(get wireless.default_radio1.ssid)" = 'Home 5G' ] && [ "$(get wireless.default_radio1.key)" = "$1" ] && [ "$(get wireless.default_radio1.encryption)" = "$2" ]; }
HEX64=0123456789abcdef0123456789ABCDEF0123456789abcdef0123456789abcdef

auto_case none '' psk2 goodpassword
default2 || fail "an open 2.4 GHz network of stock replaced the default one: $(get wireless.default_radio0.ssid) $(get wireless.default_radio0.encryption)"
taken5 goodpassword psk2 || fail "the 5 GHz network with a password was not taken beside an open 2.4 GHz one"
grep -q "2G network of stock has no WPA password" "$T/syslog" || fail "the band that was passed over is not in the log"
grep -q '^wifi_2g=$' "$T/etc/.be7000_stock_imported" && grep -q '^wifi_5g=yes$' "$T/etc/.be7000_stock_imported" || fail "the note of the import: $(cat "$T/etc/.be7000_stock_imported")"
[ "$(get network.wan.proto)" = pppoe ] || fail "the WAN login was not taken on the first boot"
auto_case psk2 goodpassword none ''
taken2 goodpassword psk2 || fail "2.4 GHz with a password not taken"; default5 || fail "an open 5 GHz network was taken"
auto_case none '' '' ''
default2 && default5 || fail "two open networks: the default ones were replaced"
[ ! -e "$T/etc/be7000-stock-wifi.pending" ] || fail "two open networks: something waits for be7000-wifi-defaults"
auto_case psk2 short77 mixed-psk 12345678
default2 || fail "a password of 7 characters was taken"; taken5 12345678 psk-mixed || fail "a password of 8 characters was not taken"
auto_case psk2 "$HEX64" psk2 "${HEX64%f}g"
taken2 "$HEX64" psk2 || fail "64 hex digits were not taken"; default5 || fail "64 characters that are not hex were taken"
auto_case psk2 "$(printf '%063d' 7)" sae "$(printf '%065d' 7)"
taken2 "$(printf '%063d' 7)" psk2 || fail "63 characters were not taken"; default5 || fail "65 characters were taken"
auto_case wep-open abcde none ''
default2 || fail "a WEP network with a short key was taken"
# by hand, with someone looking at it, an open network is still taken as it is
router_fresh; stock none '' psk2 goodpassword
(cmd_apply manual) >/dev/null 2>&1 || fail "import by hand failed"
[ "$(get wireless.default_radio0.encryption)" = none ] && [ "$(get wireless.default_radio0.ssid)" = 'Home 2G' ] || fail "import by hand no longer takes an open network"

# --- a file an older version left for be7000-wifi-defaults: quoted for the shell, and it was run ---
router_fresh
cat > "$T/etc/be7000-stock-wifi.pending" <<W
wifi_2G_ssid='It'\\''s home'
wifi_; touch $T/PWNED
wifi_2G_encryption='psk2'
wifi_2G_hidden=''
wifi_2G_key='pass'\\''word\$(touch $T/PWNED)'
wifi_5G_ssid='Open'
wifi_5G_encryption='none'
wifi_5G_hidden='1'
wifi_5G_key=''
W
(cmd_wifi_pending) > "$T/out" 2>&1 || fail "older pending file not applied: $(cat "$T/out")"
[ ! -e "$T/PWNED" ] || fail "a line of the older pending file was run"
[ "$(get wireless.default_radio0.ssid)" = "It's home" ] || fail "older pending file, name: $(get wireless.default_radio0.ssid)"
[ "$(get wireless.default_radio0.key)" = "pass'word\$(touch $T/PWNED)" ] || fail "older pending file, password: $(get wireless.default_radio0.key)"
default5 || fail "the open network of an older pending file was taken"
[ ! -e "$T/etc/be7000-stock-wifi.pending" ] || fail "the pending file stayed"
if grep -n '^[[:space:]]*\. \$\|^[[:space:]]*eval \|[;&|] *eval \|^[[:space:]]*source ' "$SRC"; then fail "the program still runs a file of values or evaluates one"; fi

# --- by itself once for the stock settings: not again after a factory reset ---
cmd_apply() { echo "apply $1" >> "$T/applied"; : > "$T/etc/.be7000_stock_imported"; }
applied() { if [ -e "$T/applied" ]; then wc -l < "$T/applied" | tr -d ' '; else echo 0; fi; }
# what a reset leaves of upper/: nothing of /etc
factory_reset() { router_fresh; }
new_volume() { rm -rf "${T:?}/vol" "${T:?}/applied"; mkdir -p "$T/vol/sec_cfg"; echo container > "$T/vol/sec_cfg/data.vol"; }

# the installer's first boot: bigoverlay is about to leave this /overlay, nothing is taken or marked
new_volume; router_fresh; : > "$T/tmp/be7000-overlay-switch"
cmd_auto
[ "$(applied)" = 0 ] && [ ! -e "$T/vol/.be7000_stock_auto_done" ] && [ ! -e "$T/etc/.be7000_stock_auto_done" ] || fail "the boot that is being left took the settings or left a mark"
# the boot that follows, on the /overlay that stays: taken, and marked beside the stock settings
router_fresh
cmd_auto
[ "$(applied)" = 1 ] || fail "the installer's first boot did not take the stock settings"
[ -e "$T/vol/.be7000_stock_auto_done" ] || fail "no mark beside the stock settings"
[ "$(cat "$T/vol/sec_cfg/data.vol")" = container ] || fail "the stock container was touched"
cmd_auto; cmd_auto
[ "$(applied)" = 1 ] || fail "taken again on a later boot"
# factory reset: upper/ is empty again, the mark beside the stock settings is not
factory_reset
cmd_auto
[ "$(applied)" = 1 ] || fail "the stock settings were taken again after a factory reset"
cmd_auto
[ "$(applied)" = 1 ] || fail "taken on the second boot after a factory reset"

# a router set up by a version without the mark: its first boot with this one leaves it, takes nothing
for have in .be7000_stock_imported .be7000_stock_auto_done .be7000_secure_defaults; do
	new_volume; router_fresh; : > "$T/etc/$have"
	cmd_auto
	[ "$(applied)" = 0 ] || fail "a router in use ($have) had the stock settings taken after the update"
	[ -e "$T/vol/.be7000_stock_auto_done" ] || fail "a router in use ($have) got no mark beside the stock settings"
	factory_reset
	cmd_auto
	[ "$(applied)" = 0 ] || fail "a router in use ($have): taken after update and factory reset"
done
# the mark could not be written: taken now as before, said in the log, tried again on the next boot
if [ "$(id -u)" != 0 ]; then
	new_volume; router_fresh; chmod 555 "$T/vol"
	cmd_auto
	chmod 755 "$T/vol"
	[ "$(applied)" = 1 ] || fail "without the mark the first boot took nothing"
	grep -q "could not leave the mark" "$T/syslog" || fail "a mark that cannot be written is not mentioned"
	cmd_auto
	[ -e "$T/vol/.be7000_stock_auto_done" ] && [ "$(applied)" = 1 ] || fail "the mark was not written on the next boot"
fi
# no stock settings at all: nothing to do, and no search on every boot
new_volume; rm -rf "${T:?}/vol/sec_cfg"; router_fresh
cmd_auto
[ "$(applied)" = 0 ] || fail "took settings that are not there"
ROOT_SEEN=0; cmd_auto
[ "$ROOT_SEEN" = 0 ] || fail "the stock volume is looked for on every boot"
# WAN already set up by someone: not a fresh router
new_volume; router_fresh; uci set network.wan.proto=static; uci commit network
cmd_auto
[ "$(applied)" = 0 ] || fail "a router with its WAN set up had the stock settings taken"
# bigoverlay says when it leaves
grep -q ': > /tmp/be7000-overlay-switch' "$TOP/overlay-files/etc/init.d/bigoverlay" || fail "bigoverlay does not say that /overlay is being left"
# the mark is not below upper/, which is what a reset empties
grep -q '"\$ROOT/\$VOLMARK"' "$SRC" || fail "the mark is not written beside the stock settings"
echo "stock import: OK"
