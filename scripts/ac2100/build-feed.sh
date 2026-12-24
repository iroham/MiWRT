#!/bin/sh
# Builds the MiWRT package feed of the Redmi AC2100 (mipsel_24kc) from
# miwrt-feed/ with the official OpenWrt SDK of the release the image is built
# from, and writes its index, signed when a key is given. What the packages
# need at run time (ca-bundle, xz) comes from OpenWrt's own feeds on the router.
#
#   scripts/ac2100/build-feed.sh SDK OUT [KEY]
#     SDK  the unpacked OpenWrt SDK for ramips/mt7621
#     OUT  directory for the result (OUT/miwrt/*.apk and packages.adb) and the logs
#     KEY  the apk signing key (private, PEM); without it the index is unsigned
#
# The packages built are the ones listed in PACKAGES and PPP below. PPP is
# OpenWrt's own ppp package, brought to 2.5.5 by ppp-2.5.5.patch for its
# security fixes: the image takes ppp and ppp-mod-pppoe from here, and the feed
# has the plugins, because pppd loads only those of its own version.
set -eu

PACKAGES="miwrt-xray miwrt-xray-xz miwrt-tailscale"
PPP="ppp ppp-mod-pppoe ppp-mod-pppol2tp ppp-mod-pptp ppp-mod-radius ppp-mod-passwordfd pppoe-discovery"

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
SDK=$(cd "$1" && pwd)
mkdir -p "$2"
OUT=$(cd "$2" && pwd)
KEY=${3:-}
die() { echo "build-feed: $*" >&2; exit 1; }

cd "$SDK"
[ -f feeds.conf.default ] || die "$SDK is not an OpenWrt SDK"

# base and packages at the commits the release was built from, plus ours
grep -E '^src-git( --root=[^ ]+)? (base|packages) ' feeds.conf.default > feeds.conf
[ "$(wc -l < feeds.conf)" = 2 ] || die "base or packages feed missing in the SDK's feeds.conf.default"
echo "src-link miwrt $REPO/miwrt-feed" >> feeds.conf
cat feeds.conf
./scripts/feeds update base packages miwrt > "$OUT/feeds.log" 2>&1 || { tail -n 20 "$OUT/feeds.log"; die "feed update failed"; }
# with their build and run dependencies (Go, ca-bundle, xz, kmod-tun) from the other two
./scripts/feeds install -p miwrt $PACKAGES >> "$OUT/feeds.log" 2>&1 || { tail -n 20 "$OUT/feeds.log"; die "feed install failed"; }

ppp=feeds/base/network/services/ppp
[ -f "$ppp/Makefile" ] || die "no ppp package in the base feed"
grep -q '^PKG_VERSION:=2\.5\.2$' "$ppp/Makefile" || die "the SDK's ppp is not 2.5.2 any more: is ppp-2.5.5.patch still needed?"
patch -d "$ppp" -p1 -s --no-backup-if-mismatch < "$HERE/ppp-2.5.5.patch" || die "ppp-2.5.5.patch does not apply"
# the index of the feed still has the old recipe
./scripts/feeds update -i base >> "$OUT/feeds.log" 2>&1 || { tail -n 20 "$OUT/feeds.log"; die "feed index failed"; }
./scripts/feeds install -p base ppp >> "$OUT/feeds.log" 2>&1 || { tail -n 20 "$OUT/feeds.log"; die "ppp install failed"; }

if [ -n "$KEY" ]; then
	cp "$KEY" private-key.pem
	chmod 600 private-key.pem
fi
# only what is listed here: the SDK's default selects every package of every
# feed. The settings go on top of the SDK's own configuration (its target).
make defconfig > "$OUT/defconfig.log" 2>&1 || { tail -n 20 "$OUT/defconfig.log"; die "make defconfig failed"; }
sed -i -E '/^(# )?CONFIG_(ALL|ALL_NONSHARED|ALL_KMODS|SIGNED_PACKAGES)[= ]/d' .config
{
	echo "# CONFIG_ALL is not set"
	echo "# CONFIG_ALL_NONSHARED is not set"
	echo "# CONFIG_ALL_KMODS is not set"
	if [ -n "$KEY" ]; then echo "CONFIG_SIGNED_PACKAGES=y"; else echo "# CONFIG_SIGNED_PACKAGES is not set"; fi
	for p in $PACKAGES; do echo "CONFIG_PACKAGE_$p=m"; done
	# "y": what every image contains (ppp, ppp-mod-pppoe) can only be on or off
	# in the SDK's configuration, not a module
	for p in $PPP; do echo "CONFIG_PACKAGE_$p=y"; done
} >> .config
make defconfig > "$OUT/defconfig.log" 2>&1 || { tail -n 20 "$OUT/defconfig.log"; die "make defconfig failed"; }
for p in $PACKAGES $PPP; do
	grep -q "^CONFIG_PACKAGE_$p=[my]" .config || die "$p did not survive defconfig (a dependency missing?)"
done

# one source package makes both Xray packages; Tailscale is a source package of its own
for s in miwrt-xray miwrt-tailscale ppp; do
	make package/$s/compile -j"$(nproc)" V=s >> "$OUT/compile.log" 2>&1 || { tail -n 80 "$OUT/compile.log"; die "compile of $s failed"; }
done

arch=$(sed -n 's/^CONFIG_TARGET_ARCH_PACKAGES="\(.*\)"/\1/p' .config)
[ -n "$arch" ] || die "no package architecture in .config"
src=bin/packages/$arch/miwrt
# ppp belongs to the base feed; it is published in ours
for p in $PPP; do
	mv "bin/packages/$arch/base/$p"-[0-9]*.apk "$src/" || die "$p was not built"
done
for p in $PACKAGES $PPP; do
	ls "$src/$p"-[0-9]*.apk > /dev/null 2>&1 || die "$p was not built"
done
make package/index V=s > "$OUT/index.log" 2>&1 || { tail -n 30 "$OUT/index.log"; die "index failed"; }
[ -s "$src/packages.adb" ] || die "no index in $src"

rm -rf "$OUT/miwrt"
mkdir -p "$OUT/miwrt"
cp "$src"/*.apk "$src/packages.adb" "$OUT/miwrt/"
rm -f private-key.pem
echo "$arch" > "$OUT/arch"
ls -la "$OUT/miwrt"
