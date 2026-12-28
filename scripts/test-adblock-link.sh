#!/bin/sh
# The link to an ad blocker on another machine (ag_call in hub.uc): an https address must show the
# certificate it was linked with before it gets the login, and the login never appears on a command
# line. Runs the real hub.uc against uhttpd as a stand-in for AdGuard Home on 127.0.0.1. Needs what
# the routers have: ucode with its digest module, curl, openssl, uhttpd.
# UCODE=path UCODE_LIB=dir as in test-vpn-hold.sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
UCODE=${UCODE:-ucode}
UCODE_LIB=${UCODE_LIB:-/usr/lib/ucode}
T=$(mktemp -d "${TMPDIR:-/tmp}/adblock.XXXXXX")
PIDS=
trap 'kill $PIDS 2>/dev/null || true; rm -rf "$T"' EXIT HUP INT TERM
fail() { echo "FAIL: $*" >&2; exit 1; }
for tool in curl openssl uhttpd; do command -v $tool >/dev/null 2>&1 || fail "$tool is needed"; done
M="$T/etc/miwrt" R="$T/tmp/miwrt"
mkdir -p "$T/lib/miwrt" "$M" "$R" "$T/bin" "$T/www/control" "$T/www2/control"
sed "s#/etc/#$T/etc/#g; s#/tmp/miwrt#$T/tmp/miwrt#g" "$ROOT/overlay-files/usr/share/ucode/miwrt/hub.uc" > "$T/lib/miwrt/hub.uc"
echo "export function connect() { return { call: () => ({}), disconnect: () => null, error: () => null }; };" > "$T/lib/ubus.uc"
echo "export function cursor() { return { get: () => null, foreach: () => null, load: () => null }; };" > "$T/lib/uci.uc"
P=$((20000 + $$ % 20000)); PS=$((P + 1)); P2=$((P + 2))

# every command line of the programs that talk to the ad blocker is written down, with the rights of a file given as @file
for tool in curl uclient-fetch; do
	real=$(command -v $tool) || continue
	cat > "$T/bin/$tool" <<-W
	#!/bin/sh
	echo "\$*" >> "$T/cmdlines"
	for a in "\$@"; do case \$a in @*.hdr) ls -l "\${a#@}" | cut -c1-10 >> "$T/rights";; esac; done
	exec $real "\$@"
	W
	chmod +x "$T/bin/$tool"
done
PATH="$T/bin:$PATH"; export PATH

# the stand-in: answers like AdGuard Home's /control/status and notes every login it is shown
cat > "$T/www/control/status" <<W
#!/bin/sh
echo "\$REQUEST_METHOD \${HTTPS:-off} \$HTTP_AUTHORIZATION" >> "$T/shown"
case \$HTTP_AUTHORIZATION in
"Basic $(printf %s 'admin:s3cret pass' | openssl base64)") printf 'Content-Type: application/json\r\n\r\n{"protection_enabled":true,"version":"v0.107","method":"%s","body":%s}\n' "\$REQUEST_METHOD" "\$(cat | grep . || echo null)" ;;
*) printf 'Status: 401 Unauthorized\r\nContent-Type: text/plain\r\n\r\nno\n' ;;
esac
W
# a second one that sends every caller on to the first one's https port
printf '#!/bin/sh\nprintf "Status: 302 Found\\r\\nLocation: https://127.0.0.1:%s/control/status\\r\\n\\r\\n"\n' "$PS" > "$T/www2/control/status"
chmod +x "$T/www/control/status" "$T/www2/control/status"
P3=$((P + 4))

cert() { openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$T/$1.key" -out "$T/$1.crt" -days 2 -subj "/CN=$2" -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" >/dev/null 2>&1; }
cert own1 localhost; cert own2 localhost
# a certificate an authority signed, and that authority as the only one the router trusts
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$T/ca.key" -out "$T/ca.crt" -days 2 -subj "/CN=Test Authority" >/dev/null 2>&1
openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$T/signed.key" -out "$T/signed.csr" -subj "/CN=localhost" >/dev/null 2>&1
printf 'subjectAltName=DNS:localhost\n' > "$T/ext"
openssl x509 -req -in "$T/signed.csr" -CA "$T/ca.crt" -CAkey "$T/ca.key" -CAcreateserial -days 2 -extfile "$T/ext" -out "$T/signed.crt" >/dev/null 2>&1
CURL_CA_BUNDLE="$T/ca.crt"; export CURL_CA_BUNDLE

SRV=
serve() {   # serve NAME: the stand-in on http port P and https port PS with that certificate
	[ -z "$SRV" ] || { kill $SRV 2>/dev/null; wait $SRV 2>/dev/null || true; }
	uhttpd -f -p "127.0.0.1:$P" -s "127.0.0.1:$PS" -C "$T/$1.crt" -K "$T/$1.key" -h "$T/www" -x /control >/dev/null 2>&1 &
	SRV=$!; PIDS="$PIDS $SRV"
	i=0; until curl -sk -o /dev/null "https://127.0.0.1:$PS/" 2>/dev/null; do i=$((i + 1)); [ $i -lt 40 ] || fail "the stand-in does not start"; sleep 1; done
}
uhttpd -f -p "127.0.0.1:$P2" -h "$T/www2" -x /control >/dev/null 2>&1 &
PIDS="$PIDS $!"

run() { "$UCODE" -L "$T/lib/*.uc" -L "$UCODE_LIB/*.so" -e "import * as hub from 'miwrt.hub'; $1" 2>&1; }
want() { [ "$2" = "$3" ] || fail "$1: got '$2', expected '$3'"; }
link() { run "print(hub.protection_connect({ url: '$1', username: 'admin', password: '${2:-s3cret pass}' }) ?? 'linked');"; }
status() { run "let r = hub.ag_status(hub.load('$M/adblock.json', null)); print(r.error ?? r.version);"; }
kept() { run "print(hub.load('$M/adblock.json', {}).tls ?? 'none');"; }
shown() { [ -e "$T/shown" ] || { echo 0; return; }; grep -c "Basic" "$T/shown" || true; }
keyof() { openssl x509 -in "$T/$1.crt" -pubkey -noout | openssl pkey -pubin -outform DER | openssl dgst -sha256 -binary | openssl base64; }
LOGIN=$(printf %s 'admin:s3cret pass' | openssl base64)

# ---- a certificate of the ad blocker's own making: its key is remembered at linking
serve own1
want "linking by https" "$(link "https://127.0.0.1:$PS")" linked
want "the key that is remembered" "$(kept)" "sha256//$(keyof own1)"
want "a later call" "$(status)" v0.107
# the same address now shows another certificate: no login for it
serve own2; n=$(shown)
case "$(status)" in *"another certificate"*"link the ad blocker again"*) ;; *) fail "another certificate is not refused: $(status)";; esac
want "logins shown to the other certificate" "$(shown)" "$n"
run "print(hub.ag_call(hub.load('$M/adblock.json', null), '/control/status', { a: 1 }).error);" | grep -q "another certificate" || fail "a change is sent to the other certificate"
want "logins shown to the other certificate after a change" "$(shown)" "$n"
# linking again accepts the new one
want "linking again" "$(link "https://127.0.0.1:$PS")" linked
want "the key after linking again" "$(kept)" "sha256//$(keyof own2)"
want "a call after linking again" "$(status)" v0.107

# ---- an ad blocker with a remembered key that sends the caller on: the key is not checked there, so nobody follows
uhttpd -f -s "127.0.0.1:$P3" -C "$T/own1.crt" -K "$T/own1.key" -h "$T/www2" -x /control >/dev/null 2>&1 &
PIDS="$PIDS $!"
i=0; until curl -sk -o /dev/null "https://127.0.0.1:$P3/" 2>/dev/null; do i=$((i + 1)); [ $i -lt 40 ] || fail "the third stand-in does not start"; sleep 1; done
n=$(shown)
want "linking an address that sends on to another certificate" "$(link "https://127.0.0.1:$P3")" "The ad blocker answered with error 302."
want "logins shown where it sends to" "$(shown)" "$n"

# ---- a link from before keys were remembered gets its key at the next contact
echo "{ \"provider\": \"adguard\", \"where\": \"network\", \"url\": \"https://127.0.0.1:$PS\", \"username\": \"admin\", \"password\": \"s3cret pass\" }" > "$M/adblock.json"
want "an older link still answers" "$(status)" v0.107
want "and has its key now" "$(kept)" "sha256//$(keyof own2)"
serve own1
case "$(status)" in *"another certificate"*) ;; *) fail "an older link accepts another certificate afterwards: $(status)";; esac

# ---- a certificate the router's authorities accept needs no remembered key, and no other is taken later
serve signed
want "linking a verified address" "$(link "https://localhost:$PS")" linked
want "what is remembered for it" "$(kept)" ca
want "a later call to it" "$(status)" v0.107
serve own1; n=$(shown)
case "$(status)" in *"does not accept the ad blocker's certificate"*) ;; *) fail "a verified link accepts a certificate of unknown making: $(status)";; esac
want "logins shown to it" "$(shown)" "$n"

# ---- answers the app knows
serve own1
want "a wrong password" "$(link "https://127.0.0.1:$PS" wrong)" "The ad blocker rejected the user name or password."
want "nothing at the address" "$(link "https://127.0.0.1:$((P + 3))")" "Cannot reach the ad blocker at that address."

# ---- http stays possible, also when the ad blocker sends the caller on to its https port; changes keep their method
want "linking by http" "$(link "http://127.0.0.1:$P")" linked
want "what is remembered for http" "$(kept)" none
want "linking without http:// in front" "$(link "127.0.0.1:$P2")" linked
want "a change through the redirect" "$(run "let r = hub.ag_call(hub.load('$M/adblock.json', null), '/control/status', { a: 1 }); print(r.data?.method, ' ', r.data?.body?.a);")" "POST 1"
want "a PUT" "$(run "print(hub.ag_call(hub.load('$M/adblock.json', null), '/control/status', { a: 2 }, 'PUT').data?.method);")" PUT

# ---- the login is on no command line, and the file that carries it is the owner's alone
[ -s "$T/cmdlines" ] || fail "no command line was seen"
! grep -q -e "$LOGIN" -e 's3cret' "$T/cmdlines" || fail "the login is on a command line: $(grep -e "$LOGIN" -e s3cret "$T/cmdlines" | head -1 | cut -c1-200)"
[ "$(sort -u "$T/rights")" = "-rw-------" ] || fail "the file with the login can be read by others: $(sort -u "$T/rights")"
[ -z "$(ls "$R" | grep '^ag-')" ] || fail "files of a request are left behind: $(ls "$R")"

echo "adblock link: all passed"
