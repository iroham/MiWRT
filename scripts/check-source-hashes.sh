#!/bin/sh
# Stops the build when a source would be downloaded without a check.
#
#   check-source-hashes.sh <openwrt tree> [<this repository>]
#
# A recipe that says HASH:=skip (or PKG_HASH, MIRROR_HASH, PKG_MIRROR_HASH)
# takes whatever the download answers, and that code is then compiled or run
# on the build machine, next to the key the release is signed with. Two
# places are looked at:
#
#   - what is ours: the recipes of this repository's own feeds and every
#     patch under patches/. Any skipped hash there is an error;
#   - the feeds of feeds-extra.conf, as they are after patches/feeds was
#     applied. Their commit is pinned, but a recipe can still download from
#     a tag or a release that its owner may replace. A skipped hash is an
#     error when the build is going to make that package (=y or =m in
#     .config; without a .config every package counts).
#
# The fix is a patch in patches/feeds/<feed>/ that writes the real hash,
# see patches/feeds/zapret2 for one.

set -u
OWRT=${1:?usage: check-source-hashes.sh <openwrt tree> [<this repository>]}
REPO=${2:-$(cd "$(dirname "$0")/.." && pwd)}

# an assignment, not a comment: "PKG_HASH:=skip", "  HASH := skip"
ASSIGN='(PKG_)?(MIRROR_)?(HASH|MD5SUM)[[:space:]]*[:?+]?=[[:space:]]*skip[[:space:]]*$'
bad=0
err() { echo "::error::$1"; bad=1; }
LIST=$(mktemp) || exit 1
trap 'rm -f "$LIST"' EXIT

# --- ours ---
for d in awg-feed awg-proto-feed miwrt-feed luci-theme-miwrt scripts/ac2100; do
	[ -d "$REPO/$d" ] || continue
	grep -rnE "^[[:space:]]*$ASSIGN" "$REPO/$d" > "$LIST" 2>/dev/null
	while IFS= read -r l; do
		err "skipped hash in our own recipe: ${l#"$REPO"/}"
	done < "$LIST"
done
if [ -d "$REPO/patches" ]; then
	# a line the patch adds, or one it leaves as it is
	grep -rnE "^[+ ][[:space:]]*$ASSIGN" "$REPO/patches" > "$LIST" 2>/dev/null
	while IFS= read -r l; do
		err "a patch of ours leaves a hash skipped: ${l#"$REPO"/}"
	done < "$LIST"
fi

# --- the extra feeds ---
# 0 when the build makes a package of this recipe
enabled() {
	local mk=$1 name names n
	[ -f "$OWRT/.config" ] || return 0
	name=$(sed -n 's/^PKG_NAME[[:space:]]*:\{0,1\}=[[:space:]]*\([^[:space:]]*\).*$/\1/p' "$mk" | head -n 1)
	# "define Package/<name>", and the directory for recipes that leave the
	# name to luci.mk
	names=$(sed -n 's|^define Package/\([^/[:space:]]*\)[[:space:]]*$|\1|p' "$mk" |
		sed "s/\$(PKG_NAME)/$name/g; s/\${PKG_NAME}/$name/g" | sort -u)
	names="$names $(basename "$(dirname "$mk")")"
	for n in $names; do
		# a name that is still a variable cannot be looked up: count it as built
		case "$n" in *'$'*) return 0 ;; esac
		grep -q "^CONFIG_PACKAGE_$n=[ym]" "$OWRT/.config" && return 0
	done
	return 1
}

if [ -f "$REPO/feeds-extra.conf" ]; then
	while read -r feed _ || [ -n "$feed" ]; do
		case "$feed" in ''|\#*) continue ;; esac
		[ -d "$OWRT/feeds/$feed" ] || { err "feeds-extra.conf names the feed $feed, which is not in $OWRT/feeds"; continue; }
		find "$OWRT/feeds/$feed" -name .git -prune -o -type f \( -name Makefile -o -name '*.mk' \) -print > "$LIST"
		while IFS= read -r mk; do
			hit=$(grep -nE "^[[:space:]]*$ASSIGN" "$mk") || continue
			if enabled "$mk"; then
				err "feed $feed: ${mk#"$OWRT"/} downloads without a check: $(echo "$hit" | tr '\n' ' ')"
			else
				echo "feed $feed: ${mk#"$OWRT"/} has a skipped hash, but the build does not make that package"
			fi
		done < "$LIST"
	done < "$REPO/feeds-extra.conf"
fi

[ "$bad" = 0 ] || exit 1
echo "no source is downloaded with a skipped hash"
