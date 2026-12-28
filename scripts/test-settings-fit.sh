#!/bin/sh
# Tests for the check in miwrt-update that the settings fit beside the new
# system. The flash layout, sysupgrade, the image and the key its checksum
# list is signed with are stand-ins.
#
#   sh scripts/test-settings-fit.sh
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $1" >&2; exit 1; }
B="$TMP/bin"; mkdir -p "$B" "$TMP/img/sysupgrade-x"
export PATH="$B:$PATH" TMP

# $1 name  $2 blocks of the volume, in the layout of the BE7000 or the AC2100
vol() { mkdir -p "$TMP/ubi/ubi0_$n"; echo "$1" > "$TMP/ubi/ubi0_$n/name"; echo "$2" > "$TMP/ubi/ubi0_$n/reserved_ebs"; n=$((n + 1)); }
layout() {
	rm -rf "$TMP/ubi"; mkdir -p "$TMP/ubi/ubi0" "$TMP/ubi/ubi1" "$TMP/ubi/ubi1_1"; n=0
	echo 126976 > "$TMP/ubi/ubi0/eraseblock_size"; echo 0 > "$TMP/ubi/ubi0/avail_eraseblocks"
	echo cfg > "$TMP/ubi/ubi1_1/name"; echo 200 > "$TMP/ubi/ubi1_1/reserved_ebs"
	case "$1" in
	be7000) vol kernel 48; vol ubi_rootfs 200; vol rootfs_data 48 ;;
	ac2100) vol rootfs 80; vol rootfs_data 800 ;;
	other) vol data 100 ;;
	esac
}
image() { # $1 kernel KB $2 root KB
	head -c $(($1 * 1024)) /dev/zero > "$TMP/img/sysupgrade-x/kernel"
	head -c $(($2 * 1024)) /dev/zero > "$TMP/img/sysupgrade-x/root"
	(cd "$TMP/img" && tar cf "$TMP/be7000-update/sysupgrade.bin" sysupgrade-x)
	sha256sum "$TMP/be7000-update/sysupgrade.bin" | awk '{print $1}' > "$TMP/be7000-update/verified"
	# the install checks the image against its signed list once more
	{
		echo "$(cat "$TMP/be7000-update/verified")  x-squashfs-sysupgrade.bin"
		printf '# tag 9.9.9\n# version 9.9.9\n# device x\n'
	} > "$TMP/be7000-update/sha256sums.txt"
	openssl dgst -sha256 -sign "$TMP/key.pem" -out "$TMP/be7000-update/sha256sums.txt.sig" "$TMP/be7000-update/sha256sums.txt"
}
cat > "$B/sysupgrade" <<'EOF'
#!/bin/sh
case "$1" in
-b) head -c $(($(cat "$TMP/archive") * 1024)) /dev/zero ;;
-l) echo "$TMP/big file"; echo "$TMP/small"; echo "$TMP/not-there" ;;
*) echo "flash $*" >> "$TMP/flashed" ;;
esac
EOF
printf '#!/bin/sh\nfield=$(echo "$4" | sed "s/@.//")\n[ "$field" = available ] && echo 1 || echo 9.9.9\n' > "$B/jsonfilter"
printf '#!/bin/sh\nexit 1\n' > "$B/uci"
chmod 755 "$B"/*
head -c 3000000 /dev/zero > "$TMP/big file"; echo x > "$TMP/small"
mkdir -p "$TMP/be7000-update" "$TMP/keys"; echo '{}' > "$TMP/be7000-update/state.json"
openssl ecparam -name prime256v1 -genkey -noout -out "$TMP/key.pem" 2>/dev/null
openssl ec -in "$TMP/key.pem" -pubout -out "$TMP/keys/public-key.pem" 2>/dev/null
sed -e "s#/tmp/#$TMP/#g" -e "s#/sys/class/ubi#$TMP/ubi#" -e "s#/etc/miwrt-release#$TMP/release#" -e "s#/etc/apk/keys#$TMP/keys#g" \
	"$ROOT/awg-feed/luci-app-be7000-update/root/usr/sbin/miwrt-update" > "$TMP/miwrt-update"
printf 'VERSION=1.0.0\nDEVICE=x\n' > "$TMP/release"
apply() { rm -f "$TMP/flashed" "$TMP/be7000-update/update.log"; rc=0; sh "$TMP/miwrt-update" apply --yes "$@" > "$TMP/out" 2>&1 || rc=$?; }
flashed() { [ -s "$TMP/flashed" ] || fail "$1: not installed: $(cat "$TMP/out")"; }

# the usual case: 115 KB of settings
layout be7000; image 5900 24500; echo 115 > "$TMP/archive"
apply; flashed "usual settings"
grep -q "tight fit" "$TMP/out" "$TMP/be7000-update/update.log" && fail "a warning for 115 KB of settings"

# 48 blocks less overhead are 3.5 MB: 2 MB is tight, 5 MB does not fit
echo 2000 > "$TMP/archive"; apply; flashed "tight"
grep -q "tight fit" "$TMP/out" || fail "no warning when it is tight"
grep -q "2929 KB $TMP/big file" "$TMP/out" || fail "the largest file is not named: $(cat "$TMP/out")"
echo 5000 > "$TMP/archive"; apply
[ "$rc" != 0 ] && [ ! -e "$TMP/flashed" ] || fail "installed although the settings do not fit"
grep -q "nothing was written" "$TMP/out" || fail "no reason given: $(cat "$TMP/out")"
apply --json; [ ! -e "$TMP/flashed" ] || fail "installed although the settings do not fit (json)"
grep -q '^{"ok":false,"error":"The settings do not fit' "$TMP/out" || fail "json: $(cat "$TMP/out")"
apply --force; flashed "--force"

# a larger new system leaves less: what fits today need not fit beside it
layout be7000; echo 1500 > "$TMP/archive"
image 5900 24500; apply; flashed "smaller system"
image 5900 28500; apply; [ ! -e "$TMP/flashed" ] || fail "the size of the new system is not counted"

# the AC2100: the kernel is not in UBI and there is room
layout ac2100; image 4000 9000; echo 5000 > "$TMP/archive"; apply; flashed "AC2100"
# a layout this does not know, and a backup that cannot be made: no objection
layout other; echo 50000 > "$TMP/archive"; apply; flashed "unknown layout"
layout be7000; echo 0 > "$TMP/archive"; apply; flashed "no trial archive"
echo "settings beside the new system: OK"
