#!/bin/sh
# Tests for /usr/libexec/be7000-banip, which loads the block lists banIP could
# not get at the start. uci and jsonfilter are the real ones, so this runs on
# a router or in its unpacked image; banIP itself, the downloads and the time
# are stand-ins, all paths lie in a temporary directory.
#
#   sh scripts/test-banip.sh
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
for p in uci jsonfilter; do
	command -v $p >/dev/null || { echo "SKIPPED: no $p here"; exit 0; }
done
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $1" >&2; cat "$T/log" "$T/calls" >&2 2>/dev/null || :; exit 1; }
eq() { [ "$1" = "$2" ] || fail "$3: expected '$2', got '$1'"; }

# a router: $1 the lists that are switched on; more settings come through set_
router() {
	T=$(mktemp -d "$TMP/XXXXXX")
	mkdir -p "$T/bin" "$T/config" "$T/copies" "$T/run"
	: > "$T/log"; : > "$T/calls"; : > "$T/net"; echo 0 > "$T/clock"
	{
		echo "config banip 'global'"
		echo "	option ban_enabled '1'"
		echo "	option ban_protov4 '1'"
		echo "	option ban_protov6 '1'"
		echo "	option ban_backupdir '$T/copies'"
		for f in $1; do echo "	list ban_feed '$f'"; done
	} > "$T/config/banip"
	cat > "$T/feeds" <<-'E'
	{ "doh": { "url_4": "https://a.test/4", "url_6": "https://a.test/6", "rule": "feed 1" },
	  "feodo": { "url_4": "https://b.test/4", "rule": "feed 1" },
	  "both": { "url_4": "https://c.test/x", "url_6": "https://c.test/x", "rule": "feed 1" },
	  "norule": { "url_4": "https://d.test/4" },
	  "tor": { "url_4": "https://t.test/4", "rule": "feed 1" },
	  "asn": { "url_4": "https://g.test/", "rule": "feed 1" },
	  "country": { "url_4": "https://e.test/{country}.zone", "url_6": "https://e.test/6/{country}.zone", "rule": "feed 1" } }
	E
	: > "$T/custom"
	printf 'de\tRIPE\tGermany\nfr\tRIPE\tFrance\nus\tARIN\tUnited States\n' > "$T/countries"
	echo '{ "status": "active" }' > "$T/status"
	real_uci=$(command -v uci)
	printf '#!/bin/sh\nexec %s -c %s/config -t %s/delta "$@"\n' "$real_uci" "$T" "$T" > "$T/bin/uci"
	printf '#!/bin/sh\nshift 2; echo "$*" >> %s/log\n' "$T" > "$T/bin/logger"
	# time passes only here; what happens at a given second is in $T/at
	cat > "$T/bin/sleep" <<-E
	#!/bin/sh
	c=\$((\$(cat $T/clock) + \$1)); echo \$c > $T/clock
	[ ! -f $T/until ] || [ \$c -lt \$(cat $T/until) ] || { rm -f $T/until; rmdir $T/run/lock; }
	[ ! -f $T/at ] || . $T/at
	E
	# $T/net has the addresses that answer
	cat > "$T/bin/uclient-fetch" <<-E
	#!/bin/sh
	for u in "\$@"; do case \$o in -O) f=\$u ;; esac; o=\$u; done
	echo "fetch \$u" >> $T/calls
	grep -qxF "\$u" $T/net && echo data > "\$f"
	E
	printf '#!/bin/sh\necho "lookup $1" >> %s/calls\ngrep -q "//$1/" %s/net\n' "$T" "$T" > "$T/bin/nslookup"
	# banIP: "reload" and "start" get a copy of every list whose address
	# answers, and hold the lock for 20 seconds; refused while a run holds it
	cat > "$T/banip" <<-E
	#!/bin/sh
	case \$1 in
	enabled) [ ! -e $T/disabled ] ;;
	running) [ ! -e $T/stopped ] ;;
	reload | start)
		echo "\$1 at \$(cat $T/clock)" >> $T/calls
		[ ! -f $T/until ] || exit 1; rm -rf $T/run/lock
		[ ! -e $T/deaf ] || exit 0
		mkdir $T/run/lock; echo \$((\$(cat $T/clock) + 20)) > $T/until
		[ -e $T/hopeless ] || { rm -f $T/stopped; echo '{ "status": "active" }' > $T/status; }
		while read -r u; do
			case \$u in
			*a.test/4) n=doh.v4 ;; *a.test/6) n=doh.v6 ;; *b.test/4) n=feodo.v4 ;;
			*c.test/x) n=both.v4 ;; *t.test/4) n=tor.v4 ;; *w.test/w) n=allowlist ;;
			*e.test/6/*) n=\${u##*/}; n=country.\${n%.zone}.v6 ;;
			*e.test/*) n=\${u##*/}; n=country.\${n%.zone}.v4 ;; *) continue ;;
			esac
			[ -e $T/split ] || case \$n in country.*) n=country.\${n##*.} ;; esac
			echo x > $T/copies/banIP.\$n.gz
		done < $T/net ;;
	esac
	E
	chmod 755 "$T/bin/"* "$T/banip"
	sed -e "s#^BANIP=.*#BANIP=$T/banip#" -e "s#^FEEDS=.*#FEEDS=$T/feeds#" -e "s#^CUSTOM=.*#CUSTOM=$T/custom#" \
		-e "s#^COUNTRIES=.*#COUNTRIES=$T/countries#" \
		-e "s#^LOCK=.*#LOCK=$T/run/lock#" -e "s#^STATUS=.*#STATUS=$T/status#" -e "s#^PROBE=.*#PROBE=$T/probe#" \
		"$ROOT/overlay-files/usr/libexec/be7000-banip" > "$T/self"
	! sed "s#$T##g" "$T/self" | grep -qE '^[A-Z]+=/(etc|var|tmp)/' || fail "a path outside the test directory"
}
set_() { "$T/bin/uci" set "banip.global.$1=$2"; "$T/bin/uci" commit banip; }
copy() { for f in "$@"; do echo x > "$T/copies/banIP.$f.gz"; done; }
net() { for u in "$@"; do echo "https://$u" >> "$T/net"; done; }
go() { PATH="$T/bin:$PATH" sh "$T/self" || fail "exit $?"; }
reloads() { grep -cE '^(reload|start)' "$T/calls" || :; }
died() { : > "$T/stopped"; echo '{ "status": "error" }' > "$T/status"; }

# everything there: no word, no request, no waiting
router "doh feodo both norule nosuch"; copy doh.v4 doh.v6 feodo.v4 both.v4; go
eq "$(cat "$T/log" "$T/calls" "$T/clock")" 0 "all loaded"

# what happened on the router: some are missing, the connection works by now
router "doh feodo both"; copy both.v4; net a.test/4 a.test/6 b.test/4; go
eq "$(grep reload "$T/calls")" "reload at 30" "one reload"
eq "$(head -1 "$T/log")" "not loaded at the start: doh.v4 doh.v6 feodo.v4; trying again as soon as they can be downloaded" "names them"
eq "$(tail -1 "$T/log")" "all lists are loaded" "says so"

# one address family of a list is enough to notice; one that is off is not missed
router "doh"; copy doh.v4; net a.test/4 a.test/6; go
eq "$(reloads)" 1 "IPv6 half missing"
router "doh"; copy doh.v4; set_ ban_protov6 0; go
eq "$(reloads)" 0 "IPv6 off"

# the modem needs a quarter of an hour: only small requests until then
router "doh feodo"
echo "[ \$c -lt 900 ] || printf 'https://a.test/4\nhttps://a.test/6\nhttps://b.test/4\n' > $T/net" > "$T/at"; go
eq "$(reloads)" 1 "late connection"
at=$(sed -n 's/reload at //p' "$T/calls")
[ "$at" -ge 900 ] && [ "$at" -lt 2000 ] || fail "reload at $at"

# a list that is gone for good never causes a reload, and it ends after a day
router "doh feodo"; copy doh.v4 doh.v6; go
eq "$(reloads)" 0 "dead list"
[ "$(grep -c fetch "$T/calls")" -le 35 ] || fail "too many requests: $(grep -c fetch "$T/calls")"
[ "$(cat "$T/clock")" -le 90100 ] || fail "does not end"
eq "$(tail -1 "$T/log")" "still not loaded, giving up until the next start: feodo.v4" "gives up"

# a dead list does not keep the others away, and they cause one reload only
router "feodo doh"; net a.test/4 a.test/6; go
eq "$(reloads)" 1 "dead list beside good ones"

# answers, but banIP cannot use it: five reloads at most
router "doh"; net a.test/4 a.test/6; : > "$T/deaf"; go
eq "$(reloads)" 5 "no endless reloads"

# banIP is left alone while it works, also when its lock is stale
router "doh"; net a.test/4 a.test/6; mkdir "$T/run/lock"
echo "[ \$c -lt 100 ] || rmdir $T/run/lock 2>/dev/null || :" > "$T/at"; go
eq "$(cat "$T/calls" | grep reload)" "reload at 130" "waits for the running one"
router "doh"; net a.test/4 a.test/6; mkdir "$T/run/lock"; go
eq "$(grep -m1 reload "$T/calls")" "reload at 3630" "stale lock"

# never starts a banIP that is off, and stops when it is switched off meanwhile
for why in disabled stopped; do
	router "doh"; net a.test/4 a.test/6; : > "$T/$why"; go
	eq "$(cat "$T/log" "$T/calls")" "" "$why"
	router "doh"; echo "[ \$c -lt 60 ] || : > $T/$why" > "$T/at"; go
	eq "$(reloads)" 0 "$why while waiting"
done
router "doh"; net a.test/4 a.test/6; set_ ban_enabled 0; go
eq "$(cat "$T/calls")" "" "ban_enabled 0"
router "doh"; net a.test/4 a.test/6; set_ ban_allowlistonly 1; go
eq "$(cat "$T/calls")" "" "allowlist only"

# no connection at all: banIP has ended with an error and has to be started
router "doh"; died
echo "[ \$c -lt 900 ] || printf 'https://a.test/4\nhttps://a.test/6\n' > $T/net" > "$T/at"; go
eq "$(reloads)" 1 "died, one start"; grep -q '^start at' "$T/calls" || fail "died: not started"
eq "$(tail -1 "$T/log")" "all lists are loaded" "died and came back"
# ... also when it is running again by then, started by its own trigger
router "doh"; died; net a.test/4 a.test/6
echo "rm -f $T/stopped" > "$T/at"; go
eq "$(grep -cE '^start' "$T/calls" || :)$(grep -c '^reload' "$T/calls")" 01 "came back by itself"
# ... it is switched off meanwhile, or it ends with an error every time
router "doh"; died; echo "[ \$c -lt 60 ] || : > $T/disabled" > "$T/at"; go
eq "$(reloads)" 0 "died, then switched off"
router "doh"; died; : > "$T/hopeless"; net a.test/4 a.test/6; go
eq "$(reloads)" 5 "dies every time"
eq "$(tail -1 "$T/log")" "banIP still ends with an error, giving up until the next start" "dies every time"

# allowed addresses from the internet
router "both"; copy both.v4; set_ ban_allowurl https://w.test/w; net w.test/w; go
eq "$(reloads)" 1 "allowlist from the internet"
router "both"; set_ ban_allowlistonly 1; set_ ban_allowurl https://w.test/w; net w.test/w; go
eq "$(reloads)$(head -1 "$T/log" | cut -d';' -f1)" "1not loaded at the start: allowlist" "allowlist only, from the internet"

# the server of tor must not be asked by us, nor by banIP more than once in half an hour
router "tor"; net t.test/4; : > "$T/deaf"; go
eq "$(grep -c fetch "$T/calls" || :)" 0 "tor probed"
last=-1800; for t in $(sed -n 's/reload at //p' "$T/calls"); do
	[ $((t - last)) -ge 1800 ] || fail "tor asked at $last and $t"; last=$t
done
router "tor"; net t.test/4; go
eq "$(cat "$T/calls" | tr '\n' ,)" "lookup t.test,reload at 30," "tor"

# somebody reloaded it by hand in the meantime
router "feodo"; echo "echo x > $T/copies/banIP.feodo.v4.gz" > "$T/at"; go
eq "$(cat "$T/calls")" "" "loaded by hand"
eq "$(tail -1 "$T/log")" "all lists are loaded" "loaded by hand"

# countries: nothing chosen, in one set, in a set each, by region, and a wrong code
router "country"; go
eq "$(cat "$T/log")" "" "no country chosen"
router "country"; set_ ban_country "de fr"; net e.test/fr.zone e.test/6/fr.zone; go
eq "$(reloads)" 1 "countries in one set"
eq "$(head -1 "$T/log" | cut -d';' -f1)" "not loaded at the start: country.v4 country.v6" "names"
router "country"; set_ ban_country "de fr"; set_ ban_countrysplit 1; : > "$T/split"
copy country.de.v4 country.de.v6 country.fr.v4; net e.test/6/fr.zone; go
eq "$(head -1 "$T/log" | cut -d';' -f1)$(reloads)" "not loaded at the start: country.fr.v61" "country split"
router "country"; set_ ban_region RIPE; set_ ban_countrysplit 1; set_ ban_protov6 0; copy country.de.v4; go
eq "$(head -1 "$T/log" | cut -d';' -f1)" "not loaded at the start: country.fr.v4" "region"
router "country"; set_ ban_country zz; net e.test/de.zone; go
eq "$(reloads)" 0 "wrong code"
router "asn"; set_ ban_asn 64500; go
eq "$(head -1 "$T/calls")" "fetch https://g.test/AS64500" "provider without a place for it in the address"

# a list of the user's own
router "mine"; echo '{ "mine": { "url_4": "https://m.test/4", "rule": "feed 1" } }' > "$T/custom"; go
grep -q "at the start: mine.v4;" "$T/log" || fail "custom list"
for c in '{ broken' '{}'; do
	router "feodo"; echo "$c" > "$T/custom"; go
	grep -q "at the start: feodo.v4;" "$T/log" || fail "unusable custom file: $c"
done

# the start script runs it, after banIP (START=95)
i="$ROOT/overlay-files/etc/init.d/be7000-banip"
[ -x "$i" ] && [ -x "$ROOT/overlay-files/usr/libexec/be7000-banip" ] || fail "not executable"
[ "$(sed -n 's/^START=//p' "$i")" -gt 95 ] || fail "starts before banIP"
! grep -q respawn "$i" || fail "would run again and again"

echo "ok: be7000-banip"
