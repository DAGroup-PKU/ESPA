// SPDX-License-Identifier: MIT
// ESPA's own record of the files a coding turn changes: originals are captured before the agent writes,
// diffs are computed at the end of the turn, and "undo" restores the originals. Independent of the engine.
import { constants, copyFileSync, existsSync, lstatSync, mkdirSync, readFileSync, readdirSync, realpathSync, rmSync, statSync, unlinkSync, writeFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { dirname, join, relative, sep } from "node:path";

const MAX_FILE = 2 * 1024 * 1024;       // files larger than this are listed but not snapshotted
const MAX_TURN = 64 * 1024 * 1024;      // total bytes kept for one turn
const PATCH_LIMIT = 48 * 1024;

function readText(file) {
  try {
    const info = statSync(file);
    if (!info.isFile()) return { exists: true, text: null, large: true };
    if (info.size > MAX_FILE) return { exists: true, text: null, large: true };
    const buffer = readFileSync(file);
    if (buffer.includes(0)) return { exists: true, text: null, large: true };   // binary
    return { exists: true, text: buffer.toString("utf8") };
  } catch (error) {
    return error?.code === "ENOENT" ? { exists: false, text: null } : { exists: true, text: null, large: true };
  }
}

// Myers O(ND) line diff -> list of ["=", line] / ["-", line] / ["+", line].
export function diffLines(a, b) {
  const n = a.length, m = b.length, max = n + m;
  if (max === 0) return [];
  const v = new Map([[1, 0]]);
  const trace = [];
  outer: for (let d = 0; d <= max; d++) {
    trace.push(new Map(v));
    for (let k = -d; k <= d; k += 2) {
      let x = k === -d || (k !== d && (v.get(k - 1) ?? -1) < (v.get(k + 1) ?? -1)) ? v.get(k + 1) ?? 0 : (v.get(k - 1) ?? 0) + 1;
      let y = x - k;
      while (x < n && y < m && a[x] === b[y]) { x++; y++; }
      v.set(k, x);
      if (x >= n && y >= m) { trace.push(new Map(v)); break outer; }
    }
    if (d > 20000) return null;   // pathological input: caller falls back to a whole-file replacement
  }
  const ops = [];
  let x = n, y = m;
  for (let d = trace.length - 2; d >= 0 && (x > 0 || y > 0); d--) {
    const vd = trace[d], k = x - y;
    const prevK = k === -d || (k !== d && (vd.get(k - 1) ?? -1) < (vd.get(k + 1) ?? -1)) ? k + 1 : k - 1;
    const prevX = vd.get(prevK) ?? 0, prevY = prevX - prevK;
    while (x > prevX && y > prevY) { ops.push(["=", a[--x]]); y--; }
    if (d > 0) { if (x === prevX) ops.push(["+", b[--y]]); else ops.push(["-", a[--x]]); }
  }
  while (x > 0 && y > 0) { ops.push(["=", a[--x]]); y--; }
  while (x > 0) ops.push(["-", a[--x]]);
  while (y > 0) ops.push(["+", b[--y]]);
  return ops.reverse();
}

const splitLines = (text) => {
  if (text == null || text === "") return [];
  const lines = text.split("\n");
  if (lines.at(-1) === "") lines.pop();
  return lines;
};

// Unified diff with `context` lines around each change; null/undefined text means "no file".
export function unifiedDiff(path, before, after, context = 3) {
  const a = splitLines(before), b = splitLines(after);
  let ops = diffLines(a, b);
  if (!ops) ops = [...a.map((l) => ["-", l]), ...b.map((l) => ["+", l])];
  // Number every op with its old/new line, then cut hunks around the changed ops.
  let oldLine = 1, newLine = 1, additions = 0, deletions = 0;
  const rows = ops.map(([op, text]) => {
    const row = { op, text, old: oldLine, new: newLine };
    if (op !== "+") oldLine++;
    if (op !== "-") newLine++;
    if (op === "+") additions++; else if (op === "-") deletions++;
    return row;
  });
  const changed = rows.map((r, i) => (r.op === "=" ? -1 : i)).filter((i) => i >= 0);
  const hunks = [];
  for (const i of changed) {
    const from = Math.max(0, i - context), to = Math.min(rows.length - 1, i + context);
    const last = hunks.at(-1);
    if (last && from <= last.to + 1) last.to = Math.max(last.to, to); else hunks.push({ from, to });
  }
  let patch = `--- ${path}\n+++ ${path}\n`;
  for (const { from, to } of hunks) {
    const slice = rows.slice(from, to + 1);
    const oldCount = slice.filter((r) => r.op !== "+").length, newCount = slice.filter((r) => r.op !== "-").length;
    const oldStart = oldCount ? slice.find((r) => r.op !== "+").old : slice[0].old - 1;
    const newStart = newCount ? slice.find((r) => r.op !== "-").new : slice[0].new - 1;
    patch += `@@ -${oldStart},${oldCount} +${newStart},${newCount} @@\n` +
      slice.map((r) => (r.op === "=" ? " " : r.op) + r.text).join("\n") + "\n";
    if (patch.length > PATCH_LIMIT) { patch = patch.slice(0, PATCH_LIMIT) + "\n…"; break; }
  }
  return { patch, additions, deletions };
}

const SKIP_DIRS = new Set([".git", "node_modules", ".build", "build", "dist", "DerivedData", ".venv", "venv", "__pycache__",
  ".next", ".nuxt", "target", "Pods", ".gradle", ".cache", ".tox", ".mypy_cache", ".pytest_cache", ".DS_Store"]);
const MAX_FILES = 20000;
const MAX_CLONE = 50 * 1024 * 1024;

// Every regular file under `root` (relative path -> { size, mtimeMs }), skipping dependency and build folders.
function walk(root) {
  const files = new Map();
  const stack = [""];
  let truncated = false;
  while (stack.length) {
    const rel = stack.pop();
    let entries;
    try { entries = readdirSync(join(root, rel), { withFileTypes: true }); } catch { continue; }
    for (const entry of entries) {
      if (SKIP_DIRS.has(entry.name)) continue;
      const child = rel ? rel + "/" + entry.name : entry.name;
      if (entry.isDirectory()) { stack.push(child); continue; }
      if (!entry.isFile()) continue;
      if (files.size >= MAX_FILES) { truncated = true; continue; }
      try {
        const info = statSync(join(root, child), { bigint: true });
        // ctime changes on every write (and cannot be set back), so it catches same-size rewrites.
        files.set(child, { size: Number(info.size), mtime: info.mtimeNs, ctime: info.ctimeNs });
      }
      catch { /* vanished */ }
    }
  }
  return { files, truncated };
}

const sha = (buffer) => createHash("sha256").update(buffer).digest("hex");
const fileHash = (file) => { try { return sha(readFileSync(file)); } catch { return null; } };

function trackedInfo(root, rel) {
  const file = join(root, rel);
  const info = lstatSync(file, { bigint: true, throwIfNoEntry: false });
  if (!info) {
    if (realpathSync(dirname(file)) !== dirname(file)) throw new Error("project_directory_changed");
    return;
  }
  if (!info.isFile() || info.nlink !== 1n || realpathSync(file) !== file) throw new Error("project_file_changed");
  return { size: Number(info.size), mtime: info.mtimeNs, ctime: info.ctimeNs };
}

function projectIdentity(directory) {
  const { dev, ino } = statSync(directory, { bigint: true });
  return dev + "/" + ino;
}

function validTarget(manifest, rel) {
  try {
    const root = manifest.directory;
    if (!join(root, rel).startsWith(root + sep) || realpathSync(root) !== root) return false;
    if (manifest.projectId && manifest.projectId !== projectIdentity(root)) return false;
    trackedInfo(root, rel);
    return true;
  } catch { return false; }
}

export class TurnChanges {
  constructor(directory, scratch) {
    this.directory = directory;
    this.scratch = scratch;
    this.index = new Map();
    this.truncated = false;
  }

  begin({ targeted = false } = {}) {
    rmSync(this.scratch, { recursive: true, force: true });
    mkdirSync(this.scratch, { recursive: true, mode: 0o700 });
    this.directory = realpathSync(this.directory);
    this.projectId = projectIdentity(this.directory);
    if (targeted) {
      this.targets = new Set();
      return this;
    }
    const { files, truncated } = walk(this.directory);
    this.index = files;
    this.truncated = truncated;
    for (const [rel, info] of files) {
      if (info.size > MAX_CLONE) continue;
      const target = join(this.scratch, rel);
      try {
        mkdirSync(dirname(target), { recursive: true });
        copyFileSync(join(this.directory, rel), target, constants.COPYFILE_FICLONE);
      } catch { /* unreadable: treated as untracked */ }
    }
    return this;
  }

  // The first approved write owns the original. A read or a declined edit leaves no undo record.
  capture(file) {
    if (!this.targets || !file.startsWith(this.directory + sep) || projectIdentity(this.directory) !== this.projectId)
      throw new Error("project_directory_changed");
    const rel = relative(this.directory, file);
    if (!rel || rel.startsWith(".." + sep) || rel === "..") throw new Error("project_directory_changed");
    if (this.targets.has(rel)) return;
    const info = trackedInfo(this.directory, rel);
    if (info) {
      if (info.size > MAX_CLONE) throw new Error("project_file_too_large");
      const target = join(this.scratch, rel);
      mkdirSync(dirname(target), { recursive: true });
      copyFileSync(file, target, constants.COPYFILE_FICLONE);
      this.index.set(rel, info);
    }
    this.targets.add(rel);
  }

  original(rel) {
    const file = join(this.scratch, rel);
    return existsSync(file) ? file : null;
  }

  /** Changed files since begin(), as ESPA change records (optionally only those matching `only`). */
  changes(only) {
    const now = this.targets ? new Map() : walk(this.directory).files;
    if (this.targets && projectIdentity(this.directory) !== this.projectId) throw new Error("project_directory_changed");
    if (this.targets) for (const rel of this.targets) {
      const info = trackedInfo(this.directory, rel);
      if (info) now.set(rel, info);
    }
    const out = [];
    for (const rel of new Set([...this.index.keys(), ...now.keys()])) {
      if (only && !only(rel)) continue;
      const before = this.index.get(rel), after = now.get(rel);
      if (before && after && before.size === after.size && before.mtime === after.mtime && before.ctime === after.ctime) continue;
      const originalFile = before ? this.original(rel) : null;
      if (before && !originalFile) continue;   // too large to snapshot: cannot tell or undo
      const old = originalFile ? readText(originalFile) : { exists: false, text: null };
      const cur = after ? readText(join(this.directory, rel)) : { exists: false, text: null };
      const status = !before ? "added" : !after ? "deleted" : "modified";
      if (status === "modified" && !old.large && !cur.large && old.text === cur.text) continue;
      if (old.large || cur.large) {
        if (status === "modified" && fileHash(originalFile) === fileHash(join(this.directory, rel))) continue;
        out.push({ path: rel, status, additions: 0, deletions: 0, patch: "" });
        continue;
      }
      out.push({ path: rel, status, ...unifiedDiff(rel, old.text, cur.text) });
    }
    return out.sort((x, y) => x.path.localeCompare(y.path));
  }

  /** Keep the originals of changed files for undo in `dest`; drop the rest of the clone. */
  finish(dest, changes) {
    const manifest = [];
    if (changes.length) mkdirSync(dest, { recursive: true, mode: 0o700 });
    for (const change of changes) {
      const rel = change.path;
      const existed = this.index.has(rel);
      if (this.targets) trackedInfo(this.directory, rel);
      const current = join(this.directory, rel);
      const entry = { path: rel, existed, after: existsSync(current) ? fileHash(current) : null };
      if (existed) {
        const original = this.original(rel);
        if (!original) continue;
        const kept = join(dest, "files", rel);
        mkdirSync(dirname(kept), { recursive: true });
        copyFileSync(original, kept, constants.COPYFILE_FICLONE);
      }
      manifest.push(entry);
    }
    if (manifest.length) {
      // Several stages of one turn (e.g. before and after an approval) add up; the first original wins.
      let previous = [];
      try { previous = JSON.parse(readFileSync(join(dest, "manifest.json"), "utf8")).files ?? []; } catch { /* first */ }
      const merged = new Map(previous.map((e) => [e.path, e]));
      for (const e of manifest) merged.set(e.path, merged.has(e.path) ? { ...merged.get(e.path), after: e.after } : e);
      writeFileSync(join(dest, "manifest.json"), JSON.stringify({ directory: this.directory, projectId: this.projectId, files: [...merged.values()] }), { mode: 0o600 });
    }
    rmSync(this.scratch, { recursive: true, force: true });
  }
}

/** Per-conversation undo records: <root>/<sha(conversation)>/<turnId>/{manifest.json, files/…}. */
export function changeStore(root) {
  const folder = (conversationId) => join(root, createHash("sha256").update(conversationId).digest("hex").slice(0, 32));
  const safeTurn = (turnId) => typeof turnId === "string" && /^msg_[A-Za-z0-9]{1,64}$/.test(turnId);
  return {
    turnDir: (conversationId, turnId) => (safeTurn(turnId) ? join(folder(conversationId), turnId) : null),
    scratchDir: (conversationId) => join(folder(conversationId), ".pending-" + process.pid),
    /** Undo `turnId` and every later turn, newest first. A file the user changed since is left alone. */
    revert(conversationId, turnIds, turnId) {
      const index = turnIds.indexOf(turnId);
      if (index < 0 || !safeTurn(turnId)) return null;
      const restored = [], conflicts = [];
      for (const id of turnIds.slice(index).reverse()) {
        if (!safeTurn(id)) continue;
        const dir = join(folder(conversationId), id);
        let manifest;
        try { manifest = JSON.parse(readFileSync(join(dir, "manifest.json"), "utf8")); } catch { continue; }
        for (const entry of manifest.files ?? []) {
          const target = join(manifest.directory, entry.path);
          if (!validTarget(manifest, entry.path)) { conflicts.push(entry.path); continue; }
          const currentHash = existsSync(target) ? fileHash(target) : null;
          if (currentHash !== entry.after) { conflicts.push(entry.path); continue; }
          if (!entry.existed) { try { unlinkSync(target); } catch { /* already gone */ } }
          else {
            mkdirSync(dirname(target), { recursive: true });
            copyFileSync(join(dir, "files", entry.path), target);
          }
          restored.push(entry.path);
        }
        rmSync(dir, { recursive: true, force: true });
      }
      return { restored: [...new Set(restored)], conflicts: [...new Set(conflicts)] };
    },
    /** All files the conversation changed: earliest original vs. current content. */
    changes(conversationId, turnIds) {
      const first = new Map();
      let directory = null;
      for (const id of turnIds) {
        if (!safeTurn(id)) continue;
        const dir = join(folder(conversationId), id);
        let manifest;
        try { manifest = JSON.parse(readFileSync(join(dir, "manifest.json"), "utf8")); } catch { continue; }
        if (directory && directory !== manifest.directory) first.clear();
        directory = manifest.directory;
        for (const entry of manifest.files ?? []) {
          if (!validTarget(manifest, entry.path)) continue;
          if (!first.has(entry.path)) first.set(entry.path, entry.existed ? join(dir, "files", entry.path) : null);
        }
      }
      const out = [];
      for (const [rel, originalFile] of first) {
        const old = originalFile ? readText(originalFile) : { exists: false, text: null };
        const cur = readText(join(directory, rel));
        if (old.exists === cur.exists && old.text === cur.text && !old.large) continue;
        const status = !old.exists ? "added" : !cur.exists ? "deleted" : "modified";
        out.push(old.large || cur.large ? { path: rel, status, additions: 0, deletions: 0, patch: "" }
          : { path: rel, status, ...unifiedDiff(rel, old.text, cur.text) });
      }
      return { directory, files: out.sort((x, y) => x.path.localeCompare(y.path)) };
    },
  };
}
