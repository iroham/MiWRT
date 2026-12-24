#!/bin/sh
# What be7000-5g-split does to /etc/config/wireless when 5 GHz goes from one radio to two, to MLO
# and back: nothing the user changed on the way may get lost. Runs the script's own functions on a
# made-up configuration in a temporary directory; needs OpenWrt's uci.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
UCI=$(command -v uci) || { echo "uci is not installed" >&2; exit 2; }
T=$(mktemp -d "${TMPDIR:-/tmp}/5g-modes.XXXXXX")
trap 'rm -rf "$T"' EXIT HUP INT TERM
n=0
fail() { echo "FAIL: $*" >&2; cat "$T/wireless" >&2; exit 1; }
pass() { n=$((n + 1)); echo "ok $n: $*"; }
uci() { "$UCI" -c "$T" -t "$T/state" "$@"; }

# the functions without the command line at the end
sed '/^case "\$1" in$/,$d' "$ROOT/overlay-files/usr/sbin/be7000-5g-split" |
	sed "s#/etc/config/#$T/#g; s#/etc/init.d/led#true#" > "$T/lib.sh"
. "$T/lib.sh"
set +eu

is() { # section.option value what
	local v; v="$(uci -q get wireless.$1)"
	[ "$v" = "$2" ] || fail "$3: wireless.$1 is '$v', expected '$2'"
}
gone() { uci -q get wireless.$1 >/dev/null && fail "$2: wireless.$1 is still there"; return 0; }

fresh() {
	rm -rf "$T/state" "$T/be7000"; mkdir "$T/state"; touch "$T/system"
	cat > "$T/wireless" <<'W'
config wifi-device 'radio0'
	option type 'mac80211'
	option band '2g'
	option path 'platform/soc/wifi'

config wifi-device 'radio1'
	option type 'mac80211'
	option band '5g'
	option path 'platform/soc/pci0002:00/0002:00:00.0/0002:01:00.0'
	option channel '44'
	option htmode 'EHT160'
	option country 'GB'

config wifi-iface 'default_radio0'
	option device 'radio0'
	option mode 'ap'
	option ssid 'Test'
	option key 'first password'
	option encryption 'sae-mixed'

config wifi-iface 'default_radio1'
	option device 'radio1'
	option mode 'ap'
	option network 'lan'
	option ssid 'Test'
	option key 'first password'
	option encryption 'sae-mixed'
	list maclist '02:00:00:00:00:01'
	list maclist '02:00:00:00:00:02'
W
}
O=default_radio1

fresh; cp "$T/wireless" "$T/before"
config_on; config_mlo_on; config_mlo_off; config_off
"$UCI" -c "$T" show wireless | sort > "$T/a"; mv "$T/wireless" "$T/w"; cp "$T/before" "$T/wireless"
"$UCI" -c "$T" show wireless | sort > "$T/b"; diff "$T/b" "$T/a" || fail "a round trip without changes leaves something behind"
pass "one radio, two, MLO and back: the configuration is the same"

fresh; uci set wireless.$O.key="it's a \\ back\\slash"; uci commit wireless; config_on
is ${O}_low.key "it's a \\ back\\slash" "password with quotes and backslashes on the lower radio"
is ${O}_low.maclist "02:00:00:00:00:01 02:00:00:00:00:02" "address list on the lower radio"
pass "the lower radio's copy has the address list and the exact password"

fresh; config_on; config_mlo_on
is ${O}_mlo.device "radio1_low radio1" "MLO"; is ${O}_mlo.encryption sae-compat "MLO"
is ${O}_mlo.wpa_group_rekey 0 "MLO"; is $O.disabled 1 "MLO"; is ${O}_low.disabled 1 "MLO"
uci -q delete wireless.${O}_mlo.wpa_group_rekey; uci commit wireless; config_mlo_on
is ${O}_mlo.wpa_group_rekey 0 "an MLO network of an older version"
pass "MLO networks have no group key renewal, old ones neither"

uci set wireless.${O}_mlo.key="it's a \"new\" \$password"; uci set wireless.${O}_mlo.ssid='New name'
uci set wireless.${O}_mlo.hidden=1; uci commit wireless
config_mlo_off
for i in $O ${O}_low; do
	is $i.key "it's a \"new\" \$password" "password changed in MLO"; is $i.ssid 'New name' "name changed in MLO"
	is $i.hidden 1 "hidden in MLO"; is $i.encryption sae-mixed "encryption"; is $i.disabled "" "switched on again"
	is $i.maclist "02:00:00:00:00:01 02:00:00:00:00:02" "address list"
done
gone ${O}_mlo "MLO off"
config_off; is $O.key "it's a \"new\" \$password" "password after going back to one radio"
gone ${O}_low "one radio"; gone radio1_low "one radio"
pass "a password, a name and hidden changed in MLO stay"

fresh; config_on
uci set wireless.${O}_low.ssid='Low'; uci set wireless.$O.hidden=1; uci commit wireless
config_mlo_on; is ${O}_mlo.ssid Test "MLO"
uci set wireless.${O}_mlo.ssid='Both'; uci set wireless.${O}_mlo.key='second password'; uci -q delete wireless.${O}_mlo.hidden
uci -q delete wireless.${O}_mlo.maclist; uci add_list wireless.${O}_mlo.maclist=02:00:00:00:00:03; uci add_list wireless.${O}_mlo.maclist=02:00:00:00:00:04; uci commit wireless
config_mlo_off
is $O.ssid Both "name"; is ${O}_low.ssid Low "the lower radio's own name"
is $O.key 'second password' "password"; is ${O}_low.key 'second password' "password on the lower radio"
is $O.hidden "" "an option taken away in MLO"; is $O.maclist "02:00:00:00:00:03 02:00:00:00:00:04" "address list"
grep -q "list maclist '02:00:00:00:00:04'" "$T/wireless" || fail "the address list is no list any more"
pass "the lower radio's own name stays, everything else follows"

fresh; config_on; config_mlo_on; uci set wireless.${O}_mlo.disabled=1; uci commit wireless
config_mlo_off; is $O.disabled 1 "switched off in MLO"; is ${O}_low.disabled 1 "switched off in MLO"
is $O.be7000_mlo_off "" "marker"
is $O.be7000_off_with ${O}_mlo "note for the schedule"; is ${O}_low.be7000_off_with ${O}_mlo "note for the schedule"
pass "a network switched off in MLO stays off"

# the router starts while the MLO network is off, by hand or by the app's schedule
fresh; config_on; config_mlo_on; uci set wireless.${O}_mlo.disabled=1; uci commit wireless
real_wait=$(sed -n '/^mlo_wait()/,/^}/p' "$ROOT/overlay-files/usr/sbin/be7000-5g-split")
mlo_wait() { echo wait >> "$T/waits"; return 1; }; wifi() { echo wifi >> "$T/waits"; }; logger() { :; }
mlo_watch || fail "an MLO network that is off counts as one that failed"
[ ! -e "$T/waits" ] || fail "waited for, or restarted, an MLO network that is off"
is ${O}_mlo.mlo 1 "the MLO network"; is $O.be7000_mlo_off 1 "marker"
# and it is switched off while the wait is on
uci -q delete wireless.${O}_mlo.disabled; uci commit wireless
eval "$real_wait"; mlo_up() { return 1; }; naps=0
sleep() { naps=$((naps + 1)); [ $naps != 3 ] || { uci set wireless.${O}_mlo.disabled=1; uci commit wireless; }; }
mlo_watch || fail "switched off during the wait counts as failed"
[ $naps = 3 ] && [ ! -e "$T/waits" ] || fail "goes on waiting for a network that was switched off"
is ${O}_mlo.mlo 1 "the MLO network, switched off during the wait"
# the same while it tries the lower radio at 80 MHz: that says nothing about 160 MHz
uci -q delete wireless.${O}_mlo.disabled; uci set wireless.radio1_low.htmode=EHT160; uci commit wireless
mlo_wait() { [ $1 != 60 ] || { uci set wireless.${O}_mlo.disabled=1; uci commit wireless; return 0; }; return 1; }
mlo_watch 2>/dev/null || fail "switched off at 80 MHz counts as failed"
is radio1_low.htmode EHT160 "the lower radio after it was switched off at 80 MHz"
uci -q get wireless.radio1_low.be7000_htmode && fail "the note of the narrowed radio stays"
# 80 MHz helps: it stays, with the note
uci -q delete wireless.${O}_mlo.disabled; uci commit wireless
mlo_wait() { [ $1 = 60 ]; }
mlo_watch 2>/dev/null || fail "80 MHz works and counts as failed"
is radio1_low.htmode EHT80 "the lower radio, 80 MHz works"; is radio1_low.be7000_htmode EHT160 "the note of its width"
low_width_back radio1_low; uci commit wireless
unset -f sleep; mlo_wait() { echo wait >> "$T/waits"; return 1; }
uci -q delete wireless.${O}_mlo.disabled; uci commit wireless
mlo_watch 2>/dev/null && fail "a failed MLO counts as working"
gone ${O}_mlo "failed MLO"; is $O.disabled "" "failed MLO: the plain networks are on again"
pass "an MLO network that is off is left alone, one that fails gives way"

fresh; config_on
uci set wireless.radio1_low.channel=52; uci set wireless.radio1_low.htmode=EHT80; uci set wireless.radio1_low.txpower=20
uci set wireless.guest5=wifi-iface; uci set wireless.guest5.device=radio1_low; uci set wireless.guest5.mode=ap; uci set wireless.guest5.ssid=Guest
uci set wireless.default_radio1_x=wifi-iface; uci set wireless.default_radio1_x.device=radio1_low; uci set wireless.default_radio1_x.disabled=1
uci commit wireless; config_off
is guest5.device radio1 "a network added on the lower radio"; gone default_radio1_x "wifi-detect's network"
is radio1.channel 44 "channel of the one radio"
config_on
is radio1_low.channel 52 "lower radio"; is radio1_low.htmode EHT80 "lower radio"; is radio1_low.txpower 20 "lower radio"
config_off; uci set be7000.wifi.low_channel=149; uci commit be7000; config_on
is radio1_low.channel 36 "a channel the lower radio does not have"
pass "the lower radio's channel, width and power, and a network added on it, stay"

echo "5 GHz modes: $n checks passed"
