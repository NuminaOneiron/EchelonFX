# Build every Windows-native Harness tool into tools/bin/win32-x64/.
#
# Requires Visual Studio (Desktop development with C++) and the Windows SDK.
# No network access and no system-wide installs are performed.
#
# Usage (from anywhere):
#   powershell -ExecutionPolicy Bypass -File qa/plugins/tools/reshade-shader-harness/tools/native/build.ps1
#   powershell -ExecutionPolicy Bypass -File qa/plugins/tools/reshade-shader-harness/tools/native/build.ps1 -Only vkexec

param(
    [ValidateSet("all", "reshade-fxc", "vkexec", "efx_catalog", "efx_texresize", "process-profiler")]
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

$failures = New-Object System.Collections.Generic.List[string]

$buildFxc = ($Only -eq "all" -or $Only -eq "reshade-fxc")
$buildVkexec = ($Only -eq "all" -or $Only -eq "vkexec")
$buildCatalog = ($Only -eq "all" -or $Only -eq "efx_catalog")
$buildTexresize = ($Only -eq "all" -or $Only -eq "efx_texresize")
$buildProcessProfiler = ($Only -eq "all" -or $Only -eq "process-profiler")

if ($buildFxc) {
    Write-Host ""
    Write-Host "--- reshade-fxc ---"
    $script = Join-Path $PSScriptRoot "reshade-fxc\build.ps1"
    & powershell -NoProfile -ExecutionPolicy Bypass -File $script
    if ($LASTEXITCODE -ne 0) {
        $failures.Add("reshade-fxc (exit $LASTEXITCODE)")
    } else {
        $exe = Join-Path $PSScriptRoot "..\bin\reshade-fxc.exe"
        if (-not (Test-Path $exe)) {
            $failures.Add("reshade-fxc (no output at $exe)")
        } else {
            Copy-Item $exe (Join-Path $outDir "reshade-fxc.exe") -Force
            foreach ($sidecar in @("reshade-fxc.build.json", "reshadefx.build.json")) {
                $src = Join-Path $PSScriptRoot "..\bin\$sidecar"
                if (Test-Path $src) {
                    Copy-Item $src (Join-Path $outDir "reshade-fxc.exe.build.json") -Force
                    break
                }
            }
            Write-Host "OK: reshade-fxc -> $outDir\reshade-fxc.exe"
        }
    }
}

if ($buildVkexec) {
    Write-Host ""
    Write-Host "--- vkexec ---"
    $script = Join-Path $PSScriptRoot "vkexec\build.ps1"
    & powershell -NoProfile -ExecutionPolicy Bypass -File $script -OutDir $outDir
    if ($LASTEXITCODE -ne 0) {
        $failures.Add("vkexec (exit $LASTEXITCODE)")
    } else {
        Write-Host "OK: vkexec -> $outDir\vkexec.exe"
    }
}

if ($buildCatalog) {
    Write-Host ""
    Write-Host "--- efx_catalog ---"
    & cmd.exe /d /c (Join-Path $PSScriptRoot "efx_catalog\build.cmd")
    if ($LASTEXITCODE -ne 0) {
        $failures.Add("efx_catalog (exit $LASTEXITCODE)")
    } else {
        $exe = Join-Path $PSScriptRoot "efx_catalog\efx_catalog.exe"
        if (-not (Test-Path $exe)) {
            $failures.Add("efx_catalog (no output at $exe)")
        } else {
            Copy-Item $exe (Join-Path $outDir "efx_catalog.exe") -Force
            foreach ($companion in @("efx_texresize.exe")) {
                $companionPath = Join-Path $root ("..\..\..\..\Shaders\EchelonFX\Tools\" + $companion)
                if (-not (Test-Path $companionPath)) { $failures.Add("efx_catalog companion missing: $companionPath") }
                else { Copy-Item $companionPath (Join-Path $outDir $companion) -Force }
            }
            Write-Host "OK: efx_catalog + efx_texresize -> $outDir"
        }
    }
}

if ($buildTexresize) {
    Write-Host ""
    Write-Host "--- efx_texresize ---"
    & cmd.exe /d /c (Join-Path $PSScriptRoot "efx_texresize\build.cmd")
    if ($LASTEXITCODE -ne 0) {
        $failures.Add("efx_texresize (exit $LASTEXITCODE)")
    } else {
        $exe = Join-Path $PSScriptRoot "efx_texresize\efx_texresize.exe"
        if (-not (Test-Path $exe)) {
            $failures.Add("efx_texresize (no output at $exe)")
        } else {
            Copy-Item $exe (Join-Path $outDir "efx_texresize.exe") -Force
            Write-Host "OK: efx_texresize -> $outDir\efx_texresize.exe"
        }
    }
}

if ($buildProcessProfiler) {
    Write-Host ""
    Write-Host "--- harness-process-profiler ---"
    $source = Join-Path $PSScriptRoot "process-profiler\main.cpp"
    $exe = Join-Path $outDir "harness-process-profiler.exe"
    $obj = Join-Path $outDir "harness-process-profiler.obj"
    & cl.exe /nologo /O2 /EHsc /std:c++20 /MT /DPSAPI_VERSION=1 "/Fo$obj" "/Fe$exe" $source psapi.lib
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path $exe)) {
        $failures.Add("harness-process-profiler (exit $LASTEXITCODE)")
    } else {
        Remove-Item $obj -Force -ErrorAction SilentlyContinue
        Write-Host "OK: harness-process-profiler -> $exe"
    }
}

Write-Host ""
if ($failures.Count -gt 0) {
    Write-Host "=== Native build incomplete: $($failures -join ', ') ==="
    exit 1
}

# Verify everything we just built actually executes. These tools do not all
# implement --version, so each is probed with an argument it does support and
# a marker from its own output.
$probes = @(
    # reshade-fxc without arguments is intentionally a usage-banner probe;
    # its documented usage exit code is not required to be zero.
    @{ tool = "reshade-fxc";   args = "";            marker = "usage:";       expectedExit = $null; only = "reshade-fxc" },
    @{ tool = "vkexec";        args = "self-check";  marker = "devices";      expectedExit = 0;    only = "vkexec" },
    @{ tool = "efx_catalog";   args = "--self-test"; marker = "self-test";    expectedExit = 0;    only = "efx_catalog" },
    @{ tool = "efx_texresize"; args = "";            marker = "efx_texresize"; expectedExit = 0;   only = "efx_texresize" },
    @{ tool = "harness-process-profiler"; args = "--self-test"; marker = "peakRssBytes"; expectedExit = 0; only = "process-profiler" }
) | Where-Object { $Only -eq "all" -or $_.only -eq $Only }
$verified = $true
foreach ($probe in $probes) {
    $exe = Join-Path $outDir "$($probe.tool).exe"
    if (-not (Test-Path $exe)) { Write-Host "MISSING: $exe"; $verified = $false; continue }
    # Invoke the native executable directly. Routing through cmd.exe /c
    # double-quotes a quoted executable path and can swallow stdout for native
    # console tools on Windows, causing a healthy --self-test to look silent.
    # Current smoke tests take either no argument or one token. Use explicit
    # hashtable indexing for the "args" key and pass its value as one argument.
    $probeArgument = $probe["args"]
    if ($probeArgument) {
        $out = (& $exe $probeArgument 2>&1 | Out-String)
    } else {
        $out = (& $exe 2>&1 | Out-String)
    }
    $probeExitCode = $LASTEXITCODE
    $expectedExit = $probe["expectedExit"]
    $expectedMarker = $probe["marker"]
    $exitMismatch = $null -ne $expectedExit -and $probeExitCode -ne $expectedExit
    if ($exitMismatch -or $out -notmatch [regex]::Escape($expectedMarker)) {
        Write-Host "NOT EXECUTABLE: $exe (exit $probeExitCode; expected exit $expectedExit and output marker '$expectedMarker')"
        if ($out) { Write-Host $out }
        $verified = $false
    } else {
        Write-Host "verified: $($probe.tool)"
    }
}

if (-not $verified) { exit 1 }
Write-Host ""
Write-Host "=== Native build complete: $outDir ==="
