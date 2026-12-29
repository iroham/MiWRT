#!/bin/sh
# The limits around pairing and the password check of the backup (hub.uc), and https for the API
# (api.uc): one device must not be able to keep the others out, whatever addresses it takes, and the
# number of password guesses stays bounded. Runs the real hub.uc and api.uc on a made-up /etc and
# /tmp, with stand-ins for ubus, uci and "ip neigh". Needs ucode with its digest module and openssl.
# UCODE=path UCODE_LIB=dir as in test-vpn-hold.sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
UCODE=${UCODE:-ucode}
UCODE_LIB=${UCODE_LIB:-/usr/lib/ucode}
T=$(mktemp -d "${TMPDIR:-/tmp}/pair.XXXXXX")
trap 'rm -rf "$T"' EXIT HUP INT TERM
fail() { echo "FAIL: $*" >&2; exit 1; }
M="$T/etc/miwrt" R="$T/tmp/miwrt"
mkdir -p "$T/lib/miwrt" "$M" "$R" "$T/bin"
for f in "$ROOT"/overlay-files/usr/share/ucode/miwrt/*.uc "$ROOT/overlay-files/usr/share/miwrt/api.uc"; do
	sed "s#/etc/#$T/etc/#g; s#/tmp/miwrt#$T/tmp/miwrt#g" "$f" > "$T/lib/miwrt/$(basename "$f")"
done
mv "$T/lib/miwrt/api.uc" "$T/api.uc"
# the login of the backup check: "right" is the password
cat > "$T/lib/ubus.uc" <<'EOF'
export function connect() { return { call: (o, m, a) => (o == 'session' && m == 'login') ? (a.password == 'right' ? { ubus_rpc_session: 's' } : null) : ({}), disconnect: () => null, error: () => null }; };
EOF
echo "export function cursor() { return { get: () => null, get_all: () => null, foreach: () => null, load: () => null }; };" > "$T/lib/uci.uc"
# the router's table of neighbours: "address dev br-lan lladdr hardware-address STATE" lines in $T/neigh
cat > "$T/bin/ip" <<EOF
#!/bin/sh
[ "\$1 \$2" = "neigh show" ] && grep "^\$3 " "$T/neigh"
exit 0
EOF
chmod +x "$T/bin/ip"; PATH="$T/bin:$PATH"; export PATH
: > "$T/neigh"

HASH='$5$testsaltvalue$abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQ'
echo "root:$HASH:19000:0:99999:7:::" > "$T/etc/shadow"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$T/key.pem" -out "$T/etc/uhttpd.crt" -days 2 -subj /CN=test >/dev/null 2>&1 || fail "openssl is needed"
FP=$(openssl x509 -in "$T/etc/uhttpd.crt" -outform DER | sha256sum | cut -c1-64)
KEY=$(printf %s "$HASH" | sha256sum | cut -c1-64)
proof() { printf %s "miwrt-pair-c|$1|$2|$FP" | openssl dgst -sha256 -mac HMAC -macopt "hexkey:$KEY" -r | cut -c1-64; }
N=$(printf %064d 7)

cat > "$T/pre.uc" <<EOF
import * as hub from 'miwrt.hub';
import { readfile, writefile } from 'fs';
const N = '$N';
// one pairing with a wrong proof: the code of the step that answered last
function wrong(ip) { let s = hub.pair_start(ip); return s.code != 200 ? s.code : hub.pair_finish({ sid: s.sid, nonce: N, proof: N, name: 'x' }, ip).code; }
function many(n, fn) { let out = {}; for (let i = 0; i < n; i++) { let c = fn(i); out[c] = (out[c] ?? 0) + 1; } return sprintf('%J', out); }
function mac(i) { return sprintf('02:00:00:00:%02x:%02x', i / 256, i % 256); }
EOF
# run 'ucode statements': prints what they print
run() { { cat "$T/pre.uc"; echo "$1"; } > "$T/case.uc"; "$UCODE" -L "$T/lib/*.uc" -L "$UCODE_LIB/*.so" "$T/case.uc" 2>&1; }
want() { [ "$2" = "$3" ] || fail "$1: got '$2', expected '$3'"; }
fresh() { rm -f "$R"/pairfail.json "$R"/pairing.json "$M"/alerts.jsonl; : > "$T/neigh"; echo '{}' > "$M/devices.json"; }
neigh() { echo "$1 dev br-lan lladdr $2 REACHABLE" >> "$T/neigh"; }
alerts() { [ -e "$M/alerts.jsonl" ] || { echo 0; return; }; grep -c 'Many wrong passwords' "$M/alerts.jsonl" || true; }

# ---- a pairing with the right proof still works, and a wrong one is told so
fresh; neigh 192.168.1.50 02:aa:00:00:00:01
run "let s = hub.pair_start('192.168.1.50'); writefile('$T/s', s.sid + ' ' + s.nonce + '\n'); print(s.code, ' ', length(s.sid), ' ', s.spec);" > "$T/out"
want "the first step" "$(cat "$T/out")" '200 24 $5$testsaltvalue$'
read -r SID NONCE < "$T/s"
want "the second step with the right proof" "$(run "let r = hub.pair_finish({ sid: '$SID', nonce: N, proof: '$(proof "$NONCE" "$N")', name: 'Phone' }, '192.168.1.50'); print(r.code, ' ', length(r.token), ' ', length(r.proof));")" "200 64 64"
want "a wrong proof" "$(run "print(wrong('192.168.1.50'));")" 403

# ---- one device: five wrong tries, then it waits; the others do not
fresh; neigh 192.168.1.50 02:aa:00:00:00:01; neigh 192.168.1.51 02:aa:00:00:00:02
want "six tries of one device" "$(run "print(many(6, i => wrong('192.168.1.50')));")" '{ "403": 5, "429": 1 }'
want "another device meanwhile" "$(run "print(hub.pair_start('192.168.1.51').code);")" 200

# ---- one device under many IPv6 addresses is still one device
fresh; for i in 1 2 3 4 5 6 7 8 9; do neigh "fd00::$i" 02:aa:00:00:00:03; done
want "nine tries from nine addresses of one device" "$(run "print(many(9, i => wrong('fd00::' + (i + 1))));")" '{ "403": 5, "429": 4 }'
# callers the router has no hardware address for: an IPv6 network counts as one caller
fresh
want "tries from one IPv6 network, no neighbour entries" "$(run "print(many(7, i => wrong('2001:db8:1:2::' + (i + 1))));")" '{ "403": 5, "429": 2 }'
want "a caller from another network" "$(run "print(hub.pair_start('2001:db8:1:3::1').code, ' ', hub.pair_start('2001:DB8:1:2:ffff::9').code);")" "200 429"

# ---- something guesses under ever new hardware addresses: it is stopped at 40, with one alert, and
# ---- the household's own devices can still pair
fresh
NOW=$(date +%s)
echo "{ \"02:bb:00:00:00:01\": { \"first_seen\": $((NOW - 3 * 86400)) }, \"02:bb:00:00:00:02\": { \"first_seen\": $((NOW - 3600)) } }" > "$M/devices.json"
neigh 192.168.1.20 02:bb:00:00:00:01; neigh 192.168.1.21 02:bb:00:00:00:02
i=0; while [ $i -lt 60 ]; do neigh "192.168.1.$((100 + i))" "$(printf '02:00:00:00:00:%02x' $i)"; i=$((i + 1)); done
want "sixty tries, each from a new hardware address" "$(run "print(many(60, i => wrong('192.168.1.' + (100 + i))));")" '{ "403": 40, "429": 20 }'
want "alerts about it" "$(alerts)" 1
want "a device seen for the first time an hour ago" "$(run "print(hub.pair_start('192.168.1.21').code);")" 429
want "a device the router has known for days" "$(run "print(hub.pair_start('192.168.1.20').code);")" 200
want "that device's own wrong tries while the guessing goes on" "$(run "print(many(4, i => wrong('192.168.1.20')));")" '{ "403": 2, "429": 2 }'
want "alerts after more wrong tries" "$(alerts)" 1
grep -q '"severity": "warning"' "$M/alerts.jsonl" && grep -q 'the last one from 02:00:00:00:00:27' "$M/alerts.jsonl" || fail "the alert does not say where the last try came from: $(cat "$M/alerts.jsonl")"
want "wrong tries counted in ten minutes" "$(run "print(length(hub.load('$R/pairfail.json', {}).all));")" 42

# ---- the password check of the backup: counted for the paired phone that asks, not for its address
want "a paired phone's backup while the guessing goes on" "$(run "print(hub.check_password('right', '192.168.1.130', 'k1') ?? 'passed');")" passed
want "its wrong passwords" "$(run "print(many(3, i => hub.check_password('bad', '192.168.1.130', 'k1')?.code));")" '{ "403": 2, "429": 1 }'
want "another paired phone" "$(run "print(hub.check_password('right', '192.168.1.130', 'k2') ?? 'passed');")" passed
fresh; neigh 192.168.1.50 02:aa:00:00:00:01
want "a phone's wrong passwords in quiet times" "$(run "print(many(6, i => hub.check_password('bad', '192.168.1.50', 'k1')?.code));")" '{ "403": 5, "429": 1 }'
want "do not hold up a pairing from the same address" "$(run "print(hub.pair_start('192.168.1.50').code);")" 200

# ---- started pairings: three per device, twenty in all, and nobody is refused for a full list
fresh; neigh 192.168.1.50 02:aa:00:00:00:01; neigh 192.168.1.51 02:aa:00:00:00:02
run "let sids = []; for (let i = 0; i < 25; i++) push(sids, hub.pair_start('192.168.1.50').sid); writefile('$T/sids', join(' ', sids));" > /dev/null
want "25 starts of one device: kept" "$(run "print(length(hub.load('$R/pairing.json', {})));")" 3
set -- $(cat "$T/sids")
want "its first start is gone, its last one counts" "$(run "print(hub.pair_finish({ sid: '$1', nonce: N, proof: N }, '192.168.1.50').code, ' ', hub.pair_finish({ sid: '${25}', nonce: N, proof: N }, '192.168.1.50').code);")" "410 403"
i=0; while [ $i -lt 40 ]; do neigh "192.168.1.$((100 + i))" "$(printf '02:00:00:00:00:%02x' $i)"; i=$((i + 1)); done
want "40 starts from 40 hardware addresses" "$(run "print(many(40, i => hub.pair_start('192.168.1.' + (100 + i)).code), ' ', length(hub.load('$R/pairing.json', {})));")" '{ "200": 40 } 20'
run "let s = hub.pair_start('192.168.1.51'); writefile('$T/s', s.sid + ' ' + s.nonce + '\n'); print(s.code);" > "$T/out"
want "a start while the list is full" "$(cat "$T/out")" 200
read -r SID NONCE < "$T/s"
want "and its second step" "$(run "print(hub.pair_finish({ sid: '$SID', nonce: N, proof: '$(proof "$NONCE" "$N")', name: 'Phone' }, '192.168.1.51').code, ' ', length(hub.load('$R/pairing.json', {})));")" "200 19"

# ---- another administrator password unpairs the phones, an update does not
shadow() { echo "root:$1:19000:0:99999:7:::" > "$T/etc/shadow"; }
fresh
A=$(printf %064d 1) B=$(printf %064d 2)
echo "{ \"$(printf %s "$A" | sha256sum | cut -c1-64)\": { \"name\": \"Old\", \"created\": 1 }, \"$(printf %s "$B" | sha256sum | cut -c1-64)\": { \"name\": \"Older\", \"created\": 1 } }" > "$M/tokens.json"
want "phones from before the marks" "$(run "print(hub.token_ok('$A'), ' '); hub.password_tick(); print(hub.token_ok('$A'), ' ', hub.token_ok('$B'), ' ', length(hub.phones()));")" "true true true 2"
grep -q "$KEY" "$M/tokens.json" && fail "the list of phones holds the value pairing is proved with"
run "writefile('$T/tok', hub.mint_token('New', '192.168.1.50'));"; NEW=$(cat "$T/tok")
rm "$T/etc/shadow"
want "the password entry cannot be read" "$(run "hub.password_tick(); print(hub.token_ok('$NEW'), ' ', length(hub.phones()));")" "true 3"
shadow "$HASH"
want "the same password" "$(run "hub.password_tick(); print(hub.token_ok('$NEW'), ' ', length(hub.phones()));")" "true 3"
[ -e "$M/alerts.jsonl" ] && fail "an alert although nothing changed"
shadow '$5$anothersalt$abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQ'
want "another password, at once" "$(run "print(hub.token_ok('$A'), ' ', hub.token_ok('$NEW'));")" "false false"
want "another password, the list" "$(run "hub.password_tick(); hub.password_tick(); print(length(hub.phones()), ' ', length(hub.push_targets()));")" "0 0"
[ "$(grep -c 'Phones were unpaired.*Old, Older, New' "$M/alerts.jsonl")" = 1 ] || fail "alert about unpaired phones: $(cat "$M/alerts.jsonl")"
# the password changes while a pairing proved with the old one is being answered: the key is the old one's
shadow "$HASH"; run "let s = hub.pair_start('192.168.1.50'); writefile('$T/s', s.sid + ' ' + s.nonce + '\n');"; read -r SID NONCE < "$T/s"
REAL=$(command -v openssl); P=$(proof "$NONCE" "$N")
printf '#!/bin/sh\necho "root:\$5\$other\$abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQ:1:0:99999:7:::" > "%s"\nexec "%s" "$@"\n' "$T/etc/shadow" "$REAL" > "$T/bin/openssl"; chmod +x "$T/bin/openssl"
want "a change in the middle of a pairing" "$(run "let r = hub.pair_finish({ sid: '$SID', nonce: N, proof: '$P', name: 'Late' }, '192.168.1.50'); print(r.code, ' ', hub.token_ok(r.token));")" "200 false"
rm "$T/bin/openssl"; hash -r
want "paired again under the new password" "$(run "let t = hub.mint_token('New', '192.168.1.50'); hub.password_tick(); print(hub.token_ok(t));")" true
shadow "$HASH"

# ---- the API: access keys and passwords only over https
TOK=$(printf %064d 5)
echo "{ \"$(printf %s "$TOK" | sha256sum | cut -c1-64)\": { \"name\": \"Phone\", \"created\": 1 } }" > "$M/tokens.json"
# api METHOD PATH [https]: the status line and the body
api() {
	env -i PATH="$PATH" REQUEST_METHOD="$1" PATH_INFO="$2" REMOTE_ADDR=192.168.1.50 HTTP_AUTHORIZATION="Bearer $TOK" QUERY_STRING="${QUERY_STRING:-}" ${3:+HTTPS=on} CONTENT_TYPE=application/json \
		"$UCODE" -L "$T/lib/*.uc" -L "$UCODE_LIB/*.so" "$T/api.uc" </dev/null 2>&1 | tr -d '\r' | sed -n '1p;$p' | tr '\n' ' '
}
case "$(api GET /v1/phones https)" in "Status: 200 OK "*'"name": "Phone"'*) ;; *) fail "a paired phone over https: $(api GET /v1/phones https)";; esac
want "a paired phone over http" "$(api GET /v1/phones)" 'Status: 400 Bad Request { "error": "The MiWRT API needs https." } '
want "a change over http" "$(api POST /v1/settings)" 'Status: 400 Bad Request { "error": "The MiWRT API needs https." } '
want "the backup over http" "$(api POST /v1/router/backup)" 'Status: 400 Bad Request { "error": "The MiWRT API needs https." } '
want "pairing over http" "$(api POST /pair/start)" 'Status: 400 Bad Request { "error": "Pair from the MiWRT app." } '
case "$(api GET /health)" in "Status: 200 OK "*'"service": "miwrt"'*) ;; *) fail "/health over http: $(api GET /health)";; esac
# the laptop setup stays reachable over http: its answer here is the one for a code nobody made
case "$(QUERY_STRING=c=$(printf %032d 1) api GET /power/s)" in "Status: 404 Not Found "*'expired'*) ;; *) fail "/power/s over http: $(api GET /power/s)";; esac
case "$(api POST /power/register)" in "Status: 400 Bad Request "*"needs https"*) fail "/power/register over http is refused";; esac

echo "pair limits: all passed"
