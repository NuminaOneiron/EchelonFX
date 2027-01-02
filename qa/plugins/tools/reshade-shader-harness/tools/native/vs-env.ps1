# Import the Visual Studio x64 developer environment into the current process.
#
# Used by every Windows native build script so callers do not need to start
# from a Developer Command Prompt. Throws (exit 3 semantics at the call site)
# when no MSVC toolset can be found.

$ErrorActionPreference = "Stop"

function Get-VsWherePath {
    $candidates = @(
        (Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"),
        (Join-Path ${env:ProgramFiles} "Microsoft Visual Studio\Installer\vswhere.exe")
    )
    return ($candidates | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1)
}

function Import-VsDevEnvironment {
    param(
        [ValidateSet("x64", "x86", "arm64")]
        [string]$Architecture = "x64"
    )

    $vswhere = Get-VsWherePath
    $install = $null
    if ($vswhere -and (Test-Path $vswhere)) {
        $install = & $vswhere -latest -products * `
            -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 `
            -property installationPath 2>$null | Select-Object -First 1
    }

    $candidates = @()
    if ($install) {
        $candidates += (Join-Path $install "Common7\Tools\VsDevCmd.bat")
    }
    $candidates += @(
        Get-ChildItem "C:\Program Files\Microsoft Visual Studio\*\*\Common7\Tools\VsDevCmd.bat" -ErrorAction SilentlyContinue |
            Sort-Object FullName -Descending | ForEach-Object { $_.FullName }
    )
    $candidates += @(
        Get-ChildItem "C:\Program Files (x86)\Microsoft Visual Studio\*\*\Common7\Tools\VsDevCmd.bat" -ErrorAction SilentlyContinue |
            Sort-Object FullName -Descending | ForEach-Object { $_.FullName }
    )

    $vsdev = $candidates | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
    if (-not $vsdev) {
        throw "Visual Studio C++ tools not found. Install 'Desktop development with C++' (MSVC + Windows SDK)."
    }

    Write-Host "Using VS environment: $vsdev ($Architecture)"
    $lines = & cmd.exe /d /s /c "`"$vsdev`" -arch=$Architecture -host_arch=x64 >nul && set"
    if ($LASTEXITCODE -ne 0) {
        throw "VsDevCmd.bat failed to initialise the developer environment: $vsdev"
    }
    foreach ($line in $lines) {
        if ($line -match '^([^=]+)=(.*)$') {
            Set-Item -Path ("env:" + $matches[1]) -Value $matches[2]
        }
    }

    foreach ($tool in @("cl.exe", "link.exe")) {
        if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
            throw "$tool is still unavailable after importing VsDevCmd.bat."
        }
    }
    Write-Host "cl.exe: $((Get-Command cl.exe).Source)"
    Write-Host "link.exe: $((Get-Command link.exe).Source)"
    if (-not $env:WindowsSdkDir) {
        throw "WindowsSdkDir is not set after importing VsDevCmd.bat."
    }
    Write-Host "Windows SDK: $($env:WindowsSdkDir) ($($env:WindowsSDKVersion))"
}

function Get-VsToolchainInfo {
    [ordered]@{
        cl = (Get-Command cl.exe -ErrorAction SilentlyContinue).Source
        link = (Get-Command link.exe -ErrorAction SilentlyContinue).Source
        rc = (Get-Command rc.exe -ErrorAction SilentlyContinue).Source
        msbuild = (Get-Command msbuild.exe -ErrorAction SilentlyContinue).Source
        vsInstallDir = $env:VSINSTALLDIR
        vcToolsInstallDir = $env:VCToolsInstallDir
        windowsSdkDir = $env:WindowsSdkDir
        windowsSdkVersion = $env:WindowsSDKVersion
        architecture = $env:VSCMD_ARG_TGT_ARCH
    }
}

# Resolve the Harness root by walking up until the tools/ layout is found.
# Works for scripts under tools/native/ and tools/native/<tool>/ alike.
function Get-HarnessRoot([string]$ScriptRoot) {
    $dir = (Resolve-Path $ScriptRoot).Path
    while ($dir) {
        if ((Test-Path (Join-Path $dir "tools\harness")) -and (Test-Path (Join-Path $dir "tools\bin"))) {
            return $dir
        }
        $parent = Split-Path $dir -Parent
        if (-not $parent -or $parent -eq $dir) { break }
        $dir = $parent
    }
    throw "Could not locate the Harness root from $ScriptRoot (expected a parent containing tools\harness and tools\bin)."
}

# Platform-specific artifact directory (matches the TypeScript resolver).
function Get-PlatformBinDir([string]$HarnessRoot) {
    return (Join-Path $HarnessRoot "tools\bin\win32-x64")
}
