$ErrorActionPreference = 'Stop'
$SparkRoot = Split-Path -Parent $PSScriptRoot
if ([Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString() -ne 'Arm64') {
    throw 'This launcher requires native Windows ARM64.'
}
$SparkHome = if ($env:OPENESPA_SPARK_HOME) { $env:OPENESPA_SPARK_HOME } else { Join-Path $env:LOCALAPPDATA 'OpenESPA/Spark' }
$Uv = Join-Path $SparkHome 'uv/uv.exe'
$env:UV_PYTHON_INSTALL_DIR = Join-Path $SparkHome 'interpreters'
if (-not (Test-Path -LiteralPath $Uv)) {
    $Work = Join-Path $SparkHome ('bootstrap-' + [guid]::NewGuid().ToString('N'))
    New-Item -Type Directory -Path $Work -Force | Out-Null
    try {
        $File = Join-Path $Work 'uv.zip'
        & curl.exe --fail --location --retry 3 --output $File 'https://github.com/astral-sh/uv/releases/download/0.13.6/uv-aarch64-pc-windows-msvc.zip'
        if ($LASTEXITCODE -ne 0 -or (Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash -ne 'c2426c0c8e28b53d8c440e47a18d96ad4db51e159866c0e81435b196d7f0081c') { throw 'uv download failed verification.' }
        Expand-Archive -LiteralPath $File -DestinationPath (Join-Path $Work 'bin')
        $null = New-Item -Type Directory -Force (Split-Path -Parent $Uv)
        Copy-Item -LiteralPath (Join-Path $Work 'bin/uv.exe') -Destination $Uv -Force
    } finally {
        $Target = [IO.Path]::GetFullPath($Work)
        if ([IO.Path]::GetDirectoryName($Target) -eq [IO.Path]::GetFullPath($SparkHome) -and (Split-Path $Target -Leaf) -match '^bootstrap-[a-f0-9]{32}$') { Remove-Item -LiteralPath $Target -Force -Recurse }
    }
}
$Python = Join-Path $env:UV_PYTHON_INSTALL_DIR 'cpython-3.13.11-windows-aarch64-none/python.exe'
if (-not (Test-Path -LiteralPath $Python)) {
    & $Uv --no-config python install cpython-3.13.11-windows-aarch64-none --no-bin --no-registry
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}
& $Python -I -B (Join-Path $SparkRoot 'launch.py') @args
exit $LASTEXITCODE
