#!/bin/sh
# be7000-docker: the firewall rule that keeps the internet away from the ports containers publish.
# It is made when the firewall is set up for Docker and once on a router that had Docker before, it is
# an ordinary rule the owner can switch off or delete, and it does not come back. Where fw4 puts it
# (before "ct status dnat accept" in forward_wan) was checked with "fw4 print". Needs OpenWrt's uci.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
command -v uci >/dev/null || { echo "uci is not installed" >&2; exit 2; }
T=$(mktemp -d "${TMPDIR:-/tmp}/dockerwan.XXXXXX")
trap 'rm -rf "$T"' EXIT HUP INT TERM
fail() { echo "FAIL: $*" >&2; exit 1; }
REAL_UCI=$(command -v uci)
mkdir -p "$T/bin" "$T/cfg" "$T/init.d" "$T/uci-save"
printf '#!/bin/sh\nexec "%s" -t "%s" -c "%s" "$@"\n' "$REAL_UCI" "$T/uci-save" "$T/cfg" > "$T/bin/uci"
printf '#!/bin/sh\necho "$0 $*" >> "%s/calls"\nexit 0\n' "$T" > "$T/init.d/firewall"
cp "$T/init.d/firewall" "$T/init.d/dockerd"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/sysctl"
printf '#!/bin/sh\necho "$*" >> "%s/syslog"\n' "$T" > "$T/bin/logger"
chmod +x "$T/bin"/* "$T/init.d"/*
sed -e "s#/etc/init.d/#$T/init.d/#g" "$ROOT/overlay-files/usr/sbin/be7000-docker" > "$T/docker"
PATH="$T/bin:$PATH"; export PATH
SH=sh; [ -e /proc/$$/exe ] && case "$(readlink /proc/$$/exe)" in *busybox*) SH="busybox sh" ;; *dash*) SH=dash ;; esac
docker() { $SH "$T/docker" "$@"; }
get() { uci -q get "$1" || true; }
R=firewall.be7000_docker_wan_in

# $1 name of the wan zone, $2 "docker" to have Docker's zone
config() {
	: > "$T/calls"; : > "$T/syslog"
	printf "config globals 'globals'\n\toption data_root '/opt/docker/'\n" > "$T/cfg/dockerd"
	printf "config interface 'lan'\n\tlist ipaddr '192.168.1.1/24'\n\tlist ipaddr '10.9.0.1/24'\n\nconfig interface 'guest'\n\toption ipaddr '172.20.0.1/16'\n" > "$T/cfg/network"
	printf "config core 'main'\n\toption lang 'auto'\n" > "$T/cfg/luci"
	cat > "$T/cfg/firewall" <<W
config defaults
	option forward 'REJECT'

config zone
	option name 'lan'
	list network 'lan'
	option forward 'ACCEPT'

config zone '$1'
	option name '$1'
	list network 'wan'
	option masq '1'
	option forward 'REJECT'

config redirect
	option name 'a-port-forward'
	option src '$1'
	option dest 'lan'
	option src_dport '2222'
	option dest_ip '192.168.1.50'
	option dest_port '22'
W
	[ "${2:-}" = docker ] || return 0
	cat >> "$T/cfg/firewall" <<'W'

config zone
	option name 'docker'
	option input 'ACCEPT'
	option output 'ACCEPT'
	option forward 'ACCEPT'
	list network 'docker'
W
}
rules() { uci -q show firewall | grep -c "=rule\$" || true; }
is_rule() {
	[ "$(get $R)" = rule ] && [ "$(get $R.src)" = "$1" ] && [ "$(get $R.dest)" = docker ] && [ "$(get $R.target)" = REJECT ] &&
		[ "$(get $R.proto)" = all ] && [ "$(get $R.name)" = "Docker-no-access-from-$1" ] && [ -z "$(get $R.enabled)" ]
}

# setting the firewall up for Docker makes the rule with the rest
config wan docker
docker firewall > "$T/out" 2>&1 || fail "firewall set-up failed: $(cat "$T/out")"
is_rule wan || fail "the firewall set-up made no rule from wan to docker: $(uci -q show $R)"
[ "$(get firewall.be7000_docker_lan.dest)" = docker ] && [ "$(get firewall.be7000_docker_wan.src)" = docker ] || fail "the forwardings are missing"
grep -q "Docker-no-access-from-wan" "$T/out" || fail "the set-up does not name the rule"
grep -q "firewall reload" "$T/calls" || fail "the firewall was not reloaded"
[ "$(docker firewall --check)" = ok ] || fail "the check does not pass after the set-up"
# again: one rule, not two
docker firewall >/dev/null 2>&1; docker wan-rule
[ "$(rules)" = 1 ] || fail "the rule was made $(rules) times"

# a router that had Docker before the rule existed gets it once, without a firewall reload (first boot)
config wan docker
uci -q batch <<'W' >/dev/null
add_list firewall.@zone[2].device='docker0'
set firewall.be7000_docker_lan=forwarding
set firewall.be7000_docker_lan.src='lan'
set firewall.be7000_docker_lan.dest='docker'
commit firewall
W
[ "$(docker firewall --check 2>/dev/null || true)" != "" ] || fail "test setup"
docker wan-rule || fail "wan-rule failed"
is_rule wan || fail "a router that had Docker got no rule: $(uci -q show $R)"
[ ! -s "$T/calls" ] || fail "wan-rule reloaded the firewall: $(cat "$T/calls")"
grep -q "Docker-no-access-from-wan added" "$T/syslog" || fail "the new rule is not in the log"
[ "$(get dockerd.globals.be7000_wan_rule)" = 1 ] || fail "it is not noted that the rule was made"
[ "$(get dockerd.globals.data_root)" = /opt/docker/ ] || fail "Docker's own settings were changed"
# the first-boot script calls exactly this
grep -q '/usr/sbin/be7000-docker wan-rule' "$ROOT/overlay-files/etc/uci-defaults/98-be7000-docker-wan" || fail "no first-boot script for routers that had Docker"
[ -x "$ROOT/overlay-files/etc/uci-defaults/98-be7000-docker-wan" ] || fail "the first-boot script cannot be run"

# the owner switches it off: it stays off, at the next update and when the firewall is set up again
uci set $R.enabled=0; uci commit firewall
docker wan-rule; docker firewall >/dev/null 2>&1
[ "$(get $R.enabled)" = 0 ] && [ "$(rules)" = 1 ] || fail "a rule that was switched off came back"
# the owner deletes it: it is not made again
uci delete $R; uci commit firewall
docker wan-rule; docker firewall >/dev/null 2>&1
[ -z "$(get $R)" ] && [ "$(rules)" = 0 ] || fail "a rule that was deleted came back"
# the owner's own accept rule above it is left where it is
config wan docker
uci -q batch <<'W' >/dev/null
set firewall.open=rule
set firewall.open.name='open-one-container'
set firewall.open.src='wan'
set firewall.open.dest='docker'
set firewall.open.dest_port='9443'
set firewall.open.target='ACCEPT'
commit firewall
W
docker wan-rule
[ "$(uci -q show firewall | grep '=rule$' | head -n 1)" = "firewall.open=rule" ] && is_rule wan || fail "the rule was put above the owner's accept rule"

# port forwards to a container made by hand stay open, each for just what it names
config wan docker
redirect() { # name, dest, dest_ip, more lines
	printf "\nconfig redirect\n\toption name '%s'\n\toption src 'wan'\n\toption dest '%s'\n\toption src_dport '8443'\n\toption dest_ip '%s'\n%s\n" "$1" "$2" "$3" "${4:-}" >> "$T/cfg/firewall"
}
redirect proxy lan 172.18.0.5 "	option dest_port '443'
	list proto 'tcp'
	option src_ip '203.0.113.0/24'"
redirect 'My Vault' docker 172.17.0.3
redirect off docker 172.17.0.4 "	option enabled '0'"
redirect offword docker 172.17.0.4 "	option enabled 'off'"
redirect second-lan lan 10.9.0.20
redirect guest-host lan 172.20.3.4
printf "\nconfig redirect\n\toption name 'everything'\n\toption src 'wan'\n\toption dest 'docker'\n\toption proto 'all'\n\toption dest_ip '172.17.0.8'\n" >> "$T/cfg/firewall"
redirect snat docker 172.17.0.6 "	option target 'SNAT'"
docker wan-rule
F=firewall.be7000_docker_fwd
[ "$(uci -q show firewall | grep '=rule$' | tr '\n' ' ')" = "${F}1=rule ${F}2=rule ${F}3=rule $R=rule " ] || fail "the forwards to containers did not get their rules, in front of the other one: $(uci -q show firewall | grep '=rule$')"
[ "$(get ${F}1.name) $(get ${F}1.dest) $(get ${F}1.dest_ip) $(get ${F}1.dest_port) $(get ${F}1.proto) $(get ${F}1.src_ip) $(get ${F}1.target)" = "Docker-forward-proxy docker 172.18.0.5 443 tcp 203.0.113.0/24 ACCEPT" ] || fail "rule of the first forward: $(uci -q show ${F}1)"
[ "$(get ${F}2.name) $(get ${F}2.dest_ip) $(get ${F}2.dest_port) $(get ${F}2.proto)" = "Docker-forward-My Vault 172.17.0.3 8443 " ] || fail "rule of the second forward: $(uci -q show ${F}2)"
[ "$(get ${F}3.name) $(get ${F}3.dest_ip) $(get ${F}3.dest_port) $(get ${F}3.proto)" = "Docker-forward-everything 172.17.0.8  all" ] || fail "rule of a forward of all ports: $(uci -q show ${F}3)"
grep -q "stay open.*proxy,My Vault,everything$" "$T/syslog" || fail "the forwards that stay open are not in the log"

# another name for the wan zone
config internet docker
docker wan-rule
is_rule internet || fail "a wan zone with another name: $(uci -q show $R)"
# no Docker zone: nothing is added, nothing is noted, so the rule can still come with Docker later
config wan
docker wan-rule || fail "wan-rule fails without Docker"
[ -z "$(get $R)" ] && [ -z "$(get dockerd.globals.be7000_wan_rule)" ] || fail "a rule was made without a docker zone"
cat >> "$T/cfg/firewall" <<'W'

config zone
	option name 'docker'
	list network 'docker'
W
docker wan-rule
is_rule wan || fail "the rule was not made once Docker's zone was there"
echo "docker wan rule: OK"
