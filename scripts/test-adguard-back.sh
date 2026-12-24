#!/bin/sh
# AdGuard Home on the router across an update that drops its package: DNS goes back to dnsmasq at the
# first start, and to AdGuard Home once the router has installed it again. Runs the real
# miwrt-adguard with stand-ins for the services, uci and AdGuard Home itself. Every case has a
# directory of its own.   UCODE=path UCODE_LIB=dir as in test-vpn-hold.sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
UCODE=${UCODE:-ucode}
UCODE_LIB=${UCODE_LIB:-/usr/lib/ucode}
W=$(mktemp -d "${TMPDIR:-/tmp}/adguard.XXXXXX")
trap 'rm -rf "$W"' EXIT HUP INT TERM
BASEPATH=$PATH
n=0
fail() { echo "FAIL: $*" >&2; cat "$T/calls" "$T/alerts" >&2 2>/dev/null; exit 1; }

# a router after an update: the settings are there, the program is not
updated() {
	n=$((n + 1)); T="$W/$n"; M="$T/etc/miwrt"
	mkdir -p "$T/lib/miwrt" "$T/bin" "$M" "$T/tmp" "$T/etc/rc.d" "$T/etc/adguardhome"
	sed "s#/etc/init.d/#$T/bin/init-#g; s#/usr/bin/AdGuardHome#$T/bin/AdGuardHome#g; s#/usr/libexec/miwrt-adguard#$T/bin/self#g
		s#'/etc/#'$T/etc/#g; s#/etc/adguardhome /var#$T/etc/adguardhome $T/var#g; s#/tmp/miwrt#$T/tmp#g
		s#sleep [0-9][0-9]*#sleep 0#g; s#sleep \${pause}#sleep 0#" \
		"$ROOT/overlay-files/usr/libexec/miwrt-adguard" | sed 1d > "$T/miwrt-adguard"
	cat > "$T/lib/miwrt/hub.uc" <<-U
	import { readfile, writefile, popen, open, access } from 'fs';
	export const AG_DNS_STATE = '$M/adguard-dns.json';
	export function load(p, d) { let r = readfile(p); return r ? json(r) : d; };
	export function save(p, o) { writefile(p, sprintf('%J', o)); };
	export function save_private(p, o) { writefile(p, sprintf('%J', o)); };
	export function run(c) { let p = popen(c, 'r'), o = p.read('all'); p.close(); return o; };
	export function locked(f) { return f(); };
	export function add_alert(k, t) { let f = open('$T/alerts', 'a'); f.write(t + '\n'); f.close(); };
	export function adguard_dhcp_sync() { return false; };
	export function ag_call() { return {}; };
	// answers when it runs, is not broken, and dnsmasq has left port 53
	export function ag_status() { return access('$T/running') && !access('$T/broken') && readfile('$T/port') == '54' ? { version: '1' } : { error: 'x' }; };
	U
	cat > "$T/lib/uci.uc" <<-U
	import { readfile, writefile } from 'fs';
	export function cursor() { return {
		foreach: (c, t, f) => { if (t == 'dnsmasq') f({ '.name': 'dm' }); },
		get: (c, s, o) => o == 'port' ? (readfile('$T/port') || null) : null,
		set: (c, s, o, v) => { if (o == 'port') writefile('$T/port', v); },
		'delete': (c, s, o) => { if (o == 'port') writefile('$T/port', ''); }, commit: () => null }; };
	U
	cat > "$T/bin/init-adguardhome" <<-U
	#!/bin/sh
	echo "adguardhome \$1" >> "$T/calls"
	case \$1 in
	start|restart) : > "$T/running" ;;
	stop) rm -f "$T/running" ;;
	enable) : > "$T/etc/rc.d/S99adguardhome" ;;
	disable) rm -f "$T/etc/rc.d/S99adguardhome" ;;
	esac
	U
	printf '#!/bin/sh\necho "dnsmasq $1" >> %s/calls\n' "$T" > "$T/bin/init-dnsmasq"
	printf '#!/bin/sh\nexit 0\n' > "$T/bin/nslookup"
	printf '#!/bin/sh\necho "apk $*" >> %s/calls\n' "$T" > "$T/bin/apk"
	cat > "$T/bin/self" <<-U
	#!/bin/sh
	exec "$UCODE" -L "$T/lib/*.uc" -L "$UCODE_LIB/*.so" "$T/miwrt-adguard" "\$@"
	U
	chmod +x "$T/bin"/*; PATH="$T/bin:$BASEPATH"; export PATH
	: > "$T/calls"; : > "$T/alerts"
	echo '{"where":"router","username":"admin","password":"test"}' > "$M/adblock.json"
	echo '{"port":null,"added":[]}' > "$M/adguard-dns.json"; : > "$M/adguard-ours"
	echo x > "$T/etc/adguardhome/adguardhome.yaml"; printf 54 > "$T/port"
}
# the package comes back: its script switches the service on and starts it, then apk's hook runs
package() { : > "$T/bin/AdGuardHome"; "$T/bin/init-adguardhome" enable; "$T/bin/init-adguardhome" start; "$T/bin/self" check; }
settle() {
	i=0
	while [ -e "$M/adguard-back" ] || [ -e "$T/tmp/adguard.pid" ]; do
		i=$((i + 1)); [ $i -lt 100 ] || fail "$1: did not finish"
		sleep 0.1
	done
}

updated; printf '%s\n' miwrt-xray adguardhome > "$M/packages.pending"
"$T/bin/self" boot
[ -z "$(cat "$T/port")" ] && [ ! -e "$M/adguard-dns.json" ] || fail "the first start: DNS is not with dnsmasq"
[ -e "$M/adblock.json" ] && [ -e "$M/adguard-ours" ] || fail "the first start: the link is gone although the package comes back"
grep -q 'being installed again' "$T/alerts" || fail "the first start: no message"
"$T/bin/self" boot; [ "$(grep -c . "$T/alerts")" = 1 ] || fail "a second start says it again"
package; settle "the package is back"
[ "$(cat "$T/port")" = 54 ] && [ -e "$T/running" ] && [ -e "$M/adguard-dns.json" ] || fail "the package is back: DNS did not go to AdGuard Home"
grep -q 'is back' "$T/alerts" || fail "the package is back: no message"
[ -e "$T/etc/rc.d/S99adguardhome" ] || fail "the package is back: it would not start with the router"
: > "$T/calls"; "$T/bin/self" check; "$T/bin/self" boot; [ ! -s "$T/calls" ] || fail "works again although all is done"

updated; echo adguardhome > "$M/packages.pending"; "$T/bin/self" boot; : > "$T/broken"; package; settle "it does not answer"
[ -z "$(cat "$T/port")" ] && [ ! -e "$T/running" ] && [ ! -e "$T/etc/rc.d/S99adguardhome" ] || fail "it does not answer: DNS is not with dnsmasq"
grep -q 'switched off' "$T/alerts" && [ -e "$M/adblock.json" ] || fail "it does not answer: the message or the link"
[ "$(tail -n 1 "$T/calls")" = "dnsmasq restart" ] || fail "it does not answer: dnsmasq was not restarted last"

# installed again, and the power went before DNS was handed over
updated; echo adguardhome > "$M/packages.pending"; "$T/bin/self" boot; : > "$T/bin/AdGuardHome"; "$T/bin/self" boot; settle "power cut"
[ "$(cat "$T/port")" = 54 ] || fail "power cut: DNS did not go to AdGuard Home"

# removed in the app while it waits to be installed again: it must not come back
updated; printf '%s\n' miwrt-xray adguardhome > "$M/packages.pending"; "$T/bin/self" boot; "$T/bin/self" remove
[ "$(cat "$M/packages.pending")" = miwrt-xray ] || fail "removed while it waits: still on the list"
[ ! -e "$M/adguard-back" ] && [ ! -e "$M/adblock.json" ] && [ ! -e "$M/adguard-ours" ] || fail "removed while it waits: something of it stays"
grep -q '^apk --wait 120 del adguardhome' "$T/calls" || fail "removed while it waits: an install under way is not undone"

# nobody brings it back: as before, everything of it is taken away
updated; "$T/bin/self" boot
[ -z "$(cat "$T/port")" ] && [ ! -e "$M/adblock.json" ] && [ ! -e "$M/adguard-ours" ] && [ ! -e "$M/adguard-back" ] || fail "not on the list: the link stays"
grep -q 'is gone' "$T/alerts" || fail "not on the list: no message"
echo "AdGuard Home after an update: OK"
