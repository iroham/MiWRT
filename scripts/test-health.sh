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
echo "export function sha256(s) { return '' + length(s); }; export function md5(s) { return '' + length(s); };" > "$T/lib/digest.uc"
printf '#!/bin/sh\necho "$*" >> %s/log\n' "$T" > "$T/bin/logger"
printf '#!/bin/sh\nprintf "Filesystem 1K-blocks Used Available Use%%%% Mounted on\\n/dev/ubi0_2 20000 1 %%s 1%%%% /overlay\\n" "$(cat %s/free)"\n' "$T" > "$T/bin/df"
chmod +x "$T/bin/logger" "$T/bin/df"; PATH="$T/bin:$PATH"; export PATH
tick() { echo "$1 0" > "$T/proc/uptime"; "$UCODE" -L "$T/lib/*.uc" -L "$UCODE_LIB/*.so" -e "import { health_tick } from 'miwrt.extras'; health_tick();"; }
said() { [ -e "$A" ] || { echo 0; return; }; grep -c "$1" "$A" || true; }
want() { [ "$(said "$1")" = "$2" ] || fail "$3 ('$1' $(said "$1") times instead of $2)"; }
boot() { rm -rf "$T/tmp/miwrt"/*; rm -f "$A"; }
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
grep -q "miwrt-health" "$T/log" || fail "nothing in the system log"

# the service takes the note away when the router is switched off on purpose
grep -q '^STOP=' "$ROOT/overlay-files/etc/init.d/miwrt" && sed -n '/^shutdown()/,/^}/p' "$ROOT/overlay-files/etc/init.d/miwrt" | grep -q 'rm -f /etc/.miwrt_running' ||
	fail "an ordered restart leaves the note"
echo "health: OK"
