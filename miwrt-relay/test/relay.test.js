// The relay worker against stand-ins for Apple, the KV namespace and the rate limits.
// Run: node test/relay.test.js (Node 22 or newer, nothing to install). Nothing leaves this machine.
import { readFileSync } from 'node:fs';
import worker from '../src/index.js';

const here = new URL('.', import.meta.url);
const hex = (n, c) => c.repeat(n);
const PHONE = hex(64, 'a'), PHONE2 = hex(64, 'b'), OLD_PHONE = hex(64, 'c'), SENDER = hex(64, '1'), OTHER = hex(64, '2');

let failed = 0;
function check(what, ok, detail) {
  if (ok) return console.log('ok   ' + what);
  failed++;
  console.log('FAIL ' + what + (detail === undefined ? '' : ': ' + JSON.stringify(detail)));
}

// a signing key of the kind Apple issues, made for this run
const pair = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, ['sign', 'verify']);
const APNS_KEY = '-----BEGIN ' + 'PRIVATE KEY-----\n' + Buffer.from(await crypto.subtle.exportKey('pkcs8', pair.privateKey)).toString('base64') + '\n-----END PRIVATE KEY-----\n';

// Apple: accepts the addresses it issued, answers 400 (BadDeviceToken) for the rest
const apple = { issued: new Set([PHONE, PHONE2, OLD_PHONE]), calls: [] };
globalThis.fetch = async (url) => {
  const token = String(url).split('/').pop();
  apple.calls.push(token);
  return new Response(apple.issued.has(token) ? '' : '{"reason":"BadDeviceToken"}', { status: apple.issued.has(token) ? 200 : 400 });
};

function limiter(limit) {
  const used = new Map();
  return { used, limit: async ({ key }) => { used.set(key, (used.get(key) || 0) + 1); return { success: used.get(key) <= limit }; } };
}

function namespace() {
  const kv = { data: new Map(), reads: 0, writes: 0, full: false };
  kv.get = async (k) => { kv.reads++; return kv.data.get(k) ?? null; };
  kv.put = async (k, v) => { if (kv.full) throw new Error('KV put() limit exceeded for the day'); kv.writes++; kv.data.set(k, v); };
  return kv;
}

// the limits as wrangler.toml sets them, so the file and the test cannot drift apart
const toml = readFileSync(new URL('../wrangler.toml', here), 'utf8');
const limits = {};
for (const m of toml.matchAll(/name = "([A-Z_]+)"\s+namespace_id = "[0-9]+"\s+simple = \{ limit = ([0-9]+), period = ([0-9]+) \}/g)) limits[m[1]] = { limit: +m[2], period: +m[3] };

function relay(opts = {}) {
  const env = { APNS_KEY, APNS_KEY_ID: 'ABCDEFGHIJ', APNS_TEAM_ID: 'KLMNOPQRST' };
  for (const name of Object.keys(limits)) env[name] = limiter(limits[name].limit);
  if (!opts.noNamespace) env.BINDINGS = namespace();
  return env;
}

async function push(env, messages, ip = '192.0.2.10') {
  const body = JSON.stringify({ app: 'cloud.iroham.miwrt', kind: 'router', severity: 'warning', id: 'x1', messages });
  const r = await worker.fetch(new Request('https://relay.example/v1/push', { method: 'POST', body,
    headers: { 'content-type': 'application/json', 'content-length': String(body.length), 'cf-connecting-ip': ip } }), env);
  return { status: r.status, ...(await r.json()) };
}

const msg = (token, auth) => (auth ? { token, env: 'production', auth } : { token, env: 'production' });
const randomHex = () => Buffer.from(crypto.getRandomValues(new Uint8Array(32))).toString('hex');

// ---- the figures
check('wrangler.toml has the three limits', limits.PER_SENDER && limits.PER_PHONE && limits.PER_SENDER_NEW, limits);
check('the limit for unknown phones is the smaller one', limits.PER_SENDER_NEW.limit < limits.PER_SENDER.limit, limits);
const readme = readFileSync(new URL('../README.md', here), 'utf8');
check('README gives the limit per sender of wrangler.toml', readme.includes(`${limits.PER_SENDER.limit} notifications a minute per sending address`));
check('README gives the limit per phone of wrangler.toml', readme.includes(`${limits.PER_PHONE.limit} notifications a minute per phone`));
check('README gives the limit for unknown phones of wrangler.toml', readme.includes(`at most ${limits.PER_SENDER_NEW.limit} a minute may go to phones the relay has no record of`));
check('the comment in wrangler.toml gives the same figures', toml.includes(`${limits.PER_SENDER.limit} notifications a minute per sending home`) && toml.includes(`${limits.PER_PHONE.limit} a minute per phone`) && toml.includes(`at most ${limits.PER_SENDER_NEW.limit} for phones`));

// ---- a stranger with invented addresses
{
  const env = relay();
  apple.calls = [];
  let r;
  for (let i = 0; i < 3; i++) r = await push(env, Array.from({ length: 20 }, () => msg(randomHex(), randomHex())), '198.51.100.7');
  check('invented addresses: nothing is kept', env.BINDINGS.writes === 0 && env.BINDINGS.data.size === 0, { writes: env.BINDINGS.writes });
  check('invented addresses: Apple is asked only up to the small limit', apple.calls.length === limits.PER_SENDER_NEW.limit, { asked: apple.calls.length });
  check('invented addresses: the answer is an ordinary one', r.status === 200 && r.delivered === 0, r);
  // the stranger's use of the small limit is the stranger's alone
  apple.calls = [];
  r = await push(env, [msg(PHONE, SENDER)], '192.0.2.10');
  check('another home is not held up by it', r.delivered === 1, r);
}

// ---- a real router and its phone
{
  const env = relay(), realNow = Date.now;
  apple.calls = [];
  let r = await push(env, [msg(PHONE, SENDER)]);
  check('first notification is delivered', r.status === 200 && r.delivered === 1, r);
  check('the record is made after Apple accepted', env.BINDINGS.writes === 1 && env.BINDINGS.data.size === 1);
  r = await push(env, [msg(PHONE, SENDER)]);
  check('second notification the same day: delivered, no new write', r.delivered === 1 && env.BINDINGS.writes === 1, { r, writes: env.BINDINGS.writes });
  check('a phone with a record does not count as unknown', env.PER_SENDER_NEW.used.get('192.0.2.10') === 1, [...env.PER_SENDER_NEW.used]);

  r = await push(env, [msg(PHONE, OTHER)], '198.51.100.7');
  check('another sender is refused for that phone', r.delivered === 0 && r.blocked === 1 && apple.calls.length === 2, { r, asked: apple.calls.length });
  r = await push(env, [msg(PHONE)], '198.51.100.7');
  check('and so is one that gives no value', r.delivered === 0 && r.blocked === 1, r);

  // the next day the namespace takes no more writes
  Date.now = () => realNow() + 86400000;
  env.BINDINGS.full = true;
  r = await push(env, [msg(PHONE, SENDER)]);
  check('writes used up: a known phone still gets its notification', r.status === 200 && r.delivered === 1, r);
  r = await push(env, [msg(PHONE2, SENDER)]);
  check('writes used up: a new phone still gets its notification', r.status === 200 && r.delivered === 1, r);
  env.BINDINGS.full = false;
  r = await push(env, [msg(PHONE, SENDER)]);
  check('writes work again: the record is refreshed once', r.delivered === 1 && env.BINDINGS.writes === 2 && env.BINDINGS.data.get([...env.BINDINGS.data.keys()][0]).endsWith(String(Math.floor(Date.now() / 86400000))), { writes: env.BINDINGS.writes });
  Date.now = realNow;
}

// ---- an address Apple refuses leaves no record even with a sender value; a phone without one gets none
{
  const env = relay();
  let r = await push(env, [msg(hex(64, 'd'), SENDER), msg(OLD_PHONE)]);
  check('a refused address is not recorded, the phone without a value is served', r.delivered === 1 && env.BINDINGS.writes === 0, { r, writes: env.BINDINGS.writes });
}

// ---- many phones of one home, all known: the small limit does not touch them
{
  const env = relay({}), phones = Array.from({ length: 15 }, () => randomHex());
  for (const p of phones) apple.issued.add(p);
  let r = await push(env, phones.slice(0, limits.PER_SENDER_NEW.limit).map((p) => msg(p, SENDER)));
  r = await push(env, phones.slice(0, limits.PER_SENDER_NEW.limit).map((p) => msg(p, SENDER)));
  check('known phones are delivered beyond the small limit', r.delivered === limits.PER_SENDER_NEW.limit, r);
}

// ---- a relay without the namespace keeps working
{
  const env = relay({ noNamespace: true });
  delete env.PER_SENDER_NEW;
  const r = await push(env, [msg(PHONE, SENDER), msg(OLD_PHONE)]);
  check('no namespace: delivered as before', r.status === 200 && r.delivered === 2, r);
}

// ---- what must not change
{
  const env = relay();
  delete env.PER_SENDER;
  let r = await push(env, [msg(PHONE, SENDER)]);
  check('a limit that cannot be counted counts as reached', r.status === 429, r);
  const h = await (await worker.fetch(new Request('https://relay.example/health'), relay())).json();
  check('health answers', h.ok === true && h.ready === true, h);
}

console.log(failed ? `${failed} failed` : 'all passed');
process.exit(failed ? 1 : 0);
