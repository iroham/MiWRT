# sysupgrade reads this before it packs the settings: the names of the packages
# the user added go into the backup, and the router installs them again after
# the update (see /lib/functions/miwrt-packages.sh).

miwrt_packages_note() {
	[ -s /rom/etc/apk/world ] && [ -r /lib/functions/miwrt-packages.sh ] || return 0
	# Held until sysupgrade ends: a reinstall that is still at work leaves the
	# files alone that go into the archive (files_locked in the library).
	if ( : > /tmp/miwrt-packages.lock ) 2>/dev/null; then
		exec 9>/tmp/miwrt-packages.lock
		flock 9
	fi
	(
		. /lib/functions/miwrt-packages.sh
		WORLD=/etc/apk/world
		WORLD_ROM=/rom/etc/apk/world
		PENDING=/etc/miwrt/packages.pending
		[ -f /etc/be7000-reinstall ] && PENDING=/etc/be7000-reinstall
		# one that went away between sysupgrade's search and the lock
		for f in "$PENDING" "$PENDING.new" "$WANTED" "$WANTED.new" "$SERVICES_OFF" "$SERVICES_OFF.new"; do
			[ -e "$f" ] || { grep -qxF "$f" "$1" && grep -vxF "$f" "$1" > /tmp/miwrt-packages.list && cat /tmp/miwrt-packages.list > "$1"; }
		done
		rm -f /tmp/miwrt-packages.list
		names=$(added_packages /tmp/miwrt-packages.note)
		if [ -z "$names" ]; then
			# a list from an earlier backup, already in the file list if so
			[ -f "$WANTED" ] && : > "$WANTED"
			exit 0
		fi
		# the mark first: a list without it would be taken for one that came
		# with an update
		touch "$WANTED_HERE" || exit 0
		mkdir -p "${WANTED%/*}"
		[ "$names" = "$(cat "$WANTED")" ] || echo "$names" > "$WANTED"
		# which of their services the user had switched off: installing a
		# package switches its service on
		for s in /etc/init.d/*; do
			[ -x "$s" ] && [ ! -e "/rom$s" ] || continue
			"$s" enabled >/dev/null 2>&1 || echo "${s##*/}"
		done > "$SERVICES_OFF"
		for f in "$WANTED" "$SERVICES_OFF"; do
			# not written, the storage is full: tar would fail over it
			[ -f "$f" ] || continue
			grep -qxF "$f" "$1" || echo "$f" >> "$1"
		done
	) 2>/dev/null
	# never a reason to stop an update
	return 0
}

append sysupgrade_init_conffiles miwrt_packages_note
