# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -Path (Join-Path $PSScriptRoot 'WeChatClipboard.cs') -ReferencedAssemblies System.Windows.Forms,System.Drawing
. (Join-Path $PSScriptRoot 'focus-window.ps1')

function WxClient {
    $clients=@(foreach ($p in Get-Process -Name Weixin,WeChat -ErrorAction SilentlyContinue) {
        if ($p.SessionId -ne [Diagnostics.Process]::GetCurrentProcess().SessionId) { continue }
        $handles=if ($p.MainWindowHandle -ne [IntPtr]::Zero) { $p.MainWindowHandle } else { [WeChatWindow]::HiddenClients($p.Id) }
        foreach ($h in $handles) { [pscustomobject]@{process=$p;handle=$h} }
    })
    if ($clients.Count -gt 1) { throw '检测到多个微信窗口，无法唯一确定目标客户端。' }
    if ($clients.Count -eq 1) { return $clients[0] }
}

function WxPresent($handle) {
    if (-not (Show-EspaWindow $handle)) { throw 'Windows 未能激活微信窗口，本次操作已停止。' }
}

function Open-WeChatWindow {
    $client=WxClient
    if (-not $client) {
        $paths=@("$env:ProgramFiles\Tencent\Weixin\Weixin.exe","${env:ProgramFiles(x86)}\Tencent\WeChat\WeChat.exe")
        $exe=$paths | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
        if (-not $exe) { throw '未找到已安装的微信客户端。' }
        Start-Process -FilePath $exe
        for ($i=0;$i -lt 30 -and -not $client;$i++) {
            Start-Sleep -Milliseconds 250
            $client=WxClient
        }
        if (-not $client) { throw '已请求启动微信，但尚未检测到客户端窗口。' }
    }
    WxPresent $client.handle
    return '微信窗口已显示在前台。'
}

function WxKeys([string]$keys) {
    WxRequireWindow
    [Windows.Forms.SendKeys]::SendWait($keys)
}

function WxVerifyEditor([string]$text,[switch]$Paste) {
    $clip=[WeChatClipboard]::new($mainHandle)
    try {
        if ($Paste) {
            WxRequireWindow
            $clip.Stage($text)
            WxKeys '^v'
        }
        WxKeys '^a'
        try {
            WxKeys '^c'
            return $clip.MatchesCopy($text)
        } finally {
            if ([EspaWindow]::GetForegroundWindow() -eq $mainHandle) { WxKeys '{RIGHT}' }
        }
    } finally { $clip.Dispose() }
}

function WxBy($base,$property,$value) {
    $condition = [Windows.Automation.PropertyCondition]::new($property,$value)
    $base.FindAll([Windows.Automation.TreeScope]::Descendants,$condition)
}
function WxId($base,$id) {
    $items = @(WxBy $base ([Windows.Automation.AutomationElement]::AutomationIdProperty) $id)
    if ($items.Count -eq 1) { $items[0] }
}
function WxClass($base,$class) {
    WxBy $base ([Windows.Automation.AutomationElement]::ClassNameProperty) $class
}
function WxVisible($element) {
    $element -and -not $element.Current.IsOffscreen -and -not $element.Current.BoundingRectangle.IsEmpty
}
function WxRequireWindow {
    $foreground=[EspaWindow]::GetForegroundWindow()
    if ($foreground -ne $mainHandle -and (-not $copyPopup -or $foreground -ne $copyPopup)) {
        throw '微信窗口未处于前台，本次操作已停止。'
    }
}
function WxActivate($element) {
    WxRequireWindow
    if (-not (WxVisible $element) -or -not $element.Current.IsEnabled) { throw '目标控件不可用。' }
    $point = $element.GetClickablePoint()
    $pt = New-Object EspaWindow+Point
    $pt.X = [int]$point.X; $pt.Y = [int]$point.Y
    if ([EspaWindow]::GetAncestor([EspaWindow]::WindowFromPoint($pt),2) -ne $mainHandle) { throw '微信目标控件被其他窗口遮挡。' }
    $hit = [Windows.Automation.AutomationElement]::FromPoint($point)
    while ($hit -and -not $hit.Equals($element)) { $hit = [Windows.Automation.TreeWalker]::RawViewWalker.GetParent($hit) }
    if (-not $hit) { throw '微信当前指向的控件发生了变化。' }
    if (-not [EspaWindow]::SetCursorPos($pt.X,$pt.Y)) { throw '无法定位微信控件。' }
    [EspaWindow]::mouse_event(6,0,0,0,[UIntPtr]::Zero)
}
function WxText($edit) {
    $pattern=$null
    if ($edit.TryGetCurrentPattern([Windows.Automation.ValuePattern]::Pattern,[ref]$pattern)) { return [string]$pattern.Current.Value }
    if ($edit.TryGetCurrentPattern([Windows.Automation.TextPattern]::Pattern,[ref]$pattern)) {
        return ($pattern.DocumentRange.GetText(-1) -replace '(\r\n|[\r\n])\z','')
    }
    throw '无法核对输入框的实际文字。'
}
function WxType($edit,[string]$text,[switch]$Message) {
    if ((WxText $edit) -cne '') { throw '输入框中已有文字，已保留原有内容。' }
    WxActivate $edit
    WxRequireWindow
    if (-not [Windows.Automation.AutomationElement]::FocusedElement.Equals($edit)) { throw '未能核对文字输入焦点。' }
    if ($Message) {
        if (-not (WxVerifyEditor $text -Paste)) { throw '微信输入框回读与确认正文不一致，未发送。' }
    } elseif (-not [EspaWindow]::TypeText($text)) { throw '微信未接受文字输入。' }
    for ($i=0;$i -lt 15;$i++) {
        Start-Sleep -Milliseconds 100
        if ([WeChatClipboard]::SameText((WxText $edit),$text)) { return }
    }
    throw '输入框的正文与请求不一致，已停止。'
}
function WxTitle {
    $id='content_view.top_content_view.title_h_view.left_v_view.left_content_v_view.left_ui_.big_title_line_h_view.current_chat_name_label'
    $title=WxId $main $id
    if ($title -and (WxVisible $title)) { return [string]$title.Current.Name }
    return ''
}
function WxResultSection([string]$header,[string]$contact) {
    $header=$header -replace '\s',''
    if ($contact -in '文件传输助手','檔案傳輸助手','File Transfer') {
        if ($header -in '功能','功能服务','功能服務','Features') { return 'contact' }
    } elseif ($header -in '联系人','聯絡人','通讯录','通訊錄','Contacts','Friends','最常使用','最常用','FrequentlyUsed','MostUsed') {
        return 'contact'
    } elseif ($header -in '群聊','群組','GroupChats','公众号','公眾號','OfficialAccounts') {
        return 'otherChat'
    }
    return ''
}
function WxContactRows($list,[string]$contact) {
    $section=''
    $rows=WxBy $list ([Windows.Automation.AutomationElement]::ControlTypeProperty) ([Windows.Automation.ControlType]::ListItem)
    foreach ($row in $rows) {
        $v=$row.Current
        if ($v.ClassName -eq 'mmui::XTableCell') {
            $section=WxResultSection $v.Name $contact
        } elseif ($v.Name -ceq $contact) {
            if ($section -eq 'otherChat') { throw '另有同名群聊或公众号，请使用唯一联系人备注。' }
            if ($section -eq 'contact') { $row }
        }
    }
}
function WxSelectContact([string]$contact) {
    $searches = @(WxClass $main 'mmui::XValidatorTextEdit' | Where-Object {
        $_.Current.Name -in '搜索','搜尋','Search' -and (WxVisible $_)
    })
    if ($searches.Count -ne 1) { throw '未找到唯一的微信联系人搜索框。' }
    $search=$searches[0]
    if ((WxText $search) -cne $contact) { WxType $search $contact }
    $matches=@()
    for ($i=0;$i -lt 20;$i++) {
        Start-Sleep -Milliseconds 150
        $list=WxId $main 'search_list'
        if (-not $list) { continue }
        $matches=@(WxContactRows $list $contact)
        if ($matches.Count -gt 0) { break }
    }
    if ($matches.Count -ne 1) { throw '未找到唯一的精确匹配，请核对联系人名称或唯一备注。' }
    WxActivate $matches[0]
    for ($i=0;$i -lt 20;$i++) {
        Start-Sleep -Milliseconds 150
        if ((WxTitle) -ceq $contact -and (WxVisible (WxId $main 'chat_input_field'))) { return }
    }
    throw '所选结果的聊天标题未能核实。'
}
function WxMessages {
    $lists=@(WxBy $main ([Windows.Automation.AutomationElement]::ControlTypeProperty) ([Windows.Automation.ControlType]::List) | Where-Object {
        $_.Current.Name -in '消息','訊息','Messages' -and (WxVisible $_)
    })
    if ($lists.Count -ne 1) { throw '无法识别目标聊天的消息列表。' }
    return $lists[0]
}
function WxMatchingRows($list,[string]$text) {
    if ($text -match '[\r\n]') {
        WxBy $list ([Windows.Automation.AutomationElement]::ControlTypeProperty) ([Windows.Automation.ControlType]::ListItem) | Where-Object {
            [WeChatClipboard]::SameText($_.Current.Name,$text)
        }
        return
    }
    WxBy $list ([Windows.Automation.AutomationElement]::NameProperty) $text | Where-Object {
        $_.Current.ControlType -eq [Windows.Automation.ControlType]::ListItem
    }
}
function WxHasSendError($row) {
    foreach ($item in $row.FindAll([Windows.Automation.TreeScope]::Descendants,[Windows.Automation.Condition]::TrueCondition)) {
        if ($item.Current.Name -in '重发','重新发送','发送失败','傳送失敗','Resend','Failed to send','Not sent' -or
            $item.Current.AutomationId -match 'send_fail|resend') { return $true }
    }
    return $false
}
function WxSubmitted([int]$index) {
    [Console]::Error.WriteLine("ESPA_WECHAT_SUBMITTED $index")
    [Console]::Error.Flush()
}
function WxWaitReceipt([scriptblock]$probe) {
    $clock=[Diagnostics.Stopwatch]::StartNew()
    do {
        Start-Sleep -Milliseconds 400
        if (& $probe) { return $true }
    } while ($clock.Elapsed.TotalSeconds -lt 45)
    return $false
}
function Invoke-WeChatContactAction($request) {
    $contact=[string]$request.args.contact
    $text=[string]$request.args.text
    $client=WxClient
    if (-not $client) { throw '请先打开并登录一个微信客户端。' }
    $mainHandle=$client.handle
    $lock=[Threading.Mutex]::new($false,'Local\LUMI-ESPA-WeChat-'+$client.process.Id)
    $held=$false
    $submitted=$false
    try {
        try { $held=$lock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $held=$true }
        if (-not $held) { throw '微信正在处理另一项桌面操作。' }
        $revision=('{0}:{1}:{2}:{3}' -f $client.process.Id,$client.process.StartTime.Ticks,$mainHandle.ToInt64(),$contact)
        if ($request.preview) {
            return @{ok=$true;revision=$revision;message='确认后切换到电脑微信，按清单逐项发送并核对。'}
        }
        if ($request.name -ne 'wechat_find_contact' -and $request.reviewed -cne $revision) { throw '微信客户端或收件人已变化，请重新确认。' }
        $previous=[EspaWindow]::GetForegroundWindow()
        $wasHidden=-not [WeChatWindow]::IsWindowVisible($mainHandle)
        $wasMinimized=[WeChatWindow]::IsIconic($mainHandle)
        WxPresent $mainHandle
        WxRequireWindow
        $main=[Windows.Automation.AutomationElement]::FromHandle($mainHandle)
        if ($main.Current.ClassName -eq 'mmui::LoginWindow') { throw '请在微信窗口登录后重试。' }
        $visual=$main.Current.ClassName -match '^Qt\d+QWindowIcon$'
        if (-not $visual -and $main.Current.ClassName -ne 'mmui::MainWindow') { throw '无法识别微信聊天主窗口。' }
        if ($visual -or $request.image -or $request.files) {
            . (Join-Path $PSScriptRoot 'wechat-visual.ps1')
            if ($request.name -eq 'wechat_find_contact') { return Invoke-WxVisual $request $revision }
            return Invoke-WxDelivery $request $revision
        }
        WxSelectContact $contact
        if ($request.name -eq 'wechat_find_contact') {
            return @{ok=$true;message=('已核对微信聊天「'+$contact+'」。');revision=$revision}
        }
        if ((WxTitle) -cne $contact) { throw '微信聊天对象已变化，请重新核对。' }
        $list=WxMessages
        $prior=@(WxMatchingRows $list $text | ForEach-Object { $_.GetRuntimeId() -join ':' })
        $edit=WxId $main 'chat_input_field'
        if (-not (WxVisible $edit)) { throw '未找到目标聊天输入框。' }
        WxType $edit $text -Message
        $buttons=@(WxBy $main ([Windows.Automation.AutomationElement]::ControlTypeProperty) ([Windows.Automation.ControlType]::Button) | Where-Object {
            $_.Current.Name -in '发送(S)','发送','傳送','Send','Send(S)' -and (WxVisible $_)
        })
        if ($buttons.Count -ne 1 -or (WxTitle) -cne $contact -or -not [WeChatClipboard]::SameText((WxText $edit),$text)) {
            throw '发送按钮、聊天标题或草稿未能核实，文字保留在输入框中。'
        }
        $submitted=$true
        WxActivate $buttons[0]
        WxSubmitted 0
        if (WxWaitReceipt {
            if ((WxTitle) -cne $contact) { throw '聊天标题已变化。' }
            $new=@(WxMatchingRows (WxMessages) $text | Where-Object { $prior -notcontains ($_.GetRuntimeId() -join ':') })
            return ($new.Count -eq 1 -and -not (WxHasSendError $new[0]) -and (WxText $edit) -ceq '')
        }) {
            return @{ok=$true;verified=$true;message=('已在微信「'+$contact+'」聊天中核对新增消息：'+$text)}
        }
        throw '未取得聊天回显。'
    } catch {
        if ($submitted) { return @{ok=$false;message='发送结果待核实，请先查看对应微信聊天，避免重复发送。'} }
        return @{ok=$false;submitted=$false;message=$_.Exception.Message}
    } finally {
        if ($held) {
            try { if ($previous) { [WeChatWindow]::ReturnTo($mainHandle,$previous,$wasHidden,$wasMinimized) } }
            finally { $lock.ReleaseMutex() }
        }
        $lock.Dispose()
    }
}
