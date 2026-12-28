#!/bin/sh
# Tests for what miwrt-update accepts as an update: the signed checksum list
# has to name the release, the version and the model, and the working files
# lie in a folder nobody else can write to. GitHub, the image, sysupgrade and
# the signing key are stand-ins; jsonfilter, openssl and sha256sum are the
# real ones, so this runs on a router or in its unpacked image.
#
#   sh scripts/test-update-signature.sh
#
# MIWRT_UPDATE=<file> tests another copy of the command.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
for p in jsonfilter openssl sha256sum; do
	command -v $p >/dev/null || { echo "SKIPPED: no $p here"; exit 0; }
done
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $1" >&2; cat "$TMP/out" >&2 2>/dev/null || :; exit 1; }
NEW=${MIWRT_UPDATE:-$ROOT/awg-feed/luci-app-be7000-update/root/usr/sbin/miwrt-update}
OLD="$ROOT/scripts/test-data/miwrt-update-2.3.1"   # the command as release 2.3.1 has it
DEV=openwrt-test-router
B="$TMP/bin"; WEB="$TMP/web"; T="$TMP/tmp"; W="$T/be7000-update"
mkdir -p "$B" "$TMP/keys"
export PATH="$B:$PATH" TMP WEB

# --- stand-ins ---
cat > "$B/uclient-fetch" <<'E'
#!/bin/sh
# uclient-fetch -q -O <file> --timeout=30 <url>
out=$3; for url in "$@"; do :; done
echo "$url" >> "$TMP/fetched"
case "$url" in
https://api.github.com/*) src="$WEB/api.json" ;;
https://iroham.github.io/MiWRT/firmware/*) src="$WEB/mirror/${url#*/firmware/}" ;;
https://github.com/iroham/MiWRT/releases/download/*) src="$WEB/release/${url#*/download/}" ;;
*) exit 1 ;;
esac
[ -f "$src" ] && cp "$src" "$out"
E
printf '#!/bin/sh\necho "$*" > "$TMP/flashed"\nfor f in "$@"; do :; done\nsha256sum "$f" | cut -c1-64 >> "$TMP/flashed"\n' > "$B/sysupgrade"
printf '#!/bin/sh\nexit 1\n' > "$B/uci"
printf '#!/bin/sh\nexit 0\n' > "$B/sleep"
chmod 755 "$B"/*
openssl ecparam -name prime256v1 -genkey -noout -out "$TMP/key.pem" 2>/dev/null
openssl ec -in "$TMP/key.pem" -pubout -out "$TMP/keys/public-key.pem" 2>/dev/null

# the command with its paths moved into the test folder
copy() {
	sed -e "s#/tmp/#$T/#g" -e "s#/etc/miwrt-release#$TMP/release#" -e "s#/etc/apk/keys#$TMP/keys#g" \
		-e "s#/etc/\.miwrt_running#$TMP/running#" -e "s#/etc/config/be7000#$TMP/config#" \
		-e 's/sleep 3$/sleep 0/' "$1" > "$2"
}
copy "$NEW" "$TMP/new"; copy "$OLD" "$TMP/old"
installed() { printf 'VERSION=%s\nTAG=v%s\nDEVICE=%s\nTAG_PREFIX=v\n' "$1" "$1" "$DEV" > "$TMP/release"; }

# One release on "GitHub", in the release and on the mirror.
#   $1 the tag it is offered under  $2..$4 tag, version and device its signed
#   list names ("-": the list has no such line)  $5 what the image holds
release() {
	local d="$WEB/release/$1" n
	rm -rf "$TMP/web"; mkdir -p "$d" "$WEB/mirror"
	echo "image $5" > "$d/$DEV-squashfs-sysupgrade.bin"
	echo "factory $5" > "$d/$DEV-squashfs-factory.bin"
	(cd "$d" && sha256sum "$DEV-squashfs-factory.bin" "$DEV-squashfs-sysupgrade.bin" > sha256sums.txt)
	[ "$2" = - ] || echo "# tag $2" >> "$d/sha256sums.txt"
	[ "$3" = - ] || echo "# version $3" >> "$d/sha256sums.txt"
	[ "$4" = - ] || echo "# device $4" >> "$d/sha256sums.txt"
	sign "$d"
	n=$(wc -c < "$d/$DEV-squashfs-sysupgrade.bin")
	cat > "$WEB/api.json" <<-E
	[ { "tag_name": "debug-1", "draft": false, "prerelease": true, "assets": [] },
	  { "tag_name": "$1", "name": "MiWRT", "draft": false, "prerelease": false, "published_at": "2026-01-01T00:00:00Z",
	    "body": "notes", "assets": [
	      { "name": "$DEV-squashfs-sysupgrade.bin", "size": $n, "browser_download_url": "https://github.com/iroham/MiWRT/releases/download/$1/$DEV-squashfs-sysupgrade.bin" },
	      { "name": "sha256sums.txt", "size": 1, "browser_download_url": "https://github.com/iroham/MiWRT/releases/download/$1/sha256sums.txt" },
	      { "name": "sha256sums.txt.sig", "size": 1, "browser_download_url": "https://github.com/iroham/MiWRT/releases/download/$1/sha256sums.txt.sig" } ] } ]
	E
	cp -r "$d" "$WEB/mirror/$1"
	IMGSUM=$(sha256sum "$d/$DEV-squashfs-sysupgrade.bin" | cut -c1-64)
}
sign() { openssl dgst -sha256 -sign "$TMP/key.pem" -out "$1/sha256sums.txt.sig" "$1/sha256sums.txt"; }
good() { release v2.4.0 v2.4.0 2.4.0 "$DEV" "2.4.0"; }

# an empty /tmp, open to every user as the real one is
clean() {
	[ ! -d "$TMP/tmp" ] || chmod -R u+rwx "$TMP/tmp"
	rm -rf "$TMP/tmp" "$TMP/flashed" "$TMP/fetched" "$TMP/elsewhere"
	mkdir "$TMP/tmp"; chmod 1777 "$TMP/tmp"
}
# run <copy> <arguments>: the command, with what it printed in $TMP/out and its status in $rc
run() { local c=$1; shift; rc=0; sh "$TMP/$c" "$@" > "$TMP/out" 2>&1 || rc=$?; }
flashed() { [ -s "$TMP/flashed" ] && grep -q "$IMGSUM" "$TMP/flashed" || fail "$1: the update was not installed"; }
refused() {
	[ ! -e "$TMP/flashed" ] || fail "$1: installed, sysupgrade got: $(cat "$TMP/flashed")"
	[ "$rc" != 0 ] || fail "$1: no error"
	grep -q "$2" "$TMP/out" || fail "$1: the reason is not given"
}

# --- a real release ---
installed 2.3.1; good; clean
run new check; grep -q "available: 2.4.0" "$TMP/out" || fail "the new release is not offered"
run new apply --yes; flashed "a release with a full signed list"
grep -q "/firmware/v2.4.0/sha256sums.txt.sig" "$TMP/fetched" || fail "the mirror was not asked"
# the same from the release itself when the mirror does not have it
clean; rm -rf "$TMP/web/mirror"; run new apply --yes; flashed "release without a mirror"

# --- the release 2.3.1 command still installs from the new list ---
clean; good; run old check; grep -q "available: 2.4.0" "$TMP/out" || fail "2.3.1: the new release is not offered"
run old apply --yes; flashed "the command of 2.3.1 with the new list"

# --- what the signature has to name ---
# an older release, with its own valid list, offered under a higher tag
clean; release v9.9.9 v2.2.0 2.2.0 "$DEV" "2.2.0"
run new check; grep -q "available: 9.9.9" "$TMP/out" || fail "replay: not offered at all, the test is wrong"
run new apply --yes; refused "an older release under a new tag" "made for another release: v2.2.0, offered was v9.9.9"
[ ! -e "$W/sysupgrade.bin" ] || fail "the refused image is kept"
# a list as releases up to 2.3.1 have it, and lists that lack one of the lines
clean; release v2.4.0 - - - old; run new apply --yes; refused "a list without the three lines" "does not name its version and model"
clean; release v2.4.0 v2.4.0 - "$DEV" x; run new apply --yes; refused "no version line" "does not name"
clean; release v2.4.0 v2.4.0 2.4.0 - x; run new apply --yes; refused "no device line" "does not name"
# a line twice is no line
clean; good; echo "# tag v2.4.0" >> "$WEB/release/v2.4.0/sha256sums.txt"; sign "$WEB/release/v2.4.0"; rm -rf "$TMP/web/mirror"
run new apply --yes; refused "a line twice" "does not name"
# the image of another model, the hash line of ours included
clean; release v2.4.0 v2.4.0 2.4.0 openwrt-other-router x; run new apply --yes; refused "another model" "another router model"
# the version in the list decides, not the tag
clean; release v2.4.0 v2.4.0 2.3.1 "$DEV" x; run new apply --yes; refused "the installed version again" "2.3.1 is not newer than the installed 2.3.1"
clean; release v2.4.0 v2.4.0 2.3.0 "$DEV" x; run new apply --yes; refused "an older version" "2.3.0 is not newer"
# a line added after the signature was made
clean; release v2.4.0 - - - x; rm -rf "$TMP/web/mirror"
printf '# tag v2.4.0\n# version 2.4.0\n# device %s\n' "$DEV" >> "$WEB/release/v2.4.0/sha256sums.txt"
run new apply --yes; refused "lines added without the key" "signature does not match"
# another image under a good list
clean; good; rm -rf "$TMP/web/mirror"; echo other > "$WEB/release/v2.4.0/$DEV-squashfs-sysupgrade.bin"
run new apply --yes; refused "another image" "checksum mismatch"

# --- builds without a version number, and release candidates ---
installed debug-20261201-x; clean; good
run new apply; refused "a debug build without --yes" "only with --yes"
run new apply --yes; flashed "the latest release over a debug build"
clean; rm -rf "$TMP/web/mirror"; echo other > "$WEB/release/v2.4.0/$DEV-squashfs-sysupgrade.bin"
run new apply --yes; refused "another image over a debug build" "checksum mismatch"
printf 'VERSION=2.4.0\nTAG=v2.4.0-rc1\nDEVICE=%s\nTAG_PREFIX=v\n' "$DEV" > "$TMP/release"; clean; good
run new check; grep -q "available: 2.4.0" "$TMP/out" || fail "the final release is not offered to its release candidate"
run new apply --yes; flashed "the final release over its release candidate"
clean; release v2.4.0-rc1 v2.4.0-rc1 2.4.0 "$DEV" x; run new apply --yes; refused "the same release candidate again" "no newer version"
clean; release v2.4.0-rc2 v2.4.0-rc2 2.4.0 "$DEV" x; run new apply --yes; refused "another release candidate, whose order nobody checks" "no newer version"
clean; release v2.3.9 v2.3.9 2.3.9 "$DEV" x; run new apply --yes; refused "an older release over a release candidate" "no newer version"

# --- an image of an earlier release still in the folder ---
installed 2.3.1; clean; good; run new download; [ "$rc" = 0 ] || fail "test setup: no download"
release v2.4.1 v2.4.1 2.4.1 "$DEV" "2.4.1"; run new check
run new apply --yes; flashed "a newer release than the one that was downloaded before"

# --- no newer version ---
installed 2.4.0; clean; good
run new apply --yes; refused "the installed version, with --yes" "no newer version"
[ "$(grep -c . "$TMP/fetched")" = 1 ] || fail "downloaded although there is nothing newer"
# a build without a version: only when told to, and the list is checked as ever
printf 'DEVICE=%s\nTAG_PREFIX=v\n' "$DEV" > "$TMP/release"; clean; good
run new apply; refused "a build without a version, no --yes" "only with --yes"
run new apply --yes; flashed "a build without a version, --yes"
clean; release v9.9.9 v2.2.0 2.2.0 "$DEV" x; run new apply --yes; refused "a build without a version: replay" "made for another release"

# --- the working folder ---
installed 2.3.1; clean; good
run new check
[ ! -e "$T/be7000-update.json" ] && [ ! -e "$T/be7000-update.log" ] && [ ! -e "$T/be7000-releases.json" ] ||
	fail "files beside the folder, where every user can make them first: $(ls "$T")"
[ -s "$W/state.json" ] || fail "no state file in the folder"
case "$(ls -ld "$W")" in drwx------*) ;; *) fail "the folder is open to others: $(ls -ld "$W")" ;; esac
# a state file at the place earlier versions used is not read
clean; echo '{"tag":"v7.7.7","latest":"7.7.7","available":1}' > "$T/be7000-update.json"
run new status; grep -q "7.7.7" "$TMP/out" && fail "a state file outside the folder is read"
# a folder an earlier version of the command left: root's own, readable by others
clean; mkdir "$W"; chmod 755 "$W"; run new apply --yes; flashed "folder of an earlier version"
# a folder others can write to, with an image and the marker of a finished check in it
plant() {
	echo "planted image" > "$W/sysupgrade.bin"
	sha256sum "$W/sysupgrade.bin" | cut -c1-64 > "$W/verified"
	echo '{"tag":"v2.4.0","latest":"2.4.0","available":1}' > "$W/state.json"
	cp "$W/state.json" "$T/be7000-update.json"
}
clean; mkdir "$W"; chmod 777 "$W"; plant
run new apply --yes; refused "a folder open to others" "was not made by this command"
run new status --json; grep -q '"ok":true' "$TMP/out" && grep -q '"latest":null' "$TMP/out" && grep -q '"downloaded":false' "$TMP/out" ||
	fail "status with a folder that is not ours"
run new download-status --json; grep -q '"ok":false,"error":"the folder' "$TMP/out" || fail "the page is not told about the folder"
# a link to a folder elsewhere
clean; mkdir "$TMP/elsewhere"; ln -s "$TMP/elsewhere" "$W"; plant
run new apply --yes; refused "a link in place of the folder" "was not made by this command"
[ ! -e "$TMP/elsewhere/update.log" ] || fail "wrote through the link"
# somebody else's folder
if [ "$(id -u)" = 0 ]; then
	clean; mkdir "$W"; chmod 700 "$W"; plant; chown -R 65534 "$W"
	run new apply --yes; refused "another user's folder" "was not made by this command"
fi
# the marker alone is not enough: an image without its signed list is fetched again
clean; mkdir "$W"; chmod 700 "$W"; plant; rm "$W/state.json"
run new apply --yes; flashed "planted image without a list"
# the image changed after it was checked, marker and all
clean; run new download; [ "$rc" = 0 ] || fail "download"
grep -q "already downloaded and verified" "$TMP/out" || fail "a finished download is not reported"
echo "changed after the check" > "$W/sysupgrade.bin"; sha256sum "$W/sysupgrade.bin" | cut -c1-64 > "$W/verified"
run new apply --yes; refused "image changed after the check" "checksum mismatch"
# and the list changed after it was checked
clean; run new download
printf '%s  %s-squashfs-sysupgrade.bin\n' "$(sha256sum "$W/sysupgrade.bin" | cut -c1-64)" "$DEV" > "$W/sha256sums.txt"
run new apply --yes; refused "list changed after the check" "signature does not match"
# the install started by the page writes its log into the folder, and "log" reads it
clean; run new apply --yes --log; flashed "install with --log"
[ ! -s "$TMP/out" ] || fail "--log still writes to the caller"
run new log; grep -q "starting sysupgrade" "$TMP/out" || fail "the log is not read back"
echo "update signature and working folder: OK"
