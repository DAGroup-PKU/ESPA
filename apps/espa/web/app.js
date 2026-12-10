import { sensitiveTextRangeParts } from "./sensitive.js";

const $ = (id) => document.getElementById(id);
let catalog, currentBot, chats = [], chat, editor, memory, pending, view = "chat";
let selection = 0;
function report(err) { $("status").textContent = err?.message || String(err); }
function on(id, event, fn) {
  $(id).addEventListener(event, e => { e.preventDefault(); Promise.resolve().then(() => fn(e)).catch(report); });
}
function item(tag, text) {
  const el = document.createElement(tag);
  el.textContent = text;
  return el;
}
function paint(el, text) {
  el.replaceChildren(...sensitiveTextRangeParts(text).map(p => p.kind ? item("mark", p.text) : document.createTextNode(p.text)));
}
async function request(path, data, signal) {
  const headers = { "X-ESPA-Client": "workspace" };
  if (data) headers["Content-Type"] = "application/json";
  const r = await fetch("/api/" + path, { method: data ? "POST" : "GET", headers,
    body: data ? JSON.stringify(data) : undefined, signal });
  if (!r.ok) {
    const err = await r.json().catch(() => ({}));
    throw new Error(err.error || ("Request failed (" + r.status + ")"));
  }
  return r;
}
async function json(path, data) { return (await request(path, data)).json(); }
function work(operation, input = {}) {
  return json("workbench", { workspaceId: catalog.workspaceId, botId: currentBot.id, operation, input }).then(x => x.result);
}
function options(select, pairs) {
  select.replaceChildren(...pairs.map(([id, text]) => new Option(text, id)));
}
const historyKey = () => "espa.v040/" + catalog.workspaceId + "/" + currentBot.id;
function emptyChat() { return { id: crypto.randomUUID(), model: currentBot.defaultModelId || catalog.models[0]?.id || "", turns: [] }; }
function refreshHistory() {
  options($("history"), chats.map(c => [c.id, c.turns[0]?.content.slice(0, 45) || "New chat"]));
  $("history").value = chat.id;
}
function persist() {
  refreshHistory();
  localStorage.setItem(historyKey(), JSON.stringify(chats));
}
function renderChat() {
  $("model").value = chat.model;
  const selected = catalog.models.find(m => m.id === $("model").value);
  $("photo").hidden = !selected?.imageLimit;
  $("send").disabled = !selected || !!pending;
  $("stop").disabled = !pending;
  $("messages").replaceChildren(...chat.turns.map(t => {
    const el = document.createElement("article");
    const content = document.createElement("span");
    paint(content, t.content);
    el.append(item("b", t.role === "user" ? "You" : currentBot.name), content);
    if (t.jpegImages?.length) el.append(item("small", " · JPEG attached"));
    return el;
  }));
}
async function show(next) {
  view = next;
  for (const name of ["chat", "workspace", "monitor"]) $(name).hidden = view !== name;
  for (const b of document.querySelectorAll("[data-view]")) b.setAttribute("aria-current", String(b.dataset.view === view));
  if (view === "chat") { if (currentBot) renderChat(); return; }
  if (view === "monitor") {
    const [s, pairing] = await Promise.all([json("resources"), json("pairing")]);
    $("nearby").textContent = pairing.enabled ? "Device pairing invitation: " + pairing.invitation : "Device pairing is off.";
    $("metrics").replaceChildren(...(s.metrics || []).flatMap(m => [item("dt", m.key), item("dd", m.value.toFixed(1) + " " + m.unit)]));
    return;
  }
  if (!currentBot) return;
  const gen = selection;
  memory = undefined;
  $("memory").value = "";
  $("memory").disabled = $("saveMemory").disabled = true;
  const [docs, tasks, files, routines, permissions] = await Promise.all([work("memory.list"), work("scratchpad.list"), work("computer.files"), work("routines.list"), work("automation.status")]);
  if (gen !== selection) return;
  memory = docs.find(d => d.path === "MEMORY.md");
  $("memory").value = memory?.content || "";
  $("memory").disabled = $("saveMemory").disabled = !memory;
  $("notes").replaceChildren(...tasks.map(n => item("li", n.title)));
  $("files").replaceChildren(...files.map(f => item("li", f.path)));
  $("allowTasks").checked = permissions.workspace;
  $("routines").replaceChildren(...routines.map(r => {
    const li = item("li", r.name + " "), toggle = item("button",r.active ? "Pause" : "Enable");
    toggle.onclick = async () => {
      try {
        await work("routines.update",{routineId:r.id,active:!r.active,...(!r.active && {lumiModelId:chat.model})});
        await show("workspace");
      } catch (err) { report(err); }
    };
    li.append(toggle); return li;
  }));
  await refreshRun();
}
async function selectBot(bot) {
  if (pending) { pending.abort(); pending = undefined; }
  selection++;
  currentBot = bot;
  $("message").value = ""; $("image").value = ""; $("sensitive").replaceChildren();
  $("title").textContent = bot?.name || "Workspace";
  for (const b of $("bots").children) b.setAttribute("aria-current", String(b.dataset.id === bot?.id));
  $("settings").disabled = !bot;
  $("compose").hidden = !bot;
  $("messages").replaceChildren();
  if (!bot) { $("workspace").hidden = true; return; }
  chats = JSON.parse(localStorage.getItem(historyKey()) || "[]");
  if (!chats.length) chats.push(emptyChat());
  chat = chats.at(-1);
  refreshHistory();
  await show(view);
}
async function reload(id = currentBot?.id) {
  catalog = await json("local-catalog");
  const active = catalog.bots.filter(b => !b.archived);
  for (const [el, rows] of [[$("bots"), active], [$("archived"), catalog.bots.filter(b => b.archived)]]) {
    el.replaceChildren(...rows.map(bot => {
      const btn = item("button", (bot.pinned ? "★ " : "") + bot.name);
      btn.dataset.id = bot.id;
      btn.onclick = () => (bot.archived ? json("bot-profile", { workspaceId: catalog.workspaceId, botId: bot.id, action: "restore" }).then(() => reload(bot.id)) : selectBot(bot)).catch(report);
      return btn;
    }));
  }
  options($("model"), catalog.models.map(m => [m.id, m.name]));
  $("status").textContent = catalog.models.length ? "" : "No active FTW model. Load one in Manage models or start a native LUMI engine, then refresh.";
  await selectBot(active.find(b => b.id === id) || active[0]);
}
async function edit(isNew) {
  const ws = catalog.workspaceId;
  editor = isNew ? { id: "native-" + crypto.randomUUID(), profile: { color: "#642c39", avatarSet: "organic",
    name: "", description: "", instructions: "", pinned: false, enabledTools: ["datetime", "calculator"] } } :
    { id: currentBot.id, ...await json("bot-profile", { workspaceId: ws, botId: currentBot.id, action: "read" }) };
  $("botName").value = editor.profile.name; $("instructions").value = editor.profile.instructions;
  $("pinned").checked = editor.profile.pinned; $("archive").hidden = isNew;
  const models = [["", "Workspace default"], ...catalog.models.map(m => [m.id,m.name])];
  if (editor.profile.defaultModelId && !models.some(([id]) => id === editor.profile.defaultModelId))
    models.push([editor.profile.defaultModelId, editor.profile.defaultModelId + " (offline)"]);
  options($("defaultModel"), models); $("defaultModel").value = editor.profile.defaultModelId || "";
  $("editor").showModal();
}

on("add","click", () => edit(true));
on("settings","click", () => edit(false));
on("cancel","click", () => $("editor").close());
on("edit","submit", async () => {
  const profile = { ...editor.profile, name: $("botName").value, instructions: $("instructions").value,
    pinned: $("pinned").checked, defaultModelId: $("defaultModel").value };
  await json("bot-profile", { workspaceId: catalog.workspaceId, botId: editor.id, action: editor.revision ? "update" : "create", revision: editor.revision, profile });
  $("editor").close(); await reload(editor.id);
});
on("archive","click", async () => {
  await json("bot-profile", { workspaceId: catalog.workspaceId, botId: editor.id, action: "archive" });
  $("editor").close(); await reload();
});
for (const b of document.querySelectorAll("[data-view]")) b.onclick = () => show(b.dataset.view).catch(report);
async function refreshRun() {
  const gen = selection, runId = localStorage.getItem(historyKey() + "/last-run");
  $("approvals").replaceChildren();
  $("taskStatus").disabled = !runId; $("cancelRun").disabled = !runId;
  if (!runId) { $("runResult").textContent = ""; return; }
  const run = await work("task.status",{runId});
  if (gen !== selection) return;
  $("runResult").textContent = run.status + (run.output ? " · " + run.output : "");
  for (const a of run.approvals || []) {
    const line = item("p", a.title || a.detail || "Workspace action");
    for (const decision of ["allow","deny"]) {
      const b = item("button",decision);
      b.onclick = () => work("task.answer",{runId,messageId:a.id,decision}).then(refreshRun).catch(report);
      line.append(b);
    }
    $("approvals").append(line);
  }
}
on("allowTasks","change",async () => {
  await work("automation.set",{scope:"workspace",allowed:$("allowTasks").checked}); await show("workspace");
});
on("task","submit",async () => {
  if (!chat.model) throw new Error("Select a running local model in Chat");
  const key = historyKey(), gen = selection;
  const run = await work("task.start",{clientNonce:crypto.randomUUID(),modelId:chat.model,text:$("taskText").value,attachments:[]});
  localStorage.setItem(key + "/last-run",run.runId);
  if (gen === selection) await refreshRun();
});
on("taskStatus","click",refreshRun);
on("cancelRun","click",async () => { await work("task.cancel",{runId:localStorage.getItem(historyKey() + "/last-run")}); await refreshRun(); });
on("schedule","submit",async () => {
  await work("routines.create",{name:$("routineName").value,prompt:$("routinePrompt").value,crons:[$("cron").value],
    timezone:Intl.DateTimeFormat().resolvedOptions().timeZone,active:false,notify:false,...(chat.model && {lumiModelId:chat.model})});
  await show("workspace");
});
on("sample","click", () => show("monitor"));
on("refresh","click", () => reload());
on("model","change", () => { chat.model = $("model").value; persist(); renderChat(); });
on("newChat","click", () => { if (pending || !currentBot) return; chat = emptyChat(); chats.push(chat); persist(); renderChat(); });
on("history","change", () => { if (pending) { refreshHistory(); return; } chat = chats.find(c => c.id === $("history").value); renderChat(); });
on("saveMemory","click", async () => { if (memory) { await work("memory.update", {documentId:memory.id, content:$("memory").value, expectedRevision:memory.revision}); await show("workspace"); } });
on("addNote","submit", async () => { await work("scratchpad.create", {title:$("note").value}); $("note").value=""; await show("workspace"); });
function base64(file) {
  return new Promise((ok, fail) => {
    const reader = new FileReader();
    reader.onload = () => ok(reader.result.split(",")[1]); reader.onerror = () => fail(reader.error); reader.readAsDataURL(file);
  });
}
on("upload","change", async () => {
  const f = $("upload").files[0]; if (!f) return;
  if (f.size > 4 * 1024 * 1024) throw new Error("Choose a file under 4 MiB");
  const gen = selection, contentBase64 = await base64(f);
  if (gen !== selection) return;
  await work("computer.uploadFile", {path:f.name, contentBase64}); $("upload").value=""; await show("workspace");
});
on("message","input", () => {
  const hits = sensitiveTextRangeParts($("message").value).filter(p => p.kind);
  $("sensitive").replaceChildren(...hits.map(p => item("mark", p.text)));
});
on("stop","click", () => pending?.abort());
on("compose","submit", async () => {
  if (pending || !chat.model) return;
  const ctrl = new AbortController(), gen = selection;
  pending = ctrl; renderChat();
  const msg = { role:"user", content:$("message").value };
  const previous = [...chat.turns];
  const answer = {role:"assistant",content:""};
  try {
    const f = $("image").files[0];
    if (f) {
      if (f.type !== "image/jpeg" || f.size > 112000) throw new Error("ESPA accepts one JPEG up to 112,000 bytes per turn");
      msg.jpegImages = [await base64(f)];
    }
    if (gen !== selection) return;
    const res = await request("local-chat", { workspaceId:catalog.workspaceId, conversationId:chat.id,
      requestId:crypto.randomUUID(), botId:currentBot.id, modelId:chat.model, messages:[...previous,msg] }, ctrl.signal);
    if (gen !== selection) return;
    chat.turns.push(msg,answer); renderChat();
    const reader = res.body.pipeThrough(new TextDecoderStream()).getReader();
    let tail = "", done = false;
    while (true) {
      const chunk = await reader.read(); if (chunk.done) break;
      if (gen !== selection) return;
      const lines = (tail + chunk.value).split("\n"); tail = lines.pop();
      for (const line of lines.filter(Boolean)) {
        const e = JSON.parse(line);
        if (e.type === "delta") answer.content += e.text;
        if (e.type === "done") done = true;
        if (e.type === "error") throw new Error(e.error);
      }
      renderChat();
    }
    if (!done || tail.trim()) throw new Error("The model stream ended early");
    if (gen === selection) { persist(); $("message").value = ""; $("sensitive").replaceChildren(); $("image").value = ""; }
  } catch (err) {
    if (gen === selection) { chat.turns = previous; if (err.name !== "AbortError") report(err); }
  } finally { if (pending === ctrl) { pending = undefined; renderChat(); } }
});
reload().catch(report);
