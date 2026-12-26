#!/bin/sh
# be7000-docker setup: which disk it takes, and that it stops before anything is installed when there is
# no room. mount, df, apk and the rest are stand-ins.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/docker.XXXXXX")
trap 'rm -rf "$T"' EXIT HUP INT TERM
fail() { echo "FAIL: $*" >&2; cat "$T/out" >&2 2>/dev/null; exit 1; }
mkdir -p "$T/bin" "$T/mnt/a" "$T/mnt/b" "$T/overlay" "$T/etc/init.d"
# df -m DIR: the free space comes from the file "free", one "DIR MB" per line; no line, no answer
cat > "$T/bin/df" <<EOF
#!/bin/sh
mb=\$(awk -v d="\$2/" 'index(d, \$1 "/") == 1 { print \$2 }' "$T/free")
[ -n "\$mb" ] || exit 1
[ "\$1" = -T ] && { printf 'Filesystem Type\n/dev/x %s\n' "\$(awk -v d="\$2/" 'index(d, \$3 "/") == 1 { t = \$5 } END { print t }' "$T/mounts")"; exit 0; }
printf 'Filesystem 1M-blocks Used Available Use%% Mounted on\n/dev/x 9999 1 %s 1%% %s\n' "\$mb" "\$2"
EOF
cat > "$T/bin/mount" <<EOF
#!/bin/sh
[ \$# = 0 ] && { cat "$T/mounts"; exit 0; }
# overlay on a filesystem that cannot carry it
case "\$*" in *"$T/mnt/a"*) ! grep -q exfat "$T/mounts"; exit ;; esac
exit 0
EOF
printf '#!/bin/sh\necho "apk $*" >> "%s/calls"\n' "$T" > "$T/bin/apk"
printf '#!/bin/sh\necho "uci $*" >> "%s/calls"\ncase "$*" in *get*) exit 1 ;; esac\n' "$T" > "$T/bin/uci"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/umount"
printf '#!/bin/sh\nexit 0\n' > "$T/etc/init.d/dockerd"
chmod +x "$T/bin"/* "$T/etc/init.d/dockerd"
sed -e "s#/etc/init.d/dockerd#$T/etc/init.d/dockerd#g" -e "s#free_mb_of /overlay#free_mb_of $T/overlay#" -e "s#last=/overlay#last=$T/overlay#" -e "s#^	/overlay)#	$T/overlay)#" -e "s#^		/overlay)#		$T/overlay)#" \
	-e 's/^\(	cmd_firewall 0\) || true/	:/' "$ROOT/overlay-files/usr/sbin/be7000-docker" > "$T/docker"
grep -q "$T/overlay) last=$T/overlay" "$T/docker" || fail "test setup: /overlay was not redirected"
PATH="$T/bin:$PATH"; export PATH
if command -v dockerd >/dev/null; then echo "docker setup tests: SKIPPED, Docker is installed here"; exit 0; fi
# the shell this test runs in runs the program as well (BusyBox ash on the router)
SH=sh; [ -e /proc/$$/exe ] && case "$(readlink /proc/$$/exe)" in *busybox*) SH="busybox sh" ;; *dash*) SH=dash ;; esac
setup() { : > "$T/calls"; rc=0; $SH "$T/docker" setup "$@" > "$T/out" 2>&1 || rc=$?; }
said() { grep -q -- "$1" "$T/out" || fail "$2"; }
untouched() { ! grep -q '^apk add\|uci.*set\|uci.*commit' "$T/calls" || fail "$1: something was installed or set: $(cat "$T/calls")"; }
A="/dev/sda1 on $T/mnt/a type ext4 (rw)"; B="/dev/sdb1 on $T/mnt/b type ext4 (rw)"
IN="/dev/ubi1_1 on $T/overlay type ubifs (rw)"; USB="/dev/sdc1 on $T/overlay type ext4 (rw)"
mounts() { printf '/dev/root on /rom type squashfs (ro)\noverlayfs:/overlay on / type overlay (rw)\n' > "$T/mounts"; for m in "$@"; do echo "$m" >> "$T/mounts"; done; }
free() { : > "$T/free"; while [ $# -gt 0 ]; do echo "$T/$1 $2" >> "$T/free"; shift 2; done; }

mounts "$IN" "$A"; free mnt/a 5000 overlay 2000
setup; said "$T/mnt/a/docker (5000 MB free)" "a mounted disk is not found"; [ $rc = 1 ] || fail "goes ahead without --yes"; untouched "without --yes"
setup --yes; [ $rc = 0 ] || fail "setup on a good disk fails"
grep -q '^apk add dockerd docker docker-compose' "$T/calls" || fail "nothing was installed"
grep -q "data_root=$T/mnt/a/docker" "$T/calls" || fail "the disk was not set"
mounts "$IN" "$A" "$B"; free mnt/a 500 mnt/b 3000 overlay 2000
setup; said "$T/mnt/b/docker" "a full disk is taken instead of the one with room"
mounts "$IN"; free overlay 2000
setup --yes; [ $rc = 1 ] || fail "goes on without a disk"; said "No mounted disk with ext4" "no word about the missing disk"; untouched "without a disk"
mounts "$IN" "$A"; free mnt/a 500 overlay 2000
setup --yes; said "No mounted disk with ext4" "a disk that is too small is taken"; untouched "disk too small"
mounts "$USB"; free overlay 50000
setup --yes; [ $rc = 0 ] || fail "/overlay on a USB disk is not used"; grep -q "data_root=$T/overlay/docker" "$T/calls" || fail "the directory on the USB disk"
mounts "$USB" "$A"; free overlay 50000 mnt/a 4000
setup; said "$T/mnt/a/docker" "the disk with the settings is taken although another one is there"
# a disk that cannot hold Docker's layers is left alone, and one that was named stops it before anything is installed
E="/dev/sda1 on $T/mnt/a type exfat (rw)"
mounts "$IN" "$E" "$B"; free mnt/a 90000 mnt/b 3000 overlay 2000
setup; said "$T/mnt/b/docker" "an exFAT disk is suggested"
setup --data-root "$T/mnt/a/docker" --yes; [ $rc = 1 ] || fail "an exFAT disk is used"; untouched "exFAT disk"
mounts "$IN" "$E"; setup; said "cannot use exFAT" "does not say why the exFAT disk is passed over"
# the programs do not fit
mounts "$IN" "$A"; free mnt/a 5000 overlay 14
setup --yes; [ $rc = 1 ] || fail "installs into a full /overlay"; said "14 MB are free" "no word about /overlay"; untouched "/overlay too small"
setup; said "14 MB are free" "the missing room is only mentioned with --yes"
# a size nobody knows is no reason to stop
free mnt/a 5000
setup --yes; [ $rc = 0 ] || fail "stops when the size of /overlay is unknown"
# a path that was given
free mnt/a 5000 mnt/b 4000 overlay 2000
setup --data-root "$T/mnt/b/x" --yes; [ $rc = 0 ] && grep -q "data_root=$T/mnt/b/x" "$T/calls" || fail "--data-root is not used"
echo "docker setup: OK"
