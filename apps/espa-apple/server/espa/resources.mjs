// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { execFile } from "node:child_process";
import { constants } from "node:fs";
import { open, statfs } from "node:fs/promises";
import { cpus, freemem, homedir, platform, totalmem } from "node:os";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { promisify } from "node:util";

function fail(status, message) { throw Object.assign(new Error(message), { status }); }
async function boundedJson(response, limit) {
  if (!response.body) fail(502, "invalid_resource_response");
  const chunks = [];
  let length = 0;
  for await (const chunk of response.body) {
    length += chunk.byteLength;
    if (length > limit) fail(502, "resource_response_too_large");
    chunks.push(chunk);
  }
  try { return JSON.parse(Buffer.concat(chunks)); } catch { fail(502, "invalid_resource_response"); }
}

const collectorToken = join(homedir(), ".local/share/dapa-monitor/token");
const metricUnits = { cpu: "%", gpu: "%", memory: "GB", memoryTotal: "GB", diskUsedPercent: "%" };
const thermalStates = new Set(["正常", "轻度热压力", "严重热压力", "临界热压力", "nominal", "fair", "serious", "critical"]);
const noResources = { state: "unavailable", at: null, metrics: [], thermal: null };
const exec = promisify(execFile);

function validMetric({ key, value, unit } = {}) {
  return Object.hasOwn(metricUnits, key) && metricUnits[key] === unit && Number.isFinite(value) &&
    value >= 0 && (unit !== "%" || value <= 100);
}

async function readToken() {
  const file = await open(collectorToken, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  try {
    const details = await file.stat();
    if (!details.isFile() || details.size > 256 || details.uid !== process.getuid() || (details.mode & 0o777) !== 0o600) return null;
    const token = (await file.readFile("utf8")).trim();
    return /^[\da-zA-Z_-]{32,256}$/.test(token) ? token : null;
  } finally { await file.close(); }
}

function cpuTimes() {
  let idle = 0, total = 0;
  for (const { times } of cpus()) {
    idle += times.idle;
    total += Object.values(times).reduce((sum, ticks) => sum + ticks, 0);
  }
  return { idle, total };
}

async function diskMetric() {
  const disk = await statfs(homedir()).catch(() => null);
  return { key: "diskUsedPercent", value: disk?.blocks > 0 ? 100 * (disk.blocks - disk.bfree) / disk.blocks : null, unit: "%" };
}

async function gpuMetric() {
  if (platform() !== "darwin") return null;
  try {
    const { stdout } = await exec("/usr/sbin/ioreg", ["-r", "-c", "AGXAccelerator", "-d", "1", "-k", "PerformanceStatistics", "-w", "0"],
      { timeout: 1250, maxBuffer: 256 * 1024 });
    const samples = [...stdout.matchAll(/"Device Utilization %"=(\d+(?:\.\d+)?)(?=[,}])/g)];
    if (samples.length === 1) return { key: "gpu", value: Number(samples[0][1]), unit: "%" };
  } catch { /* The platform may not expose a GPU percentage. */ }
  return null;
}

async function hostSnapshot() {
  const before = cpuTimes();
  const [disk, gpu] = await Promise.all([diskMetric(), gpuMetric(), delay(250)]);
  const after = cpuTimes();
  const total = after.total - before.total;
  const idle = after.idle - before.idle;
  const memoryTotal = totalmem();
  const metrics = [
    { key: "cpu", value: total > 0 ? 100 * (total - idle) / total : null, unit: "%" },
    { key: "memory", value: (memoryTotal - freemem()) / 1024 ** 3, unit: "GB" },
    { key: "memoryTotal", value: memoryTotal / 1024 ** 3, unit: "GB" },
    disk,
    gpu,
  ].filter((value) => value && validMetric(value));
  return metrics.length ? { state: "live", at: new Date().toISOString(), metrics, thermal: null } : noResources;
}

export function createResourceReader({ fetchImpl = fetch, tokenReader = readToken, fallback = hostSnapshot,
  readDisk = diskMetric, now = Date.now } = {}) {
  let inFlight;
  let cache;
  let cachedAt;
  async function collect() {
    let lastSample;
    try {
      const token = await tokenReader();
      if (token) {
        const response = await fetchImpl("http://127.0.0.1:5174/metrics", {
          headers: { Authorization: `Bearer ${token}` }, redirect: "error", signal: AbortSignal.timeout(1250),
        });
        if (response.ok) {
          const payload = await boundedJson(response, 2 * 1024 * 1024);
          const sample = payload?.samples?.at(-1);
          const age = now() - Date.parse(sample?.at);
          if (age >= -1000 && Array.isArray(sample.metrics)) {
            let metrics = sample.metrics.filter((value) => value && validMetric(value))
              .map(({ key, value, unit }) => ({ key, value, unit }));
            const memory = metrics.find(({ key }) => key === "memory");
            const total = metrics.find(({ key }) => key === "memoryTotal");
            if (!memory || !total || total.value === 0 || memory.value > total.value) {
              metrics = metrics.filter(({ key }) => key !== "memory" && key !== "memoryTotal");
            }
            if (metrics.length) {
              if (age <= 6000 && !metrics.some((metric) => metric.key === "diskUsedPercent")) {
                const disk = await readDisk();
                if (disk?.key === "diskUsedPercent" && validMetric(disk)) metrics.push(disk);
              }
              const snapshot = { state: age <= 6000 ? "live" : "stale", at: new Date(sample.at).toISOString(), metrics,
                thermal: thermalStates.has(sample.thermal) ? sample.thermal : null };
              if (snapshot.state === "live") return snapshot;
              lastSample = snapshot;
            }
          }
        } else {
          await response.body?.cancel().catch(() => {});
        }
      }
    } catch { /* The host can still report its own basic metrics. */ }
    try {
      const liveHost = await fallback();
      return liveHost.state === "live" ? liveHost : lastSample ?? liveHost;
    } catch { return lastSample ?? noResources; }
  }
  return async () => {
    if (cache && now() - cachedAt < 1000) return cache;
    inFlight ??= collect().then((snapshot) => {
      cache = snapshot;
      cachedAt = now();
      return snapshot;
    }).finally(() => { inFlight = undefined; });
    return inFlight;
  };
}
