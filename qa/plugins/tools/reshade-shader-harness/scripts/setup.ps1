# One-command environment setup for the ReShade shader test harness
# (Windows; Linux / macOS uses scripts/setup.sh). PowerShell 5.1+ compatible.
#
# Steps:
#   1. Detect a JS runtime: Bun, or Node.js >= 22.6 (required by the harness CLI).
#   2. Build the native ReShade FX compiler (tools/native/reshade-fxc/build.ps1,
#      requires a Visual Studio C++ toolset / Developer PowerShell) ->
#      tools\bin\reshade-fxc.exe + reshadefx.build.json.
#   3. Show the harness environment report (`harness doctor`).
#   4. Run the harness self-test suite (`harness selftest`, must pass).
#
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\setup.ps1
#   optional switch: -SkipBuild  skip the C++ build when the compiler binary
#                    already exists (used by ci\run-local.ps1)
#
# Exit codes (harness convention): 0 = ready, 1 = selftest failures,
# 2 = usage error, 3 = environment missing, 4 = internal error.
#
# Works when invoked from any directory: all paths are resolved relative to
# this script's location.

param(
    [switch]$SkipBuild
)

$ErrorActionPreference = "Stop"

$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$Root = [string](Resolve-Path (Join-Path $Here ".."))
$FxcBin = Join-Path $Root "tools\bin\reshade-fxc.exe"
$HarnessCmd = Join-Path $Root "tools\harness\bin\harness.cmd"

function Get-RuntimeVersion([string]$Exe, [string[]]$VersionArgs) {
    try {
        $v = & $Exe @VersionArgs 2>$null
        if ($LASTEXITCODE -eq 0) { return [string]$v }
    } catch { }
    return "?"
}

Write-Host "== ReShade shader harness setup =="

# --- 1. JS runtime: Bun, or Node.js >= 22.6 --------------------------------------
$BunCmd = Get-Command bun -ErrorAction SilentlyContinue
$NodeCmd = Get-Command node -ErrorAction SilentlyContinue
$RuntimeDesc = $null

if ($BunCmd) {
    $RuntimeDesc = "bun $(Get-RuntimeVersion 'bun' ('--version')) [$($BunCmd.Source)]"
} elseif ($NodeCmd) {
    $NodeMajor = 0
    $NodeMinor = 0
    try {
        $NodeVersion = (& node -p 'process.versions.node' 2>$null | Select-Object -First 1)
        $NodeParts = ([string]$NodeVersion).Split('.')
        if ($NodeParts.Count -ge 2) {
            [void][int]::TryParse($NodeParts[0], [ref]$NodeMajor)
            [void][int]::TryParse($NodeParts[1], [ref]$NodeMinor)
        }
    } catch {
        $NodeMajor = 0
        $NodeMinor = 0
    }
    if (($NodeMajor -gt 22) -or (($NodeMajor -eq 22) -and ($NodeMinor -ge 6))) {
        $RuntimeDesc = "node $(Get-RuntimeVersion 'node' ('--version')) [$($NodeCmd.Source)]"
        Write-Host "note: bun is the recommended runtime; falling back to node"
        Write-Host "      (if the harness errors under node, install bun: https://bun.sh)"
    }
}

if (-not $RuntimeDesc) {
    Write-Host "error: no usable JavaScript runtime found."
    Write-Host "  The harness CLI requires Bun, or Node.js >= 22.6 (with type stripping)."
    Write-Host "  Install one of:"
    Write-Host "    - Bun:      https://bun.sh  (powershell -c `"irm bun.sh/install.ps1 | iex`")"
    Write-Host "    - Node 22.6+: https://nodejs.org"
    exit 3
}
Write-Host "runtime:   $RuntimeDesc"

# --- 2. Native ReShade FX compiler ------------------------------------------
$BuildScript = Join-Path $Root "tools\native\reshade-fxc\build.ps1"
if ($SkipBuild -and (Test-Path $FxcBin)) {
    Write-Host "native:    $FxcBin already built, skipping build (-SkipBuild)"
} else {
    if (-not (Test-Path $BuildScript)) {
        Write-Host "error: build script not found: $BuildScript"
        exit 3
    }
    Write-Host "native:    building reshadefx ($BuildScript) ..."
    $BuildThrew = $false
    try {
        & $BuildScript
    } catch {
        # build.ps1 uses Write-Error for missing cl.exe; with EAP=Stop that
        # surfaces as a terminating error rather than an exit code.
        $BuildThrew = $true
        Write-Host "error: native compiler build failed: $($_.Exception.Message)"
    }
    if ($BuildThrew) {
        Write-Host "  build.ps1 requires cl.exe on PATH: run this script from a Visual"
        Write-Host "  Studio Developer PowerShell, or load vcvars64.bat first."
        exit 3
    }
    if ($LASTEXITCODE -ne 0) {
        Write-Host "error: native compiler build failed (exit $LASTEXITCODE)."
        exit 3
    }
}
if (-not (Test-Path $FxcBin)) {
    Write-Host "error: expected $FxcBin to exist after the build, but it does not."
    exit 3
}

# --- 3. Environment report --------------------------------------------------
Write-Host ""
Write-Host "== harness doctor =="
& $HarnessCmd doctor --no-color
if ($LASTEXITCODE -ne 0) {
    Write-Host "error: harness doctor reported a problem (exit $LASTEXITCODE) - see above."
    exit 3
}

# --- 4. Self-test (must pass) ------------------------------------------------
Write-Host ""
Write-Host "== harness selftest =="
& $HarnessCmd selftest --no-color
if ($LASTEXITCODE -ne 0) {
    Write-Host "error: harness selftest FAILED (exit $LASTEXITCODE) - the harness itself"
    Write-Host "  is not healthy on this machine; fix the failures above before running CI."
    exit $LASTEXITCODE
}

# --- 5. Summary --------------------------------------------------------------
Write-Host ""
Write-Host "=============================================="
Write-Host " Environment ready - harness CI can run"
Write-Host "=============================================="
Write-Host " harness root:  $Root"
Write-Host " runtime:       $RuntimeDesc"
Write-Host " native fxc:    $FxcBin"
if (Test-Path (Join-Path $Root "..\..\..\Shaders")) {
    Write-Host " shader tree:   $(Join-Path $Root '..\..\..\Shaders') (real groups discoverable)"
} else {
    Write-Host " shader tree:   $(Join-Path $Root '..\..\..\Shaders') (not found - only fixture selftests will run)"
}
Write-Host " next steps:"
Write-Host "   ci\run-local.ps1            full validation sweep (all groups)"
Write-Host "   ci\run-local.ps1 -Quick     quick check (SweetFX, iMMERSE, qUINT)"
exit 0
