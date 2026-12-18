// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import assert from 'node:assert/strict';
import { createHash, createHmac } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { chmodSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { once } from 'node:events';
import { test } from 'node:test';
import { DatabaseSync } from 'node:sqlite';
import { canonicalOrigin, CODE_LIFETIME, DEVICE_LIFETIME, openStore } from './store.mjs';
import { cli, COOKIE, createGateway, NEARBY_ORIGIN, nearbyPeer, PHONE_PATH } from './gateway.mjs';
import { checkWindowsState } from '../windows-state.mjs';

const ORIGIN = 'https://phone.example.test:8443';
const HOST = new URL(ORIGIN).host;
const listen = server => new Promise(resolve => server.listen(0, '127.0.0.1', () => resolve(server.address().port)));
const bounded = promise => Promise.race([promise, new Promise((_, reject) => { const timer = setTimeout(() => reject(new Error('fixture_timeout')), 3000); timer.unref(); })]);
function storeFixture(t, initialTime = 1_800_000_000_000) {
  const root = mkdtempSync(join(tmpdir(), 'dapa-mobile-fixture-'));
  const directory = join(root, 'state');
  if (process.platform === 'win32') checkWindowsState(directory);
  let now = initialTime;
  const store = openStore(directory, () => now);
  t.after(() => { store.close(); rmSync(root, { recursive: true, force: true }); });
  store.init(ORIGIN);
  return { store, directory, advance: amount => { now += amount; } };
}
function pairDevice(store, name = 'Fixture phone') { return store.pair(store.issue().code, name, 'synthetic-device'); }
function request(port, path = '/', { method = 'GET', headers = {}, body } = {}) {
  return new Promise((resolve, reject) => {
    const req = http.request({ hostname: '127.0.0.1', port, path, method, headers: { Host: HOST, ...headers }, agent: false }, res => {
      const chunks = []; res.on('data', chunk => chunks.push(chunk));
      res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, text: Buffer.concat(chunks).toString() }));
      res.on('error', reject);
    });
    req.on('error', reject); req.end(body);
  });
}
async function networkFixture(t, handler, phoneSecret, nativeOptions = {}) {
  const state = storeFixture(t);
  const received = [];
  const upstream = http.createServer(handler ?? ((req, res) => {
    const chunks = []; req.on('data', chunk => chunks.push(chunk)); req.on('end', () => {
      received.push({ path: req.url, method: req.method, headers: req.headers, body: Buffer.concat(chunks).toString() });
      res.writeHead(200, { 'Content-Type': 'application/json' }); res.end('{"fixture":true}');
    });
  }));
  const upstreamPort = await listen(upstream);
  const gateway = createGateway({ store: state.store, upstreamPort, revocationInterval: 10, phoneSecret, ...nativeOptions });
  const port = await listen(gateway.server);
  t.after(async () => { await gateway.close(); upstream.closeAllConnections(); await new Promise(resolve => upstream.close(resolve)); });
  return { ...state, upstream, gateway, upstreamPort, port, received };
}

test('workbench identity requires the paired device and keeps gateway cookies out of the web server', async t => {
  const { store, port, received } = await networkFixture(t);
  const path = '/.well-known/dapa.json';
  assert.equal((await request(port, path, { headers: { cookie: 'CF_Authorization=fixture' } })).status, 401);
  assert.equal(received.length, 0);

  const device = pairDevice(store);
  const cookie = `${COOKIE}=${device.token}; CF_Authorization=fixture`;
  assert.equal((await request(port, path, { headers: { cookie } })).status, 200);
  assert.equal(received.length, 1);
  assert.equal(received[0].path, path);
  assert.equal(received[0].headers.cookie, undefined);
});

test('nearby gateway accepts Tailnet IPv4 and IPv6 peers independently of configured LAN subnets', () => {
  const interfaces = {
    en0: [
      { cidr: '192.168.33.10/24', family: 'IPv4', internal: false },
      { cidr: 'fe80::10/64', family: 'IPv6', internal: false },
    ],
  };
  for (const address of [
    '100.64.0.1', '100.127.255.254', '::ffff:100.64.0.1', 'fd7a:115c:a1e0::1',
    '192.168.33.55', '::ffff:192.168.33.55', 'fe80::44%en0',
  ]) {
    assert.equal(nearbyPeer(address, interfaces), true, address);
  }
  for (const address of [
    '100.63.255.254', '100.128.0.1', '::ffff:100.128.0.1', 'fd7a:115c:a1e1::1',
    '192.168.34.1', '203.0.113.10',
  ]) {
    assert.equal(nearbyPeer(address, interfaces), false, address);
  }
});

test('nearby HTTPS pairs over dual-stack, serves only native API and revokes across addresses', async t => {
  const root = mkdtempSync(join(tmpdir(), 'dapa-nearby-fixture-'));
  const directory = join(root, 'state');
  const output = [];
  const options = { directory, profile: 'nearby', output: value => output.push(value) };
  await cli(['init-nearby'], options);
  await cli(['status'], options);
  assert.match(output[0].fingerprint, /^[0-9a-f]{64}$/);
  assert.equal(output[0].fingerprint, output[1].fingerprint);
  const identity = join(directory, 'nearby-identity.json');
  const { key, cert } = JSON.parse(readFileSync(identity, 'utf8'));
  if (process.platform === 'win32') checkWindowsState(identity, { file: true });
  else assert.equal(statSync(identity).mode & 0o777, 0o600);
  const store = openStore(directory);
  const prior = [];
  const native = http.createServer((req, res) => {
    prior.push({ path: req.url, cookie: req.headers.cookie, authorization: req.headers.authorization });
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end('{"workspaceId":"nearby-fixture"}');
  });
  const nativePort = await listen(native);
  const token = 'f1'.repeat(32);
  const gateway = createGateway({ store, nearbyTLS: { cert, key }, nativePort, nativeToken: () => token });
  const port = await new Promise((resolve, reject) => {
    gateway.server.once('error', reject);
    gateway.server.listen(0, '::', () => resolve(gateway.server.address().port));
  });
  t.after(async () => {
    await gateway.close();
    native.closeAllConnections();
    await new Promise(resolve => native.close(resolve));
    store.close();
    rmSync(root, { recursive: true, force: true });
  });
  const get = (host, path, { method = 'GET', headers = {}, body } = {}) => new Promise((resolve, reject) => {
    const req = https.request({ hostname: host, port, path, method, ca: cert, checkServerIdentity: () => undefined,
      headers: { origin: NEARBY_ORIGIN, ...headers }, agent: false }, res => {
      const chunks = [];
      res.on('data', data => chunks.push(data));
      res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, text: Buffer.concat(chunks).toString() }));
      res.on('error', reject);
    });
    req.on('error', reject);
    req.end(body);
  });
  const catalog = '/__dapa/native/v1/catalog';
  const first = await get('127.0.0.1', '/__dapa_native_probe');
  assert.deepEqual(JSON.parse(first.text), { protocol: 'nearby-1' });
  assert.equal((await get('::1', catalog)).status, 401);
  assert.equal((await get('::1', catalog, { headers: { origin: 'https://unrelated.invalid' } })).status, 403);
  const pairing = await get('::1', '/__dapa_pair', { method: 'POST', headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ code: store.issue().code, name: 'Nearby iPhone fixture' }) });
  assert.equal(pairing.status, 200);
  const cookie = pairing.headers['set-cookie'][0].split(';')[0];
  const headers = { cookie, authorization: 'Bearer injected' };
  assert.equal((await get('127.0.0.1', '/rpc/threads', { headers })).status, 404);
  assert.equal((await get('127.0.0.1', catalog, { headers })).status, 200);
  assert.deepEqual(prior, [{ path: catalog, authorization: 'Bearer ' + token, cookie: undefined }]);
  assert.equal((await get('::1', '/__dapa/native/v1/unpair', { method: 'POST', headers })).status, 200);
  assert.equal((await get('127.0.0.1', catalog, { headers })).status, 401);
});

test('only the paired native client receives a signed phone route and Access credentials stay at the edge', async t => {
  const secret = 'b7'.repeat(32);
  const { store, port, received } = await networkFixture(t, undefined, secret);
  const device = pairDevice(store);
  const cookie = `${COOKIE}=${device.token}; CF_Authorization=edge-only; better-auth.session_token=signed`;
  const nativeHeaders = { cookie, 'user-agent': 'DAPA-Phone/1', 'cf-access-jwt-assertion': 'edge-token', 'x-dapa-paired-device': 'forged' };
  assert.equal((await request(port, PHONE_PATH)).status, 401);
  assert.equal((await request(port, PHONE_PATH, { headers: { cookie } })).status, 404);
  assert.equal((await request(port, '/api/v1/dapa/phone-model/v1/chat/completions', { headers: nativeHeaders })).status, 404);
  assert.equal((await request(port, PHONE_PATH, { headers: nativeHeaders })).status, 200);
  const inbound = received[0];
  assert.equal(inbound.path, '/api/v1/dapa/phone-inference');
  assert.equal(inbound.headers.cookie, 'better-auth.session_token=signed');
  assert.equal(inbound.headers['cf-access-jwt-assertion'], undefined);
  const [id, timestamp, digest] = inbound.headers['x-dapa-paired-device'].split('.');
  assert.equal(id, device.id);
  assert.equal(digest, createHmac('sha256', Buffer.from(secret, 'hex')).update(`dapa-device-v1\nGET\n${inbound.path}\n${id}\n${timestamp}`).digest('hex'));
  assert.equal((await request(port, '/rpc/threads/send', { method: 'POST', headers: { ...nativeHeaders, Origin: ORIGIN }, body: '{}' })).status, 200);
  assert.match(received[1].headers['x-dapa-paired-device'], /^[\w-]+\.\d{13}\.[\da-f]{64}$/);
  assert.equal((await request(port, '/rpc/threads/send', { method: 'POST', headers: { Cookie: cookie, Origin: ORIGIN, 'x-dapa-paired-device': 'forged' }, body: '{}' })).status, 200);
  assert.equal(received[2].headers['x-dapa-paired-device'], undefined);
});

test('the gateway refuses an inference signing file that is readable by other local users', async t => {
  const { directory } = storeFixture(t);
  const key = join(directory, 'phone-inference.key');
  writeFileSync(key, '31'.repeat(32), { mode: 0o600 });
  if (process.platform === 'win32') {
    execFileSync(join(process.env.SystemRoot, 'System32/icacls.exe'), [key, '/grant', '*S-1-1-0:(R)'], { windowsHide: true });
  } else chmodSync(key, 0o644);
  await assert.rejects(cli(['serve'], { directory, profile: 'cloudflare' }), /unsafe_phone_inference_key/);
});

test('one HTTPS origin is canonical, and active devices prevent origin changes', t => {
  const { store } = storeFixture(t);
  for (const origin of ['http://phone.example.test', 'https://user:secret@phone.example.test', `${ORIGIN}/path`, `${ORIGIN}?x=y`, `${ORIGIN}#fragment`, 'https://*.example.test']) assert.throws(() => canonicalOrigin(origin));
  assert.equal(canonicalOrigin(`${ORIGIN}/`), ORIGIN);
  const device = pairDevice(store);
  assert.throws(() => store.init('https://other.example.test'), /active_devices/);
  assert.equal(store.config().origin, ORIGIN);
  store.revoke(device.id);
  assert.equal(store.init('https://other.example.test').origin, 'https://other.example.test');
});

test('pair codes expire, rotate, are single use, and device tokens expire and revoke', t => {
  const { store, advance } = storeFixture(t);
  const old = store.issue(); const current = store.issue();
  assert.equal(store.pair(old.code, 'fixture', 'a').error, 'invalid_or_expired_code');
  const device = store.pair(current.code, 'fixture', 'a');
  assert.match(device.token, /^[A-Za-z0-9_-]{43}$/);
  assert.equal(store.pair(current.code, 'fixture', 'a').error, 'invalid_or_expired_code');
  assert.equal(store.authenticate(device.token).id, device.id);
  store.revoke(device.id); assert.equal(store.authenticate(device.token), null);
  const expiredCode = store.issue(); advance(CODE_LIFETIME + 1);
  assert.equal(store.pair(expiredCode.code, 'fixture', 'a').error, 'invalid_or_expired_code');
  advance(60_001);
  const expiring = pairDevice(store); advance(DEVICE_LIFETIME + 1);
  assert.equal(store.authenticate(expiring.token), null);
});

test('five failures disable the code; rate caps persist across code rotation and SQLite clients', t => {
  const { store, directory, advance } = storeFixture(t);
  const wrong = value => value === '000000' ? '111111' : '000000';
  const issued = store.issue();
  for (let i = 0; i < 5; i++) assert.equal(store.pair(wrong(issued.code), 'fixture', 'a').error, 'invalid_or_expired_code');
  assert.equal(store.pair(issued.code, 'fixture', 'a').error, 'pairing_rate_limited');
  advance(60_001);
  assert.equal(store.pair(issued.code, 'fixture', 'a').error, 'invalid_or_expired_code');
  const second = store.issue();
  for (let i = 0; i < 4; i++) store.pair(wrong(second.code), 'fixture', `source-${i}`);
  const observer = openStore(directory, () => 1_800_000_060_001);
  try {
    assert.equal(observer.issue().error, 'pairing_rate_limited');
    assert.equal(observer.pair(second.code, 'fixture', 'new-source').error, 'pairing_rate_limited');
  } finally { observer.close(); }
});

test('local Bot editing grants persist for one device and do not outlive the pairing', async t => {
  const { store, directory, advance } = storeFixture(t, Date.now());
  const owner = pairDevice(store);
  const other = pairDevice(store);
  assert.equal(store.canEditBots(owner.id), false);
  await cli(['allow-bot-editor', '--id', owner.id], { directory, output: () => {} });
  assert.equal(store.canEditBots(owner.id), true);
  assert.equal(store.canEditBots(other.id), false);
  assert.equal(store.devices().devices.find(row => row.id === owner.id).botEditor, true);
  await cli(['deny-bot-editor', '--id', owner.id], { directory, output: () => {} });
  assert.equal(store.canEditBots(owner.id), false);
  assert.equal(store.authenticate(owner.token).id, owner.id);
  store.setBotEditor(owner.id, true);
  advance(DEVICE_LIFETIME + 1);
  assert.equal(store.canEditBots(owner.id), false);
  assert.throws(() => store.setBotEditor(owner.id, true), /device_not_active/);
});

test('private files store only token/code hashes; CLI emits codes only for pair', async t => {
  const { store, directory } = storeFixture(t);
  const issued = store.issue(); const device = store.pair(issued.code, 'fixture', 'a');
  const db = new DatabaseSync(join(directory, 'devices.sqlite3'), { readOnly: true });
  try { assert.equal(db.prepare('SELECT digest FROM devices').get().digest, createHash('sha256').update(device.token).digest('hex')); }
  finally { db.close(); }
  for (const name of readdirSync(directory)) {
    assert.equal(readFileSync(join(directory, name)).includes(Buffer.from(device.token)), false);
    if (process.platform !== 'win32') assert.equal(statSync(join(directory, name)).mode & 0o777, 0o600);
  }
  if (process.platform !== 'win32') assert.equal(statSync(directory).mode & 0o777, 0o700);
  for (const command of ['status', 'devices']) {
    const output = []; await cli([command], { directory, output: value => output.push(value) });
    assert.equal(JSON.stringify(output).includes(device.token), false);
    assert.equal('code' in output[0], false);
  }
  await assert.rejects(cli(['serve', '--upstream', 'http://other.example'], { directory }), /usage/);
});

test('unpaired devices cannot reach API, bootstrap, assets, or upstream; root gets only pairing UI', async t => {
  const f = await networkFixture(t);
  const page = await request(f.port);
  assert.equal(page.status, 200); assert.match(page.text, /6 位配对码/); assert.match(page.headers['content-security-policy'], /frame-ancestors 'none'/);
  for (const path of ['/api/bootstrap', '/api/rpc', '/assets/app.js', '/favicon.ico', '/events']) assert.equal((await request(f.port, path)).status, 401);
  assert.equal(f.received.length, 0);
  assert.equal((await request(f.port, '/', { headers: { Host: 'evil.example' } })).status, 403);
});

test('real HTTP pairing sets secure device cookie once and never returns token in body', async t => {
  const f = await networkFixture(t);
  const issued = f.store.issue();
  const options = { method: 'POST', headers: { Origin: ORIGIN, 'Content-Type': 'application/json' }, body: JSON.stringify({ code: issued.code, name: 'Fixture phone' }) };
  assert.equal((await request(f.port, '/__dapa_pair', { ...options, headers: { ...options.headers, Origin: 'https://evil.example' } })).status, 403);
  const response = await request(f.port, '/__dapa_pair', options);
  assert.equal(response.status, 200);
  const cookie = response.headers['set-cookie'][0];
  assert.match(cookie, /HttpOnly; Secure; SameSite=Strict/); assert.match(cookie, /^__Host-dapa_device=/); assert.match(cookie, /Path=\//);
  assert.equal('token' in JSON.parse(response.text), false);
  assert.equal((await request(f.port, '/__dapa_pair', options)).status, 401);
  assert.equal((await request(f.port, '/api/bootstrap', { headers: { Cookie: cookie.split(';')[0] } })).status, 200);
  assert.equal(f.received.length, 1);
});

test('paired writes require exact Origin, preserve ESPA session, strip gateway and spoof headers', async t => {
  const f = await networkFixture(t); const paired = pairDevice(f.store);
  const cookie = `${COOKIE}=${paired.token}; dapa_session=synthetic-signed-session`;
  assert.equal((await request(f.port, '/api/action', { method: 'POST', headers: { Cookie: cookie }, body: '{}' })).status, 403);
  assert.equal((await request(f.port, '/api/action', { method: 'POST', headers: { Cookie: cookie, Origin: 'https://evil.example' }, body: '{}' })).status, 403);
  const response = await request(f.port, '/api/action', { method: 'POST', headers: { Cookie: cookie, Origin: ORIGIN, Connection: 'close, X-Remove-Me', 'X-Remove-Me': 'spoof', Forwarded: 'host=evil', 'X-Forwarded-Host': 'evil', 'X-Real-IP': 'spoof', 'Tailscale-User-Login': 'spoof', 'Content-Type': 'application/json' }, body: '{"requested":"fixture"}' });
  assert.equal(response.status, 200);
  const upstream = f.received[0];
  assert.equal(upstream.headers.host, `127.0.0.1:${f.upstreamPort}`); assert.equal(upstream.headers.origin, `http://127.0.0.1:${f.upstreamPort}`);
  assert.equal(upstream.headers.cookie, 'dapa_session=synthetic-signed-session');
  for (const key of ['x-remove-me', 'forwarded', 'x-forwarded-host', 'x-real-ip', 'tailscale-user-login']) assert.equal(upstream.headers[key], undefined);
  assert.equal(upstream.body, '{"requested":"fixture"}');
  assert.equal((await request(f.port, '/', { headers: { Cookie: `${COOKIE}=${paired.token}; ${COOKIE}=${paired.token}` } })).text.includes('6 位配对码'), true);
});

test('paired HTTPS keeps the Mac-only model attachment route off the upstream', async t => {
  const { store, port, upstream, received } = await networkFixture(t);
  const device = pairDevice(store);
  const cookie = `${COOKIE}=${device.token}; better-auth.session_token=fixture-owner`;
  const options = { method: 'POST', headers: { Origin: ORIGIN, Cookie: cookie }, body: '{}' };
  const aliases = [
    '/rpc/models/local/attachPrepared',
    '/rpc/models/local/attachPrepared/?fixture=1',
    '/rpc/models/local/attach%50repared',
    '/rpc/models%2Flocal/attachPrepared',
    '/rpc//models/local//attachPrepared//',
    '/rpc/discard/../models/./local/attachPrepared',
    '/rpc/discard/%2e%2e/models/%2e/local/attachPrepared',
    '/rpc/unused%2F..%2Fmodels/local/attachPrepared',
  ];
  for (const path of aliases) {
    const denied = await request(port, path, options);
    assert.equal(denied.status, 403, path);
    assert.deepEqual(JSON.parse(denied.text), { error: 'lumi_workbench_attach_requires_mac' });
  }
  assert.deepEqual(received, []);

  let upgradeReachedUpstream = false;
  upstream.on('upgrade', (_req, socket) => { upgradeReachedUpstream = true; socket.destroy(); });
  assert.equal((await upgrade(port, cookie, ORIGIN, aliases[1])).status, 403);
  assert.equal(upgradeReachedUpstream, false);

  const neighbors = [
    '/rpc/models/local/connectPrepared',
    '/rpc/models/local/attachPrepared-suffix',
    '/rpc/models/local/status?target=/rpc/models/local/attachPrepared',
  ];
  for (const path of neighbors) assert.equal((await request(port, path, options)).status, 200, path);
  assert.deepEqual(received.map(({ path }) => path), neighbors);
});

test('rejects absolute/protocol-relative paths, encoded CRLF and invalid upstream redirects', async t => {
  const f = await networkFixture(t, (req, res) => {
    res.writeHead(302, { Location: req.url === '/unsafe' ? 'http://evil.example/path' : req.url === '/script' ? 'javascript:alert(1)' : req.url === '/external' ? 'https://auth.example.test/login' : `http://localhost:${f.upstreamPort}/done?x=1` }); res.end();
  });
  const paired = pairDevice(f.store); const headers = { Cookie: `${COOKIE}=${paired.token}` };
  for (const path of ['http://evil.example/', '//evil.example/', '/%2fexample/', '/test%0d%0aHeader:x', '/back\\slash']) assert.equal((await request(f.port, path, { headers })).status, 403);
  for (const path of ['/unsafe', '/script']) assert.equal((await request(f.port, path, { headers })).status, 502);
  assert.equal((await request(f.port, '/relative', { headers })).headers.location, `${ORIGIN}/done?x=1`);
  assert.equal((await request(f.port, '/external', { headers })).headers.location, 'https://auth.example.test/login');
});

test('upstream session cookies stay signed and become host-only Secure; gateway cookie cannot be overwritten', async t => {
  const f = await networkFixture(t, (_req, res) => {
    res.writeHead(200, { 'Set-Cookie': ['session=opaque-signed-value; Domain=localhost; Path=/; HttpOnly; SameSite=Lax', `${COOKIE}=malicious; Path=/`, 'foreign=value; Domain=evil.example; Path=/'], Connection: 'close, X-Internal-Hop', 'X-Internal-Hop': 'strip', 'Access-Control-Allow-Origin': '*', 'Clear-Site-Data': '"cookies"' }); res.end('fixture');
  });
  const paired = pairDevice(f.store); const result = await request(f.port, '/', { headers: { Cookie: `${COOKIE}=${paired.token}` } });
  assert.deepEqual(result.headers['set-cookie'], ['session=opaque-signed-value; Path=/; HttpOnly; SameSite=Lax; Secure']);
  for (const key of ['x-internal-hop', 'access-control-allow-origin', 'clear-site-data']) assert.equal(result.headers[key], undefined);
});

test('SSE streams before completion and revocation closes the open connection', async t => {
  let eventResponse;
  const f = await networkFixture(t, (_req, res) => { eventResponse = res; res.writeHead(200, { 'Content-Type': 'text/event-stream' }); res.write('data: fixture-first\n\n'); });
  const paired = pairDevice(f.store);
  const response = await new Promise((resolve, reject) => { const req = http.get({ hostname: '127.0.0.1', port: f.port, path: '/events', headers: { Host: HOST, Cookie: `${COOKIE}=${paired.token}` } }, resolve); req.on('error', reject); });
  response.on('error', () => {});
  const [first] = await bounded(once(response, 'data'));
  assert.equal(first.toString(), 'data: fixture-first\n\n'); assert.equal(eventResponse.writableEnded, false);
  const closed = new Promise(resolve => response.once('close', resolve));
  const upstreamClosed = new Promise(resolve => eventResponse.once('close', resolve));
  f.store.revoke(paired.id);
  await bounded(closed); await bounded(upstreamClosed);
});

async function upgrade(port, cookie, origin = ORIGIN, path = '/socket') {
  return new Promise((resolve, reject) => {
    const req = http.request({ hostname: '127.0.0.1', port, path, headers: { Host: HOST, Connection: 'Upgrade', Upgrade: 'websocket', 'Sec-WebSocket-Version': '13', 'Sec-WebSocket-Key': 'dGhlIHNhbXBsZSBub25jZQ==', Origin: origin, ...(cookie ? { Cookie: cookie } : {}) }, agent: false });
    req.on('upgrade', (response, socket, head) => resolve({ status: response.statusCode, socket, head }));
    req.on('response', response => { response.resume(); resolve({ status: response.statusCode }); });
    req.on('error', reject); req.end();
  });
}

test('real WebSocket handshake and masked frame relay work; Origin/pairing block and revoke closes both sides', async t => {
  const f = await networkFixture(t); let seen; let peer;
  f.upstream.on('upgrade', (req, socket, head) => {
    seen = req.headers; peer = socket;
    const accept = createHash('sha1').update(`${req.headers['sec-websocket-key']}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest('base64');
    socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
    const echo = data => {
      if (!data.length) return;
      const length = data[1] & 127; const mask = data.subarray(2, 6); const body = data.subarray(6, 6 + length).map((value, index) => value ^ mask[index % 4]);
      socket.write(Buffer.concat([Buffer.from([0x81, body.length]), body]));
    };
    socket.on('data', echo); socket.on('error', () => {}); socket.on('end', () => socket.end()); if (head.length) echo(head);
  });
  assert.equal((await bounded(upgrade(f.port))).status, 401);
  const paired = pairDevice(f.store); const cookie = `${COOKIE}=${paired.token}; session=synthetic-session`;
  assert.equal((await bounded(upgrade(f.port, cookie, 'https://evil.example'))).status, 403);
  const ws = await bounded(upgrade(f.port, cookie)); assert.equal(ws.status, 101); ws.socket.on('error', () => {});
  assert.equal(seen.cookie, 'session=synthetic-session'); assert.equal(seen.origin, `http://127.0.0.1:${f.upstreamPort}`);
  const echoed = once(ws.socket, 'data');
  const mask = Buffer.from([1, 2, 3, 4]); const payload = Buffer.from('hello').map((value, index) => value ^ mask[index % 4]);
  ws.socket.write(Buffer.concat([Buffer.from([0x81, 0x85]), mask, payload]));
  const [frame] = await bounded(echoed); assert.equal(frame.subarray(2).toString(), 'hello');
  const clientClosed = new Promise(resolve => ws.socket.once('close', resolve)); const peerClosed = new Promise(resolve => peer.once('close', resolve));
  f.store.revoke(paired.id); await bounded(clientClosed); await bounded(peerClosed);
  const replacement = pairDevice(f.store); const newCookie = `${COOKIE}=${replacement.token}`;
  const clientEnds = await bounded(upgrade(f.port, newCookie));
  const closedByClient = new Promise(resolve => peer.once('close', resolve));
  clientEnds.socket.destroy(); await bounded(closedByClient);
  const serverEnds = await bounded(upgrade(f.port, newCookie));
  serverEnds.socket.on('error', () => {});
  const closedByServer = new Promise(resolve => serverEnds.socket.once('close', resolve));
  peer.end(); await bounded(closedByServer);
});

test('native self-unpair revokes only the authenticated device and releases its workbench', async t => {
  const nativeCredential = 'b3'.repeat(32);
  let reportRevocation;
  const revoked = new Promise(resolve => { reportRevocation = resolve; });
  const nativeHost = http.createServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    reportRevocation({
      path: req.url, authorization: req.headers.authorization,
      data: JSON.parse(Buffer.concat(chunks).toString()),
    });
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end('{"ok":true}');
  });
  const nativePort = await listen(nativeHost);
  t.after(() => new Promise(resolve => nativeHost.close(resolve)));
  const fixture = await networkFixture(t, undefined, undefined, { nativePort, nativeToken: () => nativeCredential });
  fixture.upstream.on('upgrade', (req, socket) => {
    const accept = createHash('sha1').update(`${req.headers['sec-websocket-key']}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest('base64');
    socket.on('error', () => {});
    socket.on('end', () => socket.end());
    socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
  });
  const leaving = pairDevice(fixture.store, 'Leaving phone');
  const other = pairDevice(fixture.store, 'Other phone');
  const cookie = `${COOKIE}=${leaving.token}`;
  const path = '/__dapa/native/v1/unpair';
  const post = { method: 'POST', headers: { Origin: ORIGIN, Cookie: cookie } };
  assert.equal((await request(fixture.port, path, { method: 'POST', headers: { Origin: ORIGIN } })).status, 401);
  assert.equal((await request(fixture.port, path, { headers: { Cookie: cookie } })).status, 405);
  assert.equal((await request(fixture.port, path, { ...post, headers: { ...post.headers, Origin: 'https://somewhere-else.test' } })).status, 403);
  assert.equal((await request(fixture.port, path, { ...post, body: JSON.stringify({ deviceId: other.id }) })).status, 400);
  assert.equal(fixture.store.isActive(leaving.id), true);
  const view = await bounded(upgrade(fixture.port, cookie));
  const otherView = await bounded(upgrade(fixture.port, `${COOKIE}=${other.token}`));
  assert.equal(view.status, 101);
  assert.equal(otherView.status, 101);
  const closed = once(view.socket, 'close');
  const result = await request(fixture.port, path, post);
  assert.equal(result.status, 200);
  assert.deepEqual(JSON.parse(result.text), { unpaired: true });
  assert.match(result.headers['set-cookie'][0], /^__Host-dapa_device=; Path=\/; Max-Age=0;/);
  await bounded(closed);
  assert.equal(otherView.socket.destroyed, false);
  assert.deepEqual(await bounded(revoked), {
    path: '/__dapa/native/v1/workbench-device-revoked',
    authorization: `Bearer ${nativeCredential}`,
    data: { deviceId: leaving.id },
  });
  assert.equal(fixture.store.isActive(leaving.id), false);
  assert.equal(fixture.store.isActive(other.id), true);
  assert.equal((await request(fixture.port, path, post)).status, 401);
  assert.equal((await request(fixture.port, '/', { headers: { Cookie: `${COOKIE}=${other.token}` } })).status, 200);
  otherView.socket.destroy();
});

test('origin reconfiguration fails closed on an already running gateway', async t => {
  const f = await networkFixture(t);
  f.store.init('https://changed.example.test');
  assert.equal((await request(f.port)).status, 403);
  assert.equal(f.received.length, 0);
});
