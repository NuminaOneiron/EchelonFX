# Build every Windows-native Harness tool into tools/bin/win32-x64/.
#
# Requires Visual Studio (Desktop development with C++) and the Windows SDK.
# No network access and no system-wide installs are performed.
#
# Usage (from anywhere):
#   powershell -ExecutionPolicy Bypass -File qa/plugins/tools/reshade-shader-harness/tools/native/build.ps1
#   powershell -ExecutionPolicy Bypass -File qa/plugins/tools/reshade-shader-harness/tools/native/build.ps1 -Only vkexec

param(
    [ValidateSet("all", "reshade-fxc", "vkexec", "efx_catalog", "efx_texresize")]
    [string]$Only = "all"
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "vs-env.ps1")
$root = Get-HarnessRoot $PSScriptRoot
$outDir = Get-PlatformBinDir $root
New-Item -ItemType Directory -Force -Path $outDir | Out-Null

Write-Host "=== Harness native build (win32-x64) ==="
Write-Host "Harness root: $root"
Write-Host "Output:       $outDir"
Import-VsDevEnvironment
Write-Host 'DEBUG-after-import'

$failures = @()

function Step([string]$Name, [scriptblock]$Body) {
    Write-Host ""
    Write-Host "--- $Name ---"
    try {
        & $Body
        Write-Host "OK: $Name"
    } catch {
        Write-Host "FAILED: $Name â€” $($_.Exception.Message)"
        $script:failures += $Name
    }
}

if ($Only -eq "all" -or $Only -eq "reshade-fxc") {
    Step "reshade-fxc" {
        $script = Join-Path $PSScriptRoot "reshade-fxc\build.ps1"
        & powershell -NoProfile -ExecutionPolicy Bypass -File $script
        if ($LASTEXITCODE -ne 0) { throw "reshade-fxc build exited $LASTEXITCODE" }
        $exe = Join-Path $PSScriptRoot "..\bin\reshade-fxc.exe"
        if (-not (Test-Path $exe)) { throw "reshade-fxc.exe was not produced at $exe" }
        Copy-Item $exe (Join-Path $outDir "reshade-fxc.exe") -Force
        foreach ($sidecar in @("reshade-fxc.build.json", "reshadefx.build.json")) {
            $src = Join-Path $PSScriptRoot "..\bin\$sidecar"
            if (Test-Path $src) { Copy-Item $src (Join-Path $outDir "reshade-fxc.exe.build.json") -Force }
        }
    }
}

Write-Host 'DEBUG-before-vkexec'
if ($Only -eq "all" -or $Only -eq "vkexec") {
    Step "vkexec" {
        $script = Join-Path $PSScriptRoot "vkexec\build.ps1"
        & powershell -NoProfile -ExecutionPolicy Bypass -File $script -OutDir $outDir
        if ($LASTEXITCODE -ne 0) { throw "vkexec build exited $LASTEXITCODE" }
    }
}

if ($Only -eq "all" -or $Only -eq "efx_catalog") {
    Step "efx_catalog" {
        & cmd.exe /d /c (Join-Path $PSScriptRoot "efx_catalog\build.cmd")
        if ($LASTEXITCODE -ne 0) { throw "efx_catalog build exited $LASTEXITCODE" }
        $exe = Join-Path $PSScriptRoot "efx_catalog\efx_catalog.exe"
        if (-not (Test-Path $exe)) { throw "efx_catalog.exe was not produced" }
        Copy-Item $exe (Join-Path $outDir "efx_catalog.exe") -Force
    }
}

if ($Only -eq "all" -or $Only -eq "efx_texresize") {
    Step "efx_texresize" {
        & cmd.exe /d /c (Join-Path $PSScriptRoot "efx_texresize\build.cmd")
        if ($LASTEXITCODE -ne 0) { throw "efx_texresize build exited $LASTEXITCODE" }
        $exe = Join-Path $PSScriptRoot "efx_texresize\efx_texresize.exe"
        if (-not (Test-Path $exe)) { throw "efx_texresize.exe was not produced" }
        Copy-Item $exe (Join-Path $outDir "efx_texresize.exe") -Force
    }
}

Write-Host ""
if ($failures.Count -gt 0) {
    Write-Host "=== Native build incomplete: $($failures -join ', ') ==="
    exit 1
}

# Verify everything we just built actually executes.
$verified = $true
foreach ($tool in @("reshade-fxc", "vkexec", "efx_catalog", "efx_texresize")) {
    $exe = Join-Path $outDir "$tool.exe"
    if (-not (Test-Path $exe)) { Write-Host "MISSING: $exe"; $verified = $false; continue }
    $probeArgs = if ($tool -eq "vkexec") { @("self-check") } else { @("--version") }
    $out = & $exe @probeArgs 2>&1
    if ($LASTEXITCODE -ne 0) { Write-Host "NOT EXECUTABLE: $exe"; $verified = $false }
    else { Write-Host "verified: $tool â€” $((($out | Select-Object -First 1) -as [string]).Trim())" }
}

if (-not $verified) { exit 1 }
Write-Host ""
Write-Host "=== Native build complete: $outDir ==="

