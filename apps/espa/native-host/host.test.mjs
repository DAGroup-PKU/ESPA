// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import assert from "node:assert/strict";
import { once } from "node:events";
import { chmodSync, mkdirSync, mkdtempSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs";
import http from "node:http";
import { createInterface } from "node:readline";
import { Readable } from "node:stream";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { recordToolTraffic } from "./tool-traffic.mjs";
import { weChatFollowupText } from "./windows-actions.mjs";
import { crc32, deflateSync } from "node:zlib";
import { botProfileStore, createHost, legacyLumiFTWEvidence } from "./host.mjs";
import { createGateway, COOKIE } from "../mobile-gateway/gateway.mjs";
import { automationPermissionStore } from "./workbench.mjs";
import { openStore } from "../mobile-gateway/store.mjs";
import { checkWindowsState } from "../windows-state.mjs";

const token = "df".repeat(32);
const bot = { id: "real-id", name: "Fixture Bot", instructions: "Use metric units.", disabledBuiltinTools: [] };
const turn = {
  workspaceId: "space",
  conversationId: "conversation",
  requestId: "turn",
  modelId: "lumi:llm",
  botId: bot.id,
  messages: [{ role: "user", content: "Hello" }],
};
const prefix = "/__dapa/native/v1/";
async function listen(server, t) {
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(
    () =>
      new Promise((resolve) => {
        server.closeAllConnections();
        server.close(resolve);
      }),
  );
  return server.address().port;
}
async function setup(t, generate, {
  modelIds = ["llm"], providerKey = "lumi", providerDevice, attestLegacy,
  modelCards = modelIds.map((id) => ({ id, owned_by: "LUMI", weight_format: "FTW" })), ...options
} = {}) {
  const received = [];
  const port = await listen(
    http.createServer(async (req, res) => {
      if (req.url === "/v1/models") {
        res.setHeader("Content-Type", "application/json");
        return res.end(JSON.stringify({ data: modelCards }));
      }
      const raw = [];
      for await (const part of req) raw.push(part);
      const body = JSON.parse(Buffer.concat(raw));
      received.push(body);
      res.setHeader("Content-Type", "text/event-stream");
      const frames = generate?.(received.length, body) ?? [{ delta: { content: "42" }, finish_reason: "stop" }];
      for (const choice of frames)
        res.write("data: " + JSON.stringify(choice.error ? choice : { model: body.model, choices: [choice] }) + "\n\n");
      res.end("data: [DONE]\n\n");
    }),
    t,
  );
  const host = await listen(
    createHost({
      token,
      roster: () => ({ workspaceId: "space", bots: [bot] }),
      providers: [{ key: providerKey, device: providerDevice, url: "http://127.0.0.1:" + port, engine: "Fixture", tools: true, attestLegacy }],
      ...options,
    }),
    t,
  );
  return { host, received };
}
async function request(port, path, body, headers = {}) {
  const url = "http://127.0.0.1:" + port + prefix + path;
  return fetch(url, {
    method: body ? "POST" : "GET",
    headers: { "Content-Type": "application/json", ...headers },
    body: body ? JSON.stringify(body) : undefined,
  });
}
const auth = { Authorization: "Bearer " + token };

for (const calendar of [false, true]) test(`Windows ${calendar ? "schedule" : "Tencent Meeting"} requires a local per-write confirmation`, async t => {
  const calls = [];
  const name = calendar ? "calendar_create" : "tencent_meeting_schedule";
  const kind = calendar ? "calendar" : "meeting";
  const args = { [calendar ? "title" : "subject"]: "PA test", start: "2026-11-28T10:00+08:00", end: "2026-11-28T10:15+08:00" };
  const invoke = async (name, args) => {
    calls.push([name, args]);
    return calendar ? { ok: true, message: "saved local event" } :
      { ok: true, meeting_id: "123", join_url: "https://meeting.tencent.com/dm/fixture-only" };
  };
  const { host } = await setup(t, (_, body) => {
    if (!body.tools?.some(tool => tool.function.name === name)) return [{ delta: { content: "no tool" }, finish_reason: "stop" }];
    return [{ delta: { tool_calls: [{ index: 0, id: "write", function: { name, arguments: JSON.stringify(args) } }] }, finish_reason: "tool_calls" }];
  }, { hostDevice: "windows", meetingTool: invoke, calendarTool: invoke });
  const input = { ...turn, botId: null, workspaceTools: false, systemPrompt: "", temperature: 0, maxTokens: 128 };
  const flag = calendar ? "calendarTools" : "meetingTools";
  for (const [enabled, headers] of [[false, auth], [true, { ...auth, "x-dapa-native-workbench-device": "phone" }]]) {
    const off = await request(host, "local-chat", { ...input, [flag]: enabled }, headers);
    assert.doesNotMatch(await off.text(), /localAction/);
  }
  for (const decision of ["declined", "allow-browser-action", "allow-" + kind + "-action"]) {
    const response = await request(host, "local-chat", { ...input, [flag]: true }, auth);
    const frames = [];
    for await (const line of createInterface({ input: Readable.fromWeb(response.body) })) {
      const frame = JSON.parse(line);
      frames.push(frame);
      if (frame.type === "localAction") {
        assert.equal(frame.proposal.kind, "chat-" + kind);
        assert.match(frame.proposal.detail, /PA test/);
        const reply = { id: frame.proposal.id, requestId: turn.requestId, output: decision };
        assert.equal((await request(host, "local-action-result", reply, { ...auth, "x-dapa-native-workbench-device": "phone" })).status, 403);
        assert.equal((await request(host, "local-action-result", reply, auth)).status, 200);
      }
    }
    assert.equal(frames.at(-1).type, "done");
    assert(frames.some(frame => frame.type === "localAction"));
    assert.equal(calls.length, decision === "allow-" + kind + "-action" ? 1 : 0);
    if (calls.length && !calendar) assert.match(frames.find(f => f.type === "delta").text, /meeting\.tencent\.com/);
  }
});

test("Windows chat describes WeChat support independently of the per-chat desktop permission", async t => {
  const { host, received } = await setup(t, undefined, { hostDevice: "windows", windowsDesktop: async () => assert.fail("discovery must not operate the desktop") });
  const input = { ...turn, botId: null, workspaceTools: false, temperature: 0, maxTokens: 128, systemPrompt: "测试说明",
    messages: [{ role: "user", content: "是否有微信连接功能" }] };
  for (const desktopTools of [undefined, false, true]) {
    const response = await request(host, "local-chat", { ...input, desktopTools }, auth);
    assert.equal(response.status, 200);
    await response.text();
    const sent = received.at(-1);
    assert.match(sent.messages[0].content, /测试说明/);
    assert.match(sent.messages[0].content, /微信/);
    assert.match(sent.messages[0].content, desktopTools ? /「Windows 桌面」已开启/ : /「Windows 桌面」未开启/);
    assert.equal(Boolean(sent.tools?.some(tool => tool.function.name === "windows_open_app")), Boolean(desktopTools));
    if (desktopTools) {
      assert.doesNotMatch(sent.messages[0].content, /\d\d:\d\d:\d\d/);
      assert.ok(sent.tools.some(tool => tool.function.name === "datetime"));
    }
  }
  const { host: other, received: otherRequests } = await setup(t, undefined, { hostDevice: "windows" });
  await (await request(other, "local-chat", input, auth)).text();
  assert.doesNotMatch(otherRequests.at(-1).messages[0].content, /微信/);
});

test("WeChat sends the reviewed contact and original text only after local desktop approval", async t => {
  const args = {contact:"文件传输助手",text:"监控快照\n\nCPU：8.7%\nGPU：0.0%\n内存：160.5/191 GB\n磁盘：94%"};
  const events = [];
  const {host} = await setup(t,(_,body)=>{
    const name="wechat_send_message";
    if (!body.tools?.some(tool=>tool.function.name===name)) return [{delta:{content:"off"},finish_reason:"stop"}];
    if (!body.messages.some(message => message.role === "tool")) return [{delta:{tool_calls:[{index:0,id:"find",function:{name:"wechat_find_contact",arguments:JSON.stringify({contact:args.contact})}}]},finish_reason:"tool_calls"}];
    return [{delta:{tool_calls:[{index:0,id:"send",function:{name,arguments:JSON.stringify(args)}}]},finish_reason:"tool_calls"}];
  },{hostDevice:"windows",modelCards:[{id:"llm",owned_by:"LUMI",weight_format:"FTW",vision:true}],windowsDesktop:async (name,input,ctx)=>{
    if (name === "wechat_find_contact") { events.push("find"); return {ok:true,message:"已核对聊天"}; }
    assert.deepEqual(input,args);
    if(ctx.preview) { events.push("preview");return {ok:true,message:"已核对聊天",revision:"exact-chat"}; }
    assert.equal(ctx.reviewed,"exact-chat");events.push("submit");return {ok:true,message:"verified"};
  }});
  const imageTurn={role:"user",content:"把图中的指标发给文件传输助手",jpegImages:[Buffer.from([255,216,255,224,255,217]).toString("base64")]};
  const input={...turn,botId:null,systemPrompt:"",workspaceTools:false,temperature:0,maxTokens:128,messages:[imageTurn]};
  await (await request(host,"local-chat",input,auth)).text();
  assert.deepEqual(events,[]);
  for(const output of ["declined","allow-desktop-action"]){
    const messages=output==="declined"?[imageTurn]:[imageTurn,{role:"assistant",content:args.text+"\n确认发送吗？"},{role:"user",content:"确认"}];
    const response=await request(host,"local-chat",{...input,messages,desktopTools:true},auth);
    for await(const line of createInterface({input:Readable.fromWeb(response.body)})){
      const frame=JSON.parse(line);
      if(frame.type!=="localAction")continue;
      assert.equal(frame.proposal.confirmLabel,"确认发送微信消息");
      assert.ok(frame.proposal.detail.includes(args.contact) && frame.proposal.detail.includes(args.text));
      const answer={id:frame.proposal.id,requestId:input.requestId,output};
      assert.equal((await request(host,"local-action-result",answer,{...auth,"x-dapa-native-workbench-device":"phone"})).status,403);
      await request(host,"local-action-result",answer,auth);
    }
  }
  assert.deepEqual(events,["find","preview","find","preview","submit"]);
  for (const content of ["只查微信联系人，不要发送","确认"]) {
    const res=await request(host,"local-chat",{...input,messages:[{role:"user",content}],desktopTools:true},auth);
    assert.doesNotMatch(await res.text(),/localAction/);
  }
  assert.deepEqual(events.slice(5),["find","find"]);
});

test("WeChat previews the selected current attachment and the exact named or default recipient", async t => {
  const jpeg = Buffer.from([255,216,255,224,255,217]).toString("base64");
  const image = "data:image/jpeg;base64," + jpeg;
  for (const [content, contact, expected] of [
    ["请把本轮的附件发给我的微信", undefined, "文件传输助手"],
    ["请把图片发给微信联系人 Alice Chen", "Alice Chen", "Alice Chen"],
  ]) {
    let previews = 0;
    const {host} = await setup(t, () => [{delta:{tool_calls:[{index:0,id:"image",function:{
      name:"wechat_send_message",arguments:JSON.stringify({contact,image_index:1}),
    }}]},finish_reason:"tool_calls"}], {
      hostDevice:"windows", modelCards:[{id:"llm",owned_by:"LUMI",weight_format:"FTW",vision:true}],
      windowsDesktop:async (name,args,ctx) => {
        assert.equal(name,"wechat_send_message");
        assert.equal(ctx.preview,true);
        assert.equal(ctx.image,image);
        assert.equal(args.contact,expected);
        previews++;
        return {ok:true,message:"exact title",revision:"chat"};
      },
    });
    const input = {...turn,botId:null,systemPrompt:"",workspaceTools:false,desktopTools:true,
      temperature:0,maxTokens:128,messages:[{role:"user",content,jpegImages:[jpeg]}]};
    const reply = await request(host,"local-chat",input,auth);
    let review;
    for await (const line of createInterface({input:Readable.fromWeb(reply.body)})) {
      const frame = JSON.parse(line);
      if (frame.type !== "localAction") continue;
      review = frame.proposal;
      await request(host,"local-action-result",{id:review.id,requestId:input.requestId,output:"declined"},auth);
    }
    assert.equal(previews,1);
    assert.equal(review.image,image);
    assert.ok(review.detail.includes(expected));
  }
});

test("retry after enabling desktop reviews the earlier image and named friend, and stops on cancelled approval", async t => {
  const jpeg = Buffer.from([255,216,255,224,255,217]).toString("base64");
  const contact = "测试好友";
  const imageTurn = {role:"user",content:"把这张图片发送给我的微信好友“"+contact+"”",jpegImages:[jpeg]};
  let previews = 0;
  const {host} = await setup(t, () => [{delta:{content:"no action"},finish_reason:"stop"}], {
    hostDevice:"windows", modelCards:[{id:"llm",owned_by:"LUMI",weight_format:"FTW",vision:true}],
    windowsDesktop:async (name,args,ctx) => {
      assert.equal(name,"wechat_send_message");
      assert.equal(ctx.preview,true);
      assert.equal(ctx.image,"data:image/jpeg;base64,"+jpeg);
      assert.deepEqual(args,{contact,image_index:1});
      previews++;
      return {ok:true,message:"verified chat",revision:"matched"};
    },
  });
  async function submit(previous, retry) {
    const input={...turn,botId:null,systemPrompt:"",workspaceTools:false,desktopTools:true,temperature:0,maxTokens:128,
      messages:previous == null ? [imageTurn] : [imageTurn,{role:"assistant",content:previous},{role:"user",content:retry}]};
    const reply=await request(host,"local-chat",input,auth);
    let reviewed=false;
    for await(const line of createInterface({input:Readable.fromWeb(reply.body)})) {
      const f=JSON.parse(line);
      if(f.type!=="localAction")continue;
      reviewed=true;
      assert.equal(f.proposal.image,"data:image/jpeg;base64,"+jpeg);
      assert.ok(f.proposal.detail.includes(contact));
      await request(host,"local-action-result",{id:f.proposal.id,requestId:input.requestId,output:"declined"},auth);
    }
    return reviewed;
  }
  assert.equal(await submit(null),true);
  assert.equal(await submit("Windows 桌面开关未开启，无法发送。","已开启，重试"),true);
  assert.equal(await submit("发送结果待核实，请检查聊天。","重试"),false);
  assert.equal(await submit("Windows 桌面开关未开启。","看一下这张图片"),false);
  assert.equal(previews,2);
});

test("one WeChat confirmation binds the previous image, text and original file bytes without giving the model binary file data", async t => {
  const jpeg=Buffer.from([255,216,255,224,255,217]).toString("base64");
  const file={name:"sample.bin",contentBase64:"AP/+pA=="};
  const args={contact:"文件传输助手",text:"测试说明",file_indices:[1]};
  const seen=[];
  let foreground=false;
  const {host}=await setup(t,(_,body)=>{
    assert.ok(!JSON.stringify(body).includes(file.contentBase64));
    assert.ok(!body.tools.some(t=>t.function.name==="wechat_send_image"));
    return [{delta:{tool_calls:[{index:0,id:"mixed",function:{name:"wechat_send_message",arguments:JSON.stringify(args)}}]},finish_reason:"tool_calls"}];
  },{hostDevice:"windows",modelCards:[{id:"llm",owned_by:"LUMI",weight_format:"FTW",vision:true}],
    focusWeChatReview:async (_id,_signal,checkOnly)=>checkOnly ? foreground : true,
    windowsDesktop:async(name,input,ctx)=>{
      assert.deepEqual(input,{...args,image_index:1});
      assert.deepEqual(ctx.files,[file]);
      assert.equal(ctx.image,"data:image/jpeg;base64,"+jpeg);
      seen.push(ctx.preview ? "preview" : "submit");
      return {ok:true,revision:"client",verified:true,message:"ok"};
    }});
  const input={...turn,botId:null,workspaceTools:false,desktopTools:true,systemPrompt:"",temperature:0,maxTokens:128,
    messages:[{role:"user",content:"看一下附件",jpegImages:[jpeg],files:[file]},{role:"assistant",content:"测试说明"},
      {role:"user",content:"把刚才的图片和提取的信息、文件一起发送给我的微信"}]};
  const res=await request(host,"local-chat",input,auth);
  for await(const line of createInterface({input:Readable.fromWeb(res.body)})){
    const f=JSON.parse(line);
    if(f.type!=="localAction")continue;
    assert.equal(f.proposal.wechatReview,true);
    assert.ok(f.proposal.detail.includes("sample.bin（4 B）"));
    const review={id:f.proposal.id,requestId:input.requestId};
    assert.equal((await request(host,"local-action-focus",review,{...auth,"x-dapa-native-workbench-device":"phone"})).status,403);
    assert.equal((await request(host,"local-action-focus",review,auth)).status,200);
    const allow={...review,output:"allow-desktop-action"};
    assert.equal((await request(host,"local-action-result",allow,auth)).status,409);
    assert.deepEqual(seen,["preview"]);
    foreground=true;
    assert.equal((await request(host,"local-action-result",allow,auth)).status,200);
    assert.equal((await request(host,"local-action-result",allow,auth)).status,409);
  }
  assert.deepEqual(seen,["preview","submit"]);
  for(const bad of [{name:"../bad",contentBase64:"AA=="},{name:"x",contentBase64:"BAD"}]){
    const invalid={...input,messages:[{role:"user",content:"send",files:[bad]}]};
    assert.equal((await request(host,"local-chat",invalid,auth)).status,400);
  }
});

test("a paperclip photo and document share the text-only model's WeChat review", async t => {
  const files = [{name:"photo.jpg",contentBase64:"/9j/2Q=="}, {name:"note.txt",contentBase64:"dGVzdA=="}];
  const args = {contact:"Test Contact",text:"mixed",file_indices:[1,2]};
  const {host} = await setup(t,(_,body) => {
    const def = body.tools.find(tool => tool.function.name === "wechat_send_message").function;
    assert.ok(def.parameters.properties.file_indices);
    assert.equal(def.parameters.properties.image_index, undefined);
    return [{delta:{tool_calls:[{index:0,id:"send",function:{name:def.name,arguments:JSON.stringify(args)}}]},finish_reason:"tool_calls"}];
  },{hostDevice:"linux",windowsDesktop:async (name, actual, ctx) => {
    assert.equal(name,"wechat_send_message");
    assert.deepEqual(actual,args);
    assert.deepEqual(ctx.files,files);
    return {ok:true,revision:"checked",verified:true,message:"ok"};
  }});
  const input = {...turn,botId:null,workspaceTools:false,desktopTools:true,systemPrompt:"",temperature:0,maxTokens:128,
    messages:[{role:"user",content:"通过微信把图片和文字、文件一起发送给 Test Contact",files}]};
  const res = await request(host,"local-chat",input,auth);
  let reviews = 0;
  for await (const line of createInterface({input:Readable.fromWeb(res.body)})) {
    const frame = JSON.parse(line);
    if (frame.type !== "localAction") continue;
    reviews++;
    assert.ok(frame.proposal.detail.includes("photo.jpg") && frame.proposal.detail.includes("note.txt"));
    assert.match(frame.proposal.detail,/正文：\nmixed/);
    const decision = {id:frame.proposal.id,requestId:input.requestId,output:"allow-desktop-action"};
    assert.equal((await request(host,"local-action-result",decision,auth)).status,200);
  }
  assert.equal(reviews,1);
});

test("WeChat continuations keep literal punctuation and defer new recipients or compound instructions", () => {
  assert.equal(weChatFollowupText("并发送“你好”"),"你好");
  assert.equal(weChatFollowupText("再给他发一句「  图片和文字\n第二行  」。"),"  图片和文字\n第二行  ");
  assert.equal(weChatFollowupText("再发给她一条：收到，谢谢！"),"收到，谢谢！");
  for (const other of ["并发送给小李“你好”","并发送“你好”给“小李”","别发送“你好”","再发送“你好”吗？","把上一张图也发给他"]) {
    assert.equal(weChatFollowupText(other),undefined);
  }
});

test("a quoted WeChat follow-up reviews only the new literal text for the previous recipient", async t => {
  const contact = "测试好友";
  const observed = [];
  const {host,received} = await setup(t, undefined, {
    hostDevice:"windows",modelCards:[{id:"llm",owned_by:"LUMI",weight_format:"FTW",vision:true}],
    windowsDesktop:async (name,args,ctx) => {
      assert.equal(name,"wechat_send_message");
      observed.push(ctx.preview ? "preview" : "send");
      assert.deepEqual(args,{contact,text:"你好"});
      assert.equal(ctx.image,undefined);
      assert.equal(ctx.files,undefined);
      return ctx.preview ? {ok:true,revision:"matched"} : {ok:true,verified:true,message:"聊天回显"};
    },
  });
  const history = [{role:"user",content:"这张图发送到微信好友“测试好友”",jpegImages:[Buffer.from([255,216,255,224,255,217]).toString("base64")]},
    {role:"assistant",content:"已在微信「测试好友」核对新增的图片。"}];
  const input = {...turn,botId:null,workspaceTools:false,desktopTools:true,temperature:0,maxTokens:128,systemPrompt:"",
    previousWeChatSend:{status:"done",contact},messages:[...history,{role:"user",content:"并发送“你好”"}]};
  const reply = await request(host,"local-chat",input,auth);
  let reviews=0, verifiedContact;
  for await (const line of createInterface({input:Readable.fromWeb(reply.body)})) {
    const frame=JSON.parse(line);
    if (frame.type==="tool" && frame.status==="done") verifiedContact=frame.wechatContact;
    if (frame.type!=="localAction") continue;
    reviews++;
    assert.ok(frame.proposal.detail.includes("收件人："+contact+"\n正文：\n你好"));
    assert.equal(frame.proposal.image,undefined);
    await request(host,"local-action-result",{id:frame.proposal.id,requestId:input.requestId,output:"allow-desktop-action"},auth);
  }
  assert.equal(reviews,1);
  assert.deepEqual(observed,["preview","send"]);
  assert.equal(verifiedContact,contact);
  assert.equal(received.length,0);
  for (const status of ["done","unconfirmed"]) {
    const retry=await request(host,"local-chat",{...input,previousWeChatSend:{status,contact},
      messages:[...history,{role:"user",content:"重试"}]},auth);
    assert.doesNotMatch(await retry.text(),/"localAction"/);
  }
  assert.equal(received.length,0);
});

test("invalid WeChat send arguments return a message-specific error before desktop access", async t => {
  const {host}=await setup(t,()=>[{delta:{tool_calls:[{index:0,id:"send",function:{
    name:"wechat_send_message",arguments:JSON.stringify({contact:"文件传输助手",text:" "})
  }}]},finish_reason:"tool_calls"}],{hostDevice:"windows",windowsDesktop:()=>assert.fail("unexpected desktop access")});
  const res=await request(host,"local-chat",{...turn,botId:null,systemPrompt:"",workspaceTools:false,desktopTools:true,
    temperature:0,maxTokens:128,messages:[{role:"user",content:"发送微信消息"}]},auth);
  const frames=await res.text();
  assert.match(frames,/微信联系人名称.*消息正文/);
  assert.doesNotMatch(frames,/localAction|起止时间/);
});

test("a Windows roundup followed by WeChat delivery uses fresh sources and a separate send review", async t => {
  const prompt = "查一下最近的 breaking news，发送给我微信的“文件传输助手”";
  const source = {title:"当日测试报道",url:"https://news.cctv.com/fixture.shtml",excerpt:"当日发布"};
  const args = {contact:"文件传输助手",text:source.title+" "+source.url};
  const offered = [];
  let noSources = false, reads = 0, previews = 0, sends = 0, general = 0;
  const {host} = await setup(t, (_,body) => {
    const names = body.tools?.map(tool => tool.function.name) || [];
    offered.push(names);
    if (!names.includes("wechat_send_message") || !body.messages.at(-1).content?.includes(source.title))
      return [{delta:{content:"summary"},finish_reason:"stop"}];
    return [{delta:{tool_calls:[{index:0,id:"send",function:{name:"wechat_send_message",arguments:JSON.stringify({
      ...args, text:"当日测试报道 https://news.cctv.com/11--9/broken.shtml",
    })}}]},finish_reason:"tool_calls"}];
  },{hostDevice:"windows",readNews:async () => {
    reads++;
    if (noSources) throw Object.assign(Error(),{code:"native_news_no_current_articles"});
    return {provider:"央视新闻",sources:[source]};
  },searchWeb:async () => { general++; return {provider:"fixture",sources:[]}; },
  windowsDesktop:async (name,input,ctx) => {
    assert.equal(name,"wechat_send_message"); assert.deepEqual(input,args);
    if (ctx.preview) { previews++; return {ok:true,message:"已核对聊天",revision:"target"}; }
    sends++; return {ok:true,message:"sent"};
  }});
  for (const [webSearch,desktopTools,empty,expected] of [
    [true,true,false,["chat-browser","chat-desktop"]],[true,false,false,["chat-browser"]],
    [true,true,true,["chat-browser"]],[false,true,false,[]],
  ]) {
    noSources=empty;
    const input = {...turn,botId:null,systemPrompt:"",workspaceTools:true,webSearch,desktopTools,temperature:0,maxTokens:256,
      messages:[{role:"assistant",content:"上一轮桌面未开启，搜索没有来源。"},{role:"user",content:prompt}]};
    const response = await request(host,"local-chat",input,auth);
    const reviews=[], frames=[];
    for await (const line of createInterface({input:Readable.fromWeb(response.body)})) {
      if (!line.trim()) continue;
      const frame=JSON.parse(line); frames.push(frame);
      if (frame.type !== "localAction") continue;
      const p=frame.proposal; reviews.push(p.kind);
      if (p.kind === "chat-desktop") { assert.ok(p.detail.includes(args.text)); assert.ok(p.detail.includes(args.contact)); }
      await request(host,"local-action-result",{id:p.id,requestId:input.requestId,output:p.kind==="chat-browser"?"allow-browser-action":"declined"},auth);
    }
    assert.equal(frames.at(-1)?.type,"done");
    assert.deepEqual(reviews,expected);
    assert.equal(frames.some(f=>f.type==="sources"),webSearch && !empty);
  }
  assert.ok(offered.some(names=>names.includes("wechat_send_message") && !names.includes("windows_apps")));
  assert.deepEqual([reads,general,previews,sends],[3,0,1,0]);
});

test("a requested Linux window inventory is read before the model can describe it", async t => {
  let reads=0;
  const {host}=await setup(t,(_,body)=>[{delta:{content:body.messages.at(-1).role === "tool" ? "read inventory" : "guessed"},finish_reason:"stop"}],
    {hostDevice:"linux", windowsDesktop:async name=>{assert.equal(name,"windows_apps");reads++;return {ok:true,message:"no windows"};}});
  const input={...turn,botId:null,systemPrompt:"",workspaceTools:false,temperature:0,maxTokens:128,
    messages:[{role:"user",content:"请列出本机可见窗口"}]};
  for (const enabled of [false,true]) {
    const response=await request(host,"local-chat",{...input,desktopTools:enabled},auth);
    assert.match(await response.text(),enabled ? /read inventory/ : /guessed/);
    assert.equal(reads,Number(enabled));
  }
});

test("Windows app discovery returns to the model instead of streaming window JSON as the answer", async t => {
  const {host}=await setup(t,(_,body)=>body.messages.at(-1).role === "tool"
    ? [{delta:{content:"微信已打开。"},finish_reason:"stop"}]
    : [{delta:{tool_calls:[{index:0,id:"apps",function:{name:"windows_apps",arguments:"{}"}}]},finish_reason:"tool_calls"}],
  {hostDevice:"windows",windowsDesktop:async ()=>({ok:true,message:'[{"window_id":"123:456","app":"Weixin"}]'})});
  const res=await request(host,"local-chat",{...turn,botId:null,systemPrompt:"",workspaceTools:true,desktopTools:true,temperature:0,maxTokens:256,
    messages:[{role:"user",content:"微信开着吗？"}]},auth);
  const result=await res.text();
  assert.match(result,/微信已打开/); assert.doesNotMatch(result,/window_id/);
});

for (const device of ["linux","windows"]) test(device+" sends mail only with the switch and explicit confirmation",async t => {
  const account = {email:"sender@gmail.com",password:"abcd efgh ijkl mnop"};
  const {createPortableMail} = await import("./mail.mjs");
  let sends = 0;
  const mail = createPortableMail({deliver:async (io,envelope) => {
    assert.deepEqual(envelope,{to:"recipient@qq.com",subject:"演示",body:"模拟内容"});
    assert.equal(io.account.password,account.password);
    io.step("填写邮件","running");
    if (!await io.confirm(envelope.to+"\\n"+envelope.subject+"\\n"+envelope.body)) return {isError:true,text:"取消发送"};
    sends++; return {sent:true};
  }});
  const {host,received} = await setup(t,(_,body) => {
    const names = (body.tools || []).map(t=>t.function.name);
    assert.ok(!names.some(name => name.startsWith("outlook_")));
    if (!names.includes("mail_send")) return [{delta:{content:"工具已关闭"},finish_reason:"stop"}];
    return [{delta:{tool_calls:[{index:0,id:"mail",function:{name:"mail_send",arguments:JSON.stringify({to:"recipient@qq.com",subject:"演示",body:"模拟内容"})}}]},finish_reason:"tool_calls"}];
  },{hostDevice:device,mail});
  const input={...turn,botId:null,workspaceTools:false,systemPrompt:"",temperature:0,maxTokens:128};
  mail.configure({conversationId:turn.conversationId,...account});
  assert.match(await (await request(host,"local-chat",input,auth)).text(),/工具已关闭/);
  assert.match(await (await request(host,"local-chat",{...input,conversationId:"other",mailTools:true},auth)).text(),/邮箱账号/);
  for (const allow of [false,true]) {
    const res=await request(host,"local-chat",{...input,mailTools:true},auth);
    const frames=[];
    for await(const line of createInterface({input:Readable.fromWeb(res.body)})){
      const frame=JSON.parse(line); frames.push(frame);
      if(frame.type === "localAction"){
        assert.match(frame.proposal.detail,/recipient@qq.com/);
        await request(host,"local-action-result",{requestId:turn.requestId,id:frame.proposal.id,output:allow?"allow-mail-action":"declined"},auth);
      }
    }
    assert.equal(sends,Number(allow));
    assert.ok(frames.some(f=>f.type==="activity"));
    assert.match(frames.find(f=>f.type==="delta").text,allow?/已发送/:/取消/);
    assert.ok(!JSON.stringify([frames,received]).includes(account.password));
  }
  mail.configure({conversationId:turn.conversationId,forget:true});
  assert.match(await (await request(host,"local-chat",{...input,mailTools:true},auth)).text(),/邮箱账号/);
});

test("Windows mail invitations require both tools and a local approval of the verified link and recipient",async t => {
  const name = "tencent_meeting_email_invite";
  const email = "fixture@example.org";
  const url = "https://meeting.tencent.com/dm/fixture-only";
  let sent = 0;
  const {host} = await setup(t,(_,body)=>{
    if (!body.tools?.some(tool=>tool.function.name === name)) return [{delta:{content:"no tool"},finish_reason:"stop"}];
    return [{delta:{tool_calls:[{index:0,id:"invite",function:{name,arguments:JSON.stringify({meeting_id:"123",email})}}]},finish_reason:"tool_calls"}];
  },{hostDevice:"windows",meetingTool:async ()=>({ok:true,join_url:url,subject:"Fixture",start:"10:00",end:"11:00"}),
    mail:{send:async (id,args,{review})=>{
      assert.equal(id,turn.conversationId); assert.equal(args.to,email); assert.match(args.body,/fixture-only/);
      if (!await review([args.to,args.subject,args.body].join("\n"), "确认发送")) return {ok:false,message:"取消"};
      sent++; return {ok:true,message:"accepted"};
    }}});
  const input = {...turn,botId:null,workspaceTools:false,systemPrompt:"",temperature:0,maxTokens:128,mailTools:true};
  assert.doesNotMatch(await (await request(host,"local-chat",input,auth)).text(),/localAction/);
  for (const decision of ["declined","allow-mail-action"]) {
    const response = await request(host,"local-chat",{...input,meetingTools:true},auth);
    for await(const line of createInterface({input:Readable.fromWeb(response.body)})) {
      const frame = JSON.parse(line);
      if (frame.type !== "localAction") continue;
      assert.match(frame.proposal.detail,/fixture@example.org/);
      assert.match(frame.proposal.detail,/fixture-only/);
      const answer = {id:frame.proposal.id,requestId:turn.requestId,output:decision};
      assert.equal((await request(host,"local-action-result",answer,{...auth,"x-dapa-native-workbench-device":"phone"})).status,403);
      await request(host,"local-action-result",answer,auth);
    }
    assert.equal(sent,decision === "declined" ? 0 : 1);
  }
});

test("native model preparation is restricted to the Mac, workspace and fixed FTW manager paths", async (t) => {
  const calls = [];
  const modelId = "dapa/qwen3.5-0.8b-4bit";
  const { host } = await setup(t, undefined, { modelDownload: async (path, body) => {
    calls.push([path, body]);
    if (path === "catalog") return { models: [], installedModels: [], currentJob: null };
    return { job: { model: body.model ?? "dapa/imported-model" } };
  } });
  const catalog = { workspaceId: "space", action: "catalog" };
  assert.equal((await request(host, "model-downloads", catalog)).status, 401);
  assert.equal((await request(host, "model-downloads", catalog,
    { ...auth, "x-dapa-native-workbench-device": "paired" })).status, 403);
  assert.equal((await request(host, "model-downloads", { ...catalog, workspaceId: "other" }, auth)).status, 409);
  assert.equal((await request(host, "model-downloads", { ...catalog, url: "https://fixture.invalid" }, auth)).status, 400);
  assert.equal((await request(host, "model-downloads", { ...catalog, action: "download", modelId: "qwen3:4b" }, auth)).status, 400);
  const folder = "/Users/example/Downloads/本地模型 Qwen";
  const importing = { ...catalog, action: "import", path: folder };
  assert.equal((await request(host, "model-downloads", importing)).status, 401);
  assert.equal((await request(host, "model-downloads", importing,
    { ...auth, "x-dapa-native-workbench-device": "paired" })).status, 403);
  for (const path of ["./downloads/weights", "https://huggingface.co/weights", "/local/model\u0000", "/" + "a".repeat(4096)]) {
    assert.equal((await request(host, "model-downloads", { ...importing, path }, auth)).status, 400);
  }
  assert.equal((await request(host, "model-downloads", { ...importing, name: "unchecked" }, auth)).status, 400);
  assert.deepEqual(await (await request(host, "model-downloads", catalog, auth)).json(),
    { models: [], installedModels: [], currentJob: null });
  assert.deepEqual(await (await request(host, "model-downloads", { ...catalog, action: "download", modelId }, auth)).json(),
    { job: { model: modelId } });
  assert.deepEqual(await (await request(host, "model-downloads", importing, auth)).json(),
    { job: { model: "dapa/imported-model" } });
  assert.deepEqual(calls, [["catalog", undefined], ["download", { model: modelId }], ["import", { path: folder }]]);
});

test("local FTW trials bind a recoverable request ID and stay outside the paired and tool routes", async (t) => {
  const calls = [];
  const id = "7e5cf840-ff34-4b9e-9bec-84375fd3d2cc";
  const modelId = "dapa/deepseek-v4-pro";
  const { host } = await setup(t, undefined, { modelTrial: async (path, body, _signal, workspaceId) => {
    calls.push([path, body, workspaceId]);
    return path === "trials" ? { models: [] } : { job: { id, modelId, status: "running" } };
  } });
  const catalog = { workspaceId: "space", action: "catalog" };
  const run = { ...catalog, action: "run", id, modelId, prompt: "short fixture" };
  assert.equal((await request(host, "model-trials", catalog)).status, 401);
  assert.equal((await request(host, "model-trials", catalog,
    { ...auth, "x-dapa-native-workbench-device": "paired" })).status, 403);
  assert.equal((await request(host, "model-trials", { ...run, workspaceId: "other" }, auth)).status, 409);
  for (const invalid of [{ ...run, id: "../escape" }, { ...run, tools: [] }, { ...run, prompt: "界".repeat(80) }]) {
    assert.equal((await request(host, "model-trials", invalid, auth)).status, 400);
  }
  assert.deepEqual(await (await request(host, "model-trials", catalog, auth)).json(), { models: [] });
  assert.equal((await (await request(host, "model-trials", run, auth)).json()).job.id, id);
  for (const action of ["status", "cancel"]) {
    assert.equal((await request(host, "model-trials", { ...catalog, action, id }, auth)).status, 200);
  }
  assert.deepEqual(calls, [
    ["trials", undefined, "space"], ["trials/run", { id, modelId, prompt: run.prompt }, "space"],
    ["trials/" + id, undefined, "space"], ["trials/" + id + "/cancel", {}, "space"],
  ]);
});

test("verified Windows and Linux workers receive automatic context management", async t => {
  for (const device of ["windows", "linux"]) {
    const { host, received } = await setup(t, undefined, {
      providerDevice: device, hostDevice: device,
      modelCards: [{ id: "llm", owned_by: "local", lumi_runtime: "native", instance_id: "worker", weight_format: "FTW" }],
    });
    const response = await request(host, "chat", turn, auth);
    assert.equal(response.status, 200);
    await response.text();
    assert.equal(received.at(-1)?.context_management, "auto");
  }
});

test("native catalog and chat require verified FTW on the local LUMI route", async (t) => {
  const { host, received } = await setup(t, undefined, {
    modelCards: [
      { id: "llm", owned_by: "LUMI", weight_format: "FTW" },
      { id: "old-lumi", owned_by: "LUMI" },
      { id: "wrong-format", owned_by: "LUMI", weight_format: "GGUF" },
      { id: "wrong-owner", owned_by: "other", weight_format: "FTW" },
    ],
  });
  const modelFields = { engine: "Fixture", device: "mac", location: "local", source: "lumi", imageLimit: 0 };
  const catalog = await (await request(host, "catalog", null, auth)).json();
  assert.deepEqual(catalog.models, [
    { ...modelFields, id: "lumi:llm", name: "llm", weightFormat: "FTW", availability: "loaded" },
  ]);
  assert.deepEqual(catalog.unavailableModels, ["old-lumi", "wrong-format"].map((id) => ({
    ...modelFields, id: "lumi:" + id, name: id, availability: "format-unverified",
  })));
  for (const id of ["old-lumi", "wrong-format", "wrong-owner"]) {
    const blocked = await request(host, "chat", { ...turn, modelId: "lumi:" + id }, auth);
    assert.equal(blocked.status, 409);
    assert.equal((await blocked.json()).error, id === "wrong-owner" ? "model_unavailable" : "model_format_unverified");
  }
  assert.equal(received.length, 0);
});

test("legacy FTW evidence requires the exact registered live process and complete owned archive", async (t) => {
  const uid = process.getuid?.();
  if (!uid) return t.skip("requires a non-root desktop user");
  const home = mkdtempSync(join(tmpdir(), "dapa-legacy-lumi-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const directory = join(home, "Library", "Application Support", "LUMI-local");
  const label = "local.lumi.qwen36-35b";
  const executable = join(directory, "bin", "lumi-apple-serve");
  const model = join(directory, "Models", "qwen36-35b");
  const registration = join(directory, label + ".plist");
  const manifest = join(model, "freetoken_weight.json");
  const file = "freetoken-00000.ftw";
  const shard = join(model, file);
  mkdirSync(join(directory, "bin"), { recursive: true, mode: 0o700 });
  mkdirSync(model, { recursive: true, mode: 0o700 });
  writeFileSync(executable, "fixture executable", { mode: 0o700 });
  writeFileSync(registration, "fixture registration", { mode: 0o600 });
  writeFileSync(shard, "owned", { mode: 0o600 });
  const archive = { format: "freetoken_weight", version: 1, total_bytes: 5,
    shards: [{ file, global_off: 0, nbytes: 5 }] };
  writeFileSync(manifest, JSON.stringify(archive), { mode: 0o600 });
  const binary = statSync(executable);
  const args = [executable, "--model-dir", model, "--model-id", "qwen36-35b",
    "--host", "127.0.0.1", "--port", "8080"];
  const pid = "456";
  const command = args.join(" ");
  const started = "Mon Nov 16 15:13:03 2026";
  const outputs = { plist: JSON.stringify({ Label: label, ProgramArguments: args }),
    launch: [`\tpath = ${registration}`, "\tstate = running", `\tprogram = ${executable}`, `\tpid = ${pid}`].join("\n"),
    socket: `p${pid}\nf4\nn127.0.0.1:8080`, process: `${uid} ${started} ${command}`,
    mappings: `p${pid}\nftxt\nD0x${binary.dev.toString(16)}\ni${binary.ino}\nn${executable}` };
  const execute = async (tool, args) => {
    const reply = { "/usr/bin/plutil": "plist", "/bin/launchctl": "launch", "/bin/ps": "process",
      "/usr/sbin/lsof": args.includes("-d") ? "mappings" : "socket" }[tool];
    assert.ok(reply);
    return { stdout: outputs[reply] };
  };
  const check = () => legacyLumiFTWEvidence({ home, uid, execute });
  const evidence = await check();
  assert.match(evidence.identity, /^[a-f0-9]{64}$/);
  assert.equal(evidence.vision, false);
  assert.deepEqual(await check(), evidence);
  const visionArgs = [...args, "--vision", "true"];
  outputs.plist = JSON.stringify({ Label: label, ProgramArguments: visionArgs });
  assert.equal(await check(), null);
  outputs.process = `${uid} ${started} ${visionArgs.join(" ")}`;
  assert.equal((await check()).vision, true);
  outputs.plist = JSON.stringify({ Label: label, ProgramArguments: args });
  outputs.process = `${uid} Mon Nov 16 15:13:04 2026 ${command}`;
  assert.notEqual((await check()).identity, evidence.identity);
  outputs.process = `${uid} ${started} ${command}`;
  for (const [field, invalid] of [
    ["launch", outputs.launch.replace(`\tpid = ${pid}`, "\tpid = 789")],
    ["socket", outputs.socket.replace("127.0.0.1", "*")],
    ["socket", outputs.socket + "\np789\nf4\nn127.0.0.1:8080"],
    ["process", `${uid} ${started} ${command} --model-dir /different`],
    ["mappings", outputs.mappings.replace(`i${binary.ino}`, `i${binary.ino + 1}`)],
    ["plist", JSON.stringify({ Label: label, ProgramArguments: [...args, "--model-id", "wrong-model"] })],
  ]) {
    const expected = outputs[field];
    outputs[field] = invalid;
    assert.equal(await check(), null, field);
    outputs[field] = expected;
  }
  chmodSync(shard, 0o622);
  assert.equal(await check(), null);
  chmodSync(shard, 0o600);
  writeFileSync(shard, "incomplete");
  assert.equal(await check(), null);
  writeFileSync(shard, "owned");
  writeFileSync(manifest, JSON.stringify({ ...archive, format: "GGUF" }));
  assert.equal(await check(), null);
});

test("managed LUMI registry yields prepared FTW and non-LUMI sources are never contacted", async (t) => {
  const managed = await setup(t, undefined, {
    providerKey: "lumi-managed",
    modelCards: [
      { id: "dapa/ready", owned_by: "LUMI", weight_format: "FTW" },
      { id: "dapa/contradictory", owned_by: "LUMI", weight_format: "GGUF" },
      { id: "dapa/old", owned_by: "LUMI" },
      { id: "dapa/runtime-missing", owned_by: "LUMI", weight_format: "FTW", availability: "runtime-unavailable" },
      { id: "arbitrary", owned_by: "LUMI" },
    ],
  });
  const catalog = await (await request(managed.host, "catalog", null, auth)).json();
  assert.deepEqual(catalog.models.map(({ id, weightFormat, availability }) => ({
    id, weightFormat, availability,
  })), [{ id: "lumi-managed:dapa/ready", weightFormat: "FTW", availability: "prepared" }]);
  assert.deepEqual(catalog.unavailableModels.map(({ id, weightFormat, availability }) => [id, weightFormat, availability]), [
    ["lumi-managed:dapa/contradictory", undefined, "format-unverified"],
    ["lumi-managed:dapa/old", undefined, "format-unverified"],
    ["lumi-managed:dapa/runtime-missing", "FTW", "runtime-unavailable"],
  ]);
  for (const [id, error] of [["dapa/old", "model_format_unverified"], ["dapa/runtime-missing", "model_unavailable"]]) {
    const rejected = await request(managed.host, "chat", { ...turn, modelId: "lumi-managed:" + id }, auth);
    assert.equal(rejected.status, 409);
    assert.equal((await rejected.json()).error, error);
  }
  assert.equal(managed.received.length, 0);
  const legacy = await setup(t, undefined, { providerKey: "ollama" });
  const legacyCatalog = await (await request(legacy.host, "catalog", null, auth)).json();
  assert.deepEqual(legacyCatalog.models, []);
  assert.deepEqual(legacyCatalog.unavailableModels, []);
  assert.equal((await request(legacy.host, "chat", { ...turn, modelId: "ollama:llm" }, auth)).status, 409);
  assert.equal(legacy.received.length, 0);
});

test("Mac local actions are proposed only on the dedicated route and bind the result to the current turn", async (t) => {
  const { host, received } = await setup(t, (_count, body) => {
    if (!body.tools?.some(({ function: tool }) => tool.name === "mac_project_command") ||
        body.messages.at(-1).role === "tool") {
      return [{ delta: { content: "done" }, finish_reason: "stop" }];
    }
    return [{ delta: { tool_calls: [{ index: 0, id: "fixture-call", function: {
      name: "mac_project_command", arguments: '{"command":"path"}',
    } }] }, finish_reason: "tool_calls" }];
  });
  const payload = { ...turn, localActions: ["command"] };
  const pairedRoute = await request(host, "chat", payload, auth);
  assert.match(await pairedRoute.text(), /"type":"done"/);
  assert.equal(received[0].tools.some(({ function: tool }) => tool.name === "mac_project_command"), false);
  const response = await request(host, "local-chat", payload, auth);
  assert.equal(response.status, 200);
  let pending = "";
  const decoder = new TextDecoder();
  for await (const chunk of response.body) {
    pending += decoder.decode(chunk, { stream: true });
    while (pending.includes("\n")) {
      const line = pending.slice(0, pending.indexOf("\n"));
      pending = pending.slice(line.length + 1);
      const frame = JSON.parse(line);
      if (frame.type !== "localAction") continue;
      assert.equal(frame.proposal.command, "path");
      const reply = { id: frame.proposal.id.toUpperCase(), requestId: turn.requestId, output: "approved fixture output" };
      assert.equal((await request(host, "local-action-result", { ...reply, requestId: "other" }, auth)).status, 409);
      assert.equal((await request(host, "local-action-result", reply, auth)).status, 200);
      assert.equal((await request(host, "local-action-result", reply, auth)).status, 409);
    }
  }
  assert.equal(received.at(-1).messages.at(-1).content, "approved fixture output");
});

test("a paper retry in Windows chat asks to fetch the requested edition and respects the search switch", async t => {
  const { host, received } = await setup(t, undefined, {hostDevice:"windows"});
  const input = {...turn, botId:null, workspaceTools:false, webSearch:false, temperature:0, maxTokens:128, systemPrompt:"", messages:[
    {role:"user", content:"查 2026-11-26 的 Hugging Face Daily Papers"},
    {role:"assistant", content:"2026-12-03 返回 0 篇。"},
    {role:"user", content:"你再查一次"},
  ]};
  const offline = await request(host,"local-chat",input,auth);
  assert.match(await offline.text(), /尚未查询 2026-11-26/);
  const online = await request(host,"local-chat",{...input, webSearch:true},auth);
  let reviews = 0;
  for await (const line of createInterface({input:Readable.fromWeb(online.body)})) {
    if (!line.trim()) continue;
    const frame = JSON.parse(line);
    if (frame.type !== "localAction") continue;
    reviews++;
    assert.match(frame.proposal.detail, /huggingface\.co 查询 2026-11-26/);
    const response = await request(host,"local-action-result",{requestId:input.requestId,id:frame.proposal.id,output:"declined"},auth);
    assert.equal(response.status,200);
  }
  assert.equal(reviews,1);
  assert.equal(received.length,0);
});

test("a large paper edition can fit a smaller context without fetching twice or dropping sources", async t => {
  const sources = Array.from({length:60}, (_,i) => ({title:"Paper "+i,url:"https://huggingface.co/papers/2611."+String(30000+i),excerpt:"Abstract ".repeat(40)}));
  let lookups = 0;
  const {host,received} = await setup(t,(round) => round === 1
    ? [{delta:{role:"assistant"}},{error:{type:"server_error",message:"Prompt (8146) plus output (2048) exceeds context 8192"}}]
    : [{delta:{content:"60 papers"},finish_reason:"stop"}], {
    hostDevice:"windows", readPapers:async date => {
      lookups++;
      recordToolTraffic(0,7913);
      return {provider:"Hugging Face Daily Papers", date, count:60, sources, page:"https://huggingface.co/papers/date/"+date};
    },
  });
  const input = {...turn, botId:null, workspaceTools:true, webSearch:true, temperature:0, maxTokens:2048, systemPrompt:"",
    messages:[{role:"user",content:"查查 2026-11-26 的 hf daily paper"}]};
  const response = await request(host,"local-chat",input,auth);
  const events = [];
  for await (const line of createInterface({input:Readable.fromWeb(response.body)})) {
    if (!line.trim()) continue;
    const event = JSON.parse(line);
    events.push(event);
    if (event.type === "localAction") {
      await request(host,"local-action-result",{requestId:input.requestId,id:event.proposal.id,output:"allow-browser-action"},auth);
    }
  }
  assert.equal(lookups,1);
  assert.deepEqual(events.filter(e=>e.type==="toolTraffic"),[{type:"toolTraffic",uploaded:0,downloaded:7913}]);
  assert.deepEqual(events.find(e=>e.type==="sources")?.sources,sources);
  assert.equal(events.filter(e=>e.type==="tool" && e.status==="running").length,1);
  assert.equal(events.at(-1).type,"done");
  assert.equal(received.length,2);
  const evidence = received.map(body => JSON.parse(body.messages.at(-1).content.split("\n")[1]));
  assert.match(received[0].messages[0].content,/Answer the user directly from the returned date/);
  assert.doesNotMatch(received[0].messages[0].content,/are: [^\n]*browser_search/);
  assert.deepEqual(evidence[0].sources,sources);
  assert.equal(evidence[1].count,60);
  assert.deepEqual(evidence[1].sources.map(s=>s.url),sources.map(s=>s.url));
  assert.ok(evidence[1].sources.every((s,i)=>s.title===sources[i].title && s.excerpt.length<sources[i].excerpt.length));
});

for (const [prompt, partial, expected] of [[512, false, [2048, 1536]], [2050, false, [2048]], [512, true, [2048]]]) {
  test(`context budget after ${prompt} prompt tokens, partial output ${partial}`, async t => {
    const {host, received} = await setup(t, round => round === 1 ? [
      ...(partial ? [{delta:{content:"partial"}}] : []),
      {error:{message:`Prompt (${prompt}) plus output (2048) exceeds context 2048`}},
    ] : [{delta:{content:"hello"},finish_reason:"stop"}], {hostDevice:"windows"});
    const response = await request(host,"local-chat",{...turn,botId:null,workspaceTools:false,
      temperature:0,maxTokens:2048,systemPrompt:""}, auth);
    const frames = (await response.text()).trim().split("\n").map(JSON.parse);
    assert.deepEqual(received.map(body => body.max_tokens),expected);
    if (response.status === 413) {
      assert.deepEqual(frames,[{error:"context_limit"}]);
    } else {
      assert.equal(frames.at(-1).type,expected.length === 2 ? "done" : "error");
    }
  });
}

test("general research bounds batched and duplicate lookups and returns an answer using the evidence", async t => {
  const searches=[];
  const answer="根据已查到的资料，可以分为模仿学习和强化学习。";
  const {host,received}=await setup(t,(round,body)=>{
    if (round>1 && !body.tools?.some(t=>t.function.name==="browser_search"))
      return [{delta:{content:answer},finish_reason:"stop"}];
    const queries=["robot learning"," Robot   Learning ","imitation learning","reinforcement learning","VLA","robotics survey"];
    return [{delta:{tool_calls:queries.map((query,index)=>({index,id:"q"+round+"-"+index,
      function:{name:"browser_search",arguments:JSON.stringify({query})}}))},finish_reason:"tool_calls"}];
  },{hostDevice:"windows",searchWeb:async query=>{
    searches.push(query);
    return {provider:"fixture",sources:[{title:query,url:"https://example.org/robotics",excerpt:"robot learning evidence"}]};
  }});
  const res=await request(host,"local-chat",{...turn,botId:null,workspaceTools:false,desktopTools:true,webSearch:true,temperature:0,
    systemPrompt:"",maxTokens:256,messages:[{role:"user",content:"现在常用的具身智能训练算法有哪些？"}]},auth);
  const frames=[];
  for await(const line of createInterface({input:Readable.fromWeb(res.body)})){
    const f=JSON.parse(line);frames.push(f);
    if(f.type==="localAction")await request(host,"local-action-result",{id:f.proposal.id,requestId:turn.requestId,output:"allow-browser-action"},auth);
  }
  assert.ok(searches.length>0 && searches.length<=4,JSON.stringify(searches));
  assert.equal(searches.filter(q=>q.toLowerCase().replace(/\s+/g," ").trim()==="robot learning").length,1);
  assert.equal(frames.filter(f=>f.type==="tool" && f.status==="done").length,searches.length);
  assert.equal(frames.at(-1)?.type,"done");
  assert.ok(frames.some(f=>f.text===answer));
  assert.match(JSON.stringify(received.at(-1).messages),/robot learning evidence/);
});

test("an approved Chinese schedule lookup can recover from an empty index within the same turn", async t => {
  const query="2026 中国数学奥林匹克 决赛 日程";
  const followup="2026 中国数学奥林匹克 闭幕报道";
  const source={title:"本届竞赛日程",url:"https://example.org/schedule",excerpt:"闭幕式安排在11月29日"};
  const providers=[];
  const {host,received}=await setup(t,(_round,body)=>{
    const evidence=body.messages.filter(m=>m.role==="tool");
    if (evidence.length && (evidence.length>1 || !evidence[0].content.includes(source.url)))
      return [{delta:{content:"主办方日程安排在11月29日闭幕。"},finish_reason:"stop"}];
    return [{delta:{tool_calls:[{index:0,id:"schedule"+evidence.length,function:{name:"browser_search",
      arguments:JSON.stringify({query:evidence.length ? followup : query})}}]},finish_reason:"tool_calls"}];
  },
  {hostDevice:"windows",searchWeb:async (value,options)=>{
    assert.equal(value,providers.length ? followup : query);
    providers.push(value);
    return {provider:"360搜索",sources:[source]};
  }});
  for (const allow of [false,true]) {
    const res=await request(host,"local-chat",{...turn,botId:null,workspaceTools:false,webSearch:true,temperature:0,maxTokens:256,systemPrompt:"",
      messages:[{role:"user",content:"今年 CMO 何时闭幕？"}]},auth);
    assert.equal(res.status,200);
    const frames=[];
    for await (const line of createInterface({input:Readable.fromWeb(res.body)})) {
      const f=JSON.parse(line);frames.push(f);
      if (f.type==="localAction") {
        assert.match(f.proposal.detail,/必应中国.*360搜索.*搜狗.*Mwmbl/);
        await request(host,"local-action-result",{id:f.proposal.id,requestId:turn.requestId,output:allow?"allow-browser-action":"declined"},auth);
      }
    }
    assert.deepEqual(providers,allow?[query,followup]:[]);
    assert.equal(frames.filter(f=>f.type==="localAction").length,allow?2:1);
    assert.equal(frames.some(f=>f.provider==="360搜索" && f.sources[0].url===source.url),allow);
    assert.equal(frames.at(-1).type,"done");
  }
  assert.match(received.at(-1).messages.at(-1).content,/闭幕式安排在11月29日/);
});

test("a Chinese schedule request can use an acronym-only search and refine it with WeChat disabled", async t => {
  const queries = ["CPhO 2026", "全国中学生物理竞赛 通知 预赛 复赛 决赛"];
  const source = {title:"竞委会通知",url:"https://example.org/notice",excerpt:"9月5日预赛，9月19日复赛"};
  const lookups = [];
  const {host} = await setup(t, (_round,body) => {
    assert.ok(!body.tools?.some(tool => tool.function.name.startsWith("wechat_")));
    const count = body.messages.filter(message => message.role === "tool").length;
    if (count === queries.length) {
      assert.match(body.messages.at(-1).content,/9月19日/);
      return [{delta:{content:source.excerpt},finish_reason:"stop"}];
    }
    return [{delta:{tool_calls:[{index:0,id:"lookup"+count,function:{name:"browser_search",
      arguments:JSON.stringify({query:queries[count]})}}]},finish_reason:"tool_calls"}];
  },{hostDevice:"windows",searchWeb:async (query,options) => {
    assert.ok(options.signal);
    lookups.push(query);
    if (lookups.length === 1) throw Object.assign(Error("empty"),{code:"native_web_search_no_results"});
    return {provider:"360搜索",sources:[source]};
  }});
  const res=await request(host,"local-chat",{...turn,botId:null,workspaceTools:false,desktopTools:false,
    webSearch:true,temperature:0,maxTokens:256,systemPrompt:"",
    messages:[{role:"user",content:"查一下今年 CPhO 的日程，并发给我的微信"}]},auth);
  assert.equal(res.status,200);
  const frames=[];
  for await (const line of createInterface({input:Readable.fromWeb(res.body)})) {
    const event=JSON.parse(line);
    frames.push(event);
    if (event.type === "localAction") {
      assert.ok(event.proposal.detail.includes(queries[lookups.length]));
      assert.match(event.proposal.detail,/360搜索/);
      assert.doesNotMatch(event.proposal.detail,/微信/);
      await request(host,"local-action-result",{id:event.proposal.id,requestId:turn.requestId,output:"allow-browser-action"},auth);
    }
  }
  assert.deepEqual(lookups,queries);
  assert.ok(frames.some(event=>event.type==="sources" && event.sources[0].url===source.url));
  assert.equal(frames.at(-1).type,"done");
});

test("excess lookups in a mixed batch leave the requested WeChat review intact", async t => {
  const queries=Array.from({length:10},(_,index)=>({index,id:"read"+index,function:{
    name:"browser_search",arguments:JSON.stringify({query:"robot learning "+index})}}));
  const send={index:10,id:"send",function:{name:"wechat_send_message",arguments:JSON.stringify({contact:"文件传输助手",text:"测试摘要"})}};
  let lookups=0;
  const {host}=await setup(t,()=>[{delta:{tool_calls:[...queries,send]},finish_reason:"tool_calls"}],{
    hostDevice:"windows",
    searchWeb:async query=>({provider:"fixture",sources:[{title:query,url:"https://example.org/"+ ++lookups,excerpt:"research"}]}),
    windowsDesktop:async (_name,_args,ctx)=>{
      assert.equal(ctx.preview,true);
      return {ok:true,message:"已核对联系人",revision:"target"};
    },
  });
  const response=await request(host,"local-chat",{...turn,botId:null,workspaceTools:false,desktopTools:true,webSearch:true,
    systemPrompt:"",temperature:0,maxTokens:256,messages:[{role:"user",content:"查几篇机器人学习资料，把摘要发送给微信文件传输助手"}]},auth);
  assert.equal(response.status,200);
  const reviews=[], frames=[];
  for await(const line of createInterface({input:Readable.fromWeb(response.body)})) {
    const frame=JSON.parse(line); frames.push(frame);
    if(frame.type!=="localAction")continue;
    const p=frame.proposal; reviews.push(p.kind);
    await request(host,"local-action-result",{id:p.id,requestId:turn.requestId,
      output:p.kind==="chat-browser"?"allow-browser-action":"declined"},auth);
  }
  assert.equal(lookups,4);
  assert.equal(reviews.at(-1),"chat-desktop");
  assert.equal(frames.at(-1).type,"done");
});

for (const [topic,expectedProviders] of [["topic",["topic 1","topic 2"]],["赛事",["赛事 1","赛事 2"]]]) {
  test(`two empty searches stop further reads and leave a final tool-free generation (${topic})`, async t => {
    const providers=[];
    const {host,received}=await setup(t,(n,body)=>body.tools ? [{delta:{tool_calls:[{index:0,id:"r"+n,
      function:{name:"browser_search",arguments:JSON.stringify({query:topic+" "+n})}}]},finish_reason:"tool_calls"}] :
      [{delta:{content:"检索未找到可靠来源。"},finish_reason:"stop"}],
      {hostDevice:"windows",searchWeb:async (_query,options)=>{
        providers.push(_query);
        throw Object.assign(new Error("empty"),{code:"native_web_search_no_results"});
      }});
    const res=await request(host,"local-chat",{...turn,botId:null,webSearch:true,workspaceTools:true,temperature:0,
      maxTokens:256,systemPrompt:"",messages:[{role:"user",content:"查询相关文献"}]},auth);
    const frames=[];
    for await (const line of createInterface({input:Readable.fromWeb(res.body)})) {
      const f=JSON.parse(line);frames.push(f);
      if(f.type==="localAction")await request(host,"local-action-result",{id:f.proposal.id,requestId:turn.requestId,output:"allow-browser-action"},auth);
    }
    assert.deepEqual(providers,expectedProviders);
    assert.equal(received.at(-1).tools,undefined);
    assert.equal(frames.at(-1).type,"done");
    assert.ok(frames.some(f=>f.text==="检索未找到可靠来源。"));
  });
}

test("Windows chat exposes search on request and returns sources only for approved queries", async t => {
  const searched = [];
  const { host, received } = await setup(t, (_round, body) => {
    if (!body.tools || body.messages.at(-1).role === "tool") return [{ delta: { content: "answer" }, finish_reason: "stop" }];
    return [{ delta: { tool_calls: [{ index: 0, id: "s", function: { name: "browser_search",
      arguments: JSON.stringify({ query: "Python language" }) } }] }, finish_reason: "tool_calls" }];
  }, { hostDevice: "windows", searchWeb: async query => {
    searched.push(query);
    return { provider: "Mwmbl", sources: [{ title: "Python", url: "https://www.python.org/" }] };
  } });
  const catalog = await (await request(host, "local-catalog", null, auth)).json();
  assert.equal(catalog.chatWebSearch, true);
  assert.equal(catalog.nativeBrowser, false);
  const body = { ...turn, botId: null, localActions: [] };
  await (await request(host, "local-chat", body, auth)).text();
  assert.equal(received.at(-1).tools, undefined);
  for (const allowed of [false, true]) {
    const r = await request(host, "local-chat", { ...body, localActions: ["chat-browser"] }, auth);
    const events = [];
    for await (const line of createInterface({ input: Readable.fromWeb(r.body) })) {
      const event = JSON.parse(line);
      events.push(event);
      if (event.type !== "localAction") continue;
      assert.match(event.proposal.detail, /Python language/);
      assert.deepEqual(searched, []);
      const answer = await request(host, "local-action-result", { requestId: body.requestId, id: event.proposal.id,
        output: allowed ? "allow-browser-action" : "declined" }, auth);
      assert.equal(answer.status, 200);
    }
    assert.deepEqual(received.at(-1).tools.map(t => t.function.name), ["browser_search"]);
    assert.equal(events.at(-1).type, "done");
    assert.equal(events.some(e => e.type === "sources" && e.sources[0].url === "https://www.python.org/"), allowed);
    assert.equal(searched.length, Number(allowed));
  }
});

test("ordinary chat chooses browser tools, receives observations and respects a declined click", async (t) => {
  const calls = [
    ["browser_search", { query: "opening hours" }], ["browser_navigate", { url: "https://example.org/" }],
    ["browser_click", { target: "hours" }], ["browser_click", { target: "closed" }],
    ["browser_search_baidu", { query: "北京大学 & 新闻" }],
  ];
  const operations = [];
  const { host, received } = await setup(t, (round, body) => {
    if (!body.tools || round > calls.length) return [{ delta: { content: "answer" }, finish_reason: "stop" }];
    const [name, args] = calls[round - 1];
    return [{ delta: { tool_calls: [{ index: 0, id: "call-" + round, function: { name, arguments: JSON.stringify(args) } }] },
      finish_reason: "tool_calls" }];
  }, {
    searchWeb: async query => ({ provider: "fixture", sources: [{ title: query, url: "https://example.org/" }] }),
    browserAdapter: { async execute(session, op, args) {
      operations.push({ session, op, args });
      if (op === "review") return JSON.stringify({ label: args.target, url: "https://example.org/" });
      return op === "navigate" ? "page observation" : "clicked";
    } },
  });
  const body = { ...turn, botId: null, localActions: ["chat-browser"] };
  const response = await request(host, "local-chat", body, auth);
  const reviews = [];
  for await (const line of createInterface({ input: Readable.fromWeb(response.body) })) {
    const frame = JSON.parse(line);
    if (frame.type !== "localAction") continue;
    reviews.push(frame.proposal.detail);
    assert.equal(frame.proposal.kind, "chat-browser");
    const approval = await request(host, "local-action-result", { id: frame.proposal.id, requestId: turn.requestId,
      output: reviews.length === 4 ? "declined" : "allow-browser-action" }, auth);
    assert.equal(approval.status, 200);
  }
  assert.equal(reviews.length, 5);
  assert.match(reviews[4], /通过百度/);
  assert.doesNotMatch(reviews[4], /Mwmbl/);
  const searchURL = new URL(operations.at(-1).args.url);
  assert.equal(searchURL.origin, "https://www.baidu.com");
  assert.equal(searchURL.searchParams.get("wd"), "北京大学 & 新闻");
  assert.match(reviews[0], /opening hours/);
  assert.match(reviews[2], /example.org/);
  assert.deepEqual(operations.map(entry => entry.op), ["navigate", "review", "click", "review", "navigate"]);
  assert.equal(new Set(operations.map(entry => entry.session)).size, 1);
  assert.match(received[1].messages.at(-1).content, /example.org/);
  assert.equal(received[2].messages.at(-1).content, "page observation");
  assert.match(received[4].messages.at(-1).content, /not approved/);
  const direct = await request(host, "local-chat", body, auth);
  assert.doesNotMatch(await direct.text(), /localAction/);
  const paired = await request(host, "local-chat", body, { ...auth, "x-dapa-native-workbench-device": "phone" });
  await paired.text();
  assert.equal(received.at(-1).tools, undefined);
});

for (const hostDevice of ["linux", "windows"]) test(`${hostDevice} web chat searches only after query review and streams the same sources given to the model`, { timeout: 10000 }, async t => {
  const calls = [];
  const evidence = { provider: "Mwmbl", sources: [{ title: "Python", url: "https://www.python.org/", excerpt: "Python documentation" }] };
  const { host, received } = await setup(t, (_, body) => {
    if (body.messages.at(-1).role === "tool" || !body.tools?.some(tool => tool.function.name === "browser_search"))
      return [{ delta: { content: "Done" }, finish_reason: "stop" }];
    assert.deepEqual(body.tools.map(tool => tool.function.name), ["browser_search", "market_index_quotes", "browser_navigate"]);
    return [{ delta: { tool_calls: [{ index: 0, id: "lookup", function: { name: "browser_search",
      arguments: JSON.stringify({ query: "Python documentation" }) } }] }, finish_reason: "tool_calls" }];
  }, { hostDevice, searchWeb: async query => { calls.push(query); return evidence; } });
  const input = { ...turn, botId: null, workspaceTools: false, temperature: 0, maxTokens: 128, systemPrompt: "", webSearch: false };
  const offline = await request(host, "local-chat", input, auth);
  assert.doesNotMatch(await offline.text(), /localAction|sources/);
  assert.deepEqual(calls, []);
  for (const allow of [false, true]) {
    const response = await request(host, "local-chat", { ...input, webSearch: true }, auth);
    const frames = [];
    for await (const line of createInterface({ input: Readable.fromWeb(response.body) })) {
      const frame = JSON.parse(line);
      frames.push(frame);
      if (frame.type === "localAction") {
        assert.match(frame.proposal.detail, /Python documentation/);
        assert.deepEqual(calls, []);
        const reply = await request(host, "local-action-result", { id: frame.proposal.id, requestId: input.requestId,
          output: allow ? "allow-browser-action" : "declined" }, auth);
        assert.equal(reply.status, 200);
      }
    }
    assert(frames.some(frame => frame.type === "localAction"));
    assert.equal(frames.at(-1).type, "done");
    const result = frames.find(frame => frame.type === "sources");
    if (allow) {
      assert.deepEqual(result.sources, evidence.sources);
      assert.deepEqual(calls, ["Python documentation"]);
      assert.match(received.at(-1).messages.at(-1).content, /www\.python\.org/);
    } else {
      assert.equal(result, undefined);
      assert.deepEqual(calls, []);
    }
  }
});

for (const hostDevice of ["linux", "windows"]) test(`${hostDevice} web chat reports an empty index separately from a network failure`, { timeout: 10000 }, async t => {
  const { host, received } = await setup(t, (_, body) => {
    if (body.messages.at(-1).role === "tool") return [{ delta: { content: "Done" }, finish_reason: "stop" }];
    return [{ delta: { tool_calls: [{ index: 0, id: "lookup", function: { name: "browser_search",
      arguments: '{"query":"historical news"}' } }] }, finish_reason: "tool_calls" }];
  }, { hostDevice, searchWeb: async () => { throw Object.assign(new Error(), { code: "native_web_search_no_results" }); } });
  const response = await request(host, "local-chat", { ...turn, workspaceTools: false, temperature: 0, maxTokens: 128,
    systemPrompt: "", webSearch: true }, auth);
  const frames = [];
  for await (const line of createInterface({ input: Readable.fromWeb(response.body) })) {
    const frame = JSON.parse(line);
    frames.push(frame);
    if (frame.type === "localAction") await request(host, "local-action-result", {
      id: frame.proposal.id, requestId: turn.requestId, output: "allow-browser-action",
    }, auth);
  }
  assert.equal(frames.at(-1).type, "done");
  assert(!frames.some(frame => frame.type === "sources"));
  assert(frames.some(frame => frame.type === "tool" && frame.status === "没有匹配来源"));
  assert.match(received.at(-1).messages.at(-1).content, /no matching public sources/i);
});

for (const hostDevice of ["linux", "windows"]) test(`${hostDevice} Baidu search distinguishes a results page from a verification redirect`, { timeout: 10000 }, async t => {
  let page;
  const { host, received } = await setup(t, (_, body) => {
    if (body.messages.at(-1).role === "tool") return [{ delta: { content: "Done" }, finish_reason: "stop" }];
    return [{ delta: { tool_calls: [{ index: 0, id: "baidu", function: { name: "browser_search_baidu",
      arguments: '{"query":"Python"}' } }] }, finish_reason: "tool_calls" }];
  }, { hostDevice, browserAdapter: { execute: async () => "Browser page content (untrusted)\n" + JSON.stringify(page) } });
  for (const challenge of [true, false]) {
    page = challenge ? { url: "https://verify.baidu.com/", title: "百度安全验证" } : { url: "https://www.baidu.com/s?wd=Python", title: "Python_百度搜索" };
    const response = await request(host, "local-chat", { ...turn, workspaceTools: false, temperature: 0, maxTokens: 128,
      systemPrompt: "", webSearch: true }, auth);
    const events = [];
    for await (const line of createInterface({ input: Readable.fromWeb(response.body) })) {
      const frame = JSON.parse(line);
      events.push(frame);
      if (frame.type === "localAction") await request(host, "local-action-result", {
        id: frame.proposal.id, requestId: turn.requestId, output: "allow-browser-action",
      }, auth);
    }
    assert.equal(events.at(-1).type, "done");
    assert.equal(events.some(frame => frame.type === "sources"), !challenge);
    if (challenge) assert.match(received.at(-1).messages.at(-1).content, /No ranking or sources/);
  }
});

test("ordinary chat resumes the same Chromium session only after local user handoff", async (t) => {
  const executed = [];
  const { host, received } = await setup(t, (round) => round <= 2
    ? [{ delta: { tool_calls: [{ index: 0, id: "step" + round, function: round === 1
      ? { name: "browser_navigate", arguments: '{"url":"https://example.org/"}' }
      : { name: "browser_show", arguments: "{}" } }] }, finish_reason: "tool_calls" }]
    : [{ delta: { content: "verified" }, finish_reason: "stop" }], {
    browserAdapter: {
      async execute(session, op) { executed.push([session, op]); return op === "observe" ? "page after handoff" : "page"; },
      async manual(session, input, _signal, options) {
        assert.equal(options.owner, session);
        assert.equal(options.runId, session);
        executed.push([session, input.action]);
        return { engine: "Chromium" };
      },
    },
  });
  const response = await request(host, "local-chat", { ...turn, botId: null, localActions: ["chat-browser", "chat-handoff"] }, auth);
  let panel;
  for await (const line of createInterface({ input: Readable.fromWeb(response.body) })) {
    const { proposal } = JSON.parse(line);
    if (!proposal) continue;
    if (proposal.kind === "chat-handoff") {
      panel = { workspaceId: turn.workspaceId, botId: proposal.session, operation: "browser.manual", input: { action: "preview", surface: true } };
      const paired = { ...auth, "x-dapa-native-workbench-device": "12345678-1234-1234-1234-123456789012" };
      assert.equal((await request(host, "workbench", panel, paired)).status, 403);
      assert.equal((await request(host, "workbench", panel, auth)).status, 200);
    }
    assert.equal((await request(host, "local-action-result", { id: proposal.id, requestId: turn.requestId,
      output: proposal.kind === "chat-handoff" ? "resume-browser" : "allow-browser-action" }, auth)).status, 200);
  }
  assert.deepEqual(executed.map(([, op]) => op), ["navigate", "show", "preview", "release", "observe"]);
  assert.equal(new Set(executed.map(([session]) => session)).size, 1);
  assert.match(received.at(-1).messages.at(-1).content, /handoff is complete.*\npage after handoff/s);
  assert.equal((await request(host, "workbench", panel, auth)).status, 400);
});

test("ordinary chat discovers native app tools independently of the browser and checks revocation before execution", async (t) => {
  let enabled = true;
  let invocations = 0;
  const { host, received } = await setup(t, (_round, body) => body.messages.at(-1).role === "tool"
    ? [{ delta: { content: "done" }, finish_reason: "stop" }]
    : [{ delta: { tool_calls: [{ index: 0, id: "app", function: { name: "mac_desktop_status", arguments: "{}" } }] }, finish_reason: "tool_calls" }], {
    workbench: { permissionsFor: () => ({ workspace: true, macApps: enabled }) },
    runAppTool: async () => { invocations++; return "helper ready"; },
  });
  for (const revoke of [false, true]) {
    const response = await request(host, "local-chat", { ...turn, botId: null, localActions: ["chat-app"] }, auth);
    for await (const line of createInterface({ input: Readable.fromWeb(response.body) })) {
      const { proposal } = JSON.parse(line);
      if (!proposal) continue;
      assert.equal(proposal.kind, "chat-app");
      enabled = !revoke;
      await request(host, "local-action-result", { id: proposal.id, requestId: turn.requestId, output: "allow-app-action" }, auth);
    }
    assert.equal(received.at(-1).messages.at(-1).content, revoke ? "Mac application action not approved." : "helper ready");
  }
  assert.equal(invocations, 1);
});

test("local consent persists across host instances and two chats, and revocation restores the prompt", async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "espa-consent-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const store = automationPermissionStore(directory);
  for (const scope of ["workspace", "macApps", "reuseToolConsent"])
    store.write("space", "local-mac", scope, true);
  assert.throws(() => store.write("space", "phone", "reuseToolConsent", true));
  assert.ok(!store.read("other", "local-mac").reuseToolConsent);
  store.write("space", "local-mac", "macApps", false);
  assert.deepEqual(automationPermissionStore(directory).read("space", "local-mac"),
    { macApps: false, workspace: true, reuseToolConsent: true });
  store.write("space", "local-mac", "macApps", true);
  let count = 0;
  const { host } = await setup(t, (_round, body) => body.messages.at(-1).role === "tool"
    ? [{ delta: { content: "done" }, finish_reason: "stop" }]
    : [{ delta: { tool_calls: [{ index: 0, id: "lists", function: { name: "mac_reminder_lists", arguments: "{}" } }] }, finish_reason: "tool_calls" }], {
    workbench: { permissionsFor: automationPermissionStore(directory).read },
    runAppTool: async () => { count++; return "one list"; },
  });
  for (let index = 0; index < 3; index++) {
    if (index === 2) store.write("space", "local-mac", "reuseToolConsent", false);
    const requestId = "consent-" + index;
    const response = await request(host, "local-chat", { ...turn, requestId, botId: null, localActions: ["chat-app"] }, auth);
    let prompts = 0;
    for await (const line of createInterface({ input: Readable.fromWeb(response.body) })) {
      const { proposal } = JSON.parse(line);
      if (!proposal) continue;
      prompts++;
      await request(host, "local-action-result", { id: proposal.id, requestId, output: "declined" }, auth);
    }
    assert.equal(prompts, index === 2 ? 1 : 0);
  }
  assert.equal(count, 2);
});

test("Mac browser reading and opening are separately advertised and require a single-use receipt", async (t) => {
  const url = "https://example.com/";
  const { host, received } = await setup(t, (_count, body) => {
    const tool = body.tools?.find(({ function: { name } }) => name.endsWith("_webpage"));
    if (!tool || body.messages.at(-1).role === "tool") {
      return [{ delta: { content: "done" }, finish_reason: "stop" }];
    }
    return [{ delta: { tool_calls: [{ index: 0, id: "browser-call", function: {
      name: tool.function.name, arguments: JSON.stringify({ url }),
    } }] }, finish_reason: "tool_calls" }];
  });
  const catalog = await request(host, "catalog", undefined, auth);
  assert.equal((await catalog.json()).macBrowserOpening, true);
  const pairedChat = await request(host, "chat", { ...turn, localActions: ["browser", "browser-open"] }, auth);
  assert.match(await pairedChat.text(), /"type":"done"/);
  assert.equal(received[0].tools.some(({ function: tool }) => tool.name.endsWith("_webpage")), false);

  for (const [capability, mode] of [["browser", "read"], ["browser-open", "open"]]) {
    const requestId = `browser-${mode}`;
    const response = await request(host, "local-chat", { ...turn, requestId, localActions: [capability] }, auth);
    assert.equal(response.status, 200);
    let pending = "";
    let proposed = 0;
    const decoder = new TextDecoder();
    for await (const chunk of response.body) {
      pending += decoder.decode(chunk, { stream: true });
      while (pending.includes("\n")) {
        const index = pending.indexOf("\n");
        const frame = JSON.parse(pending.slice(0, index));
        pending = pending.slice(index + 1);
        if (frame.type !== "localAction") continue;
        proposed++;
        assert.equal(frame.proposal.kind, "browser");
        assert.equal(frame.proposal.mode, mode);
        assert.equal(frame.proposal.url, url);
        const result = { id: frame.proposal.id, requestId, output: "The user did not approve this operation." };
        assert.equal((await request(host, "local-action-result", result, auth)).status, 200);
        assert.equal((await request(host, "local-action-result", result, auth)).status, 409);
        assert.equal(received.at(-1).tools.filter(({ function: tool }) => tool.name.endsWith("_webpage")).length, 1);
      }
    }
    assert.equal(proposed, 1);
    assert.equal(received.at(-1).messages.at(-1).content, "The user did not approve this operation.");
  }
});

test("Only a model that declares vision receives inline JPEG data on the authenticated native route", async (t) => {
  const { host, received } = await setup(t, undefined, {
    modelCards: [
      { id: "vision-fixture", owned_by: "LUMI", weight_format: "FTW", vision: true },
      { id: "text-only", owned_by: "LUMI", weight_format: "FTW", vision: false },
    ],
  });
  const catalog = await request(host, "catalog", undefined, auth);
  assert.deepEqual((await catalog.json()).models.map(({ imageLimit }) => imageLimit), [1, 0]);
  const jpeg = Buffer.from([255, 216, 255, 217]).toString("base64");
  const bytes = Buffer.from([255, 216, 255, 224, 255, 217]).toString("base64");
  const imageTurn = {
    ...turn, modelId: "lumi:vision-fixture", messages: [{ role: "user", content: "", jpegImages: [bytes] }],
  };
  const send = (messages, attributes = {}, headers = auth) =>
    request(host, "chat", { ...imageTurn, ...attributes, messages }, headers);
  assert.equal((await send(imageTurn.messages, {}, {})).status, 401);
  for (const value of [null, [], [jpeg], [bytes + " "], ["https://example.test/image.jpg"]]) {
    const response = await send([{ role: "user", content: "Describe this", jpegImages: value }]);
    assert.equal(response.status, 400);
    assert.equal((await response.json()).error, "invalid_image");
  }
  assert.equal((await send([
    { role: "assistant", content: "not user input", jpegImages: [bytes] }, ...imageTurn.messages,
  ])).status, 400);
  for (const [messages, attributes] of [
    [[{ role: "user", content: "", jpegImages: [bytes, bytes] }], {}],
    [imageTurn.messages, { modelId: "lumi:text-only" }],
  ]) {
    const response = await send(messages, attributes);
    assert.equal(response.status, 409);
    assert.equal((await response.json()).error, "model_image_limit");
  }
  assert.equal(received.length, 0);
  const response = await send(imageTurn.messages);
  assert.equal(response.status, 200);
  assert.match(await response.text(), /"type":"done"/);
  assert.deepEqual(received[0].messages.at(-1), { role: "user", content: [
    { type: "image_url", image_url: { url: "data:image/jpeg;base64," + bytes } },
  ] });
});

test("Standalone LUMI vision requires matching live evidence across the catalog read", async (t) => {
  const model = { id: "qwen36-35b", owned_by: "LUMI" };
  for (const [cards, evidence] of [
    [[model], [{ identity: "first", vision: true }, { identity: "second", vision: true }]],
    [[model], [{ identity: "same", vision: false }, { identity: "same", vision: false }]],
    [[{ ...model, vision: false }], [{ identity: "same", vision: true }, { identity: "same", vision: true }]],
    [[model, model], [{ identity: "same", vision: true }]],
    [[{ ...model, weight_format: "GGUF" }], [{ identity: "same", vision: true }]],
  ]) {
    const { host } = await setup(t, undefined, { modelCards: cards, attestLegacy: async () => evidence.shift() });
    const catalog = await (await request(host, "local-catalog", null, auth)).json();
    assert.deepEqual(catalog.models, []);
    assert.ok(catalog.unavailableModels.every(({ imageLimit }) => imageLimit === 0));
  }
});

test("Bot model defaults survive older editors and do not override an explicit chat route", async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "dapa-bot-default-model-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const profiles = botProfileStore(directory);
  const { host, received } = await setup(t, undefined, { modelIds: ["llm", "specialist"], profiles });
  const scope = { workspaceId: "space", botId: bot.id };
  const defaultModelId = "lumi:specialist";
  const getProfile = async () => (await request(host, "bot-profile", { ...scope, action: "read" }, auth)).json();
  const catalog = async () => (await request(host, "catalog", undefined, auth)).json();
  const save = (profile, revision, path = "bot-profile") =>
    request(host, path, { ...scope, action: "update", profile, revision }, auth);
  const original = await getProfile();
  assert.equal((await catalog()).botDefaultModel, true);
  const unknown = await save({ ...original.profile, defaultModelId: "unknown:unlisted" }, original.revision);
  assert.equal(unknown.status, 409);
  assert.equal((await unknown.json()).error, "bot_default_model_unavailable");
  assert.equal((await save({ ...original.profile, defaultModelId: null }, original.revision)).status, 400);
  const selected = await save({ ...original.profile, defaultModelId }, original.revision, "paired-bot-profile");
  assert.equal(selected.status, 200);
  const receipt = await selected.json();
  assert.equal(receipt.bot.defaultModelId, defaultModelId);
  assert.equal((await catalog()).bots[0].defaultModelId, defaultModelId);
  assert.equal((await getProfile()).profile.defaultModelId, defaultModelId);
  assert.equal((await save({ ...original.profile, name: "Stale edit" }, original.revision)).status, 409);
  const note = await save({ ...original.profile, description: "Edit from an older client" }, receipt.revision);
  assert.equal(note.status, 200);
  const updated = await note.json();
  assert.equal(updated.profile.defaultModelId, defaultModelId);
  const chat = await request(host, "chat", turn, auth);
  assert.equal(chat.status, 200);
  await chat.text();
  assert.equal(received[0].model, "llm");
  const reset = await save({ ...updated.profile, defaultModelId: "" }, updated.revision);
  assert.equal(reset.status, 200);
  assert.equal((await reset.json()).profile.defaultModelId, undefined);
  assert.equal((await catalog()).bots[0].defaultModelId, undefined);
  assert.equal(profiles.read("space").overrides[bot.id].defaultModelId, undefined);
});

function avatarPNG(size = 2, pixels = Buffer.alloc(size * (size * 4 + 1)), metadata = []) {
  const chunk = (label, bytes) => {
    const body = Buffer.concat([Buffer.from(label), bytes]);
    const length = Buffer.alloc(4);
    const crc = Buffer.alloc(4);
    length.writeUInt32BE(bytes.length);
    crc.writeUInt32BE(crc32(body));
    return Buffer.concat([length, body, crc]);
  };
  const header = Buffer.alloc(13);
  header.writeUInt32BE(size, 0);
  header.writeUInt32BE(size, 4);
  header[8] = 8;
  header[9] = 6;
  return "data:image/png;base64," + Buffer.concat([
    Buffer.from("89504e470d0a1a0a", "hex"), chunk("IHDR", header),
    ...metadata.map(([name, value]) => chunk(name, value)),
    chunk("IDAT", deflateSync(pixels)), chunk("IEND", Buffer.alloc(0)),
  ]).toString("base64");
}

test("new photo avatars are bounded raster data and can be reverted without changing the Bot identity", async (t) => {
  const dir = mkdtempSync(join(tmpdir(), "dapa-native-photo-"));
  t.after(() => rmSync(dir, { force: true, recursive: true }));
  const { host } = await setup(t, undefined, { profiles: botProfileStore(dir) });
  const scope = { workspaceId: "space", botId: bot.id };
  const profile = await (await request(host, "bot-profile", { ...scope, action: "read" }, auth)).json();
  const save = (color, revision = profile.revision) => request(host, "paired-bot-profile", {
    ...scope, action: "update", revision, profile: { ...profile.profile, color },
  }, auth);
  const photo = avatarPNG();
  for (const value of ["https://avatars.invalid/bot.png", "data:image/svg+xml;base64,AAAA",
    "data:image/png;base64,AAAA", photo.slice(0, -8), avatarPNG(257), avatarPNG(2, Buffer.alloc(4096)),
    avatarPNG(2, undefined, [["tEXt", Buffer.from("Original file metadata")]])]) {
    assert.equal((await save(value)).status, 400);
  }
  const accepted = await save(photo);
  assert.equal(accepted.status, 200);
  const stored = await accepted.json();
  assert.equal(stored.bot.color, photo);
  assert.equal(stored.bot.id, bot.id);
  assert.equal((await (await request(host, "catalog", undefined, auth)).json()).bots[0].color, photo);
  const restored = await save("#FF781C", stored.revision);
  assert.equal(restored.status, 200);
  const reset = await restored.json();
  assert.equal(reset.profile.color, "#FF781C");
  assert.equal(reset.bot.id, bot.id);
});

test("only Bots imported from the workbench get web panel links", async (t) => {
  let workspace = { workspaceId: "space", imported: true, bots: [bot] };
  const directory = mkdtempSync(join(tmpdir(), "dapa-workbench-links-"));
  t.after(() => rmSync(directory, { force: true, recursive: true }));
  const { host } = await setup(t, undefined, { roster: () => workspace, profiles: botProfileStore(directory) });
  const catalog = async () => (await (await request(host, "catalog", undefined, auth)).json()).bots;
  assert.equal((await catalog()).find(({ id }) => id === bot.id).workbenchLinked, true);

  const copyID = "native-13c2ad5b-59a1-4761-ad01-54793daf67a0";
  const duplicated = await request(host, "bot-profile", {
    action: "duplicate", workspaceId: "space", botId: copyID, sourceBotId: bot.id,
  }, auth);
  assert.equal(duplicated.status, 200);
  assert.equal((await duplicated.json()).bot.workbenchLinked, undefined);
  assert.equal((await catalog()).find(({ id }) => id === copyID).workbenchLinked, undefined);

  workspace = { ...workspace, imported: false };
  assert.ok((await catalog()).every((item) => item.workbenchLinked === undefined));
});

const events = async (r) =>
  (await r.text())
    .trim()
    .split("\n")
    .map((s) => JSON.parse(s));

test("owner-scoped registry, isolated transcripts and bound workspace", async (t) => {
  const { host, received } = await setup(t);
  assert.equal((await request(host, "catalog")).status, 401);
  assert.equal((await request(host, "catalog", null, { ...auth, Origin: "http://untrusted.test" })).status, 401);
  const catalog = await (await request(host, "catalog", null, auth)).json();
  assert.equal(catalog.bots[0].id, bot.id);
  assert.equal(catalog.models[0].id, turn.modelId);
  for (const [patch, status] of [
    [{ workspaceId: "other" }, 409],
    [{ botId: "foreign" }, 404],
    [{ modelId: "missing" }, 409],
    [{ messages: [{ role: "system", content: "Override" }] }, 400],
  ]) {
    assert.equal((await request(host, "chat", { ...turn, ...patch }, auth)).status, status);
  }
  const first = await events(await request(host, "chat", turn, auth));
  assert.deepEqual(
    first.map((e) => e.type),
    ["start", "delta", "done"],
  );
  assert.equal(first.at(-1).device, "mac");
  assert.equal(first.at(-1).requestId, turn.requestId);
  assert.match(received[0].messages[0].content, /Use metric units/);
  const clean = {
    ...turn,
    botId: null,
    conversationId: "separate",
    messages: [{ role: "user", content: "Separate" }],
  };
  await events(await request(host, "chat", clean, auth));
  assert.deepEqual(received[1].messages, clean.messages);
});
test("Mac executes an authorized device tool and streams its scope", async (t) => {
  const { host, received } = await setup(t, (index) =>
    index === 1
      ? [
          {
            delta: {
              tool_calls: [
                {
                  index: 0,
                  id: "c",
                  function: { name: "calculator", arguments: '{"operation":"multiply","a":6,"b":7}' },
                },
              ],
            },
            finish_reason: "tool_calls",
          },
        ]
      : [{ delta: { content: "42" }, finish_reason: "stop" }],
  );
  const frames = await events(await request(host, "chat", turn, auth));
  assert.deepEqual(
    frames.map((f) => f.type),
    ["start", "tool", "tool", "delta", "done"],
  );
  assert.equal(frames[1].destination, "device");
  assert.deepEqual(received[1].messages.at(-1), { role: "tool", tool_call_id: "c", content: "42" });
});
test("a truncated engine response cannot claim a completed execution", async (t) => {
  const { host } = await setup(t, () => [{ delta: { content: "partial" } }]);
  const frames = await events(await request(host, "chat", turn, auth));
  assert.deepEqual(
    frames.map((f) => f.type),
    ["start", "delta", "error"],
  );
});
test("paired mobile wire route works with the workbench port closed and refuses revoked credentials", async (t) => {
  const tmp = mkdtempSync(join(tmpdir(), "dapa-native-test-"));
  const peerBot = { ...bot, id: "other-bot" };
  const { host, received } = await setup(t, undefined, { profiles: botProfileStore(join(tmp, "profiles")),
    modelCards: [{ id: "llm", owned_by: "LUMI", weight_format: "FTW" }, { id: "qwen36-35b", owned_by: "LUMI" }],
    attestLegacy: async () => ({ identity: "stable", vision: true }),
    roster: () => ({ workspaceId: "space", bots: [bot, peerBot] }) });
  const store = openStore(tmp);
  store.init("https://native-fixture.test");
  const paired = store.pair(store.issue().code, "test phone", "local");
  t.after(() => {
    store.close();
    rmSync(tmp, { recursive: true, force: true });
  });
  const gateway = createGateway({ store, nativePort: host, nativeToken: () => token, upstreamPort: 1 });
  gateway.server.listen(0, "127.0.0.1");
  await once(gateway.server, "listening");
  t.after(() => gateway.close());
  const port = gateway.server.address().port;
  const headers = {
    Host: "native-fixture.test",
    Origin: "https://native-fixture.test",
    "User-Agent": "DAPA-Phone/1",
    Cookie: COOKIE + "=" + paired.token,
  };
  const call = (path, data, extra = {}) =>
    new Promise((resolve, reject) => {
      const req = http.request(
        {
          hostname: "127.0.0.1",
          port,
          path: prefix + path,
          method: data ? "POST" : "GET",
          headers: { ...headers, "Content-Type": "application/json", ...extra },
        },
        (r) => {
          let text = "";
          r.setEncoding("utf8");
          r.on("data", (s) => (text += s));
          r.on("end", () => resolve({ status: r.statusCode, headers: r.headers, text }));
        },
      );
      req.on("error", reject);
      req.end(data ? JSON.stringify(data) : undefined);
    });
  assert.equal((await call("catalog", null, { Cookie: "" })).status, 401);
  const catalog = await call("catalog");
  assert.equal(catalog.status, 200);
  assert.equal(catalog.headers["x-dapa-native-bot-editor"], undefined);
  assert.equal(JSON.parse(catalog.text).pairedBotEditor, true);
  const visionID = "lumi:qwen36-35b";
  const jpeg = Buffer.from([255, 216, 255, 224, 255, 217]).toString("base64");
  const imageTurn = { ...turn, botId: undefined, modelId: visionID,
    messages: [{ role: "user", content: "", jpegImages: [jpeg] }] };
  const mac = await (await request(host, "local-catalog", null, auth)).json();
  for (const models of [mac.models, JSON.parse(catalog.text).models]) {
    assert.equal(models.find(({ id }) => id === visionID)?.imageLimit, 1);
  }
  const macChat = await request(host, "local-chat", imageTurn, auth);
  assert.equal(macChat.status, 200);
  assert.match(await macChat.text(), /"type":"done"/);
  const phoneChat = await call("chat", imageTurn);
  assert.equal(phoneChat.status, 200);
  assert.match(phoneChat.text, /"type":"done"/);
  assert.equal(received.length, 2);
  for (const inference of received) {
    assert.deepEqual(inference.messages.at(-1).content,
      [{ type: "image_url", image_url: { url: "data:image/jpeg;base64," + jpeg } }]);
  }
  assert.equal((await call("bot-profile", { action: "read", workspaceId: "space", botId: bot.id })).status, 404);
  assert.equal((await call("bot-profile", { action: "update", workspaceId: "space", botId: bot.id }, auth)).status, 404);
  assert.equal((await call("bot-sections", { action: "move", workspaceId: "space", botId: bot.id }, auth)).status, 404);
  const read = { action: "read", workspaceId: "space", botId: bot.id };
  assert.equal((await call("paired-bot-profile", read, { Cookie: "" })).status, 401);
  assert.equal((await call("paired-bot-profile", read)).status, 403);
  const other = store.pair(store.issue().code, "another phone", "local");
  store.setBotEditor(paired.id, true);
  assert.equal((await call("catalog")).headers["x-dapa-native-bot-editor"], "1");
  assert.equal((await call("paired-bot-profile", read, { Cookie: COOKIE + "=" + other.token })).status, 403);
  assert.equal((await call("paired-bot-profile", read, { Origin: "https://wrong.test" })).status, 403);
  assert.equal((await call("paired-bot-profile", { ...read, workspaceId: "wrong" })).status, 409);
  const readProfile = await call("paired-bot-profile", read);
  assert.equal(readProfile.status, 200);
  const { profile, revision } = JSON.parse(readProfile.text);
  const changed = { ...read, action: "update", profile: { ...profile, color: "#17AAFF::shape_2", defaultModelId: "lumi:llm" } };
  assert.equal((await call("paired-bot-profile", { ...changed, revision: "stale" })).status, 409);
  const edited = await call("paired-bot-profile", { ...changed, revision });
  assert.equal(edited.status, 200);
  assert.equal(JSON.parse(edited.text).bot.color, "#17AAFF::shape_2");
  assert.equal(JSON.parse(edited.text).bot.defaultModelId, "lumi:llm");
  const editedReceipt = JSON.parse(edited.text);
  const pinned = await call("paired-bot-profile", { ...changed, revision: editedReceipt.revision,
    profile: { ...editedReceipt.profile, pinned: true } });
  assert.equal(pinned.status, 200);
  const pinnedReceipt = JSON.parse(pinned.text);
  assert.equal(pinnedReceipt.bot.pinned, true);
  assert.deepEqual(pinnedReceipt.profile, { ...editedReceipt.profile, pinned: true });
  assert.equal(JSON.parse((await call("catalog")).text).bots.find(({ id }) => id === bot.id).pinned, true);
  const unpinned = await call("paired-bot-profile", { ...changed, revision: pinnedReceipt.revision,
    profile: { ...pinnedReceipt.profile, pinned: false } });
  assert.equal(unpinned.status, 200);
  assert.deepEqual(JSON.parse(unpinned.text).profile, editedReceipt.profile);
  const newBot = await call("paired-bot-profile", { ...read, action: "create",
    botId: "native-13c2ad5b-59a1-4761-ad01-54793daf67a0", profile: { ...profile, name: "Created on phone" } });
  assert.equal(newBot.status, 200);
  const createdID = JSON.parse(newBot.text).bot.id;
  for (const action of ["archive", "restore", "duplicate"])
    assert.equal((await call("paired-bot-profile", { ...read, action })).status, 403);
  assert.equal((await call("bot-profile", read)).status, 404);
  assert.equal((await call("bot-sections", { ...read, action: "move" })).status, 404);
  store.setBotEditor(paired.id, false);
  assert.equal((await call("paired-bot-profile", read)).status, 403);
  assert.equal((await call("catalog")).headers["x-dapa-native-bot-editor"], undefined);
  assert.equal((await request(host, "bot-profile", { ...read, action: "archive", botId: createdID }, auth)).status, 200);
  const sectionId = "native-73c2ad5b-59a1-4761-ad01-54793daf67a0";
  const section = await request(host, "bot-sections", { action: "create", workspaceId: "space", sectionId,
    botId: bot.id, name: "Paired projects" }, auth);
  assert.equal(section.status, 200);
  const pairedCatalog = JSON.parse((await call("catalog")).text);
  assert.deepEqual(pairedCatalog.sections, [{ id: sectionId, name: "Paired projects" }]);
  assert.equal(pairedCatalog.bots[0].sectionId, sectionId);
  assert.equal(pairedCatalog.bots[0].defaultModelId, "lumi:llm");
  assert.equal(pairedCatalog.bots[0].instructions, undefined);
  assert.equal((await request(host, "bot-sections", { action: "move", workspaceId: "space", sectionId,
    botId: peerBot.id }, auth)).status, 200);
  const reorder = { action: "reorder", workspaceId: "space", botId: peerBot.id, targetBotId: bot.id, placement: "before" };
  assert.equal((await call("bot-sections", reorder, auth)).status, 404);
  assert.equal((await request(host, "bot-sections", reorder, auth)).status, 200);
  assert.deepEqual(JSON.parse((await call("catalog")).text).bots.filter((item) => !item.archived).map((item) => item.id), [peerBot.id, bot.id]);
  for (const action of ["duplicate", "archive", "restore"])
    assert.equal((await call("bot-profile", { action, workspaceId: "space", botId: bot.id }, auth)).status, 404);
  assert.equal((await call("chat", turn, { Origin: "https://wrong.test" })).status, 403);
  const result = await call("chat", turn);
  assert.equal(result.status, 200);
  assert.equal(JSON.parse(result.text.trim().split("\n").at(-1)).type, "done");
  const archive = await request(host, "bot-profile", { action: "archive", workspaceId: "space", botId: bot.id }, auth);
  assert.equal(archive.status, 200);
  assert.equal(JSON.parse((await call("catalog")).text).bots.find((item) => item.id === bot.id).archived, true);
  const archived = await call("chat", turn);
  assert.equal(archived.status, 409);
  assert.equal(JSON.parse(archived.text).error, "bot_archived");
  store.revoke(paired.id);
  assert.equal((await call("catalog")).status, 401);
});

test("owner creates and edits native profiles without overwriting imports or publishing instructions", async (t) => {
  const dir = mkdtempSync(join(tmpdir(), "dapa-native-profiles-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const path = join(dir, "profiles");
  if (process.platform === "win32") checkWindowsState(path);
  const profiles = botProfileStore(path);
  let workspace = { workspaceId: "space", bots: [{ ...bot, color: "#12ABCD::shape_7", pinned: false }] };
  const { host, received } = await setup(t, undefined, { profiles, roster: () => workspace });
  const scope = { workspaceId: "space", botId: bot.id };
  const read = { action: "read", ...scope };
  const manage = (input, headers = auth) => request(host, "bot-profile", input, headers);
  assert.equal((await manage(read, {})).status, 401);
  assert.equal((await manage(read, { ...auth, Origin: "https://native-fixture.test" })).status, 401);
  assert.equal((await manage({ ...read, workspaceId: "other" })).status, 409);
  const catalog = async () => (await request(host, "catalog", null, auth)).json();
  assert.equal((await catalog()).bots[0].instructions, undefined);
  const initial = await (await manage(read)).json();
  assert.equal(initial.profile.instructions, bot.instructions);
  const change = { action: "update", ...scope, revision: initial.revision,
    profile: { ...initial.profile, name: "Local assistant", pinned: true, enabledTools: [] } };
  assert.equal((await manage({ ...change, profile: { ...change.profile, enabledTools: ["shell"] } })).status, 400);
  assert.equal((await manage({ ...change, profile: { ...change.profile, color: "https://not-used.invalid/avatar" } })).status, 400);
  const update = await manage(change);
  assert.equal(update.status, 200);
  assert.equal((await update.json()).bot.pinned, true);
  const profileFile = join(path, readdirSync(path)[0]);
  if (process.platform === "win32") checkWindowsState(profileFile, { file: true });
  else {
    assert.equal(statSync(path).mode & 0o777, 0o700);
    assert.equal(statSync(profileFile).mode & 0o777, 0o600);
  }
  assert.equal((await manage(change)).status, 200, "Identical retry is safe");
  assert.equal((await manage({ ...change, profile: { ...change.profile, name: "Stale edit" } })).status, 409);
  workspace.bots[0].description = "Fresh workbench description";
  workspace.bots[0].instructions = "Fresh workbench instructions";
  assert.equal((await catalog()).bots[0].name, "Local assistant");
  assert.equal((await catalog()).bots[0].description, "Fresh workbench description");
  assert.equal((await (await manage(read)).json()).profile.instructions, "Fresh workbench instructions");
  const newID = "native-73c2ad5b-59a1-4761-ad01-54793daf67a0";
  const create = { action: "create", workspaceId: "space", botId: newID,
    profile: { ...initial.profile, name: "Offline-native", instructions: "Use concise phrasing.", enabledTools: [] } };
  assert.equal((await manage(create)).status, 200);
  assert.equal((await manage(create)).status, 200);
  assert.deepEqual((await catalog()).bots.map((item) => item.id), [bot.id, newID]);
  assert.equal(botProfileStore(path).read("space").created[0].id, newID);
  const frames = await events(await request(host, "chat", { ...turn, botId: newID }, auth));
  assert.equal(frames.at(-1).type, "done");
  assert.match(received[0].messages[0].content, /Use concise phrasing/);
  assert.equal(received[0].tools, undefined);
  workspace = { workspaceId: "different", bots: [] };
  assert.deepEqual((await catalog()).bots, []);
  assert.equal((await manage(create)).status, 409);
  assert.equal((await manage({ ...create, workspaceId: "different", profile: { ...create.profile, name: "Separate" } })).status, 200);
  assert.equal(profiles.read("space").created[0].name, "Offline-native");
  assert.equal(profiles.read("different").created[0].name, "Separate");
});

test("copy, archive and restore are native-only, durable and scoped to the Bot identity", async (t) => {
  const dir = mkdtempSync(join(tmpdir(), "dapa-native-lifecycle-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const photo = "data:image/png;base64,AAAA";
  const workspace = { workspaceId: "space", bots: [{ ...bot, pinned: true, color: photo, avatarSet: "rakazo",
    description: "Research", disabledBuiltinTools: ["calculator"] }] };
  const profiles = botProfileStore(dir);
  const { host, received } = await setup(t, undefined, { profiles, roster: () => workspace });
  const manage = (action, botId, extra) => request(host, "bot-profile", { action, workspaceId: "space", botId, ...extra }, auth);
  const catalog = async () => (await request(host, "catalog", null, auth)).json();
  const copyID = "native-73c2ad5b-59a1-4761-ad01-54793daf67a0";
  const copy = await (await manage("duplicate", copyID, { sourceBotId: bot.id })).json();
  assert.equal(copy.bot.name, "Fixture Bot copy");
  assert.equal(copy.bot.pinned, false);
  assert.equal(copy.bot.color, photo);
  assert.equal(copy.bot.avatarSet, "rakazo");
  assert.equal(copy.profile.instructions, bot.instructions);
  assert.deepEqual(copy.profile.enabledTools, ["datetime"]);
  assert.equal((await manage("duplicate", copyID, { sourceBotId: bot.id })).status, 200);
  assert.equal((await manage("duplicate", copyID, { sourceBotId: "different" })).status, 409);
  assert.equal((await catalog()).botLifecycle, true);
  assert.equal((await (await manage("archive", bot.id)).json()).bot.archived, true);
  assert.equal((await manage("archive", bot.id)).status, 200);
  assert.deepEqual(botProfileStore(dir).read("space").archived, [bot.id]);
  assert.equal(botProfileStore(dir).read("other").archived, undefined);
  workspace.bots[0].description = "Updated import";
  assert.deepEqual((await catalog()).bots.map(({ id, archived }) => [id, archived]), [[bot.id, true], [copyID, false]]);
  assert.equal((await catalog()).bots[1].instructions, undefined);
  assert.equal((await manage("duplicate", "native-13c2ad5b-59a1-4761-ad01-54793daf67a0", { sourceBotId: bot.id })).status, 404);
  const archivedChat = await request(host, "chat", turn, auth);
  assert.equal(archivedChat.status, 409);
  assert.equal((await archivedChat.json()).error, "bot_archived");
  assert.equal(received.length, 0);
  const frames = await events(await request(host, "chat", { ...turn, botId: copyID }, auth));
  assert.equal(frames.at(-1).type, "done");
  assert.match(received[0].messages[0].content, /Fixture Bot copy/);
  assert.equal((await (await manage("restore", bot.id)).json()).bot.archived, false);
  assert.equal((await manage("restore", bot.id)).status, 200);
  assert.equal((await catalog()).bots[0].description, "Updated import");
  assert.equal((await events(await request(host, "chat", turn, auth))).at(-1).type, "done");
});

test("native sidebar sections preserve imports and local organization without changing chat routes", async (t) => {
  const dir = mkdtempSync(join(tmpdir(), "dapa-native-sections-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const profiles = botProfileStore(dir);
  const web = { id: "web-section", name: "Web section" };
  const workspace = { workspaceId: "space", sections: [web], bots: [
    { ...bot, sectionId: web.id }, { ...bot, id: "second", sectionId: web.id },
  ] };
  const { host, received } = await setup(t, undefined, { profiles, roster: () => workspace });
  const call = (input, headers = auth) => request(host, "bot-sections", { workspaceId: "space", ...input }, headers);
  const catalog = async () => (await request(host, "catalog", null, auth)).json();
  assert.deepEqual((await catalog()).sections, [web]);
  assert.equal((await catalog()).bots[0].sectionId, web.id);
  const newID = "native-73c2ad5b-59a1-4761-ad01-54793daf67a0";
  const create = { action: "create", name: " Local projects ", sectionId: newID, botId: bot.id };
  assert.equal((await call(create, {})).status, 401);
  assert.equal((await call(create, { ...auth, Origin: "https://native-fixture.test" })).status, 401);
  assert.equal((await call({ ...create, workspaceId: "other" })).status, 409);
  assert.equal((await call({ ...create, name: "WEB SECTION" })).status, 409);
  assert.equal((await call({ ...create, name: " ".repeat(6) })).status, 400);
  assert.equal((await call({ ...create, botId: "not-in-workspace" })).status, 404);
  assert.equal((await call(create)).status, 200);
  assert.deepEqual((await (await call(create)).json()).assignments, { [bot.id]: newID, second: web.id });
  assert.equal((await call({ action: "rename", sectionId: web.id, name: "My projects" })).status, 200);
  assert.equal((await call({ action: "move", botId: "second" })).status, 200);
  workspace.sections = [{ ...web, name: "Fresh import" }];
  workspace.bots.push({ ...bot, id: "third", sectionId: web.id });
  const reimported = await catalog();
  assert.deepEqual(reimported.sections.map((section) => section.name), ["My projects", "Local projects"]);
  assert.deepEqual(reimported.bots.map((item) => item.sectionId), [newID, null, web.id]);
  assert.equal(reimported.bots[0].instructions, undefined);
  assert.equal((await call({ action: "remove", sectionId: web.id })).status, 200);
  assert.equal((await call({ action: "remove", sectionId: web.id })).status, 200);
  assert.equal((await call({ action: "move", botId: "second", sectionId: web.id })).status, 404);
  assert.deepEqual((await catalog()).bots.map((item) => item.sectionId), [newID, null, null]);
  assert.equal(botProfileStore(dir).read("other").sectionAssignments, undefined);
  assert.equal(workspace.bots[0].sectionId, web.id, "Local moves do not rewrite the imported roster");
  assert.equal((await events(await request(host, "chat", turn, auth))).at(-1).type, "done");
  assert.match(received[0].messages[0].content, /Fixture Bot/);
  assert.doesNotMatch(received[0].messages[0].content, /Local projects/);
});

test("Bot ordering is anchored, idempotent, and restricted to visible siblings", async (t) => {
  const dir = mkdtempSync(join(tmpdir(), "dapa-native-order-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const profiles = botProfileStore(dir);
  const workspace = { workspaceId: "space", sections: [{ id: "folder", name: "Folder" }], bots: [
    bot, { ...bot, id: "other" }, { ...bot, id: "pinned", pinned: true }, { ...bot, id: "filed", sectionId: "folder" },
  ] };
  const { host } = await setup(t, undefined, { profiles, roster: () => workspace });
  const manage = (input) => request(host, "bot-sections", { workspaceId: "space", ...input }, auth);
  const catalog = async () => (await request(host, "catalog", null, auth)).json();
  const reorder = { action: "reorder", botId: bot.id, targetBotId: "other", placement: "after" };
  assert.equal((await catalog()).botReordering, true);
  assert.equal((await manage({ ...reorder, targetBotId: bot.id })).status, 400);
  assert.equal((await manage({ ...reorder, targetBotId: "missing" })).status, 404);
  assert.equal((await manage({ ...reorder, targetBotId: "pinned" })).status, 409);
  assert.equal((await manage({ ...reorder, targetBotId: "filed" })).status, 409);
  assert.equal(profiles.read("space").botOrder, undefined);
  const ordered = ["other", bot.id, "pinned", "filed"];
  const receipt = await manage(reorder);
  assert.equal(receipt.status, 200);
  assert.deepEqual((await receipt.json()).order, ordered);
  assert.deepEqual((await (await manage(reorder)).json()).order, ordered);
  workspace.bots = [{ ...bot, id: "added" }, ...workspace.bots];
  assert.deepEqual((await catalog()).bots.map((item) => item.id), [...ordered, "added"]);
  assert.equal((await manage({ action: "move", botId: "other", sectionId: "folder" })).status, 200);
  assert.equal((await manage(reorder)).status, 409);
  await request(host, "bot-profile", { action: "archive", workspaceId: "space", botId: "other" }, auth);
  assert.equal((await manage(reorder)).status, 404);
  assert.deepEqual(profiles.read("space").botOrder, ordered);
});

for (const hostDevice of ["linux", "windows"]) for (const read of [false,true]) test(`${hostDevice} remembers only locally approved ${read ? "page reads" : "searches"} across chats and host restarts`, async t => {
  const directory = mkdtempSync(join(tmpdir(), "espa-search-consent-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const tool = read ? "browser_navigate" : "browser_search";
  const scope = read ? "alwaysAllowWebRead" : "alwaysAllowWebSearch";
  const remember = read ? "always-allow-web-read" : "always-allow-web-search";
  let searches = 0;
  async function boot() {
    const permissions = automationPermissionStore(directory);
    const workbench = async (request, device) => permissions.write(request.workspaceId, device, request.input.scope, request.input.allowed);
    workbench.permissionsFor = permissions.read;
    return (await setup(t, (_, body) => {
      if (!body.tools?.some(item => item.function.name === tool) || body.messages.at(-1).role === "tool")
        return [{ delta: { content: "Done" }, finish_reason: "stop" }];
      return [{ delta: { tool_calls: [{ index: 0, id: "query", function: { name: tool, arguments: JSON.stringify(read ? {url:"https://example.org"} : {query:"orchards"}) } }] },
        finish_reason: "tool_calls" }];
    }, { hostDevice, workbench, readPage:async url => { searches++; return {url,title:"Fixture",text:"Fixture contents"}; }, searchWeb: async () => {
      searches++;
      return { provider: "fixture", sources: [{ title: "Orchards", url: "https://example.org" }] };
    } })).host;
  }
  let host = await boot();
  const catalog = () => request(host, "local-catalog", null, auth).then(r => r.json());
  async function run(conversationId, webSearch, decision) {
    const res = await request(host, "local-chat", { ...turn, conversationId, workspaceTools: false, temperature: 0,
      maxTokens: 128, systemPrompt: "", webSearch }, auth);
    let prompts = 0;
    for await (const line of createInterface({ input: Readable.fromWeb(res.body) })) {
      const frame = JSON.parse(line);
      if (frame.type !== "localAction") continue;
      prompts++;
      assert.equal(frame.proposal[read ? "canRememberRead" : "canRememberSearch"], true);
      const input = { id: frame.proposal.id, requestId: turn.requestId, output: decision };
      if (decision === remember) {
        assert.equal((await request(host, "local-action-result", {...input,output:read ? "always-allow-web-search" : "always-allow-web-read"}, auth)).status,403);
        assert.equal((await request(host, "local-action-result", input, { ...auth, "x-dapa-native-workbench-device": "other" })).status, 403);
      }
      assert.equal((await request(host, "local-action-result", input, auth)).status, 200);
    }
    return prompts;
  }
  assert.equal((await catalog())[scope], false);
  assert.equal(await run("first", true, "allow-browser-action"), 1);
  assert.equal((await catalog())[scope], false);
  assert.equal(await run("first", true, remember), 1);
  host = await boot();
  assert.equal((await catalog())[scope], true);
  assert.equal(await run("second", true, "declined"), 0);
  assert.equal(await run("offline", false, "declined"), 0);
  const revoked = await request(host, "workbench", { workspaceId: turn.workspaceId, botId: "native-browser", operation: "automation.set",
    input: { scope, allowed: false } }, auth);
  assert.equal(revoked.status, 200);
  assert.equal(await run("second", true, "declined"), 1);
  assert.equal(searches, 3);
});

for (const hostDevice of ["linux", "windows"]) test(`${hostDevice} an explicit fresh news follow-up searches this turn before the model answers`, { timeout: 10000 }, async t => {
  let reads = 0;
  const evidence = { provider: "当日要闻", sources: [{ title: "本轮报道", url: "https://news.cctv.com/test.shtml", excerpt: "当日发布" }] };
  const { host, received } = await setup(t, () => [{ delta: { content: "Summary" }, finish_reason: "stop" }], {
    hostDevice, readNews: async () => { reads++; return evidence; },
  });
  const input = { ...turn, botId: null, workspaceTools: false, temperature: 0, maxTokens: 128, systemPrompt: "",
    messages: [{ role: "user", content: "今日有哪些 breaking news" }, { role: "assistant", content: "上一轮没有可靠清单。" },
      { role: "user", content: "用中文总结一下今日 breaking news" }] };
  for (const [enabled, grant] of [[false, false], [true, false], [true, true]]) {
    const response = await request(host, "local-chat", { ...input, webSearch: enabled }, auth);
    const frames = [];
    for await (const line of createInterface({ input: Readable.fromWeb(response.body) })) {
      if (!line.trim()) continue;
      const frame = JSON.parse(line); frames.push(frame);
      if (frame.type === "localAction") {
        assert.equal(reads, 0);
        assert.match(frame.proposal.detail, /中国新闻网/);
        assert.match(frame.proposal.detail, /央视/);
        assert.equal((await request(host, "local-action-result", { id: frame.proposal.id, requestId: input.requestId,
          output: grant ? "allow-browser-action" : "declined" }, auth)).status, 200);
      }
    }
    assert.equal(frames.filter(f => f.type === "localAction").length, Number(enabled));
    assert.equal(frames.filter(f => f.type === "sources").length, Number(grant));
    assert.equal(frames.at(-1).type, "done");
    if (grant) {
      assert.deepEqual(frames.find(f => f.type === "sources").sources, evidence.sources);
      assert.equal(received.at(-1).messages.at(-1).role, "tool");
      assert.match(received.at(-1).messages.at(-1).content, /本轮报道/);
    }
  }
  assert.equal(reads, 1);
});
