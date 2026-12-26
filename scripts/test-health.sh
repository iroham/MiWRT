#!/bin/sh
# The router's reports about itself: an unexpected restart, failing or full flash, heat. Runs
# health_tick of extras.uc on a made-up /sys and /proc.   UCODE=path UCODE_LIB=dir as in test-vpn-hold.sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
UCODE=${UCODE:-ucode}
UCODE_LIB=${UCODE_LIB:-/usr/lib/ucode}
T=$(mktemp -d "${TMPDIR:-/tmp}/health.XXXXXX")
trap 'rm -rf "$T"' EXIT HUP INT TERM
fail() { echo "FAIL: $*" >&2; cat "$A" >&2 2>/dev/null; exit 1; }
A="$T/etc/miwrt/alerts.jsonl"
mkdir -p "$T/lib/miwrt" "$T/etc/miwrt" "$T/etc/rc.d" "$T/tmp/miwrt" "$T/bin" "$T/proc" "$T/sys/class/ubi/ubi0" "$T/sys/class/mtd/mtd7" "$T/sys/class/mtd/mtd1" "$T/sys/class/thermal/thermal_zone0"
for f in extras hub; do
	sed "s#/etc/#$T/etc/#g; s#/tmp/miwrt#$T/tmp/miwrt#g; s#'/sys/#'$T/sys/#g; s#\`/sys/#\`$T/sys/#g; s#'/proc/#'$T/proc/#g" "$ROOT/overlay-files/usr/share/ucode/miwrt/$f.uc" > "$T/lib/miwrt/$f.uc"
done
echo "export function connect() { return { call: () => ({}), disconnect: () => null, error: () => null }; };" > "$T/lib/ubus.uc"
echo "export function cursor() { return { get: () => null, foreach: () => null, load: () => null }; };" > "$T/lib/uci.uc"
cat > "$T/lib/uci.uc" <<'EOF'
export function cursor() { return { get: (c, s, o) => (c == 'fstab' && s == 'extroot') ? { target: '/overlay', enabled: getenv('EXTROOT') }[o] : null, foreach: () => null, load: () => null }; };
EOF
echo "export function sha256(s) { return '' + length(s); }; export function md5(s) { return '' + length(s); };" > "$T/lib/digest.uc"
printf '#!/bin/sh\necho "$*" >> %s/log\n' "$T" > "$T/bin/logger"
printf '#!/bin/sh\nprintf "Filesystem 1K-blocks Used Available Use%%%% Mounted on\\n/dev/ubi0_2 20000 1 %%s 1%%%% /overlay\\n" "$(cat %s/free)"\n' "$T" > "$T/bin/df"
chmod +x "$T/bin/logger" "$T/bin/df"; PATH="$T/bin:$PATH"; export PATH
tick() { echo "$1 0" > "$T/proc/uptime"; "$UCODE" -L "$T/lib/*.uc" -L "$UCODE_LIB/*.so" -e "import { health_tick } from 'miwrt.extras'; health_tick();"; }
said() { [ -e "$A" ] || { echo 0; return; }; grep -c "$1" "$A" || true; }
want() { [ "$(said "$1")" = "$2" ] || fail "$3 ('$1' $(said "$1") times instead of $2)"; }
N=0; mkdir -p "$T/proc/sys/kernel/random"
boot() { rm -rf "$T/tmp/miwrt"/*; rm -f "$A"; N=$((N + 1)); echo "boot-$N" > "$T/proc/sys/kernel/random/boot_id"; }
boot
Z="$T/sys/class/thermal/thermal_zone0" U="$T/sys/class/ubi/ubi0"

echo "BUILD=1" > "$T/etc/miwrt-release"; : > "$T/etc/rc.d/K05miwrt"; echo 9000 > "$T/free"
echo "/dev/ubi0_2 /overlay ubifs rw,noatime 0 0" > "$T/proc/mounts"
echo 0 > "$U/bad_peb_count"; echo 20 > "$U/reserved_for_bad"; echo 7 > "$U/mtd_num"
echo 0 > "$T/sys/class/mtd/mtd7/ecc_failures"; echo 99 > "$T/sys/class/mtd/mtd1/ecc_failures"
echo 48000 > "$Z/temp"; echo passive > "$Z/trip_point_0_type"; echo 90000 > "$Z/trip_point_0_temp"; echo critical > "$Z/trip_point_1_type"; echo 120000 > "$Z/trip_point_1_temp"

tick 60; [ ! -e "$T/etc/.miwrt_running" ] || fail "works before the start is over"
tick 200; [ ! -e "$A" ] || fail "a healthy router reports something"
[ -e "$T/etc/.miwrt_running" ] || fail "no note that the router runs"
tick 520; want unexpectedly 0 "the same run counts as a restart"
rm -f "$T/tmp/miwrt/health.json"; tick 530; want unexpectedly 0 "a pass that was cut short counts as a restart"
boot; tick 200; want unexpectedly 1 "a power cut is not reported"
tick 520; want unexpectedly 1 "a power cut is reported twice"
boot; rm "$T/etc/.miwrt_running"; tick 200; want unexpectedly 0 "an ordered restart is reported"
boot; echo "BUILD=2" > "$T/etc/miwrt-release"; tick 200; want unexpectedly 0 "an update is reported as a crash"
grep -q 'BUILD=2' "$T/etc/.miwrt_running" || fail "the note names the old build"
boot; rm "$T/etc/rc.d/K05miwrt"; tick 200; boot; tick 200; want unexpectedly 0 "without the shutdown link every restart is reported"
: > "$T/etc/rc.d/K05miwrt"

boot; echo 110000 > "$Z/temp"; tick 200; want 'too hot' 0 "one hot moment is reported"
tick 300; want 'too hot' 0 "checked again too soon"
tick 510; want 'too hot' 1 "heat is not reported"; want '110 °C' 1 "the temperature"
echo 100000 > "$Z/temp"; boot; tick 200; tick 510; want 'too hot' 0 "20 degrees below the limit"
echo 48000 > "$Z/temp"

boot; echo 2 > "$T/sys/class/mtd/mtd7/ecc_failures"; tick 200; tick 510; want 'damaged data' 1 "damaged flash"
echo 0 > "$T/sys/class/mtd/mtd7/ecc_failures"
boot; echo 21 > "$U/bad_peb_count"; tick 200; want 'wearing out' 0 "spare blocks are left"
boot; echo 0 > "$U/reserved_for_bad"; tick 200; want 'wearing out' 1 "no spare blocks"
echo 0 > "$U/bad_peb_count"
boot; echo "/dev/ubi0_2 /overlay ubifs ro,noatime 0 0" > "$T/proc/mounts"; tick 200; want 'no longer be saved' 1 "read-only settings"
echo "/dev/ubi0_2 /overlay ubifs rw,noatime 0 0" > "$T/proc/mounts"
boot; echo 300 > "$T/free"; tick 200; want 'is full' 1 "full storage"

# memory: MemTotal, MemAvailable and SUnreclaim in MB
mem() { printf 'MemTotal:       %s kB\nMemFree:        1000 kB\n' $(($1 * 1024)) > "$T/proc/meminfo"; [ -z "$2" ] || printf 'MemAvailable:   %s kB\n' $(($2 * 1024)) >> "$T/proc/meminfo"; printf 'SUnreclaim:     %s kB\n' $(($3 * 1024)) >> "$T/proc/meminfo"; }
echo 9000 > "$T/free"
boot; mem 860 50 60; tick 200; want 'out of memory' 0 "one low moment is reported"
tick 510; want 'out of memory' 1 "low memory is not reported"; want '50 MB of 860 MB' 1 "the amounts"; want 'points to a fault' 0 "programs are taken for a leak"
tick 820; want 'out of memory' 1 "low memory is reported at every check"
boot; mem 860 60 60; tick 200; tick 510; want 'out of memory' 0 "60 of 860 MB are enough"
boot; mem 118 9 30; tick 200; tick 510; want 'out of memory' 0 "9 MB are enough for the small router"
boot; mem 118 6 70; tick 200; mem 118 20 70; tick 510; mem 118 6 70; tick 820; want 'out of memory' 0 "two low moments with a good one between"
tick 1130; want 'points to a fault' 1 "memory held by the kernel"
boot; mem 118 "" 70; tick 200; tick 510; want 'out of memory' 0 "a missing field is taken for zero"
mem 860 400 60

# settings on a USB disk that was not there at the start
echo "/dev/ubi1_1 /overlay ubifs rw,noatime 0 0" > "$T/proc/mounts"
boot; tick 200; want 'USB disk' 0 "no disk was ever set up"
boot; EXTROOT=0; export EXTROOT; tick 200; want 'USB disk' 0 "the disk is switched off in the settings"
boot; tick 200; EXTROOT=1; tick 510; want 'USB disk' 0 "a disk that is used from the next start on"
boot; tick 200; tick 510; want 'USB disk' 1 "the missing disk is not reported once"
echo "/dev/sda1 /overlay ext4 rw,noatime 0 0" > "$T/proc/mounts"
boot; tick 200; want 'USB disk' 0 "the disk is in use"
EXTROOT=0; echo "/dev/ubi0_2 /overlay ubifs rw,noatime 0 0" > "$T/proc/mounts"

# the storage takes no writes: the alert is seen all the same, once, and nothing that was there is lost
boot; echo 9000 > "$T/free"; "$UCODE" -L "$T/lib/*.uc" -L "$UCODE_LIB/*.so" -e "import * as hub from 'miwrt.hub'; hub.add_alert('router', 'An older one', 'x');"
echo '{"name":"kept"}' > "$T/etc/miwrt/settings.json"
rm -f "$T/log"; echo 300 > "$T/free"
( ulimit -f 0; trap '' XFSZ; "$UCODE" -L "$T/lib/*.uc" -L "$UCODE_LIB/*.so" -e "import * as hub from 'miwrt.hub'; hub.add_alert('router', 'Lost', 'x'); hub.save('$T/etc/miwrt/settings.json', { name: 'new' }); hub.save_private('$T/etc/miwrt/settings.json', { name: 'new' });" ) || true
want 'An older one' 1 "a failed write emptied the alerts"
grep -q kept "$T/etc/miwrt/settings.json" || fail "a failed write emptied the settings"
[ -z "$(ls "$T/etc/miwrt" | grep tmp)" ] || fail "a failed write leaves files behind"
listed() { "$UCODE" -L "$T/lib/*.uc" -L "$UCODE_LIB/*.so" -e "import * as hub from 'miwrt.hub'; for (let a in hub.alerts()) print(a.title, '\n');"; }
mv "$T/etc/miwrt" "$T/etc/saved"; : > "$T/etc/miwrt"
tick 200; tick 510; tick 820
[ "$(grep -c 'is full' "$T/log")" = 1 ] || fail "without storage the alert comes at every check"
listed | grep -q 'is full' || fail "without storage the app does not see the alert"
rm "$T/etc/miwrt"; mv "$T/etc/saved" "$T/etc/miwrt"
"$UCODE" -L "$T/lib/*.uc" -L "$UCODE_LIB/*.so" -e "import * as hub from 'miwrt.hub'; hub.add_alert('router', 'Writes again', 'x');"
want 'is full' 1 "the alert is not saved once the storage works again"; [ ! -e "$T/tmp/miwrt/alerts.jsonl" ] || fail "the list in memory stays"
grep -q "miwrt-health" "$T/log" || fail "nothing in the system log"

# the service takes the note away when the router is switched off on purpose
grep -q '^STOP=[0-9][0-9]$' "$ROOT/overlay-files/etc/init.d/miwrt" && sed -n '/^shutdown()/,/^}/p' "$ROOT/overlay-files/etc/init.d/miwrt" | grep -q 'rm -f /etc/.miwrt_running' ||
	fail "an ordered restart leaves the note"
echo "health: OK"
