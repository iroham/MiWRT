#!/bin/sh
# Wi-Fi off on a schedule while the 5 GHz mode of the BE7000 changes: at the end of the time every
# network the schedule switched off has to be on air again, and nothing the MLO mode has parked.
# Runs extras.uc on a made-up configuration.   UCODE=path UCODE_LIB=dir as in test-vpn-hold.sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
UCODE=${UCODE:-ucode}
UCODE_LIB=${UCODE_LIB:-/usr/lib/ucode}
T=$(mktemp -d "${TMPDIR:-/tmp}/wifi-schedule.XXXXXX")
trap 'rm -rf "$T"' EXIT HUP INT TERM
mkdir -p "$T/lib/miwrt" "$T/etc/miwrt" "$T/tmp/miwrt" "$T/bin"
for f in extras hub; do
	sed "s#/etc/miwrt#$T/etc/miwrt#g; s#/tmp/miwrt#$T/tmp/miwrt#g; s#/etc/config/wireless#$T/none#g" "$ROOT/overlay-files/usr/share/ucode/miwrt/$f.uc" > "$T/lib/miwrt/$f.uc"
done
# is the time of the schedule now? A file says so
sed -i 's/^export function schedule_active(.*$/&\n\treturn !!stat(RUN + "\/now");/' "$T/lib/miwrt/hub.uc"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/wifi"; chmod +x "$T/bin/wifi"; PATH="$T/bin:$PATH"; export PATH
cat > "$T/lib/ubus.uc" <<'U'
export function connect() { return { call: () => ({}), disconnect: () => null, error: () => null }; };
U
cat > "$T/lib/digest.uc" <<'U'
export function sha256(s) { return sprintf('%064x', length(s)); };
export function md5(s) { return sprintf('%032x', length(s)); };
U
# uci on one JSON file
cat > "$T/lib/uci.uc" <<U
import { readfile, writefile } from 'fs';
export function cursor() {
	let d = json(readfile('$T/wireless.json'));
	return {
		get: (f, s, o) => f != 'wireless' ? null : (o ? d[s]?.[o] : d[s]?.['.type']),
		set: (f, s, o, v) => { if (f == 'wireless') d[s][o] = v; },
		'delete': (f, s, o) => { if (f == 'wireless') delete d[s][o]; },
		foreach: (f, t, cb) => { if (f == 'wireless') for (let n, s in d) if (s['.type'] == t) cb({ ...s, '.name': n }); },
		commit: (f) => { if (f == 'wireless') writefile('$T/wireless.json', sprintf('%J', d)); },
		save: () => null, load: () => null, unload: () => null, revert: () => null, get_all: () => null
	};
};
U
cat > "$T/run.uc" <<U
'use strict';
import { readfile, writefile, unlink } from 'fs';
import * as x from 'miwrt.extras';
const W = '$T/wireless.json', S = '$T/etc/miwrt/settings.json', NOW = '$T/tmp/miwrt/now';
let radio = b => ({ '.type': 'wifi-device', band: b }), ap = (dev, more) => ({ '.type': 'wifi-iface', mode: 'ap', network: 'lan', ssid: 'N', encryption: 'sae', device: dev, ...(more ?? {}) });
let rd = { r1: radio('5g'), r1_low: radio('5g') };
let split = m => ({ ...rd, X: ap('r1', m), X_low: ap('r1_low', m) });
let parked = { disabled: '1', be7000_mlo_off: '1' };
let mlo = m => ({ ...rd, X: ap('r1', parked), X_low: ap('r1_low', parked), X_mlo: ap([ 'r1_low', 'r1' ], { mlo: '1', be7000_mlo: '1', ...(m ?? {}) }) });
let put = d => writefile(W, sprintf('%J', d)), off = () => { let d = json(readfile(W)), o = []; for (let n, s in d) if (s.disabled == '1' && s.be7000_mlo_off != '1') push(o, n); return join(' ', o); };
let on_air_parked = () => { let d = json(readfile(W)); for (let n, s in d) if (s.be7000_mlo_off == '1' && s.disabled != '1') return true; return false; };
let eq = (a, b, what) => { if (a != b) { print('FAIL: ', what, ": '", a, "', expected '", b, "'\n"); exit(1); } };
let time = on => on ? writefile(NOW, '') : unlink(NOW);
let plan = o => { time(false); writefile(S, sprintf('%J', { wifi_schedule: o })); unlink('$T/etc/miwrt/wifi-off.json'); };
let sc = { enabled: true, from: '23:00', to: '06:00', days: [ 1 ] };

// no mode change
plan({ X: sc }); put(split()); time(true); x.wifi_schedule_tick(); eq(off(), 'X', 'split, start');
time(false); x.wifi_schedule_tick(); eq(off(), '', 'split, end');
// a network the user has switched off stays off
plan({ X: sc }); put(split({ disabled: '1' })); time(true); x.wifi_schedule_tick(); time(false); x.wifi_schedule_tick(); eq(off(), 'X X_low', 'switched off by hand');
// MLO: the schedule made before works on the MLO network, and nothing parked comes on air
plan({ X: sc }); put(mlo()); time(true); x.wifi_schedule_tick(); eq(off(), 'X_mlo', 'MLO, start');
x.wifi_schedule_tick(); time(false); x.wifi_schedule_tick(); eq(off(), '', 'MLO, end'); eq(on_air_parked(), false, 'MLO, end: parked');
// MLO given up while the time runs (what mlo_keep_edits leaves), also for a schedule kept under X_mlo
for (let k in [ 'X', 'X_mlo' ]) {
	plan({ [k]: sc }); put(mlo()); time(true); x.wifi_schedule_tick(); eq(off(), 'X_mlo', 'MLO, start ' + k);
	put(split({ disabled: '1', be7000_off_with: 'X_mlo' })); x.wifi_schedule_tick(); eq(off(), 'X X_low', 'MLO given up, still the time ' + k);
	time(false); x.wifi_schedule_tick(); eq(off(), '', 'MLO given up, end ' + k);
}
// set in the app for the MLO network: kept for both networks it was made from, shown, and taken away again
plan({}); put(mlo()); eq(x.wifi_update('X_mlo', { schedule: sc }), null, 'set');
eq(join(' ', sort(keys(json(readfile(S)).wifi_schedule))), 'X X_low', 'kept under');
let l = x.wifi_list().networks; eq(length(l), 1, 'the parked networks are not listed'); eq(l[0].schedule?.from, '23:00', 'shown'); eq(l[0].band, '5 GHz', 'band');
x.wifi_update('X_mlo', { schedule: { enabled: false } }); eq(length(json(readfile(S)).wifi_schedule), 0, 'taken away');
print('Wi-Fi schedule: OK\n');
U
"$UCODE" -L "$T/lib/*.uc" -L "$UCODE_LIB/*.so" "$T/run.uc"
