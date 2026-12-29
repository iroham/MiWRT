// MiWRT hub: the router-side service behind the MiWRT app.
// Collects the router's state, keeps the device list and the alert inbox, and applies the
// few changes the app can make (device names, paused devices, lights, restart).
'use strict';

import { readfile, writefile, popen, stat, lsdir, rename, mkdir, open, unlink, access, readlink } from 'fs';
import { connect } from 'ubus';
import { cursor } from 'uci';
import * as digest from 'digest';

export const VERSION = '0.9';
const ETC = '/etc/miwrt';
const RUN = '/tmp/miwrt';
const DEVICES = ETC + '/devices.json';
const TOKENS = ETC + '/tokens.json';
const ALERTS = ETC + '/alerts.jsonl';
const ALERTS_RAM = RUN + '/alerts.jsonl';   // the whole list, while the flash takes no writes
const SETTINGS = ETC + '/settings.json';
const BLOCKED_NFT = ETC + '/blocked.nft';
const WATCHDOG = ETC + '/watchdog.json';
const WIFI_LOG = ETC + '/wifi-stall.log';
// not in /etc/miwrt: a backup gives up when a file on its list goes away, and this one may
const WIFI_LOG_NEW = '/etc/.miwrt-wifi-stall.new';
const GROUPS = ETC + '/groups.json';
const SCHEDULES = ETC + '/schedules.json';
const USAGE = ETC + '/usage.json';
const BLOCKED_LIST = ETC + '/blocked.list';
const PUSH_QUEUE = RUN + '/push-queue.jsonl';
const HISTORY = RUN + '/history.json';
export const PUSH_KINDS = [ 'radio', 'internet', 'dns', 'device', 'router' ];
const OUI = '/usr/share/miwrt/oui.txt';

// category -> default SF Symbol shown by the app
export const CATEGORIES = {
	phone: 'iphone', tablet: 'ipad', computer: 'laptopcomputer', tv: 'tv', speaker: 'hifispeaker',
	camera: 'web.camera', appliance: 'washer', heating: 'heater.vertical', lighting: 'lightbulb',
	hub: 'homekit', switch: 'switch.2', console: 'gamecontroller', printer: 'printer',
	storage: 'externaldrive', network: 'wifi.router', server: 'cpu', wearable: 'applewatch', other: 'questionmark.circle'
};
export const ICONS = [
	'air.conditioner.horizontal', 'airpodspro', 'appletv', 'applewatch', 'cable.connector', 'car', 'cpu', 'desktopcomputer',
	'dishwasher', 'door.garage.closed', 'dryer', 'externaldrive', 'externaldrive.connected.to.line.below', 'fan',
	'gamecontroller', 'heater.vertical', 'hifispeaker', 'homekit', 'homepod', 'homepodmini', 'ipad', 'iphone', 'lamp.desk',
	'laptopcomputer', 'light.panel', 'lightbulb', 'lightbulb.led', 'lock', 'macmini', 'oven', 'playstation.logo', 'powerplug',
	'printer', 'questionmark.circle', 'refrigerator', 'robotic.vacuum', 'sensor', 'server.rack', 'switch.2',
	'thermometer.medium', 'tv', 'video.doorbell', 'washer', 'web.camera', 'wifi', 'wifi.router', 'xbox.logo'
];
const GUESS = [
	[ /raspberry|server/, 'server' ],
	[ /iphone|pixel|galaxy s|oneplus/, 'phone' ], [ /ipad|tablet/, 'tablet' ],
	[ /(^|[^a-z])mac($|[^a-z])|macbook|imac|laptop|desktop|windows|thinkpad/, 'computer' ],
	[ /(^|[^a-z])tv($|[^a-z])|bravia|webos|chromecast|fire ?tv|roku|apple-?tv/, 'tv' ],
	[ /echo|alexa|homepod|sonos|google|nest/, 'speaker' ], [ /eufy|anker|camera|doorbell|ring/, 'camera' ],
	[ /laundry|wash|dryer|fridge|oven|dishwasher|lg innotek/, 'appliance' ], [ /ntr-|rointe|heater|thermostat|tado/, 'heating' ],
	[ /govee|hue|bulb|light|lifx/, 'lighting' ], [ /tuya|moes|zigbee|gateway|smartthings/, 'hub' ],
	[ /espressif|shelly|sonoff|plug|switch/, 'switch' ], [ /playstation|xbox|nintendo/, 'console' ],
	[ /printer|epson|canon|brother/, 'printer' ], [ /(^|[^a-z])nas($|[^a-z])|synology|ugreen|qnap/, 'storage' ],
	[ /router|access point/, 'network' ], [ /watch/, 'wearable' ]
];

// ---------- small helpers ----------

export function load(path, fallback) {
	let raw = readfile(path);
	if (!raw) return fallback;
	try { return json(raw); } catch (e) { return fallback; }
};

function tmpname(path) {
	return `${path}.${hexenc(open('/dev/urandom', 'r').read(4))}.tmp`;
}

/* Puts a file in place as a whole. On a full or damaged flash the old one stays as it is: what counts
   is the size on the disk, a short write is not always reported. */
function replace_file(path, data, secret) {
	let t = tmpname(path);
	if (secret) {
		writefile(t, '');
		system([ 'chmod', '600', t ]);
	}
	writefile(t, data);
	if (stat(t)?.size == length(data) && rename(t, path)) return true;
	unlink(t);
	return false;
}

export function save(path, obj) {
	replace_file(path, sprintf('%J', obj));
};

export function save_private(path, obj) {
	return replace_file(path, sprintf('%J', obj), true);
};

const MAX_DEVICES = 600;

/* A device record nobody has touched: no name, category, icon, block, approval, fixed address or exception. */
function plain_device(d) {
	return !d.custom_name && !d.category && !d.icon && !d.blocked && !d.pending && !d.fixed_ip && !d.unfiltered;
}

// One writer at a time: the 30 s pass and requests from the app both change the same files.
// Nothing may ask rpcd (luci-rpc, iwinfo, session) while it holds the lock: the web interface's own
// calls (rpcd plugin miwrt-vpn) take the lock inside rpcd, which answers one call at a time, so the
// two would wait for each other until rpcd's calls time out. collect() runs before the lock.
let lock_held = false, lock_patience = null;

/* For code that runs inside rpcd: wait at most this many seconds for the lock, then give up with an
   error text instead of holding up rpcd. */
export function set_lock_patience(seconds) {
	lock_patience = seconds;
};

export function locked(fn) {
	if (lock_held) return fn();
	mkdir(RUN);
	let f = open(RUN + '/lock', 'w');
	if (f && lock_patience == null) f.lock('x');
	else if (f) {
		let got = f.lock('xn');
		for (let i = 0; !got && i < lock_patience; i++) { system('sleep 1'); got = f.lock('xn'); }
		if (!got) { f.close(); return 'The router is busy. Try again in a moment.'; }
	}
	lock_held = true;
	let out, err = null;
	try { out = fn(); } catch (e) { err = e; }
	lock_held = false;
	if (f) { f.lock('u'); f.close(); }
	if (err) die(err);
	return out;
};

function read_trim(path) {
	return trim(readfile(path) ?? '');
}

export function run(cmd) {
	let p = popen(cmd, 'r');
	if (!p) return '';
	let out = p.read('all') ?? '';
	p.close();
	return out;
};

/* How notifications leave the router: 'direct' (this router holds an Apple push key and talks to Apple itself),
   'relay' (a relay holds the key), or null (neither is set up). */
/* A relay is reached over https. Plain http is accepted only for one on the home network, by its address. */
export function relay_ok(r) {
	return match(r ?? '', /^https:\/\/[A-Za-z0-9.-]+(:[0-9]{1,5})?$/s) != null
		|| match(r ?? '', /^http:\/\/(10|192\.168|172\.(1[6-9]|2[0-9]|3[01]))(\.[0-9]{1,3}){2,3}(:[0-9]{1,5})?$/s) != null;
};

/* The relay a router uses when it has no push key of its own. Empty: none. A relay set in the settings wins. */
export const DEFAULT_RELAY = 'https://miwrt-relay.iroham.cloud';
export const APNS_KEY = '/etc/miwrt/apns/key.p8';
export const APNS_CONF = '/etc/miwrt/apns/config.json';
export function push_mode(p) {
	if (access(APNS_KEY, 'r') && access(APNS_CONF, 'r') && access('/usr/bin/curl', 'x')) return 'direct';
	return (p?.relay || length(DEFAULT_RELAY)) ? 'relay' : null;
};


export function is_mac(s) {
	return type(s) == 'string' && match(s, /^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/s) != null;
};

function is_private_mac(mac) {
	return index('26ae', substr(mac, 1, 1)) >= 0;
}

function ip2int(ip) {
	let p = split(ip ?? '', '.');
	if (length(p) != 4) return null;
	return ((+p[0]) << 24) + ((+p[1]) << 16) + ((+p[2]) << 8) + (+p[3]);
}

export function host_slug(name) {
	let s = replace(trim(name ?? ''), /[^A-Za-z0-9]+/gs, '-');
	s = replace(s, /^-+|-+$/gs, '');
	return length(s) ? substr(s, 0, 48) : null;
};

function vendor_of(mac) {
	if (is_private_mac(mac)) return null;
	let prefix = replace(substr(mac, 0, 8), /:/g, '');
	if (!match(prefix, /^[0-9a-f]{6}$/s) || !stat(OUI)) return null;
	let line = trim(run(`grep -m1 '^${prefix}' ${OUI}`));
	return length(line) > 7 ? substr(line, 7) : null;
}

function guess_category(d) {
	let text = lc(join(' ', filter([ d.custom_name, d.name, d.vendor ], x => x != null)));
	for (let g in GUESS)
		if (match(text, g[0])) return g[1];
	return 'other';
}

// ---------- alerts ----------

export function alerts(limit) {
	let out = [];
	for (let line in split(readfile(ALERTS_RAM) ?? readfile(ALERTS) ?? '', '\n')) {
		if (!length(line)) continue;
		try { push(out, json(line)); } catch (e) {}
	}
	out = reverse(out);
	return slice(out, 0, limit ?? 200);
};

export function add_alert(kind, title, body, severity, key, quiet) {
	let now = time(), all = alerts(300);
	if (key)
		for (let a in all)
			if (a.key == key && now - a.ts < (quiet ?? 900)) return;
	let a = { id: hexenc(open('/dev/urandom', 'r').read(6)), ts: now, kind, severity: severity ?? 'warning', title, body: body ?? '', key };
	let keep = reverse(slice(all, 0, 299));
	push(keep, a);
	let text = join('\n', map(keep, x => sprintf('%J', x))) + '\n';
	if (replace_file(ALERTS, text)) unlink(ALERTS_RAM);
	else replace_file(ALERTS_RAM, text);
	// notifications: queue it and let the sender run in the background
	let p = load(SETTINGS, {}).push;
	if (p?.enabled && push_mode(p)) {
		let f = open(PUSH_QUEUE, 'a');
		if (f) { f.write(sprintf('%J', a) + '\n'); f.close(); }
		system('/usr/sbin/miwrt-push >/dev/null 2>&1 &');
	}
};

// ---------- collecting the router's state ----------

function ucfirst(s) {
	return uc(substr(s, 0, 1)) + substr(s, 1);
}

function networks(conn) {
	// LAN-side interfaces with their IPv4 subnets, used to label a device's network
	let out = [];
	let labels = { lan: 'Main', iot: 'IoT', guest: 'Guest' };
	for (let i in (conn.call('network.interface', 'dump')?.interface ?? [])) {
		if (i.interface in [ 'loopback', 'wan', 'wan6' ] || match(i.interface, /^wan/)) continue;
		for (let a in (i['ipv4-address'] ?? [])) {
			let mask = a.mask >= 32 ? 0xffffffff : (0xffffffff << (32 - a.mask)) & 0xffffffff;
			push(out, { name: labels[i.interface] ?? ucfirst(i.interface), net: ip2int(a.address) & mask, mask });
		}
	}
	return out;
}

function net_of(nets, ip) {
	let n = ip2int(ip);
	if (n == null) return 'Not connected';
	for (let x in nets)
		if ((n & x.mask) == x.net) return x.name;
	return 'Other';
}

function collect(conn) {
	let s = { ts: time() };
	s.board = conn.call('system', 'board') ?? {};
	s.info = conn.call('system', 'info') ?? {};
	s.wan = conn.call('network.interface.wan', 'status') ?? {};
	s.wan6 = conn.call('network.interface.wan6', 'status') ?? {};
	s.leases = conn.call('luci-rpc', 'getDHCPLeases')?.dhcp_leases ?? [];
	s.hints = conn.call('luci-rpc', 'getHostHints') ?? {};
	s.nets = networks(conn);

	s.wifi = [];
	s.radio_down = [];
	let wl = conn.call('network.wireless', 'status') ?? {};
	for (let radio, r in wl) {
		// enabled, not in the middle of a reload, and still not up
		if (!r.disabled && !r.pending && !r.up) push(s.radio_down, radio);
		for (let i in (r.interfaces ?? [])) {
			if (!i.ifname) continue;
			let info = conn.call('iwinfo', 'info', { device: i.ifname }) ?? {};
			let assoc = conn.call('iwinfo', 'assoclist', { device: i.ifname })?.results ?? [];
			push(s.wifi, { ifname: i.ifname, info, assoc });
		}
	}

	// who sits on which cable port
	s.wired = {};
	s.own = {};
	for (let dev in (lsdir('/sys/class/net') ?? [])) {
		let addr = read_trim(`/sys/class/net/${dev}/address`);
		if (addr) s.own[addr] = true;
		if (!match(dev, /^[A-Za-z0-9_.-]+$/s) || !stat(`/sys/class/net/${dev}/bridge`)) continue;
		let ports = {};
		for (let p in (lsdir(`/sys/class/net/${dev}/brif`) ?? []))
			ports[int(substr(read_trim(`/sys/class/net/${dev}/brif/${p}/port_no`), 2), 16)] = p;
		for (let line in split(run(`brctl showmacs ${dev} 2>/dev/null`), '\n')) {
			let f = split(trim(line), /\s+/);
			if (length(f) < 3 || f[2] != 'no' || !is_mac(f[1])) continue;
			let port = ports[+f[0]];
			if (port && !match(port, /^phy|^wl/)) s.wired[f[1]] = port;
		}
	}

	s.usage = {};
	try {
		let nl = json(run('nlbw -c json -g mac 2>/dev/null'));
		let c = nl.columns, im = index(c, 'mac'), ir = index(c, 'rx_bytes'), it = index(c, 'tx_bytes');
		for (let row in nl.data) s.usage[lc(row[im])] = { down: row[ir], up: row[it] };
	} catch (e) {}

	s.rproc = {};
	for (let r in (lsdir('/sys/class/remoteproc') ?? []))
		s.rproc[read_trim(`/sys/class/remoteproc/${r}/name`)] = read_trim(`/sys/class/remoteproc/${r}/state`);

	s.temp = null;   // stays null on a board without a sensor
	for (let z in (lsdir('/sys/class/thermal') ?? [])) {
		if (!match(z, /^thermal_zone/)) continue;
		let t = +read_trim(`/sys/class/thermal/${z}/temp`) / 1000;
		if (s.temp == null || t > s.temp) s.temp = t;
	}

	let wdev = s.wan.l3_device ?? s.wan.device;
	s.wan_bytes = wdev ? { rx: +read_trim(`/sys/class/net/${wdev}/statistics/rx_bytes`), tx: +read_trim(`/sys/class/net/${wdev}/statistics/tx_bytes`) } : null;
	// link speed of the WAN port in Mbit/s, where the kernel knows it (not on a PPP device)
	s.wan_speed = null;
	for (let d in [ s.wan.device, s.wan.l3_device ]) {
		let sp = d ? +read_trim(`/sys/class/net/${d}/speed`) : 0;
		if (sp > 0) { s.wan_speed = sp; break; }
	}
	return s;
}

// ---------- talking to a linked ad blocker (used by the device list and the protection screens) ----------

/* The key of the certificate an https address shows, in the form curl compares it with, or null. */
function tls_key_of(url) {
	let m = match(url, /^https:\/\/([A-Za-z0-9.-]+)(:([0-9]{1,5}))?$/s);
	if (!m) return null;
	let out = trim(run(`timeout 8 openssl s_client -connect ${m[1]}:${m[3] ?? '443'} </dev/null 2>/dev/null | openssl x509 -pubkey -noout 2>/dev/null | openssl pkey -pubin -outform DER 2>/dev/null | openssl dgst -sha256 -binary | openssl base64`));
	// 47DE… is what the pipe gives when no certificate came
	return match(out, /^[A-Za-z0-9+\/]{43}=$/s) && out != '47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=' ? 'sha256//' + out : null;
}

/* A link saved without the outcome of the certificate check (made before the router kept it, or by the
   setup assistant) gets it at the first contact. */
function ag_remember_tls(cfg) {
	locked(() => {
		let kept = load(ETC + '/adblock.json', null);
		if (type(kept) == 'object' && kept.url == cfg.url && kept.tls == null) {
			kept.tls = cfg.tls;
			save_private(ETC + '/adblock.json', kept);
		}
	});
}

/* One request to the ad blocker's own API. An https address must show who it is before it gets the login:
   with a certificate the router's list of authorities accepts (cfg.tls 'ca'), or, for a certificate of
   its own making, with the key it showed at the first contact (cfg.tls 'sha256//…'); cfg.tls is set here
   at that first contact. An http address gets the login unprotected, as the user chose. */
export function ag_call(cfg, path, payload, method) {
	if (!cfg || !match(cfg.url ?? '', /^https?:\/\/[A-Za-z0-9.-]+(:[0-9]{1,5})?$/s)) return { code: 0, error: 'No ad blocker is linked.' };
	let id = hexenc(open('/dev/urandom', 'r').read(6));
	let headf = `${RUN}/ag-${id}.hdr`, bodyf = null;
	// the login goes to curl in a file only root can read: a command line is open to every process
	mkdir(RUN);
	let hf = open(headf, 'w', 0600);
	if (!hf) return { code: 0, error: 'The router could not prepare the request to the ad blocker.' };
	hf.write(`Authorization: Basic ${b64enc(cfg.username + ':' + cfg.password)}\n`);
	hf.close();
	let cmd = `curl -g -sS --connect-timeout 8 -m 20 -H @${headf}`;
	if (payload != null) {
		bodyf = `${RUN}/ag-${id}.json`;
		writefile(bodyf, sprintf('%J', payload));
		cmd += ` -H 'Content-Type: application/json' --data-binary @${bodyf}`;
	}
	if (method == 'PUT') cmd += ' -X PUT';
	let secure = substr(cfg.url, 0, 6) == 'https:';
	// An ad blocker that sends http callers on to its https port is followed there, and one with a
	// certificate the authorities vouch for to another such one. With a remembered key nobody is
	// followed: curl holds the key against the first connection only, not against where it is sent.
	let follow = '-L --location-trusted --max-redirs 5 --post301 --post302';
	let ask = (tls) => {
		let how = `-k ${follow} --proto-redir =http,https`;
		if (secure) how = tls == 'ca' ? `${follow} --proto-redir =https` : `-k --pinnedpubkey '${tls}'`;
		let out = run(`${cmd} ${how} -w '\\n%{http_code} %{exitcode}' '${cfg.url}${path}' 2>/dev/null`);
		let m = match(out, /\n([0-9]{3}) ([0-9]+)$/s);
		return m ? { http: +m[1], exit: +m[2], text: substr(out, 0, length(out) - length(m[0])) } : { http: 0, exit: -1, text: '' };
	};
	let r;
	if (!secure) r = ask(null);
	else if (cfg.tls == null) {
		r = ask('ca');
		let seen = r.http ? 'ca' : (r.exit == 60 ? tls_key_of(cfg.url) : null);
		if (seen) {
			if (seen != 'ca') r = ask(seen);
			cfg.tls = seen;
			ag_remember_tls(cfg);
		}
	}
	else if (cfg.tls == 'ca' || match(cfg.tls, /^sha256\/\/[A-Za-z0-9+\/]{43}=$/s)) r = ask(cfg.tls);
	else r = { http: 0, exit: 90, text: '' };
	unlink(headf);
	if (bodyf) unlink(bodyf);
	if (r.exit == 90) return { code: 0, error: 'The ad blocker shows another certificate than the one it was linked with. If you changed it yourself, link the ad blocker again.' };
	if (r.exit == 60) return { code: 0, error: 'The router does not accept the ad blocker\'s certificate. Check it, or link the ad blocker again.' };
	if (!r.http) return { code: 0, error: 'Cannot reach the ad blocker at that address.' };
	if (r.http < 200 || r.http > 299) return { code: r.http, error: (r.http == 401 || r.http == 403) ? 'The ad blocker rejected the user name or password.' : `The ad blocker answered with error ${r.http}.` };
	let out = r.text, data = null;
	if (match(out, /^\s*[\[{]/)) { try { data = json(out); } catch (e) {} }
	return { code: 200, data, text: out };
};

/* One device's exemption from ad blocking: a client entry in AdGuard Home, keyed by its address. */
function adblock_client(mac, ip, label) {
	let cfg = load(ETC + '/adblock.json', null);
	if (!cfg) return 'Link an ad blocker first.';
	let name = 'MiWRT ' + mac;
	ag_call(cfg, '/control/clients/delete', { name });   // fine if it did not exist
	if (!ip) return null;
	if (!match(ip, /^[0-9]{1,3}(\.[0-9]{1,3}){3}$/s)) return 'This device has no usable address.';
	let r = ag_call(cfg, '/control/clients/add', { name, ids: [ ip ], use_global_settings: false, filtering_enabled: false,
		parental_enabled: false, safebrowsing_enabled: false, safesearch_enabled: false, use_global_blocked_services: true,
		blocked_services: [], upstreams: [], tags: [] });
	return r.code == 200 ? null : (r.error ?? 'The ad blocker refused that.');
}

// ---------- pausing: manual, waiting for approval, timers, groups, schedules ----------

export function settings() {
	let c = load(SETTINGS, {});
	let kinds = {};
	for (let k in PUSH_KINDS) kinds[k] = (c.push?.kinds ?? {})[k] !== false;
	return { watchdog: c.watchdog !== false, approve_new: !!c.approve_new, guest_until: c.guest_until ?? 0,
		push: { enabled: !!c.push?.enabled, relay: c.push?.relay ?? (length(DEFAULT_RELAY) ? DEFAULT_RELAY : null), kinds },
		night: { enabled: !!c.night?.enabled, from: c.night?.from ?? '23:00', to: c.night?.to ?? '07:00' } };
};

function minutes_of(hhmm) {
	let m = match(hhmm ?? '', /^([01][0-9]|2[0-3]):([0-5][0-9])$/s);
	return m ? (+m[1]) * 60 + (+m[2]) : null;
}

export function schedule_active(sc, lt) {
	if (!sc.enabled) return false;
	let from = minutes_of(sc.from), to = minutes_of(sc.to), now = lt.hour * 60 + lt.min;
	if (from == null || to == null || from == to) return false;
	let today = lt.wday, yesterday = lt.wday == 1 ? 7 : lt.wday - 1;   // 1 = Monday .. 7 = Sunday
	if (from < to) return (today in sc.days) && now >= from && now < to;
	return ((today in sc.days) && now >= from) || ((yesterday in sc.days) && now < to);   // runs past midnight
};

/* mac -> reason, for every device that must not reach the internet right now */
function block_reasons(db, now) {
	let out = {}, groups = load(GROUPS, []), by_id = {};
	for (let mac, d in db) {
		if (d.blocked) out[mac] = 'paused';
		else if (d.pending) out[mac] = 'approval';
		else if ((d.pause_until ?? 0) > now) out[mac] = 'timer';
	}
	for (let g in groups) {
		by_id[g.id] = g;
		if (g.paused || (g.pause_until ?? 0) > now)
			for (let mac in g.macs) if (!(mac in out)) out[mac] = 'group';
	}
	let lt = localtime(now);
	for (let sc in load(SCHEDULES, [])) {
		if (!schedule_active(sc, lt)) continue;
		let macs = [ ...(sc.macs ?? []) ];
		for (let gid in (sc.groups ?? [])) if (by_id[gid]) push(macs, ...by_id[gid].macs);
		for (let mac in macs) if (!(mac in out)) out[mac] = 'schedule';
	}
	return out;
}

/* Write the pause list for the firewall, only when it changed. */
function sync_blocked(reasons) {
	let macs = sort(filter(keys(reasons), m => is_mac(m)));
	let want = join('\n', macs);
	if (want == trim(readfile(BLOCKED_LIST) ?? '') && stat(BLOCKED_NFT)) return;
	writefile(BLOCKED_NFT, length(macs) ? `ether saddr { ${join(', ', macs)} } counter reject comment "MiWRT: internet paused from the app"\n` : '');
	if (system([ 'fw4', 'check' ]) != 0) {
		writefile(BLOCKED_NFT, '');
		system('logger -t miwrt-hubd "pause list rejected by the firewall check, cleared"');
	}
	system([ 'fw4', '-q', 'reload' ]);
	writefile(BLOCKED_LIST, want + '\n');
	// traffic of devices on the VPN goes to Xray on the router itself and never meets the forward
	// chain: the VPN's rules leave paused devices out
	if (access('/usr/sbin/miwrt-tunnel')) system('(/usr/sbin/miwrt-tunnel paused) >/dev/null 2>&1 </dev/null &');
}

// ---------- device list ----------

function merge_devices(s, db, rt) {
	let now = s.ts, dirty = false;
	let leases = {}, assoc = {};
	for (let l in s.leases) leases[lc(l.macaddr)] = l;
	let hints = {};
	for (let m, h in s.hints) hints[lc(m)] = h;
	for (let w in s.wifi) {
		let band = (w.info.frequency ?? 0) > 4000 ? '5 GHz' : '2.4 GHz';
		for (let a in w.assoc)
			assoc[lc(a.mac)] = { band, signal: a.signal, rx_rate: a.rx?.rate, tx_rate: a.tx?.rate, connected: a.connected_time };
	}

	let seen = {};
	for (let m in keys(assoc)) seen[m] = true;
	for (let m in keys(s.wired)) seen[m] = true;
	for (let m in keys(leases)) seen[m] = true;

	let live = {};
	for (let mac in keys(seen)) {
		if (s.own[mac] || match(mac, /^(01:00:5e|33:33|ff:ff)/)) continue;
		let online = (mac in assoc) || (mac in s.wired);
		let hip = hints[mac]?.ipaddrs;
		let ip = leases[mac]?.ipaddr ?? (hip ? hip[0] : null);
		if ((mac in s.wired) && ip && net_of(s.nets, ip) == 'Other') continue;   // the provider's gateway and the like
		if ((mac in s.wired) && !ip && !(mac in leases) && !(mac in db)) continue;

		let d = db[mac];
		if (!d) {
			// A ceiling on remembered devices: something that keeps inventing addresses must not fill the
			// router's storage. A device nobody named makes room, first the ones seen within one day only (such
			// as made-up addresses), then the oldest; if all are named, the new one waits.
			if (length(db) >= MAX_DEVICES) {
				let oldest = null, at = null, brief = null;
				for (let m, o in db) {
					if ((m in assoc) || (m in s.wired) || !plain_device(o)) continue;
					let t = o.last_seen ?? o.first_seen ?? 0, once = t - (o.first_seen ?? 0) < 86400;
					if (at == null || (once && !brief) || (once == brief && t < at)) { at = t; oldest = m; brief = once; }
				}
				if (oldest == null) continue;
				delete db[oldest];
			}
			d = db[mac] = { first_seen: now, vendor: vendor_of(mac) };
			dirty = true;
			rt.new_seen = filter(rt.new_seen ?? [], t => now - t < 3600);
			push(rt.new_seen, now);
			if (!rt.learning && online && length(rt.new_seen) > 10) {
				// more than ten new devices in an hour: one alert for the lot
				if (settings().approve_new) d.pending = true;
				add_alert('device', 'Many new devices are joining', 'More than ten new devices appeared within an hour. Open Devices to see them.', 'warning', 'new-flood', 3600);
			} else if (!rt.learning && online) {
				let label = leases[mac]?.hostname ?? d.vendor ?? mac;
				let where = `the ${net_of(s.nets, ip)} network${(mac in assoc) ? ' (' + assoc[mac].band + ')' : ' (cable)'}`;
				if (settings().approve_new) {
					d.pending = true;
					add_alert('device', 'A new device is waiting for approval', `${label} joined ${where}. It has no internet until you allow it.`, 'warning', 'new-' + mac, 86400);
				} else {
					add_alert('device', 'New device joined', `${label} connected to ${where}.`, 'warning', 'new-' + mac, 86400);
				}
			}
		}
		let host = leases[mac]?.hostname ?? hints[mac]?.name;
		if (host && host != d.name) { d.name = host; dirty = true; }
		if (ip && ip != d.ip) {
			d.ip = ip; dirty = true;
			if (d.unfiltered && d.unfiltered != ip && !adblock_client(mac, ip, null)) d.unfiltered = ip;
		}
		if (online && now - (d.last_seen ?? 0) > 21600) { d.last_seen = now; dirty = true; }   // coarse on flash
		live[mac] = { online, link: assoc[mac] ?? ((mac in s.wired) ? { band: 'Cable', port: s.wired[mac] } : null), seen: online ? now : null };
	}
	if (!rt.last_seen) rt.last_seen = {};
	for (let mac, l in live) if (l.online) rt.last_seen[mac] = now;
	for (let mac, d in db)
		if (d.pause_until && d.pause_until <= now) { delete d.pause_until; dirty = true; }

	// forget devices nobody named that have not been seen for 90 days (rotating private addresses, guests)
	for (let mac in keys(db)) {
		let d = db[mac];
		if (!(mac in live) && plain_device(d) && now - (d.last_seen ?? d.first_seen ?? now) > 90 * 86400) {
			delete db[mac];
			dirty = true;
		}
	}
	for (let mac in keys(rt.last_seen)) if (!(mac in db)) delete rt.last_seen[mac];
	if (dirty) save(DEVICES, db);

	let reasons = block_reasons(db, now);
	sync_blocked(reasons);

	// live speed per device from the traffic counters, and today's totals
	let dt = now - (rt.usage_ts ?? 0), prev = rt.usage_prev ?? {}, rates = {};
	if (dt > 0 && dt < 300)
		for (let mac, u in s.usage) {
			let p = prev[mac];
			if (p && u.down >= p.down && u.up >= p.up) rates[mac] = { down: int((u.down - p.down) * 8 / dt), up: int((u.up - p.up) * 8 / dt) };
		}
	rt.usage_prev = s.usage; rt.usage_ts = now;
	let lt = localtime(now), day = sprintf('%04d-%02d-%02d', lt.year, lt.mon, lt.mday);
	if (rt.day != day) {
		if (rt.day && rt.day_base) {   // a day ended: keep its totals (one flash write a day)
			let hist = load(USAGE, []), total = { down: 0, up: 0 }, per = [];
			for (let mac, u in s.usage) {
				let b = rt.day_base[mac] ?? { down: 0, up: 0 };
				let dn = u.down >= b.down ? u.down - b.down : u.down, up = u.up >= b.up ? u.up - b.up : u.up;
				total.down += dn; total.up += up;
				if (dn + up > 0) push(per, { mac, down: dn, up });
			}
			per = slice(sort(per, (a, b) => (b.down + b.up) - (a.down + a.up)), 0, 10);
			push(hist, { day: rt.day, total, top: per });
			save(USAGE, slice(hist, max(0, length(hist) - 30)));
		}
		rt.day = day; rt.day_base = s.usage;
	}
	let groups = load(GROUPS, []);

	let out = [];
	for (let mac, d in db) {
		let l = live[mac] ?? { online: false, link: null };
		let cat = d.category ?? guess_category(d);
		push(out, {
			mac, vendor: d.vendor,
			name: d.custom_name ?? d.name ?? (d.vendor ? d.vendor + ' device' : 'Unnamed device'),
			hostname: d.name, ip: d.ip, network: d.ip ? net_of(s.nets, d.ip) : 'Not connected',
			online: l.online, link: l.link, usage: s.usage[mac], private_mac: is_private_mac(mac),
			category: cat, icon: d.icon ?? CATEGORIES[cat] ?? 'questionmark.circle',
			custom: !!(d.custom_name || d.category || d.icon),
			blocked: (mac in reasons), block_reason: reasons[mac], pending: !!d.pending, pause_until: d.pause_until,
			fixed_ip: !!d.fixed_ip, unfiltered: !!d.unfiltered, groups: map(filter(groups, g => (mac in g.macs)), g => g.id),
			rate: rates[mac], today: (() => {
				let u = s.usage[mac], b = (rt.day_base ?? {})[mac];
				if (!u) return null;
				if (!b) return { down: u.down, up: u.up };
				return { down: u.down >= b.down ? u.down - b.down : u.down, up: u.up >= b.up ? u.up - b.up : u.up };
			})(),
			router_name_synced: d.custom_name ? (host_slug(d.custom_name) == d.name) : null,
			first_seen: d.first_seen, last_seen: rt.last_seen[mac] ?? d.last_seen
		});
	}
	let rank = d => (d.online ? '0' : '1') + d.network + lc(d.name);
	return sort(out, (a, b) => rank(a) < rank(b) ? -1 : (rank(a) > rank(b) ? 1 : 0));
}

function dns_ok() {
	// can the router itself resolve a name through its own resolver?
	return match(run('nslookup -timeout=2 openwrt.org 127.0.0.1 2>/dev/null'), /Address[^\n]*\n(.|\n)*Address/) != null;
}

function build_status(s, rt, devices) {
	let mem = s.info.memory ?? {};
	let radios = [];
	for (let w in s.wifi)
		push(radios, { ifname: w.ifname, ssid: w.info.ssid, band: (w.info.frequency ?? 0) > 4000 ? '5 GHz' : '2.4 GHz',
			channel: w.info.channel, width: w.info.htmode ?? '', txpower: w.info.txpower, clients: length(w.assoc) });
	let last = alerts(1);
	return {
		router: { reachable: true, age: 0, model: s.board.model, firmware: s.board.release?.description, hostname: s.board.hostname,
			uptime: s.info.uptime, load: map(s.info.load ?? [], x => x / 65536.0),
			memory_used_pct: mem.total ? int(100 - 100 * (mem.available ?? 0) / mem.total) : null,
			temperature: s.temp == null ? null : int(s.temp), leds: stat(ETC + '/leds-off') ? 'off' : 'on', can_control: true, updated: s.ts,
			watchdog: load(SETTINGS, {}).watchdog !== false },
		// what this router has; the app shows only these parts
		capabilities: { slots: !!stat('/usr/libexec/be7000-slots'), split5g: !!stat('/usr/sbin/be7000-5g-split'),
			usb: !!stat('/sys/bus/usb/devices'), temperature: s.temp != null, wifi_cores: length(s.rproc) > 0,
			sqm: !!stat('/etc/init.d/sqm'), banip: !!stat('/etc/init.d/banip'), wan_speed_mbit: s.wan_speed },
		internet: { up: !!s.wan.up, ipv4: (s.wan['ipv4-address'] ?? [ {} ])[0]?.address, ipv6: !!s.wan6.up, uptime: s.wan.uptime,
			down_bps: rt.rates?.down ?? 0, up_bps: rt.rates?.up ?? 0 },
		wifi: { radios, cores: s.rproc, down: s.radio_down },
		dns: { ok: rt.dns_ok },
		devices: { online: length(filter(devices, d => d.online)), known: length(devices), paused: length(filter(devices, d => d.blocked)),
			pending: length(filter(devices, d => d.pending)) },
		settings: settings(),
		alerts: { total: length(alerts(300)), last: last[0] }
	};
}

/* Free space for the settings in KB; null when df does not say. */
export function overlay_kb() {
	let m = match(run('df -k /overlay 2>/dev/null'), /\n\S+\s+([0-9]+)\s+[0-9]+\s+([0-9]+)\s/);
	return m && +m[1] > 0 ? +m[2] : null;
};

/* What the Wi-Fi and the kernel logged before a stall, kept over a restart: the log is in memory and
   holds a few hours. The last two are kept. They name devices by address, so only root reads them. */
function note_wifi_log(reason) {
	let free = overlay_kb();
	if (free == null || free < 1024) return false;
	// logread's own search sees the message without the program's name: the printed lines are searched
	let text = run("logread 2>/dev/null | grep -e ' hostapd: \\| kernel: ' | tail -n 300");
	if (!length(text)) return false;
	let now = localtime();
	let head = sprintf('%04d-%02d-%02d %02d:%02d:%02d  %s\n%s\n', now.year, now.mon, now.mday, now.hour, now.min, now.sec, reason, read_trim('/etc/miwrt-release') ?? '');
	if (!replace_file(WIFI_LOG_NEW, head + substr(text, -49152), true)) return false;
	// onto the flash now and not in half a minute: the plug may be pulled before that
	system('sync >/dev/null 2>&1 &');
	return true;
}

/* The record becomes the one to keep, the one before it moves to .1. */
function keep_wifi_log() {
	// empty: the power went before it was written
	if (!(stat(WIFI_LOG_NEW)?.size > 0)) { unlink(WIFI_LOG_NEW); return false; }
	if (stat(WIFI_LOG)) rename(WIFI_LOG, WIFI_LOG + '.1');
	return !!rename(WIFI_LOG_NEW, WIFI_LOG);
}

/* Alerts that only show up in the system log: radar on 5 GHz, a device that keeps failing to join, kernel trouble,
   a Wi-Fi stall. */
function log_alerts(rt, db) {
	// logread takes a basic expression: the bar needs its backslash, without it nothing is ever found
	let raw = split(run("logread -e 'DFS-RADAR-DETECTED\\|radar detected\\|did not acknowledge \\|failed to flush transmit queue\\|AP-DISABLED\\|Kernel panic\\|Oops\\|Out of memory' 2>/dev/null"), '\n');
	// only lines written by the access point or the kernel count, going by the place where the program's name
	// stands: a device can put any text into the log through the name it gives when it asks for an address
	let lines = filter(raw, l => match(l, /^[A-Za-z]+ +[A-Za-z]+ +[0-9]+ [0-9:]+ [0-9]+ [a-z0-9]+\.[a-z]+ (hostapd|kernel): /) != null);
	// Lines from before the first pass are history. So is everything after a change of the time zone: the
	// log prints its old lines with the new time, and none of them would be recognised.
	let zone = (read_trim('/tmp/TZ') ?? '') + (readlink('/tmp/localtime') ?? ''), start = 0;
	// a record nobody decided about: the router was restarted, perhaps because of what it is about
	if (rt.log_mark == null && !rt.stall) keep_wifi_log();
	if (rt.log_mark == null || (rt.log_zone ?? zone) != zone) start = length(lines);
	else {
		let i = rindex(lines, rt.log_mark);
		start = i >= 0 ? i + 1 : 0;
	}
	rt.log_zone = zone;
	rt.log_mark = length(lines) ? lines[length(lines) - 1] : (rt.log_mark ?? '');
	if (!rt.join_fail) rt.join_fail = {};
	let now = time();
	for (let m in keys(rt.join_fail)) if (now - (rt.join_fail[m].since ?? 0) > 3600) delete rt.join_fail[m];
	let why = null, unanswered = 0, who = {};
	for (let line in slice(lines, start)) {
		let kernel = match(line, /^[^:]*:[^:]*:[^:]* kernel: /) != null;
		if (match(line, /AP-DISABLED/)) rt.wifi_changed = now;
		else if (kernel && match(line, /failed to flush transmit queue/)) why = 'the radio could not send its queue';
		else if (match(line, /DFS-RADAR-DETECTED|radar detected/)) {
			rt.wifi_changed = now;
			add_alert('radio', 'Radar detected on 5 GHz', 'The router is moving 5 GHz to another channel. It may pause for about a minute.', 'warning', 'radar', 600);
		}
		else if (kernel && match(line, /Kernel panic|Oops(:|\[)|Out of memory/))
			add_alert('router', 'Router kernel error', 'The router logged a serious internal error.', 'critical', 'kernel', 3600);
		else {
			let m = match(line, /STA ([0-9a-f:]{17}) IEEE 802\.11: did not acknowledge (authentication|association)/);
			if (!m) continue;
			unanswered++;
			who[m[1]] = true;
			if (m[2] != 'authentication') continue;
			// Addresses can be made up by anybody within reach of the radio: a limit to how many are
			// remembered, and to how many alerts a day they can cause.
			if (!rt.join_fail[m[1]] && length(rt.join_fail) >= 100) continue;
			let j = rt.join_fail[m[1]] ?? { since: now, n: 0 };
			j.n++;
			rt.join_fail[m[1]] = j;
			if (j.n >= 30) {
				rt.join_fail[m[1]] = { since: now, n: 0 };
				let said = {};
				for (let k, t in rt.join_said ?? {}) if (now - t < 86400) said[k] = t;
				rt.join_said = said;
				if (said[m[1]] || length(said) >= 3) continue;
				said[m[1]] = now;
				let d = db[m[1]] ?? {};
				add_alert('device', 'A device keeps failing to join Wi-Fi', `${d.custom_name ?? d.name ?? d.vendor ?? m[1]} tried ${j.n} times in the last hour. Weak signal or a faulty unit.`, 'info', 'joinfail-' + m[1], 86400);
			}
		}
	}
	// A radio that stopped sending: packets it could not get rid of, or a burst of answers that several
	// devices did not receive. A network that is switched off, set anew or moved away from radar looks the
	// same and is no fault, and its lines may come later. So the record is written now, before somebody
	// pulls the plug, and the next pass decides whether it stays.
	if (!why && unanswered >= 10 && length(who) > 1) why = `${unanswered} answers to joining devices were not received`;
	if (why && !rt.stall && (rt.wifi_changed ?? 0) < now - 60 && now - (rt.wifi_log_ts ?? 0) >= 21600 && note_wifi_log(why)) rt.stall = { ts: now };
	if (rt.stall && now - rt.stall.ts >= 20) {
		let s = rt.stall;
		delete rt.stall;
		if ((rt.wifi_changed ?? 0) >= s.ts - 60) unlink(WIFI_LOG_NEW);
		else if (keep_wifi_log()) {
			rt.wifi_log_ts = now;
			add_alert('radio', 'Wi-Fi stopped for a moment', `Devices may have lost the connection briefly. The log of that moment is kept in ${WIFI_LOG}, in case it happens again.`, 'info', 'wifi-stall', 21600);
		}
	}
}

/* Wi-Fi recovery: a crashed Wi-Fi core that does not come back by itself leaves its radio silent
   until the router restarts. After three passes (about 90 s) in that state the router restarts
   itself: not in the first 10 minutes after boot, and at most 3 times a day. */
function watchdog(s, rt) {
	if (!rt.rproc_bad) rt.rproc_bad = {};
	if (!rt.rproc_ran) rt.rproc_ran = {};
	let stuck = null;
	for (let name, st in s.rproc) {
		if (st == 'running') { rt.rproc_ran[name] = true; delete rt.rproc_bad[name]; continue; }
		if (!rt.rproc_ran[name]) continue;   // only a core that was working since boot counts as crashed
		rt.rproc_bad[name] = (rt.rproc_bad[name] ?? 0) + 1;
		if (rt.rproc_bad[name] >= 3) stuck = name;
	}
	if (!stuck || load(SETTINGS, {}).watchdog === false || (s.info.uptime ?? 0) < 600) return;
	let today = int(s.ts / 86400), wd = load(WATCHDOG, {});
	if (wd.day != today) wd = { day: today, count: 0 };
	if (wd.count >= 3) {
		add_alert('radio', 'Wi-Fi is down and the router will not restart again today', `Wi-Fi core ${stuck} keeps crashing. Three automatic restarts were already used today.`, 'critical', 'wd-giveup', 86400);
		return;
	}
	wd.count++;
	save(WATCHDOG, wd);
	add_alert('radio', 'Restarting the router to bring Wi-Fi back', `Wi-Fi core ${stuck} crashed and did not recover. Automatic restart ${wd.count} of 3 today.`, 'critical', 'wd-reboot', 300);
	system('logger -t miwrt-hubd "Wi-Fi core stuck, restarting the router"; (sleep 5; reboot) >/dev/null 2>&1 &');
	// after the restart is on its way, so that nothing here can hold it up
	try { if (note_wifi_log(`Wi-Fi core ${stuck} did not come back, automatic restart ${wd.count} of 3`) && keep_wifi_log()) rt.wifi_log_ts = time(); } catch (e) { warn(`wifi log: ${e}\n`); }
}

/* The router's lights off, or back the way they were. */
export function set_leds(on) {
	if (!on) {
		if (!stat(ETC + '/leds-off')) {
			let saved = [];
			for (let l in (lsdir('/sys/class/leds') ?? [])) {
				let m = match(readfile(`/sys/class/leds/${l}/trigger`) ?? '', /\[([^\]]+)\]/);
				push(saved, { led: l, trigger: m ? m[1] : 'none', brightness: read_trim(`/sys/class/leds/${l}/brightness`) });
			}
			save(ETC + '/leds.saved', saved);
			writefile(ETC + '/leds-off', '');
		}
		for (let l in (lsdir('/sys/class/leds') ?? [])) {
			writefile(`/sys/class/leds/${l}/trigger`, 'none');
			writefile(`/sys/class/leds/${l}/brightness`, '0');
		}
	} else if (stat(ETC + '/leds-off')) {
		for (let x in load(ETC + '/leds.saved', [])) {
			if (!match(x.led, /^[A-Za-z0-9:._-]+$/s) || !stat(`/sys/class/leds/${x.led}`)) continue;
			writefile(`/sys/class/leds/${x.led}/trigger`, x.trigger);
			if (x.trigger == 'none') writefile(`/sys/class/leds/${x.led}/brightness`, x.brightness);
		}
		unlink(ETC + '/leds-off');
	}
};

// One pass: collect, detect changes, refresh the cached answers the app reads.
/* s: what collect() saw, taken before the lock (see locked()). */
function tick_unlocked(s) {
	mkdir(ETC); mkdir(RUN);
	let rt = load(RUN + '/runtime.json', {});
	let first = !stat(DEVICES);
	let db = load(DEVICES, {});
	if (first) rt.learning_until = s.ts + 600;
	rt.learning = (rt.learning_until ?? 0) > s.ts;

	// internet speed from the WAN byte counters
	if (s.wan_bytes && rt.wan_bytes && s.ts > rt.wan_ts) {
		let dt = s.ts - rt.wan_ts, d = (s.wan_bytes.rx - rt.wan_bytes.rx) * 8 / dt, u = (s.wan_bytes.tx - rt.wan_bytes.tx) * 8 / dt;
		if (d >= 0 && u >= 0) rt.rates = { down: int(d), up: int(u) };
	}
	rt.wan_bytes = s.wan_bytes; rt.wan_ts = s.ts;

	let wan_up = !!s.wan.up;
	if (rt.wan_up != null && wan_up != rt.wan_up)
		wan_up ? add_alert('internet', 'Internet is back', '', 'info')
		       : add_alert('internet', 'Internet is down', 'The router lost its connection to the provider.', 'critical');
	rt.wan_up = wan_up;

	if (!rt.rproc) rt.rproc = {};
	for (let name, st in s.rproc) {
		let old = rt.rproc[name];
		if (old != null && st != old)
			st != 'running' ? add_alert('radio', 'Wi-Fi radio crashed', `Wi-Fi core ${name} is '${st}'. Its devices are offline until it restarts.`, 'critical', 'radio-down')
			                : add_alert('radio', 'Wi-Fi radio recovered', `Wi-Fi core ${name} is running again.`, 'info');
		rt.rproc[name] = st;
	}
	// a radio that is enabled but not running, as netifd sees it: works on every
	// Wi-Fi driver, not only on boards with remote Wi-Fi cores. Two passes in a
	// row (about a minute) before the alert, and not while the boot settles.
	if ((s.info.uptime ?? 0) >= 180) {
		let down = {};
		for (let r in s.radio_down) {
			down[r] = (rt.radio_down?.[r] ?? 0) + 1;
			if (down[r] == 2) add_alert('radio', 'Wi-Fi radio is down', `Radio ${r} is switched on but not running. Its devices are offline until it comes back.`, 'critical', `radio-off-${r}`);
		}
		for (let r, n in (rt.radio_down ?? {}))
			if (!(r in down) && n >= 2) add_alert('radio', 'Wi-Fi radio is back', `Radio ${r} is running again.`, 'info');
		rt.radio_down = down;
	}
	watchdog(s, rt);
	log_alerts(rt, load(DEVICES, {}));

	if (wan_up && (s.ts - (rt.dns_ts ?? 0)) >= 60) {
		let ok = dns_ok();
		if (rt.dns_ok === true && !ok) add_alert('dns', 'DNS is not answering', 'The router cannot look up names. Websites will not open.', 'critical', 'dns-down');
		if (rt.dns_ok === false && ok) add_alert('dns', 'DNS is back', '', 'info');
		rt.dns_ok = ok; rt.dns_ts = s.ts;
	}

	// lights off at night, back on in the morning (only if they were on)
	let st = settings(), lt_now = localtime(s.ts);
	let in_night = st.night.enabled && schedule_active({ enabled: true, from: st.night.from, to: st.night.to, days: [ 1, 2, 3, 4, 5, 6, 7 ] }, lt_now);
	if (in_night && !rt.night_on && !stat(ETC + '/leds-off')) { set_leds(false); rt.night_on = true; }
	else if (!in_night && rt.night_on) { set_leds(true); rt.night_on = false; }

	let devices = merge_devices(s, db, rt);
	// one sample every five minutes for the health charts (memory only, 48 hours)
	if (s.ts - (rt.hist_ts ?? 0) >= 300) {
		let mem = s.info.memory ?? {}, h = load(HISTORY, []);
		push(h, { ts: s.ts, temp: s.temp == null ? null : int(s.temp), mem: mem.total ? int(100 - 100 * (mem.available ?? 0) / mem.total) : null,
			down: rt.rates?.down ?? 0, up: rt.rates?.up ?? 0, clients: length(filter(devices, d => d.online)), wan: !!s.wan.up });
		save(HISTORY, slice(h, max(0, length(h) - 576)));
		rt.hist_ts = s.ts;
	}
	save(RUN + '/devices.json', { devices });
	save(RUN + '/status.json', build_status(s, rt, devices));
	save(RUN + '/runtime.json', rt);
}

export function tick() {
	let s = collect(connect());
	return locked(() => tick_unlocked(s));
};

export function cached(name) {
	let st = stat(`${RUN}/${name}.json`);
	if (!st || time() - st.mtime > 90) tick();
	let out = load(`${RUN}/${name}.json`, {});
	if (name == 'status' && out.router) out.router.age = max(0, time() - (out.router.updated ?? time()));
	return out;
};

export function set_watchdog(on) {
	locked(() => {
		let c = load(SETTINGS, {});
		c.watchdog = !!on;
		save(SETTINGS, c);
	});
	tick();
};

// ---------- changes the app can make ----------

function apply_hosts(db) {
	let c = cursor(), old = [];
	c.foreach('dhcp', 'host', s => { if (match(s['.name'], /^miwrt_h_[0-9a-f]{12}$/s)) push(old, s['.name']); });
	let manual = {};
	c.foreach('dhcp', 'host', s => { if (!match(s['.name'], /^miwrt_h_/)) for (let m in (type(s.mac) == 'array' ? s.mac : [ s.mac ])) if (m) manual[lc(m)] = true; });
	for (let sid in old) c.delete('dhcp', sid);
	for (let mac, d in db) {
		let slug = d.custom_name ? host_slug(d.custom_name) : null;
		let fixed = (d.fixed_ip && match(d.fixed_ip, /^[0-9]{1,3}(\.[0-9]{1,3}){3}$/s)) ? d.fixed_ip : null;
		if ((!slug && !fixed) || !is_mac(mac) || manual[mac]) continue;   // a lease made by hand in LuCI keeps its own settings
		let sid = 'miwrt_h_' + replace(mac, /:/g, '');
		c.set('dhcp', sid, 'host');
		c.set('dhcp', sid, 'mac', mac);
		if (slug ?? host_slug(d.name)) c.set('dhcp', sid, 'name', slug ?? host_slug(d.name));
		if (fixed) c.set('dhcp', sid, 'ip', fixed);
	}
	c.commit('dhcp');
	// The reload is done by the next 30 s pass, one at a time. Reloading from here could hit the address
	// server twice in a row, and a reload signal that arrives while it is still starting stops it.
	writefile(RUN + '/dnsmasq-reload', '1');
}


function update_device_unlocked(mac, b, s) {
	let db = load(DEVICES, {}), d = db[mac];
	if (!d) return 'unknown device';
	let hosts = false, block = false;
	if ('name' in b) {
		// no line break: the name ends up in the settings of the address service
		let n = type(b.name) == 'string' ? trim(replace(b.name, /[[:cntrl:]]/g, ' ')) : '';
		n = length(n) ? substr(n, 0, 60) : null;
		if (n != d.custom_name) hosts = true;
		if (n) d.custom_name = n; else delete d.custom_name;
	}
	if ('category' in b) {
		if (b.category != null && !(b.category in CATEGORIES)) return 'unknown category';
		if (b.category) d.category = b.category; else delete d.category;
	}
	if ('icon' in b) {
		if (b.icon != null && !(b.icon in ICONS)) return 'unknown icon';
		if (b.icon) d.icon = b.icon; else delete d.icon;
	}
	let label = d.custom_name ?? d.name ?? d.vendor ?? mac;
	if ('blocked' in b) {
		block = (!!b.blocked != !!d.blocked);
		if (b.blocked) d.blocked = true; else { delete d.blocked; delete d.pause_until; }
		if (block) add_alert('device', d.blocked ? 'Internet paused' : 'Internet resumed', label, 'info');
	}
	if ('pause_minutes' in b) {
		let m = int(+b.pause_minutes);
		if (m < 0 || m > 10080) return 'Choose between 1 minute and 7 days.';
		if (m > 0) { d.pause_until = time() + m * 60; add_alert('device', 'Internet paused for a while', `${label}, for ${m >= 60 ? int(m / 60) + ' h' : m + ' min'}.`, 'info'); }
		else delete d.pause_until;
	}
	if ('approve' in b && d.pending) {
		delete d.pending;
		if (!b.approve) d.blocked = true;
		add_alert('device', b.approve ? 'Device allowed' : 'Device blocked', label, 'info');
	}
	if ('filtering' in b) {
		// "off": this device bypasses ad blocking (a named client in the linked ad blocker); "on": back to normal
		let off = b.filtering == 'off';
		if (off && !d.ip) return 'This device has no address yet.';
		let err = adblock_client(mac, off ? d.ip : null, label);
		if (err) return err;
		if (off) d.unfiltered = d.ip; else delete d.unfiltered;
		add_alert('device', off ? 'Ad blocking turned off for a device' : 'Ad blocking back on for a device', label, 'info');
	}
	if ('fixed_ip' in b) {
		if (b.fixed_ip && !d.ip) return 'This device has no address yet.';
		if (!!b.fixed_ip != !!d.fixed_ip) hosts = true;
		if (b.fixed_ip) d.fixed_ip = d.ip; else delete d.fixed_ip;
	}
	save(DEVICES, db);
	if (hosts) apply_hosts(db);
	tick_unlocked(s);
	return null;
}

export function update_device(mac, b) {
	let s = collect(connect());
	return locked(() => update_device_unlocked(mac, b, s));
};

export function random_bytes(n) {
	let f = open('/dev/urandom', 'r'), raw = f.read(n);
	f.close();
	return raw;
};

function new_id() {
	return hexenc(open('/dev/urandom', 'r').read(4));
}

function clean_macs(list, db) {
	let out = [];
	for (let m in (type(list) == 'array' ? list : []))
		if (is_mac(m) && (m in db) && !(m in out)) push(out, m);
	return slice(out, 0, 200);
}

function clean_name(n) {
	n = replace(trim(type(n) == 'string' ? n : ''), /[[:cntrl:]]/g, '');
	return length(n) ? substr(n, 0, 40) : null;
}

export function groups_list() {
	let devs = load(RUN + '/devices.json', {}).devices ?? [], by = {}, now = time();
	for (let d in devs) by[d.mac] = d;
	return map(load(GROUPS, []), g => {
		let members = filter(map(g.macs, m => by[m]), d => d != null);
		return { ...g, paused: !!g.paused || (g.pause_until ?? 0) > now,
			online: length(filter(members, d => d.online)),
			home: g.kind == 'person' ? length(filter(members, d => d.online && (d.category in [ 'phone', 'wearable' ]))) > 0 : null };
	});
};

export function groups_action(b) {
	let s = collect(connect());
	return locked(() => {
		let all = load(GROUPS, []), db = load(DEVICES, {});
		if (b.action == 'save') {
			let name = clean_name(b.name);
			if (!name) return 'Give it a name.';
			let g = { id: null, name, kind: b.kind == 'room' ? 'room' : 'person',
				icon: (b.icon in ICONS) || (b.icon in [ 'person.fill', 'figure.child', 'house.fill', 'sofa.fill', 'bed.double.fill', 'fork.knife' ]) ? b.icon : null,
				macs: clean_macs(b.macs, db) };
			let i = index(map(all, x => x.id), b.id);
			if (i >= 0) { g.id = all[i].id; g.paused = all[i].paused; g.pause_until = all[i].pause_until; all[i] = g; }
			else { if (length(all) >= 30) return 'That is the most groups you can have.'; g.id = new_id(); push(all, g); }
		} else if (b.action == 'delete') {
			all = filter(all, x => x.id != b.id);
			let scs = load(SCHEDULES, []);
			for (let sc in scs) sc.groups = filter(sc.groups ?? [], x => x != b.id);
			save(SCHEDULES, scs);
		} else if (b.action == 'pause') {
			let i = index(map(all, x => x.id), b.id);
			if (i < 0) return 'That group no longer exists.';
			let m = int(+(b.minutes ?? 0));
			if (m < 0 || m > 10080) return 'Choose between 1 minute and 7 days.';
			delete all[i].pause_until;
			all[i].paused = !!b.paused && m == 0;
			if (b.paused && m > 0) all[i].pause_until = time() + m * 60;
			add_alert('device', b.paused ? 'Group paused' : 'Group resumed', all[i].name + (m > 0 ? `, for ${m >= 60 ? int(m / 60) + ' h' : m + ' min'}` : ''), 'info');
		} else return 'unknown action';
		save(GROUPS, all);
		tick_unlocked(s);
		return null;
	});
};

export function schedules_list() {
	let lt = localtime();
	return map(load(SCHEDULES, []), sc => ({ ...sc, active: schedule_active(sc, lt) }));
};

export function schedules_action(b) {
	let s = collect(connect());
	return locked(() => {
		let all = load(SCHEDULES, []), db = load(DEVICES, {}), gids = map(load(GROUPS, []), g => g.id);
		if (b.action == 'save') {
			let name = clean_name(b.name);
			if (!name) return 'Give it a name.';
			if (minutes_of(b.from) == null || minutes_of(b.to) == null || b.from == b.to) return 'Choose a start and an end time that differ.';
			let days = sort(filter(type(b.days) == 'array' ? b.days : [], d => type(d) == 'int' && d >= 1 && d <= 7));
			if (!length(days)) return 'Choose at least one day.';
			let sc = { id: null, name, from: b.from, to: b.to, days, enabled: b.enabled !== false,
				macs: clean_macs(b.macs, db), groups: filter(type(b.groups) == 'array' ? b.groups : [], g => (g in gids)) };
			if (!length(sc.macs) && !length(sc.groups)) return 'Choose at least one device or group.';
			let i = index(map(all, x => x.id), b.id);
			if (i >= 0) { sc.id = all[i].id; all[i] = sc; }
			else { if (length(all) >= 30) return 'That is the most schedules you can have.'; sc.id = new_id(); push(all, sc); }
		} else if (b.action == 'delete') {
			all = filter(all, x => x.id != b.id);
		} else return 'unknown action';
		save(SCHEDULES, all);
		tick_unlocked(s);
		return null;
	});
};

export function set_setting(b) {
	let s = collect(connect());
	return locked(() => {
		let c = load(SETTINGS, {});
		if ('approve_new' in b) c.approve_new = !!b.approve_new;
		if ('watchdog' in b) c.watchdog = !!b.watchdog;
		if (type(b.push) == 'object') {
			let p = c.push ?? {};
			if ('enabled' in b.push) p.enabled = !!b.push.enabled;
			if ('relay' in b.push) {
				let r = replace(trim(b.push.relay ?? ''), /\/+$/, '');
				if (length(r) && !relay_ok(r)) return 'The relay address must start with https://. Plain http:// is accepted only for a relay on your own network.';
				p.relay = length(r) ? r : null;
			}
			if (type(b.push.kinds) == 'object') {
				p.kinds = p.kinds ?? {};
				for (let k in PUSH_KINDS) if (k in b.push.kinds) p.kinds[k] = !!b.push.kinds[k];
			}
			c.push = p;
		}
		if (type(b.night) == 'object') {
			let n = c.night ?? {};
			if ('enabled' in b.night) n.enabled = !!b.night.enabled;
			for (let k in [ 'from', 'to' ]) if (k in b.night) {
				if (minutes_of(b.night[k]) == null) return 'Times look like 23:00.';
				n[k] = b.night[k];
			}
			if (n.from == n.to && n.enabled) return 'Choose a start and an end time that differ.';
			c.night = n;
		}
		save(SETTINGS, c);
		tick_unlocked(s);
		return null;
	});
};

export function usage_history() {
	let names = {};
	for (let d in (load(RUN + '/devices.json', {}).devices ?? [])) names[d.mac] = d.name;
	return map(load(USAGE, []), h => ({ day: h.day, total: h.total, top: map(h.top, t => ({ ...t, name: names[t.mac] ?? t.mac })) }));
};

/* Re-apply what must survive a reboot (the lights; names and the pause list live in config files). */
export function boot() {
	mkdir(ETC); mkdir(RUN);
	if (!stat(BLOCKED_NFT)) writefile(BLOCKED_NFT, '');
	if (stat(ETC + '/leds-off')) set_leds(false);
};

// ---------- ad blocker link (AdGuard Home) ----------
// The app can link an AdGuard Home the user runs anywhere on the network. The router keeps the
// address and login (root-only file) and talks to AdGuard's own API on the app's behalf.

const ADBLOCK = ETC + '/adblock.json';

function is_domain(d) {
	return type(d) == 'string' && length(d) <= 253 && match(d, /^[A-Za-z0-9]([A-Za-z0-9_-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9_-]*[A-Za-z0-9])?)+$/s) != null;
}


function ag() {
	return load(ADBLOCK, null);
}

function list_of(v) {
	return type(v) == 'array' ? v : (v != null ? [ v ] : []);
}

/* An access point: the setup assistant gave the LAN an address from the main router, or a fixed one
   with this router's own DHCP server and WAN switched off. */
export function is_ap(c) {
	return c.get('network', 'lan', 'proto') == 'dhcp'
		|| (c.get('dhcp', 'lan', 'ignore') == '1' && c.get('network', 'wan', 'disabled') == '1');
};

/* What changed in the DHCP and DNS settings for AdGuard Home on the router (see /usr/libexec/miwrt-adguard) */
export const AG_DNS_STATE = ETC + '/adguard-dns.json';
/* The same for one elsewhere on the network that the setup assistant handed out as DNS server */
export const AG_HANDOUT = ETC + '/adguard-handout.json';

/* While AdGuard Home on the router answers DNS, dnsmasq sits on another port and no longer tells devices
   to ask the router. So every network that gets its addresses here says it itself: DHCP option 6 with
   0.0.0.0, which dnsmasq replaces with the router's own address on that network. A network that names a
   DNS server of its own keeps it. Returns true when something was added; the caller commits "dhcp". */
export function adguard_dhcp_sync(c) {
	let st = load(AG_DNS_STATE, null);
	if (type(st) != 'object') return false;
	let added = st.added ?? [], n = 0;
	c.foreach('dhcp', 'dhcp', s => {
		if (s.ignore == '1' || s.dhcpv4 == 'disabled') return;
		let opts = list_of(s.dhcp_option);
		if (length(filter(opts, o => match(o, /^(6|option:dns-server),/)))) return;
		push(opts, '6,0.0.0.0');
		c.set('dhcp', s['.name'], 'dhcp_option', opts);
		push(added, { net: s['.name'], option: '6,0.0.0.0' });
		n++;
	});
	if (n) {
		st.added = added;
		save(AG_DNS_STATE, st);
	}
	return n > 0;
};

/* Undoes what the setup assistant changed to hand out an AdGuard Home elsewhere on the network as the
   DNS server: without it, devices would keep asking a machine the router no longer knows about. */
function handout_undo() {
	let h = load(AG_HANDOUT, null);
	if (type(h) != 'object') return;
	let c = cursor(), dm = null;
	c.foreach('dhcp', 'dnsmasq', s => { dm = s['.name']; return false; });
	for (let a in (h.added ?? [])) {
		let opts = filter(list_of(c.get('dhcp', a.net, 'dhcp_option')), o => o != a.option);
		if (length(opts)) c.set('dhcp', a.net, 'dhcp_option', opts);
		else c.delete('dhcp', a.net, 'dhcp_option');
	}
	// the router's own forwarding, only if it still is what the assistant set
	if (dm && h.server && sprintf('%J', list_of(c.get('dhcp', dm, 'server'))) == sprintf('%J', [ h.server ])) {
		if (length(h.old_server ?? [])) c.set('dhcp', dm, 'server', h.old_server);
		else c.delete('dhcp', dm, 'server');
		if (h.old_noresolv != null) c.set('dhcp', dm, 'noresolv', h.old_noresolv);
		else c.delete('dhcp', dm, 'noresolv');
	}
	c.commit('dhcp');
	unlink(AG_HANDOUT);
	writefile(RUN + '/dnsmasq-reload', '');   // the next pass restarts dnsmasq
}

// ---------- AdGuard Home on the router itself (/usr/libexec/miwrt-adguard does the work) ----------

const AG_TOOL = '/usr/libexec/miwrt-adguard';

export const ADGUARD_NEED_KB = 32 * 1024;

/* Can AdGuard Home be installed here? null when it can, else why not: 'unsupported' (this model does
   not have the installer), 'mode' (access point), 'memory' (below 400 MB), 'storage' (below 32 MB free). */
export function ag_install_blocker() {
	if (!access(AG_TOOL)) return 'unsupported';
	if (is_ap(cursor())) return 'mode';
	let mem = connect().call('system', 'info')?.memory?.total ?? 0;
	if (mem < 400 * 1048576) return 'memory';
	let out = run('df -k /overlay 2>/dev/null');
	let m = match(out, /\n\S+\s+[0-9]+\s+[0-9]+\s+([0-9]+)\s/);
	if (!access('/usr/bin/AdGuardHome') && (!m || +m[1] < ADGUARD_NEED_KB)) return 'storage';
	return null;
};

/* The last install or removal, with its age by the router's clock (a phone's clock may differ). One
   that has reported nothing for 15 minutes has died: it is shown as failed and a new one may start. */
function ag_job() {
	let j = load(RUN + '/adguard-job.json', null);
	if (type(j) != 'object') return null;
	j.age = max(0, time() - (j.time ?? 0));
	if (j.state == 'running' && j.age >= 900) {
		j.state = 'failed';
		j.error = (j.step == 'remove') ? 'The router stopped before AdGuard Home was removed. Try again.'
			: 'The router stopped before AdGuard Home was set up. Try again.';
	}
	return j;
}

function ag_job_running() {
	return ag_job()?.state == 'running';
}

/* Installs AdGuard Home on the router and links it. Runs in the background; GET /v1/protection shows
   the progress under "install". The password is the one for AdGuard Home's own web page (user admin). */
export function protection_install(b) {
	if (ag()) return 'An ad blocker is already linked. Unlink it first.';
	let why = ag_install_blocker();
	if (why == 'unsupported') return 'AdGuard Home cannot be installed on this router.';
	if (why == 'mode') return 'This router is an access point. AdGuard Home on the router needs the router mode.';
	if (why == 'memory') return 'This router does not have enough memory for AdGuard Home.';
	if (why == 'storage') return 'There is not enough room for AdGuard Home. Join the spare slot under System, Slots, or keep the settings on a USB disk, then try again.';
	let pw = b?.password;
	// AdGuard Home stores the password with bcrypt, which takes 72 bytes at most
	if (type(pw) != 'string' || length(pw) < 8 || length(pw) > 72 || match(pw, /[[:cntrl:]]/)) return 'Choose a password of 8 to 72 characters for AdGuard Home.';
	// two requests at the same moment start one install
	return locked(() => {
		let j = ag_job();
		if (j?.state == 'running') return (j.step == 'remove') ? 'AdGuard Home is still being removed. Try again in a minute.' : null;
		mkdir(RUN);
		let f = RUN + '/adguard-pass';
		writefile(f, '');
		system([ 'chmod', '600', f ]);
		writefile(f, pw);
		save(RUN + '/adguard-job.json', { state: 'running', step: 'internet', time: time() });
		system(`(${AG_TOOL} install ${f}) >/dev/null 2>&1 </dev/null &`);
		return null;
	});
};

/* Stops and removes AdGuard Home from the router; the router answers DNS itself again. */
export function protection_remove() {
	return locked(() => {
		if (ag_job_running()) return 'AdGuard Home is still being set up. Try again in a minute.';
		if (ag()?.where != 'router' && !access('/usr/bin/AdGuardHome')) return 'AdGuard Home is not installed on this router.';
		save(RUN + '/adguard-job.json', { state: 'running', step: 'remove', time: time() });
		system(`(${AG_TOOL} remove) >/dev/null 2>&1 </dev/null &`);
		unlink(RUN + '/protection.json');
		return null;
	});
};

/* Is AdGuard Home answering at cfg.url with that login? { version, protection_enabled } or { error }. */
export function ag_status(cfg) {
	let r = ag_call(cfg, '/control/status');
	if (r.code != 200) return { error: r.error };
	if (!r.data || !('protection_enabled' in r.data)) return { error: 'Something answers at that address, but it is not AdGuard Home.' };
	return { version: r.data.version, protection_enabled: !!r.data.protection_enabled };
};

export function protection_connect(b) {
	let url = replace(trim(b.url ?? ''), /\/+$/, '');
	if (!match(url, /^https?:\/\//)) url = 'http://' + url;
	if (!match(url, /^https?:\/\/[A-Za-z0-9.-]+(:[0-9]{1,5})?$/s)) return 'That address does not look right. Use something like 192.168.1.2 or 192.168.1.2:3000.';
	if (type(b.username) != 'string' || !length(b.username) || type(b.password) != 'string') return 'Enter the ad blocker\'s user name and password.';
	if (match(b.username, /[:\n\r]/) || match(b.password, /[\n\r]/)) return 'The user name or password contains characters that cannot be used.';
	let cfg = { provider: 'adguard', where: 'network', url, username: b.username, password: b.password };
	let r = ag_call(cfg, '/control/status');
	if (r.code != 200) return r.error;
	if (!r.data || !('protection_enabled' in r.data)) return 'Something answers at that address, but it is not AdGuard Home.';
	if (ag()?.where == 'router') return 'AdGuard Home runs on this router. Remove it first.';
	if (ag_job_running()) return 'AdGuard Home is being set up on this router. Try again in a minute.';
	save_private(ADBLOCK, cfg);
	unlink(RUN + '/protection.json');
	add_alert('dns', 'Ad blocker linked', `AdGuard Home ${r.data.version ?? ''} at ${replace(url, /^https?:\/\//, '')}.`, 'info');
	return null;
};

export function protection_disconnect() {
	if (ag()?.where == 'router') return protection_remove();
	unlink(ADBLOCK);
	unlink(RUN + '/protection.json');
	handout_undo();
	return null;
};

function flat(rows, n) {
	let out = [];
	for (let row in slice(rows ?? [], 0, n))
		for (let k, v in row) push(out, { name: k, count: v });
	return out;
}

export function names_by_ip() {
	let by = {};
	for (let mac, d in load(DEVICES, {}))
		if (d.ip) by[d.ip] = d.custom_name ?? d.name ?? d.vendor ?? d.ip;
	return by;
};

function protection_changed() {
	unlink(RUN + '/protection.json');
}

function protection_fresh() {
	let cfg = ag();
	if (!cfg) {
		let why = ag_install_blocker();
		return { configured: false, can_install: why == null, install_blocker: why, install: ag_job() };
	}
	let st = ag_call(cfg, '/control/status');
	let base = { configured: true, provider: 'AdGuard Home', where: cfg.where ?? 'network', install: ag_job(),
		address: cfg.where == 'router' ? 'This router' : replace(cfg.url, /^https?:\/\//, '') };
	if (st.code != 200 || !st.data) return { ...base, error: st.error ?? 'The ad blocker gave an answer the router did not understand.' };
	let stats = ag_call(cfg, '/control/stats').data ?? {};
	let total = stats.num_dns_queries ?? 0, blocked = stats.num_blocked_filtering ?? 0, by = names_by_ip();
	return { ...base, enabled: !!st.data.protection_enabled, paused_ms: st.data.protection_disabled_duration ?? 0, version: st.data.version,
		queries: total, blocked, blocked_pct: total ? int(100 * blocked / total) : 0,
		avg_ms: int((stats.avg_processing_time ?? 0) * 10000) / 10.0,
		top_blocked: flat(stats.top_blocked_domains, 10),
		top_clients: map(flat(stats.top_clients, 10), c => ({ name: by[c.name] ?? c.name, ip: c.name, count: c.count })) };
}

/* The overview is asked for by every open app every few seconds; the ad blocker is only asked every 15 s. */
export function protection() {
	let st = stat(RUN + '/protection.json'), job = ag_job();
	// while an install or removal runs, and after it ended until an answer newer than its end is kept,
	// every answer is fresh, so the app sees each step and the outcome at once
	let busy = job && (job.state == 'running' || (job.time ?? 0) >= (st?.mtime ?? 0));
	if (st && time() - st.mtime < 15 && !busy) {
		let kept = load(RUN + '/protection.json', { configured: false });
		kept.install = job;
		return kept;
	}
	let out = protection_fresh();
	save(RUN + '/protection.json', out);
	return out;
};

export function protection_pause(minutes) {
	let m = int(+minutes);
	if (m < 0 || m > 1440) return 'Choose between 1 minute and 24 hours.';
	let r = ag_call(ag(), '/control/protection', { enabled: m == 0, duration: m * 60000 });
	if (r.code != 200) return r.error;
	protection_changed();
	if (m > 0) add_alert('dns', 'Ad blocking paused', `Off for ${m} minutes, then back on by itself.`, 'info');
	return null;
};

function ag_filtering() {
	return ag_call(ag(), '/control/filtering/status');
}

export function protection_lists() {
	let r = ag_filtering();
	if (r.code != 200 || !r.data) return { error: r.error ?? 'No answer from the ad blocker.' };
	return {
		enabled: !!r.data.enabled,
		lists: map(r.data.filters ?? [], f => ({ id: f.id, name: f.name, url: f.url, enabled: !!f.enabled, rules: f.rules_count ?? 0, updated: f.last_updated })),
		rules: filter(r.data.user_rules ?? [], x => length(trim(x)) > 0)
	};
};

export function protection_list_action(b) {
	let cfg = ag(), r;
	if (b.action == 'refresh') {
		r = ag_call(cfg, '/control/filtering/refresh', { whitelist: false });
	} else {
		if (type(b.url) != 'string' || length(b.url) > 508 || !match(b.url, /^https?:\/\/[^[:space:]'"<>]{4,}$/s)) return 'A list needs a web address that starts with http:// or https://.';
		if (b.action == 'add')
			r = ag_call(cfg, '/control/filtering/add_url', { name: substr(trim(b.name ?? '') || 'Custom list', 0, 80), url: b.url, whitelist: false });
		else if (b.action == 'remove')
			r = ag_call(cfg, '/control/filtering/remove_url', { url: b.url, whitelist: false });
		else if (b.action == 'toggle')
			r = ag_call(cfg, '/control/filtering/set_url', { url: b.url, whitelist: false, data: { name: substr(b.name ?? '', 0, 80), url: b.url, enabled: !!b.enabled } });
		else return 'unknown action';
	}
	if (r.code != 200) return (r.code == 400) ? 'The ad blocker refused that list. Check the address, or it may already be added.' : r.error;
	return null;
};

/* allow or block one domain, or remove one of the user's own rules */
export function protection_rule_action(b) {
	let cur = ag_filtering();
	if (cur.code != 200 || !cur.data) return cur.error ?? 'No answer from the ad blocker.';
	let rules = filter(cur.data.user_rules ?? [], x => type(x) == 'string');
	if (b.action == 'remove') {
		if (type(b.rule) != 'string' || !(b.rule in rules)) return 'That rule is no longer there.';
		rules = filter(rules, x => x != b.rule);
	} else if (b.action == 'allow' || b.action == 'block') {
		let d = lc(trim(b.domain ?? ''));
		if (!is_domain(d)) return 'Enter a domain like example.com.';
		// drop any earlier rule of ours for the same domain, then add the new one
		let ours = [ `||${d}^`, `@@||${d}^`, `||${d}^$important`, `@@||${d}^$important` ];
		rules = filter(rules, x => !(x in ours));
		while (length(rules) && !length(trim(rules[length(rules) - 1]))) pop(rules);
		push(rules, b.action == 'allow' ? `@@||${d}^$important` : `||${d}^$important`);
	} else return 'unknown action';
	let r = ag_call(ag(), '/control/filtering/set_rules', { rules });
	return r.code == 200 ? null : r.error;
};

export function protection_log(which, search) {
	let q = '/control/querylog?limit=150&response_status=' + (which == 'blocked' ? 'filtered' : 'all');
	if (search != null && length(search)) {
		if (!match(search, /^[A-Za-z0-9._-]{1,100}$/s)) return { error: 'Search for part of a domain, letters, digits and dots only.' };
		q += '&search=' + search;
	}
	let r = ag_call(ag(), q);
	if (r.code != 200 || !r.data) return { error: r.error ?? 'No answer from the ad blocker.' };
	let lists = { '0': 'Your own rules' };
	for (let f in (ag_filtering().data?.filters ?? [])) lists['' + f.id] = f.name;
	let by = names_by_ip(), out = [];
	for (let e in (r.data.data ?? [])) {
		let reason = e.reason ?? '', rule = (e.rules ?? [])[0];
		push(out, { time: e.time, domain: e.question?.name, type: e.question?.type, client: by[e.client] ?? e.client, ip: e.client,
			blocked: substr(reason, 0, 8) == 'Filtered', allowed_by_rule: reason == 'NotFilteredWhiteList',
			rule: rule?.text, list: rule ? (lists['' + rule.filter_list_id] ?? 'A blocklist') : null });
	}
	return { entries: out };
};

export function protection_check(domain) {
	let d = lc(trim(domain ?? ''));
	if (!is_domain(d)) return { error: 'Enter a domain like example.com.' };
	let r = ag_call(ag(), '/control/filtering/check_host?name=' + d);
	if (r.code != 200 || !r.data) return { error: r.error ?? 'No answer from the ad blocker.' };
	let lists = { '0': 'Your own rules' };
	for (let f in (ag_filtering().data?.filters ?? [])) lists['' + f.id] = f.name;
	let reason = r.data.reason ?? '';
	return { domain: d, blocked: substr(reason, 0, 8) == 'Filtered', allowed_by_rule: reason == 'NotFilteredWhiteList',
		rules: map(r.data.rules ?? [], x => ({ text: x.text, list: lists['' + x.filter_list_id] ?? 'A blocklist' })) };
};

// ---------- access keys ----------

function random_token() {
	let f = open('/dev/urandom', 'r'), raw = f.read(32);
	f.close();
	return hexenc(raw);
}

/* A mark of the administrator password a phone was paired under. Another password is another mark, and the
   phone's key is no longer good. Not the bare hash of the entry: that is what pairing is proved with.
   Null when the entry cannot be read, which then changes nothing. */
function mark_of(entry) {
	return digest.sha256(`miwrt-phone|${entry}`);
}

function password_mark() {
	for (let line in split(readfile('/etc/shadow') ?? '', '\n')) {
		let f = split(line, ':');
		if (f[0] == 'root' && length(f) > 1) return mark_of(f[1]);
	}
	return null;
}

export function token_ok(tok) {
	if (type(tok) != 'string' || !match(tok, /^[0-9a-f]{64}$/s)) return false;
	let v = load(TOKENS, {})[digest.sha256(tok)];
	if (!v) return false;
	let mark = v.pw ? password_mark() : null;
	return !mark || mark == v.pw;
};

/* On every pass: phones paired under an earlier administrator password are taken off the list. A key
   from before there were marks gets the present one, so an update unpairs nobody. */
export function password_tick() {
	locked(() => {
		let mark = password_mark(), all = load(TOKENS, {}), names = [], changed = false;
		if (!mark || type(all) != 'object') return;
		for (let h in keys(all)) {
			if (all[h].pw == mark) continue;
			changed = true;
			if (!all[h].pw) all[h].pw = mark;
			else { push(names, all[h].name); delete all[h]; }
		}
		if (!changed) return;
		// no room to write: the keys are refused all the same, and a later pass clears the list and tells
		if (save_private(TOKENS, all) && length(names)) add_alert('router', 'Phones were unpaired', `The administrator password was set again, so these have to pair again: ${join(', ', names)}.`, 'warning');
	});
};

/* mark: of the password the pairing was proved with, else of the present one. */
export function mint_token(name, ip, mark) {
	let tok = random_token();
	locked(() => {
		let all = load(TOKENS, {});
		all[digest.sha256(tok)] = { name: replace(substr(name ?? 'iPhone', 0, 40), /[^ -~]/gs, '?'), created: time(), ip, pw: mark ?? password_mark() };
		save_private(TOKENS, all);
	});
	return tok;
};

/* Paired phones, identified by the first 12 characters of the key's hash (the keys themselves are never stored). */
export function phones(current) {
	let out = [], cur = current ? digest.sha256(current) : null;
	for (let h, v in load(TOKENS, {}))
		push(out, { id: substr(h, 0, 12), name: v.name, created: v.created, ip: v.ip, current: h == cur, notifications: !!v.apns?.token });
	return sort(out, (a, b) => b.created - a.created);
};

/* Remember where Apple delivers notifications for the phone that holds this access key. */
export function push_register(tok, b) {
	if (type(b.token) != 'string' || !match(b.token, /^[0-9a-f]{64,200}$/s)) return 'That is not a notification address.';
	return locked(() => {
		let all = load(TOKENS, {}), h = digest.sha256(tok);
		if (!(h in all)) return 'unknown phone';
		all[h].apns = { token: b.token, env: b.env == 'production' ? 'production' : 'sandbox' };
		// the phone's own key: alert text is encrypted with it, so only that phone can read it
		if (type(b.key) == 'string' && match(b.key, /^[0-9a-f]{128}$/s)) all[h].apns.key = b.key;
		// a random value the phone made: the relay accepts notifications for this phone only with it
		if (type(b.sender) == 'string' && match(b.sender, /^[0-9a-f]{64}$/s)) all[h].apns.sender = b.sender;
		save_private(TOKENS, all);
		return null;
	});
};

export function push_this_phone(tok) {
	let v = load(TOKENS, {})[digest.sha256(tok)];
	return { registered: !!v?.apns?.token, encrypted: !!v?.apns?.key };
};

export function push_targets() {
	let out = [];
	for (let h, v in load(TOKENS, {})) if (v.apns?.token) push(out, v.apns);
	return out;
};

export function push_forget(gone) {
	locked(() => {
		let all = load(TOKENS, {}), changed = false;
		for (let h, v in all) if (v.apns?.token && (v.apns.token in gone)) { delete v.apns; changed = true; }
		if (changed) save_private(TOKENS, all);
	});
};

export function history() {
	return load(HISTORY, []);
};

export function revoke_phone(id) {
	if (type(id) != 'string' || !match(id, /^[0-9a-f]{12}$/s)) return 'unknown phone';
	return locked(() => {
		let all = load(TOKENS, {}), hit = filter(keys(all), h => substr(h, 0, 12) == id);
		if (!length(hit)) return 'unknown phone';
		add_alert('router', 'A phone was unpaired', all[hit[0]].name, 'info');
		delete all[hit[0]];
		save_private(TOKENS, all);
		return null;
	});
};

/* Pairing proves you know the router's administrator password, the same one LuCI asks for. */

/* Who is asking, for the limits below. A device on the home network is known by its hardware address: it
   has as many IPv6 addresses as it likes, and all of them lead to the same entry in the router's table
   of neighbours. A caller that is not a direct neighbour (it comes through a tunnel, say) is known by
   its address, an IPv6 one cut down to its network. */
function caller_key(ip) {
	let a = replace(replace(lc(ip ?? ''), /%.*$/s, ''), /^::ffff:([0-9.]+)$/s, '$1');
	if (!match(a, /^[0-9]{1,3}(\.[0-9]{1,3}){3}$/s) && !match(a, /^[0-9a-f]*:[0-9a-f:]*:[0-9a-f.]*$/s)) return 'unknown';
	if (length(a) > 45) return 'unknown';
	let m = match(run(`ip neigh show ${a} 2>/dev/null`), /(^|\n)[0-9a-f.:]+ dev \S+ lladdr ([0-9a-f]{2}(:[0-9a-f]{2}){5}) /);
	if (m) return m[2];
	if (index(a, ':') < 0) return a;
	let part = split(a, '::'), head = length(part[0]) ? split(part[0], ':') : [], tail = length(part[1] ?? '') ? split(part[1], ':') : [];
	if (length(part) > 1) while (length(head) + length(tail) < 8) push(head, '0');
	return join(':', map(slice(head, 0, 4), x => replace(x, /^0+([0-9a-f])/, '$1'))) + '::/64';
}

/* A hardware address can be changed as easily as an IPv6 address, so some callers count for more than
   others: a phone that is paired already, and a device the router has had on its list for a day. Those
   cannot be made up on the spot. */
function caller_known(who) {
	if (substr(who, 0, 6) == 'phone:') return true;
	let d = is_mac(who) ? load(DEVICES, {})[who] : null;
	return d?.first_seen != null && time() - d.first_seen > 86400;
}

/* Wrong passwords of the last 10 minutes are counted per caller (5 and that caller waits) and overall.
   From 40 overall, only known callers are still heard, each for 2 wrong tries: something that keeps
   guessing under ever new addresses stops there, and it does not lock out the household's own devices.
   What can be guessed in 10 minutes is so held to 40 plus 2 per device on the router's list, which has
   room for 600: somebody inside who puts made-up addresses on it a day ahead gets that many more. It
   is no bound on guessing the password as such, the login page of LuCI asks for the same one. Callers
   hold the lock, so requests sent side by side cannot each slip under a limit. */
const FAILS_EACH = 5, FAILS_ALL = 40, FAILS_KNOWN = 2;

function fails_now(ip, phone) {
	let rec = load(RUN + '/pairfail.json', {}), now = time();
	if (type(rec) != 'object') rec = {};
	let all = filter(type(rec.all) == 'array' ? rec.all : [], t => now - t < 600), per = {};
	for (let k, v in (type(rec.who) == 'object' ? rec.who : {})) {
		let f = filter(type(v) == 'array' ? v : [], t => now - t < 600);
		if (length(f)) per[k] = f;
	}
	let who = phone ? 'phone:' + substr(digest.sha256(phone), 0, 12) : caller_key(ip), mine = length(per[who] ?? []);
	let blocked = mine >= FAILS_EACH || (length(all) >= FAILS_ALL && (mine >= FAILS_KNOWN || !caller_known(who)));
	return { all, per, who, now, blocked };
}

function fails_add(f) {
	let mine = f.per[f.who] ?? [];
	push(mine, f.now);
	f.per[f.who] = mine;
	push(f.all, f.now);
	save(RUN + '/pairfail.json', { all: f.all, who: f.per });
	// told once when the overall limit is reached, and again only if it still goes on an hour later
	if (length(f.all) == FAILS_ALL)
		add_alert('router', 'Many wrong passwords for the router', `${FAILS_ALL} wrong administrator passwords in ten minutes${substr(f.who, 0, 6) == 'phone:' ? '' : `, the last one from ${f.who}`}. If that was not you, something on your network is guessing. Until it stops, only devices the router has known for a day can pair.`, 'warning', 'password-guessing', 3600);
}

const TOO_MANY = { code: 429, error: 'Too many wrong passwords. Try again in 10 minutes.' };
const WRONG = { code: 403, error: 'That is not the router\'s administrator password.' };

/* Is this the router's administrator password? Returns null when it is, else { code, error }. With the
   access key of the phone that asks, the tries are counted for that phone, wherever it is. */
export function check_password(password, ip, phone) {
	if (locked(() => fails_now(ip, phone).blocked)) return TOO_MANY;
	// the login asks rpcd: outside the lock (see locked())
	let conn = connect();
	let ses = (type(password) == 'string' && length(password)) ? conn.call('session', 'login', { username: 'root', password, timeout: 5 }) : null;
	if (!ses?.ubus_rpc_session) {
		return locked(() => {
			let f = fails_now(ip, phone);
			fails_add(f);
			return f.blocked ? TOO_MANY : WRONG;
		});
	}
	conn.call('session', 'destroy', { ubus_rpc_session: ses.ubus_rpc_session });
	return null;
};

// ---------- pairing without sending the password ----------
//
// The router keeps the administrator password as a salted hash. The app is told the salt, works out the same
// hash from what the user typed, and both sides prove to each other that they hold it, with a keyed checksum
// over two fresh random values and the fingerprint of the certificate the app is talking to. Someone sitting
// between phone and router with a certificate of their own gets a checksum made for the wrong certificate:
// the router refuses it, and the password was never on the wire to be read.

const PAIRING = RUN + '/pairing.json';

function hmac_sha256(key_hex, msg) {
	let pad = (x) => {
		let out = '';
		for (let i = 0; i < 64; i++) out += sprintf('%02x', (i < 32 ? hex(substr(key_hex, i * 2, 2)) : 0) ^ x);
		return hexdec(out);
	};
	return digest.sha256(pad(0x5c) + hexdec(digest.sha256(pad(0x36) + msg)));
}

/* The stored hash of the administrator password, or null when there is none of a kind the app can compute. */
function admin_hash() {
	for (let line in split(readfile('/etc/shadow') ?? '', '\n')) {
		let f = split(line, ':');
		if (f[0] == 'root') return match(f[1] ?? '', /^\$(1|5|6)\$([A-Za-z0-9.\/=]+\$){1,2}[A-Za-z0-9.\/]{20,90}$/s) ? f[1] : null;
	}
	return null;
}

/* SHA-256 of the certificate the app sees when it talks to this router, in hex. */
function own_fingerprint() {
	let cert = cursor().get('uhttpd', 'main', 'cert') ?? '/etc/uhttpd.crt';
	if (!match(cert, /^\/[A-Za-z0-9._\/-]+$/s)) return null;
	let out = trim(run(`(openssl x509 -in ${cert} -outform DER 2>/dev/null || openssl x509 -inform DER -in ${cert} -outform DER 2>/dev/null) | sha256sum | cut -c1-64`));
	return match(out, /^[0-9a-f]{64}$/s) && out != 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855' ? out : null;
}

/* A started pairing waits two minutes for its second step. Each caller holds at most 3 and all together
   20; a new one beyond that takes the place of an old one (the caller's own oldest, else the oldest of
   whoever holds most), so nobody can fill the list and keep the others out. */
const PAIRINGS_EACH = 3, PAIRINGS_ALL = 20;

export function pair_start(ip) {
	return locked(() => {
		let f = fails_now(ip);
		if (f.blocked) return TOO_MANY;
		let h = admin_hash();
		if (!h) return { code: 409, error: 'This router has no administrator password that the app can check. Set one on the router\'s web page (System, Administration), then pair.' };
		let all = load(PAIRING, {}), now = time(), held = {};
		if (type(all) != 'object') all = {};
		for (let k in keys(all)) if (type(all[k]) != 'object' || (all[k].exp ?? 0) < now) delete all[k];
		let oldest_of = (who) => {
			let hit = null;
			for (let k, v in all) if ((who == null || (v.who ?? 'unknown') == who) && (hit == null || v.exp < all[hit].exp)) hit = k;
			return hit;
		};
		for (let k, v in all) held[v.who ?? 'unknown'] = (held[v.who ?? 'unknown'] ?? 0) + 1;
		if ((held[f.who] ?? 0) >= PAIRINGS_EACH) delete all[oldest_of(f.who)];
		else if (length(all) >= PAIRINGS_ALL) {
			let most = null;
			for (let who, n in held) if (most == null || n > held[most]) most = who;
			delete all[oldest_of(held[most] > 1 ? most : null)];
		}
		let sid = hexenc(random_bytes(12)), nonce = hexenc(random_bytes(32));
		all[sid] = { nonce, exp: now + 120, who: f.who };
		save_private(PAIRING, all);
		return { code: 200, sid, nonce, spec: substr(h, 0, rindex(h, '$') + 1) };
	});
};

export function pair_finish(b, ip) {
	return locked(() => {
		let f = fails_now(ip);
		if (f.blocked) return TOO_MANY;
		if (type(b?.sid) != 'string' || !match(b.sid, /^[0-9a-f]{24}$/s) || type(b.nonce) != 'string' || !match(b.nonce, /^[0-9a-f]{64}$/s)
			|| type(b.proof) != 'string' || !match(b.proof, /^[0-9a-f]{64}$/s)) return { code: 400, error: 'bad request' };
		let all = load(PAIRING, {}), s = type(all) == 'object' ? all[b.sid] : null;
		if (s) { delete all[b.sid]; save_private(PAIRING, all); }   // one try per start
		if (!s || (s.exp ?? 0) < f.now) return { code: 410, error: 'Pairing took too long. Try again.' };
		let h = admin_hash(), fp = own_fingerprint();
		if (!h || !fp) return { code: 500, error: 'The router could not check the pairing.' };
		let key = digest.sha256(h);
		if (hmac_sha256(key, `miwrt-pair-c|${s.nonce}|${b.nonce}|${fp}`) != b.proof) {
			fails_add(f);
			return WRONG;
		}
		add_alert('router', 'A phone was paired', `${substr(b.name ?? 'iPhone', 0, 40)} from ${ip}.`, 'warning');
		return { code: 200, token: mint_token(b.name, ip, mark_of(h)), proof: hmac_sha256(key, `miwrt-pair-r|${b.nonce}|${s.nonce}|${fp}`) };
	});
};
