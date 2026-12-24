#!/bin/sh
# The packages the user added, across an update.
#
# sysupgrade keeps the settings and drops the packages: after an update of a
# router whose settings live inside the firmware slot (every AC2100, and a
# BE7000 with bigoverlay off) Xray, Tailscale and whatever else was installed
# are gone. /lib/upgrade/miwrt-packages.sh writes their names into the backup,
# and the functions here bring them back once the router is online.
#
# Two scripts use this: be7000-romsync on the BE7000, which also looks after
# settings that outlive the update on a partition of their own, and
# miwrt-packages on every other router. Each sets, after reading this file:
#
#   ROM        the image's own files, normally /rom
#   DB DB_ROM  apk's database and the image's copy of it
#   WORLD WORLD_ROM   the list of packages asked for, and the image's
#   PENDING    names still to be installed, one in a line
#   FEED_HOST  a pattern: the feeds that have to answer before a package counts
#              as gone
#   TAG        the name in the system log
#   WANTED WANTED_HERE   see take_wanted

WANTED=/etc/miwrt/packages.wanted
WANTED_HERE=/overlay/.miwrt_packages_here
SERVICES_OFF=/etc/miwrt/packages.off
INITD=/etc/init.d
RCD=/etc/rc.d
FILES_LOCK=/tmp/miwrt-packages.lock
FAILED=/tmp/miwrt-packages.failed
NO_ROOM=/tmp/miwrt-packages.noroom

# Change files in /etc/miwrt only while no backup is being packed: tar gives
# up when a file on its list is gone, and the update with it. The hook in
# /lib/upgrade holds this lock until sysupgrade is done.
files_locked() {
	(
		flock 9
		"$@"
	) 9>"$FILES_LOCK"
}

# $1 file, from stdin: as a whole or not at all
put_list() {
	cat > "$1.new" && mv "$1.new" "$1" || { rm -f "$1.new"; return 1; }
}

# package names only: world pins base-files and kernel to the image's own
# versions, and those pins must follow the image, not the user
names_of() {
	sed -e 's/[=<>~].*//' -e '/^$/d' -e '/^kernel$/d' -e '/^base-files$/d' "$1" 2>/dev/null | sort -u
}

# A library that carries its date in its name (libubox20260721) comes back
# under a new name in an image that updates it (libubox20261103). The old name
# is in no feed of the new image, and one such name in the world file makes apk
# refuse every "apk add". The image's own copy takes its place, and whatever
# needs the library pulls the new one in, so the old name is left out.
# $1 the image's package names; stdin and stdout: names, one in a line
without_renamed() {
	awk -v list="$1" '
		function stem(n) { return n ~ /[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]$/ ? substr(n, 1, length(n) - 8) : "" }
		BEGIN { while ((getline n < list) > 0) if (stem(n) != "") rom[stem(n)] = 1 }
		!(stem($0) != "" && (stem($0) in rom))
	'
}

# What the user added to the image, one name in a line, with the ones that are
# still waiting to be installed. $1 a work file
added_packages() {
	names_of "$WORLD_ROM" > "$1"
	# an image whose own list cannot be read would make every package look added
	[ -s "$1" ] && { names_of "$WORLD"; names_of "$PENDING"; } | sort -u | grep -vxFf "$1" | without_renamed "$1"
	rm -f "$1"
	return 0
}

# apk's database lists the image's own packages too. One that is empty or cut
# short (a power cut while it was written) makes apk refuse everything, and a
# router that updates in this state would never get its packages back.
db_damaged() {
	grep -q '^P:base-files$' "$DB_ROM/installed" 2>/dev/null || return 1
	! grep -q '^P:base-files$' "$DB/installed" 2>/dev/null
}

# Put the image's database in place of the one in use and note the user's
# packages for the reinstall. $1 their names
reset_db() {
	local f extras="$1"
	# Overwrite through the merged path, not by deleting the overlay's copy:
	# overlayfs keeps serving the deleted upper file until the next mount.
	for f in installed scripts.tar.gz triggers; do
		[ -e "$DB_ROM/$f" ] && ! cmp -s "$DB_ROM/$f" "$DB/$f" && cp -f "$DB_ROM/$f" "$DB/$f"
	done
	rm -f "$DB/lock"
	# world = what the image ships + what the user had added
	{ cat "$WORLD_ROM"; echo "$extras"; } | grep -v '^$' > /tmp/miwrt-packages.world
	cmp -s /tmp/miwrt-packages.world "$WORLD" || cat /tmp/miwrt-packages.world > "$WORLD"
	rm -f /tmp/miwrt-packages.world
	[ -n "$extras" ] && printf '%s\n' $extras | files_locked put_list "$PENDING"
	return 0
}

repair_db() {
	db_damaged || return 0
	local extras
	extras=$(added_packages /tmp/miwrt-packages.rom)
	logger -t "$TAG" "apk's database is damaged, the image's own copy takes its place; user packages: $(echo $extras)"
	reset_db "$extras"
}

# The list that came with the settings. The same file also lies here when a
# backup was made and no update followed: then the packages are installed, or
# the user has removed them since, and it says nothing. A mark at the top of
# the settings volume, which no backup carries and an update wipes with the
# rest, tells the two apart.
take_wanted() {
	files_locked take_wanted_now
}

take_wanted_now() {
	local extras
	if [ ! -f "$WANTED" ]; then
		rm -f "$WANTED_HERE"
		[ -s "$PENDING" ] || rm -f "$SERVICES_OFF"
		return 0
	fi
	if [ ! -e "$WANTED_HERE" ]; then
		names_of "$WORLD_ROM" > /tmp/miwrt-packages.rom
		names_of "$WORLD" > /tmp/miwrt-packages.have
		# BusyBox's grep -v lets nothing through when the pattern file is empty
		[ -s /tmp/miwrt-packages.rom ] || echo > /tmp/miwrt-packages.rom
		[ -s /tmp/miwrt-packages.have ] || echo > /tmp/miwrt-packages.have
		extras=$({ names_of "$WANTED"; names_of "$PENDING"; } | sort -u |
			grep -E '^[A-Za-z0-9][A-Za-z0-9+._-]*$' |
			grep -vxFf /tmp/miwrt-packages.rom | grep -vxFf /tmp/miwrt-packages.have |
			without_renamed /tmp/miwrt-packages.rom)
		rm -f /tmp/miwrt-packages.rom /tmp/miwrt-packages.have
		if [ -n "$extras" ]; then
			logger -t "$TAG" "packages to bring back after the update: $(echo $extras)"
			printf '%s\n' $extras | put_list "$PENDING" || return 0
		fi
	fi
	rm -f "$WANTED" "$WANTED_HERE"
	[ -s "$PENDING" ] || rm -f "$SERVICES_OFF"
}

# The devices on the VPN have no internet while Xray is missing (miwrt-tunnel),
# so it comes back also when nobody noted it: after an update from a version
# that did not write a list yet, or when it was lost in some other way. Not
# after its removal in the app, which switches the VPN off.
want_engine() {
	local p
	p=$(/usr/sbin/miwrt-tunnel engine-wanted 2>/dev/null) || return 0
	case "$p" in miwrt-xray|miwrt-xray-xz) ;; *) return 0 ;; esac
	grep -q xray "$PENDING" 2>/dev/null && return 0
	logger -t "$TAG" "the VPN is switched on and Xray is missing, $p will be installed"
	mkdir -p "${PENDING%/*}"
	{ cat "$PENDING" 2>/dev/null || :; echo "$p"; } | files_locked put_list "$PENDING"
	return 0
}

# The services that were off before the update, one name in a line, without
# those that are on now: that was decided later. $1 the noted list
services_to_keep_off() {
	local s
	for s in $(cat "$1" 2>/dev/null); do
		case "$s" in *[!A-Za-z0-9._-]*) continue ;; esac
		ls "$RCD"/S[0-9]*"$s" 2>/dev/null | sed 's,.*/S[0-9]*,,' | grep -qxF "$s" || echo "$s"
	done
}

# Room a package needs on /overlay before it is tried, in KB. AdGuard Home's
# package has 12 MB; the 32 MB the app asks for are for a first install
room_for() {
	case "$1" in
	miwrt-xray|miwrt-tailscale|tailscale) echo 16384 ;;
	miwrt-xray-xz) echo 9216 ;;
	adguardhome) echo 20480 ;;
	*) echo 3072 ;;
	esac
}

free_kb() {
	df -k /overlay 2>/dev/null | awk 'NR > 1 && NF >= 5 { print $(NF - 2); exit }'
}

# Do the feeds answer? When one of ours is missing nothing may be dropped as
# "not in the feed". Another repository that is down must not hold the
# reinstall back forever, so apk's exit code does not count. Its last line
# does: without it apk did not get as far as the feeds (another apk at work).
feeds_answer() {
	apk --wait 120 update >/tmp/be7000-apk-update.log 2>&1
	grep -q 'distinct packages available' /tmp/be7000-apk-update.log &&
		grep -q "$FEED_HOST" /etc/apk/repositories.d/*.list 2>/dev/null &&
		! grep "$FEED_HOST" /tmp/be7000-apk-update.log | grep -q -i -E "unavailable|no such file|error|warning"
}

# Install what is noted in $PENDING; the feeds have answered. What fails stays
# noted for the next start.
install_pending() {
	local p left="" first="" gone="" stale="" wanted free need=16384 off log=/tmp/be7000-reinstall.log
	off=$(services_to_keep_off "$SERVICES_OFF")
	# A new OpenWrt base renames libraries (libubox20260523 and the like
	# carry their ABI date), so the old names are not in the new feed and
	# one of them fails the whole apk add. Drop what the feed does not
	# have; apk pulls the current libraries in as dependencies anyway.
	for p in $(cat "$PENDING"); do
		if apk search -x "$p" 2>/dev/null | grep -q .; then
			# the devices on the VPN have no internet until Xray is back
			case "$p" in
			*xray*|*tailscale*) first="$first $p" ;;
			*)
				left="$left $p"
				[ "$(room_for "$p")" -le "$need" ] || need=$(room_for "$p") ;;
			esac
		else
			gone="$gone $p"
		fi
	done
	[ -n "$gone" ] && logger -t "$TAG" "not in the feed of this image, dropped:$gone"
	# Such names also have to leave the world file, or apk refuses every
	# add with "no such package". Check the whole file, not only this
	# list, so a router left with stale names by an older run recovers.
	for p in $(names_of "$WORLD"); do
		apk info -e "$p" >/dev/null 2>&1 && continue
		apk search -x "$p" 2>/dev/null | grep -q . && continue
		stale="$stale $p"
	done
	if [ -n "$stale" ]; then
		for p in $stale; do
			awk -v p="$p" '{ n = $0; sub(/[=<>~].*/, "", n) } n != p' "$WORLD" > "$WORLD.tmp" &&
				cat "$WORLD.tmp" > "$WORLD"
			rm -f "$WORLD.tmp"
		done
		logger -t "$TAG" "removed from the world file, not in any feed:$stale"
	fi
	: > "$FAILED"
	: > "$NO_ROOM"
	: > "$log"
	for p in $first; do
		install_one "$p"
	done
	wanted=$left left=""
	for p in $wanted; do
		still_wanted "$p" && left="$left $p"
	done
	free=$(free_kb)
	if [ -n "$left" ] && { [ "${free:-0}" -lt "$need" ] || ! apk --wait 120 add $left >>"$log" 2>&1; }; then
		# one bad package should not keep the others out, and with little
		# room each one is weighed on its own
		for p in $left; do
			install_one "$p"
		done
	fi
	for p in $off; do
		[ -x "$INITD/$p" ] || continue
		"$INITD/$p" disable
		"$INITD/$p" stop
		logger -t "$TAG" "$p stays switched off, as before the update"
	done >/dev/null 2>&1
	files_locked keep_failed
	no_room_alert
	if [ -s "$PENDING" ]; then
		logger -t "$TAG" "reinstalled after image change, except (retry next boot): $(tr '\n' ' ' < "$PENDING")"
	else
		logger -t "$TAG" "reinstalled after image change:$first$left"
	fi
	rm -f "$FAILED" "$NO_ROOM"
}

# The app takes a package off the list when it is removed there in the meantime
still_wanted() {
	tr ' ' '\n' < "$PENDING" 2>/dev/null | grep -qxF "$1"
}

# What failed and is still wanted stays on the list
keep_failed() {
	local p left=""
	for p in $(cat "$FAILED"); do
		still_wanted "$p" && left="$left $p"
	done
	if [ -n "$left" ]; then
		printf '%s\n' $left | put_list "$PENDING"
	else
		rm -f "$PENDING" "$SERVICES_OFF"
	fi
}

# Said in the app, once a week at most: it is tried again at every start
no_room_alert() {
	[ -s "$NO_ROOM" ] || return 0
	NAMES=$(tr '\n' ' ' < "$NO_ROOM") ucode -e "import * as hub from 'miwrt.hub';
		hub.locked(() => hub.add_alert('router', 'No room for a package',
			'After the update there was not enough free storage to install this again: ' + trim(getenv('NAMES')) + '. Remove something under System, Software, then restart the router.',
			'warning', 'packages-room', 604800));" >/dev/null 2>&1
	return 0
}

install_one() {
	local free
	still_wanted "$1" || return 0
	free=$(free_kb)
	if [ -n "$free" ] && [ "$free" -lt "$(room_for "$1")" ]; then
		logger -t "$TAG" "no room for $1: $free KB free"
		echo "$1" >> "$FAILED"
		echo "$1" >> "$NO_ROOM"
		return 0
	fi
	apk --wait 120 add "$1" >>/tmp/be7000-reinstall.log 2>&1 || echo "$1" >> "$FAILED"
}

# In the background: wait for the internet and the feeds, then install.
# $1 a function that says whether the feed list fits this image (optional)
reinstall_pending() {
	[ -s "$PENDING" ] || return 0
	(
		# wait for a route to the outside, give up quietly after ten minutes
		i=0
		while [ $i -lt 60 ]; do
			ip route show default 2>/dev/null | grep -q default && break
			sleep 10; i=$((i + 1))
		done
		# Asked before the feed list names this image's feeds, apk would bring
		# back packages built for the previous image. Wait for be7000-feeds,
		# five minutes at most.
		i=0
		while [ -n "$1" ] && [ $i -lt 30 ]; do
			"$1" && break
			sleep 10; i=$((i + 1))
		done
		sleep 15
		# Downloads from GitHub Pages occasionally get reset mid-way, and the
		# internet may come up long after the router: five tries close
		# together, then one every ten minutes for a day.
		n=0
		while ! feeds_answer; do
			n=$((n + 1))
			[ $n = 5 ] && logger -t "$TAG" "feed not reachable after $n tries, trying again every ten minutes"
			[ $n -ge 150 ] && exit 0
			if [ $n -lt 5 ]; then sleep 20; else sleep 600; fi
		done
		install_pending
	) </dev/null >/dev/null 2>&1 &
}
