# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
param([switch]$Library)
$ErrorActionPreference = 'Stop'
[Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
function Invoke-EspaGraph($request) {
try {
    Import-Module Microsoft.Graph.Authentication -ErrorAction Stop
    $context = Get-MgContext
    if (-not $context.Account) { throw 'sign_in_required' }
    if ($request.account -and $request.account -ne $context.Account) { throw 'account_changed' }
    $uploaded = 0
    $downloaded = 0
    if ($request.path) {
        $resource = ($request.path -split '\?',2)[0]
        $allowed = switch ($request.method) {
            'GET' { $resource -match '^/me(?:/calendarView|/calendar/events/[\w%+=-]+|/mailFolders/inbox/messages(?:/[\w%+=-]+)?)?$' }
            'POST' { $resource -in '/me/calendar/events','/me/sendMail' }
            { $_ -in 'PATCH','DELETE' } { $resource -match '^/me/calendar/events/[\w%+=-]+$' }
            default { $false }
        }
        if (-not $allowed -or $request.path.Contains('..')) { throw 'invalid_path' }
        $params = @{ Method=$request.method; Uri=('https://graph.microsoft.com/v1.0' + $request.path); OutputType='HttpResponseMessage' }
        $params.Headers = @{ Prefer='outlook.body-content-type="text"' }
        if ($null -ne $request.body) { $params.Body = $request.body | ConvertTo-Json -Compress -Depth 12; $params.ContentType = 'application/json' }
        $response = Invoke-MgGraphRequest @params
        try {
            $raw = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            $uploaded = [Text.Encoding]::UTF8.GetByteCount([string]$params.Body)
            $downloaded = [Text.Encoding]::UTF8.GetByteCount([string]$raw)
            $data = if ($raw) { $raw | ConvertFrom-Json -AsHashtable -Depth 32 }
        } finally { $response.Dispose() }
    }
    @{ ok=$true; account=$context.Account; data=$data; uploaded=$uploaded; downloaded=$downloaded } | ConvertTo-Json -Compress -Depth 32
} catch {
    $reason = switch ($_.Exception.Message) {
        'account_changed' { 'account_changed' }
        'sign_in_required' { 'sign_in_required' }
        default { if ($_.Exception.Message -match '401|403|authentication|consent') {'sign_in_required'} else {'provider_error'} }
    }
    @{ ok=$false; reason=$reason } | ConvertTo-Json -Compress
}
}
if (-not $Library) {
    Invoke-EspaGraph ([Console]::In.ReadToEnd() | ConvertFrom-Json -AsHashtable)
}
