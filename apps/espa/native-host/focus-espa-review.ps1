# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
$ErrorActionPreference = 'Stop'
$request = [Console]::In.ReadToEnd() | ConvertFrom-Json
if ($request.id -notmatch '^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$') { throw 'Invalid review' }
. (Join-Path $PSScriptRoot 'focus-window.ps1')
if ($request.checkOnly) {
    @{ok=[WeChatWindow]::ForegroundReview([string]$request.id)} | ConvertTo-Json -Compress
    exit
}
$focused = (Show-EspaWindow ([WeChatWindow]::ReviewWindow([string]$request.id)))
if (-not $focused) {
    Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
    $root = [Windows.Automation.AutomationElement]::RootElement
    $walker = [Windows.Automation.TreeWalker]::ControlViewWalker
    $marker = '['+[string]$request.id+']'
    $matches = @(
        foreach ($window in $root.FindAll([Windows.Automation.TreeScope]::Children,[Windows.Automation.Condition]::TrueCondition)) {
            $proc = Get-Process -Id $window.Current.ProcessId -ErrorAction SilentlyContinue
            if ($proc.ProcessName -notin 'chrome','msedge','firefox','brave','vivaldi','Codex') { continue }
            $queue = [Collections.Queue]::new()
            $queue.Enqueue($window)
            for ($n=0;$queue.Count -and $n -lt 400;$n++) {
                $node = $queue.Dequeue()
                $type = $node.Current.ControlType
                # Only inspect browser chrome. Page content cannot nominate a tab to activate.
                if ($type -eq [Windows.Automation.ControlType]::Document) { continue }
                if ($type -eq [Windows.Automation.ControlType]::TabItem) {
                    if ($node.Current.Name.StartsWith('ESPA') -and $node.Current.Name.Contains($marker)) { $node }
                    continue
                }
                $child = $walker.GetFirstChild($node)
                while ($child -and $queue.Count -lt 400) {
                    $queue.Enqueue($child)
                    $child = $walker.GetNextSibling($child)
                }
            }
        }
    )
    if ($matches.Count -eq 1) {
        $pattern = $null
        if ($matches[0].TryGetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern,[ref]$pattern)) {
            $pattern.Select()
            for ($i=0;$i -lt 6 -and -not $focused;$i++) {
                Start-Sleep -Milliseconds 80
                $focused = (Show-EspaWindow ([WeChatWindow]::ReviewWindow([string]$request.id)))
            }
        }
    }
}
@{ok=$focused} | ConvertTo-Json -Compress
