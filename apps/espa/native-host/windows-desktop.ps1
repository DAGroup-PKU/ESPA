# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
$ErrorActionPreference = 'Stop'
[Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$r = [Console]::In.ReadToEnd() | ConvertFrom-Json
$a = $r.args
function Result($message) { @{ok=$true;message=[string]$message} | ConvertTo-Json -Compress }
try {
    if ($r.name -eq 'notify') {
        Add-Type -AssemblyName System.Windows.Forms
        Add-Type -WarningAction SilentlyContinue -ReferencedAssemblies System.Windows.Forms -TypeDefinition 'public class EspaReminder : System.Windows.Forms.Form { protected override bool ShowWithoutActivation { get { return true; } } }'
        $popup = New-Object EspaReminder
        $popup.Text = 'ESPA Calendar'
        $popup.TopMost = $true
        $popup.ShowInTaskbar = $false
        $popup.FormBorderStyle = 'FixedToolWindow'
        $popup.StartPosition = 'Manual'
        $popup.Size = [Drawing.Size]::new(380,120)
        $area = [Windows.Forms.Screen]::PrimaryScreen.WorkingArea
        $popup.Location = [Drawing.Point]::new($area.Right-$popup.Width-12,$area.Bottom-$popup.Height-12)
        $label = New-Object Windows.Forms.Label
        $label.Dock = 'Fill'
        $label.Padding = New-Object Windows.Forms.Padding(12)
        $label.Text = ([string]$a.title + [Environment]::NewLine + [string]$a.start)
        $popup.Controls.Add($label)
        $timer = New-Object Windows.Forms.Timer
        $timer.Interval = 8000
        $timer.Add_Tick({ $popup.Close() })
        $timer.Start()
        [Windows.Forms.Application]::Run($popup)
        $timer.Dispose()
        $popup.Dispose()
        Result 'Reminder displayed'
        exit
    }
    if ($r.name -eq 'windows_terminal') {
        $value = switch ($a.command) {
            'date' { Get-Date -Format o }
            'hostname' { [Environment]::MachineName }
            'os' { [Environment]::OSVersion.VersionString }
            'working_directory' { (Get-Location).Path }
            'disk' { Get-PSDrive -PSProvider FileSystem | Select-Object Name,Used,Free | Format-Table | Out-String }
            default { throw 'Unknown command' }
        }
        Result $value
        exit
    }
    if ($r.name -eq 'windows_open_app') {
        if ($a.app -eq 'wechat') {
            . (Join-Path $PSScriptRoot 'windows-wechat.ps1')
            Result (Open-WeChatWindow)
            exit
        }
        $paths = switch ($a.app) {
            'zoom' { "$env:APPDATA\Zoom\bin\Zoom.exe"; "$env:ProgramFiles\Zoom\bin\Zoom.exe" }
            'notepad' { "$env:SystemRoot\System32\notepad.exe" }
            'terminal' { "$env:LOCALAPPDATA\Microsoft\WindowsApps\wt.exe" }
            default { throw 'Unknown application' }
        }
        $exe = $paths | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
        if (-not $exe) { throw 'Application is not installed in a supported location' }
        Start-Process -FilePath $exe
        Result ('Launch requested: ' + $a.app)
        exit
    }
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class EspaWindow {
 public struct Point { public int X,Y; }
 public struct Rect { public int Left,Top,Right,Bottom; }
 [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
 [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr h, out Rect r);
 [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr h, ref Point p);
 [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
 [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
 [DllImport("user32.dll")] public static extern IntPtr WindowFromPoint(Point p);
 [DllImport("user32.dll")] public static extern IntPtr GetAncestor(IntPtr h,uint flag);
 [DllImport("user32.dll")] public static extern bool SetCursorPos(int x,int y);
 [DllImport("user32.dll")] public static extern void mouse_event(uint flags,uint x,uint y,uint data,UIntPtr extra);
 [StructLayout(LayoutKind.Sequential)] public struct Keyboard { public ushort key,scan; public uint flags,time; public UIntPtr extra; }
 [StructLayout(LayoutKind.Sequential)] public struct Mouse { public int x,y; public uint data,flags,time; public UIntPtr extra; }
 [StructLayout(LayoutKind.Explicit)] public struct Data { [FieldOffset(0)] public Keyboard keyboard; [FieldOffset(0)] public Mouse mouse; }
 [StructLayout(LayoutKind.Sequential)] public struct Input { public uint type; public Data data; }
 [DllImport("user32.dll",SetLastError=true)] static extern uint SendInput(uint count,Input[] events,int size);
 public static bool TypeText(string text) {
   Input[] events=new Input[text.Length*2];
   for(int i=0;i<text.Length;i++) {
     Input press=new Input(); press.type=1; press.data.keyboard.scan=text[i]; press.data.keyboard.flags=4;
     events[2*i]=press; press.data.keyboard.flags=6; events[2*i+1]=press;
   }
   return SendInput((uint)events.Length,events,Marshal.SizeOf(typeof(Input)))==events.Length;
 }
}
'@
    [void][EspaWindow]::SetProcessDPIAware()
    if ($r.name -in 'wechat_find_contact','wechat_send_message') {
        . (Join-Path $PSScriptRoot 'windows-wechat.ps1')
        Invoke-WeChatContactAction $r | ConvertTo-Json -Compress
        exit
    }
    $windows = @(Get-Process -Name Weixin,WeChat,Zoom,notepad -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 })
    $rows = @(foreach ($p in $windows) {
        $rect = New-Object EspaWindow+Rect
        if ([EspaWindow]::GetClientRect($p.MainWindowHandle,[ref]$rect)) {
            [pscustomobject]@{window_id=('{0}:{1}' -f $p.Id,$p.MainWindowHandle.ToInt64());app=$p.ProcessName;title=$p.MainWindowTitle;width=$rect.Right;height=$rect.Bottom}
        }
    })
    if ($r.name -eq 'windows_apps') {
        Result (ConvertTo-Json -InputObject $rows -Depth 3 -Compress)
        exit
    }
    $w = $rows | Where-Object window_id -eq $a.window_id | Select-Object -First 1
    if (-not $w) { throw 'Window no longer available' }
    $expected = ConvertTo-Json -InputObject $w -Compress
    if ($r.preview) { @{ok=$true;message=$expected;revision=$expected} | ConvertTo-Json -Compress; exit }
    if ($r.reviewed -cne $expected) { throw 'Window changed since review' }
    $h = [IntPtr]::new([long]($w.window_id.Split(':')[1]))
    [void][EspaWindow]::SetForegroundWindow($h)
    Start-Sleep -Milliseconds 120
    if ([EspaWindow]::GetForegroundWindow() -ne $h) { throw 'Bring the approved target window to the foreground first' }
    switch ($r.name) {
        'windows_click' {
            if ($a.x -lt 0 -or $a.y -lt 0 -or $a.x -ge $w.width -or $a.y -ge $w.height) { throw 'Click outside window' }
            $pt = New-Object EspaWindow+Point
            $pt.X = $a.x; $pt.Y = $a.y
            if (-not [EspaWindow]::ClientToScreen($h,[ref]$pt) -or [EspaWindow]::GetAncestor([EspaWindow]::WindowFromPoint($pt),2) -ne $h) { throw 'Target is covered' }
            [void][EspaWindow]::SetCursorPos($pt.X,$pt.Y)
            [EspaWindow]::mouse_event(6,0,0,0,[UIntPtr]::Zero)
        }
        'windows_key' {
            if ($a.key -notin 'Tab','Enter','Escape','Backspace','Up','Down','Left','Right') { throw 'Invalid key' }
            [Windows.Forms.SendKeys]::SendWait('{' + $a.key.ToUpperInvariant() + '}')
        }
        'windows_type' {
            Add-Type -AssemblyName UIAutomationClient
            $focus = [Windows.Automation.AutomationElement]::FocusedElement
            if (-not $focus -or $focus.Current.IsPassword -or $focus.Current.ProcessId -ne [int]($w.window_id.Split(':')[0])) { throw 'Select an editable target in the approved window' }
            $editable = @([Windows.Automation.ControlType]::Edit,[Windows.Automation.ControlType]::Document)
            if ($editable -notcontains $focus.Current.ControlType) { throw 'Focus an editable text field inside the approved window before typing' }
            if ([EspaWindow]::GetForegroundWindow() -ne $h -or -not [EspaWindow]::TypeText([string]$a.text)) { throw 'Windows did not accept the text input' }
        }
        default { throw 'Unknown action' }
    }
    Result ('Completed ' + $r.name + ' in ' + $w.app)
} catch {
    @{ok=$false;message=$_.Exception.Message} | ConvertTo-Json -Compress
}
