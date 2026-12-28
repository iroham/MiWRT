#!/bin/sh
# Tests for scripts/check-source-hashes.sh, the build step that stops a
# download without a check, and for the patches that give the extra feeds'
# downloads their hashes. The OpenWrt tree and the feeds are stand-ins.
#
#   sh scripts/test-source-hashes.sh
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $1" >&2; cat "$TMP/out" >&2 2>/dev/null || :; exit 1; }
CHECK="$ROOT/scripts/check-source-hashes.sh"

# a repository with one extra feed, and a tree with that feed checked out
REPO="$TMP/repo"; OWRT="$TMP/owrt"
fresh() {
	rm -rf "$REPO" "$OWRT"
	mkdir -p "$REPO/patches/tree" "$REPO/miwrt-feed/thing" "$OWRT/feeds/extra/tool" "$OWRT/feeds/extra/luci-app-tool"
	printf '# comment\nextra https://example.org/extra.git 0123456789abcdef0123456789abcdef01234567\n' > "$REPO/feeds-extra.conf"
	printf 'PKG_NAME:=thing\nPKG_HASH:=%064d\n' 0 > "$REPO/miwrt-feed/thing/Makefile"
	recipe 'PKG_HASH:=skip'
	printf 'include ../../luci.mk\n' > "$OWRT/feeds/extra/luci-app-tool/Makefile"
	printf 'CONFIG_PACKAGE_tool=m\n' > "$OWRT/.config"
}
# the feed's recipe: $1 the hash line, $2 the package's name as the recipe writes it
recipe() {
	printf 'PKG_NAME:=tool\n#PKG_HASH:=skip\n%s\ndefine Package/%s\nendef\ndefine Package/%s/install\nendef\n' \
		"$1" "${2:-tool}" "${2:-tool}" > "$OWRT/feeds/extra/tool/Makefile"
}
run() { rc=0; sh "$CHECK" "$OWRT" "$REPO" > "$TMP/out" 2>&1 || rc=$?; }
stops() { run; [ "$rc" != 0 ] || fail "$1: the build goes on"; grep -q "$2" "$TMP/out" || fail "$1: the reason is not named"; }
passes() { run; [ "$rc" = 0 ] || fail "$1: the build is stopped"; }

# a package the build makes, with a skipped hash
fresh; stops "skipped hash in a feed" "feeds/extra/tool/Makefile downloads without a check"
recipe '	HASH := skip'; stops "skipped hash of a second download" "downloads without a check"
recipe 'PKG_MIRROR_HASH:=skip' '$(PKG_NAME)'; stops "name through PKG_NAME" "downloads without a check"
recipe 'PKG_HASH:=skip'; printf 'CONFIG_PACKAGE_tool=y\n' > "$OWRT/.config"; stops "package in the image" "downloads without a check"
# a name that cannot be worked out counts as built, and so does everything without a .config
printf '# CONFIG_PACKAGE_tool is not set\n' > "$OWRT/.config"
recipe 'PKG_HASH:=skip' '$(OTHER)'; stops "name behind a variable" "downloads without a check"
recipe 'PKG_HASH:=skip'; rm "$OWRT/.config"; stops "no .config" "downloads without a check"

# the same recipe when the build does not make the package, and with a real hash
fresh; printf '# CONFIG_PACKAGE_tool is not set\nCONFIG_PACKAGE_toolbox=m\n' > "$OWRT/.config"
passes "package that is not built"; grep -q "does not make that package" "$TMP/out" || fail "the skipped recipe is not mentioned"
fresh; recipe "PKG_HASH:=$(printf '%064d' 1)"; passes "real hash"
# a feed of the list that is not there is a mistake in the build
fresh; rm -rf "$OWRT/feeds/extra"; stops "missing feed" "not in"

# ours: recipes and patches, whether the package is built or not
fresh; recipe 'PKG_HASH:=x1'; printf 'PKG_HASH:=skip\n' >> "$REPO/miwrt-feed/thing/Makefile"
stops "our own recipe" "skipped hash in our own recipe: miwrt-feed/thing/Makefile"
fresh; recipe 'PKG_HASH:=x1'
printf -- '--- a/Makefile\n+++ b/Makefile\n@@ -1,2 +1,2 @@\n-PKG_MIRROR_HASH:=abc\n+PKG_MIRROR_HASH:=skip\n' > "$REPO/patches/tree/001.patch"
stops "a patch that sets skip" "a patch of ours leaves a hash skipped: patches/tree/001.patch"
printf -- '--- a/Makefile\n+++ b/Makefile\n@@ -1,3 +1,2 @@\n-PKG_MIRROR_HASH:=skip\n+#PKG_HASH:=skip\n the hash is no longer skip\n' > "$REPO/patches/tree/001.patch"
passes "a patch that removes skip"

# this repository: nothing of ours skips a hash, and the two feeds whose
# recipes did get one written by a patch
mkdir -p "$TMP/real/feeds"
while read -r feed _; do
	case "$feed" in ''|\#*) continue ;; esac
	mkdir -p "$TMP/real/feeds/$feed"
done < "$ROOT/feeds-extra.conf"
OWRT="$TMP/real"; REPO="$ROOT"; passes "this repository"
for f in byedpi zapret2; do
	ls "$ROOT/patches/feeds/$f"/*.patch >/dev/null 2>&1 || fail "no patch for the feed $f"
	grep -hE '^\+.*HASH:=' "$ROOT/patches/feeds/$f"/*.patch > "$TMP/hashes"
	grep -qE '^\+[[:space:]]*[A-Z_]*HASH:=[0-9a-f]{64}$' "$TMP/hashes" || fail "feed $f: no SHA-256 in its patch"
done
[ "$(grep -chE '^\+[[:space:]]*[A-Z_]*HASH:=[0-9a-f]{64}$' "$ROOT/patches/feeds/zapret2"/*.patch)" = 2 ] || fail "zapret2 downloads two files, both need a hash"
grep -qE '^\+.*HASH:=skip' "$ROOT/patches/tree/015-ath11k-firmware-skip-hash.patch" && fail "the ath11k firmware patch sets skip"
echo "source hashes: OK"
