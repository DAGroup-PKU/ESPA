# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
param([string]$PipeName, [int]$HostProcess, [string]$StatusPath)
$ErrorActionPreference = 'Stop'
function Set-LoginState([string]$state) {
    if ($StatusPath) { [IO.File]::WriteAllText($StatusPath,$state) }
}
try {
    Set-LoginState 'waiting'
    if (-not (Get-Module -ListAvailable Microsoft.Graph.Authentication)) {
        Write-Host 'Install Microsoft.Graph.Authentication from the PowerShell Gallery to connect Outlook.'
        Write-Host 'Install-Module Microsoft.Graph.Authentication -Scope CurrentUser -Repository PSGallery'
        Set-LoginState 'module_required'
    } else {
        Connect-MgGraph -Scopes 'User.Read','Calendars.ReadWrite','Mail.Read','Mail.Send' -ContextScope CurrentUser -NoWelcome -UseDeviceCode:$IsLinux
        $profile = Invoke-MgGraphRequest -Method GET -Uri 'https://graph.microsoft.com/v1.0/me?$select=id'
        if (-not $profile.id) { throw 'No profile returned' }
        Write-Host 'Outlook connected. You can return to ESPA. Keep this terminal open while using Outlook.'
        if ($PipeName -and $HostProcess) {
            . (Join-Path $PSScriptRoot 'graph.ps1') -Library
            $parent = Get-Process -Id $HostProcess -ErrorAction Stop
            $encoding = [Text.UTF8Encoding]::new($false)
            $options = [IO.Pipes.PipeOptions]::CurrentUserOnly -bor [IO.Pipes.PipeOptions]::Asynchronous
            Set-LoginState 'connected'
            while (-not $parent.HasExited) {
                $pipe = [IO.Pipes.NamedPipeServerStream]::new($PipeName,[IO.Pipes.PipeDirection]::InOut,1,[IO.Pipes.PipeTransmissionMode]::Byte,$options)
                try {
                    $wait = $pipe.WaitForConnectionAsync()
                    while (-not $wait.Wait(1000)) { if ($parent.HasExited) { return } }
                    $reader = [IO.StreamReader]::new($pipe,$encoding,$false,4096,$true)
                    $writer = [IO.StreamWriter]::new($pipe,$encoding,4096,$true)
                    $read = $reader.ReadLineAsync()
                    if ($read.Wait(10000) -and $read.Result -and $read.Result.Length -lt 65536) {
                        $result = Invoke-EspaGraph ($read.Result | ConvertFrom-Json -AsHashtable)
                        $writer.WriteLine([string]$result)
                        $writer.Flush()
                    }
                } catch { } finally { $pipe.Dispose() }
            }
            return
        }
        Set-LoginState 'connected'
    }
} catch { Set-LoginState 'failed'; Write-Host ('Microsoft sign-in did not complete. ' + $_.Exception.Message) }
[void](Read-Host 'Press Enter to close')
