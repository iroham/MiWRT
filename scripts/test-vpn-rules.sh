#!/bin/sh
# What the VPN and the router link let through, and what a login that may only read gets to see.
# Runs the real tunnel.uc, tailscale.uc, miwrt-tunnel and the web interface's rpcd objects with real
# nftables rules and interfaces, in a network namespace of its own and a temporary directory.
#
#   - a router link uses only private home networks of the other router that meet none of this
#     router's own, when a code is pasted and when the stored link is read
#   - a device on the VPN sends nothing beside the tunnel, ping included
#   - open connections of a device end when it is put on the VPN or taken off it, once, and the
#     router copes without the conntrack tool
#   - subscriptions: https only, through the VPN first, and the server in use is never swapped
#   - the link's codes, the Tailscale sign-in address and the stored passwords come only from calls
#     that need the right to change settings
#
#   scripts/test-vpn-rules.sh         needs root, ucode, nft and ip
#   UCODE=path UCODE_LIB=dir          an ucode that is not installed, and its modules (*.so)
#   CONNTRACK=path                    a real conntrack tool: then a real offloaded connection is cut
set -eu

if [ "${VPN_RULES_NS:-}" != 1 ]; then
	VPN_RULES_NS=1 exec unshare -n sh "$0" "$@"
fi

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
UCODE=${UCODE:-ucode}
UCODE_LIB=${UCODE_LIB:-/usr/lib/ucode}
T=$(mktemp -d "${TMPDIR:-/tmp}/vpn-rules.XXXXXX")
PIDS=
trap '[ -z "$PIDS" ] || kill $PIDS 2>/dev/null; rm -rf "$T"' EXIT HUP INT TERM
n=0

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { n=$((n + 1)); echo "ok $n: $*"; }

OV=$ROOT/overlay-files
mkdir -p "$T/etc/miwrt" "$T/tmp" "$T/bin" "$T/lib/miwrt" "$T/lib/luci"
# the paths of the router become paths in the temporary directory
for f in "$OV"/usr/share/ucode/miwrt/*.uc; do
	sed "s#/etc/miwrt#$T/etc/miwrt#g; s#/tmp/miwrt#$T/tmp/miwrt#g; s#/usr/bin/xray#$T/bin/xray#g;
		s#/etc/init.d/miwrt-tunnel#$T/bin/init#g; s#/etc/init.d/tailscale#$T/bin/init#g;
		s#/usr/sbin/tailscale#$T/bin/tailscale#g; s#/usr/sbin/miwrt-t#$T/bin/miwrt-t#g" "$f" > "$T/lib/miwrt/$(basename "$f")"
done
sed "s#/tmp/miwrt#$T/tmp/miwrt#g; s#/etc/init.d/miwrt-tunnel#$T/bin/init#g; s#/usr/bin/#$T/bin/#g" \
	"$OV/usr/sbin/miwrt-tunnel" | sed 1d > "$T/miwrt-tunnel"
# the rpcd objects as modules, so that their methods can be called as rpcd calls them
sed 's/^return {/export default {/' "$OV/usr/share/rpcd/ucode/miwrt-vpn" > "$T/lib/rpcd_vpn.uc"
sed 's/^return {/export default {/' "$OV/usr/share/rpcd/ucode/miwrt-setup" > "$T/lib/rpcd_setup.uc"

# stand-ins for the router's ubus and uci, and for its tools
cat > "$T/lib/ubus.uc" <<U
import { access } from 'fs';
export function connect() {
	return { call: (o, m) => {
		if (o == 'network.interface.lan') return { l3_device: 'lan0', 'ipv4-address': [ { address: '192.168.1.1', mask: 24 } ] };
		if (o == 'service' && access('$T/running')) return { 'miwrt-tunnel': { instances: { a: { running: true } } } };
		return {};
	}, disconnect: () => null, error: () => null };
};
U
cat > "$T/lib/uci.uc" <<'U'
const D = {
	tailscale: { settings: { '.type': 'tailscale', enabled: '1' } },
	network: { wan: { '.type': 'interface', proto: 'pppoe', username: 'user', password: 'provider-secret-1' },
		lan: { '.type': 'interface', ipaddr: '192.168.1.1', netmask: '255.255.255.0' } },
	wireless: { radio0: { '.type': 'wifi-device', band: '2g', country: 'DE' },
		w0: { '.type': 'wifi-iface', device: 'radio0', mode: 'ap', network: 'lan', ssid: 'Home', key: 'wifi-secret-1', encryption: 'sae-mixed' },
		miwrt_guest_0: { '.type': 'wifi-iface', device: 'radio0', mode: 'ap', network: 'guest', ssid: 'Guests', key: 'guest-secret-1' },
		miwrt_iot_0: { '.type': 'wifi-iface', device: 'radio0', mode: 'ap', network: 'iot', ssid: 'Things', key: 'iot-secret-1' } }
};
function sec(a, b) { let s = D[a]?.[b]; return s ? { ...s, '.name': b } : null; }
export function cursor() {
	return { get: (a, b, c) => c == null ? D[a]?.[b]?.['.type'] : D[a]?.[b]?.[c], get_all: (a, b) => sec(a, b),
		foreach: (a, t, fn) => { for (let k in keys(D[a] ?? {})) if (D[a][k]['.type'] == t && fn(sec(a, k)) === false) break; },
		load: () => null, unload: () => null, set: () => null, 'delete': () => null, commit: () => null };
};
U
cat > "$T/lib/digest.uc" <<'U'
export function sha256(s) { return sprintf('%064x', length(s)); };
export function md5(s) { return sprintf('%032x', length(s)); };
U
echo 'export default {};' > "$T/lib/luci/zoneinfo.uc"
printf '#!/bin/sh\necho "$1" >> %s/init.log\n[ "$1" != running ]\n' "$T" > "$T/bin/init"
printf '#!/bin/sh\necho "Xray 26.1.1 (test)"\n' > "$T/bin/xray"
printf '#!/bin/sh\necho "$*" >> %s/log\n' "$T" > "$T/bin/logger"
printf '#!/bin/sh\necho "$*" >> %s/ct.log\n' "$T" > "$T/conntrack"
AUTH=https://login.tailscale.example/a/1a2b3c4d5e6f
printf '#!/bin/sh\necho %s\n' "'{ \"BackendState\": \"NeedsLogin\", \"AuthURL\": \"$AUTH\", \"Peer\": {} }'" > "$T/bin/tailscale"
# curl: the answer of the subscription server, or a failure on the way named by a file
cat > "$T/bin/curl" <<C
#!/bin/sh
echo "\$*" >> $T/curl.log
out=; via=direct
while [ \$# -gt 0 ]; do case \$1 in -o) out=\$2; shift;; -x) via=tunnel; shift;; -K) ls -l \$2 | cut -c1-10 > $T/url; cat \$2 >> $T/url; shift;; esac; shift; done
[ -e $T/curl-fail-\$via ] && exit 7
[ -n "\$out" ] && cp $T/answer "\$out"
exit 0
C
chmod +x "$T"/bin/* "$T/conntrack"
PATH="$T/bin:$PATH"; export PATH

uc() { "$UCODE" -L "$T/lib/*.uc" -L "$UCODE_LIB/*.so" -e "$1"; }
tool() { "$UCODE" -L "$T/lib/*.uc" -L "$UCODE_LIB/*.so" "$T/miwrt-tunnel" "$@"; }
ct() { if [ "$1" = yes ]; then cp "$T/conntrack" "$T/bin/conntrack"; else rm -f "$T/bin/conntrack"; fi; }
settle() { sleep 1; }   # what a change starts in the background (the service's restart) has run

U1=11111111-1111-4111-8111-111111111111; U2=22222222-2222-4222-8222-222222222222
U3=33333333-3333-4333-8333-333333333333; U4=44444444-4444-4444-8444-444444444444
KEY=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
PEER="\"peer\": { \"host\": \"198.51.100.7\", \"port\": 443, \"sni\": \"www.microsoft.com\", \"pbk\": \"$KEY\", \"sid\": \"ab12cd34\" }"
SRV() { echo "{ \"id\": \"$1\", \"name\": \"$1\", \"proto\": \"vless\", \"host\": \"$2\", \"port\": 443, \"uuid\": \"$U1\", \"net\": \"raw\", \"security\": \"none\", \"source\": \"${3:-manual}\" }"; }
conf() { # enabled, who, devices, link, [servers], [subscriptions]
	cat > "$T/etc/miwrt/tunnel.json" <<J
{ "enabled": $1, "who": "$2", "server": "a1", "devices": $3, "link": $4, "dns": true, "country": "",
  "servers": ${5:-[ $(SRV a1 198.51.100.7) ]}, "subscriptions": ${6:-[]} }
J
}
inside() { echo "{ \"role\": \"inside\", \"meet\": null, \"name\": \"Home\", \"peer_name\": \"Abroad\", \"share_lan\": false, \"internet\": true,
	\"lans\": [ \"192.168.1.0/24\" ], \"peer_lans\": $1, \"ids\": { \"in_rev\": \"$U1\", \"in_use\": \"$U2\" }, $PEER }"; }
EXIT="{ \"role\": \"exit\", \"meet\": \"relay\", \"name\": \"Abroad\", \"peer_name\": null, \"share_lan\": true, \"lans\": [ \"192.168.1.0/24\" ], \"peer_lans\": [],
	\"ids\": { \"exit_rev\": \"$U3\", \"exit_use\": \"$U4\", \"in_rev\": \"$U1\", \"in_use\": \"$U2\" }, \"relay\": { \"priv\": \"$KEY\", \"target\": \"www.microsoft.com\" }, $PEER }"

# ---- the networks: home (lan0) with two devices, guest, and the internet side ----
# With nsenter the two devices' side and the internet are namespaces of their own, so that real
# packets cross the router; without it lan0 is a plain interface and those checks are left out.
M1=02:00:00:00:00:10; M2=02:00:00:00:00:11
ip link set lo up
PACKETS=no
if command -v nsenter >/dev/null 2>&1 && command -v ping >/dev/null 2>&1 &&
	ip link add lan0 type veth peer name d0 2>/dev/null && ip link add wan0 type veth peer name n0 2>/dev/null; then
	unshare -n sleep 900 & DEV=$!
	unshare -n sleep 900 & NET=$!
	PIDS="$DEV $NET"
	sleep 1
	dev() { nsenter -t "$DEV" -n "$@"; }
	net() { nsenter -t "$NET" -n "$@"; }
	if ip link set d0 netns "$DEV" 2>/dev/null && ip link set n0 netns "$NET" 2>/dev/null &&
		echo 1 2>/dev/null > /proc/sys/net/ipv4/ip_forward; then
		dev ip link set lo up; dev ip link set d0 address $M1; dev ip addr add 192.168.1.10/24 dev d0; dev ip link set d0 up
		dev ip route add default via 192.168.1.1
		net ip link set lo up; net ip addr add 198.51.100.7/24 dev n0; net ip link set n0 up
		net ip addr add 10.9.9.9/32 dev lo; net ip route add 192.168.1.0/24 via 198.51.100.1
		PACKETS=yes
	fi
else
	ip link add lan0 type dummy
	ip link add wan0 type dummy
fi
ip addr add 192.168.1.1/24 dev lan0; ip link set lan0 up
ip addr add 198.51.100.1/24 dev wan0; ip link set wan0 up
ip link add guest0 type dummy; ip addr add 192.168.50.1/24 dev guest0; ip link set guest0 up
[ $PACKETS = no ] || ip route add 10.9.9.9 via 198.51.100.7
[ $PACKETS = yes ] || ip neigh replace 192.168.1.10 lladdr $M1 dev lan0 nud permanent
ip neigh replace 192.168.1.11 lladdr $M2 dev lan0 nud permanent
# what ends the connections of the first device, of the second, of both
E1="-D -f ipv4 -s 192.168.1.10;"; E2="-D -f ipv4 -s 192.168.1.11;"
if ip -6 neigh replace 2001:db8::11 lladdr $M2 dev lan0 nud permanent 2>/dev/null; then
	E2="$E2-D -f ipv6 -s 2001:db8::11;"
	ip -6 neigh replace fe80::11 lladdr $M2 dev lan0 nud permanent
fi
dping() { dev ping -c 1 -W 3 "$1" >/dev/null 2>&1; }
[ $PACKETS = no ] || dping 192.168.1.1 || true   # the router learns the device's address

conf false all '[]' null
uc "import * as t from 'miwrt.tunnel'; import * as ts from 'miwrt.tailscale'; import * as s from 'miwrt.setup'; exit(0);" || fail "the modules do not load"

# ---- router link: which networks of the other router are taken ----

uc "import { cidr_ok } from 'miwrt.tunnel';
for (let c in [ '192.168.2.0/24', '10.0.0.0/8', '172.16.0.0/12', '172.31.255.0/24', '10.1.2.3/32' ])
	if (!cidr_ok(c)) { print('refused: ', c, '\n'); exit(1); }
for (let c in [ '8.8.8.0/24', '1.1.1.1/32', '0.0.0.0/8', '100.64.0.0/10', '127.0.0.0/8', '169.254.0.0/16', '172.32.0.0/16', '172.0.0.0/8',
		'192.0.0.0/8', '192.168.2.5/24', '010.0.0.0/8', '10.0.0.0/7', '10.0.0.0/33', '10.0.0.0', 5, null, [ '10.0.0.0/8' ] ])
	if (cidr_ok(c)) { print('accepted: ', c, '\n'); exit(1); }" || fail "the check of a network is wrong"
pass "only private home networks count as a network of the other router"

# a link stored by an older version: a public range, one that this router's guest network uses, a good one
conf false all '[]' "$(inside '[ "8.8.8.0/24", "192.168.7.0/24", "192.168.50.0/24", "1.1.1.1/32" ]')"
tool prepare || fail "prepare with a stored link"
set4=$(nft list set inet miwrt_tunnel peer4)
echo "$set4" | grep -q '192\.168\.7\.0/24' || fail "stored link: the good network is not used"
for bad in '8\.8\.8\.' '1\.1\.1\.1' '192\.168\.50\.'; do
	echo "$set4" | grep -q "$bad" && fail "stored link: $bad is sent to the other router (firewall)"
	grep -q "$bad" "$T/tmp/miwrt/tunnel/config.json" && fail "stored link: $bad is sent to the other router (Xray)"
done
grep -q '"192.168.7.0/24"' "$T/tmp/miwrt/tunnel/config.json" || fail "stored link: the good network is missing in Xray's settings"
grep -q '8\.8\.8\.0/24' "$T/log" && grep -q '192\.168\.50\.0/24.*192\.168\.50\.0/24' "$T/log" || fail "stored link: the refused networks are not named in the log"
uc "import * as t from 'miwrt.tunnel'; exit(join(',', t.link_state().link.peer_lans) == '192.168.7.0/24' ? 0 : 1);" || fail "stored link: the page shows networks that are not used"
pass "a stored link: public ranges and this router's own networks are left out and named in the log"

# a network of this router comes up and goes while the link runs (the internet side after a power cut)
peer4() { nft list set inet miwrt_tunnel peer4 | tr -d ' \t\n' | sed -n 's/.*elements={\([^}]*\)}.*/\1/p' | tr ',' '\n' | sort | tr '\n' ',' | sed 's/,$//'; }
xray4() { grep -o '"192\.168\.[0-9.]*/24"\|"10\.[0-9.]*/[0-9]*"' "$T/tmp/miwrt/tunnel/config.json" | tr -d '"' | grep -vx '10.0.0.0/8' | sort -u | tr '\n' ',' | sed 's/,$//'; }
restarts() { settle; grep -c '^restart$' "$T/init.log" 2>/dev/null || true; }
same() { [ "$(peer4)" = "$1" ] && [ "$(xray4)" = "$1" ] || fail "$2: the rules send $(peer4), Xray $(xray4), expected $1"; }
conf false all '[]' "$(inside '[ "192.168.0.0/24", "192.168.7.0/24" ]')"
tool prepare || fail "prepare"; : > "$T/running"; : > "$T/init.log"
same 192.168.0.0/24,192.168.7.0/24 "before"
tool peers; [ "$(restarts)" = 0 ] || fail "a restart although nothing changed"
ip addr add 192.168.0.2/24 dev guest0
tool paused; [ "$(peer4)" = 192.168.7.0/24 ] || fail "rules loaded again send this router's new network to the other one"
tool peers; [ "$(restarts)" = 1 ] || fail "no restart after a network of this router came up that the link was using"
tool peers; [ "$(restarts)" = 1 ] || fail "a second restart for the same network"
tool prepare; same 192.168.7.0/24 "after the network came up"
ip addr del 192.168.0.2/24 dev guest0
tool paused; [ "$(peer4)" = 192.168.7.0/24 ] || fail "rules loaded again send a network into the link that Xray was not given"
tool peers; tool peers; [ "$(restarts)" = 1 ] || fail "a network that was gone for a moment restarts the VPN"
touch -d '2020-01-01 00:00:00' "$T/tmp/miwrt/tunnel-peers.more"
tool peers; [ "$(restarts)" = 2 ] || fail "a network that is free again does not come back"
tool prepare; same 192.168.0.0/24,192.168.7.0/24 "after the network was gone for good"
# networks this router only has a route to count too, but not a provider's route for a whole private range
conf false all '[]' "$(inside '[ "10.8.0.0/24", "10.20.0.0/16", "192.168.7.0/24" ]')"
ip route add 10.8.0.0/24 dev guest0 table 52; ip route add 10.0.0.0/8 dev guest0
tool prepare; same 10.20.0.0/16,192.168.7.0/24 "with routes"
ip route del 10.8.0.0/24 table 52; ip route del 10.0.0.0/8 dev guest0
# nor a single address (the far end of a dial-up line, a gateway) for the whole network around it
ip route add 192.168.0.0/16 dev guest0; ip addr add 100.64.5.7 peer 10.20.0.1/32 dev guest0; ip route add 192.168.7.1 dev guest0
tool prepare; same 10.20.0.0/16,10.8.0.0/24,192.168.7.0/24 "with a provider's routes"
ip route del 192.168.0.0/16 dev guest0; ip addr del 100.64.5.7 peer 10.20.0.1/32 dev guest0; ip route del 192.168.7.1 dev guest0
# three callers at the same moment: one restart
conf false all '[]' "$(inside '[ "192.168.0.0/24", "192.168.7.0/24" ]')"; tool prepare; : > "$T/init.log"
ip addr add 192.168.0.2/24 dev guest0; tool peers & a=$!; tool peers & b=$!; tool peers; wait $a $b
[ "$(restarts)" = 1 ] || fail "three callers at once restart the VPN $(restarts) times"
ip addr del 192.168.0.2/24 dev guest0
rm -f "$T/running" "$T/tmp/miwrt/tunnel-peers"
pass "a network of this router that comes or goes while the link runs: rules and Xray follow together"

conf false all '[]' null
uc "import * as t from 'miwrt.tunnel';
let code = (lans) => 'miwrt-link:' + b64enc(sprintf('%J', { v: 1, h: '198.51.100.7', p: 443, sni: 'www.microsoft.com', pbk: '$KEY', sid: 'ab12cd34', r: '$U1', u: '$U2', n: 'Abroad', lans }));
let no = (what, lans, word) => { let r = t.link_action({ action: 'join', code: code(lans) });
	if (type(r) != 'string' || index(r, word) < 0 || t.conf().link) { print(what, ': ', r, '\n'); exit(1); } };
no('public range', [ '192.168.7.0/24', '8.8.8.0/24' ], '8.8.8.0/24');
no('single public address', [ '1.1.1.1/32' ], '1.1.1.1/32');
no('not a network', [ { a: 1 } ], 'not a private home network');
let r = t.link_action({ action: 'join', code: code([ '192.168.7.0/24', '192.168.50.0/24' ]) });
if (r != null) { print('good code refused: ', r, '\n'); exit(1); }
if (join(',', t.link_state().link.peer_lans) != '192.168.7.0/24') { print('used: ', t.link_state().link.peer_lans, '\n'); exit(1); }
// the same link's code again, now with a public range
r = t.link_action({ action: 'join', code: code([ '9.9.9.0/24' ]) });
if (type(r) != 'string' || index(r, '9.9.9.0/24') < 0 || join(',', t.link_state().link.peer_lans) != '192.168.7.0/24') { print('second code: ', r, '\n'); exit(1); }
" || fail "joining a link"
settle
pass "a link code with a public range is refused and names it; a private one is taken"

conf false all '[]' "$EXIT"
uc "import * as t from 'miwrt.tunnel';
let code = (lans) => 'miwrt-link-answer:' + b64enc(sprintf('%J', { v: 1, n: 'Home', lans }));
let no = (what, lans, word) => { let r = t.link_action({ action: 'answer', code: code(lans) });
	if (type(r) != 'string' || index(r, word) < 0 || length(t.conf().link.peer_lans)) { print(what, ': ', r, '\n'); exit(1); } };
no('public range', [ '203.0.113.0/24' ], '203.0.113.0/24');
no('the guest network here', [ '192.168.50.0/24' ], '192.168.50.0/24');
no('the internet side here', [ '198.51.100.0/24' ], '198.51.100.0/24');
no('the home network here', [ '192.168.1.0/24' ], '192.168.1.0/24');
let r = t.link_action({ action: 'answer', code: code([ '192.168.9.0/24' ]) });
if (r != null || join(',', t.link_state().link.peer_lans) != '192.168.9.0/24') { print('good answer: ', r, '\n'); exit(1); }
" || fail "taking an answer code"
settle
pass "an answer code: the same checks, and this router's guest network is not given away"

# ---- a device on the VPN sends nothing beside the tunnel ----

ct yes
conf false all '[]' "$(inside '[ "192.168.7.0/24" ]')"; tool prepare || fail "prepare"
nft list table inet miwrt_tunnel | grep -q 'nfproto ipv4.*drop' && fail "VPN off: IPv4 of the devices is dropped"
pass "VPN off (only a link): nothing of the devices is dropped"

conf true all '[]' null; tool prepare || fail "prepare with the VPN on"
rules=$(nft list table inet miwrt_tunnel)
echo "$rules" | grep -q 'meta nfproto ipv4 fib daddr type != local drop' || fail "VPN on: other IPv4 protocols than TCP and UDP pass beside the tunnel"
echo "$rules" | awk '/@private4 return/ { p = NR } /tproxy ip to :12370 accept/ && /nfproto ipv4/ { x = NR } /fib daddr type != local drop/ { d = NR } END { exit !(p && x && d && p < x && x < d) }' ||
	fail "the drop is not after the rules for private networks and the transparent proxy"
pass "VPN on: IPv4 that Xray cannot carry is dropped, after the rule for private networks"

if [ $PACKETS = yes ]; then
	conf false all '[]' null; tool prepare 2>/dev/null || true
	if dping 198.51.100.7; then
		conf true all '[]' null; tool prepare || fail "prepare"
		dping 198.51.100.7 && fail "a ping from a device on the VPN goes out directly"
		dping 192.168.1.1 || fail "a device on the VPN cannot ping the router"
		dping 10.9.9.9 || fail "a device on the VPN cannot ping a private network"
		dping 198.51.100.1 || fail "a device on the VPN cannot ping the router's public address"
		conf true selected "[ \"$M2\" ]" null; tool prepare || fail "prepare"
		dping 198.51.100.7 || fail "a device that is not on the VPN cannot ping the internet"
		pass "real packets: ping to the internet is dropped only for a device on the VPN; router and private networks answer"
	else
		echo "skipped: no packets cross the test networks here"
	fi
else
	echo "skipped: the checks with real packets (they need nsenter, ping and the right to make interfaces)"
fi

# ---- open connections end when a device is put on the VPN or taken off it ----

ended() { sort "$T/ct.log" 2>/dev/null | tr '\n' ';'; }
again() { : > "$T/ct.log"; }
conf false all '[]' null; tool prepare 2>/dev/null || true; rm -f "$T/tmp/miwrt/tunnel-taken.json"; again
conf true selected "[ \"$M2\" ]" null; tool prepare || fail "prepare"
[ "$(ended)" = "$E2" ] || fail "device put on the VPN: its connections do not end, or others do: $(ended)"
pass "a device is put on the VPN: its connections end (IPv4 and IPv6), nobody else's"

again; tool prepare || fail "prepare"; tool net; tool paused; tool cleanup
[ -z "$(ended)" ] || fail "rules loaded again without a change: connections end: $(ended)"
pass "the rules loaded again without a change: no connection ends"

again; conf true selected "[ \"$M2\", \"$M1\" ]" null; tool prepare || fail "prepare"
[ "$(ended)" = "$E1" ] || fail "second device added: $(ended)"
again; conf true except "[ \"$M2\", \"$M1\" ]" null; tool prepare || fail "prepare"
[ "$(ended)" = "$E1$E2" ] || fail "both devices taken off: $(ended)"
again; conf true all '[]' null; tool prepare || fail "prepare"
[ "$(ended)" = "$E1$E2" ] || fail "VPN for all: $(ended)"
again; conf false all '[]' null; tool prepare 2>/dev/null && fail "prepare with the VPN off"
[ "$(ended)" = "$E1$E2" ] || fail "VPN switched off: $(ended)"
pass "only the devices a change is about lose their connections, also when the VPN is switched off"

# the devices wait for a missing Xray: the same
again; rm -f "$T/bin/xray"; conf true selected "[ \"$M2\" ]" null; tool prepare 2>/dev/null && fail "prepare without Xray"
[ "$(ended)" = "$E2" ] || fail "the wait for Xray starts: $(ended)"
printf '#!/bin/sh\necho "Xray 26.1.1 (test)"\n' > "$T/bin/xray"; chmod +x "$T/bin/xray"
pass "the wait for a missing Xray starts: the held device's connections end"

# without the tool (an image from before it was added): the rules still load, the log says what is missing
conf false all '[]' null; tool prepare 2>/dev/null || true
ct no; : > "$T/log"; conf true all '[]' null
if command -v conntrack >/dev/null 2>&1; then
	echo "skipped: the VPN without the conntrack tool (this machine has one)"
else
	tool prepare || fail "without conntrack the VPN does not start"
	nft list table inet miwrt_tunnel | grep -q 'tproxy' || fail "without conntrack the rules are missing"
	grep -q 'conntrack is not installed' "$T/log" || fail "without conntrack nothing is said in the log"
	pass "without the conntrack tool the VPN starts as before and the log says so"
fi
ct yes

# A real connection in the firewall's flow table, as with flow offloading: it must stop when its
# device is put on the VPN. Needs a real conntrack tool, ucode's socket module and a kernel with flow tables.
flowtable() {
	nft delete table inet vpntest 2>/dev/null || true
	nft add table inet vpntest && nft add flowtable inet vpntest ft '{ hook ingress priority 0; devices = { lan0, wan0 }; }' &&
		nft add chain inet vpntest across '{ type filter hook forward priority 0; }' &&
		nft add rule inet vpntest across meta l4proto '{ tcp, udp }' flow add @ft
}
offloaded() { "$CONNTRACK" -L 2>/dev/null | grep -q OFFLOAD; }
REAL=no
if [ $PACKETS = yes ] && [ -n "${CONNTRACK:-}" ] && [ -e "$UCODE_LIB/socket.so" ]; then
	printf '#!/bin/sh\nexec %s "$@"\n' "$CONNTRACK" > "$T/bin/conntrack"; chmod +x "$T/bin/conntrack"
	conf false all '[]' null; tool prepare 2>/dev/null || true
	if flowtable 2>/dev/null || flowtable 2>/dev/null; then
		# (nsenter by name, not through net and dev: the number noted has to be the program's own)
		nsenter -t "$NET" -n "$UCODE" -L "$UCODE_LIB/*.so" -e "import * as s from 'socket'; import { open } from 'fs';
			let l = s.listen('198.51.100.7', 5000), c = l.accept(), f = open('$T/got', 'w');
			for (let d = c.recv(64); length(d); d = c.recv(64)) { f.write(d); f.flush(); }" &
		PIDS="$PIDS $!"
		sleep 1
		nsenter -t "$DEV" -n "$UCODE" -L "$UCODE_LIB/*.so" -e "import * as s from 'socket';
			let c = s.connect('198.51.100.7', 5000); for (let i = 0; i < 400; i++) { c.send('x'); system('sleep 0.05 2>/dev/null || sleep 1'); }" &
		PIDS="$PIDS $!"
		sleep 3
		! offloaded || REAL=yes
	fi
fi
if [ $REAL = yes ]; then
	conf true all '[]' null; tool prepare || fail "prepare"
	sleep 3; a=$(wc -c < "$T/got"); sleep 3; b=$(wc -c < "$T/got")
	[ "$a" -gt 0 ] && [ "$a" = "$b" ] || fail "an offloaded connection goes on beside the VPN ($a, then $b bytes)"
	pass "a real offloaded connection stops when its device is put on the VPN"
else
	echo "skipped: cutting a real offloaded connection (it needs CONNTRACK set to a real conntrack tool and a kernel with flow tables)"
fi
nft delete table inet vpntest 2>/dev/null || true
cp "$T/conntrack" "$T/bin/conntrack"

# ---- subscriptions ----

A="vless://$U1@a.example.net:443?security=none&type=tcp#A"
B="vless://$U2@b.example.net:443?security=none&type=tcp#B"
C="vless://$U3@c.example.net:443?security=none&type=tcp#C"
sub() { uc "import * as t from 'miwrt.tunnel'; let r = t.subs_action($1); if (type(r) == 'string') { print(r, '\n'); exit(1); }"; }
got() { uc "import * as t from 'miwrt.tunnel'; let c = t.conf(); print($1, '\n');"; }
conf false all '[]' null '[]'
printf '%s\n%s\n' "$A" "$B" > "$T/answer"
sub "{ action: 'add', url: 'http://subs.example.net/list' }" >/dev/null && fail "a subscription over plain http is taken"
[ ! -e "$T/curl.log" ] || fail "a plain http address is fetched"
sub "{ action: 'add', url: 'https://subs.example.net/list' }" || fail "an https subscription is refused"
grep -q -- '--proto =https --proto-redir =https' "$T/curl.log" || fail "curl may follow a redirect to plain http"
[ "$(got 'length(c.servers)')" = 2 ] || fail "the subscription's servers are not stored"
pass "a new subscription: https only, also after a redirect"

SUBID=$(got 'c.subscriptions[0].id'); AID=$(got 'filter(c.servers, s => s.host == "a.example.net")[0].id')
uc "import * as t from 'miwrt.tunnel'; let c = t.conf(); c.server = '$AID'; c.enabled = true; t.store(c);"
: > "$T/running"; : > "$T/curl.log"
tool subs-update "$SUBID"; settle
[ "$(wc -l < "$T/curl.log")" = 1 ] && grep -q -- '-x socks5h://127.0.0.1:10808' "$T/curl.log" || fail "VPN up: the subscription is not fetched through it first"
: > "$T/curl.log"; : > "$T/curl-fail-tunnel"
tool subs-update "$SUBID"; settle
[ "$(wc -l < "$T/curl.log")" = 2 ] && sed -n 2p "$T/curl.log" | grep -vq -- '-x ' || fail "no direct attempt after the one through the VPN failed"
rm -f "$T/curl-fail-tunnel" "$T/running"; : > "$T/curl.log"
tool subs-update "$SUBID"; settle
[ "$(wc -l < "$T/curl.log")" = 1 ] && grep -vq -- '-x ' "$T/curl.log" || fail "VPN down: the subscription is not fetched directly"
pass "a subscription is fetched through the VPN when it is up, directly otherwise"

# the server in use is gone from the new answer
printf '%s\n%s\n' "$B" "$C" > "$T/answer"; : > "$T/init.log"
tool subs-update "$SUBID"; settle
[ "$(got 'c.server')" = "$AID" ] || fail "the VPN moved to a server nobody chose: $(got 'c.server')"
[ "$(got 'filter(c.servers, s => s.id == c.server)[0]?.host')" = a.example.net ] || fail "the record of the server in use is gone"
[ "$(got 'join(",", sort(map(c.servers, s => s.host)))')" = a.example.net,b.example.net,c.example.net ] || fail "the new servers are not there: $(got 'map(c.servers, s => s.host)')"
got 'c.subscriptions[0].error' | grep -q 'no longer in this subscription' || fail "the subscription does not say that its server in use is gone"
grep -q restart "$T/init.log" && fail "the VPN restarts although its server stays"
tool subs-update "$SUBID"; settle
[ "$(got 'c.server')" = "$AID" ] && [ "$(got 'length(c.servers)')" = 3 ] || fail "the next update drops the server in use"
uc "import * as t from 'miwrt.tunnel'; let c = t.conf(); c.server = filter(c.servers, s => s.host == 'b.example.net')[0].id; t.store(c);"
tool subs-update "$SUBID"; settle
[ "$(got 'join(",", sort(map(c.servers, s => s.host)))')" = b.example.net,c.example.net ] && [ "$(got 'c.subscriptions[0].error ?? "none"')" = none ] ||
	fail "after another server was chosen the old one stays: $(got 'map(c.servers, s => s.host)')"
pass "the server in use is gone from the subscription: it stays in use and the subscription says so"

# a subscription over plain http from an older version
conf false all '[]' null "[ $(SRV a1 198.51.100.7 sub-0a0b0c) ]" '[ { "id": "sub-0a0b0c", "name": "Old", "url": "http://subs.example.net/list", "updated": 1, "count": 1 } ]'
: > "$T/curl.log"
got 't.subs_due()' | grep -q false || fail "an http subscription counts as due every hour"
tool subs-update 2>/dev/null; settle
[ ! -s "$T/curl.log" ] || fail "a stored http subscription is still fetched"
[ "$(got 'length(c.servers)')" = 1 ] || fail "a stored http subscription lost its servers"
got 't.state(false).subscriptions[0].error' | grep -q 'http://' || fail "a stored http subscription does not say why it is not updated"
pass "a stored http subscription keeps its servers, is not fetched and says why"

# the address itself, often the key to the account, is on no command line
conf false all '[]' null '[]'; : > "$T/curl.log"
uc "import * as t from 'miwrt.tunnel'; t.subs_action({ action: 'add', url: 'https://sub.example.net/a/SECRET?x=1&y=back\\\\slash\$' });" || true
grep -q SECRET "$T/curl.log" && fail "the address of a subscription is on a command line"
[ "$(cat "$T/url")" = "-rw-------
url = \"https://sub.example.net/a/SECRET?x=1&y=back\\\\slash\$\"" ] || fail "the address curl gets: $(cat "$T/url")"
[ -z "$(ls "$T/tmp/miwrt/tunnel" | grep '^fetch')" ] || fail "a file with the address is left behind"
pass "the address of a subscription is handed to curl in a file only root can read"

# ---- what a login that may only read gets ----

conf false all '[]' "$EXIT"
uc "import { readfile } from 'fs'; import vpn from 'rpcd_vpn'; import * as t from 'miwrt.tunnel'; import * as ts from 'miwrt.tailscale';
let acl = json(readfile('$OV/usr/share/rpcd/acl.d/luci-app-miwrt-vpn.json'))['luci-app-miwrt-vpn'], o = vpn['miwrt-vpn'];
let secret = (s) => index(s, 'miwrt-link') >= 0 || index(s, '$U1') >= 0 || index(s, '$KEY') >= 0 || index(s, '1a2b3c4d5e6f') >= 0;
for (let m in acl.read.ubus['miwrt-vpn']) {
	let out = sprintf('%J', o[m].call({ args: {} }));
	if (secret(out)) { print('the read call ', m, ' gives away a secret\n'); exit(1); }
}
for (let m in keys(o)) if (index(acl.read.ubus['miwrt-vpn'], m) < 0 && index(acl.write.ubus['miwrt-vpn'], m) < 0) { print(m, ' is in no list\n'); exit(1); }
let w = acl.write.ubus['miwrt-vpn'];
if (index(w, 'link_codes') < 0 || index(w, 'ts_auth') < 0 || index(w, 'relay') < 0) { print('the calls for the secrets are not under write\n'); exit(1); }
let st = o.link_state.call({}), ts_st = o.ts_state.call({});
if (st.link?.role != 'exit' || !length(st.link.lans) || ts_st.backend != 'NeedsLogin' || ts_st.auth_pending !== true) { print('the read calls lost their state\n'); exit(1); }
if (index(o.link_codes.call({}).code, 'miwrt-link:') != 0 || o.ts_auth.call({}).auth_url != '$AUTH') { print('the write calls do not give the secrets\n'); exit(1); }
// the app's API calls the functions without an argument and gets what it always got
let app = t.link_state(), app_ts = ts.state();
if (index(app.link.code, 'miwrt-link:') != 0 || app_ts.auth_url != '$AUTH' || 'auth_pending' in app_ts) { print('the app gets something else than before\n'); exit(1); }
" || fail "VPN pages: secrets and the read list"
conf false all '[]' "$(inside '[]')"
uc "import vpn from 'rpcd_vpn'; import * as t from 'miwrt.tunnel'; let o = vpn['miwrt-vpn'];
if ('answer' in o.link_state.call({}).link || index(o.link_codes.call({}).answer, 'miwrt-link-answer:') != 0 || index(t.link_state().link.answer, 'miwrt-link-answer:') != 0) exit(1);" ||
	fail "the answer code"
pass "VPN pages: the link's codes and the Tailscale sign-in address come only from calls under write; the app gets what it got"

uc "import { readfile } from 'fs'; import setup from 'rpcd_setup';
let acl = json(readfile('$OV/usr/share/rpcd/acl.d/luci-app-miwrt-setup.json'))['luci-app-miwrt-setup'], o = setup['miwrt-setup'];
let st = o.status.call({}), out = sprintf('%J', st);
for (let s in [ 'provider-secret-1', 'wifi-secret-1', 'guest-secret-1', 'iot-secret-1' ]) if (index(out, s) >= 0) { print('status gives away ', s, '\n'); exit(1); }
if (st.wifi.ssid != 'Home' || st.wan.username != 'user' || st.guest.ssid != 'Guests' || st.iot.ssid != 'Things') { print('status lost its other fields: ', out, '\n'); exit(1); }
let s = o.secrets.call({});
if (s.wan_password != 'provider-secret-1' || s.wifi_key != 'wifi-secret-1' || s.guest_key != 'guest-secret-1' || s.iot_key != 'iot-secret-1') { print('secrets: ', s, '\n'); exit(1); }
if (index(acl.read.ubus['miwrt-setup'], 'secrets') >= 0 || index(acl.write.ubus['miwrt-setup'], 'secrets') < 0) { print('secrets is not under write only\n'); exit(1); }
" || fail "setup assistant: the stored passwords"
pass "setup assistant: the stored Wi-Fi keys and the provider password come only from a call under write"

uc "import { readfile } from 'fs';
let acl = json(readfile('$OV/usr/share/rpcd/acl.d/luci-app-be7000-docker.json'))['luci-app-be7000-docker'];
exit(index(acl.read.ubus['be7000-docker'], 'stack_read') < 0 && index(acl.write.ubus['be7000-docker'], 'stack_read') >= 0 ? 0 : 1);" ||
	fail "Docker: reading a stack's compose file is open to a login that may only read"
grep -q "callSecrets" "$OV/www/luci-static/resources/view/miwrt-setup/wizard.js" && grep -q "declare('link_codes')" "$OV/www/luci-static/resources/miwrtvpn.js" &&
	grep -q "declare('ts_auth')" "$OV/www/luci-static/resources/miwrtvpn.js" || fail "the pages do not ask for the secrets they show"
pass "Docker: a stack's compose file is read only with the right to change settings; the pages ask the new calls"

echo "vpn rules: $n checks passed"
