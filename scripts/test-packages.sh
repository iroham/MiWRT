#!/bin/sh
# Tests for the way the user's packages come back after an update:
# /lib/functions/miwrt-packages.sh and the hook sysupgrade runs,
# /lib/upgrade/miwrt-packages.sh. apk, logger and the services are stand-ins,
# all paths lie in a temporary directory.
#
#   sh scripts/test-packages.sh
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $1" >&2; exit 1; }
eq() { [ "$1" = "$2" ] || fail "$3: expected '$2', got '$1'"; }
line() { tr '\n' ' ' < "$1" 2>/dev/null | sed 's/ $//'; }

R="$TMP/r"
LOG="$TMP/log"
logger() { echo "$*" >> "$LOG"; }
FREE=90000
df() { printf 'Filesystem 1K-blocks Used Available Use%% Mounted on\n/dev/ubi0_2 100000 1 %s 1%% /overlay\n' "$FREE"; }
# the feed has every package but "gone*"; "bad" does not install, and neither
# does anything together with it
apk() {
	[ "$1" != --wait ] || shift 2
	case "$1" in
	update) return 0 ;;
	search) case "$3" in gone*) : ;; *) echo "$3-1" ;; esac ;;
	info) grep -qx "P:$3" "$DB/installed" ;;
	add)
		shift
		echo "add $*" >> "$TMP/apk"
		case " $* " in *" bad "*) return 1 ;; esac
		for a in "$@"; do
			echo "P:$a" >> "$DB/installed"
			grep -qx "$a" "$WORLD" || echo "$a" >> "$WORLD"
			service "$a" on
		done ;;
	esac
}
# an init script as a package brings it: enable, disable and enabled work
service() {
	cat > "$INITD/$1" <<-EOF
	#!/bin/sh
	case "\$1" in
	enabled) [ -e "$RCD/S50$1" ] ;;
	disable) rm -f "$RCD/S50$1" ;;
	stop) echo "stop $1" >> "$TMP/stops" ;;
	esac
	EOF
	chmod 755 "$INITD/$1"
	if [ "$2" = on ]; then : > "$RCD/S50$1"; else rm -f "$RCD/S50$1"; fi
}

# the library with its paths inside $R, and the hook the same way
sed -e "s#/tmp/#$TMP/#g" -e "s#=/etc/#=$R/etc/#" -e "s#=/overlay/#=$R/overlay/#" \
	"$ROOT/overlay-files/lib/functions/miwrt-packages.sh" > "$TMP/lib.sh"
sed -e "s#/tmp/#$TMP/#g" -e "s#/lib/functions/miwrt-packages.sh#$TMP/lib.sh#g" -e "s#/rom/etc#$R/rom/etc#g" -e "s#=/etc/#=$R/etc/#g" \
	-e "s#-f /etc/#-f $R/etc/#" -e "s# /etc/init.d/# $R/etc/init.d/#" -e "s#\"/rom\$s\"#\"$R/rom/etc/init.d/\${s\#\#*/}\"#" \
	"$ROOT/overlay-files/lib/upgrade/miwrt-packages.sh" > "$TMP/hook.sh"
append() { HOOKS="$2"; }
. "$TMP/lib.sh"
. "$TMP/hook.sh"
eq "$HOOKS" miwrt_packages_note "the hook is registered"
TAG=test
ROM="$R/rom" DB="$R/lib/apk/db" DB_ROM="$R/rom/lib/apk/db"
WORLD="$R/etc/apk/world" WORLD_ROM="$R/rom/etc/apk/world" PENDING="$R/etc/miwrt/packages.pending"

# a freshly installed router
image() {
	rm -rf "$R"
	mkdir -p "$R/rom/etc/apk" "$R/rom/lib/apk/db" "$R/rom/etc/init.d" "$R/etc/apk" "$R/etc/miwrt" "$R/lib/apk/db" "$INITD" "$RCD" "$R/overlay"
	printf '%s\n' "base-files=1700~abc" "kernel=6.12.1~abc" dnsmasq libubox20261103 > "$WORLD_ROM"
	cp "$WORLD_ROM" "$WORLD"
	printf 'P:%s\n' base-files kernel dnsmasq libubox20261103 > "$DB_ROM/installed"
	cp "$DB_ROM/installed" "$DB/installed"
	: > "$LOG"; : > "$TMP/apk"; : > "$TMP/stops"
	FREE=90000
}
# what sysupgrade does: $1 the file list it made
backup() { printf '%s\n' /etc/config/network > "$TMP/list"; miwrt_packages_note "$TMP/list"; }
# an update: only /etc/miwrt comes over, if it was in the archive
update() {
	backup
	rm -rf "$TMP/keep"; cp -a "$R/etc/miwrt" "$TMP/keep"
	image
	rm -rf "$R/etc/miwrt"; cp -a "$TMP/keep" "$R/etc/miwrt"
}

# nothing added: nothing noted, nothing in the archive, nothing left behind
image; backup
eq "$(line "$TMP/list")" "/etc/config/network" "no added packages, file list"
[ -z "$(ls "$R/etc/miwrt")" ] && [ ! -e "$WANTED_HERE" ] || fail "no added packages: something was written"

# two packages and the update
image
printf '%s\n' tcpdump miwrt-xray libubox20260721 >> "$WORLD"
service tcpdump off; service miwrt-xray on
update
eq "$(sort "$TMP/list" | tr '\n' ' ')" "$(printf '%s\n' /etc/config/network "$WANTED" "$SERVICES_OFF" | sort | tr '\n' ' ')" "file list of the backup"
[ ! -e "$WANTED_HERE" ] || fail "test setup: the mark came over"
take_wanted
eq "$(line "$PENDING")" "miwrt-xray tcpdump" "packages to bring back"
[ ! -e "$WANTED" ] || fail "the list was not cleared"
# still offline, and updated once more: the names are not lost
update; take_wanted
eq "$(line "$PENDING")" "miwrt-xray tcpdump" "packages to bring back after a second update"
install_pending
eq "$(line "$TMP/apk")" "add miwrt-xray add tcpdump" "Xray first"
[ ! -e "$PENDING" ] && [ ! -e "$SERVICES_OFF" ] || fail "something is left to do after the reinstall"

# the service that was off stays off, the other one is on
image; printf '%s\n' tcpdump miwrt-xray >> "$WORLD"; service tcpdump off; service miwrt-xray on
update; take_wanted; install_pending
"$INITD/tcpdump" enabled && fail "a service that was off is on after the update"
"$INITD/miwrt-xray" enabled || fail "a service that was on is off after the update"
eq "$(line "$TMP/stops")" "stop tcpdump" "stopped services"

# a backup without an update, then the user removes the package: it stays away
image; echo tcpdump >> "$WORLD"; service tcpdump on
backup
[ -s "$WANTED" ] && [ -e "$WANTED_HERE" ] || fail "test setup: no list"
cp "$WORLD_ROM" "$WORLD"
take_wanted
[ ! -e "$PENDING" ] && [ ! -e "$WANTED" ] && [ ! -e "$WANTED_HERE" ] && [ ! -e "$SERVICES_OFF" ] || fail "a removed package comes back after a backup"
# and the next backup does not name it either
backup
[ ! -s "$WANTED" ] || fail "the next backup names a removed package"

# removed after one backup, before the next one: the archive says so
image; echo tcpdump >> "$WORLD"; backup; cp "$WORLD_ROM" "$WORLD"; update; take_wanted
[ ! -e "$PENDING" ] || fail "an old list went into the new backup: $(line "$PENDING")"

# not in the feed any more, one that fails, and the world file cleaned
image; printf '%s\n' tcpdump gone1 bad >> "$WORLD"; update; take_wanted
echo gone2 >> "$WORLD"
install_pending
eq "$(line "$PENDING")" bad "what failed is tried again"
grep -q 'dropped: gone1$' "$LOG" || fail "the dropped package is not in the log: $(cat "$LOG")"
grep -qx gone2 "$WORLD" && fail "a name no feed has is still in the world file"
grep -qx P:tcpdump "$DB/installed" || fail "one bad package kept the others out"

# little room: the small ones, not Xray
image; printf '%s\n' tcpdump miwrt-xray >> "$WORLD"; update; take_wanted
FREE=8000
install_pending
eq "$(line "$TMP/apk")" "add tcpdump" "with 8 MB free"
eq "$(line "$PENDING")" miwrt-xray "what did not fit waits"

# names from an archive are only ever names
image; printf '%s\n' 'tcpdump' '--root=/x' 'a;b' '$(x)' '../x' > "$WANTED"; take_wanted
eq "$(line "$PENDING")" tcpdump "strange names in the list"

# a damaged database
image; repair_db; [ ! -s "$LOG" ] || fail "a good database was repaired: $(cat "$LOG")"
for how in empty cut; do
	image; echo tcpdump >> "$WORLD"
	case $how in empty) : > "$DB/installed" ;; cut) printf 'P:apk' > "$DB/installed" ;; esac
	repair_db
	cmp -s "$DB/installed" "$DB_ROM/installed" || fail "$how database: not repaired"
	eq "$(line "$PENDING")" tcpdump "$how database: packages to reinstall"
	grep -qx tcpdump "$WORLD" || fail "$how database: the world file lost the package"
done
image; : > "$DB_ROM/installed"; : > "$DB/installed"; repair_db
[ ! -s "$LOG" ] || fail "a database was repaired from an image that has none"

# an image without its own list names nothing as added
image; : > "$WORLD_ROM"; echo tcpdump >> "$WORLD"; backup
[ ! -e "$WANTED" ] || fail "packages noted without the image's list"

echo "packages across an update: OK"
