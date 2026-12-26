#!/bin/sh
# What the hub reads from the system log: the alerts for radar and kernel errors, and the record it
# keeps of a Wi-Fi stall. logread is a stand-in that takes a basic expression, as the real one does.
#   UCODE=path UCODE_LIB=dir as in test-vpn-hold.sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
UCODE=${UCODE:-ucode}
UCODE_LIB=${UCODE_LIB:-/usr/lib/ucode}
T=$(mktemp -d "${TMPDIR:-/tmp}/wifilog.XXXXXX")
trap 'rm -rf "$T"' EXIT HUP INT TERM
A="$T/etc/miwrt/alerts.jsonl"; W="$T/etc/miwrt/wifi-stall.log"
fail() { echo "FAIL: $*" >&2; cat "$A" >&2 2>/dev/null; exit 1; }
mkdir -p "$T/lib/miwrt" "$T/etc/miwrt" "$T/tmp/miwrt" "$T/bin"
# the two functions are not exported; the pass around them needs a whole router
sed "s#/etc/#$T/etc/#g; s#'/etc/miwrt'#'$T/etc/miwrt'#; s#'/tmp/miwrt'#'$T/tmp/miwrt'#; s#^function log_alerts(#export &#; s#^function watchdog(#export &#; s#^export function function#export function#; s#^export function \(log_alerts\|watchdog\)(#export function \1(#" "$ROOT/overlay-files/usr/share/ucode/miwrt/hub.uc" |
	awk '/^export function (log_alerts|watchdog)\(/ { f = 1 } f && /^}$/ { print "};"; f = 0; next } { print }' > "$T/lib/miwrt/hub.uc"
echo "export function connect() { return { call: () => ({}), disconnect: () => null, error: () => null }; };" > "$T/lib/ubus.uc"
echo "export function cursor() { return { get: () => null, foreach: () => null, load: () => null }; };" > "$T/lib/uci.uc"
echo "export function sha256(s) { return '' + length(s); }; export function md5(s) { return '' + length(s); };" > "$T/lib/digest.uc"
cat > "$T/bin/logread" <<EOF
#!/bin/sh
[ "\$1" = -e ] && exec grep -- "\$2" "$T/log"
cat "$T/log"
EOF
printf '#!/bin/sh\nprintf "Filesystem 1K-blocks Used Available Use%%%% Mounted on\\n/dev/ubi0_2 20000 1 %%s 1%%%% /overlay\\n" "$(cat %s/free)"\n' "$T" > "$T/bin/df"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/logger"; printf '#!/bin/sh\necho reboot >> %s/calls\n' "$T" > "$T/bin/reboot"; printf '#!/bin/sh\nexit 0\n' > "$T/bin/sleep"
chmod +x "$T/bin"/*; PATH="$T/bin:$PATH"; export PATH
echo "VERSION=9.9.9" > "$T/etc/miwrt-release"; echo 9000 > "$T/free"
run() { "$UCODE" -L "$T/lib/*.uc" -L "$UCODE_LIB/*.so" -e "import * as hub from 'miwrt.hub'; let rt = hub.load('$T/tmp/miwrt/rt.json', {}); $1; hub.save('$T/tmp/miwrt/rt.json', rt);"; }
pass() { run "hub.log_alerts(rt, {})"; }
said() { [ -e "$A" ] || { echo 0; return; }; grep -c "$1" "$A" || true; }
want() { [ "$(said "$1")" = "$2" ] || fail "$3 ('$1' $(said "$1") times instead of $2)"; }
D="Thu Jan  1 10:00"
fresh() { rm -f "$A" "$W" "$W.1" "$T/tmp/miwrt/rt.json"; echo "$D:00 1970 daemon.info hostapd: phy0-ap0: start" > "$T/log"; echo "$D:00 1970 daemon.info hostapd: phy0-ap0: radar detected long ago" >> "$T/log"; pass; }
flush() { echo "$D:$1 1970 kern.warn kernel: [  12.3] ath12k_wifi7_pci 0002:01:00.0: failed to flush transmit queue, data pkts pending 13" >> "$T/log"; }
noack() { echo "$D:$1 1970 daemon.notice hostapd: phy1-ap0: STA 02:00:00:00:00:0$2 IEEE 802.11: did not acknowledge ${3:-authentication} response" >> "$T/log"; }

fresh; want radar 0 "a line from before the start is reported"
echo "$D:01 1970 daemon.notice hostapd: phy1-ap0: DFS-RADAR-DETECTED freq=5500" >> "$T/log"; pass; want 'Radar detected' 1 "radar is not reported"
echo "$D:02 1970 kern.err kernel: [ 1.0] Internal error: Oops: 96000004" >> "$T/log"; pass; want 'kernel error' 1 "a kernel error is not reported"
echo "$D:03 1970 daemon.info dnsmasq-dhcp: DHCPACK 192.0.2.9 Out of memory" >> "$T/log"; pass; want 'kernel error' 1 "a device's name counts as a kernel error"
i=0; while [ $i -lt 30 ]; do noack 04 1; i=$((i + 1)); done; pass; want 'keeps failing to join' 1 "a device that cannot join is not reported"
[ ! -e "$W" ] || fail "one device with a weak signal counts as a stall"

fresh; echo "$D:01 1970 daemon.info dnsmasq: secret-name.example" >> "$T/log"; flush 02; pass
want 'stopped for a moment' 1 "a stall is not reported"; [ -s "$W" ] || fail "no record of the stall"
grep -q 'failed to flush' "$W" && grep -q '9.9.9' "$W" && grep -q 'could not send' "$W" || fail "the record is not complete"
! grep -q secret-name "$W" || fail "the record holds more than Wi-Fi and kernel lines"
[ "$(ls -l "$W" | cut -c1-10)" = "-rw-------" ] || fail "others can read the record: $(ls -l "$W")"
flush 03; pass; [ ! -e "$W.1" ] || fail "a second record within six hours"
run "rt.wifi_log_ts = 1"; flush 04; pass; [ -e "$W.1" ] || fail "the older record is not kept"

fresh; i=0; while [ $i -lt 6 ]; do noack 01 1; noack 01 2 association; i=$((i + 1)); done; pass; [ -s "$W" ] || fail "a burst of lost answers is not taken for a stall"
fresh; flush 01; echo "$D:01 1970 daemon.notice hostapd: phy1-ap0: AP-DISABLED" >> "$T/log"; pass; [ ! -e "$W" ] || fail "a network that was switched off counts as a stall"
fresh; echo 900 > "$T/free"; flush 01; pass; [ ! -e "$W" ] || fail "writes although the storage is nearly full"; want 'stopped for a moment' 0 "names a record that is not there"
echo 9000 > "$T/free"
fresh; i=0; while [ $i -lt 2000 ]; do echo "$D:05 1970 daemon.debug hostapd: phy1-ap0: a long line that repeats itself again and again, and again, and again, and again, and again, and again, and again, and again, and again $i"; i=$((i + 1)); done >> "$T/log"; flush 06; pass
[ "$(wc -c < "$W")" -le 49400 ] || fail "the record is too large: $(wc -c < "$W")"; grep -q 'failed to flush' "$W" || fail "the end of the log is missing"

# the restart after a core that does not come back: recorded, and not held up by a record that fails
wd() { run "for (let i = 0; i < 4; i++) hub.watchdog({ ts: 1000000, info: { uptime: 5000 }, rproc: { 'q6v5': i ? 'crashed' : 'running' } }, rt)"; }
fresh; rm -f "$T/calls"; wd; "$(command -v env)" sh -c 'i=0; while [ ! -s "$1/calls" ] && [ $i -lt 2000 ]; do i=$((i + 1)); done' x "$T"
grep -q reboot "$T/calls" || fail "no restart"; grep -q 'did not come back' "$W" || fail "no record of the crash"
fresh; rm -f "$T/calls" "$T/etc/miwrt/watchdog.json"; mv "$T/bin/logread" "$T/bin/lr"; printf '#!/bin/sh\nexit 1\n' > "$T/bin/logread"; chmod +x "$T/bin/logread"; wd
"$(command -v env)" sh -c 'i=0; while [ ! -s "$1/calls" ] && [ $i -lt 2000 ]; do i=$((i + 1)); done' x "$T"; grep -q reboot "$T/calls" || fail "no restart without the log"
mv "$T/bin/lr" "$T/bin/logread"

# every use of logread in the project: a bar without its backslash finds nothing
! grep -rnE "logread -e '[^']*[^\\\\]\\|" "$ROOT/overlay-files" "$ROOT/overlay-ac2100" 2>/dev/null | grep -v "^Binary" || fail "logread takes a basic expression: write \\| for \"or\""
echo "wifi log: OK"
