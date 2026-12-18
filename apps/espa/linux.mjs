// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import http from "node:http";
import { execFile } from "node:child_process";
import { createHash, randomBytes, randomUUID } from "node:crypto";
import { once } from "node:events";
import { chmod, lstat, mkdir, readFile, realpath, writeFile } from "node:fs/promises";
import { homedir } from "node:os";
import { createServer, isIP } from "node:net";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { checkWindowsState } from "./windows-state.mjs";
import { createWindowsMeeting } from "./native-host/windows-meeting.mjs";
import { createLocalCalendar } from "./native-host/local-calendar.mjs";
import { companionModels } from "./native-host/companion-models.mjs";
import { createPortableMail } from "./native-host/mail.mjs";
import { createWindowsCloud } from "./native-host/windows-cloud.mjs";
import { runLinuxDesktop } from "./native-host/linux-desktop.mjs";
import { runWindows } from "./native-host/windows-actions.mjs";
import { createWindowsDesktop } from "./native-host/windows-wechat.mjs";
import { botProfileStore, createHost, installedChromiumBrowser } from "./native-host/host.mjs";
import { createLocalRoutines } from "./native-host/local-routines.mjs";
import { handleWorkspaceData, readImportedRoutines, workspaceMemoryPrompt } from "./native-host/workspace-data.mjs";
import { automationPermissionStore, boundedJson } from "./native-host/workbench.mjs";
import { Cron } from "./native-host/vendor/croner.mjs";

const prefix = "/__dapa/native/v1/";
const routes = new Map([
  ["local-action-result", "POST"], ["local-action-focus", "POST"], ["local-catalog", "GET"], ["resources", "GET"], ["local-chat", "POST"],
  ["bot-profile", "POST"], ["bot-sections", "POST"], ["workbench", "POST"],
]);
const assets = new Map([["/", ["index.html", "text/html"]], ["/app.js", ["app.js", "text/javascript"]],
  ["/sensitive.js", ["sensitive.js", "text/javascript"]], ["/style.css", ["style.css", "text/css"]]]);
const portableFiles = /^\/(?:favicon\.svg|assets\/[\w-]+\.svg|styles\/[\w-]+\.css|js\/(?:ui\/)?[\w-]+\.js)$/;
const portableTypes = { svg: "image/svg+xml", css: "text/css", js: "text/javascript", html: "text/html" };
const unavailable = () => { throw Object.assign(new Error("platform_service_unavailable"), { status: 503 }); };

function port(value, defaultValue) {
  const n = Number(value ?? defaultValue);
  if (!Number.isInteger(n) || n < 1 || n > 65535) throw new Error("Expected a TCP port from 1 to 65535");
  return n;
}

async function workspace(directory) {
  if (process.platform !== "win32") {
    await mkdir(directory, { recursive: true, mode: 0o700 });
    const dir = await lstat(directory);
    if (!dir.isDirectory() || dir.uid !== process.getuid()) throw new Error("Choose a private state directory owned by this user");
    if (dir.mode & 0o077) await chmod(directory, 0o700);
  }
  const rosterFile = join(directory, "roster.json");
  const workspaceId = randomUUID();
  try {
    await writeFile(rosterFile, JSON.stringify({ workspaceId, imported: false, sections: [],
      bots: [{ id: "assistant", name: "Personal Assistant", instructions: "", disabledBuiltinTools: [] }] }),
      { mode: 0o600, flag: "wx" });
  } catch (error) { if (error.code !== "EEXIST") throw error; }
  const roster = JSON.parse(await readFile(rosterFile, "utf8"));
  if (typeof roster.workspaceId !== "string" || !Array.isArray(roster.bots)) throw new Error("Invalid ESPA roster");
  return roster;
}

async function localHealth(url) {
  try {
    const res = await fetch(url, { redirect: "error", signal: AbortSignal.timeout(1200) });
    if (res.ok) return await boundedJson(res, 65536);
    await res.body?.cancel();
  } catch { /* A workspace can run while the engine or Companion is offline. */ }
}

export async function startLinux(options) {
  if (process.platform !== "win32") return startWorkspace(options);
  checkWindowsState(options.directory);
  const identity = createHash("sha256").update((await realpath(options.directory)).toLowerCase()).digest("hex");
  const lock = createServer(socket => socket.destroy());
  lock.listen(String.raw`\\.\pipe\lumi-espa-` + identity);
  await once(lock, "listening");
  try {
    const app = await startWorkspace(options);
    return { ...app, async close() {
      try { await app.close(); } finally { await new Promise(done => lock.close(done)); }
    } };
  } catch (error) { lock.close(); throw error; }
}

async function startWorkspace({ directory, enginePort, companionPort = 8011, webPort = 8770, nearbyAddress, nearbyPort = 8772 }) {
  const device = process.platform === "win32" ? "windows" : "linux";
  const roster = await workspace(directory);
  const companion = "http://127.0.0.1:" + port(companionPort, 8011);
  const modelManager = companionModels(companion);
  const standalone = "http://127.0.0.1:" + port(enginePort, 1919);
  let managerStartup;
  async function companionOnline() {
    const health = await localHealth(companion + "/api/monitor/health");
    const online = health?.status === "ok" && health.role === "lumi-monitor" && health.pa_profile === "companion";
    if (online && enginePort === undefined && !managerStartup) {
      // Starting the managed controller also starts disk discovery, even before the picker opens.
      managerStartup = modelManager.state().catch(() => { managerStartup = null; });
    }
    return online;
  }
  async function providers() {
    let url = standalone;
    if (enginePort === undefined && await companionOnline()) {
      // The PA forwards to the current managed worker, whose private port changes on every load.
      const backend = await localHealth(companion + "/health");
      if (backend?.status === "ok" && backend.model) url = companion;
    }
    return [{ key: "lumi", device, engine: "LUMI", url, tools: true }];
  }
  const token = randomBytes(32).toString("hex");
  const permissions = automationPermissionStore(join(directory, "permissions"));
  const workbench = async ({ operation, workspaceId, input }, device) => {
    if (operation === "automation.status") return permissions.read(workspaceId, device);
    if (operation === "automation.set" && ["workspace", "alwaysAllowWebSearch", "alwaysAllowWebRead"].includes(input.scope) && device === "local-mac")
      return permissions.write(workspaceId, device, input.scope, input.allowed);
    return unavailable();
  };
  workbench.permissionsFor = permissions.read;
  const calendar = createLocalCalendar(join(directory,"calendar.sqlite3"));
  const cloud = createWindowsCloud(join(directory,"outbox.sqlite3"));
  const browserAdapter = await installedChromiumBrowser();
  const mail = createPortableMail({browser:browserAdapter});
  const host = createHost({
    browserAdapter, mail,
    token, roster: () => roster, hostDevice: device,
    meetingTool: createWindowsMeeting(join(directory, "meeting-receipts")),
    calendarTool: calendar,
    windowsCloud: cloud,
    focusWeChatReview: async (id,signal,checkOnly=false) => device === "linux"
      ? (await runLinuxDesktop(null, {name:"focus_review",args:{id,checkOnly}}, signal)).ok
      : (await runWindows("./focus-espa-review.ps1",{id,checkOnly},signal)).ok,
    windowsDesktop: createWindowsDesktop(join(directory,"wechat-receipts.sqlite3"), device === "linux" ? runLinuxDesktop : runWindows),
    profiles: botProfileStore(join(directory, "profiles")),
    providers,
    localWorkspaceDirectory: join(directory, "workspaces"),
    workspaceData: handleWorkspaceData, memoryPrompt: workspaceMemoryPrompt,
    localRoutines: createLocalRoutines({ Cron, imported: readImportedRoutines }),
    workbench,
    modelDownload: unavailable, modelTrial: unavailable, runAppTool: unavailable,
  });
  host.listen(0, "127.0.0.1");
  await once(host, "listening");
  let gateway, pairingStore, invitation;
  if (nearbyAddress) {
    try {
      if (!isIP(nearbyAddress) || ["0.0.0.0", "::"].includes(nearbyAddress))
        throw new Error("Set LUMI_ESPA_NEARBY_ADDRESS to one local interface address");
      const { openStore } = await import("./mobile-gateway/store.mjs");
      const { createGateway, nearbyIdentity, NEARBY_ORIGIN } = await import("./mobile-gateway/gateway.mjs");
      const pairingDirectory = join(directory, "nearby");
      pairingStore = openStore(pairingDirectory);
      if (!pairingStore.config()) pairingStore.init(NEARBY_ORIGIN);
      const identity = nearbyIdentity(pairingDirectory, true);
      invitation = "dapa://nearby?" + new URLSearchParams({pin:identity.fingerprint, host:nearbyAddress});
      gateway = createGateway({ store:pairingStore, nativePort:host.address().port, nativeToken:() => token, nearbyTLS:identity });
      gateway.server.listen(nearbyPort,nearbyAddress);
      await once(gateway.server,"listening");
    } catch (err) {
      if (gateway) await gateway.close();
      pairingStore?.close(); host.close(); throw err;
    }
  }
  let attachmentReaders = 0;
  const web = http.createServer(async (req, res) => {
    const authority = "127.0.0.1:" + web.address().port;
    res.setHeader("Cache-Control", "no-store");
    res.setHeader("X-Content-Type-Options", "nosniff");
    res.setHeader("Content-Security-Policy", "default-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'");
    if (req.headers.host !== authority || req.headers["sec-fetch-site"] === "cross-site" ||
        (req.headers.origin && req.headers.origin !== "http://" + authority)) {
      res.writeHead(403).end(); return;
    }
    if (req.method === "GET" && req.url === "/api/monitor/health") {
      res.writeHead(200, { "Content-Type": "application/json" }).end(JSON.stringify({
        status: "ok", role: "lumi-monitor", pa_profile: "espa", launch_id: process.env.LUMI_PA_LAUNCH_ID ?? null,
      }));
      return;
    }
    if (req.method === "GET" && req.url === "/manage-models") {
      if (await companionOnline()) res.writeHead(303, { Location: companion + "/#models" }).end();
      else res.writeHead(503, { "Content-Type": "text/plain; charset=utf-8" }).end(
        "Start LUMI Companion with 'lumi pa' in another terminal, then reopen Manage models.");
      return;
    }
    const path = req.url.split("?")[0];
    const home = path === "/" || path === "/index.html";
    const portable = home || portableFiles.test(path);
    const file = home ? "index.html" : path.slice(1);
    const asset = portable ? [file, portableTypes[file.split(".").pop()]] :
      assets.get(path === "/classic" ? "/" : path);
    if (asset && req.method === "GET") {
      try {
        if (portable && home) {
          res.setHeader("Content-Security-Policy", "default-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; connect-src 'self' http://127.0.0.1:* http://localhost:*; frame-ancestors 'none'; base-uri 'none'; form-action 'none'");
        }
        const body = await readFile(new URL((portable ? "./portable/" : "./web/") + asset[0], import.meta.url));
        res.writeHead(200, { "Content-Type": asset[1] + "; charset=utf-8" }).end(body);
      } catch (error) { res.writeHead(error.code === "ENOENT" ? 404 : 500).end(); }
      return;
    }
    const nativeRoute = req.url.startsWith(prefix) ? req.url.slice(prefix.length) : "";
    const route = nativeRoute === "chat" ? "local-chat" : nativeRoute === "catalog" ? "local-catalog" :
      nativeRoute || (req.url.startsWith("/api/") ? req.url.slice(5) : "");
    if (route === "mail-account") {
      if (req.method !== "POST" || req.headers["x-espa-client"] !== "workspace" || req.headers["content-type"] !== "application/json") {
        res.writeHead(403).end(); return;
      }
      res.setHeader("Content-Type","application/json");
      try {
        mail.configure(await boundedJson({body:req}, 4096));
        res.end(JSON.stringify({ok:true}));
      } catch (error) {
        res.writeHead(400).end(JSON.stringify({error:error instanceof SyntaxError ? "无效的邮箱设置" : error.message}));
      }
      return;
    }
    if (route === "read-attachment") {
      if (req.method !== "POST" || req.headers["x-espa-client"] !== "workspace" || req.headers["content-type"] !== "application/json") {
        res.writeHead(403).end(); return;
      }
      res.setHeader("Content-Type","application/json");
      if (attachmentReaders >= 2) { res.writeHead(429).end(JSON.stringify({error:"附件读取繁忙，请重试"})); return; }
      attachmentReaders++;
      try {
        const body = await boundedJson({body:req}, 6 * 1024 * 1024);
        const result = await new Promise((resolve,reject) => {
          const child = execFile(process.env.LUMI_PA_PYTHON || (process.platform === "win32" ? "python" : "python3"),
            ["-X","utf8","-m","freetoken.attachment_reader"], {windowsHide:true,timeout:15000,maxBuffer:512*1024},
            (error,stdout) => error ? reject(error) : resolve(stdout));
          child.stdin.on("error",reject);
          child.stdin.end(JSON.stringify(body));
        });
        res.end(JSON.stringify(JSON.parse(result)));
      } catch (error) {
        res.writeHead(error.status || 422).end(JSON.stringify({error:"无法读取附件正文"}));
      } finally { attachmentReaders--; }
      return;
    }
    if (["installed-models","model-load-state","select-model","convert-model","conversion-tokenizer"].includes(route)) {
      const write = ["select-model","convert-model","conversion-tokenizer"].includes(route);
      if (req.headers["x-espa-client"] !== "workspace" || req.method !== (write ? "POST" : "GET") ||
          (write && req.headers["content-type"] !== "application/json")) { res.writeHead(403).end(); return; }
      res.setHeader("Content-Type","application/json");
      try {
        if (enginePort !== undefined || !await companionOnline()) {
          if (route === "installed-models") { res.end(JSON.stringify({models:[],active:null})); return; }
          unavailable();
        }
        const result = route === "convert-model" ? await modelManager.convert(await boundedJson({body:req},65536)) :
          route === "conversion-tokenizer" ? await modelManager.tokenizerStatus(await boundedJson({body:req},16384)) :
          write ? await modelManager.select(await boundedJson({body:req},1024)) :
          route === "installed-models" ? await modelManager.list() : await modelManager.state();
        res.end(JSON.stringify(result));
      } catch (error) {
        res.writeHead(error.status || 503).end(JSON.stringify({error:error.message || "Companion 暂时不可用"}));
      }
      return;
    }
    if (route === "pairing" && req.method === "GET" && req.headers["x-espa-client"] === "workspace") {
      res.writeHead(200, { "Content-Type":"application/json" }).end(JSON.stringify({ enabled:Boolean(gateway), invitation }));
      return;
    }
    if (route === "providers" && req.method === "GET" && req.headers["x-espa-client"] === "workspace") {
      const [provider] = await providers();
      const health = await localHealth(provider.url + "/health");
      res.writeHead(200, { "Content-Type": "application/json" }).end(JSON.stringify({ providers: [{
        id: provider.key, name: "LUMI", kind: "FTW", url: provider.url, enabled: true,
        status: health?.status === "ok" && health.model ? "ready" : "offline",
        modelCount: health?.model ? 1 : 0, lossy: health?.decode_policy?.lossy_active ?? null,
      }] }));
      return;
    }
    if (routes.get(route) !== req.method) { res.writeHead(404).end(); return; }
    if (req.headers["x-espa-client"] !== "workspace" ||
        (req.method === "POST" && req.headers["content-type"] !== "application/json")) {
      res.writeHead(403).end(); return;
    }
    // The browser never receives the host bearer or forwards caller-supplied device credentials.
    const upstream = http.request({ hostname: "127.0.0.1", port: host.address().port,
      path: prefix + route, method: req.method, headers: { Authorization: "Bearer " + token,
        "Content-Type": "application/json" } }, (incoming) => {
      res.writeHead(incoming.statusCode, { "Content-Type": incoming.headers["content-type"] ?? "application/json" });
      incoming.on("error", () => res.destroy());
      incoming.pipe(res);
    });
    upstream.on("error", () => { if (!res.headersSent) res.writeHead(502); res.end(); });
    res.on("close", () => { if (!res.writableFinished) upstream.destroy(); });
    req.on("error", () => upstream.destroy());
    req.pipe(upstream);
  });
  try { web.listen(webPort, "127.0.0.1"); await once(web, "listening"); }
  catch (error) { if (gateway) await gateway.close(); pairingStore?.close(); host.close(); throw error; }
  if (enginePort === undefined) void companionOnline();
  let delivery;
  const timer = calendar && setInterval(() => {
    if (delivery) return;
    delivery = Promise.allSettled([
      calendar.deliverDue(async row => {
        if (device === "linux") {
          await new Promise((resolve,reject) => execFile("notify-send", ["--app-name=ESPA","--",row.title,row.start],
            {timeout:5000}, error => error ? reject(error) : resolve()));
          return;
        }
        const result = await runWindows("./windows-desktop.ps1",{name:"notify",args:{title:row.title,start:row.start}});
        if (!result.ok) throw Error("Notification unavailable");
      }),
      cloud.deliverDue(),
    ]).finally(() => { delivery = undefined; });
  }, 10000).unref();
  return { url: "http://127.0.0.1:" + web.address().port, nearbyPort: gateway?.server.address().port, async close() {
    if (timer) clearInterval(timer);
    await delivery;
    if (gateway) await gateway.close();
    pairingStore?.close();
    const closed = [web, host].map((server) => new Promise((done) => {
      server.close(done); server.closeAllConnections();
    }));
    await Promise.all(closed);
  } };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const directory = resolve(process.env.LUMI_ESPA_DATA || join(process.env.XDG_DATA_HOME || (process.platform === "win32" ? process.env.LOCALAPPDATA : null) || join(homedir(), ".local/share"), "lumi/espa"));
  const app = await startLinux({ directory, nearbyAddress:process.env.LUMI_ESPA_NEARBY_ADDRESS, webPort: port(process.env.LUMI_ESPA_PORT, 8770),
    companionPort: port(process.env.LUMI_ESPA_COMPANION_PORT, 8011), enginePort: process.env.LUMI_API_PORT });
  console.log("ESPA 0.4.1 workspace: " + app.url);
  for (const signal of ["SIGINT", "SIGTERM"]) process.once(signal, () => app.close());
}
