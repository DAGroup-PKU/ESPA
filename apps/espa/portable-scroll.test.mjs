// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import assert from "node:assert/strict";
import { once } from "node:events";
import http from "node:http";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { isAbsolute, join } from "node:path";
import test from "node:test";
import { pathToFileURL } from "node:url";
import { startLinux } from "./linux.mjs";
import { modelLabel } from "./portable/js/model-label.js";
import { localEndpoint, toolFlow, renderTransferSummaryBrief } from "./portable/js/ui/monitor.js";
import { EspaStore, isToolRetry, retryToolRequest, previousWeChatSend } from "./portable/js/state.js";

test("natural password labels are masked in the chat, the monitor, and restored history", async t => {
  const {findSensitiveMatches, redactPasswords, renderSensitiveHTML} = await import("./portable/js/privacy.js");
  for (const [label,secret] of [["和密码 ", "fake-123!"], ["邮箱密码是“", "two words"], ["授权码：", "abcd efgh ijkl mnop"], ["password is ", "fake-pass.9"], ['"password":', "abc,123!"], ["密码 ", "one;two!"]]) {
    const text = label + secret + (label.endsWith("“") ? "”" : "") + "，给邮箱 receiver@example.org 发信";
    assert.ok(findSensitiveMatches(text).some(m => m.label === "密码" && text.slice(m.start,m.end) === secret));
    assert.ok(!redactPasswords(text).includes(secret));
    assert.ok(!renderSensitiveHTML(text,{hideSensitive:false}).includes(secret));
  }
  const secret = "history-only.123";
  const request = "用我的邮箱 sender@example.org 和密码 " + secret + "，发邮件";
  let saved = JSON.stringify({conversations:[{id:"test",title:request,draft:request,
    messages:[{role:"user",content:request},{role:"assistant",content:"回显 " + secret,thinking:secret}],
    transfers:[{requestPreview:request,responsePreview:secret,privacy:{categoryTitles:["邮箱"],matchCount:1}}]}]});
  const prior = Object.getOwnPropertyDescriptor(globalThis,"localStorage");
  t.after(() => prior ? Object.defineProperty(globalThis,"localStorage",prior) : delete globalThis.localStorage);
  const storage = {getItem:()=>saved, setItem:(_key,value)=>{saved=value;}};
  Object.defineProperty(globalThis,"localStorage",{configurable:true,value:storage});
  const store = new EspaStore();
  assert.ok(!JSON.stringify(store.conversations).includes(secret));
  assert.ok(!saved.includes(secret));
  assert.deepEqual(store.conversations[0].transfers[0].privacy.categoryTitles,["邮箱","密码"]);
  assert.equal(redactPasswords("如何更改密码？"),"如何更改密码？");
});

test("restoring the formerly masked sender removes the trailing password and stale previews", t => {
  const secret = "old-fixture.Pass9";
  const legacy = "用我的邮箱和密码 [密码已隐藏], " + secret;
  let saved = JSON.stringify({conversations:[{title:legacy.slice(0,24), draft:legacy,
    messages:[{role:"user",content:legacy},{role:"assistant",content:secret,thinking:secret,
      sources:[{title:secret,excerpt:secret}],activity:[{label:"查找",detail:secret}]}],
    transfers:[{requestPreview:legacy,responsePreview:secret}]}]});
  const prior = Object.getOwnPropertyDescriptor(globalThis,"localStorage");
  t.after(() => prior ? Object.defineProperty(globalThis,"localStorage",prior) : delete globalThis.localStorage);
  Object.defineProperty(globalThis,"localStorage",{configurable:true,value:{getItem:()=>saved,setItem:(_key,v)=>{saved=v;}}});
  const store = new EspaStore();
  assert.ok(!store.conversations[0].title.includes("old-"));
  assert.ok(!saved.includes(secret));
  assert.ok(!JSON.stringify(store.conversations).includes(secret));
});

test("mail credentials bind the sender and redact only the secret across common input formats", async () => {
  const {passwordFields, inlineMailAccount, redactPasswords, renderSensitiveHTML} = await import("./portable/js/privacy.js");
  const sender = "sender@example.org", recipient = "reader@example.net", secret = "Fixture+9!";
  const examples = [
    ["查一周天气，发送到邮箱 " + recipient + "。用我的邮箱和密码 " + sender + ", " + secret],
    ["发给 " + recipient + "。账号、密码分别是：" + sender + "，" + secret],
    ["用账号/密码：" + sender + "/" + secret + "，给 " + recipient + " 发邮件"],
    ["给 " + recipient + " 发邮件。邮箱和授权码\n" + sender + "\n" + secret, true],
    ["send to " + recipient + " using my email and password: " + sender + ", " + secret],
    ["密码和邮箱分别为 " + secret + "、" + sender + "，发给 " + recipient],
    ["收件人：" + recipient + "；口令：" + secret + "；发件人：" + sender],
    ['{"to":"' + recipient + '","password":"' + secret + '","email":"' + sender + '"}'],
    ["发给 " + recipient + "，用我的邮箱 " + sender + "，" + secret],
    ["发件邮箱 " + sender + "，密码：" + secret + "，收件人 " + recipient],
    [sender + ":" + secret + "\n收件人：" + recipient],
  ];
  for (const [text, authorizationCode = false] of examples) {
    const fields = passwordFields(text);
    assert.deepEqual(inlineMailAccount(text, fields), {email:sender, password:secret, authorizationCode}, text);
    assert.equal(redactPasswords(text, fields), text.replace(secret, "[密码已隐藏]"));
    for (const hideSensitive of [true,false]) assert.ok(!renderSensitiveHTML(text,{hideSensitive}).includes(secret));
  }
  for (const [input, value] of [
    ["邮箱密码是 " + sender + ", two local words", "two local words"],
    ["账号密码 " + sender + " “hello，空 格!”", "hello，空 格!"],
    ["email & app password: " + sender + ", abcd efgh ijkl mnop", "abcd efgh ijkl mnop"],
    ["账号：" + sender + "，密码Fixt9", "Fixt9"],
    ["账号：" + sender + "，ｐａｓｓｗｏｒｄ＝Ａb9!", "Ａb9!"],
    ["发件人：" + sender + "，密码：ab'cd", "ab'cd"],
  ]) {
    const fields = passwordFields(input);
    assert.equal(inlineMailAccount(input,fields)?.password,value);
    assert.ok(!redactPasswords(input,fields).includes(value));
  }
  const duplicate = "用我的邮箱和密码 " + sender + ", " + secret + "。再次引用 " + secret;
  assert.ok(!redactPasswords(duplicate).includes(secret));
  const unfinished = "发件邮箱 " + sender + "，密码：“" + secret;
  assert.equal(inlineMailAccount(unfinished,passwordFields(unfinished)),null);
  assert.ok(!redactPasswords(unfinished).includes(secret));
  assert.equal(redactPasswords("send the password reset link"), "send the password reset link");
  for (const text of ["给邮箱 " + recipient + " 发送邮件，密码 " + secret,
    "发送到邮箱 " + recipient + "。密码 " + secret, "我的邮箱是 " + sender + "，主题：周报",
    "给 " + recipient + " 发邮件，正文是 hello", "send the password reset link to " + recipient]) {
    assert.equal(inlineMailAccount(text,passwordFields(text)),null,text);
  }
});

test("WeChat follow-ups use the last verified delivery and retry only a pre-submit failure", () => {
  const original = {role:"user", content:"这张图发送到微信", images:["original JPEG"]};
  const receipt = {role:"assistant", content:"已在微信「文件传输助手」核对新增的图片。",
    toolSteps:[{name:"wechat_send_message", status:"done", started:true}]};
  const followup = {role:"user",content:"并发送“你好”",chatTools:{desktopTools:true}};
  const failed = {role:"assistant",content:"请核对微信联系人名称（最多 128 个字符）、消息正文（最多 1024 个字符，可换行）及所选附件。",
    toolSteps:[{name:"wechat_send_message",status:"failed",started:false}]};
  const history = [original,receipt,followup];
  assert.deepEqual(previousWeChatSend(history), {status:"done", contact:"文件传输助手"});
  assert.equal(previousWeChatSend([original,{...receipt, toolSteps:[]},followup]), undefined);
  assert.equal(previousWeChatSend([original,{...receipt, wechatContact:"测试好友"},followup]).contact, "测试好友");
  const noAction = {role:"assistant",content:"上一条微信消息已有发送回执，本次没有重复发送。"};
  assert.deepEqual(previousWeChatSend([original,receipt,{role:"user",content:"重试"},noAction,followup]),previousWeChatSend(history));
  assert.equal(previousWeChatSend([original,receipt,{role:"user",content:"现在几点"},noAction,followup]),undefined);
  const tools = {desktopTools:true};
  assert.deepEqual(retryToolRequest([...history,failed],tools),history);
  assert.deepEqual(retryToolRequest([...history,failed,{...followup,content:"重试"},{...failed,toolSteps:[]}],tools),history);
  assert.equal(retryToolRequest([...history,{...failed,toolSteps:[{name:"wechat_send_message",status:"failed",started:true}]}],tools),null);
  assert.equal(retryToolRequest([...history,receipt],tools),null);
});

test("selected file bytes stay in the originating chat draft", () => {
  const store=Object.create(EspaStore.prototype);
  store.attachmentDrafts=new WeakMap();
  store.conversations=[{id:"one"},{id:"two"}];
  store.activeConversationId="one";
  store.pendingFiles.push({name:"example.bin",contentBase64:"AA=="});
  store.activeConversationId="two";
  assert.deepEqual(store.pendingFiles,[]);
  store.activeConversationId="one";
  assert.equal(store.pendingFiles[0].contentBase64,"AA==");
});

test("enabling any conversation tool retries the original request and attachment", () => {
  assert.ok(isToolRetry("已开启，重试"));
  assert.ok(isToolRetry("请再试一次。"));
  assert.ok(!isToolRetry("重试另一项任务"));
  for (const key of ["desktopTools","webSearch","calendarTools","meetingTools","cloudCalendarTools","mailTools","workspaceTools"]) {
    const request={role:"user",id:"original",content:"原任务",images:["original JPEG"],chatTools:{[key]:false}};
    const refused={role:"assistant",content:"暂时无法完成"};
    const messages=[request,refused];
    assert.deepEqual(retryToolRequest(messages,{[key]:true}),[request]);
    assert.equal(retryToolRequest(messages,{[key]:false}),null);
    assert.deepEqual(retryToolRequest([...messages,{role:"user",content:"重试",chatTools:{[key]:false}},refused],{[key]:true}),[request]);
    assert.equal(retryToolRequest([request,{...refused,toolSteps:[{name:"wechat_send_image",status:"done"}]}],{[key]:true}),null);
    const legacy={role:"user",content:"读取日程"};
    assert.deepEqual(retryToolRequest([legacy,{role:"assistant",content:"日程开关未开启"}],{[key]:true}),[legacy]);
  }
});

test("local inference and desktop inspection are distinguished from external tool activity", () => {
  const transfer = {local:true,sentBytes:9000,receivedBytes:5000};
  const summary = () => renderTransferSummaryBrief({activeConversation:{transfers:[transfer]},formatBytes:n=>n+" B"});
  assert.doesNotMatch(summary(),/上传|下载/);
  transfer.toolDownloaded = 709;
  assert.match(summary(),/↓ 下载 709 B/);
  assert.doesNotMatch(summary(),/上传/);
  transfer.toolUploaded = 33;
  assert.match(summary(),/↑ 上传 33 B · ↓ 下载 709 B/);
  assert.equal(localEndpoint("http://127.0.0.1:8011"), true);
  assert.equal(localEndpoint("https://example.org"), false);
  assert.equal(toolFlow({name:"wechat_find_contact",status:"done"}), "本地");
  assert.equal(toolFlow({name:"wechat_send_image",status:"未获授权"}), "本地");
  assert.equal(toolFlow({name:"wechat_send_image",status:"done"}), "上传");
  assert.equal(toolFlow({name:"browser_navigate",status:"done"}), "下载");
});

test("model labels distinguish native, quantized and unknown checkpoints", () => {
  for (const [name, expected] of [
    ["Qwen3.6-35B-A3B-NVFP4-FTW","Qwen3.6 | NVFP4 | 35B A3B"],
    ["DeepSeek-V4.1-Flash-1017-IQ2_XXS-Vision-FTW","DeepSeek-V4.1-Flash-Vision | 2.00 bpw | 748B A16B"],
    ["DeepSeek-V4.1-Flash-1017-GSQ-RCO-IQ2_XXS-GGUF-FTW","DeepSeek-V4.1-Flash | 2.00 bpw | 748B A16B"],
    ["Qwen3.8-Flash-Next-GSQ-RCO-IQ3_S-FTW","Qwen3.8-Flash-Next | 3.50 bpw | 176B A6B"],
    ["DeepSeek-V4.1-Flash-1017-FP8","DeepSeek-V4.1-Flash | FP8 | 748B A16B"],
    ["GLM-5.3-NVFP4","GLM-5.3 | NVFP4 | 753B A40B"],
    ["Muse-Spark-Open-816B-A42B-NVFP4","Muse-Spark-Open | NVFP4 | 816B A42B"],
    ["Mix-32B-A3B-2.00BPW-FTW","Mix | 2.00 bpw | 32B A3B"],
    ["DeepSeek-V4-Flash-0731-FTW-native","DeepSeek-V4-Flash | FP4/FP8 | 284B A13B"],
    ["DeepSeek-V4-Flash-FTW","DeepSeek-V4-Flash | FP4/FP8 | 284B A13B"],
    ["DeepSeek-V4-Flash-0731-Q4_K_M.gguf","DeepSeek-V4-Flash | Q4_K_M | 284B A13B"],
    ["DeepSeek-V4-Flash-Research-FTW","DeepSeek-V4-Flash-Research | 未标注 | 284B A13B"],
    ["DeepSeek-V4-Pro-FTW","DeepSeek-V4-Pro | MXFP4/MXFP8 | 1600B A49B"],
    ["DeepSeek-V4.1-Flash-NVFP4-Native-FTW","DeepSeek-V4.1-Flash | NVFP4 | 748B A16B"],
    ["GLM-5.2-NVFP4-FTW","GLM-5.2 | NVFP4 | 753B"],
    ["GLM-5.3-Flash-NVFP4-FTW","GLM-5.3-Flash | NVFP4 | 320B A18B"],
    ["Muse-Spark-Open-FTW","Muse-Spark-Open | NVFP4 | 816B A42B"],
    ["MiniCPM-V-4.7-35B-A3B-LES","MiniCPM-V-4.7 | Q3_K | 35B A3B"],
    ["Qwen3.5-2B-MLX-4bit","Qwen3.5 | MLX 4-bit | 2B"],
    ["Qwen3.6-35B-A3B-UD-Q2_K_XL-GGUF","Qwen3.6 | UD-Q2_K_XL | 35B A3B"],
    ["LFM2.5-8B-A1B-MLX-4bit","LFM2.5 | MLX 4-bit | 8B A1B"],
    ["Qwen3.6-27B-NVFP4-Source-FTW","Qwen3.6 | NVFP4 | 27B"],
    ["custom","custom | 未标注 | 未标注"],
  ]) assert.equal(modelLabel({name}).text,expected);
  assert.equal(modelLabel({name:"DeepSeek-V4-Flash-FTW", quantFormat:"custom_codec"}).text,
    "DeepSeek-V4-Flash | 未标注 | 284B A13B");
  const name = "GLM-5.3-FTW";
  assert.deepEqual(modelLabel({name, quantFormat:"nvfp4_f32"}), {text:"GLM-5.3 | NVFP4 | 753B A40B", detail:name});
  assert.equal(modelLabel({name:"DeepSeek-V4.1-Flash-NVFP4-FTW", quantFormat:"deepseek_v41_mxfp4_rows_v1"}).text,
    "DeepSeek-V4.1-Flash | FP8 | 748B A16B");
  assert.equal(modelLabel({name:"DeepSeek-V4.1-Flash-FTW", quantFormat:"deepseek_v41_gguf_rows_v1"}).text,
    "DeepSeek-V4.1-Flash | 混合 GGUF | 748B A16B");
});

test("each composer switch updates its appearance and replays the original turn with current permissions", {
  skip: !process.env.DAPA_NATIVE_PLAYWRIGHT_ENTRY, timeout:90000,
}, async t => {
  const entry = process.env.DAPA_NATIVE_PLAYWRIGHT_ENTRY;
  const {chromium} = await import(isAbsolute(entry) ? pathToFileURL(entry).href : entry);
  const tmp = await mkdtemp(join(tmpdir(),"espa-tool-switch-"));
  t.after(()=>rm(tmp,{recursive:true,force:true}));
  const app = await startLinux({directory:join(tmp,"state"),webPort:0});
  t.after(()=>app.close());
  const browser = await chromium.launch({executablePath:process.env.DAPA_NATIVE_CHROMIUM_EXECUTABLE});
  t.after(()=>browser.close());
  const page = await browser.newPage();
  await page.route("**/api/local-catalog",r=>r.fulfill({json:{platform:"windows",workspaceId:"local-workspace",
    lumiModelManager:true,chatPlanning:true,nativeWebSearch:true,nativeWindowsDesktop:true,nativeTencentMeeting:true,nativeWindowsCloud:true,nativeMail:true,nativeLocalCalendar:true,
    models:[{id:"lumi:fixture",name:"fixture",tools:true,vision:true}]}}));
  const submitted=[];
  await page.route("**/api/local-chat",r=>{
    submitted.push(r.request().postDataJSON());
    return r.fulfill({contentType:"application/x-ndjson",body:'{"type":"delta","text":"工具回复"}\n{"type":"done"}\n'});
  });
  await page.goto(app.url);
  const field=page.locator("#composer-input");
  const send=async text=>{
    const original = await field.elementHandle();
    await field.fill(text);
    await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
    assert.equal(await original.evaluate(el => el === document.getElementById("composer-input")),true);
    await Promise.all([page.waitForRequest(r=>r.url().endsWith("/api/local-chat")),field.press("Enter")]);
    await page.locator('[data-action="send-message"]').waitFor();
  };
  for (const key of ["webSearch","desktopTools","calendarTools","cloudCalendarTools","mailTools","meetingTools"]) {
    const toggle=page.locator('.tool-toggle[data-group="'+key+'"]');
    await toggle.waitFor();
    if (await toggle.getAttribute("aria-pressed")==="true") await toggle.click();
    const original="执行测试任务 "+key;
    await send(original);
    assert.equal(submitted.at(-1)[key],false);
    if (key==="desktopTools") await page.reload();
    if (key==="calendarTools") await page.emulateMedia({colorScheme:"dark"});
    const off=await toggle.evaluate(el=>getComputedStyle(el).backgroundColor);
    await toggle.click();
    await page.locator('.tool-toggle[data-group="'+key+'"][aria-pressed=true] svg').waitFor();
    assert.notEqual(await toggle.evaluate(el=>getComputedStyle(el).backgroundColor),off);
    const retry=page.getByRole("button",{name:"重试上一条请求"});
    await retry.waitFor();
    if (key==="desktopTools") await send("已开启，重试");
    else {
      await Promise.all([page.waitForRequest(r=>r.url().endsWith("/api/local-chat")),retry.click()]);
      await page.locator('[data-action="send-message"]').waitFor();
    }
    const sent=submitted.at(-1);
    assert.equal(sent[key],true);
    assert.equal(sent.messages.at(-1).content,original);
    assert.deepEqual(sent.messages,submitted.at(-2).messages);
  }
  await t.test("mail credentials use the local account form and stay out of chat storage", async () => {
    await page.getByRole("button",{name:"邮箱账号"}).click();
    await page.locator("#mail-address").fill("sender@gmail.com");
    const password = "fixture-only-password";
    await page.locator("#mail-account-form [name=password]").fill(password);
    const response = page.waitForResponse(r => r.url().endsWith("/api/mail-account"));
    await page.getByRole("button",{name:"保存账号"}).click();
    assert.equal((await response).status(),200);
    await page.locator("#mail-account-form").waitFor({state:"hidden"});
    assert.ok(!(await page.evaluate(() => JSON.stringify(localStorage))).includes(password));
    assert.ok(!JSON.stringify(submitted).includes(password));
  });
  await t.test("search sources preview, expand and collapse repeatedly",async () => {
    const records = [1,2,3].map(n => ({title:"来源 "+n,url:"https://example.org/"+n,excerpt:"完整摘要 "+n}));
    await page.route("**/api/local-chat", r => r.fulfill({contentType:"application/x-ndjson",
      body:[{type:"sources",sources:records},{type:"delta",text:"找到三项资料。"},{type:"done"}].map(e=>JSON.stringify(e)).join("\n")+"\n"}), {times:1});
    await send("测试来源折叠");
    const box=page.locator('details[data-detail="sources"]').last();
    await box.waitFor();
    assert.equal(await box.evaluate(el=>el.open),false);
    assert.equal(await box.locator(".detail-preview").isVisible(),true);
    for (const open of [true,false,true,false]) {
      await box.locator("summary").click();
      assert.equal(await box.getByText("完整摘要 3").isVisible(),open);
    }
  });
  await t.test("opening the picker during startup includes installed FTW models after discovery",async()=>{
    const catalog=Promise.withResolvers();
    await page.route("**/api/local-catalog",async r=>{await catalog.promise; await r.fallback();});
    await page.route("**/api/installed-models",r=>r.fulfill({json:{active:null,models:[{id:"installed",name:"Qwen3.6-35B-A3B-NVFP4-FTW"}]}}));
    await page.reload();
    await page.locator(".model-selector-btn").click();
    catalog.resolve();
    await page.getByRole("dialog").getByRole("button",{name:/Qwen3\.6 \| NVFP4 \| 35B A3B/}).waitFor();
  });
  await t.test("the open picker shows models found after the background scan starts",async()=>{
    await page.getByRole("button",{name:"完成",exact:true}).click();
    let scans = 0;
    await page.route("**/api/installed-models",r=>r.fulfill({json:{
      scanning:++scans===1, models:[], sources:scans===1?[]:[
        {id:"nested",name:"nested-source",path:"E:/deep/nested-source",format:"safetensors"}],
    }}));
    await page.locator(".model-selector-btn").click();
    const dialog=page.getByRole("dialog");
    await dialog.getByRole("status").filter({hasText:"正在扫描"}).waitFor();
    await dialog.getByRole("button",{name:"转换",exact:true}).waitFor();
    assert.equal(await dialog.getByText(/正在扫描本地磁盘/).count(),0);
  });
  await t.test("vision switch defaults on and reloads the active FTW in the requested mode", async()=>{
    await page.getByRole("button",{name:"完成",exact:true}).click();
    const model={id:"visual",name:"fixture-Vision-FTW",vision:true,
      textVariant:{id:"text",name:"fixture-FTW",path:"/weights/text"}};
    let active=null, enabled=false;
    const selections=[];
    const state=()=>({active,visionEnabled:enabled,ready:!!active,phase:active?"ready":"idle",
      name:active==="text"?model.textVariant.name:model.name});
    await page.route("**/api/local-catalog",r=>r.fulfill({json:{platform:"windows",workspaceId:"local-workspace",
      lumiModelManager:true,models:active?[{id:"lumi:"+state().name,name:state().name,source:"lumi",vision:enabled}]:[]}}));
    await page.route("**/api/installed-models",r=>r.fulfill({json:{...state(),models:[model]}}));
    await page.route("**/api/select-model",r=>{
      const body=r.request().postDataJSON();
      selections.push(body);
      active=body.id;enabled=body.enableVision;
      return r.fulfill({json:state()});
    });
    await page.locator(".model-selector-btn").click();
    const dialog=page.getByRole("dialog"), toggle=dialog.getByRole("switch");
    await toggle.waitFor();
    assert.equal(await toggle.getAttribute("aria-checked"),"true");
    await toggle.click();
    assert.equal(selections.length,0);
    await dialog.getByRole("button",{name:"完成",exact:true}).click();
    await page.reload();
    await page.locator(".model-selector-btn").click();
    await toggle.waitFor();
    assert.equal(await toggle.getAttribute("aria-checked"),"false");
    await dialog.locator('[data-action="load-chat-model"]').click();
    await dialog.waitFor({state:"hidden"});
    assert.deepEqual(selections.at(-1),{id:"text",enableVision:false,expectedActive:null});
    await page.locator(".model-selector-btn").click();
    await toggle.waitFor();
    assert.equal(await toggle.getAttribute("aria-checked"),"false");
    assert.equal(await dialog.locator('[data-action="pick-model-close"]').count(),0);
    const ignoreMode=async r=>{
      active="visual";enabled=false;
      return r.fulfill({json:state()});
    };
    await page.route("**/api/select-model",ignoreMode);
    await toggle.click();
    await dialog.getByRole("alert").filter({hasText:"视觉状态"}).waitFor();
    assert.equal(await toggle.getAttribute("aria-checked"),"false");
    await page.unroute("**/api/select-model",ignoreMode);
    await toggle.click();
    await dialog.waitFor({state:"hidden"});
    assert.deepEqual(selections.at(-1),{id:"visual",enableVision:true,expectedActive:"visual"});
    await page.locator(".model-selector-btn").click();
    await toggle.waitFor();
    assert.equal(await toggle.getAttribute("aria-checked"),"true");
    const legacy=async r=>r.fulfill({json:{active:"visual",name:model.name,ready:true,models:[model]}});
    await dialog.getByRole("button",{name:"完成",exact:true}).click();
    await page.route("**/api/installed-models",legacy);
    await page.locator(".model-selector-btn").click();
    await dialog.getByText(/重启 ESPA 工作台/).waitFor();
    assert.equal(await dialog.getByRole("switch").count(),0);
    await page.unroute("**/api/installed-models",legacy);
  });
  await t.test("convert from the picker and keep the original available for another destination",async()=>{
    await page.getByRole("button",{name:"完成",exact:true}).click();
    const source = {id:"raw",name:"Qwen3.6-35B-A3B-NVFP4",path:"E:/models/raw",format:"gguf"};
    const volume = "D:/models";
    const target = volume + "/" + source.name + "-FTW";
    const ftw = {id:"converted",name:source.name+"-FTW",path:target};
    let phase = "idle";
    const conversion = () => ({target,verified:phase==="done",fraction:phase==="done"?1:0.5});
    await page.route("**/api/installed-models",r=>r.fulfill({json:{
      active:null,phase,conversion:phase==="idle"?null:conversion(),volumes:[{path:volume,free_gib:100}],
      models:phase==="done"?[ftw]:[],sources:[{...source,converted:phase==="done"}],
    }}));
    await page.route("**/api/convert-model",r=>{
      const body=r.request().postDataJSON();
      assert.equal(body.id,"raw");
      assert.equal(body.target,target);
      assert.deepEqual(Object.keys(body).sort(),["expectedActive","id","target"]);
      phase="converting";
      return r.fulfill({json:{phase,conversion:conversion()}});
    });
    await page.route("**/api/model-load-state",r=>{
      phase="done";
      return r.fulfill({json:{phase,conversion:conversion()}});
    });
    await page.locator(".model-selector-btn").click();
    const dialog = page.getByRole("dialog");
    await dialog.getByRole("button",{name:"转换",exact:true}).click();
    await dialog.getByLabel("保存位置").selectOption(volume);
    await page.waitForFunction(expected => document.querySelector("#conversion-target")?.value === expected, target);
    assert.equal(await dialog.getByLabel(/FTW 输出目录/).inputValue(),target);
    await dialog.getByRole("button",{name:"开始安全转换"}).click();
    await dialog.getByText(/正在安全转换/).waitFor();
    await dialog.getByText(/FTW 已通过校验/).waitFor();
    await dialog.locator('[data-action="load-chat-model"][data-model-id="converted"]').waitFor();
    await dialog.getByRole("button",{name:"重新转换"}).click();
    await dialog.getByLabel("保存位置").selectOption(volume);
    await page.waitForFunction(expected => document.querySelector("#conversion-target")?.value === expected, target+"-2");
    assert.equal(await dialog.getByLabel(/FTW 输出目录/).inputValue(),target+"-2");
    await dialog.getByRole("button",{name:"返回"}).click();
    Object.assign(source,{family:"dsv41flash",name:"DeepSeek-V4.1-Flash-1017-IQ2_XXS"});
    await page.route("**/api/conversion-tokenizer",r=>r.fulfill({json:{supported:true,missing:true}}));
    await dialog.getByRole("button",{name:"完成",exact:true}).click();
    await page.locator(".model-selector-btn").click();
    await dialog.getByRole("button",{name:"重新转换"}).click();
    const download=dialog.getByRole("button",{name:"下载并转换",exact:true});
    await download.waitFor();
    await dialog.getByLabel(/FTW 输出目录/).fill("D:/chosen/DeepSeek-FTW");
    let attempts=0;
    await page.route("**/api/convert-model",r=>{
      const body=r.request().postDataJSON();
      assert.equal(body.downloadTokenizer,true);
      assert.equal(body.target,"D:/chosen/DeepSeek-FTW");
      if (++attempts===1) return r.fulfill({status:502,json:{error:"download_conversion_sources_failed"}});
      phase="converting";
      return r.fulfill({json:{phase,conversion:conversion()}});
    });
    await download.click();
    await dialog.getByRole("alert").filter({hasText:"重试"}).waitFor();
    assert.equal(await dialog.getByLabel(/FTW 输出目录/).inputValue(),"D:/chosen/DeepSeek-FTW");
    await download.click();
    await dialog.getByText(/FTW 已通过校验/).waitFor();
    assert.equal(attempts,2);
  });
});

test("Chrome keeps the reader's position across resource polls, streaming and completion", {
  skip: !process.env.DAPA_NATIVE_PLAYWRIGHT_ENTRY && "set DAPA_NATIVE_PLAYWRIGHT_ENTRY to run the browser regression",
  timeout: 45000,
}, async t => {
  const entry = process.env.DAPA_NATIVE_PLAYWRIGHT_ENTRY;
  const { chromium } = await import(isAbsolute(entry) ? pathToFileURL(entry).href : entry);
  const temporary = await mkdtemp(join(tmpdir(), "espa-scroll-"));
  const directory = join(temporary, "state");
  t.after(() => rm(temporary, { recursive: true, force: true }));
  let stream = Promise.withResolvers();
  const engine = http.createServer(async (req, res) => {
    if (req.url === "/v1/models") return res.end(JSON.stringify({ data: [
      { id: "fixture", owned_by: "local", lumi_runtime: "native", weight_format: "FTW", instance_id: "scroll1", input_modalities: ["text", "image"] },
    ] }));
    if (req.url !== "/v1/chat/completions") return res.writeHead(404).end();
    req.resume();
    res.writeHead(200, { "content-type": "text/event-stream" });
    stream.resolve(res);
  });
  engine.listen(0, "127.0.0.1");
  await once(engine, "listening");
  t.after(() => { engine.closeAllConnections(); engine.close(); });
  const app = await startLinux({ directory, enginePort: engine.address().port, webPort: 0 });
  t.after(() => app.close());
  const browser = await chromium.launch({ executablePath: process.env.DAPA_NATIVE_CHROMIUM_EXECUTABLE, args: ["--disable-gpu"] });
  t.after(() => browser.close());
  const page = await browser.newPage({ viewport: { width: 1280, height: 800 } });
  await page.addInitScript(() => {
    const conv = { id: "history", title: "History", draft: "", transfers: Array.from({ length: 24 }, (_, i) => ({
      id: "transfer" + i, messageId: String(i), statusText: "Done", startedAt: 100000 + i,
      requestPreview: "User request", responsePreview: "Assistant response",
    })), messages:
      Array.from({ length: 36 }, (_, i) => ({ id: String(i), role: "user", content: "Historical message " + i, createdAt: 100000 + i })) };
    localStorage.setItem("espa.web.state.v1", JSON.stringify({ conversations: [conv, ...Array.from({ length: 45 }, (_, i) => ({ ...conv, id: "archive" + i, messages: [], transfers: [] }))], activeConversationId: conv.id }));
  });
  await page.goto(app.url);
  await page.waitForFunction(() => document.querySelector(".model-selector-btn")?.textContent.includes("fixture"));
  const thread = page.locator("#chat-thread");
  const setPosition = top => thread.evaluate((el, pos) => el.scrollTop = pos === "bottom" ? el.scrollHeight : pos, top);
  const position = () => thread.evaluate(el => el.scrollTop);
  const gap = () => thread.evaluate(el => el.scrollHeight - el.clientHeight - el.scrollTop);
  const nextPaint = () => page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
  const panel = page.locator(".monitor-panel .panel-scroll");
  const sidebar = page.locator(".sidebar-scroll");
  for (const region of [panel, sidebar]) {
    await region.hover();
    await page.mouse.wheel(0, 200);
    await page.waitForFunction(el => el.scrollTop > 0, await region.elementHandle());
  }
  const sideTop = await sidebar.evaluate(el => el.scrollTop);
  const panelTop = await panel.evaluate(el => el.scrollTop);
  await setPosition(340);
  await page.waitForResponse(r => r.url().endsWith("/api/resources"));
  await nextPaint();
  assert.equal(await position(), 340, "idle poll");
  await thread.hover();
  await page.mouse.wheel(0, 150);
  await page.waitForFunction(() => document.getElementById("chat-thread").scrollTop > 340);
  await nextPaint();
  const readingTop = await position();
  await page.waitForResponse(r => r.url().endsWith("/api/resources"));
  await nextPaint();
  assert.equal(await position(), readingTop, "idle wheel position survives the next periodic poll");
  assert.deepEqual([await sidebar.evaluate(el => el.scrollTop), await panel.evaluate(el => el.scrollTop)],
    [sideTop, panelTop], "sidebar and monitor across resource polls");
  const input = page.locator("#composer-input");
  await input.fill("Continue");
  await input.press("Enter");
  const response = await stream.promise;
  const send = text => response.write("data: " + JSON.stringify({ model: "fixture", choices: [{ delta: { content: text } }] }) + "\n\n");
  const sendAndPaint = async (marker, prefix = "") => {
    send(prefix + ("\n\nParagraph of streamed text.").repeat(18) + "\n\n" + marker);
    await page.waitForFunction(m => document.querySelector("#chat-thread")?.textContent.includes(m), marker);
    await nextPaint();
  };
  const columns = Array.from({ length: 16 }, (_, i) => "Column label " + i);
  const tableText = [columns, columns.map(() => "---"), columns].map(row => "| " + row.join(" | ") + " |").join("\n");
  send("<think>模型返回的思考</think>");
  const thinking = thread.locator('details[data-detail="thinking"]').last();
  await thinking.locator(".thinking-content").waitFor();
  assert.equal(await thinking.evaluate(el => el.open),true);
  await sendAndPaint("first-marker", tableText);
  const table = thread.locator(".md-table-scroll");
  assert.equal(await table.locator("th").count(), 16);
  assert.equal(await table.evaluate(el => el.scrollLeft = 90), 90);
  assert.equal(await position(), readingTop, "output while reading history");
  await setPosition("bottom");
  const previousBottom = await position();
  await sendAndPaint("second-marker");
  assert.ok(await position() > previousBottom);
  assert.equal(await table.evaluate(el => el.scrollLeft), 90, "wide table stays at the column being read during output");
  assert.ok(await gap() <= 2, "output follows the bottom");
  await setPosition(512);
  await sendAndPaint("third-marker");
  assert.equal(await position(), 512, "moving up detaches");
  response.end('data: {"model":"fixture","choices":[{"delta":{},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n');
  await page.locator('[data-action="send-message"]').waitFor();
  assert.equal(await position(), 512, "completion keeps the reading position");
  assert.equal(await panel.evaluate(el => el.scrollTop), panelTop, "monitor while streaming");

  assert.equal(await thinking.evaluate(el => el.open),false);
  for (const expected of [true,false,true]) {
    await thinking.locator("summary").click();
    assert.equal(await thinking.evaluate(el => el.open),expected);
  }

  stream = Promise.withResolvers();
  await input.fill("测试中断时的思考折叠");
  await input.press("Enter");
  const interrupted = await stream.promise;
  interrupted.write('data: {"model":"fixture","choices":[{"delta":{"reasoning_content":"尚未结束的推理"}}]}\n\n');
  const partial = thread.locator('details[data-detail="thinking"]').last();
  await partial.getByText("尚未结束的推理").waitFor();
  await page.locator('[data-action="stop-stream"]').click();
  await page.locator('[data-action="send-message"]').waitFor();
  assert.equal(await partial.evaluate(el => el.open),false);
  await partial.locator("summary").click();
  assert.ok(await partial.getByText("尚未结束的推理").isVisible());
  interrupted.end();

  const catalog = Promise.withResolvers();
  await page.route("**/api/local-catalog", async route => { await catalog.promise; await route.continue(); });
  await page.route("**/api/local-chat", route => route.fulfill({ contentType: "application/x-ndjson",
    body: '{"type":"delta","text":"catalog ready"}\n{"type":"done"}\n' }));
  await page.reload();
  await page.locator("#composer-input").fill("Send while the local model catalog loads");
  await page.locator('[data-action="send-message"]').click();
  catalog.resolve();
  await page.getByText("catalog ready", { exact: true }).first().waitFor();
  assert.equal(await page.locator('[role="dialog"]').count(), 0, "sending during startup uses the discovered model");

  await t.test("pasting a screenshot attaches a JPEG to this conversation only", async () => {
    const png = await page.screenshot();
    const paste = () => page.evaluate(bytes => {
      const el = document.getElementById("composer-input");
      const clipboard = new DataTransfer();
      clipboard.items.add(new File([Uint8Array.from(atob(bytes), c => c.charCodeAt(0))], "screenshot.png", { type: "image/png" }));
      return el.dispatchEvent(new ClipboardEvent("paste", { bubbles: true, cancelable: true, clipboardData: clipboard }));
    }, png.toString("base64"));
    await input.fill("Describe the screenshot");
    assert.equal(await paste(), false);
    const thumbnail = page.locator(".attachment-chip img");
    await thumbnail.waitFor();
    const uri = await thumbnail.getAttribute("src");
    assert.match(uri, /^data:image\/jpeg;base64,/);
    assert.ok(Buffer.from(uri.split(",")[1], "base64").length <= 112000);
    await paste();
    assert.equal(await thumbnail.count(), 1);
    await page.locator('[data-action="new-chat"]:visible').first().click();
    await thumbnail.waitFor({ state: "detached" });
    assert.equal(await thumbnail.count(), 0);
    await page.locator('[data-action="nav-back"]:visible').first().click();
    await thumbnail.waitFor();
    const posted = page.waitForRequest(r => r.url().endsWith("/api/local-chat"));
    await input.press("Enter");
    const sent = (await posted).postDataJSON().messages.at(-1);
    assert.deepEqual(sent.jpegImages, [uri.split(",")[1]]);
    assert.equal(sent.content, "Describe the screenshot");
    await page.locator('[data-action="send-message"]').waitFor();
    assert.equal(await input.evaluate(el => {
      const clip = new DataTransfer(); clip.setData("text/plain", "普通粘贴");
      return el.dispatchEvent(new ClipboardEvent("paste", { bubbles: true, cancelable: true, clipboardData: clip }));
    }), true);
  });

  if (process.platform === "win32") await t.test("calendar requests follow the visible per-chat setting and default on for unconfigured chats", async () => {
    const toggle = page.locator('[data-action="toggle-calendar-tools"]');
    const submit = async enabled => {
      await page.locator(`[data-action="toggle-calendar-tools"][aria-pressed="${enabled}"]`).waitFor({ timeout: 3000 });
      const submitted = page.waitForRequest(req => req.url().endsWith("/api/local-chat"));
      await input.fill("明早 9–10 有什么日程？");
      await input.press("Enter");
      assert.equal((await submitted).postDataJSON().calendarTools, enabled);
      await page.locator('[data-action="send-message"]').waitFor();
    };
    await submit(true); // Restored chat from before the calendar preference existed.
    await toggle.click();
    await submit(false);
    await toggle.click();
    await submit(true);
    await page.locator('[data-action="new-chat"]:visible').first().click();
    await submit(true);
  });
});

test("the browser previews a complete email and can decline it before transport", {
  skip: !process.env.DAPA_NATIVE_PLAYWRIGHT_ENTRY, timeout: 45000,
}, async t => {
  const entry = process.env.DAPA_NATIVE_PLAYWRIGHT_ENTRY;
  const {chromium} = await import(isAbsolute(entry) ? pathToFileURL(entry).href : entry);
  const temporary = await mkdtemp(join(tmpdir(), "espa-mail-review-"));
  t.after(() => rm(temporary, {recursive:true, force:true}));
  const envelope = {to:"receiver@example.org", subject:"模拟主题", body:""};
  const modelRequests = [];
  const engine = http.createServer(async (req, res) => {
    if (req.url === "/v1/models") return res.end(JSON.stringify({data:[{
      id:"fixture", owned_by:"local", lumi_runtime:"native", weight_format:"FTW", instance_id:"mail1",
    }]}));
    if (req.url !== "/v1/chat/completions") return res.writeHead(404).end();
    let raw = "";
    for await (const chunk of req) raw += chunk;
    modelRequests.push(JSON.parse(raw));
    const call = {index:0,id:"mail",type:"function",function:{name:"mail_send",arguments:JSON.stringify(envelope)}};
    const frame = {model:"fixture",choices:[{delta:{tool_calls:[call]},finish_reason:"tool_calls"}]};
    res.writeHead(200, {"content-type":"text/event-stream"});
    res.end("data: "+JSON.stringify(frame)+"\n\ndata: [DONE]\n\n");
  });
  engine.listen(0,"127.0.0.1");
  await once(engine,"listening");
  t.after(() => {engine.closeAllConnections(); engine.close();});
  const app = await startLinux({directory:join(temporary,"state"), enginePort:engine.address().port, webPort:0});
  t.after(() => app.close());
  const browser = await chromium.launch({executablePath:process.env.DAPA_NATIVE_CHROMIUM_EXECUTABLE});
  t.after(() => browser.close());
  const page = await browser.newPage();
  await page.goto(app.url);
  const toggle = page.locator('.tool-toggle[data-group="mailTools"]');
  await toggle.waitFor();
  assert.equal(await toggle.getAttribute("aria-pressed"),"false");
  const password = "test-only-code.123!";
  const input = page.locator("#composer-input");
  await input.fill("给邮箱 receiver@example.org 发送一条邮件，主题是“模拟主题”，正文置空。用我的邮箱和客户端授权码 sender@stu.pku.edu.cn, "+password);
  assert.ok(!(await page.evaluate(() => JSON.stringify(localStorage))).includes(password));
  const configured = page.waitForRequest(r => r.url().endsWith("/api/mail-account") && r.method() === "POST");
  await input.press("Enter");
  const account = (await configured).postDataJSON();
  assert.equal(account.email,"sender@stu.pku.edu.cn");
  assert.equal(account.password,password);
  assert.equal(account.authorizationCode,true);
  const review = page.getByRole("group",{name:"确认发送邮件"});
  await review.waitFor();
  for (const value of ["sender@stu.pku.edu.cn","（无正文）",envelope.to,envelope.subject]) assert.ok((await review.innerText()).includes(value));
  assert.ok(modelRequests[0].tools.some(t => t.function.name === "mail_send"));
  assert.ok(!JSON.stringify(modelRequests).includes(password));
  assert.ok(!(await page.locator("body").innerText()).includes(password));
  const stored = await page.evaluate(() => localStorage.getItem("espa.web.state.v1"));
  assert.ok(!stored.includes(password));
  assert.ok(stored.includes("[密码已隐藏]"));
  assert.ok(JSON.parse(stored).conversations[0].transfers[0].privacy.categoryTitles.includes("密码"));
  const decision = page.waitForRequest(r => r.url().endsWith("/local-action-result"));
  await review.getByRole("button",{name:"拒绝"}).click();
  assert.equal((await decision).postDataJSON().output, "declined");
  await page.getByText(/用户没有确认，邮件没有发送/).first().waitFor();
  await page.locator('[data-action="send-message"]').waitFor();
  await page.locator('[data-action="new-chat"]:visible').first().click();
  await input.fill("发邮件到 receiver@example.org。我的登录凭据：" + password);
  const before = modelRequests.length;
  await input.press("Enter");
  const accountForm = page.getByRole("dialog",{name:"发件邮箱"});
  await accountForm.waitFor();
  assert.equal(modelRequests.length,before);
  assert.ok(!(await page.evaluate(() => JSON.stringify(localStorage))).includes(password));
  await accountForm.getByLabel("邮箱地址").fill("sender@stu.pku.edu.cn");
  await accountForm.getByLabel("登录密码或客户端授权码").fill(password);
  await accountForm.getByLabel("使用客户端授权码").check();
  await accountForm.getByLabel("邮件任务").fill("给 receiver@example.org 发邮件，主题为模拟主题，正文置空。");
  await accountForm.getByRole("button",{name:"继续邮件任务"}).click();
  await review.waitFor();
  assert.ok((await review.innerText()).includes("sender@stu.pku.edu.cn"));
  assert.ok(!JSON.stringify(modelRequests).includes(password));
  assert.ok(!(await page.evaluate(() => JSON.stringify(localStorage))).includes(password));
  await review.getByRole("button",{name:"拒绝"}).click();
});

test("PKU student mailbox fills its official password form and sends a reviewed empty-body email in an isolated browser", {
  skip: !process.env.DAPA_NATIVE_PLAYWRIGHT_ENTRY, timeout:35000,
}, async t => {
  const {sendMail, setMailTimeScale} = await import("../espa-apple/server/espa/mail.mjs");
  setMailTimeScale(.08);
  t.after(()=>setMailTimeScale(1));
  const entry = process.env.DAPA_NATIVE_PLAYWRIGHT_ENTRY;
  const {chromium} = await import(isAbsolute(entry) ? pathToFileURL(entry).href : entry);
  const browser = await chromium.launch({executablePath:process.env.DAPA_NATIVE_CHROMIUM_EXECUTABLE});
  t.after(()=>browser.close());
  const context = await browser.newContext({serviceWorkers:"block"});
  const page = await context.newPage();
  const login = '<form id="loginform" action="https://mail.qiye.163.com/login/domainEntLogin" method="post"><input name="domain" type="hidden" value="stu.pku.edu.cn"><input id="account_name" name="account_name"><input id="password" name="password" type="password"><input hidden id="verify_code"><button id="submit-btn">登录</button></form>';
  const inbox = '<li role="button">写信</li><input class="nui-editableAddr-ipt"><input id="fixture_subjectInput"><div role="button" class="nui-mainBtn" onclick="document.body.innerText=\'邮件已发送\'">发送</div>';
  let logins=0, confirmed=0;
  await context.route("**/*", async route => {
    const req = route.request();
    if (req.url() === "https://mail.stu.pku.edu.cn/") return route.fulfill({contentType:"text/html; charset=utf-8",body:login});
    if (req.url() === "https://mail.qiye.163.com/login/domainEntLogin" && req.method()==="POST") {
      const form = new URLSearchParams(req.postData());
      assert.equal(form.get("account_name"),"sample");
      assert.equal(form.get("password"),"fixture-only");
      logins++;
      return route.fulfill({contentType:"text/html; charset=utf-8",body:inbox});
    }
    return route.abort();
  });
  const result = await sendMail({account:{email:"sample@stu.pku.edu.cn",password:"fixture-only"},
    withPage:fn=>fn(page), step:()=>{}, handoff:async()=>assert.fail("unexpected manual handoff"),
    confirm:async summary=>{assert.match(summary,/receiver@example.org/);assert.match(summary,/模拟主题/);confirmed++;return true;}},
    {to:"receiver@example.org",subject:"模拟主题",body:""});
  assert.equal(logins,1);
  assert.equal(confirmed,1);
  assert.equal(result.sent,true);
});

test("PKU captcha handback continues the verified mailbox session", {
  skip: !process.env.DAPA_NATIVE_PLAYWRIGHT_ENTRY, timeout:90000,
}, async t => {
  const {setMailTimeScale} = await import("../espa-apple/server/espa/mail.mjs");
  const {createPortableMail} = await import("./native-host/mail.mjs");
  const entry = process.env.DAPA_NATIVE_PLAYWRIGHT_ENTRY;
  const {chromium} = await import(isAbsolute(entry) ? pathToFileURL(entry).href : entry);
  const browser = await chromium.launch({executablePath:process.env.DAPA_NATIVE_CHROMIUM_EXECUTABLE});
  t.after(()=>browser.close());
  setMailTimeScale(.05);
  t.after(()=>setMailTimeScale(1));
  for (const mode of ["type only","human submits to popup","human submits in place","enterprise compose page","empty code","cancel","invalid code"]) await t.test(mode,async () => {
    const context = await browser.newContext({serviceWorkers:"block"});
    const page = await context.newPage();
    const home = "https://mail.stu.pku.edu.cn/";
    const action = "https://mail.qiye.163.com/login/domainEntLogin";
    const popup = mode === "human submits to popup";
    const login = '<form id="loginform" method="post" action="'+action+'"'+(popup?' target="_blank"':'')+'><input type="hidden" name="domain" value="stu.pku.edu.cn"><input id="account_name" name="account_name"><input id="password" type="password" name="password"><input id="verify_code" name="verify_code"><button id="submit-btn">登录</button></form>';
    const classicInbox = '<li role="button">写信</li><input class="nui-editableAddr-ipt"><input id="test_subjectInput"><div contenteditable="true"></div><div role="button" class="nui-mainBtn" onclick="document.body.innerText=\'邮件已发送\'">发送</div>';
    const corporateInbox = '<button onclick="this.hidden=true">写邮件</button><input aria-label="收件人"><input aria-label="主题"><div aria-label="正文" contenteditable="true"></div><button onclick="document.body.innerText=\'邮件已发送\'">发送</button>';
    const inbox = mode === "enterprise compose page" ? corporateInbox : classicInbox;
    let homes=0, opens=0, handbacks=0, submits=0, confirms=0;
    await context.route("**/*", async route=>{
      if (route.request().url() === home) {
        homes++;
        return route.fulfill({contentType:"text/html; charset=utf-8",body:login});
      }
      if (route.request().url() === action && route.request().method() === "POST") {
        submits++;
        const form = new URLSearchParams(route.request().postData());
        assert.equal(form.get("account_name"),"sample");
        assert.equal(form.get("password"),"sample-password");
        assert.equal(form.get("verify_code"),"fixture-code");
        return route.fulfill({contentType:"text/html; charset=utf-8",body:mode === "invalid code" ? "验证码错误" : inbox});
      }
      return route.abort();
    });
    const service=createPortableMail({browser:{async openMailWindow() {
      opens++;
      return {page,close:()=>context.close()};
    }}});
    service.configure({conversationId:"test",email:"sample@stu.pku.edu.cn",password:"sample-password"});
    try {
      const result=await service.send("test",{to:"recipient@example.org",subject:"测试进度",body:"模拟的整理内容"},{
        signal:new AbortController().signal,step:()=>{},review:async (detail,label)=>{
          if (label === "确认发送邮件") {
            confirms++;
            assert.match(detail,/recipient@example.org/);
            assert.match(detail,/测试进度/);
            assert.match(detail,/模拟的整理内容/);
            return true;
          }
          handbacks++;
          if (mode === "cancel" || handbacks > 1) return false;
          if (mode === "empty code") return true;
          await page.locator("#verify_code").fill("fixture-code");
          if (popup || mode === "human submits in place") await page.locator("#submit-btn").click();
          return true;
        }});
      assert.equal(result.ok,!["cancel","invalid code","empty code"].includes(mode),result.message);
      assert.equal(opens,1);
      assert.equal(homes,1);
      assert.equal(handbacks,1);
      assert.equal(submits,["cancel","empty code"].includes(mode) ? 0 : 1);
      assert.equal(confirms,result.ok ? 1 : 0);
      if (mode === "invalid code" || mode === "empty code") assert.match(result.message,/验证码/);
    } finally { await context.close(); }
  });
});
