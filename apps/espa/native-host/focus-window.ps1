# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
Add-Type -Path (Join-Path $PSScriptRoot 'WeChatWindow.cs')
function Show-EspaWindow([IntPtr]$handle) {
    if ($handle -eq [IntPtr]::Zero) { return $false }
    if ([WeChatWindow]::Present($handle)) { return $true }
    try {
        Add-Type -AssemblyName UIAutomationClient
        $element = [Windows.Automation.AutomationElement]::FromHandle($handle)
        $proc = Get-Process -Id $element.Current.ProcessId -ErrorAction Stop
        if ($proc.MainWindowHandle -eq $handle) {
            $shell = New-Object -ComObject WScript.Shell
            try { $null = $shell.AppActivate([int]$proc.Id) }
            finally { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($shell) }
            if ([WeChatWindow]::Present($handle)) { return $true }
        }
        $element.SetFocus()
    } catch { }
    return [WeChatWindow]::Present($handle)
}
