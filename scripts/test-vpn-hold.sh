#!/bin/sh
# What happens to the devices on the VPN when Xray is missing, as after an update that did not keep
# the added packages: they have to wait, not go out directly. Runs the real miwrt-tunnel and
# tunnel.uc with real nftables rules, in a network namespace of its own and a temporary directory.
#
#   scripts/test-vpn-hold.sh          needs root, ucode, nft and ip
#   UCODE=path UCODE_LIB=dir           an ucode that is not installed, and its modules (*.so)
set -eu

if [ "${VPN_HOLD_NS:-}" != 1 ]; then
	VPN_HOLD_NS=1 exec unshare -n sh "$0" "$@"
fi

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
UCODE=${UCODE:-ucode}
UCODE_LIB=${UCODE_LIB:-/usr/lib/ucode}
T=$(mktemp -d "${TMPDIR:-/tmp}/vpn-hold.XXXXXX")
trap 'rm -rf "$T"' EXIT HUP INT TERM
n=0

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { n=$((n + 1)); echo "ok $n: $*"; }

mkdir -p "$T/etc/miwrt" "$T/tmp" "$T/bin" "$T/lib/miwrt"
# the paths of the router become paths in the temporary directory
for f in tunnel.uc hub.uc; do
	sed "s#/etc/miwrt#$T/etc/miwrt#g; s#/tmp/miwrt#$T/tmp/miwrt#g; s#/usr/bin/xray#$T/bin/xray#g;
		s#/etc/init.d/miwrt-tunnel#$T/bin/init#g; s#/usr/sbin/miwrt-t#$T/bin/miwrt-t#g" \
		"$ROOT/overlay-files/usr/share/ucode/miwrt/$f" > "$T/lib/miwrt/$f"
done
sed "s#/tmp/miwrt#$T/tmp/miwrt#g; s#/etc/init.d/miwrt-tunnel#$T/bin/init#g; s#/usr/bin/#$T/bin/#g" \
	"$ROOT/overlay-files/usr/sbin/miwrt-tunnel" | sed 1d > "$T/miwrt-tunnel"
# stand-ins for the router's ubus and uci, and for its package manager and service
cat > "$T/lib/ubus.uc" <<'U'
export function connect() {
	return { call: (o, m) => o == 'network.interface.lan' ? { l3_device: 'lo', 'ipv4-address': [ { address: '192.0.2.1', mask: 24 } ] } : {}, disconnect: () => null, error: () => null };
};
U
cat > "$T/lib/uci.uc" <<'U'
export function cursor() {
	return { get: () => null, get_all: () => null, foreach: () => null, load: () => null, unload: () => null, set: () => null, 'delete': () => null, commit: () => null };
};
U
cat > "$T/lib/digest.uc" <<'U'
export function sha256(s) { return sprintf('%064x', length(s)); };
export function md5(s) { return sprintf('%032x', length(s)); };
U
printf '#!/bin/sh\necho "$1" >> %s/init.log\n[ "$1" != running ]\n' "$T" > "$T/bin/init"
printf '#!/bin/sh\n[ "$1" = del ] && rm -f %s/bin/xray\nexit 0\n' "$T" > "$T/bin/apk"
printf '#!/bin/sh\necho "Xray 26.1.1 (test)"\n' > "$T/xray"
chmod +x "$T/bin/init" "$T/bin/apk" "$T/xray"
PATH="$T/bin:$PATH"; export PATH

tool() { "$UCODE" -L "$T/lib/*.uc" -L "$UCODE_LIB/*.so" "$T/miwrt-tunnel" "$@"; }
tick() { "$UCODE" -L "$T/lib/*.uc" -L "$UCODE_LIB/*.so" -e "import { tick } from 'miwrt.tunnel'; tick();"; sleep 1; }
rules() { nft list table inet miwrt_tunnel >/dev/null 2>&1; }
route() { ip rule show | grep -q fwmark; }
engine() { if [ "$1" = yes ]; then cp "$T/xray" "$T/bin/xray"; else rm -f "$T/bin/xray"; fi; }
alerts() { grep -c 'The VPN needs Xray' "$T/etc/miwrt/alerts.jsonl" 2>/dev/null || true; }
restarts() { grep -c '^restart' "$T/init.log" 2>/dev/null || true; }
conf() { # enabled, link
	cat > "$T/etc/miwrt/tunnel.json" <<J
{ "enabled": $1, "who": "all", "server": "a1", "devices": [], "link": $2, "servers": [ { "id": "a1", "name": "Test",
  "proto": "vless", "host": "198.51.100.7", "port": 443, "uuid": "00000000-0000-4000-8000-000000000000", "net": "tcp", "security": "none" } ] }
J
}
LINK='{ "role": "client", "peer_name": "Other" }'

ip link set lo up

conf false null
"$UCODE" -L "$T/lib/*.uc" -L "$UCODE_LIB/*.so" -e "import * as t from 'miwrt.tunnel'; exit(0);" || fail "tunnel.uc does not load"
tool nonsense >/dev/null 2>&1 && rc=0 || rc=$?
[ $rc = 2 ] || fail "miwrt-tunnel does not load"

engine no; conf true null
tool prepare 2>/dev/null && fail "prepare says there is something to run without Xray"
rules && route || fail "VPN on, Xray missing: no rules, the devices go out directly"
[ -e "$T/tmp/miwrt/tunnel-held" ] || fail "the wait is not noted"
[ "$(alerts)" = 1 ] || fail "no message about the missing Xray"
pass "VPN on, Xray missing: the devices wait, one message"

[ "$(tool engine-wanted)" = miwrt-xray-xz ] || fail "the package to install is not named"
tool prepare 2>/dev/null || true
[ "$(alerts)" = 1 ] || fail "the message comes again and again"
pass "a second start does not repeat the message"

tool cleanup; rules && route || fail "stopping the service opened the way"
pass "stopping the service keeps the rules"

nft delete table inet miwrt_tunnel; tool net; rules || fail "a network change does not put the rules back"
pass "a network change puts the rules back"

: > "$T/init.log"; tick; [ "$(restarts)" = 0 ] || fail "the pass restarts the service although Xray is missing"
engine yes; tick; [ "$(restarts)" = 1 ] || fail "Xray is back but the VPN is not started"
tick; [ "$(restarts)" = 1 ] || fail "the VPN is started twice"
pass "Xray back: the 30 s pass starts the VPN once"

engine no; tool prepare 2>/dev/null || true; engine yes
tool prepare || fail "Xray is there but prepare does not run"
tool engine-wanted && fail "Xray is there and asked for again"
rules && [ ! -e "$T/tmp/miwrt/tunnel-held" ] || fail "with Xray: the rules or the note are wrong"
pass "Xray there: the VPN starts as before and the note is gone"

engine no; conf false null; tool prepare 2>/dev/null && fail "prepare runs with the VPN off"
tool engine-wanted && fail "VPN off, and Xray would be installed"
! rules && ! route || fail "VPN off, Xray missing: the rules are still there"
[ ! -e "$T/tmp/miwrt/tunnel-held" ] || fail "VPN off: the note is still there"
pass "VPN switched off without Xray: the devices go out directly"

conf false "$LINK"; tool prepare 2>/dev/null && fail "prepare runs without Xray"
! rules || fail "only a router link: the devices are held"
pass "only a router link, no Xray: nothing is held"

# an nft that refuses the transparent proxy, then one that refuses everything
NFT=$(command -v nft)
cat > "$T/bin/nft" <<N
#!/bin/sh
if [ "\$1" = -f ]; then
	[ -e "$T/refuse-all" ] && { echo "refused"; exit 1; }
	grep -q tproxy "\$2" && { echo "no tproxy"; exit 1; }
fi
exec "$NFT" "\$@"
N
chmod +x "$T/bin/nft"
for e in no yes; do
	engine $e; conf true null; nft delete table inet miwrt_tunnel 2>/dev/null || true
	tool prepare 2>/dev/null && fail "prepare: Xray starts without its rules (Xray $e)"
	rules || fail "no transparent proxy: the devices go out directly (Xray $e)"
	nft list table inet miwrt_tunnel | grep -q 'meta nfproto ipv4 meta l4proto { tcp, udp } drop' || fail "no transparent proxy: the devices are not held (Xray $e)"
done
pass "without the kernel's transparent proxy the devices wait as well"
: > "$T/refuse-all"; rm -f "$T/etc/miwrt/alerts.jsonl"; engine yes; tool prepare 2>/dev/null && fail "prepare without rules"
grep -q 'go out directly' "$T/etc/miwrt/alerts.jsonl" || fail "no rules at all: the message does not say so"
rm -f "$T/bin/nft" "$T/refuse-all"
pass "no rules at all: the message says that the devices go out directly"

engine yes; conf true null; tool prepare || fail "prepare"
printf '#!/bin/sh\n[ "$1" != del ]\n' > "$T/bin/apk"; : > "$T/init.log"
tool engine-remove 2>/dev/null && fail "a failed removal is reported as done"; sleep 1
grep -Eq '^(re)?start' "$T/init.log" || fail "Xray could not be removed: the VPN is not started again"
pass "Xray could not be removed: the VPN comes back"
printf '#!/bin/sh\n[ "$1" = del ] && rm -f %s/bin/xray\nexit 0\n' "$T" > "$T/bin/apk"
tool prepare || fail "prepare"
tool engine-remove; ! rules && ! route || fail "Xray removed by the user: the rules are still there"
grep -q '"enabled": *false' "$T/etc/miwrt/tunnel.json" || fail "Xray removed by the user: the VPN is still on"
pass "Xray removed by the user: the VPN is off and the way is open"

echo "vpn hold: $n checks passed"
