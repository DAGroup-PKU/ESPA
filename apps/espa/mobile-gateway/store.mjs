// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { createHash, randomBytes, randomInt, randomUUID, timingSafeEqual } from 'node:crypto';
import { chmodSync, existsSync, lstatSync, mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';

export const DEVICE_LIFETIME = 30 * 24 * 60 * 60 * 1000;
export const CODE_LIFETIME = 2 * 60 * 1000;
const FAILURE_WINDOW = 10 * 60 * 1000;
const hash = value => createHash('sha256').update(value).digest('hex');

export function canonicalOrigin(value) {
  if (typeof value !== 'string' || value.length > 300 || /[\s\x00-\x1f\x7f]/.test(value)) throw new Error('invalid_https_origin');
  const url = new URL(value);
  if (url.protocol !== 'https:' || url.username || url.password || url.search || url.hash || url.pathname !== '/' || !/^[a-z0-9.-]+$/.test(url.hostname)) throw new Error('invalid_https_origin');
  return url.origin;
}

function privateFile(path) {
  if (existsSync(path) && (!lstatSync(path).isFile() || lstatSync(path).isSymbolicLink())) throw new Error('unsafe_state_file');
  if (existsSync(path)) chmodSync(path, 0o600);
}

export function openStore(directory, now = Date.now) {
  process.umask(0o077);
  if (existsSync(directory) && (!lstatSync(directory).isDirectory() || lstatSync(directory).isSymbolicLink())) throw new Error('unsafe_state_directory');
  mkdirSync(directory, { recursive: true, mode: 0o700 });
  chmodSync(directory, 0o700);
  const configPath = join(directory, 'config.json');
  const dbPath = join(directory, 'devices.sqlite3');
  for (const path of [configPath, dbPath, `${dbPath}-wal`, `${dbPath}-shm`]) privateFile(path);
  const db = new DatabaseSync(dbPath, { timeout: 3000, allowExtension: false, defensive: true });
  db.exec(`PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;
    CREATE TABLE IF NOT EXISTS pairing (slot INTEGER PRIMARY KEY CHECK(slot=1), salt TEXT NOT NULL, digest TEXT NOT NULL, expires INTEGER NOT NULL, failures INTEGER NOT NULL);
    CREATE TABLE IF NOT EXISTS devices (id TEXT PRIMARY KEY, digest TEXT UNIQUE NOT NULL, name TEXT NOT NULL, created INTEGER NOT NULL, seen INTEGER NOT NULL, expires INTEGER NOT NULL, revoked INTEGER);
    CREATE TABLE IF NOT EXISTS bot_editor_devices (id TEXT PRIMARY KEY REFERENCES devices(id));
    CREATE TABLE IF NOT EXISTS failures (at INTEGER NOT NULL, source TEXT NOT NULL);`);
  for (const path of [dbPath, `${dbPath}-wal`, `${dbPath}-shm`]) privateFile(path);
  const transaction = work => {
    db.exec('BEGIN IMMEDIATE');
    try { const result = work(); db.exec('COMMIT'); return result; }
    catch (error) { db.exec('ROLLBACK'); throw error; }
  };
  function config() {
    if (!existsSync(configPath)) return null;
    privateFile(configPath);
    if (lstatSync(configPath).size > 4096) throw new Error('invalid_config');
    const parsed = JSON.parse(readFileSync(configPath, 'utf8'));
    if (!parsed || Object.keys(parsed).join(',') !== 'origin') throw new Error('invalid_config');
    return { origin: canonicalOrigin(parsed.origin) };
  }
  const activeCount = () => db.prepare('SELECT count(*) AS count FROM devices WHERE revoked IS NULL AND expires>?').get(now()).count;
  function cooldown(source) {
    const time = now();
    db.prepare('DELETE FROM failures WHERE at<=?').run(time - FAILURE_WINDOW);
    const global = db.prepare('SELECT count(*) AS count, min(at) AS oldest FROM failures').get();
    if (global.count >= 10) return Math.max(1, Math.ceil((global.oldest + FAILURE_WINDOW - time) / 1000));
    if (source) {
      const local = db.prepare('SELECT count(*) AS count, min(at) AS oldest FROM failures WHERE source=? AND at>?').get(hash(source), time - 60_000);
      if (local.count >= 5) return Math.max(1, Math.ceil((local.oldest + 60_000 - time) / 1000));
    }
    return 0;
  }
  return {
    config,
    init(origin) {
      const normalized = canonicalOrigin(origin);
      return transaction(() => {
        const current = config();
        if (current && current.origin !== normalized && activeCount()) throw new Error('active_devices_prevent_origin_change');
        const temporary = `${configPath}.${randomBytes(6).toString('hex')}.tmp`;
        writeFileSync(temporary, JSON.stringify({ origin: normalized }) + '\n', { mode: 0o600, flag: 'wx' });
        renameSync(temporary, configPath);
        if (current && current.origin !== normalized) db.exec('DELETE FROM pairing');
        return { configured: true, origin: normalized };
      });
    },
    status() {
      const saved = config();
      const pending = db.prepare('SELECT expires, failures FROM pairing WHERE slot=1').get();
      return { configured: Boolean(saved), origin: saved?.origin ?? null, activeDevices: activeCount(), pairingExpiresAt: pending && pending.expires > now() && pending.failures < 5 ? pending.expires : null, retryAfter: cooldown() };
    },
    issue() {
      if (!config()) throw new Error('gateway_not_configured');
      return transaction(() => {
        const retryAfter = cooldown();
        if (retryAfter) return { error: 'pairing_rate_limited', retryAfter };
        if (activeCount() >= 50) return { error: 'device_limit_reached' };
        const code = String(randomInt(1_000_000)).padStart(6, '0');
        const salt = randomBytes(24).toString('hex');
        const expiresAt = now() + CODE_LIFETIME;
        db.prepare('INSERT OR REPLACE INTO pairing VALUES (1,?,?,?,0)').run(salt, hash(`${salt}:${code}`), expiresAt);
        // The plaintext exists only in this explicit CLI response, never in storage or status.
        return { code, expiresAt };
      });
    },
    pair(code, name, source) {
      return transaction(() => {
        const retryAfter = cooldown(source);
        if (retryAfter) return { error: 'pairing_rate_limited', retryAfter };
        const pending = db.prepare('SELECT * FROM pairing WHERE slot=1').get();
        const candidate = hash(`${pending?.salt ?? 'no-active-code'}:${typeof code === 'string' ? code : ''}`);
        const expected = pending?.digest ?? '0'.repeat(64);
        const equal = timingSafeEqual(Buffer.from(candidate, 'hex'), Buffer.from(expected, 'hex'));
        const valid = /^[0-9]{6}$/.test(code ?? '') && equal && pending && pending.expires > now() && pending.failures < 5;
        if (!valid) {
          db.prepare('INSERT INTO failures VALUES (?,?)').run(now(), hash(source));
          db.prepare('UPDATE pairing SET failures=failures+1 WHERE slot=1').run();
          return { error: 'invalid_or_expired_code' };
        }
        if (activeCount() >= 50) return { error: 'device_limit_reached' };
        const token = randomBytes(32).toString('base64url');
        const id = randomUUID();
        const createdAt = now();
        const expiresAt = createdAt + DEVICE_LIFETIME;
        db.prepare('INSERT INTO devices VALUES (?,?,?,?,?,?,NULL)').run(id, hash(token), name, createdAt, createdAt, expiresAt);
        db.exec('DELETE FROM pairing');
        return { token, id, expiresAt };
      });
    },
    authenticate(token) {
      if (typeof token !== 'string' || !/^[A-Za-z0-9_-]{43}$/.test(token)) return null;
      const device = db.prepare('SELECT id, seen, expires FROM devices WHERE digest=? AND revoked IS NULL AND expires>?').get(hash(token), now());
      if (!device) return null;
      if (device.seen < now() - 60_000) db.prepare('UPDATE devices SET seen=? WHERE id=?').run(now(), device.id);
      return { id: device.id, expiresAt: device.expires };
    },
    isActive(id) { return Boolean(db.prepare('SELECT 1 FROM devices WHERE id=? AND revoked IS NULL AND expires>?').get(id, now())); },
    canEditBots(id) {
      return Boolean(db.prepare('SELECT 1 FROM bot_editor_devices JOIN devices USING(id) WHERE id=? AND revoked IS NULL AND expires>?').get(id, now()));
    },
    setBotEditor(id, allowed) {
      if (!/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/.test(id ?? '') || typeof allowed !== 'boolean') throw new Error('invalid_device_id');
      return transaction(() => {
        if (!db.prepare('SELECT 1 FROM devices WHERE id=? AND revoked IS NULL AND expires>?').get(id, now())) throw new Error('device_not_active');
        if (allowed) db.prepare('INSERT OR IGNORE INTO bot_editor_devices VALUES (?)').run(id);
        else db.prepare('DELETE FROM bot_editor_devices WHERE id=?').run(id);
        return { botEditor: allowed };
      });
    },
    devices() {
      const rows = db.prepare(`SELECT id,name,created AS createdAt,seen AS lastSeenAt,expires AS expiresAt,revoked AS revokedAt,
        revoked IS NULL AND expires>? AND EXISTS(SELECT 1 FROM bot_editor_devices WHERE bot_editor_devices.id=devices.id) AS botEditor
        FROM devices ORDER BY created DESC`).all(now());
      return { devices: rows.map(row => ({ ...row, botEditor: Boolean(row.botEditor) })) };
    },
    revoke(id) {
      if (id !== 'all' && !/^[a-f0-9-]{36}$/.test(id ?? '')) throw new Error('invalid_device_id');
      return transaction(() => {
        const result = id === 'all' ? db.prepare('UPDATE devices SET revoked=? WHERE revoked IS NULL').run(now()) : db.prepare('UPDATE devices SET revoked=? WHERE id=? AND revoked IS NULL').run(now(), id);
        if (id === 'all') db.exec('DELETE FROM pairing; DELETE FROM bot_editor_devices');
        else db.prepare('DELETE FROM bot_editor_devices WHERE id=?').run(id);
        return { revoked: result.changes };
      });
    },
    close() { db.close(); },
  };
}
