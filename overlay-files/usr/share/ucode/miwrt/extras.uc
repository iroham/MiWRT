// MiWRT hub, second part: Wi-Fi settings, guest Wi-Fi, firmware, blocked threats, connection test, summaries.
'use strict';

import { readfile, writefile, stat, unlink, lsdir } from 'fs';
import { connect } from 'ubus';
import { cursor } from 'uci';
import * as hub from 'miwrt.hub';

const ETC = '/etc/miwrt';
const RUN = '/tmp/miwrt';
const BANDS = { '2g': '2.4 GHz', '5g': '5 GHz', '6g': '6 GHz' };
const NET_LABEL = { lan: 'Main', iot: 'IoT', guest: 'Guest' };

export function valid_ssid(s) {
	return type(s) == 'string' && length(s) >= 1 && length(s) <= 32 && !match(s, /[[:cntrl:]]/);
};

export function valid_key(k) {
	return type(k) == 'string' && length(k) >= 8 && length(k) <= 63 && match(k, /^[ -~]+$/s) != null;
};

function sid_ok(c, sid) {
	return type(sid) == 'string' && match(sid, /^[A-Za-z0-9_]{1,40}$/s) && c.get('wireless', sid) == 'wifi-iface';
}

/* The 5 GHz modes of the BE7000 (be7000-5g-split) make and remove networks: in MLO, X and its copy
   for the lower radio X_low are parked and X_mlo is on air. A schedule belongs to X and X_low, so
   that it outlives a change of the mode. */

/* The networks the schedule of this network is kept under. */
function schedule_ids(c, sid) {
	if (c.get('wireless', sid, 'be7000_mlo') != '1') return [ sid ];
	let base = replace(sid, /_mlo$/s, '');
	let ids = filter([ base, base + '_low' ], x => sid_ok(c, x));
	return length(ids) ? ids : [ sid ];
}

/* The networks a schedule kept under this name switches now. */
function schedule_targets(c, sid) {
	if (sid_ok(c, sid)) {
		if (c.get('wireless', sid, 'be7000_mlo_off') != '1') return [ sid ];
		let mlo = replace(sid, /_low$/s, '') + '_mlo';
		return sid_ok(c, mlo) ? [ mlo ] : [];
	}
	// a name from before the mode was changed
	let base = match(sid, /^([A-Za-z0-9_]+)_mlo$/s)?.[1];
	return base ? filter([ base, base + '_low' ], x => sid_ok(c, x)) : [];
}

// ---------- Wi-Fi ----------

export function wifi_list() {
	let c = cursor(), conn = connect(), radios = [], nets = [];
	let live = {}, sched = hub.load(ETC + '/settings.json', {}).wifi_schedule ?? {}, off = hub.load(ETC + '/wifi-off.json', []);
	for (let rname, r in (conn.call('network.wireless', 'status') ?? {}))
		for (let i in (r.interfaces ?? []))
			if (i.section) live[i.section] = { ifname: i.ifname, up: !!r.up };
	c.foreach('wireless', 'wifi-device', r => {
		push(radios, { id: r['.name'], band: BANDS[r.band] ?? r.band, channel: r.channel, width: r.htmode, country: r.country, enabled: r.disabled != '1' });
	});
	c.foreach('wireless', 'wifi-iface', w => {
		// parked by the MLO mode: the MLO network made from it is the one on air
		if (w.mode != 'ap' || w.be7000_mlo_off == '1') return;
		let dev = type(w.device) == 'array' ? w.device[0] : w.device;
		let radio = filter(radios, r => r.id == dev)[0] ?? {};
		let clients = 0, l = live[w['.name']];
		if (l?.ifname) clients = length(conn.call('iwinfo', 'assoclist', { device: l.ifname })?.results ?? []);
		push(nets, { id: w['.name'], ssid: w.ssid, band: radio.band, network: NET_LABEL[w.network] ?? w.network, guest: w.network == 'guest',
			enabled: w.disabled != '1' && radio.enabled !== false, hidden: w.hidden == '1',
			security: w.encryption == 'none' ? 'Open' : (match(w.encryption ?? '', /sae/) ? (match(w.encryption, /mixed/) ? 'WPA2 / WPA3' : 'WPA3') : 'WPA2'),
			clients, schedule: sched[schedule_ids(c, w['.name'])[0]] ?? sched[w['.name']] ?? null, off_by_schedule: (w['.name'] in off) });
	});
	return { networks: nets, radios };
};

/* Name and password of one Wi-Fi network, for the QR code. Asked for only when the user opens it. */
export function wifi_secret(sid) {
	let c = cursor();
	if (!sid_ok(c, sid)) return { error: 'That Wi-Fi network no longer exists.' };
	let enc = c.get('wireless', sid, 'encryption') ?? 'none';
	return { ssid: c.get('wireless', sid, 'ssid'), key: enc == 'none' ? '' : (c.get('wireless', sid, 'key') ?? ''), open: enc == 'none', hidden: c.get('wireless', sid, 'hidden') == '1' };
};

function reload_wifi_soon() {
	// answer the app first, then restart the radios
	system('(sleep 2; wifi reload) >/dev/null 2>&1 &');
}

export function wifi_update(sid, b) {
	return hub.locked(() => {
		let c = cursor();
		if (!sid_ok(c, sid)) return 'That Wi-Fi network no longer exists.';
		let changed = false;
		if ('ssid' in b) {
			if (!valid_ssid(b.ssid)) return 'A Wi-Fi name needs 1 to 32 characters.';
			if (b.ssid != c.get('wireless', sid, 'ssid')) { c.set('wireless', sid, 'ssid', b.ssid); changed = true; }
		}
		if ('key' in b) {
			if (!valid_key(b.key)) return 'A Wi-Fi password needs 8 to 63 characters (letters, digits and common symbols).';
			if ((c.get('wireless', sid, 'encryption') ?? 'none') == 'none') return 'This network is open. Set its security on the router\'s web page first.';
			if (b.key != c.get('wireless', sid, 'key')) { c.set('wireless', sid, 'key', b.key); changed = true; }
		}
		if ('enabled' in b) {
			let want = b.enabled ? '0' : '1';
			if (want != (c.get('wireless', sid, 'disabled') ?? '0')) { c.set('wireless', sid, 'disabled', want); changed = true; }
		}
		if (type(b.schedule) == 'object') {
			let sc = b.schedule, days = sort(filter(type(sc.days) == 'array' ? sc.days : [], d => type(d) == 'int' && d >= 1 && d <= 7));
			let tm = t => type(t) == 'string' && match(t, /^([01][0-9]|2[0-3]):[0-5][0-9]$/s) != null;
			if (sc.enabled && (!tm(sc.from) || !tm(sc.to) || sc.from == sc.to)) return 'Choose a start and an end time that differ.';
			if (sc.enabled && !length(days)) return 'Choose at least one day.';
			let st = hub.load(ETC + '/settings.json', {});
			st.wifi_schedule = st.wifi_schedule ?? {};
			delete st.wifi_schedule[sid];
			for (let id in schedule_ids(c, sid)) {
				if (sc.enabled) st.wifi_schedule[id] = { enabled: true, from: sc.from, to: sc.to, days };
				else delete st.wifi_schedule[id];
			}
			hub.save(ETC + '/settings.json', st);
		}
		if (!changed) return null;
		writefile(ETC + '/wireless.prev', readfile('/etc/config/wireless') ?? '');   // one step back, by hand: cp /etc/miwrt/wireless.prev /etc/config/wireless; wifi reload
		system([ 'chmod', '600', ETC + '/wireless.prev' ]);
		c.commit('wireless');
		hub.add_alert('router', 'Wi-Fi settings changed', `${c.get('wireless', sid, 'ssid')}: from the app.`, 'info');
		reload_wifi_soon();
		return null;
	});
};

// ---------- guest Wi-Fi ----------

export function random_key() {
	// 12 characters without look-alikes
	let abc = 'abcdefghjkmnpqrstuvwxyz23456789', raw = hexenc(hub.random_bytes(12)), out = '';
	for (let i = 0; i < 12; i++) out += substr(abc, int(substr(raw, i * 2, 2), 16) % length(abc), 1);
	return out;
};

/* A free 192.168.N.0/24 for a network of its own, N from..to: not in use on any interface that is up,
   and not the address of any interface in the settings (one that is not up yet included). */
function free_subnet(conn, c, from, to) {
	let used = {};
	let mark = a => { if (type(a) == 'string') used[join('.', slice(split(split(a, '/')[0], '.'), 0, 3))] = true; };
	for (let i in (conn.call('network.interface', 'dump')?.interface ?? []))
		for (let a in (i['ipv4-address'] ?? [])) mark(a.address);
	c.foreach('network', 'interface', s => {
		for (let a in (type(s.ipaddr) == 'array' ? s.ipaddr : [ s.ipaddr ])) mark(a);
	});
	for (let n = from; n <= to; n++) if (!used[`192.168.${n}`]) return `192.168.${n}`;
	return null;
}

function guest_subnet(conn, c) {
	return free_subnet(conn, c ?? cursor(), 50, 59);
}

export function guest_status() {
	let c = cursor(), ifaces = [], s = hub.settings();
	c.foreach('wireless', 'wifi-iface', w => { if (w.network == 'guest' && match(w['.name'], /^miwrt_guest_/)) push(ifaces, w); });
	if (!length(ifaces)) return { exists: false, enabled: false };
	return { exists: true, enabled: length(filter(ifaces, w => w.disabled != '1')) > 0, ssid: ifaces[0].ssid, key: ifaces[0].key,
		until: s.guest_until > time() ? s.guest_until : null };
};

/* Creates the guest network the first time: its own bridge, addresses and firewall zone.
   Guests reach the internet and nothing in the house, and cannot see each other. */
export function guest_create(c, conn, ssid, key) {
	let net = guest_subnet(conn, c);
	if (!net) return 'No free address range for a guest network.';
	c.set('network', 'miwrt_br_guest', 'device');
	c.set('network', 'miwrt_br_guest', 'name', 'br-guest');
	c.set('network', 'miwrt_br_guest', 'type', 'bridge');
	c.set('network', 'miwrt_br_guest', 'bridge_empty', '1');
	c.set('network', 'guest', 'interface');
	c.set('network', 'guest', 'proto', 'static');
	c.set('network', 'guest', 'device', 'br-guest');
	c.set('network', 'guest', 'ipaddr', net + '.1/24');

	c.set('dhcp', 'guest', 'dhcp');
	c.set('dhcp', 'guest', 'interface', 'guest');
	c.set('dhcp', 'guest', 'start', '10');
	c.set('dhcp', 'guest', 'limit', '200');
	c.set('dhcp', 'guest', 'leasetime', '2h');
	c.set('dhcp', 'guest', 'dhcpv4', 'server');

	c.set('firewall', 'miwrt_guest', 'zone');
	c.set('firewall', 'miwrt_guest', 'name', 'guest');
	c.set('firewall', 'miwrt_guest', 'network', [ 'guest' ]);
	c.set('firewall', 'miwrt_guest', 'input', 'REJECT');
	c.set('firewall', 'miwrt_guest', 'output', 'ACCEPT');
	c.set('firewall', 'miwrt_guest', 'forward', 'REJECT');
	c.set('firewall', 'miwrt_guest_wan', 'forwarding');
	c.set('firewall', 'miwrt_guest_wan', 'src', 'guest');
	c.set('firewall', 'miwrt_guest_wan', 'dest', 'wan');
	for (let r in [ [ 'dhcp', 'udp', '67' ], [ 'dns', 'tcp udp', '53' ] ]) {
		let sid = 'miwrt_guest_' + r[0];
		c.set('firewall', sid, 'rule');
		c.set('firewall', sid, 'name', 'Guest: ' + uc(r[0]));
		c.set('firewall', sid, 'src', 'guest');
		c.set('firewall', sid, 'proto', r[1]);
		c.set('firewall', sid, 'dest_port', r[2]);
		c.set('firewall', sid, 'target', 'ACCEPT');
	}

	let n = 0;
	c.foreach('wireless', 'wifi-device', r => {
		let sid = 'miwrt_guest_' + r['.name'];
		if (!match(sid, /^[A-Za-z0-9_]+$/s)) return;
		c.set('wireless', sid, 'wifi-iface');
		c.set('wireless', sid, 'device', r['.name']);
		c.set('wireless', sid, 'mode', 'ap');
		c.set('wireless', sid, 'network', 'guest');
		c.set('wireless', sid, 'ssid', ssid);
		c.set('wireless', sid, 'encryption', 'psk2');
		c.set('wireless', sid, 'key', key);
		c.set('wireless', sid, 'isolate', '1');
		c.set('wireless', sid, 'disabled', '1');
		n++;
	});
	if (!n) return 'This router has no Wi-Fi radio to put a guest network on.';
	hub.adguard_dhcp_sync(c);
	return null;
};

// ---------- IoT Wi-Fi ----------

export function iot_status() {
	let c = cursor(), ifaces = [];
	c.foreach('wireless', 'wifi-iface', w => { if (w.network == 'iot' && match(w['.name'], /^miwrt_iot_/)) push(ifaces, w); });
	return { exists: c.get('network', 'iot') == 'interface', ours: length(ifaces) > 0,
		ssid: ifaces[0]?.ssid, key: ifaces[0]?.key, internet: c.get('firewall', 'miwrt_iot_wan') == 'forwarding' };
};

/* A network for smart-home devices: its own bridge, addresses and firewall zone, on 2.4 GHz (or on
   every band). The devices reach the internet (unless that is turned off) and the router's DHCP and
   DNS; the main network can reach them, so phones and hubs can still control them, but they cannot
   start a connection into the main network. WPA2 only: many of these devices cannot join WPA3. */
export function iot_create(c, conn, o) {
	let net = free_subnet(conn, c, 60, 69);
	if (!net) return 'No free address range for an IoT network.';
	c.set('network', 'miwrt_br_iot', 'device');
	c.set('network', 'miwrt_br_iot', 'name', 'br-iot');
	c.set('network', 'miwrt_br_iot', 'type', 'bridge');
	c.set('network', 'miwrt_br_iot', 'bridge_empty', '1');
	c.set('network', 'iot', 'interface');
	c.set('network', 'iot', 'proto', 'static');
	c.set('network', 'iot', 'device', 'br-iot');
	c.set('network', 'iot', 'ipaddr', net + '.1/24');

	c.set('dhcp', 'iot', 'dhcp');
	c.set('dhcp', 'iot', 'interface', 'iot');
	c.set('dhcp', 'iot', 'start', '10');
	c.set('dhcp', 'iot', 'limit', '200');
	c.set('dhcp', 'iot', 'leasetime', '12h');
	c.set('dhcp', 'iot', 'dhcpv4', 'server');

	c.set('firewall', 'miwrt_iot', 'zone');
	c.set('firewall', 'miwrt_iot', 'name', 'iot');
	c.set('firewall', 'miwrt_iot', 'network', [ 'iot' ]);
	c.set('firewall', 'miwrt_iot', 'input', 'REJECT');
	c.set('firewall', 'miwrt_iot', 'output', 'ACCEPT');
	c.set('firewall', 'miwrt_iot', 'forward', 'REJECT');
	c.set('firewall', 'miwrt_lan_iot', 'forwarding');
	c.set('firewall', 'miwrt_lan_iot', 'src', 'lan');
	c.set('firewall', 'miwrt_lan_iot', 'dest', 'iot');
	if (o.internet) {
		c.set('firewall', 'miwrt_iot_wan', 'forwarding');
		c.set('firewall', 'miwrt_iot_wan', 'src', 'iot');
		c.set('firewall', 'miwrt_iot_wan', 'dest', 'wan');
	}
	// DHCP and DNS from the router, and the announcements the discovery relay and the mDNS repeater
	// listen for on this network (/usr/sbin/miwrt-discovery-relay, miwrt-mdns-reflector)
	for (let r in [ [ 'dhcp', 'udp', '67', 'DHCP' ], [ 'dns', 'tcp udp', '53', 'DNS' ], [ 'mdns', 'udp', '5353', 'mDNS' ],
			[ 'discovery', 'udp', '6666-6667', 'device discovery' ] ]) {
		let sid = 'miwrt_iot_' + r[0];
		c.set('firewall', sid, 'rule');
		c.set('firewall', sid, 'name', 'IoT: ' + r[3]);
		c.set('firewall', sid, 'src', 'iot');
		c.set('firewall', sid, 'proto', r[1]);
		c.set('firewall', sid, 'dest_port', r[2]);
		c.set('firewall', sid, 'target', 'ACCEPT');
	}

	let n = 0;
	c.foreach('wireless', 'wifi-device', r => {
		if (!o.all_bands && r.band != '2g') return;
		let sid = 'miwrt_iot_' + r['.name'];
		if (!match(sid, /^[A-Za-z0-9_]+$/s)) return;
		c.set('wireless', sid, 'wifi-iface');
		c.set('wireless', sid, 'device', r['.name']);
		c.set('wireless', sid, 'mode', 'ap');
		c.set('wireless', sid, 'network', 'iot');
		c.set('wireless', sid, 'ssid', o.ssid);
		c.set('wireless', sid, 'encryption', 'psk2');
		c.set('wireless', sid, 'key', o.key);
		c.set('wireless', sid, 'disabled', '0');
		n++;
	});
	if (!n) return o.all_bands ? 'This router has no Wi-Fi radio to put an IoT network on.' : 'This router has no 2.4 GHz radio for an IoT network.';
	hub.adguard_dhcp_sync(c);
	return null;
};

export function guest_set(b) {
	return hub.locked(() => {
		let c = cursor(), conn = connect(), st = guest_status();
		let ssid = ('ssid' in b) ? b.ssid : (st.ssid ?? 'Guest Wi-Fi');
		let key = ('key' in b && length(b.key ?? '')) ? b.key : (st.key ?? random_key());
		if (!valid_ssid(ssid)) return 'A Wi-Fi name needs 1 to 32 characters.';
		if (!valid_key(key)) return 'A Wi-Fi password needs 8 to 63 characters.';
		let hours = int(+(b.hours ?? 0));
		if (hours < 0 || hours > 168) return 'Choose up to 7 days.';

		if (!st.exists) {
			if (!b.on) return null;
			let err = guest_create(c, conn, ssid, key);
			if (!err) {
				c.save('network'); c.save('dhcp'); c.save('firewall');
				if (system([ 'fw4', 'check' ]) != 0) err = 'The router refused the guest firewall rules.';
			}
			if (err) {
				for (let cfg in [ 'network', 'dhcp', 'firewall', 'wireless' ]) c.revert(cfg);
				return err;
			}
		}
		c.foreach('wireless', 'wifi-iface', w => {
			if (w.network != 'guest' || !match(w['.name'], /^miwrt_guest_/)) return;
			c.set('wireless', w['.name'], 'ssid', ssid);
			c.set('wireless', w['.name'], 'key', key);
			// parked by the MLO mode: stays off, the MLO network made from it is on air
			if (w.be7000_mlo_off != '1') c.set('wireless', w['.name'], 'disabled', b.on ? '0' : '1');
		});
		for (let cfg in [ 'network', 'dhcp', 'firewall', 'wireless' ]) c.commit(cfg);

		let s = hub.load(ETC + '/settings.json', {});
		s.guest_until = (b.on && hours > 0) ? time() + hours * 3600 : 0;
		hub.save(ETC + '/settings.json', s);
		hub.add_alert('router', b.on ? 'Guest Wi-Fi turned on' : 'Guest Wi-Fi turned off', b.on ? (hours > 0 ? `${ssid}, for ${hours} h.` : ssid) : '', 'info');
		// new network pieces first, then the radios
		system('(sleep 2; /etc/init.d/network reload; sleep 3; /etc/init.d/firewall reload; /etc/init.d/dnsmasq restart) >/dev/null 2>&1 &');
		return null;
	});
};

/* Called on every pass: switches guest Wi-Fi off when its timer ran out. */
export function guest_expire() {
	let s = hub.settings();
	if (s.guest_until > 0 && s.guest_until <= time()) guest_set({ on: false });
};

// ---------- firmware ----------

export function firmware(check) {
	let out = {};
	try { out = json(hub.run(`miwrt-update ${check ? 'check' : 'status'} --json 2>/dev/null`)); } catch (e) {}
	let board = connect().call('system', 'board') ?? {};
	// release.version is the OpenWrt release third-party scripts check; the
	// MiWRT version is the first word of the description after the name:
	// "MiWRT 2.0.0 r20261111-d958caf"
	let desc = replace(board.release?.description ?? '', /^(MiWRT|OpenWrt) /, '');
	let cur = out.installed?.version ?? (length(desc) ? split(desc, ' ')[0] : null), latest = out.latest?.latest;
	return { current: cur, description: board.release?.description, built: out.installed?.date,
		latest, latest_name: out.latest?.name, published: out.latest?.published_at, notes: substr(out.latest?.body ?? '', 0, 4000),
		checked_at: +(out.latest?.checked_at ?? 0), update_available: !!(latest && cur && (latest != cur || out.latest?.available)) };
};

// ---------- blocked threats (banIP) ----------

export function threats() {
	let st = hub.run('/etc/init.d/banip status 2>/dev/null');
	if (!length(st)) return { available: false };
	let field = name => { let m = match(st, regexp(`\\+ ${name} *: ([^\\n]*)`)); return m ? trim(m[1]) : null; };
	let by = hub.names_by_ip(), hits = {}, total = 0;
	for (let line in split(hub.run("logread -e 'banIP/'"), '\n')) {
		let m = match(line, /banIP\/([a-z]+)\/[a-z]+\/([A-Za-z0-9._-]+): .*SRC=([0-9a-f.:]+) DST=([0-9a-f.:]+)/);
		if (!m) continue;
		total++;
		let who = m[1] == 'outbound' ? m[3] : m[4], k = who + '|' + m[2];
		hits[k] = hits[k] ?? { device: by[who] ?? who, ip: who, list: replace(m[2], /\.v[46]$/, ''), direction: m[1], count: 0 };
		hits[k].count++;
	}
	let rows = sort(values(hits), (a, b) => b.count - a.count);
	let count = match(field('element_count') ?? '', /^([0-9 ]+)/);
	return { available: true, active: match(field('status') ?? '', /^active/) != null,
		entries: count ? +replace(count[1], / /g, '') : 0,
		lists: uniq(filter(map(split(field('active_feeds') ?? '', ','), x => replace(trim(x), /\.v[46](MAC)?$/, '')), x => length(x) && !match(x, /^(allow|block)list/))),
		recent_total: total, recent: slice(rows, 0, 15) };
};

// ---------- connection test ----------

function ping(host, v6) {
	if (!match(host, /^[0-9a-fA-F:.]+$/s)) return null;
	let m = match(hub.run(`ping ${v6 ? '-6' : '-4'} -c 2 -W 2 ${host} 2>/dev/null`), /min\/avg\/max = [0-9.]+\/([0-9.]+)\//);
	return m ? +m[1] : null;
}

export function diagnose() {
	let conn = connect(), wan = conn.call('network.interface.wan', 'status') ?? {}, wan6 = conn.call('network.interface.wan6', 'status') ?? {};
	let steps = [];
	let add = (name, ok, detail) => push(steps, { name, ok, detail });
	add('Cable to the provider', !!wan.up, wan.up ? `Connected, address ${(wan['ipv4-address'] ?? [ {} ])[0]?.address ?? 'none'}` : 'The router has no connection on its internet port.');
	let gw = null;
	for (let r in (wan.route ?? [])) if (r.target == '0.0.0.0' && r.nexthop) gw = r.nexthop;
	if (gw) { let t = ping(gw); add('Provider\'s gateway', t != null, t != null ? `Answers in ${t} ms` : 'No answer from the provider\'s first hop.'); }
	let t1 = ping('1.1.1.1'), t2 = t1 == null ? ping('9.9.9.9') : null;
	add('Internet', t1 != null || t2 != null, t1 != null || t2 != null ? `Answers in ${t1 ?? t2} ms` : 'No answer from the internet.');
	let dns = match(hub.run('nslookup -timeout=3 openwrt.org 127.0.0.1 2>/dev/null'), /Address[^\n]*\n(.|\n)*Address/) != null;
	add('Name lookups (DNS)', dns, dns ? 'Working' : 'Names cannot be looked up, so websites will not open.');
	if (wan6.up) { let t = ping('2606:4700:4700::1111', true); add('IPv6', t != null, t != null ? `Answers in ${t} ms` : 'IPv6 is set up but not answering.'); }
	let rproc = hub.load(RUN + '/status.json', {}).wifi?.cores ?? {};
	let bad = filter(keys(rproc), k => rproc[k] != 'running');
	add('Wi-Fi radios', !length(bad), length(bad) ? 'A Wi-Fi radio has crashed.' : 'Running');
	return { ok: length(filter(steps, s => !s.ok)) == 0, steps };
};

// ---------- overview of what protects the network ----------

export function overview() {
	let c = cursor(), conn = connect(), forwards = [], sqm = [], dns_forced = false, zones = [];
	c.foreach('firewall', 'redirect', r => {
		if (r.target == 'SNAT') return;
		if (r.src == 'wan') push(forwards, { name: r.name ?? 'Port forward', port: r.src_dport, to: `${r.dest_ip ?? ''}${r.dest_port ? ':' + r.dest_port : ''}`, proto: type(r.proto) == 'array' ? join(' ', r.proto) : r.proto });
		else if (r.src_dport == '53') dns_forced = true;
	});
	c.foreach('firewall', 'zone', z => { if (z.name != 'wan') push(zones, NET_LABEL[z.name] ?? z.name); });
	c.foreach('sqm', 'queue', q => { if (q.enabled == '1') push(sqm, { interface: q.interface, down: +(q.download ?? 0), up: +(q.upload ?? 0) }); });
	let wg = [];
	for (let i in (conn.call('network.interface', 'dump')?.interface ?? []))
		if (i.proto == 'wireguard') push(wg, { name: i.interface, up: !!i.up });
	let limit = 0;
	for (let q in sqm) limit = max(limit, q.down, q.up);
	return {
		firewall: true, networks: zones, port_forwards: forwards, upnp: c.get('upnpd', 'config', 'enabled') == '1',
		dns_forced, traffic_shaping: { enabled: length(sqm) > 0, limit_kbit: limit },
		vpn: wg, ssh_password: c.get('dropbear', 'main', 'PasswordAuth') != 'off'
	};
};

// ---------- the week in one screen ----------

export function week() {
	let now = time(), since = now - 7 * 86400;
	let alerts = filter(hub.alerts(300), a => a.ts >= since), kinds = {};
	for (let a in alerts) if (a.severity != 'info') kinds[a.kind] = (kinds[a.kind] ?? 0) + 1;
	let devs = hub.load(RUN + '/devices.json', {}).devices ?? [];
	let days = slice(hub.usage_history(), -7), down = 0, up = 0, top = {};
	for (let d in days) {
		down += d.total.down; up += d.total.up;
		for (let t in d.top) { top[t.name] = (top[t.name] ?? 0) + t.down + t.up; }
	}
	if (!length(days))   // no finished day yet: show today so far
		for (let d in devs) { down += d.today?.down ?? 0; up += d.today?.up ?? 0; if ((d.today?.down ?? 0) + (d.today?.up ?? 0) > 0) top[d.name] = d.today.down + d.today.up; }
	// devices found when the list was first built are not "new"
	let first = now;
	for (let d in devs) if (d.first_seen && d.first_seen < first) first = d.first_seen;
	since = max(since, first + 900);
	let st = hub.load(RUN + '/status.json', {});
	return {
		days: map(days, d => ({ day: d.day, down: d.total.down, up: d.total.up })), down, up,
		top_devices: slice(sort(map(keys(top), k => ({ name: k, bytes: top[k] })), (a, b) => b.bytes - a.bytes), 0, 5),
		new_devices: map(filter(devs, d => (d.first_seen ?? 0) >= since), d => ({ name: d.name, mac: d.mac })),
		problems: { internet: kinds.internet ?? 0, radio: kinds.radio ?? 0, dns: kinds.dns ?? 0, router: kinds.router ?? 0 },
		alerts: length(alerts), router_uptime: st.router?.uptime, devices_known: length(devs)
	};
};

// ---------- speed test (from the router itself) ----------

const SPEEDTESTS = ETC + '/speedtests.json';

function uptime_ms() {
	return int(+split(readfile('/proc/uptime') ?? '0', ' ')[0] * 1000);
}

/* Four parallel 60 MB downloads from Cloudflare. Measures the line from the router, so Wi-Fi does not
   affect it. Very fast lines read a little low because the router's own processor becomes the limit. */
export function speedtest() {
	let n = 4, bytes = 60000000, a = uptime_ms();
	let out = hub.run(`for i in 1 2 3 4; do (uclient-fetch -q -T 20 -O /dev/null 'https://speed.cloudflare.com/__down?bytes=${bytes}' && echo ok) & done; wait`);
	let ms = uptime_ms() - a, ok = length(filter(split(out, '\n'), l => l == 'ok'));
	if (ok == 0 || ms <= 0) return { error: 'The test server did not answer. Is the internet up?' };
	let t0 = uptime_ms();
	let ping = match(hub.run('ping -4 -c 3 -W 2 1.1.1.1 2>/dev/null'), /min\/avg\/max = [0-9.]+\/([0-9.]+)\//);
	let ub = 40000000, ua = uptime_ms();
	let uout = hub.run(`for i in 1 2 3 4; do lua /usr/sbin/miwrt-upload ${ub} & done; wait`);
	let ums = uptime_ms() - ua, uok = length(filter(split(uout, '\n'), l => l == 'ok'));
	let r = { ts: time(), down_bps: int(ok * bytes * 8 * 1000 / ms), up_bps: (uok > 0 && ums > 0) ? int(uok * ub * 8 * 1000 / ums) : null,
		ping_ms: ping ? +ping[1] : null, partial: ok < n || uok < 4 };
	hub.locked(() => {
		let h = hub.load(SPEEDTESTS, []);
		push(h, r);
		hub.save(SPEEDTESTS, slice(h, max(0, length(h) - 60)));
	});
	return r;
};

export function speedtests() {
	return hub.load(SPEEDTESTS, []);
};

// ---------- Wi-Fi check: neighbours per channel, and devices with a weak link ----------

export function wifi_check() {
	let conn = connect(), radios = [];
	for (let rname, r in (conn.call('network.wireless', 'status') ?? {})) {
		let ifname = null;
		for (let i in (r.interfaces ?? [])) if (i.ifname && !ifname) ifname = i.ifname;
		if (!ifname) continue;
		let info = conn.call('iwinfo', 'info', { device: ifname }) ?? {};
		let scan = conn.call('iwinfo', 'scan', { device: ifname })?.results ?? [];
		let per = {};
		for (let n in scan) {
			if (!n.channel) continue;
			let k = '' + n.channel;
			per[k] = per[k] ?? { channel: n.channel, networks: 0, strongest: -100 };
			per[k].networks++;
			if ((n.signal ?? -100) > per[k].strongest) per[k].strongest = n.signal;
		}
		let band24 = (info.frequency ?? 0) < 4000, advice = null, best = null;
		if (band24) {
			// only 1, 6 and 11 do not overlap; a neighbour within 4 channels still interferes
			let crowd = c => { let t = 0; for (let k, v in per) if ((v.channel > c ? v.channel - c : c - v.channel) <= 4) t += v.networks * (v.strongest > -70 ? 2 : 1); return t; };
			let cand = sort(map([ 1, 6, 11 ], c => ({ channel: c, load: crowd(c) })), (a, b) => a.load - b.load);
			best = cand[0].channel;
			let cur = crowd(info.channel);
			advice = (best == info.channel || cur <= cand[0].load + 1)
				? `Channel ${info.channel} is a good choice here.`
				: `Channel ${best} has less interference than channel ${info.channel}. Zigbee smart-home networks on channel 25 sit next to Wi-Fi channel 11, so prefer 1 or 6 if you have one.`;
		} else {
			advice = `${length(scan)} neighbouring network${length(scan) == 1 ? '' : 's'} seen on 5 GHz. With a wide ${info.htmode ?? ''} channel there is little to gain from moving.`;
		}
		push(radios, { band: band24 ? '2.4 GHz' : '5 GHz', channel: info.channel, width: info.htmode, neighbours: length(scan), suggested: best, advice,
			channels: sort(values(per), (a, b) => a.channel - b.channel) });
	}
	let weak = [];
	for (let d in (hub.load(RUN + '/devices.json', {}).devices ?? []))
		if (d.online && d.link?.signal != null && d.link.signal < -72)
			push(weak, { name: d.name, mac: d.mac, signal: d.link.signal, band: d.link.band,
				advice: d.link.band == '5 GHz' ? 'Far from the router for 5 GHz. Move it closer, or let it use 2.4 GHz.' : 'Weak signal. Move it closer to the router or away from metal and walls.' });
	return { radios, weak: sort(weak, (a, b) => a.signal - b.signal) };
};

// ---------- wake a sleeping device ----------

export function wake(mac) {
	if (!hub.is_mac(mac)) return 'unknown device';
	let ip = null;
	for (let d in (hub.cached('devices')?.devices ?? [])) if (d.mac == mac && match(d.ip ?? '', /^[0-9]{1,3}(\.[0-9]{1,3}){3}$/s)) ip = d.ip;
	return system(ip ? [ '/usr/sbin/miwrt-wol', mac, ip ] : [ '/usr/sbin/miwrt-wol', mac ]) == 0 ? null : 'Could not send the wake-up signal.';
};

// ---------- the address and name server (dnsmasq) ----------

/* AdGuard Home on the router answers DNS for the whole network, so it is watched: a network added since
   it was installed is told to ask the router, and when its process is gone for three passes (it is
   started again once in between) DNS goes back to dnsmasq. An install that died half-way ends the same. */
function adguard_tick() {
	let recent = j => j?.state == 'running' && time() - (j.time ?? 0) < 900;
	if (recent(hub.load(RUN + '/adguard-job.json', null))) return;   // being installed or removed
	let sj = hub.load(RUN + '/setup-job.json', null);
	if (recent(sj) && sj.adguard) return;                            // the setup assistant is about to install it
	let c = cursor();
	if (hub.adguard_dhcp_sync(c)) {
		c.commit('dhcp');
		writefile(RUN + '/dnsmasq-reload', '');
	}
	let fine = hub.load(ETC + '/adblock.json', null)?.where == 'router' && system('pidof AdGuardHome >/dev/null 2>&1') == 0;
	if (fine) {
		unlink(RUN + '/adguard-down');
		return;
	}
	let n = +(readfile(RUN + '/adguard-down') ?? 0) + 1;
	writefile(RUN + '/adguard-down', '' + n);
	if (n == 1) system('/etc/init.d/adguardhome start >/dev/null 2>&1');
	else if (n >= 3) {
		unlink(RUN + '/adguard-down');
		system('/usr/libexec/miwrt-adguard fallback >/dev/null 2>&1 </dev/null &');
	}
}

/* Called on every pass. Does a reload that was asked for, and starts the server again if it has stopped:
   without it no device gets an address and lookups sent to the router fail, while everything else looks fine. */
export function services_tick() {
	if (stat(hub.AG_DNS_STATE)) adguard_tick();
	if (stat(RUN + '/dnsmasq-reload')) {
		unlink(RUN + '/dnsmasq-reload');
		// A full stop and start, not a reload. On a reload with changed settings the service manager stops the
		// server and counts that as a crash; the count never clears, and after six of them it leaves the
		// server stopped. A stop and start begins a fresh count each time.
		system('/etc/init.d/dnsmasq restart >/dev/null 2>&1');
		return;
	}
	let inst = connect().call('service', 'list', { name: 'dnsmasq' })?.dnsmasq?.instances;
	if (type(inst) != 'object' || !length(keys(inst))) return;   // switched off on purpose
	for (let k, v in inst) if (v.running) return;
	system('/etc/init.d/dnsmasq start >/dev/null 2>&1');
	hub.add_alert('router', 'Address service restarted', 'The part of the router that hands out addresses to devices had stopped, so devices could join Wi-Fi but not get online. It was started again.', 'critical');
};

/* Once after every start: up to 2.3.1 a router whose serial number could not be read got a Wi-Fi password
   that is the same on every such router and printed in the public guides. An update does not change a
   password (every device would drop out), so the owner is asked to. */
export function published_key_tick() {
	if (stat(RUN + '/wifi-key-checked')) return;
	writefile(RUN + '/wifi-key-checked', '');
	let found = false;
	cursor().foreach('wireless', 'wifi-iface', w => { if (w.disabled != '1' && (w.key == 'be7000openwrt' || w.key == 'miwrt-ac2100')) found = true; });
	if (found) hub.locked(() => hub.add_alert('router', 'Change the Wi-Fi password', 'This router still has the Wi-Fi password an early version gave it. It is the same on other routers and publicly known: anyone nearby can join. Set your own under Network, Wireless.', 'critical', 'published-wifi-key', 604800));
};

// ---------- Wi-Fi off on a schedule ----------

/* Called on every pass. Switches a scheduled network off at its start time and back on at its end.
   Only networks this function switched off are switched back on. */
export function wifi_schedule_tick() {
	let sched = hub.load(ETC + '/settings.json', {}).wifi_schedule ?? {};
	let off = hub.load(ETC + '/wifi-off.json', []);
	if (!length(keys(sched)) && !length(off)) return;
	return hub.locked(() => {
		let c = cursor(), lt = localtime(), changed = [], keep_off = {};
		for (let sid, sc in sched) {
			if (!hub.schedule_active(sc, lt)) continue;
			for (let id in schedule_targets(c, sid)) {
				keep_off[id] = true;
				if (c.get('wireless', id, 'disabled') == '1') continue;
				c.set('wireless', id, 'disabled', '1');
				if (!(id in off)) push(off, id);
				push(changed, `${c.get('wireless', id, 'ssid')} off`);
			}
		}
		for (let sid in [ ...off ]) {
			// a network whose 5 GHz mode was changed while it was off: the ones that took its place
			let ids = sid_ok(c, sid) ? [ sid ] : [];
			if (!length(ids)) c.foreach('wireless', 'wifi-iface', w => { if (w.be7000_off_with == sid) push(ids, w['.name']); });
			if (length(filter(ids, id => keep_off[id]))) continue;
			for (let id in ids) {
				// parked: the MLO network is on air in its place
				if (c.get('wireless', id, 'disabled') != '1' || c.get('wireless', id, 'be7000_mlo_off') == '1') continue;
				c.set('wireless', id, 'disabled', '0');
				c.delete('wireless', id, 'be7000_off_with');
				push(changed, `${c.get('wireless', id, 'ssid')} on`);
			}
			off = filter(off, x => x != sid);
		}
		hub.save(ETC + '/wifi-off.json', off);
		if (!length(changed)) return;
		c.commit('wireless');
		hub.add_alert('router', 'Wi-Fi schedule', join(', ', changed) + '.', 'info');
		system('(sleep 1; wifi reload) >/dev/null 2>&1 &');
	});
};

// ---------- speed shaping (SQM) ----------

function shaping_queues(c) {
	let wan = c.get('network', 'wan', 'device'), q = [];
	c.foreach('sqm', 'queue', s => { push(q, { id: s['.name'], iface: s.interface, enabled: s.enabled == '1', down: +(s.download ?? 0), up: +(s.upload ?? 0), wan: s.interface == wan }); });
	return q;
}

/* One download and one upload limit, whatever the layout: a queue on the internet port carries the
   upload limit (and the download limit in the classic layout); a queue on the home side carries the
   download limit in its outgoing direction. */
export function shaping_get() {
	let c = cursor(), q = shaping_queues(c);
	if (!length(q)) return { available: false };
	let down = 0, up = 0;
	for (let x in q) {
		if (x.wan) { if (x.up > 0) up = x.up; if (x.down > 0) down = x.down; }
		else if (x.up > 0) down = x.up;
	}
	return { available: true, enabled: length(filter(q, x => x.enabled)) > 0, down_kbit: down, up_kbit: up };
};

export function shaping_set(b) {
	return hub.locked(() => {
		let c = cursor(), q = shaping_queues(c);
		if (!length(q)) return 'Traffic shaping is not set up on this router.';
		let ok = v => type(v) == 'int' && v >= 1000 && v <= 10000000;
		if (('down_kbit' in b) && !ok(b.down_kbit)) return 'Download limit: between 1 and 10,000 Mbit/s.';
		if (('up_kbit' in b) && !ok(b.up_kbit)) return 'Upload limit: between 1 and 10,000 Mbit/s.';
		for (let x in q) {
			if ('enabled' in b) c.set('sqm', x.id, 'enabled', b.enabled ? '1' : '0');
			if (x.wan) {
				if ('up_kbit' in b) c.set('sqm', x.id, 'upload', '' + b.up_kbit);
				if (('down_kbit' in b) && x.down > 0) c.set('sqm', x.id, 'download', '' + b.down_kbit);
			} else if ('down_kbit' in b) c.set('sqm', x.id, 'upload', '' + b.down_kbit);
		}
		c.commit('sqm');
		system('(sleep 1; /etc/init.d/sqm restart) >/dev/null 2>&1 &');
		hub.add_alert('router', 'Speed shaping changed', 'From the app.', 'info');
		return null;
	});
};

// ---------- firmware install ----------

export function firmware_install() {
	let f = firmware(true);
	if (!f.update_available) return 'The router already runs the latest version.';
	hub.add_alert('router', 'Firmware update started', `Installing ${f.latest_name ?? f.latest}. It replaces the MiWRT the router runs now; settings are kept and the router restarts when it is done.`, 'warning');
	system('(sleep 3; miwrt-update apply --yes) >/tmp/miwrt/update.log 2>&1 &');
	return null;
};

// ---------- IoT watch: what each device on a separate network talks to ----------

const IOT_WATCH = ETC + '/iot-watch.json';

function base_domain(d) {
	let p = split(lc(d ?? ''), '.');
	if (length(p) < 2) return null;
	let n = (length(p) >= 3 && length(p[-1]) == 2 && (p[-2] in [ 'co', 'com', 'org', 'net', 'ac', 'gov', 'edu' ])) ? 3 : 2;
	return join('.', slice(p, -n));
}

/* Every 15 minutes: read each non-main device's recent lookups from the linked ad blocker and remember
   which sites it uses. A site never seen before raises an alert (after a device's first day). */
export function iot_watch_tick() {
	let st = stat(RUN + '/iot-watch.stamp');
	if (st && time() - st.mtime < 900) return;
	writefile(RUN + '/iot-watch.stamp', '');
	if (!hub.protection().configured) return;
	let devs = filter(hub.load(RUN + '/devices.json', {}).devices ?? [], d => d.ip && d.network != 'Main' && d.network != 'Not connected' && d.network != 'Other');
	if (!length(devs)) return;
	let db = hub.load(IOT_WATCH, {}), now = time(), dirty = false;
	for (let d in devs) {
		let log = hub.protection_log('all', d.ip);
		if (!log.entries) continue;
		let rec = db[d.mac];
		if (!rec) { rec = db[d.mac] = { since: now, sites: {} }; dirty = true; }
		// ceilings: 300 remembered sites per device and three alerts per device per pass, so a device that
		// looks up endless new names cannot fill the storage or flood the phone
		let told = 0;
		for (let e in log.entries) {
			if (e.ip != d.ip) continue;
			let b = base_domain(e.domain);
			if (!b || (b in rec.sites)) continue;
			if (length(rec.sites) >= 300) break;
			rec.sites[b] = now;
			dirty = true;
			if (now - rec.since > 86400 && told++ < 3)
				hub.add_alert('device', 'An IoT device contacted something new', `${d.name} looked up ${b} for the first time.`, 'warning', `iot-${d.mac}-${b}`, 86400 * 30);
		}
	}
	if (dirty) hub.save(IOT_WATCH, db);
};

export function iot_watch() {
	if (!hub.protection().configured) return { available: false };
	let db = hub.load(IOT_WATCH, {}), out = [], now = time();
	for (let d in (hub.load(RUN + '/devices.json', {}).devices ?? [])) {
		let rec = db[d.mac];
		if (!rec) continue;
		let sites = sort(map(keys(rec.sites), k => ({ site: k, first_seen: rec.sites[k], is_new: now - rec.sites[k] < 7 * 86400 && rec.sites[k] - rec.since > 86400 })),
			(a, b) => b.first_seen - a.first_seen);
		push(out, { mac: d.mac, name: d.name, icon: d.icon, category: d.category, network: d.network, learning: now - rec.since < 86400,
			sites, new_count: length(filter(sites, x => x.is_new)) });
	}
	return { available: true, devices: sort(out, (a, b) => (b.new_count - a.new_count) || (length(b.sites) - length(a.sites))) };
};

// ---------- the router's own health ----------

const RUNNING = '/etc/.miwrt_running';   // there while the router runs; no backup carries it
const HEALTH = RUN + '/health.json';

function trimmed(path) {
	return trim(readfile(path) ?? '');
}

function note(h, title, body, severity, key, quiet) {
	// kept here as well: the list of alerts may not have been saved, and that is when these come
	h.sent ??= {};
	if (key && h.sent[key] != null && h.at - h.sent[key] < quiet) return;
	if (key) h.sent[key] = h.at;
	system([ 'logger', '-t', 'miwrt-health', `${title}. ${body}` ]);
	hub.locked(() => hub.add_alert('router', title, body, severity, key, quiet));
}

/* Did the last run end without a shutdown? Asked once per start. The note carries the build, so that
   an update, which ends without a shutdown as well, is not taken for a crash, and the start it was
   written in, for a pass that was cut short after writing it. */
function health_last_run(h) {
	if (h.run_checked) return;
	h.run_checked = true;
	let id = trimmed('/etc/miwrt-release'), boot = 'BOOT=' + trimmed('/proc/sys/kernel/random/boot_id');
	let was = split(trimmed(RUNNING), '\n'), was_boot = pop(was);
	if (length(was) && join('\n', was) == id && was_boot != boot)
		note(h, 'The router restarted unexpectedly', 'It was not asked to restart or switched off in the app or on its web page. Most often this is a power cut or a loose plug. If it happens again and the power is fine, save the system log and report it.', 'warning');
	// without its link in rc.d the note would never be taken away and every restart look like a crash
	if (length(filter(lsdir('/etc/rc.d') ?? [], f => match(f, /^K[0-9]+miwrt$/s) != null))) {
		if (was_boot != boot || join('\n', was) != id) writefile(RUNNING, `${id}\n${boot}\n`);
	}
	else unlink(RUNNING);
}

function health_storage(h) {
	let fails = 0;
	for (let u in (lsdir('/sys/class/ubi') ?? [])) {
		if (!match(u, /^ubi[0-9]+$/s)) continue;
		// blocks UBI keeps to replace worn ones; the count of those already bad says that it uses them
		let dir = '/sys/class/ubi/' + u;
		if (+trimmed(dir + '/bad_peb_count') > 0 && trimmed(dir + '/reserved_for_bad') == '0')
			note(h, 'The flash memory is wearing out', 'No spare blocks are left to replace the ones that failed. Save a backup of the settings; the router may stop being able to store them.', 'critical', 'flash-worn', 604800);
		// only the parts of the flash in use here: the factory's own ones are written in another way and always look damaged
		fails += +trimmed(`/sys/class/mtd/mtd${trimmed(dir + '/mtd_num')}/ecc_failures`) || 0;
	}
	if (fails > (h.ecc ?? 0))
		note(h, 'The flash memory returned damaged data', 'A part of it could not be read correctly. Save a backup of the settings now. If this comes again, the flash memory is failing.', 'critical', 'flash-ecc', 86400);
	h.ecc = fails;
	if (match(readfile('/proc/mounts') ?? '', /(^|\n)[^ ]+ \/overlay [^ ]+ ro[, ]/))
		note(h, 'Settings can no longer be saved', 'The storage for the settings has become read-only, which happens after a flash error. Changes are lost at the next restart. Save a backup, then restart the router.', 'critical', 'overlay-ro', 86400);
	let free = hub.overlay_kb();
	if (free != null && free < 512)
		note(h, 'The storage for the settings is full', `${free} KB are left. New settings may not be saved. Remove packages or files you do not need.`, 'warning', 'overlay-full', 86400);
}

/* Memory that is nearly used up, two checks in a row: 6 percent of it, 64 MB at most. A field that is
   missing means nothing is known, not that nothing is left. */
function health_memory(h) {
	let info = readfile('/proc/meminfo') ?? '', kb = name => { let m = match(info, regexp(`(^|\n)${name}: +([0-9]+) kB`)); return m ? +m[2] : null; };
	let total = kb('MemTotal'), free = kb('MemAvailable'), kernel = kb('SUnreclaim');
	if (!total || free == null) { delete h.low; return; }
	let low = free < min(total * 0.06, 65536);
	if (low && h.low)
		note(h, 'The router is running out of memory', `${int(free / 1024)} MB of ${int(total / 1024)} MB are left. ` + (kernel != null && kernel > total / 2
			? 'Most of it is held by the system itself, which points to a fault: save the system log, then restart the router.'
			: 'Switch off services or remove packages you do not need. A restart helps for a while.'), 'warning', 'memory', 21600);
	h.low = low;
}

/* The settings live on a USB disk, and the router started without it: everything then looks as it was
   before the disk. Asked once per start, since a disk that was set up just now is used from the next one on. */
function health_disk(h) {
	if (h.disk_checked) return;
	h.disk_checked = true;
	let c = cursor();
	if (c.get('fstab', 'extroot', 'target') != '/overlay' || c.get('fstab', 'extroot', 'enabled') != '1') return;
	if (match(readfile('/proc/mounts') ?? '', /(^|\n)\/dev\/ubi[^ ]* \/overlay /))
		note(h, 'The USB disk with the settings was not found', 'The router started from its internal storage, with the settings it had before the disk. Switch it off, check that the disk is plugged in firmly, and switch it on again. Changes made now are not on the disk.', 'critical');
}

/* Hot for two checks in a row, five minutes apart: 15 degrees below the point where the chip switches
   itself off (100 where the board does not name one). */
function health_heat(h) {
	let hot = null;
	for (let z in (lsdir('/sys/class/thermal') ?? [])) {
		if (!match(z, /^thermal_zone[0-9]+$/s)) continue;
		let dir = '/sys/class/thermal/' + z, limit = 100;
		for (let f in (lsdir(dir) ?? [])) {
			let n = match(f, /^trip_point_([0-9]+)_type$/s)?.[1];
			if (n != null && trimmed(`${dir}/${f}`) == 'critical') {
				let c = +trimmed(`${dir}/trip_point_${n}_temp`) / 1000;
				if (c >= 80 && c <= 150) limit = c - 15;
			}
		}
		let t = +trimmed(dir + '/temp') / 1000;
		if (t >= limit && t < 200 && (hot == null || t > hot)) hot = t;
	}
	if (hot != null && h.hot)
		note(h, 'The router is too hot', `${int(hot)} °C inside. Give it more air: not in a closed cabinet, nothing on top of it, away from heaters and the sun.`, 'critical', 'heat', 21600);
	h.hot = hot != null;
}

/* Called on every pass, works every five minutes, and not before the start is over. */
export function health_tick() {
	let up = +split(trimmed('/proc/uptime'), ' ')[0] || 0;
	if (up < 150) return;
	let h = hub.load(HEALTH, {});
	if (up - (h.at ?? -300) < 300) return;
	h.at = up;
	for (let f in [ health_last_run, health_storage, health_heat, health_memory, health_disk ])
		try { f(h); } catch (e) { warn(`health: ${e}\n`); }
	hub.save(HEALTH, h);
};
