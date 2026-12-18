// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import assert from "node:assert/strict";
import http from "node:http";
import https from "node:https";
import { once } from "node:events";
import { randomUUID } from "node:crypto";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { startLinux } from "./linux.mjs";
import { cli, nearbyIdentity, NEARBY_ORIGIN } from "./mobile-gateway/gateway.mjs";
import { sensitiveTextRangeParts } from "./web/sensitive.js";

test("Linux desktop serves verified FTW, streams the selected instance and persists scoped Bot state", async t => {
  const temporary = await mkdtemp(join(tmpdir(), "espa-linux-test-"));
  const directory = join(temporary, "state");
  t.after(() => rm(temporary, { recursive: true, force: true }));
  let turn, pinnedInstance;
  const engine = http.createServer(async (req, res) => {
    if (req.url === "/v1/models") {
      res.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify({ data: [
        { id: "fixture", owned_by: "local", lumi_runtime: "native", weight_format: "FTW", instance_id: "live123", input_modalities: ["text","image"] },
        { id: "other", owned_by: "local" },
      ] }));
      return;
    }
    assert.equal(req.url, "/v1/chat/completions");
    pinnedInstance = req.headers["x-lumi-instance-id"];
    let raw = "";
    for await (const chunk of req) raw += chunk;
    turn = JSON.parse(raw);
    res.writeHead(200, { "content-type": "text/event-stream" });
    res.end('data: {"model":"fixture","choices":[{"delta":{"reasoning_content":"Plan","content":"Hello"},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n');
  });
  engine.listen(0,"127.0.0.1"); await once(engine,"listening");
  t.after(() => new Promise(done => { engine.close(done); engine.closeAllConnections(); }));
  const opts = { directory, enginePort:engine.address().port, webPort:0 };
  let app = await startLinux(opts);
  t.after(() => app.close());
  if (process.platform === "win32") await assert.rejects(startLinux(opts), { code: "EADDRINUSE" });
  const api = (path, data, extra = {}) => fetch(app.url + "/api/" + path, { method:data ? "POST" : "GET",
    headers: { "x-espa-client":"workspace","content-type":"application/json",...extra }, body:data && JSON.stringify(data) });
  const home = await fetch(app.url);
  assert.equal(home.status, 200);
  {
    assert.match(await home.text(), /js\/main\.js/);
    for (const asset of ["/js/ui/chat.js", "/assets/espa-wordmark.svg", "/styles/tokens.css"])
      assert.equal((await fetch(app.url + asset)).status, 200);
    assert.match(await (await fetch(app.url + "/classic")).text(), /app\.js/);
  }
  assert.equal((await fetch(app.url + "/api/local-catalog")).status,403);
  assert.equal((await api("local-catalog", undefined, {origin:"http://elsewhere.test"})).status,403);
  const cat = await (await api("local-catalog")).json();
  assert.deepEqual(cat.models.map(m => [m.id,m.device,m.imageLimit]),[["lumi:fixture",process.platform === "win32" ? "windows" : "linux",1]]);
  assert.equal(cat.macLocalActions,false);
  for (const feature of ["nativeMail","nativeTencentMeeting","nativeLocalCalendar","nativeWindowsDesktop","nativeWindowsCloud","chatPlanning"]) assert.equal(cat[feature],true,feature);
  assert.equal(cat.platform, process.platform === "win32" ? "windows" : "linux");
  const botId = "native-" + randomUUID(), workspaceId = cat.workspaceId;
  const body = { workspaceId, botId, action:"create", profile:{name:"Ada", description:"", instructions:"Use metric units.",
    color:"#345678",avatarSet:"organic",pinned:true,enabledTools:["calculator"]} };
  const created = await api("bot-profile", body);
  assert.equal(created.status,200,await created.text());
  const work = (operation, input) => api("workbench", {workspaceId,botId,operation,input});
  const notes = await work("scratchpad.create",{title:"Review catalog"});
  assert.equal(notes.status,200,await notes.text());
  const messages = [{role:"user",content:"Hello"}];
  const web = "/__dapa/native/v1/";
  assert.match(await (await fetch(app.url)).text(), /js\/main\.js/);
  assert.match((await fetch(app.url + "/favicon.svg")).headers.get("content-type"), /image\/svg/);
  assert.equal((await fetch(app.url + "/.espa-data/providers.json")).status, 404);
  assert.equal((await fetch(app.url + web + "local-catalog")).status, 403);
  const webTurn = { workspaceId, requestId:"web", conversationId:"chat", modelId:"lumi:fixture", messages,
    ...(process.platform === "win32" ? { localActions: ["text-tools"] } : { workspaceTools: true }), systemPrompt:"Answer in English.", maxTokens:200, temperature:0 };
  const submit = body => fetch(app.url + web + "local-chat", {method:"POST", body:JSON.stringify(body),
    headers:{"Content-Type":"application/json","X-ESPA-Client":"workspace"}});
  const webResult = await submit(webTurn);
  const webEvents = (await webResult.text()).trim().split("\n").map(JSON.parse);
  assert.equal(webResult.status, 200, JSON.stringify(webEvents));
  assert.ok(webEvents.some(e=>e.type === "thinking" && e.text === "Plan"));
  assert.equal(webEvents.at(-1).type, "done");
  assert.equal(turn.max_tokens, 200);
  assert.equal(turn.temperature, 0);
  assert.ok(turn.messages.some(m=>m.role === "system" && m.content.includes("Answer in English.")));
  assert.equal((await submit({...webTurn, maxTokens:-1})).status, 400);
  const planned = (await (await submit({...webTurn,planFirst:true})).text()).trim().split("\n").map(JSON.parse);
  assert.equal(planned.filter(e => e.type === "start").length, 1);
  assert.ok(planned.some(e => e.type === "activity" && e.status === "done" && e.detail === "Hello"));
  assert.equal(turn.messages.at(-2).content,"Hello");
  assert.equal(planned.at(-1).type,"done");
  const r = await api("local-chat",{workspaceId,botId,requestId:"turn",conversationId:"chat",modelId:"lumi:fixture",messages});
  const raw = await r.text();
  assert.equal(r.status,200,raw);
  const events = raw.trim().split("\n").map(JSON.parse);
  assert.ok(events.some(e => e.type === "done" && e.device === (process.platform === "win32" ? "windows" : "linux")));
  assert.ok(events.some(e => e.type === "delta" && e.text === "Hello"));
  assert.ok(turn.messages.some(m => m.content.includes("Use metric units.")));
  assert.equal(turn.model,"fixture"); assert.equal(pinnedInstance,"live123");
  {
    const webTurn = { workspaceId, requestId: "web", conversationId: "chat", modelId: "lumi:fixture",
      messages, workspaceTools: false, systemPrompt: "Test prompt", maxTokens: 200, temperature: 0 };
    const webReply = await api("local-chat", webTurn);
    assert.match(await webReply.text(), /"type":"done"/);
    assert.equal(turn.max_tokens, 200);
    assert.equal(turn.temperature, 0);
    assert.equal(turn.tools, undefined);
    assert.equal(turn.messages[0].role, "system");
    if (process.platform === "win32") {
      assert.match(turn.messages[0].content, /^Test prompt\n/);
      assert.match(turn.messages[0].content, /「Windows 桌面」未开启/);
    } else assert.equal(turn.messages[0].content, "Test prompt");
    assert.deepEqual(turn.messages.slice(1), messages);
    assert.equal((await api("local-chat", { ...webTurn, maxTokens: 8193 })).status, 400);
  }
  await app.close(); app = await startLinux(opts);
  const restored = await (await api("local-catalog")).json();
  assert.equal(restored.workspaceId,workspaceId);
  assert.ok(restored.bots.some(b => b.id === botId && b.name === "Ada"));
  assert.deepEqual((await (await work("scratchpad.list",{})).json()).result.map(n=>n.title),["Review catalog"]);
  assert.equal((await api("workbench",{workspaceId:"other",botId,operation:"memory.list",input:{}})).status,409);
});

test("sensitive highlights preserve the original text", () => {
  const original = "Call １３８１２３４５６７８";
  const parts = sensitiveTextRangeParts(original);
  assert.ok(parts.some(p => p.kind === "phone"));
  assert.equal(parts.map(p => p.text).join(""),original);
});

test("nearby device pairs with the advertised Linux host and loses catalog access after revocation", async t => {
  const temporary = await mkdtemp(join(tmpdir(), "espa-linux-nearby-"));
  const directory = join(temporary, "state");
  let app;
  t.after(async () => {
    try { await app?.close(); } finally { await rm(temporary, { recursive: true, force: true }); }
  });
  app = await startLinux({ directory, webPort: 0, enginePort: 1, nearbyAddress: "127.0.0.1", nearbyPort: 0 });
  const config = await (await fetch(app.url + "/api/pairing", { headers: { "x-espa-client": "workspace" } })).json();
  assert.equal(config.enabled, true);
  const invite = new URL(config.invitation);
  const store = join(directory, "nearby");
  const identity = nearbyIdentity(store);
  assert.equal(invite.searchParams.get("pin"), identity.fingerprint);
  const request = (path, { code, cookie } = {}) => new Promise((resolve, reject) => {
    const req = https.request({
      host: invite.searchParams.get("host"), port: app.nearbyPort, path, method: code ? "POST" : "GET",
      ca: identity.cert, agent: false, checkServerIdentity: (_name, cert) =>
        cert.fingerprint256.replaceAll(":", "").toLowerCase() === invite.searchParams.get("pin") ? undefined : new Error("Pin mismatch"),
      headers: { origin: NEARBY_ORIGIN, ...(code && { "content-type": "application/json" }), ...(cookie && { cookie }) },
    }, res => {
      const chunks = [];
      res.on("data", chunk => chunks.push(chunk));
      res.on("end", () => resolve({ status: res.statusCode, headers: res.headers, json: JSON.parse(Buffer.concat(chunks)) }));
      res.on("error", reject);
    });
    req.on("error", reject);
    req.end(code && JSON.stringify({ code, name: "Test device" }));
  });
  const manage = async (...args) => {
    let result;
    await cli(args, { directory: store, profile: "nearby", output: value => { result = value; } });
    return result;
  };
  assert.deepEqual((await request("/__dapa_native_probe")).json, { protocol: "nearby-1" });
  const path = "/__dapa/native/v1/catalog";
  assert.equal((await request(path)).status, 401);
  const paired = await request("/__dapa_pair", { code: (await manage("pair")).code });
  assert.equal(paired.status, 200);
  const cookie = paired.headers["set-cookie"][0].split(";")[0];
  const result = await request(path, { cookie });
  assert.equal(result.status, 200);
  assert.ok(result.json.bots.some(b => b.id === "assistant"));
  const [device] = (await manage("devices")).devices;
  await manage("revoke", "--id", device.id);
  assert.equal((await request(path, { cookie })).status, 401);
});

test("models loaded in Companion are visible on the default ESPA route across model switches", {timeout:30000}, async t => {
  const temporary = await mkdtemp(join(tmpdir(), "espa-companion-route-"));
  const directory = join(temporary, "state");
  t.after(() => rm(temporary, { recursive: true, force: true }));
  let active = "first";
  const managerStarted=Promise.withResolvers();
  const operations=[], loads=[];
  const inventory=["first","Qwen3.6","Qwen3.8"].map(name=>({name,path:"/models/"+name,format:"ftw",ready:true,default_context:8192}));
  const raw = {name:"source",path:join(temporary,"source"),format:"safetensors",ready:false};
  inventory.push(raw);
  inventory[0].supports_vision = true;
  inventory[0].quant_format = "ds_fp4";
  inventory[0].family = "dsv41flash";
  inventory[0].source_path = join(temporary,"original-gguf");
  inventory.push({...inventory[0],name:"first-text",path:"/models/first-text",supports_vision:false});
  let vision = false, attaching = false, workspace = {vision_workspace_gib:2};
  let tokenizerMissing = false, failDownload = false;
  const state=()=>({job:{state:active?"ready":"idle"},config:active?{model:{name:active,path:"/models/"+active},context:16384,context_auto:active!=="first",
    allow_lossy_decode:false,acceleration_auto:active!=="first",enable_vision:vision,...workspace,
    ram_gib:39,vram_gib:22,ram_max_gib:150,budget_overrides:{vram_gib:22}}:null,
    manager:{owned:!!active,ready:!!active && !attaching,transitioning:attaching,attach_error:attaching ? "connection refused" : null},busy:false});
  const companion = http.createServer(async (req, res) => {
    if (req.method==="POST") {
      assert.equal(req.headers["x-lumi-session"],"fixture-session");
      const chunks=[]; for await(const chunk of req) chunks.push(chunk);
      const data=JSON.parse(Buffer.concat(chunks));
      const operation=req.url.slice("/api/companion/models/".length);
      operations.push(operation);
      if (operation === "convert/tokenizer") {
        if (data.download && failDownload) return res.writeHead(502).end(JSON.stringify({detail:"download_http_502"}));
        if (data.download) tokenizerMissing=false;
        return res.end(JSON.stringify({supported:true,missing:tokenizerMissing}));
      }
      if (operation === "convert/plan" && tokenizerMissing) return res.writeHead(400).end(JSON.stringify({detail:"tokenizer_required"}));
      if (operation === "convert/plan") return res.end(JSON.stringify({enough_space:!data.target.endsWith("full")}));
      if (operation === "convert") {
        assert.equal(data.source,raw.path);
        inventory.push({name:"custom-name",path:data.target,format:"ftw",ready:true,source_path:raw.path});
        return res.end(JSON.stringify({kind:"convert",job:{state:"done",verified:true},config:data}));
      }
      if(operation==="unload")active="";
      if(operation==="load"){active=data.model_path.split("/").at(-1);vision=data.enable_vision === true;loads.push(data);}
      res.setHeader("content-type","application/json");
      return res.end(JSON.stringify(state()));
    }
    const routes = {
      "/api/companion/models/bootstrap":{models:[...inventory,{name:"Muse-FTW",path:"/scratch/fixture",format:"ftw",ready:true,chat_ready:false},{name:"raw",format:"hf",ready:false}],session:"fixture-session",state:state()},
      "/api/companion/models/state":state(),
      "/api/monitor/health": { status: "ok", role: "lumi-monitor", pa_profile: "companion" },
      "/health": { status: "ok", model: active },
      "/v1/models": { data: [{ id: active, owned_by: "local", lumi_runtime: "native", weight_format: "FTW", instance_id: active + "-instance", quant_format: "ds_fp4" }] },
    };
    if (req.url === "/api/companion/models/state") managerStarted.resolve();
    const body = routes[req.url];
    res.writeHead(body ? 200 : 404, { "content-type": "application/json" }).end(JSON.stringify(body ?? {}));
  });
  companion.listen(0, "127.0.0.1");
  await once(companion, "listening");
  t.after(() => new Promise(done => { companion.close(done); companion.closeAllConnections(); }));
  const app = await startLinux({ directory, webPort: 0, companionPort: companion.address().port });
  t.after(() => app.close());
  await managerStarted.promise;
  const catalog = () => fetch(app.url + "/api/local-catalog", { headers: { "x-espa-client": "workspace" } }).then(r => r.json());
  const [first] = (await catalog()).models;
  assert.equal(first.id, "lumi:first");
  assert.equal(first.quantFormat, "ds_fp4");
  const headers={"x-espa-client":"workspace","content-type":"application/json"};
  attaching = true;
  const pending = await fetch(app.url+"/api/model-load-state",{headers}).then(r=>r.json());
  assert.equal(pending.ready,false);
  assert.equal(pending.error,null);
  attaching = false;
  const list=await (await fetch(app.url+"/api/installed-models",{headers})).json();
  assert.deepEqual(list.models.map(m=>m.name),["first","Qwen3.6","Qwen3.8"]);
  assert.equal(list.models[0].quantFormat, first.quantFormat);
  const select=(id,expectedActive,enableVision)=>fetch(app.url+"/api/select-model",{method:"POST",headers,body:JSON.stringify({id,expectedActive,enableVision})});
  assert.equal((await select("/unregistered",list.active)).status,404);
  assert.equal((await select(list.models[1].id,null)).status,409);
  assert.deepEqual(operations,[]);
  assert.equal((await select(list.active,list.active)).status,200);
  assert.deepEqual(operations,["unload","plan","load"]);
  assert.equal(loads.at(-1).enable_vision,true);
  assert.equal(loads.at(-1).vision_workspace_gib,2);
  workspace = {vision_workspace_gib:0.5,vision_workspace_auto:true};
  assert.equal((await select(list.active,list.active)).status,200);
  assert.equal(operations.length,3);
  assert.equal(list.models[0].textVariant.name,"first-text");
  assert.equal((await select(list.active,list.active,false)).status,200);
  assert.equal(loads.at(-1).enable_vision,false);
  assert.ok(!Object.hasOwn(loads.at(-1),"vision_workspace_gib"));
  const callsAfterOff=operations.length;
  assert.equal((await select(list.active,list.active,false)).status,200);
  assert.equal(operations.length,callsAfterOff);
  assert.equal((await select(list.models[1].id,list.active,true)).status,400);
  assert.equal(operations.length,callsAfterOff);
  operations.length = 0;
  assert.equal((await select(list.models[1].id,list.active)).status,200);
  assert.ok(!loads.at(-1).enable_vision);
  assert.deepEqual(operations,["unload","plan","load"]);
  assert.ok(!Object.hasOwn(loads.at(-1),"allow_lossy_decode"));
  assert.ok(!Object.hasOwn(loads.at(-1),"context"));
  assert.deepEqual((await catalog()).models.map(m=>m.id),["lumi:Qwen3.6"]);
  assert.equal((await select(list.models[1].id,list.active)).status,200);
  assert.equal(operations.length,3);
  assert.equal((await select(list.active,list.models[1].id)).status,200);
  assert.equal(loads.at(-1).context,16384);
  assert.equal(loads.at(-1).allow_lossy_decode,false);
  assert.equal(loads.at(-1).vram_gib,22);
  assert.ok(!Object.hasOwn(loads.at(-1),"ram_gib"));
  assert.equal((await select(list.models[1].id,list.active)).status,200);
  assert.ok(!Object.hasOwn(loads.at(-1),"allow_lossy_decode"));
  assert.ok(!Object.hasOwn(loads.at(-1),"context"));
  active = "second";
  assert.deepEqual((await catalog()).models.map(m => m.id), ["lumi:second"]);
  const manager = await fetch(app.url + "/manage-models", { redirect: "manual" });
  assert.equal(manager.status, 303);
  assert.equal(manager.headers.get("location"), "http://127.0.0.1:" + companion.address().port + "/#models");
  const listing = () => fetch(app.url+"/api/installed-models",{headers}).then(r=>r.json());
  const before = await listing();
  const [source] = before.sources;
  assert.equal(before.sources.length,1);
  assert.equal(source.converted,false);
  const target = join(temporary,"other disk","custom-name");
  const convert = (id, dest, expectedActive) => fetch(app.url+"/api/convert-model",{
    method:"POST",headers,body:JSON.stringify({id,target:dest,expectedActive})});
  operations.length = 0;
  assert.equal((await convert(before.models[0].id,target,before.active)).status,404);
  assert.equal((await convert(source.id,target,null)).status,409);
  assert.equal((await convert(source.id,"relative",before.active)).status,400);
  assert.deepEqual(operations,[]);
  assert.equal((await convert(source.id,join(temporary,"full"),before.active)).status,409);
  assert.deepEqual(operations,["convert/plan"]);
  assert.equal((await convert(source.id,target,before.active)).status,200);
  assert.deepEqual(operations.slice(1),["convert/plan","unload","convert"]);
  const after = await listing();
  assert.equal(after.sources[0].id,source.id);
  assert.equal(after.sources[0].converted,true);
  assert.ok(after.models.some(m=>m.path===target));
  assert.equal((await convert(source.id,join(temporary,"second copy"),null)).status,200);
  assert.equal((await listing()).sources.length,1);
  raw.format="gguf";raw.family="dsv41flash";active="second";tokenizerMissing=true;
  const ds=await listing();
  const attempt=(downloadTokenizer)=>fetch(app.url+"/api/convert-model",{method:"POST",headers,
    body:JSON.stringify({id:source.id,target,expectedActive:ds.active,downloadTokenizer})});
  operations.length=0;
  assert.equal((await attempt(false)).status,400);
  assert.deepEqual(operations,["convert/plan"]);
  failDownload=true;
  assert.equal((await attempt(true)).status,502);
  assert.equal(active,"second");
  failDownload=false;operations.length=0;
  assert.equal((await attempt(true)).status,200);
  assert.deepEqual(operations,["convert/plan","convert/tokenizer","convert/plan","unload","convert"]);
});
