// MiWRT hub, remote power: put a laptop to sleep or restart it over SSH, with a key that can do nothing else.
//
// The router holds one key. Each laptop accepts that key only from the router's address and only for a fixed
// script (status, sleep, restart). A laptop is added by running one setup command on it; the command carries a
// one-time code, and the script it downloads is checked against a checksum the app shows.
'use strict';

import { readfile, writefile, stat, unlink, mkdir, chmod, access } from 'fs';
import * as digest from 'digest';
import * as hub from 'miwrt.hub';

const DIR = '/etc/miwrt/power';
const KEY = DIR + '/id_ed25519';
const HOSTS = DIR + '/hosts.json';
const CODES = '/tmp/miwrt/power-codes.json';
const CODE_LIFE = 1800;
const RUNDIR = '/tmp/miwrt';
const ACTIONS = { status: true, sleep: true, restart: true, hibernate: true, shutdown: true, wake: true };
const PLUG_VERSIONS = [ '3.5', '3.4', '3.3' ];

function public_key() {
	if (!access(KEY, 'r')) {
		mkdir(DIR, 0700);
		system(`dropbearkey -t ed25519 -f ${KEY} >/dev/null 2>&1`);
		chmod(KEY, 0600);
	}
	let m = match(hub.run(`dropbearkey -y -f ${KEY} 2>/dev/null`), /(ssh-ed25519 [A-Za-z0-9+\/=]+)/);
	return m ? m[1] : null;
}

function device(mac) {
	for (let d in (hub.cached('devices')?.devices ?? [])) if (d.mac == mac) return d;
	return null;
}

/* The router's own address on the same network as the device: what the laptop will see the login come from. */
function router_address(ip) {
	let want = match(ip ?? '', /^([0-9]+\.[0-9]+\.[0-9]+)\.[0-9]+$/s);
	if (!want) return null;
	for (let line in split(hub.run('ip -4 -o addr show 2>/dev/null'), '\n')) {
		let m = match(line, /inet ([0-9]+\.[0-9]+\.[0-9]+)\.([0-9]+)\//);
		if (m && m[1] == want[1]) return `${m[1]}.${m[2]}`;
	}
	return null;
}

const USER_RE = /^[A-Za-z0-9_][A-Za-z0-9._-]{0,31}$/s;

function key_line(from, command, pub) {
	return `from="${from}",command="${command}",no-pty,no-port-forwarding,no-agent-forwarding,no-X11-forwarding ${pub} miwrt-router`;
}

function mac_script(from, pub, code) {
	return `#!/bin/sh
# MiWRT remote power for this Mac.
# Lets your MiWRT router (${from}) put this Mac to sleep or restart it, and nothing else:
#  - Remote Login (SSH) is switched on. If it was off before, it accepts keys only, no passwords.
#  - The requests it accepts: status, sleep, wake (lights the screen), restart, shut down.
#  - The router's key is accepted only from ${from} and can only run /usr/local/bin/miwrt-power.
#  - One sudo rule lets your account run "shutdown -r now" and "shutdown -h now" without a password.
#  - On the charger, the Mac is told to wake for network access and not to drop into the deep
#    power-off sleep it cannot be woken from. Nothing changes on battery.
# To undo: delete the miwrt-router line from ~/.ssh/authorized_keys, and remove
# /usr/local/bin/miwrt-power, /etc/sudoers.d/miwrt-power and /etc/ssh/sshd_config.d/000-miwrt.conf.
set -e
[ "$(id -u)" = 0 ] || { echo "Run this with sudo."; exit 1; }
U="\${SUDO_USER:-$(stat -f %Su /dev/console)}"
[ -n "$U" ] && [ "$U" != root ] || { echo "Could not tell which account to set up. Run it with sudo from your own account."; exit 1; }
H=$(dscl . -read "/Users/$U" NFSHomeDirectory | awk '{print $2}')

mkdir -p /usr/local/bin
cat > /usr/local/bin/miwrt-power <<'EOS'
#!/bin/sh
# Run by the MiWRT router's key. Only these requests are accepted.
case "$SSH_ORIGINAL_COMMAND" in
	status) echo "ok macOS $(sw_vers -productVersion)" ;;
	sleep) echo ok; nohup sh -c 'sleep 1; pmset sleepnow' >/dev/null 2>&1 & ;;
	wake) echo ok; nohup caffeinate -u -t 10 >/dev/null 2>&1 & ;;
	restart) echo ok; nohup sh -c 'sleep 1; sudo -n /sbin/shutdown -r now' >/dev/null 2>&1 & ;;
	shutdown) echo ok; nohup sh -c 'sleep 1; sudo -n /sbin/shutdown -h now' >/dev/null 2>&1 & ;;
	*) echo "not allowed"; exit 1 ;;
esac
EOS
chown root:wheel /usr/local/bin/miwrt-power
chmod 755 /usr/local/bin/miwrt-power

echo "$U ALL=(root) NOPASSWD: /sbin/shutdown -r now, /sbin/shutdown -h now" > /etc/sudoers.d/miwrt-power
chmod 440 /etc/sudoers.d/miwrt-power
visudo -cf /etc/sudoers.d/miwrt-power >/dev/null || { rm -f /etc/sudoers.d/miwrt-power; echo "Could not add the restart rule."; exit 1; }

mkdir -p "$H/.ssh"
touch "$H/.ssh/authorized_keys"
grep -v ' miwrt-router$' "$H/.ssh/authorized_keys" > "$H/.ssh/authorized_keys.miwrt" || true
cat >> "$H/.ssh/authorized_keys.miwrt" <<'EOS'
${key_line(from, '/usr/local/bin/miwrt-power', pub)}
EOS
mv "$H/.ssh/authorized_keys.miwrt" "$H/.ssh/authorized_keys"
chown -R "$U" "$H/.ssh"
chmod 700 "$H/.ssh"
chmod 600 "$H/.ssh/authorized_keys"

# Was Remote Login already on? Then it is yours and stays exactly as it is. If this setup is what
# switches it on, it is switched on for keys only: nobody can try passwords against this Mac on another
# network. To allow passwords later, delete /etc/ssh/sshd_config.d/000-miwrt.conf.
if ! nc -z 127.0.0.1 22 >/dev/null 2>&1 && [ -d /etc/ssh/sshd_config.d ] && [ ! -e /etc/ssh/sshd_config.d/000-miwrt.conf ]; then
	printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\n' > /etc/ssh/sshd_config.d/000-miwrt.conf
	chmod 644 /etc/ssh/sshd_config.d/000-miwrt.conf
	echo "Remote Login was off. It is now on for the router's key only; password logins stay off."
fi
# Remote Login on (the second form works where the first needs Full Disk Access)
systemsetup -setremotelogin on >/dev/null 2>&1 || true
launchctl enable system/com.openssh.sshd >/dev/null 2>&1 || true
launchctl bootstrap system /System/Library/LaunchDaemons/ssh.plist >/dev/null 2>&1 || true
# On the charger: wake for network access, keep the network alive while asleep, and never fall into the
# deep power-off sleep that a wake-up signal cannot reach. A closed lid still sleeps the Mac (macOS does
# that by design); the router wakes it when you ask for something. Settings a model lacks are skipped.
for kv in "womp 1" "tcpkeepalive 1" "powernap 1" "autopoweroff 0" "standby 0"; do
	pmset -c $kv >/dev/null 2>&1 || true
done

sleep 2
if ! nc -z 127.0.0.1 22 >/dev/null 2>&1; then
	echo "Remote Login did not start. Switch it on in System Settings, General, Sharing, Remote Login, then run this again."
	exit 1
fi
ANSWER=$(curl -sSk -m 30 -H 'Content-Type: application/json' -d "{\\"code\\":\\"${code}\\",\\"user\\":\\"$U\\"}" https://${from}/cgi-bin/miwrt/power/register 2>&1) || true
case "$ANSWER" in
	*'"ok"'*) echo "Done. The router logged in to this Mac. It can now be put to sleep, restarted and woken from the MiWRT app." ;;
	*) echo "This Mac is prepared, but the router did not accept it:"; echo "  $ANSWER"; exit 1 ;;
esac
`;
}

// Added to the Windows setup for a laptop that cannot be woken from sleep: it never sleeps, it hibernates.
const NEVER_SLEEP = `# This PC cannot be woken from sleep, so it never sleeps: everything that used to sleep it now hibernates it.
# To undo: delete the registry key HKLM\\SOFTWARE\\Policies\\Microsoft\\Power\\PowerSettings\\abfc2519-3608-4c2a-94ea-171b0ed546ab
# and the values ShowSleepOption / ShowHibernateOption under ...\\Explorer\\FlyoutMenuSettings, then set the
# sleep and lid options again in Control Panel, Power Options.
function Get-Idle([string]$which) {
	try { $m = (powercfg /q SCHEME_CURRENT SUB_SLEEP STANDBYIDLE | Select-String "Current $which Power Setting Index: (0x[0-9a-fA-F]+)").Matches; if ($m.Count) { return [Convert]::ToInt32($m[0].Groups[1].Value, 16) } } catch {}
	return 0
}
$idleAc = Get-Idle 'AC'; $idleDc = Get-Idle 'DC'
# what used to be "sleep after N minutes idle" becomes "hibernate after N minutes idle"
if ($idleAc -gt 0) { powercfg /setacvalueindex SCHEME_CURRENT SUB_SLEEP HIBERNATEIDLE $idleAc | Out-Null }
if ($idleDc -gt 0) { powercfg /setdcvalueindex SCHEME_CURRENT SUB_SLEEP HIBERNATEIDLE $idleDc | Out-Null }
powercfg /setacvalueindex SCHEME_CURRENT SUB_SLEEP STANDBYIDLE 0 | Out-Null
powercfg /setdcvalueindex SCHEME_CURRENT SUB_SLEEP STANDBYIDLE 0 | Out-Null
powercfg /setacvalueindex SCHEME_CURRENT SUB_SLEEP HYBRIDSLEEP 0 | Out-Null
powercfg /setdcvalueindex SCHEME_CURRENT SUB_SLEEP HYBRIDSLEEP 0 | Out-Null
# lid closed on battery, and the sleep button: hibernate
powercfg /setdcvalueindex SCHEME_CURRENT SUB_BUTTONS LIDACTION 2 | Out-Null
powercfg /setacvalueindex SCHEME_CURRENT SUB_BUTTONS SBUTTONACTION 2 | Out-Null
powercfg /setdcvalueindex SCHEME_CURRENT SUB_BUTTONS SBUTTONACTION 2 | Out-Null
# Windows policy "allow standby states when sleeping": off, on mains and on battery
$pol = 'HKLM:\\SOFTWARE\\Policies\\Microsoft\\Power\\PowerSettings\\abfc2519-3608-4c2a-94ea-171b0ed546ab'
if (-not (Test-Path $pol)) { New-Item -Path $pol -Force | Out-Null }
Set-ItemProperty -Path $pol -Name ACSettingIndex -Value 0 -Type DWord
Set-ItemProperty -Path $pol -Name DCSettingIndex -Value 0 -Type DWord
# Start menu power button: offer Hibernate, not Sleep
$menu = 'HKLM:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Explorer\\FlyoutMenuSettings'
if (-not (Test-Path $menu)) { New-Item -Path $menu -Force | Out-Null }
Set-ItemProperty -Path $menu -Name ShowHibernateOption -Value 1 -Type DWord
Set-ItemProperty -Path $menu -Name ShowSleepOption -Value 0 -Type DWord
`;

function windows_script(from, pub, code, deep) {
	let never_sleep = !deep ? '' : NEVER_SLEEP;
	return `# MiWRT remote power for this PC.
# Lets your MiWRT router (${from}) put this PC to sleep or restart it, and nothing else:
#  - The OpenSSH server that comes with Windows is installed and started, reachable only from ${from}.
#  - The router's key is accepted only from ${from} and can only run C:\\ProgramData\\miwrt\\power.ps1.
#  - On the charger: closing the lid no longer puts the PC to sleep, it never hibernates by itself
#    (a hibernated PC cannot be woken over the network), and its network adapters may wake it.
#    Nothing changes on battery.
# To undo: delete the miwrt-router line from C:\\ProgramData\\ssh\\administrators_authorized_keys
# and delete C:\\ProgramData\\miwrt.
$ErrorActionPreference = 'Stop'
$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $admin) { Write-Host 'Open PowerShell with "Run as administrator" and run the command again.'; exit 1 }

$cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object -First 1
if ($cap.State -ne 'Installed') { Write-Host 'Installing the OpenSSH server (a minute or two)...'; Add-WindowsCapability -Online -Name $cap.Name | Out-Null }
Set-Service -Name sshd -StartupType Automatic
Start-Service sshd

New-Item -ItemType Directory -Force 'C:\\ProgramData\\miwrt' | Out-Null
@'
# Run by the MiWRT router's key. Only these requests are accepted.
switch ($env:SSH_ORIGINAL_COMMAND) {
	'status' {
		$avail = @()
		foreach ($l in (powercfg /a)) { if ($l -match 'not available') { break }; if ($l -match 'Standby \\(S[0-3][^)]*\\)|Hibernate') { $avail += $Matches[0] } }
		$states = ($avail | Select-Object -Unique) -join ', '
		"ok Windows $([Environment]::OSVersion.Version); sleep: $states"
	}
	'sleep' {
		'ok'
		# started through WMI so it is not tied to this login, which ends at once
		$cmd = 'powershell -NoProfile -WindowStyle Hidden -Command "Start-Sleep 2; Add-Type -AssemblyName System.Windows.Forms; [System.Windows.Forms.Application]::SetSuspendState([System.Windows.Forms.PowerState]::Suspend, $false, $false)"'
		Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cmd } | Out-Null
	}
	'hibernate' {
		'ok'
		$cmd = 'powershell -NoProfile -WindowStyle Hidden -Command "Start-Sleep 2; shutdown.exe /h"'
		Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cmd } | Out-Null
	}
	'restart' { 'ok'; shutdown.exe /r /t 3 | Out-Null }
	'shutdown' { 'ok'; shutdown.exe /s /t 3 | Out-Null }
	default { 'not allowed'; exit 1 }
}
'@ | Set-Content -Encoding ASCII 'C:\\ProgramData\\miwrt\\power.ps1'

$line = '${key_line(from, 'powershell -NoProfile -ExecutionPolicy Bypass -File C:\\\\ProgramData\\\\miwrt\\\\power.ps1', pub)}'
$files = @('C:\\ProgramData\\ssh\\administrators_authorized_keys', (Join-Path $env:USERPROFILE '.ssh\\authorized_keys'))
foreach ($f in $files) {
	New-Item -ItemType Directory -Force (Split-Path $f) | Out-Null
	$keep = @()
	if (Test-Path $f) { $keep = @(Get-Content $f | Where-Object { $_ -notmatch ' miwrt-router$' }) }
	($keep + $line) | Set-Content -Encoding ASCII $f
}
icacls 'C:\\ProgramData\\ssh\\administrators_authorized_keys' /inheritance:r /grant '*S-1-5-32-544:F' /grant '*S-1-5-18:F' | Out-Null

# only the router may reach the SSH server
$rule = Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue
# (Windows makes this rule for "Private" networks only; a home Wi-Fi marked "Public" would silently block the router)
if ($rule) { $rule | Set-NetFirewallRule -Enabled True -Profile Any -RemoteAddress '${from}' }
else { New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -DisplayName 'OpenSSH Server (MiWRT router only)' -Direction Inbound -Protocol TCP -LocalPort 22 -Action Allow -Profile Any -RemoteAddress '${from}' | Out-Null }

# let the network adapters wake the PC
Get-NetAdapter -Physical | ForEach-Object {
	try { Set-NetAdapterPowerManagement -Name $_.Name -WakeOnMagicPacket Enabled -ErrorAction Stop } catch {}
	try { powercfg /deviceenablewake "$($_.InterfaceDescription)" | Out-Null } catch {}
}
# on the charger: a closed lid keeps the PC running, and it never hibernates by itself
powercfg /setacvalueindex SCHEME_CURRENT SUB_BUTTONS LIDACTION 0 | Out-Null
powercfg /change hibernate-timeout-ac 0 | Out-Null
powercfg /hibernate on | Out-Null
${never_sleep}powercfg /setactive SCHEME_CURRENT | Out-Null

$body = Join-Path $env:TEMP 'miwrt-register.json'
('{"code":"${code}","user":"' + $env:USERNAME + '"}') | Set-Content -Encoding ASCII -NoNewline $body
$answer = curl.exe -sk -m 30 -H 'Content-Type: application/json' -d "@$body" https://${from}/cgi-bin/miwrt/power/register | Out-String
if (-not $answer) { $answer = 'no answer from the router' }
Remove-Item $body -ErrorAction SilentlyContinue
if ($answer -match '"ok"') { Write-Host 'Done. The router logged in to this PC. It can now be put to sleep, restarted and woken from the MiWRT app.' }
else { Write-Host 'This PC is prepared, but the router did not accept it:'; Write-Host "  $answer"; exit 1 }
`;
}

function codes() {
	let now = time(), all = hub.load(CODES, {});
	for (let c in keys(all)) if (all[c].exp < now) delete all[c];
	return all;
}

// ---------- a smart plug on the laptop's charger ----------
// A laptop that starts when its charger is connected can be powered on, or brought back from hibernation,
// by switching the plug off for a few seconds. Tuya plugs are spoken to on the local network (miwrt-tuya).

function plug_keyfile(mac) { return `${DIR}/plug-${replace(mac, /:/g, '')}.key`; }

function plug_run(mac, plug, what, secs) {
	let d = device(plug.mac);
	if (!d?.ip || !match(d.ip, /^[0-9]{1,3}(\.[0-9]{1,3}){3}$/s)) return { error: 'The plug is not on the network right now.' };
	if (!match(plug.id ?? '', /^[A-Za-z0-9]{10,40}$/s) || index(PLUG_VERSIONS, plug.version) < 0) return { error: 'The plug\'s details are incomplete. Link it again.' };
	let out = trim(hub.run(`timeout ${40 + (secs ?? 0)} lua /usr/sbin/miwrt-tuya ${d.ip} ${plug.id} ${plug_keyfile(mac)} ${plug.version} ${what} ${secs ?? ''} 2>/dev/null`));
	try { return json(out) ?? { error: 'The plug gave no answer.' }; } catch (e) { return { error: 'The plug gave no answer.' }; }
}

export function status(mac) {
	let h = hub.load(HOSTS, {})[mac];
	if (!h) return { configured: false };
	let plug = h.plug ? { linked: true, kind: h.plug.kind, name: device(h.plug.mac)?.name ?? 'Smart plug', version: h.plug.version } : { linked: false };
	return { configured: true, os: h.os, user: h.user, added: h.added, info: h.info, deep: !!h.deep, plug };
};

/* Live state of the linked plug: on or off, and the power it measures if it can. */
export function plug_status(mac) {
	let h = hub.load(HOSTS, {})[mac];
	if (!h?.plug) return { error: 'No plug is linked to this device.' };
	return plug_run(mac, h.plug, 'status');
};

/* Link a Tuya plug: tries the protocol versions until the plug answers with this key. */
export function plug_link(mac, b) {
	if (!hub.is_mac(mac)) return { error: 'unknown device' };
	let hosts = hub.load(HOSTS, {});
	if (!hosts[mac]) return { error: 'Set up remote power for this device first.' };
	if (b?.remove) {
		return hub.locked(() => {
			let all = hub.load(HOSTS, {});
			if (all[mac]) { delete all[mac].plug; hub.save_private(HOSTS, all); }
			unlink(plug_keyfile(mac));
			return { ok: true };
		});
	}
	let pmac = lc(`${b?.plug ?? ''}`), id = trim(`${b?.device_id ?? ''}`), key = trim(`${b?.local_key ?? ''}`);
	if (!hub.is_mac(pmac) || !device(pmac)) return { error: 'Choose the plug from the list of devices.' };
	if (pmac == mac) return { error: 'That is the laptop itself, not a plug.' };
	if (!match(id, /^[A-Za-z0-9]{10,40}$/s)) return { error: 'The device ID does not look right. It is about 20 letters and digits.' };
	if (length(key) != 16) return { error: 'The local key is exactly 16 characters.' };
	mkdir(DIR, 0700);
	writefile(plug_keyfile(mac), key);
	chmod(plug_keyfile(mac), 0600);
	let found = null, last = null;
	for (let v in (index(PLUG_VERSIONS, b.version) >= 0 ? [ b.version ] : PLUG_VERSIONS)) {
		let r = plug_run(mac, { mac: pmac, id, version: v }, 'status');
		if (r.ok) { found = { version: v, state: r }; break; }
		last = r.error;
	}
	if (!found) {
		unlink(plug_keyfile(mac));
		return { error: match(last ?? '', /not on the network|did not answer/) ? last : 'The plug did not accept these details. Check the device ID and the local key; the key changes when a plug is paired again.' };
	}
	return hub.locked(() => {
		let all = hub.load(HOSTS, {});
		if (!all[mac]) return { error: 'Set up remote power for this device first.' };
		all[mac].plug = { kind: 'tuya', mac: pmac, id, version: found.version };
		hub.save_private(HOSTS, all);
		return { ok: true, version: found.version, on: found.state.on, watts: found.state.watts };
	});
};

/* Makes the one-time setup command for a laptop. */
export function setup(mac, os, deep) {
	if (!hub.is_mac(mac)) return { error: 'unknown device' };
	if (os != 'mac' && os != 'windows') return { error: 'Choose macOS or Windows.' };
	let d = device(mac);
	if (!d?.ip || !d.online) return { error: 'The laptop has to be awake and on your network while you set it up.' };
	let from = router_address(d.ip), pub = public_key();
	if (!from || !pub) return { error: 'The router could not prepare its key.' };
	let code = hexenc(hub.random_bytes(16));
	deep = os == 'windows' && !!deep;
	let script = os == 'mac' ? mac_script(from, pub, code) : windows_script(from, pub, code, deep);
	let sum = digest.sha256(script), url = `https://${from}/cgi-bin/miwrt/power/s?c=${code}`;
	let all = codes();
	all[code] = { mac, os, deep, ip: d.ip, exp: time() + CODE_LIFE, script };
	hub.save_private(CODES, all);
	let command = os == 'mac'
		? `d=$(mktemp -d) && curl -fsSk '${url}' -o "$d/miwrt-power.sh" && echo "${sum}  $d/miwrt-power.sh" | shasum -a 256 -c - && sudo sh "$d/miwrt-power.sh"`
		: `curl.exe -fsSk "${url}" -o "$env:TEMP\\miwrt-power.ps1"; if ((Get-FileHash "$env:TEMP\\miwrt-power.ps1").Hash -eq '${uc(sum)}') { powershell -ExecutionPolicy Bypass -File "$env:TEMP\\miwrt-power.ps1" } else { 'The download did not match. Nothing was run.' }`;
	return { command, os, expires_in: CODE_LIFE };
};

/* The setup script itself, fetched by the laptop with its one-time code. */
export function script(code) {
	if (type(code) != 'string' || !match(code, /^[0-9a-f]{32}$/s)) return null;
	return codes()[code]?.script ?? null;
};

/* One login try, no waking. Returns the laptop's answer after "ok", or null. */
function probe(user, ip, what, limit) {
	mkdir(DIR + '/.ssh', 0700);
	let out = trim(hub.run(`HOME=${DIR} timeout ${limit} dbclient -y -T -i ${KEY} -o BatchMode=yes -l '${user}' '${ip}' ${what} 2>&1 </dev/null`));
	for (let line in split(out, '\n')) {
		let m = match(trim(line), /^ok ?(.*)$/);
		if (m) return { detail: m[1], out };
	}
	return { detail: null, out };
}

const KNOWN = DIR + '/.ssh/known_hosts';

/* The identity (host key) the router has on file for an address, as "type key", or null. */
function hostkey_of(ip) {
	for (let l in split(readfile(KNOWN) ?? '', '\n')) {
		let m = match(l, /^([^ ]+) (ssh-[a-z0-9-]+|ecdsa-[a-z0-9-]+) ([A-Za-z0-9+\/=]+)$/s);
		if (m && m[1] == ip) return m[2] + ' ' + m[3];
	}
	return null;
}

/* Called by the setup script when it has finished on the laptop. The laptop is accepted only after the
   router has managed to log in to it once. */
export function register(b, ip) {
	if (type(b?.code) != 'string' || !match(b.code, /^[0-9a-f]{32}$/s)) return 'bad code';
	if (type(b.user) != 'string' || !match(b.user, USER_RE)) return 'This account name has characters the router cannot use.';
	let c = codes()[b.code];
	if (!c) return 'This setup command has expired. Make a new one in the app.';
	if (c.ip != ip) return 'The setup command was made for a different device.';
	// the laptop's SSH identity is remembered at the first login; forget any older one for this address
	let old = readfile(KNOWN);
	if (old) writefile(KNOWN, join('\n', filter(split(old, '\n'), l => length(l) && index(l, ip + ' ') != 0)) + '\n');
	let r = probe(b.user, ip, 'status', 12);
	let hostkey = hostkey_of(ip);
	if (r.detail == null)
		return match(r.out, /[Pp]ermission denied|publickey/) ? 'The router reached this computer but its key was not accepted.'
			: 'The router could not log in to this computer. Its firewall may be blocking remote login from the router.';
	return hub.locked(() => {
		let all = codes();
		if (!all[b.code]) return 'This setup command has expired. Make a new one in the app.';
		let hosts = hub.load(HOSTS, {});
		let before = hosts[c.mac] ?? {};
		hosts[c.mac] = { os: c.os, user: b.user, added: time(), info: substr(r.detail, 0, 120), deep: !!c.deep };
		if (hostkey) hosts[c.mac].hostkey = hostkey;
		if (before.plug) hosts[c.mac].plug = before.plug;   // setting a laptop up again keeps its plug
		mkdir(DIR, 0700);
		hub.save_private(HOSTS, hosts);
		delete all[b.code];
		hub.save_private(CODES, all);
		hub.add_alert('router', 'Remote power set up', `${device(c.mac)?.name ?? c.mac} can now be put to sleep and restarted from the app.`, 'info');
		return null;
	});
};

export function remove(mac) {
	return hub.locked(() => {
		let hosts = hub.load(HOSTS, {});
		if (!(mac in hosts)) return null;
		delete hosts[mac];
		hub.save_private(HOSTS, hosts);
		return null;
	});
};

// ---------- what the laptop draws, from its plug ----------
// A reading every 5 minutes: the last 24 hours are kept in memory, the energy per day on flash (written hourly).

const ENERGY = DIR + '/energy.json';
const SAMPLE_EVERY = 300;

export function energy_tick() {
	let hosts = hub.load(HOSTS, {}), now = time(), stamp = RUNDIR + '/energy-last';
	let last = +(readfile(stamp) ?? 0);
	if (now - last < SAMPLE_EVERY) return;
	let any = false;
	for (let mac, h in hosts) if (h.plug) any = true;
	if (!any) return;
	writefile(stamp, `${now}`);
	let live = hub.load(RUNDIR + '/energy.json', {}), day = sprintf('%04d-%02d-%02d', localtime().year, localtime().mon, localtime().mday);
	for (let mac, h in hosts) {
		if (!h.plug) continue;
		let r = plug_run(mac, h.plug, 'status');
		let e = live[mac] ?? { samples: [], days: null, saved: 0 };
		if (e.days == null) e.days = hub.load(ENERGY, {})[mac] ?? {};
		if (r.ok && type(r.watts) in [ 'double', 'int' ]) {
			let prev = length(e.samples) ? e.samples[length(e.samples) - 1] : null;
			let dt = prev ? min(now - prev.ts, 2 * SAMPLE_EVERY) : SAMPLE_EVERY;   // a gap is not counted as use
			e.days[day] = (e.days[day] ?? 0) + (r.watts * dt) / 3600.0;
			push(e.samples, { ts: now, watts: r.watts, on: !!r.on });
			while (length(e.samples) > 288) shift(e.samples);
		}
		let names = sort(keys(e.days));
		while (length(names) > 60) delete e.days[shift(names)];
		live[mac] = e;
	}
	// flash: at most once an hour
	let lastsave = +(readfile(RUNDIR + '/energy-saved') ?? 0);
	if (now - lastsave >= 3600) {
		let disk = {};
		for (let mac, e in live) disk[mac] = e.days;
		mkdir(DIR, 0700);
		hub.save_private(ENERGY, disk);
		writefile(RUNDIR + '/energy-saved', `${now}`);
	}
	hub.save(RUNDIR + '/energy.json', live);
};

export function usage(mac) {
	let h = hub.load(HOSTS, {})[mac];
	if (!h?.plug) return { available: false };
	let e = hub.load(RUNDIR + '/energy.json', {})[mac];
	let days = e?.days ?? hub.load(ENERGY, {})[mac] ?? {}, out = [];
	for (let d in sort(keys(days))) push(out, { day: d, wh: days[d] });
	return { available: true, samples: e?.samples ?? [], days: out, every: SAMPLE_EVERY };
};

/* sleep, restart or status on a laptop that has been set up. Returns { ok, detail } or { error }. */
export function action(mac, what) {
	let h = hub.is_mac(mac) ? hub.load(HOSTS, {})[mac] : null;
	if (!h) return { error: 'Remote power is not set up for this device.' };
	if (what == 'poweron') {
		// wake-up signal first (enough for a laptop that listens while asleep), then the plug
		let known = device(mac);
		system(known?.ip ? [ '/usr/sbin/miwrt-wol', mac, known.ip ] : [ '/usr/sbin/miwrt-wol', mac ]);
		if (!h.plug) return { ok: true, detail: 'Wake-up signal sent.' };
		let r = plug_run(mac, h.plug, 'cycle', 45);
		if (r.error) return r;
		hub.add_alert('device', 'Powered on', known?.name ?? mac, 'info');
		return { ok: true, detail: 'Power was cut for 45 seconds and restored. The laptop takes about a minute to come online.', watts: r.watts };
	}
	if (!ACTIONS[what]) return { error: 'unknown request' };
	// a Windows laptop with a plug hibernates instead of sleeping: the plug can bring it back from that
	if (what == 'sleep' && h.os == 'windows' && (h.plug || h.deep)) what = 'hibernate';
	// Wake: a sleeping laptop often stays on Wi-Fi and looks online, so "is it awake" is settled by asking it.
	// The wake-up signal goes out first, then the laptop is asked until it answers; a Mac is then told to
	// light its screen (a Mac set up before that request existed just refuses it, and is awake all the same).
	let waking = what == 'wake';
	if (waking) what = 'status';
	let d = device(mac);
	if (waking) system(d?.ip ? [ '/usr/sbin/miwrt-wol', mac, d.ip ] : [ '/usr/sbin/miwrt-wol', mac ]);
	if (!d?.ip || !match(d.ip, /^[0-9]{1,3}(\.[0-9]{1,3}){3}$/s)) return { error: 'The router does not know this device\'s address.' };
	if (!match(h.user, USER_RE)) return { error: 'The saved account name is not usable. Set remote power up again.' };
	mkdir(DIR + '/.ssh', 0700);
	// The laptop must show the identity it had at setup, at whatever address it has today: the router
	// writes that identity down for the current address and then refuses any other. A laptop set up
	// before this was recorded is learned at its next answer.
	let pinned = match(h.hostkey ?? '', /^[a-z0-9-]+ [A-Za-z0-9+\/=]+$/s) != null;
	if (pinned) {
		let keep = filter(split(readfile(KNOWN) ?? '', '\n'), l => length(l) && index(l, d.ip + ' ') != 0);
		push(keep, d.ip + ' ' + h.hostkey);
		writefile(KNOWN, join('\n', keep) + '\n');
		chmod(KNOWN, 0600);
	}
	let ask = (limit) => trim(hub.run(`HOME=${DIR} timeout ${limit} dbclient ${pinned ? '' : '-y'} -T -i ${KEY} -o BatchMode=yes -l '${h.user}' '${d.ip}' ${what} 2>&1 </dev/null`));
	let answered = (out) => {
		for (let line in split(out, '\n')) {
			let m = match(trim(line), /^ok ?(.*)$/);
			if (m) return m[1];
		}
		return null;
	};
	let refused = (out) => match(out, /not allowed|[Hh]ost key mismatch|HOST KEY|[Pp]ermission denied|publickey/) != null;
	let out = ask(8), detail = answered(out), woke = false;
	// no answer: the laptop is probably asleep with its lid closed. Wake it, then ask again for a while.
	for (let i = 0; detail == null && !refused(out) && i < 4; i++) {
		system([ '/usr/sbin/miwrt-wol', mac, d.ip ]);
		woke = true;
		sleep(3000);
		out = ask(6);
		detail = answered(out);
	}
	if (detail != null) {
		if (!pinned) {
			let k = hostkey_of(d.ip);
			if (k) hub.locked(() => {
				let hosts = hub.load(HOSTS, {});
				if (hosts[mac] && !hosts[mac].hostkey) { hosts[mac].hostkey = k; hub.save_private(HOSTS, hosts); }
			});
		}
		if (waking) {
			if (h.os == 'mac') { what = 'wake'; ask(6); }
			hub.add_alert('device', 'Woken', d.name, 'info');
			return { ok: true, detail: 'It is awake and answering.', woke };
		}
		if (what != 'status') hub.add_alert('device', ({ sleep: 'Put to sleep', hibernate: 'Hibernated', restart: 'Restarted', shutdown: 'Shut down' })[what], d.name, 'info');
		return { ok: true, detail, woke };
	}
	if (match(out, /not allowed/)) return { error: 'The laptop refused that request.' };
	if (match(out, /[Hh]ost key mismatch|HOST KEY/)) return { error: 'The laptop\'s identity changed since setup. Remove remote power for it and set it up again.' };
	if (match(out, /[Pp]ermission denied|auth|publickey/)) return { error: 'The laptop did not accept the router\'s key. Run the setup command on it again.' };
	return { error: 'The laptop did not answer, even after a wake-up signal. It may be off, on battery, or away from this network.' };
};
