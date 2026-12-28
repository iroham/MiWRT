#!/bin/sh
# Tests for the patches under patches/: what can be said about them without
# the sources they are for. The build applies them to OpenWrt, to the feeds,
# to the kernel and to the Wi-Fi stack, and a mistake made by hand shows there
# only after the downloads, half an hour in.
#
#   - every hunk has as many lines as its header says. This is also checked
#     one level down, for the kernel and package patches that a patch of ours
#     adds as whole files. Those it only changes (nearly all in 026 and 040)
#     cannot be checked here, since only parts of them are in it: the build
#     does that with "check-files" once our patches are applied;
#   - the kernel patch is named after the version it sets, and the hash it
#     sets belongs to that version;
#   - the routes of luci-app-commands that run a command ask for POST.
#
#   sh scripts/test-patches.sh
#   sh scripts/test-patches.sh check-files FILE...   only the line counts of these patches
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $1" >&2; cat "$TMP/out" >&2 2>/dev/null || :; exit 1; }

# hunks FILE INNERDIR: complains about every hunk whose body does not fit its
# header; the patches FILE adds as new files are written to INNERDIR
hunks() {
	awk -v inner="$2" '
	function close_hunk() {
		if (o > 0 || n > 0) { printf "%s:%d: the hunk is %d old and %d new lines short\n", FILENAME, at, o, n; bad = 1 }
		o = 0; n = 0
	}
	o <= 0 && n <= 0 {
		# patch takes such a line for text between two hunks and drops it
		if (just && $0 ~ /^[-+ ]/ && $0 !~ /^(--- |-- ?$)/) {
			printf "%s:%d: the hunk is longer than its header says\n", FILENAME, at; bad = 1
		}
		just = 0
		if ($0 ~ /^@@ -[0-9]+(,[0-9]+)? \+[0-9]+(,[0-9]+)? @@/) {
			split($2, a, ","); split($3, b, ",")
			o = (a[2] == "") ? 1 : a[2] + 0; n = (b[2] == "") ? 1 : b[2] + 0; at = FNR
		} else if ($0 ~ /^--- /) {
			fresh = ($2 == "/dev/null")
		} else if ($0 ~ /^\+\+\+ /) {
			out = ""
			if (fresh && $2 ~ /\.patch$/) { nr++; out = inner "/" nr ".patch"; print out, $2 > (inner "/names") }
		}
		next
	}
	{
		c = substr($0, 1, 1)
		if (c == " " || $0 == "") { o--; n-- }
		else if (c == "-") o--
		else if (c == "+") { n--; if (out != "") print substr($0, 2) > out }
		else if (c == "\\") next
		else { printf "%s:%d: a hunk ends before its header says\n", FILENAME, FNR; bad = 1; o = 0; n = 0; next }
		if (o < 0 || n < 0) { printf "%s:%d: the hunk is longer than its header says\n", FILENAME, at; bad = 1; o = 0; n = 0 }
		else if (o == 0 && n == 0) just = 1
	}
	# empty lines at the very end may be missing, patch puts them back
	END { if (o != n) close_hunk(); exit bad }
	' "$1"
}

if [ "${1:-}" = check-files ]; then
	shift; bad=0
	[ $# -gt 0 ] || { echo "no patches to check"; exit 1; }
	for p; do rm -rf "$TMP/inner"; mkdir "$TMP/inner"; hunks "$p" "$TMP/inner" || bad=1; done
	[ $bad = 0 ] && echo "$# patches checked"
	exit $bad
fi

# check DIR: all of the above for the patches directory DIR
check() {
	dir=$1; bad=0
	for p in $(find "$dir" -name '*.patch' | sort); do
		in="$TMP/inner"; rm -rf "$in"; mkdir -p "$in"
		hunks "$p" "$in" || bad=1
		for q in "$in"/*.patch; do
			[ -f "$q" ] || continue
			name=$(sed -n "s|^$q b/||p" "$in/names"); name=${name##*/}
			hunks "$q" "$TMP" | sed "s|^$q|${p#"$dir"/} (a patch it adds, $name)|" > "$TMP/in.out"
			[ -s "$TMP/in.out" ] && { cat "$TMP/in.out"; bad=1; }
		done
	done

	k=$(ls "$dir"/tree/*-kernel-6.18.*.patch 2>/dev/null) || k=
	[ "$(echo "$k" | grep -c .)" = 1 ] || { echo "there is not exactly one kernel patch in tree/"; return 1; }
	v=${k##*-kernel-}; v=${v%.patch}; sub=${v#6.18}
	grep -qx "+LINUX_VERSION-6.18 = $sub" "$k" || { echo "$(basename "$k") does not set Linux $v"; bad=1; }
	grep -qE "^\+LINUX_KERNEL_HASH-$v = [0-9a-f]{64}\$" "$k" || { echo "$(basename "$k") has no hash for Linux $v"; bad=1; }
	[ "$(grep -l '^+LINUX_VERSION-6.18 = ' "$dir"/tree/*.patch | wc -l)" -eq 1 ] || { echo "more than one patch sets the kernel version"; bad=1; }

	c=$(cat "$dir"/feeds/luci/*.patch 2>/dev/null | awk '
		/^\+\+\+ / { on = ($2 ~ /menu\.d\/luci-app-commands\.json$/) }
		on && /^\+[[:space:]]*"post": true/ { n++ }
		END { print n + 0 }')
	[ "$c" -ge 2 ] || { echo "luci-app-commands: the run and download routes do not ask for POST"; bad=1; }
	return $bad
}
run() { rc=0; check "$1" > "$TMP/out" 2>&1 || rc=$?; }

# --- the checks notice what they are for (stand-ins) ---
D="$TMP/p"
fresh() {
	rm -rf "$D"; mkdir -p "$D/tree" "$D/feeds/luci"
	printf '%s\n' 'Linux' '' '--- a/target/linux/generic/kernel-6.18' '+++ b/target/linux/generic/kernel-6.18' \
		'@@ -1,2 +1,2 @@' '-LINUX_VERSION-6.18 = .1' "-LINUX_KERNEL_HASH-6.18.1 = $(printf '%064d' 1)" \
		'+LINUX_VERSION-6.18 = .2' "+LINUX_KERNEL_HASH-6.18.2 = $(printf '%064d' 2)" \
		'--- /dev/null' '+++ b/target/linux/generic/hack-6.18/1-x.patch' '@@ -0,0 +1,7 @@' \
		'+--- a/x.c' '++++ b/x.c' '+@@ -1,3 +1,3 @@' '+ a' '+-b' '++c' '+ d' > "$D/tree/026-kernel-6.18.2.patch"
	printf '%s\n' '--- a/root/usr/share/luci/menu.d/luci-app-commands.json' '+++ b/root/usr/share/luci/menu.d/luci-app-commands.json' \
		'@@ -1,2 +1,4 @@' ' "function": "action_run",' '+"post": true' ' "function": "action_download",' '+"post": true' > "$D/feeds/luci/001.patch"
}
stops() { run "$D"; [ "$rc" != 0 ] || fail "$1: not noticed"; grep -q "$2" "$TMP/out" || fail "$1: the reason is not named"; }

fresh; run "$D"; [ "$rc" = 0 ] || fail "a sound set of patches is refused"
fresh; sed -i.b 's/^@@ -1,2 +1,4 @@/@@ -1,2 +1,5 @@/' "$D/feeds/luci/001.patch"; rm -f "$D"/feeds/luci/*.b
stops "hunk shorter than its header" "001.patch:3: the hunk is 0 old and 1 new lines short"
fresh; sed -i.b 's/^@@ -1,2 +1,2 @@/@@ -1,2 +1,1 @@/' "$D/tree/026-kernel-6.18.2.patch"; rm -f "$D"/tree/*.b
stops "hunk longer than its header" "longer than its header"
fresh; sed -i.b 's/^+@@ -1,3 +1,3 @@/+@@ -1,4 +1,3 @@/' "$D/tree/026-kernel-6.18.2.patch"; rm -f "$D"/tree/*.b
stops "broken hunk in a patch that is added" "a patch it adds"
fresh; mv "$D/tree/026-kernel-6.18.2.patch" "$D/tree/026-kernel-6.18.1.patch"
stops "file named after another version" "does not set Linux 6.18.1"
fresh; sed -i.b 's/^+LINUX_KERNEL_HASH-6.18.2 /+LINUX_KERNEL_HASH-6.18.1 /' "$D/tree/026-kernel-6.18.2.patch"; rm -f "$D"/tree/*.b
stops "hash of another version" "no hash for Linux 6.18.2"
fresh; sed -i.b '5,$d' "$D/feeds/luci/001.patch"; rm -f "$D"/feeds/luci/*.b
stops "commands without POST" "do not ask for POST"

# --- this repository ---
run "$ROOT/patches"; [ "$rc" = 0 ] || fail "patches/ of this repository"

echo "test-patches: ok ($(find "$ROOT/patches" -name '*.patch' | wc -l | tr -d ' ') patches, kernel $(ls "$ROOT"/patches/tree/*-kernel-6.18.*.patch | sed 's/.*-kernel-//; s/\.patch$//'))"
