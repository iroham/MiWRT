#!/bin/sh
# The packet budget of the two discovery repeaters (miwrt-mdns-reflector, miwrt-discovery-relay): a
# flood on one network must not be repeated onto the other, ordinary discovery must pass untouched.
# Runs the real tools on a stand-in for nixio that plays a list of "second socket packets" lines and
# counts what is sent on. Needs lua (5.1, as on the routers).   LUA=path
set -eu
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
LUA=${LUA:-lua}
T=$(mktemp -d "${TMPDIR:-/tmp}/budget.XXXXXX")
trap 'rm -rf "$T"' EXIT HUP INT TERM
fail() { echo "FAIL: $*" >&2; exit 1; }
command -v "$LUA" >/dev/null 2>&1 || fail "lua is needed"

cat > "$T/nixio.lua" <<'L'
-- sockets are numbered in the order the tool opens them; the play list is read from PLAY
local M, socks, clock, sent = {}, {}, 0, 0
os.time = function() return clock end
local steps = {}
for line in io.lines(os.getenv("PLAY")) do
	local t, s, n = line:match("^(%-?%d+) (%d+) (%d+)$")
	steps[#steps + 1] = { t = tonumber(t), s = tonumber(s), n = tonumber(n) }
end
M.bit = { band = function(a, b) return (a == b) and b or 0 end }
function M.poll_flags() return 1 end
function M.getifaddrs()
	return { { name = "br-lan", family = "inet", addr = "192.168.1.1" }, { name = "br-iot", family = "inet", addr = "192.168.2.1" } }
end
function M.socket()
	local s = { pending = 0 }
	function s:setsockopt() return true end
	function s:bind() return true end
	function s:recvfrom() self.pending = self.pending - 1; return "packet", "192.168.2.50" end
	function s:sendto() sent = sent + 1; return true end
	socks[#socks + 1] = s
	return s
end
function M.poll(fds)
	local busy = 0
	for _, f in ipairs(fds) do if f.fd.pending > 0 then busy = busy + 1 end end
	if busy == 0 then
		local st = table.remove(steps, 1)
		if not st then print(sent); os.exit(0) end
		clock = st.t
		socks[st.s].pending = st.n
	end
	local n = 0
	for _, f in ipairs(fds) do f.revents = (f.fd.pending > 0) and 1 or 0; n = n + f.revents end
	return n
end
return M
L

# play TOOL "lines": how many packets the tool sent on
play() {
	printf '%s\n' "$2" > "$T/play"
	PLAY="$T/play" "$LUA" -e "package.path = '$T/?.lua;' .. package.path" "$1" 2>&1
}
want() { [ "$2" = "$3" ] || fail "$1: $2 packets were sent on, $3 expected"; }
seconds() { i=0; while [ $i -lt "$1" ]; do echo "$i $2 $3"; [ -z "${4:-}" ] || echo "$i $4 $3"; i=$((i + 1)); done; }

# ---- mDNS between the main network (socket 1) and IoT (socket 2): 30 a second after a burst of 120, each way
M="$ROOT/overlay-files/usr/sbin/miwrt-mdns-reflector"
want "a flood from IoT in one second" "$(play "$M" "0 2 1000")" 120
want "a flood from IoT for ten seconds" "$(play "$M" "$(seconds 10 2 1000)")" 390
want "a flood from the main network" "$(play "$M" "0 1 1000")" 120
want "a flood one way leaves the other way alone" "$(play "$M" "0 2 1000
0 1 50")" 170
want "twenty packets a second both ways for a minute" "$(play "$M" "$(seconds 60 1 20 2)")" 2400
want "twenty devices joining in the same second" "$(play "$M" "0 2 100")" 100
want "a quiet spell gives the burst back, not more" "$(play "$M" "0 2 1000
100 2 1000")" 240
want "a clock set back gives nothing" "$(play "$M" "100 2 1000
50 2 1000
51 2 1000")" 150

# ---- smart-home announcements from IoT (sockets 2 and 3, the two ports): 20 a second after a burst of 60
D="$ROOT/overlay-files/usr/sbin/miwrt-discovery-relay"
want "a flood of announcements" "$(play "$D" "0 2 1000")" 60
want "a flood on both ports shares one budget" "$(play "$D" "0 2 1000
0 3 1000")" 60
want "a flood of announcements for ten seconds" "$(play "$D" "$(seconds 10 3 1000)")" 240
want "a hundred devices, each once in five seconds, for a minute" "$(play "$D" "$(seconds 60 2 10 3)")" 1200

echo "discovery budget: all passed"
