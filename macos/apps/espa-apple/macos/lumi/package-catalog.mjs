// SPDX-License-Identifier: MIT
// Public host. Parsing a signed snapshot never invokes LUMI or contacts the network.
import { createHash, createPublicKey, verify } from "node:crypto";
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync, statfsSync } from "node:fs";
import { homedir, totalmem } from "node:os";
import { isDeepStrictEqual } from "node:util";

const id = /^[a-z0-9][a-z0-9._-]{0,63}$/;
const version = /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/;
const digest = /^[a-f0-9]{64}$/;
const assetPath = /^[a-zA-Z0-9_+@-][a-zA-Z0-9._+@-]*(\/[a-zA-Z0-9_+@-][a-zA-Z0-9._+@-]*)*$/;
const key = ref => ref.id + "@" + ref.version;

function requireValue(value, code = "invalid_catalog") {
  if (!value) throw new Error(code);
}
function fields(row, names) {
  requireValue(row && typeof row === "object" && !Array.isArray(row) &&
    Object.keys(row).length === names.length && names.every(k => Object.hasOwn(row, k)));
}
function string(value, pattern) {
  requireValue(typeof value === "string" && pattern.test(value));
}
function amount(value) {
  requireValue(Number.isSafeInteger(value) && value > 0);
  return value;
}
function sum(rows, size) {
  return rows.reduce((total, row) => amount(total + amount(size(row))), 0);
}
function table(rows, getKey) {
  requireValue(Array.isArray(rows));
  const result = new Map();
  for (const row of rows) {
    const k = getKey(row);
    requireValue(!result.has(k), "duplicate_catalog_entry");
    result.set(k, row);
  }
  return result;
}
function ref(row) {
  fields(row, ["id", "version"]);
  string(row.id, id);
  string(row.version, version);
  return row.id;
}

function parse(bytes) {
  const raw = new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  // Count object names before parsing. JSON.parse collapses duplicate names,
  // including escaped equivalents. Consume complete strings, including values.
  let count = 0;
  for (const m of raw.matchAll(/"(?:[^"\\]|\\.)*"\s*(:)?/g)) if (m[1]) count++;
  const value = JSON.parse(raw, (_, v) => {
    if (v !== null && typeof v === "object" && !Array.isArray(v)) count -= Object.keys(v).length;
    return v;
  });
  requireValue(count === 0, "duplicate_catalog_field");
  return value;
}

function validateComponent(c) {
  const extended = c?.id === "lumi-core" && Object.hasOwn(c, "workerInterface");
  fields(c, ["id", "version", "tag", "asset", "bytes", "expandedBytes", "sha256", "manifestSha256", "requires",
    ...(extended ? ["workerInterface"] : [])]);
  string(c.id, id);
  string(c.version, version);
  string(c.tag, /^[a-zA-Z0-9][a-zA-Z0-9._-]{0,95}$/);
  string(c.asset, /^[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}\.tar\.gz$/);
  amount(c.bytes);
  amount(c.expandedBytes);
  string(c.sha256, digest);
  string(c.manifestSha256, digest);
  table(c.requires, ref);
  return key(c);
}

// Keep the original signed rows immutable. Only the bundled Core can authorize
// a different dependency edge for a specific, previously reviewed archive.
function effectiveDependencies(components) {
  const cores = [...components.values()].filter(c => c.id === "lumi-core");
  if (!cores.some(c => c.workerInterface !== undefined)) return null;
  const [core] = cores;
  requireValue(cores.length === 1 && core.requires.length === 0);
  fields(core.workerInterface, ["api", "legacy"]);
  requireValue(core.workerInterface.api === 1);
  const legacy = table(core.workerInterface.legacy, row => {
    fields(row, ["id", "version", "coreVersion", "sha256", "manifestSha256", "runnersSha256", "sourcesSha256"]);
    string(row.id, id);
    string(row.version, version);
    string(row.coreVersion, version);
    requireValue(row.id.startsWith("lumi-") && row.id !== core.id && row.coreVersion !== core.version);
    for (const k of ["sha256", "manifestSha256", "runnersSha256", "sourcesSha256"]) string(row[k], digest);
    return key(row);
  });
  const deps = new Map([[key(core), []]]);
  for (const [k, worker] of components) {
    if (worker === core) continue;
    const approved = legacy.get(k);
    if (approved) requireValue(worker.sha256 === approved.sha256 && worker.manifestSha256 === approved.manifestSha256);
    requireValue(worker.requires.length === 1 && worker.requires[0].id === core.id &&
      worker.requires[0].version === (approved?.coreVersion ?? core.version), "component_missing");
    deps.set(k, [core]);
  }
  return deps;
}

function validateWeight(w) {
  fields(w, ["weightsId", "format", "precision", "repo", "revision", "files"]);
  string(w.weightsId, id);
  requireValue(["SafeTensors", "GGUF"].includes(w.format));
  string(w.precision, /^[^\p{C}]{1,80}$/u);
  string(w.repo, /^[A-Za-z0-9][A-Za-z0-9_.-]*\/[A-Za-z0-9][A-Za-z0-9_.-]*$/);
  string(w.revision, /^[a-f0-9]{40}$/);
  const paths = table(w.files, file => {
    fields(file, ["path", "bytes", "sha256"]);
    string(file.path, assetPath);
    requireValue(file.path.length <= 512);
    string(file.sha256, digest);
    amount(file.bytes);
    return file.path.toLowerCase();
  });
  const suffix = w.format === "GGUF" ? ".gguf" : ".safetensors";
  requireValue([...paths.keys()].some(name => name.endsWith(suffix)));
  for (const name of paths.keys()) {
    const parts = name.split("/");
    while (parts.length > 1) {
      parts.pop();
      requireValue(!paths.has(parts.join("/")));
    }
  }
  return w.weightsId;
}

function resolve(row, components, weights, deps) {
  fields(row, ["combinationId", "variantId", "displayName", "weightsId", "runnerId", "minMacOS", "minMemoryBytes", "components"]);
  for (const field of ["combinationId", "variantId", "runnerId", "weightsId"]) string(row[field], id);
  string(row.displayName, /^[^\p{C}]{1,120}$/u);
  string(row.minMacOS, version);
  amount(row.minMemoryBytes);
  const refs = table(row.components, ref);
  requireValue(refs.size >= 2 && refs.has("lumi-core") && weights.has(row.weightsId));
  if (deps) requireValue(refs.size === 2 && refs.has("lumi-" + row.runnerId));
  const parts = [...refs.values()].map(r => components.get(key(r)));
  for (const c of parts) {
    requireValue(c && (deps?.get(key(c)) ?? c.requires).every(r => refs.get(r.id)?.version === r.version), "component_missing");
  }
  const weight = weights.get(row.weightsId);
  if (weight.repo.startsWith("local/")) {
    const files = [...weight.files].sort((a, b) => a.path < b.path ? -1 : a.path > b.path ? 1 : 0)
      .map(({ bytes, path, sha256 }) => ({ bytes, path, sha256 }));
    const fingerprint = createHash("sha256").update(JSON.stringify(files)).digest("hex");
    requireValue(weight.repo === "local/" + row.runnerId && refs.has("lumi-" + row.runnerId) &&
      weight.revision === fingerprint.slice(0, 40) && weight.weightsId === row.runnerId + "-" + fingerprint.slice(0, 12));
  }
  return { row, parts, weight, packageBytes: sum(parts, c => c.bytes), weightBytes: sum(weight.files, f => f.bytes) };
}

export function verifyPackageCatalog(bytes, signature, publicKey, previous) {
  requireValue(Buffer.isBuffer(bytes) && bytes.length <= 8 * 1024 * 1024);
  requireValue(publicKey?.type === "public" && publicKey.asymmetricKeyType === "ed25519" &&
    Buffer.isBuffer(signature) && signature.length === 64 && verify(null, bytes, publicKey, signature), "catalog_signature");
  const data = parse(bytes);
  fields(data, ["schemaVersion", "revision", "platform", "packageAPI", "testOnly", "components", "weights", "combinations"]);
  requireValue(data.packageAPI === 1 && data.platform === "macos-arm64" && data.testOnly === false);
  const revision = amount(data.revision);
  const sha256 = createHash("sha256").update(bytes).digest("hex");
  if (previous) requireValue(revision > previous.revision || (revision === previous.revision &&
    sha256 === previous.sha256), "catalog_changed");
  const components = table(data.components, validateComponent);
  const deps = effectiveDependencies(components);
  requireValue(data.schemaVersion === (deps ? 2 : 1));
  const weights = table(data.weights, validateWeight);
  const combinations = new Map();
  const visitors = new Set(), visited = new Set();
  function visit(k) {
    if (visited.has(k)) return;
    requireValue(!visitors.has(k), "dependency_cycle");
    requireValue(components.has(k), "component_missing");
    visitors.add(k);
    for (const dependency of deps?.get(k) ?? components.get(k).requires) visit(key(dependency));
    visitors.delete(k);
    visited.add(k);
  }
  for (const k of components.keys()) visit(k);
  for (const [k, item] of table(data.combinations, c => c.combinationId)) {
    combinations.set(k, resolve(item, components, weights, deps));
  }
  if (previous) {
    for (const [index, old] of [[components, previous.components], [weights, previous.weights]]) {
      for (const [k, item] of index) {
        if (old.has(k)) requireValue(isDeepStrictEqual(old.get(k), item), "catalog_changed");
      }
    }
    for (const [k, value] of combinations) {
      const prior = previous.combinations.get(k);
      if (prior) requireValue(isDeepStrictEqual(prior.row, value.row), "catalog_changed");
    }
  }
  return { revision, sha256, components, weights, combinations };
}

function older(actual, minimum) {
  const target = minimum.split(".").map(Number);
  for (const [i, n] of actual.split(".").map(Number).entries()) {
    if (n !== target[i]) return n < target[i];
  }
  return false;
}

// Only verified digests qualify. Cached archives still need space to expand.
export function previewPackages(catalog, device, verified = new Set(), installed = new Set()) {
  return [...catalog.combinations.values()].map(({ row, weight, parts, packageBytes, weightBytes }) => {
    const blockers = [];
    if (device.arch !== "arm64") blockers.push("architecture");
    if (!version.test(device.macOS) || older(device.macOS, row.minMacOS)) blockers.push("os");
    if (!(device.memory >= row.minMemoryBytes)) blockers.push("memory");
    const missing = parts.filter(c => !installed.has(c.sha256));
    const localManifest = weight.repo.startsWith("local/");
    const componentDownload = sum(missing.filter(c => !verified.has(c.sha256)), c => c.bytes);
    const downloadBytes = componentDownload + (localManifest ? 0 : sum(weight.files.filter(f => !verified.has(f.sha256)), f => f.bytes));
    const requiredBytes = downloadBytes + sum(missing, c => c.expandedBytes);
    requireValue(Number.isSafeInteger(requiredBytes));
    if (!(device.freeBytes >= requiredBytes)) blockers.push("disk");
    return { ...row, components: parts.map(key), format: weight.format, precision: weight.precision,
      ...(localManifest && { localManifest: true }),
      packageBytes, weightBytes, downloadBytes, requiredBytes, blockers };
  });
}

// All three files come from the app's signed resources. No test key or
// network fallback is provided in a development build without a release catalog.
export function bundledPackageOptions(root = new URL("./packages/", import.meta.url), update = null) {
  const file = name => new URL(name, root);
  const entries = ["model-catalog-v1.json", "model-catalog-v1.sig", "catalog-public.pem"].map(file);
  if (!entries.some(p => existsSync(p))) return [];
  const [bytes, signature, pem] = entries.map(p => readFileSync(p));
  requireValue(pem.toString("ascii").startsWith("-----BEGIN PUBLIC KEY-----"));
  const publicKey = createPublicKey(pem);
  let catalog = verifyPackageCatalog(bytes, signature, publicKey);
  if (update) {
    const fresh = verifyPackageCatalog(Buffer.from(update.data, "base64"),
      Buffer.from(update.signature, "base64"), publicKey, catalog);
    requireValue(fresh.sha256 === update.digest && fresh.revision > catalog.revision, "catalog_changed");
    const core = rows => [...rows.components.values()].filter(c => c.id === "lumi-core");
    requireValue(core(catalog).length === 1 && isDeepStrictEqual(core(fresh), core(catalog)), "core_conflict");
    requireValue(isDeepStrictEqual(fresh.weights, catalog.weights), "weights_mismatch");
    catalog = fresh;
  }
  const macOS = process.platform === "darwin"
    ? execFileSync("/usr/bin/sw_vers", ["-productVersion"], { encoding: "utf8", timeout: 2000 }).trim()
    : "0.0.0";
  const padded = macOS.split(".").concat(["0", "0"]).slice(0, 3).join(".");
  const { bavail, bsize } = statfsSync(homedir());
  return previewPackages(catalog, { arch: process.arch, memory: totalmem(), macOS: padded, freeBytes: bavail * bsize });
}
