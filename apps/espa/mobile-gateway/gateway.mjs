#!/usr/bin/env node
// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { execFileSync } from 'node:child_process';
import { createCipheriv, createDecipheriv, createHash, createHmac, randomBytes, X509Certificate } from 'node:crypto';
import { closeSync, constants, existsSync, fstatSync, linkSync, lstatSync, mkdtempSync, openSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import { BlockList, isIP } from 'node:net';
import { homedir, networkInterfaces } from 'node:os';
import { join, posix } from 'node:path';
import { pathToFileURL } from 'node:url';
import { checkWindowsState } from '../windows-state.mjs';
import { DEVICE_LIFETIME, openStore } from './store.mjs';
import { pairingPage } from './pairing-page.mjs';

export const COOKIE = '__Host-dapa_device';
export const LISTEN_PORT = 8768;
export const CLOUDFLARE_LISTEN_PORT = 8770;
export const NEARBY_LISTEN_PORT = 8772;
export const NEARBY_ORIGIN = 'https://dapa-nearby.invalid';
export const UPSTREAM_PORT = 5173;
export const PHONE_PATH = '/__dapa/phone-inference';
const PHONE_API_PATH = '/api/v1/dapa/phone-inference';
const PHONE_MODEL_PATH = '/api/v1/dapa/phone-model';
const MAC_ATTACH_MODEL_PATH = '/rpc/models/local/attachPrepared';
const DEVICE_PROOF_HEADER = 'x-dapa-paired-device';
const BOT_EDITOR_HEADER = 'x-dapa-native-bot-editor';
const BOT_EDITOR_PATH = '/__dapa/native/v1/paired-bot-profile';
const WORKBENCH_PATH = '/__dapa/native/v1/workbench';
const WORKBENCH_REVOKE_PATH = '/__dapa/native/v1/workbench-device-revoked';
const WORKBENCH_DISCONNECT_PATH = '/__dapa/native/v1/workbench-control-disconnected';
const RESOURCES_PATH = '/__dapa/native/v1/resources';
const UNPAIR_PATH = '/__dapa/native/v1/unpair';
const STATE = join(homedir(), 'Library/Application Support/DAPA/MobileGateway');
const hopHeaders = new Set(['connection', 'keep-alive', 'proxy-authenticate', 'proxy-authorization', 'te', 'trailer', 'transfer-encoding', 'upgrade']);
const safeMethods = new Set(['GET', 'HEAD', 'OPTIONS']);

function cleanHeaders(headers) {
  const nominated = new Set(String(headers.connection ?? '').toLowerCase().split(',').map(x => x.trim()));
  return Object.fromEntries(Object.entries(headers).filter(([key]) => !hopHeaders.has(key) && !nominated.has(key) && !/^(forwarded(?:-|$)|x-forwarded|x-real-|x-original-|x-rewrite-|x-proxy-|x-host$|x-url-scheme$|via$|tailscale-|cf-access-|cf-connecting-ip$|true-client-ip$|remote-user$|x-auth-request-|x-authenticated-user$|x-dapa-paired-device$|x-dapa-native-workbench-device$|x-dapa-native-bot-editor$)/i.test(key)));
}

function cookieParts(raw) { return typeof raw === 'string' ? raw.split(';').map(value => value.trim()).filter(Boolean) : []; }
function cookieName(value) { const index = value.indexOf('='); return index < 0 ? '' : value.slice(0, index).trim(); }
function deviceToken(raw) {
  const matches = cookieParts(raw).filter(value => cookieName(value) === COOKIE);
  return matches.length === 1 ? matches[0].slice(matches[0].indexOf('=') + 1).trim() : null;
}
function upstreamCookies(raw) { return cookieParts(raw).filter(value => ![COOKIE, 'CF_Authorization'].includes(cookieName(value))).join('; '); }

function mobileInferenceClient(req) {
  return /(?:^|\s)DAPA-Phone\/1(?:\s|$)/.test(req.headers['user-agent'] ?? '');
}

function apiPath(path) { return path === PHONE_PATH ? PHONE_API_PATH : path; }

function privateDescriptor(path, fd, maximum) {
  const info = fstatSync(fd, { bigint: true });
  if (!info.isFile() || info.size > maximum) return false;
  if (process.platform !== 'win32') return (info.mode & 0o777n) === 0o600n && info.uid === BigInt(process.getuid());
  try { checkWindowsState(path, { file: true }); } catch { return false; }
  const named = lstatSync(path, { bigint: true });
  return named.isFile() && named.dev === info.dev && named.ino === info.ino;
}

function readPhoneSecret(directory) {
  const path = join(directory, 'phone-inference.key');
  let file;
  try {
    file = openSync(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  } catch (error) {
    if (error.code === 'ENOENT') return undefined;
    throw new Error('unsafe_phone_inference_key');
  }
  try {
    if (!privateDescriptor(path, file, 80)) throw new Error('unsafe_phone_inference_key');
    const secret = readFileSync(file, 'utf8').trim();
    if (!/^[0-9a-f]{64}$/.test(secret)) throw new Error('unsafe_phone_inference_key');
    return secret;
  } finally {
    closeSync(file);
  }
}

function requestPath(raw) {
  if (typeof raw !== 'string' || raw.length > 16_384 || !raw.startsWith('/') || raw.startsWith('//') || /[\\\x00-\x20\x7f]/.test(raw) || /%0[ad]/i.test(raw)) return false;
  try {
    const decoded = decodeURIComponent(raw.split('?')[0]);
    return !decoded.startsWith('//') && !/[\\\x00-\x1f\x7f]/.test(decoded);
  } catch { return false; }
}

function isMacAttachRoute(path, origin) {
  // For the access check only. Keep the original request target for upstream routing.
  const pathname = new URL(path, origin).pathname;
  return posix.normalize(decodeURIComponent(pathname)).replace(/\/$/, '') === MAC_ATTACH_MODEL_PATH;
}

const screenPath = /^\/novnc\/session\/(view|control)\/([A-Za-z0-9_.-]+)(\/.*)$/;
const nativeScreenPrefix = '/novnc/session/';
const nativeScreenMarker = 'native.';
const controlLease = /^[A-Za-z0-9_-]{1,256}$/;

function screenCipherKey(token) {
  return createHmac('sha256', Buffer.from(token, 'hex')).update('ESPA paired workspace screen v1').digest();
}

function pairedScreenPath(path, deviceId, token, leaseId) {
  const screen = new URL(path, 'http://127.0.0.1');
  const match = screenPath.exec(screen.pathname);
  if (!match || screen.origin !== 'http://127.0.0.1' || screen.hash) throw new Error('invalid_native_screen');
  const [, policy, capability, rest] = match;
  const iv = randomBytes(12);
  const cipher = createCipheriv('aes-256-gcm', screenCipherKey(token), iv);
  cipher.setAAD(Buffer.from(`${deviceId}:${policy}`));
  if (leaseId !== undefined && (policy !== 'control' || typeof leaseId !== 'string' || !controlLease.test(leaseId))) {
    throw new Error('invalid_native_control_lease');
  }
  const plaintext = leaseId === undefined ? capability : capability + '\0' + leaseId;
  const sealed = Buffer.concat([iv, cipher.update(plaintext, 'utf8'), cipher.final(), cipher.getAuthTag()]).toString('base64url');
  const originalPrefix = `${nativeScreenPrefix}${policy}/${capability}`;
  const prefix = `${nativeScreenPrefix}${policy}/${nativeScreenMarker}${sealed}`;
  // Some noVNC assets use an absolute capability-relative socket path.
  if (screen.searchParams.get('path') === originalPrefix + '/websockify') {
    screen.searchParams.set('path', prefix + '/websockify');
  }
  return prefix + rest + screen.search;
}

function upstreamScreenPath(path, deviceId, nativeToken) {
  const match = screenPath.exec(path);
  if (!match || !match[2].startsWith(nativeScreenMarker)) return { path };
  const [, policy, wrapper, rest] = match;
  const token = nativeToken();
  if (!/^[0-9a-f]{64}$/.test(token)) return null;
  try {
    const encoded = wrapper.slice(nativeScreenMarker.length);
    const bytes = Buffer.from(encoded, 'base64url');
    if (bytes.length < 29 || bytes.toString('base64url') !== encoded) return null;
    const decipher = createDecipheriv('aes-256-gcm', screenCipherKey(token), bytes.subarray(0, 12));
    decipher.setAAD(Buffer.from(`${deviceId}:${policy}`));
    decipher.setAuthTag(bytes.subarray(-16));
    const plaintext = Buffer.concat([decipher.update(bytes.subarray(12, -16)), decipher.final()]).toString('utf8');
    const [capability, leaseId, extra] = plaintext.split('\0');
    if (!/^[0-9]+\.[A-Za-z0-9_-]+$/.test(capability)) return null;
    if (extra !== undefined ||
        (leaseId !== undefined && (policy !== 'control' || !controlLease.test(leaseId)))) return null;
    return { path: `${nativeScreenPrefix}${policy}/${capability}${rest}`, leaseId };
  } catch {
    return null;
  }
}

async function rewriteWorkbenchResponse(response, headers, deviceId, token) {
  const size = Number(headers['content-length']);
  if (response.statusCode !== 200 || !Number.isSafeInteger(size) || size < 1 || size > 16_384) return;
  const chunks = [];
  for await (const chunk of response) chunks.push(chunk);
  const data = Buffer.concat(chunks);
  const parsed = JSON.parse(data);
  if (typeof parsed.result?.url === 'string' && parsed.result.url.startsWith(nativeScreenPrefix)) {
    parsed.result.url = pairedScreenPath(parsed.result.url, deviceId, token, parsed.result.controlLeaseId);
    delete parsed.result.controlLeaseId;
    const updated = Buffer.from(JSON.stringify(parsed));
    headers['content-length'] = updated.length;
    return updated;
  }
  return data;
}

function responseCookies(values, publicHost) {
  return (Array.isArray(values) ? values : values ? [values] : []).flatMap(value => {
    const parts = value.split(';').map(part => part.trim());
    if (cookieName(parts[0]) === COOKIE) return [];
    const domain = parts.find(part => /^domain=/i.test(part));
    if (domain && !['localhost', '127.0.0.1', publicHost].includes(domain.slice(7).replace(/^\./, '').toLowerCase())) return [];
    const kept = parts.filter(part => !/^domain=/i.test(part));
    if (!kept.some(part => /^secure$/i.test(part))) kept.push('Secure');
    return [kept.join('; ')];
  });
}

function locationHeader(value, origin, upstreamPort) {
  if (typeof value !== 'string' || /[\x00-\x1f\x7f]/.test(value)) throw new Error('unsafe_upstream_redirect');
  const upstream = `http://127.0.0.1:${upstreamPort}`;
  const target = new URL(value, upstream);
  if ([upstream, `http://localhost:${upstreamPort}`].includes(target.origin)) return `${origin}${target.pathname}${target.search}${target.hash}`;
  if (target.protocol !== 'https:' || target.username || target.password) throw new Error('unsafe_upstream_redirect');
  return target.href;
}

function outgoingHeaders(headers, origin, upstreamPort) {
  const out = cleanHeaders(headers);
  out['cache-control'] = 'private, no-store';
  delete out['access-control-allow-origin'];
  delete out['access-control-allow-credentials'];
  delete out['clear-site-data'];
  // Refresh can redirect too; upstream HTTP Location remains the only redirect mechanism.
  delete out.refresh;
  if (out.location) out.location = locationHeader(out.location, origin, upstreamPort);
  if (out['set-cookie']) {
    out['set-cookie'] = responseCookies(out['set-cookie'], new URL(origin).hostname);
    if (!out['set-cookie'].length) delete out['set-cookie'];
  }
  return out;
}

function reply(res, status, body, headers = {}) {
  const data = Buffer.from(JSON.stringify(body));
  res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8', 'Content-Length': data.length, 'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff', ...headers });
  res.end(data);
}
function rejectUpgrade(socket, status = 401) {
  if (!socket.destroyed) socket.end(`HTTP/1.1 ${status} ${http.STATUS_CODES[status]}\r\nConnection: close\r\nContent-Length: 0\r\nCache-Control: no-store\r\n\r\n`, () => socket.destroy());
}

export function nearbyPeer(value, interfaces) {
  if (!value) return false;
  const address = value.split('%')[0];
  const version = isIP(address);
  if (!version) return false;
  const allowed = new BlockList();
  allowed.addSubnet('127.0.0.0', 8, 'ipv4');
  allowed.addAddress('::1', 'ipv6');
  allowed.addSubnet('100.64.0.0', 10, 'ipv4');
  allowed.addSubnet('fd7a:115c:a1e0::', 48, 'ipv6');
  for (const item of Object.values(interfaces ?? networkInterfaces()).flat()) {
    if (!item?.cidr || item.internal) continue;
    const [ip, bits] = item.cidr.split('/');
    const prefix = Number(bits);
    if (prefix > 0) allowed.addSubnet(ip.split('%')[0], prefix, item.family.toLowerCase());
  }
  return allowed.check(address, `ipv${version}`);
}

export function nearbyIdentity(directory, create = false) {
  const path = join(directory, 'nearby-identity.json');
  if (create && !lstatSync(path, { throwIfNoEntry: false })) {
    const temporary = mkdtempSync(join(directory, '.nearby-identity-'));
    try {
      const certPath = join(temporary, 'cert.pem');
      const keyPath = join(temporary, 'key.pem');
      const candidate = join(temporary, 'identity.json');
      const bundled = process.platform === 'win32' && process.env.ProgramFiles && join(process.env.ProgramFiles, 'Git/usr/bin/openssl.exe');
      const openssl = process.platform !== 'win32' ? '/usr/bin/openssl' : bundled && existsSync(bundled) ? bundled : 'openssl.exe';
      execFileSync(openssl, ['req', '-x509', '-newkey', 'rsa:2048',
        '-sha256', '-nodes', '-days', '3650', '-subj', '/CN=ESPA Nearby', '-keyout', keyPath, '-out', certPath],
      { timeout: 5000, stdio: 'ignore', windowsHide: true });
      const data = { key: readFileSync(keyPath, 'utf8'), cert: readFileSync(certPath, 'utf8') };
      writeFileSync(candidate, JSON.stringify(data), { mode: 0o600, flag: 'wx' });
      // Publish both PEM values together and keep the first identity if two managers race.
      try { linkSync(candidate, path); } catch (error) { if (error.code !== 'EEXIST') throw error; }
    } finally {
      rmSync(temporary, { recursive: true, force: true });
    }
  }
  const file = openSync(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  try {
    if (!privateDescriptor(path, file, 8192)) throw new Error('unsafe_nearby_identity');
    const { key, cert } = JSON.parse(readFileSync(file, 'utf8'));
    if (typeof key !== 'string' || typeof cert !== 'string') throw new Error('unsafe_nearby_identity');
    const leaf = new X509Certificate(cert);
    return { key, cert, fingerprint: createHash('sha256').update(leaf.raw).digest('hex') };
  } finally {
    closeSync(file);
  }
}

// Port injection is for isolated tests only. The production CLI never accepts a proxy target.
export function createGateway({ store, upstreamPort = UPSTREAM_PORT, nativePort = 8771, nativeToken = () => readFileSync(join(STATE, '../NativeHost/token'), 'utf8').trim(), revocationInterval = 1000, phoneSecret = process.env.DAPA_PHONE_INFERENCE_SECRET, nearbyTLS }) {
  const config = store.config();
  if (!config) throw new Error('gateway_not_configured');
  const origin = config.origin;
  const publicURL = new URL(origin);
  const inferenceKey = phoneSecret && /^[0-9a-f]{64}$/.test(phoneSecret) ? Buffer.from(phoneSecret, 'hex') : null;
  const resources = new Set();
  const workbenchDevices = new Set();
  const revoking = new Set();
  const controlSockets = new Map();

  async function releaseWorkbenchControl(deviceId, leaseId) {
    const token = nativeToken();
    if (!/^[0-9a-f]{64}$/.test(token)) return false;
    const route = leaseId === undefined ? WORKBENCH_REVOKE_PATH : WORKBENCH_DISCONNECT_PATH;
    const response = await fetch(`http://127.0.0.1:${nativePort}${route}`, {
      method: 'POST', redirect: 'error', signal: AbortSignal.timeout(3_000),
      headers: { authorization: 'Bearer ' + token, 'content-type': 'application/json' },
      body: JSON.stringify({ deviceId, leaseId }),
    });
    await response.body?.cancel();
    return response.ok || response.status === 404;
  }
  function scheduleWorkbenchRevocation(deviceId) {
    if (revoking.has(deviceId)) return;
    revoking.add(deviceId);
    void releaseWorkbenchControl(deviceId)
      .then(released => { if (released) workbenchDevices.delete(deviceId); })
      .catch(() => {})
      .finally(() => revoking.delete(deviceId));
  }
  function trackInteractiveSocket(deviceId, leaseId) {
    const key = `${deviceId}:${leaseId}`;
    controlSockets.set(key, (controlSockets.get(key) ?? 0) + 1);
    return () => {
      const remaining = controlSockets.get(key) - 1;
      if (remaining > 0) {
        controlSockets.set(key, remaining);
        return;
      }
      controlSockets.delete(key);
      void releaseWorkbenchControl(deviceId, leaseId).catch(() => {});
    };
  }
  const track = (id, close, needsBotEditor = false) => { const item = { id, close, needsBotEditor }; resources.add(item); return () => resources.delete(item); };
  function validRequest(req, upgrade = false) {
    if (store.config()?.origin !== origin) return false;
    if (!requestPath(req.url)) return false;
    try {
      if (nearbyTLS) {
        if (upgrade || !nearbyPeer(req.socket.remoteAddress) ||
            !/^(?:[a-z0-9.-]+|\[[a-f0-9:.]+(?:%25[a-z0-9_-]{1,15})?\])(?::\d+)?$/i.test(req.headers.host ?? '')) return false;
        if (req.headers.origin !== origin) return false;
      } else if (new URL(`https://${req.headers.host}`).host !== publicURL.host || !/^[a-z0-9.-]+(?::\d+)?$/i.test(req.headers.host ?? '')) return false;
    }
    catch { return false; }
    if (req.headers.origin !== undefined && req.headers.origin !== origin) return false;
    if ((upgrade || !safeMethods.has(req.method)) && req.headers.origin !== origin) return false;
    if (req.headers['sec-fetch-site'] && !['same-origin', 'none'].includes(req.headers['sec-fetch-site'])) return false;
    return true;
  }
  function incomingHeaders(req, device, upgrade = false) {
    const headers = cleanHeaders(req.headers);
    headers.host = `127.0.0.1:${upstreamPort}`;
    if (headers.origin !== undefined || !safeMethods.has(req.method) || upgrade) headers.origin = `http://127.0.0.1:${upstreamPort}`;
    const cookies = upstreamCookies(headers.cookie);
    if (cookies) headers.cookie = cookies; else delete headers.cookie;
    const pathname = req.url.split('?')[0];
    if (inferenceKey && mobileInferenceClient(req) && [PHONE_PATH, '/rpc/threads/send'].includes(pathname)) {
      const timestamp = Date.now();
      const signed = createHmac('sha256', inferenceKey).update(`dapa-device-v1\n${req.method}\n${apiPath(pathname)}\n${device.id}\n${timestamp}`).digest('hex');
      headers[DEVICE_PROOF_HEADER] = `${device.id}.${timestamp}.${signed}`;
    }
    if (upgrade) { headers.connection = 'Upgrade'; headers.upgrade = 'websocket'; }
    return headers;
  }
  async function pair(req, res) {
    if (req.method !== 'POST' || String(req.headers['content-type']).split(';')[0] !== 'application/json') return reply(res, 415, { error: 'json_post_required' });
    const chunks = []; let size = 0;
    try {
      for await (const chunk of req) {
        size += chunk.length;
        if (size > 4096) { reply(res, 413, { error: 'request_too_large' }, { Connection: 'close' }); return; }
        chunks.push(chunk);
      }
      const input = JSON.parse(Buffer.concat(chunks).toString('utf8'));
      if (!input || Array.isArray(input) || Object.keys(input).some(key => !['code', 'name'].includes(key)) || typeof input.code !== 'string' || input.code.length > 64 || (input.name !== undefined && (typeof input.name !== 'string' || input.name.length > 60 || /[\x00-\x1f\x7f]/.test(input.name)))) return reply(res, 400, { error: 'invalid_pairing_request' });
      const paired = store.pair(input.code, input.name?.trim() || '手机设备', req.socket.remoteAddress ?? 'local-proxy');
      if (paired.error) return reply(res, paired.retryAfter ? 429 : 401, { error: paired.error, ...(paired.retryAfter ? { retryAfter: paired.retryAfter } : {}) }, paired.retryAfter ? { 'Retry-After': String(paired.retryAfter) } : {});
      reply(res, 200, { paired: true, expiresAt: paired.expiresAt }, { 'Set-Cookie': `${COOKIE}=${paired.token}; Path=/; Max-Age=${DEVICE_LIFETIME / 1000}; HttpOnly; Secure; SameSite=Strict` });
    } catch {
      if (!res.headersSent) reply(res, 400, { error: 'invalid_pairing_request' });
    }
  }
  const handleRequest = async (req, res) => {
    try {
      if (!validRequest(req)) return reply(res, 403, { error: 'request_origin_or_path_rejected' });
      if (nearbyTLS) {
        if (req.method === 'GET' && req.url === '/__dapa_native_probe') return reply(res, 200, { protocol: 'nearby-1' });
        if (req.url !== '/__dapa_pair' && !req.url.startsWith('/__dapa/native/v1/')) {
          return reply(res, 404, { error: 'native_route_unavailable' });
        }
      }
      if (req.url === '/__dapa_pair') return await pair(req, res);
      const device = store.authenticate(deviceToken(req.headers.cookie));
      if (!device) {
        if (['GET', 'HEAD'].includes(req.method) && req.url === '/') {
          const nonce = randomBytes(18).toString('base64');
          const page = Buffer.from(pairingPage(nonce));
          res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8', 'Content-Length': page.length, 'Cache-Control': 'no-store', 'Referrer-Policy': 'no-referrer', 'X-Content-Type-Options': 'nosniff', 'Content-Security-Policy': `default-src 'none'; script-src 'nonce-${nonce}'; style-src 'nonce-${nonce}'; connect-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'` });
          return res.end(req.method === 'HEAD' ? undefined : page);
        }
        // The Mac pairing controls can identify this native gateway while the legacy
        // Docker workbench is stopped. No private roster data is returned.
        const headers = req.method === 'GET' && req.url === '/__dapa/native/v1/catalog'
          ? { 'X-DAPA-Native-Protocol': '1' } : {};
        return reply(res, 401, { error: 'device_pairing_required' }, headers);
      }
      if (req.url === UNPAIR_PATH) {
        if (req.method !== 'POST') return reply(res, 405, { error: 'method_not_allowed' }, { Allow: 'POST' });
        if (req.headers['transfer-encoding'] !== undefined || (req.headers['content-length'] ?? '0') !== '0') {
          return reply(res, 400, { error: 'unpair_body_not_allowed' }, { Connection: 'close' });
        }
        store.revoke(device.id);
        for (const item of resources) if (item.id === device.id) item.close();
        workbenchDevices.add(device.id);
        scheduleWorkbenchRevocation(device.id);
        return reply(res, 200, { unpaired: true }, {
          'Set-Cookie': `${COOKIE}=; Path=/; Max-Age=0; HttpOnly; Secure; SameSite=Strict`,
        });
      }
      if (req.method === 'CONNECT' || req.method === 'TRACE') return reply(res, 405, { error: 'method_not_allowed' });
      if (isMacAttachRoute(req.url, origin)) return reply(res, 403, { error: 'lumi_workbench_attach_requires_mac' });
      if (req.url === PHONE_PATH && (!inferenceKey || !mobileInferenceClient(req) || req.method !== 'GET')) return reply(res, 404, { error: 'unavailable' });
      if (req.url.startsWith(PHONE_MODEL_PATH)) return reply(res, 404, { error: 'unavailable' });
      const native = req.url.startsWith('/__dapa/native/');
      const catalog = req.url === '/__dapa/native/v1/catalog' && req.method === 'GET';
      const editBot = req.url === BOT_EDITOR_PATH && req.method === 'POST';
      const workbench = req.url === WORKBENCH_PATH && req.method === 'POST';
      const resourceRequest = req.url === RESOURCES_PATH && req.method === 'GET';
      const canEditWorkbench = workbench && store.canEditBots(device.id);
      let headers;
      let token;
      if (native) {
        const chat = req.url === '/__dapa/native/v1/chat' && req.method === 'POST';
        if (!catalog && !chat && !editBot && !workbench && !resourceRequest) return reply(res, 404, { error: 'native_route_unavailable' });
        if (editBot && !store.canEditBots(device.id)) return reply(res, 403, { error: 'bot_editor_not_allowed' });
        // The paired Mac owner shares their native roster. Forward only protocol headers.
        // Workbench cookies, caller-supplied bearer credentials and client identities stay here.
        token = nativeToken();
        if (!/^[0-9a-f]{64}$/.test(token)) return reply(res, 503, { error: 'native_host_unavailable' });
        headers = { authorization: 'Bearer ' + token };
        if (catalog) {
          const validator = req.headers['if-none-match'];
          if (typeof validator === 'string' && /^W\/"[a-f0-9]{64}"$/.test(validator)) headers['if-none-match'] = validator;
          const encoding = req.headers['accept-encoding'];
          if (typeof encoding === 'string' && encoding.length <= 128) headers['accept-encoding'] = encoding;
        }
        if (chat || editBot || workbench) headers['content-type'] = req.headers['content-type'] ?? '';
        if (workbench) {
          workbenchDevices.add(device.id);
          headers['x-dapa-native-workbench-device'] = device.id;
          if (canEditWorkbench) headers[BOT_EDITOR_HEADER] = '1';
        }
      } else {
        headers = incomingHeaders(req, device);
      }
      const target = upstreamScreenPath(apiPath(req.url), device.id, nativeToken);
      if (target === null) return reply(res, 403, { error: 'screen_device_mismatch' });
      const upstream = http.request({ hostname: '127.0.0.1', port: native ? nativePort : upstreamPort,
        path: target.path, method: req.method, headers, agent: false });
      const untrack = track(device.id, () => { upstream.destroy(); res.destroy(); }, editBot || canEditWorkbench);
      res.once('close', () => { untrack(); if (!res.writableFinished) upstream.destroy(); });
      req.once('aborted', () => upstream.destroy());
      req.on('error', () => { upstream.destroy(); res.destroy(); });
      upstream.on('error', () => { if (!res.headersSent) reply(res, 502, { error: 'dapa_unavailable' }); else res.destroy(); });
      upstream.on('response', async incoming => {
        try {
          const response = outgoingHeaders(incoming.headers, origin, upstreamPort);
          delete response[BOT_EDITOR_HEADER];
          if (catalog && [200, 304].includes(incoming.statusCode) && store.canEditBots(device.id)) response[BOT_EDITOR_HEADER] = '1';
          const data = workbench ? await rewriteWorkbenchResponse(incoming, response, device.id, token) : undefined;
          if (res.destroyed) return;
          res.writeHead(incoming.statusCode ?? 502, response);
          if (data) return res.end(data);
        }
        catch { incoming.destroy(); if (!res.destroyed) return reply(res, 502, { error: 'unsafe_upstream_response' }); }
        incoming.on('error', () => res.destroy());
        incoming.pipe(res);
      });
      req.pipe(upstream);
    } catch { if (!res.headersSent) reply(res, 503, { error: 'gateway_unavailable' }); else res.destroy(); }
  };
  const server = nearbyTLS
    ? https.createServer({ ...nearbyTLS, maxHeaderSize: 16_384, minVersion: 'TLSv1.2' }, handleRequest)
    : http.createServer({ maxHeaderSize: 16_384 }, handleRequest);
  if (nearbyTLS) {
    server.prependListener('connection', socket => { if (!nearbyPeer(socket.remoteAddress)) socket.destroy(); });
  }
  server.headersTimeout = 15_000;
  server.requestTimeout = 120_000;
  server.maxHeadersCount = 100;
  server.on('clientError', (_error, socket) => rejectUpgrade(socket, 400));
  server.on('connect', (_req, socket) => rejectUpgrade(socket, 405));
  server.on('upgrade', (req, socket, head) => {
    socket.on('error', () => socket.destroy());
    try {
      if (!validRequest(req, true)) return rejectUpgrade(socket, 403);
      const device = store.authenticate(deviceToken(req.headers.cookie));
      if (!device) return rejectUpgrade(socket);
      if (isMacAttachRoute(req.url, origin)) return rejectUpgrade(socket, 403);
      if (req.url === PHONE_PATH && (!inferenceKey || !mobileInferenceClient(req))) return rejectUpgrade(socket, 404);
      const key = req.headers['sec-websocket-key'];
      if (req.method !== 'GET' || String(req.headers.upgrade).toLowerCase() !== 'websocket' || req.headers['sec-websocket-version'] !== '13' || typeof key !== 'string' || !/^[A-Za-z0-9+/]{22}==$/.test(key) || Buffer.from(key, 'base64').length !== 16) return rejectUpgrade(socket, 400);
      const target = upstreamScreenPath(apiPath(req.url), device.id, nativeToken);
      if (target === null) return rejectUpgrade(socket, 403);
      let peer;
      let disconnectControl;
      const upstream = http.request({ hostname: '127.0.0.1', port: upstreamPort, path: target.path, method: 'GET', headers: incomingHeaders(req, device, true), agent: false });
      const close = () => { upstream.destroy(); peer?.destroy(); socket.destroy(); };
      const untrack = track(device.id, close);
      const timer = setTimeout(() => { rejectUpgrade(socket, 504); upstream.destroy(); }, 10_000);
      socket.on('error', close);
      socket.once('end', close);
      socket.once('close', () => { clearTimeout(timer); untrack(); disconnectControl?.(); upstream.destroy(); peer?.destroy(); });
      upstream.on('error', () => { clearTimeout(timer); rejectUpgrade(socket, 502); });
      upstream.on('response', response => { response.resume(); clearTimeout(timer); rejectUpgrade(socket, 502); });
      upstream.on('upgrade', (response, remote, upstreamHead) => {
        peer = remote;
        clearTimeout(timer);
        const expected = createHash('sha1').update(`${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest('base64');
        if (response.statusCode !== 101 || response.headers['sec-websocket-accept'] !== expected || String(response.headers.upgrade).toLowerCase() !== 'websocket') { rejectUpgrade(socket, 502); remote.destroy(); return; }
        let headers;
        try { headers = outgoingHeaders(response.headers, origin, upstreamPort); }
        catch { rejectUpgrade(socket, 502); remote.destroy(); return; }
        if (socket.destroyed) { remote.destroy(); return; }
        if (target.leaseId !== undefined) disconnectControl = trackInteractiveSocket(device.id, target.leaseId);
        headers.connection = 'Upgrade'; headers.upgrade = 'websocket';
        const lines = Object.entries(headers).flatMap(([name, value]) => (Array.isArray(value) ? value : [value]).map(item => `${name}: ${item}\r\n`)).join('');
        socket.write(`HTTP/1.1 101 Switching Protocols\r\n${lines}\r\n`);
        remote.on('error', close); remote.once('end', close); remote.once('close', () => socket.destroy());
        if (head.length) remote.write(head);
        if (upstreamHead.length) socket.write(upstreamHead);
        socket.pipe(remote); remote.pipe(socket);
      });
      upstream.end();
    } catch { rejectUpgrade(socket, 503); }
  });
  const monitor = setInterval(() => {
    for (const item of resources) {
      try { if (store.config()?.origin !== origin || !(item.needsBotEditor ? store.canEditBots(item.id) : store.isActive(item.id))) item.close(); }
      catch { item.close(); }
    }
    for (const deviceId of workbenchDevices) {
      if (revoking.has(deviceId)) continue;
      try { if (store.config()?.origin === origin && store.isActive(deviceId)) continue; }
      catch { /* Device state is unavailable. Release its control. */ }
      scheduleWorkbenchRevocation(deviceId);
    }
  }, revocationInterval).unref();
  return {
    server,
    async close() { clearInterval(monitor); for (const item of resources) item.close(); server.closeAllConnections(); await new Promise(resolve => server.close(resolve)); },
  };
}

export async function cli(args, { directory, profile = process.env.DAPA_GATEWAY_PROFILE, output = value => console.log(JSON.stringify(value)) } = {}) {
  if (profile && !['tailscale', 'cloudflare', 'nearby'].includes(profile)) throw new Error('invalid_gateway_profile');
  const nearby = profile === 'nearby';
  const port = nearby ? NEARBY_LISTEN_PORT : profile === 'cloudflare' ? CLOUDFLARE_LISTEN_PORT : LISTEN_PORT;
  const state = directory ?? (nearby ? join(STATE, 'Nearby') : profile === 'cloudflare' ? join(STATE, 'Cloudflare') : STATE);
  const [command, ...options] = args;
  const editorCommand = command === 'allow-bot-editor' || command === 'deny-bot-editor';
  const valid = (!nearby && command === 'init' && options.length === 2 && options[0] === '--origin') ||
    ((command === 'revoke' || editorCommand) && options.length === 2 && options[0] === '--id') ||
    ((['serve', 'status', 'pair', 'devices'].includes(command) || nearby && command === 'init-nearby') && options.length === 0);
  if (!valid) throw new Error('usage_init_serve_status_pair_devices_revoke');
  if (process.platform === 'win32') checkWindowsState(state);
  const store = openStore(state);
  if (command === 'serve') {
    let gateway;
    const address = nearby ? '::' : '127.0.0.1';
    try {
      gateway = createGateway({ store, phoneSecret: nearby ? '' : readPhoneSecret(state),
        nearbyTLS: nearby ? nearbyIdentity(state) : undefined });
      await new Promise((resolve, reject) => {
        gateway.server.once('error', reject);
        gateway.server.listen(port, address, resolve);
      });
    }
    catch (error) { await gateway?.close(); store.close(); throw error; }
    output({ event: 'mobile_gateway_listening', address: nearby ? `[::]:${port}` : `127.0.0.1:${port}` });
    let stopping = false;
    const stop = async () => { if (stopping) return; stopping = true; await gateway.close(); store.close(); process.exit(0); };
    process.once('SIGTERM', stop); process.once('SIGINT', stop);
    return;
  }
  try {
    if (nearby && command === 'init-nearby') {
      const { fingerprint } = nearbyIdentity(state, true);
      output({ ...store.init(NEARBY_ORIGIN), fingerprint });
    } else if (nearby && command === 'status') {
      const status = store.status();
      output({ ...status, fingerprint: status.configured ? nearbyIdentity(state).fingerprint : null });
    } else {
      output(command === 'init' ? store.init(options[1]) : command === 'status' ? store.status() : command === 'pair' ? store.issue() : command === 'devices' ? store.devices()
        : editorCommand ? store.setBotEditor(options[1], command === 'allow-bot-editor') : store.revoke(options[1]));
    }
  }
  finally { store.close(); }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  cli(process.argv.slice(2)).catch(error => {
    const known = new Set(['invalid_https_origin', 'active_devices_prevent_origin_change', 'gateway_not_configured', 'invalid_device_id', 'device_not_active', 'unsafe_state_file', 'unsafe_state_directory', 'invalid_config', 'invalid_gateway_profile', 'unsafe_phone_inference_key', 'unsafe_nearby_identity', 'usage_init_serve_status_pair_devices_revoke']);
    console.error(JSON.stringify({ error: known.has(error.message) ? error.message : 'gateway_command_failed' }));
    process.exitCode = 1;
  });
}
