// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { mkdtemp,rm } from "node:fs/promises";
import { createWindowsCloud } from "./windows-cloud.mjs";
import { validWindowsArgs } from "./windows-actions.mjs";
import { createWindowsDesktop } from "./windows-wechat.mjs";
import { withToolTraffic } from "./tool-traffic.mjs";

test("WeChat can surface a covered, minimized or hidden window and return focus after review", {
  skip: process.platform !== "win32" || !process.env.ESPA_TEST_WINDOW_FOCUS,
}, () => {
  const script = `
    $ErrorActionPreference='Stop'
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -Path $env:ESPA_WINDOW_SOURCE
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class FocusFixture {
    public static System.Threading.Tasks.Task<bool> Activate(System.Reflection.MethodInfo method, IntPtr window) {
        return System.Threading.Tasks.Task.Run(() => (bool)method.Invoke(null,new object[] {window}));
    }
    [DllImport("user32")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32")] public static extern bool SetWindowPos(IntPtr h,IntPtr after,int x,int y,int w,int ht,uint flags);
    [DllImport("user32")] public static extern IntPtr WindowFromPoint(POINT point);
    [DllImport("user32")] public static extern IntPtr GetAncestor(IntPtr h,uint flag);
    public struct POINT { public int x,y; }
}
'@
    function Pump { [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 100 }
    function Present($handle) {
      $work=[FocusFixture]::Activate([WeChatWindow].GetMethod('Present'),$handle)
      while (-not $work.IsCompleted) { Pump }
      return $work.Result
    }
    $before=[FocusFixture]::GetForegroundWindow()
    $target=[Windows.Forms.Form]::new(); $browser=[Windows.Forms.Form]::new()
    try {
      foreach ($f in $target,$browser) {
        $f.Text='ESPA window focus test'; $f.ShowInTaskbar=$false
        $f.StartPosition='Manual'; $f.SetBounds(120,120,210,100); $f.Show()
      }
      $h=$target.Handle; $other=$browser.Handle
      $point=New-Object FocusFixture+POINT; $point.x=160; $point.y=160
      if (-not (Present $h)) { throw 'could not activate test form' }
      [void][FocusFixture]::SetWindowPos($other,[IntPtr]::Zero,0,0,0,0,19)
      Pump
      if ([FocusFixture]::GetForegroundWindow() -ne $h -or [FocusFixture]::GetAncestor([FocusFixture]::WindowFromPoint($point),2) -ne $other) { throw 'failed to reproduce covered foreground' }
      foreach ($mode in 'covered','minimized','hidden') {
        if ($mode -eq 'minimized') { $target.WindowState='Minimized' }
        if ($mode -eq 'hidden') { $target.Hide() }
        Pump
        if (-not (Present $h)) { throw "activation failed: $mode" }
        Pump
        if ([FocusFixture]::GetAncestor([FocusFixture]::WindowFromPoint($point),2) -ne $h) { throw "target still covered: $mode" }
        [WeChatWindow]::ReturnTo($h,$other,($mode -eq 'hidden'),($mode -eq 'minimized'))
        Pump
        if ([FocusFixture]::GetForegroundWindow() -ne $other) { throw 'browser lost focus' }
        if ($mode -eq 'hidden' -and [WeChatWindow]::IsWindowVisible($h)) { throw 'hidden state lost' }
        if ($mode -eq 'minimized' -and -not [WeChatWindow]::IsIconic($h)) { throw 'minimized state lost' }
        $target.WindowState='Normal'
      }
    } finally {
      foreach ($f in $browser,$target) { [WeChatWindow]::ReturnTo($f.Handle,$before,$false,$false); $f.Dispose() }
    }
  `;
  const binary = join(process.env.SystemRoot,"System32/WindowsPowerShell/v1.0/powershell.exe");
  execFileSync(binary,["-STA","-NoProfile","-NonInteractive","-EncodedCommand",Buffer.from(script,"utf16le").toString("base64")],
    {windowsHide:true,env:{...process.env,ESPA_WINDOW_SOURCE:fileURLToPath(new URL("./WeChatWindow.cs",import.meta.url))},timeout:30000});
});

test("Google primary calendar returns provider events across pages and rechecks the revision before deleting",async () => {
  const calls = [];
  let etag = "1";
  const original = {id:"a",summary:"demo",start:{dateTime:"2027-01-01T10:00Z"},end:{dateTime:"2027-01-01T11:00Z"}};
  const gcal = async (method,params,body) => {
    calls.push([method,params,body]);
    if (method === "list") return params.pageToken ? {items:[{...original,id:"b"}]} : {items:[original],nextPageToken:"page2"};
    if (method === "get") return {...original,etag};
    return {...original,...body};
  };
  const run = createWindowsCloud(null,{gcal});
  const ctx = {workspaceId:"test",requestId:"turn"};
  const period = {start:original.start.dateTime,end:original.end.dateTime,provider:"google"};
  assert.match((await run("cloud_calendar_list",period,ctx)).message,/ID a[\s\S]*ID b/);
  await run("cloud_calendar_create",{...period,title:"demo"},ctx);
  assert.equal(calls.at(-1)[0],"insert");
  assert.equal(calls.at(-1)[2].id.length,64);
  const input = {provider:"google",event_id:"a"};
  const review = await run("cloud_calendar_delete",input,{...ctx,preview:true});
  etag = "2";
  assert.equal((await run("cloud_calendar_delete",input,{...ctx,reviewed:review.revision})).ok,false);
  assert.equal(calls.at(-1)[0],"get");
  const current = await run("cloud_calendar_update",{...input,...period},{...ctx,preview:true});
  await run("cloud_calendar_update",{...input,...period},{...ctx,reviewed:current.revision});
  assert.equal(calls.at(-1)[0],"patch");
  await run("cloud_calendar_delete",input,{...ctx,reviewed:current.revision});
  assert.equal(calls.at(-1)[0],"delete");
});

test("scheduled Outlook mail survives restarting, is bound to the approved account and is submitted once",async t => {
  const dir = await mkdtemp(join(tmpdir(),"espa-outbox-"));
  t.after(()=>rm(dir,{recursive:true,force:true}));
  let clock = Date.parse("2027-01-01T12:00Z"), sends = 0;
  const account = "demo@example.org";
  const ms = async (method,path,body,expected) => {
    if (path.startsWith("/me?")) return {account,data:{mail:account}};
    assert.equal(path,"/me/sendMail"); assert.equal(expected,account);
    assert.equal(body.message.toRecipients[0].emailAddress.address,account);
    sends++;
  };
  const open = ()=>createWindowsCloud(join(dir,"outbox.db"),{ms,now:()=>clock});
  const ctx = {workspaceId:"a",requestId:"1"};
  const args = {recipient:"self",body:"test",subject:"test",send_at:"2027-01-01T12:01Z"};
  const review = await open()("outlook_schedule",args,{...ctx,preview:true});
  assert.equal((await open()("outlook_schedule",args,{...ctx,reviewed:review.revision})).ok,true);
  await open().deliverDue(); assert.equal(sends,0);
  clock+=60000; await open().deliverDue(); await open().deliverDue();
  assert.equal(sends,1);
  assert.match((await open()("outlook_scheduled",{},ctx)).message,/微软已接受/);
  assert.doesNotMatch((await open()("outlook_scheduled",{},{...ctx,workspaceId:"b"})).message,/test/);
});

test("desktop targets and terminal commands use the bounded schema",()=>{
  assert.equal(validWindowsArgs("windows_terminal",{command:"date"}),true);
  assert.equal(validWindowsArgs("windows_terminal",{command:"whoami /all"}),false);
  assert.equal(validWindowsArgs("windows_click",{window_id:"123:456",x:-1,y:0}),false);
  assert.equal(validWindowsArgs("windows_type",{window_id:"123:456",text:"literal{test}"}),true);
});

test("WeChat accepts multiline message bodies without relaxing contact or keyboard input validation", () => {
  const contact = "文件传输助手";
  for (const eol of ["\n", "\r\n"]) {
    const text = ["监控快照", "", "CPU：8.7%", "磁盘：94%"].join(eol);
    assert.ok(validWindowsArgs("wechat_send_message", {contact, text}));
    assert.equal(validWindowsArgs("wechat_send_message", {contact: contact + eol + "x", text}), false);
    assert.equal(validWindowsArgs("windows_type", {window_id:"123:456", text}), false);
  }
  for (const text of ["\r\n ", "A\u0000B", "A\u0085B", "x".repeat(1025)]) {
    assert.equal(validWindowsArgs("wechat_send_message", {contact, text}), false);
  }
});

test("WeChat does not submit again after a lost receipt or a verified send", async t => {
  const dir = await mkdtemp(join(tmpdir(),"espa-wx-"));
  t.after(()=>rm(dir,{recursive:true,force:true}));
  const file = join(dir,"receipts.db");
  const args = {contact:"文件传输助手",text:"test\n\nCPU: 8.7%"};
  let sends = 0;
  const run = async (_,request) => {
    if (request.preview) return {ok:true,revision:"chat-1",resumeDraft:request.resumeDraft};
    sends++;
    assert.equal(request.resumeDraft,sends === 4);
    if (sends === 1) throw Error("timeout after click");
    if (sends === 3) return {ok:false,submitted:false,message:"stopped before click"};
    return {ok:true,verified:true,message:"read back"};
  };
  const ctx = {workspaceId:"one",requestId:"first"};
  const traffic = [];
  const send = (input,context) => withToolTraffic((up,down) => traffic.push([up,down]),
    () => createWindowsDesktop(file,run)("wechat_send_message",input,context));
  assert.equal((await send(args,ctx)).ok,false);
  assert.equal((await send({...args,contact:" "},{...ctx,preview:true})).ok,false);
  const {revision} = await send(args,{...ctx,preview:true});
  for (let i=0;i<2;i++) assert.match((await send(args,{...ctx,reviewed:revision})).message,/待核实/);
  assert.equal(sends,1);
  assert.equal((await send(args,{...ctx,preview:true})).resumeDraft,false);
  const next = {...ctx,requestId:"second",reviewed:revision};
  for (let i=0;i<2;i++) assert.equal((await send(args,next)).ok,true);
  assert.equal((await send({...args,text:args.text.replaceAll("\n","\r\n")},next)).ok,true);
  assert.equal((await send({...args,text:"different"},next)).ok,false);
  assert.equal(sends,2);
  const retry = {...ctx,requestId:"third",reviewed:revision};
  assert.match((await send(args,retry)).message,/before click/);
  assert.equal((await send(args,{...retry,preview:true})).resumeDraft,true);
  assert.equal((await send({...args,text:"different"},{...retry,preview:true})).resumeDraft,false);
  assert.equal((await send({...args,text:"different"},retry)).ok,false);
  assert.equal((await send(args,retry)).ok,true);
  assert.equal((await send(args,retry)).ok,true);
  assert.equal(sends,4);
  assert.deepEqual(traffic, [[Buffer.byteLength(args.text),0],[Buffer.byteLength(args.text),0]]);
});

test("a delayed mixed WeChat delivery reports submitted payloads once even when a receipt is lost", async t => {
  const dir=await mkdtemp(join(tmpdir(),"espa-wx-partial-"));
  t.after(()=>rm(dir,{recursive:true,force:true}));
  const amounts=[];
  let submits=0;
  const send=createWindowsDesktop(join(dir,"receipt.db"),async (_,request,signal,onSubmitted)=>{
    submits++;
    onSubmitted(0);
    assert.deepEqual(amounts,[6]);
    onSubmitted(1);
    onSubmitted(1);
    throw Error("connection lost before final receipt");
  });
  const input={contact:"Studio",text:"你好",image_index:1,file_indices:[1]};
  const ctx={workspaceId:"local",requestId:"one",reviewed:"checked",image:"data:image/jpeg;base64,/9j/2Q==",
    files:[{name:"test.txt",contentBase64:"YWJj"}]};
  const run=()=>withToolTraffic(up=>amounts.push(up),()=>send("wechat_send_message",input,ctx));
  assert.equal((await run()).deliveryStatus,"待核实");
  assert.deepEqual(amounts,[6,4]);
  assert.equal((await run()).ok,false);
  assert.equal(submits,1);
  assert.deepEqual(amounts,[6,4]);
});

test("WeChat visual matching distinguishes local contact sections, duplicate names and narrow drafts", {skip:process.platform !== "win32"}, () => {
  const helper = fileURLToPath(new URL("./wechat-visual.ps1",import.meta.url));
  const script = `
    $ErrorActionPreference='Stop'
    $ProgressPreference='SilentlyContinue'
    . $env:ESPA_VISUAL_TEST_HELPER
    . (Join-Path (Split-Path $env:ESPA_VISUAL_TEST_HELPER) 'windows-wechat.ps1')
    $lf=[string][char]10
    $expected="Test"+$lf+$lf+"磁盘：94%"
    if (-not [WeChatClipboard]::SameText($expected.Replace($lf,[Environment]::NewLine),$expected)) { throw 'clipboard CRLF' }
    foreach ($changed in @($expected.Replace($lf+$lf,$lf),($expected+$lf),($expected+' '),$expected.Replace('94','49'))) {
      if ([WeChatClipboard]::SameText($changed,$expected)) { throw 'clipboard accepted altered content' }
    }
    function Row($text,$left,$y) { [pscustomobject]@{text=$text;left=$left;y=$y} }
    $view=@{w=1184;scale=2}
    $area=@{x=300;divider=620.5}
    $fileName='新建 Microsoft Word 文档.docx'
    $fileRows=@((Row '新 建 Microsoft Word 文' 807 507.25),(Row 'W' 1080 532),
        (Row '档 .docx' 807 533.25),(Row '664 ． 5K' 808 561.5),(Row '0 微 信 电 脑 版' 807.5 596.25))
    function WxReadRegion { $fileRows }
    if (@(WxFileCards $area $fileName 680448).Count -ne 1) { throw 'wrapped Chinese/Latin DOCX receipt with compact size' }
    if (@(WxFileCards $area '档.docx' 680448).Count -or @(WxFileCards $area $fileName 670000).Count) { throw 'partial title or incorrect size' }
    foreach ($label in @('664.5 KB','６６４．５Ｋ','664.5 KiB')) {
        if (-not (WxFileSizeMatches $label 680448)) { throw 'equivalent file size spelling' }
    }
    if (-not (WxFileSizeMatches '1.5M' 1572864) -or (WxFileSizeMatches '128B' 127)) { throw 'other compact size units' }
    $fileRows=@((Row '新建 Microsoft…档.docx' 807 530),(Row '664.5K' 807 558))
    $candidates=@(WxFileCards $area $fileName 680448)
    if ($candidates.Count -ne 1 -or -not $candidates[0].truncated) { throw 'ellipsized name requires original-file verification' }
    if (@(WxFileCards $area '其他文件.docx' 680448).Count) { throw 'unrelated ellipsized title' }
    $rows=@((Row '功能' 45 1),(Row '文 件 传 输 助 手' 100 2),(Row '联系人' 45 3),
      (Row '文件传输助手' 100 4),(Row 'A B' 100 5),(Row 'AB' 100 6),(Row 'AB' 100 7),
      (Row '聊天记录' 45 8),(Row 'AB' 100 9))
    $panel=@{left=0}
    $original=@([pscustomobject]@{text='联系人';left=36;right=84;y=28},
      [pscustomobject]@{text='0 圄 o';left=95;right=146;y=84})
    $latin=@([pscustomobject]@{text='Studio';left=95;right=146;y=84})
    $result=@(WxContactLabels $original $latin 'Studio')
    if (@(WxResultInPanel $result $panel 'Studio').Count -ne 1) { throw 'Latin name under Chinese Contacts' }
    $latin[0].right-=12
    if (@(WxResultInPanel @(WxContactLabels $original $latin 'Studio') $panel 'Studio').Count) { throw 'partial Latin name' }
    $latin[0].right+=12; $latin[0].text='Studi0'
    if (@(WxResultInPanel @(WxContactLabels $original $latin 'Studio') $panel 'Studio').Count) { throw 'confusable spelling' }
    if (@(WxResultInPanel $rows $panel '文件传输助手').Count -ne 1) { throw 'file transfer section' }
    if (@(WxResultInPanel $rows $panel 'A B').Count -ne 1) { throw 'ordinary named contact' }
    if (@(WxResultInPanel $rows $panel 'AB').Count -ne 2) { throw 'ambiguous contact' }
    $recent=@((Row '最 常 使 用' 36 28),(Row '测 试 甲' 94 84),(Row '群聊' 36 142),(Row '其他' 94 182),(Row '聊天记录' 36 448),(Row '测试甲' 94 488))
    if (@(WxResultInPanel $recent $panel '测试甲').Count -ne 1) { throw 'frequent contact above groups and history' }
    $collision=$recent+@((Row '群聊' 36 530),(Row '测试甲' 94 575))
    $blocked=$false
    try { $null=WxResultInPanel $collision $panel '测试甲' } catch { $blocked=$true }
    if (-not $blocked) { throw 'a frequent result also matches a group name' }
    $clockText=@((Row 'ESPA 微 信 发 送 测 试 1 5 ： 51' 100 5))
    if (-not (WxMessageMatches $clockText 'ESPA 微信发送测试 15:51')) { throw 'timestamp recognition' }
    if (WxMessageMatches $clockText 'ESPA 微信发送测试 15:52') { throw 'different time' }
    $long=('（2026-11-29）数字 0123456789，https://example.com/11-29/10739486.html ' * 8).Trim()
    $actual=$long
    function WxVisualClick {}
    function WxVerifyEditor([string]$text,[switch]$Paste) {
      if ($Paste.IsPresent -ne $expectPaste) { throw 'existing draft must only be read' }
      return [string]::Equals($actual,$text,[StringComparison]::Ordinal)
    }
    $box=@{x=10;y=10;w=100;h=40}
    $expectPaste=$true
    if (-not (WxBodyMatches $box $long -Paste)) { throw 'scrollable URL draft' }
    $actual=$long.Replace('11-29','11--9'); $expectPaste=$false
    if (WxBodyMatches $box $long) { throw 'corrupt URL accepted' }
    $view=@{w=1000;h=800;scale=1}
    function WxCapture($x,$y,$w,$h) {
      $bitmap=[Drawing.Bitmap]::new([int]$w,[int]$h)
      $canvas=[Drawing.Graphics]::FromImage($bitmap)
      try {
        $canvas.Clear([Drawing.Color]::White)
        $canvas.DrawLine([Drawing.Pens]::Gray,0,550-$y,$w-1,550-$y)
        $canvas.DrawLine([Drawing.Pens]::Black,322-$x,568-$y,322-$x,578-$y)
        if ($x -gt 900) {
          $canvas.Clear([Drawing.Color]::FromArgb(236,236,236))
          $canvas.FillRectangle($sendInk,3,3,10,4)
        }
      } finally { $canvas.Dispose() }
      return $bitmap
    }
    $area=WxComposeArea 300
    function WxReadRegion { if ($draftLabel) { Row $draftLabel 322 570 } }
    function WxSendLabel { @{left=940;right=968;y=772} }
    if (WxDraftBlank $area) { throw 'first line of the composer excluded from the draft check' }
    $draftLabel='长 按 鼠 标 语 音 输 入'
    $sendInk=[Drawing.Brushes]::DarkGray
    if (-not (WxDraftBlank $area)) { throw 'voice input placeholder with disabled send' }
    $sendInk=[Drawing.Brushes]::Green
    if (WxDraftBlank $area) { throw 'typed placeholder with active send' }
    $image=[Drawing.Bitmap]::new(400,100)
    $g=[Drawing.Graphics]::FromImage($image)
    try {
      $g.Clear([Drawing.Color]::White)
      if (-not [WxImage]::Blank($image,1)) { throw 'empty draft' }
      $g.DrawLine([Drawing.Pens]::Black,4,5,4,15)
      if ([WxImage]::Blank($image,1)) { throw 'narrow draft' }
      $g.FillRectangle([Drawing.Brushes]::LimeGreen,10,10,70,30)
      $g.FillRectangle([Drawing.Brushes]::LimeGreen,260,50,70,30)
      $out=@([WxImage]::Outgoing($image,1))
      if ($out.Count -ne 1 -or $out[0].Left -ne 260) { throw 'outgoing bubble' }
      $g.FillRectangle([Drawing.Brushes]::LimeGreen,170,0,160,28)
      if (@([WxImage]::Outgoing($image,1) | Where-Object Top -eq 0).Count -ne 1) { throw 'long bubble clipped at top' }
    } finally { $g.Dispose(); $image.Dispose() }
    $sample=[Drawing.Bitmap]::new(120,45); $buffer=[IO.MemoryStream]::new()
    try {
      $sample.Save($buffer,[Drawing.Imaging.ImageFormat]::Jpeg)
      $encoded=[Convert]::ToBase64String($buffer.ToArray())
    } finally { $buffer.Dispose(); $sample.Dispose() }
    $script:clicks=0; $script:submitted=0; $script:copies=0
    function WxCheckTitle {}
    function WxCheckPictureDraft { return $true }
    function WxDraftBlank { return $true }
    function WxPictureBubble { if ($script:clicks) { return @{x=10;y=10} } }
    function WxVisualClick { $script:clicks++ }
    function WxSubmitted { $script:submitted++; $script:sinceClick=[Diagnostics.Stopwatch]::StartNew() }
    function WxCopyBubbleMatches { $script:copies++; return ($script:sinceClick.Elapsed.TotalSeconds -ge 3) }
    $result=Invoke-WxPicture $area 300 'Test' $encoded -Prepared
    if (-not $result.verified -or $script:clicks -ne 1 -or $script:submitted -ne 1 -or $script:copies -lt 2) {
      throw 'slow picture receipt must poll the original submission'
    }
  `;
  const binary = join(process.env.SystemRoot,"System32/WindowsPowerShell/v1.0/powershell.exe");
  execFileSync(binary,["-NoProfile","-NonInteractive","-ExecutionPolicy","RemoteSigned","-EncodedCommand",Buffer.from(script,"utf16le").toString("base64")],
    {windowsHide:true,env:{...process.env,ESPA_VISUAL_TEST_HELPER:helper},timeout:30000});
});
