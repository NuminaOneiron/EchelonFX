# Build vkexec.exe for Windows against the system Vulkan loader.
#
# The machine does not need the Vulkan SDK: the loader ships with the GPU
# driver (C:\Windows\System32\vulkan-1.dll). We generate an import library
# from that DLL's exports when no vulkan-1.lib is available.

param(
    [string]$OutDir = ""
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "..\vs-env.ps1")
$root = Get-HarnessRoot $PSScriptRoot
if (-not $OutDir) { $OutDir = Get-PlatformBinDir $root }

Import-VsDevEnvironment
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $PSScriptRoot "obj") | Out-Null
$obj = Join-Path $PSScriptRoot "obj"

$systemRoot = $env:SystemRoot
if (-not $systemRoot) { $systemRoot = "C:\Windows" }
$loader = Join-Path $systemRoot "System32\vulkan-1.dll"
if (-not (Test-Path $loader)) {
    throw "System Vulkan loader not found: $loader. Install/repair the GPU driver, or set HARNESS_VULKAN_ICD for a software ICD."
}
Write-Host "Vulkan loader: $loader"

# Prefer a Vulkan SDK import library if one is installed; otherwise generate
# one from the loader's export table (enough for vkGetInstanceProcAddr and
# the loader's exported entry points).
$vulkanLib = $null
$sdk = $env:VULKAN_SDK
if ($sdk) {
    $candidate = Join-Path $sdk "Lib\vulkan-1.lib"
    if (Test-Path $candidate) { $vulkanLib = $candidate }
}
if (-not $vulkanLib) {
    $candidate = Join-Path $obj "vulkan-1.lib"
    if (-not (Test-Path $candidate)) {
        $dumpbin = (Get-Command dumpbin.exe -ErrorAction SilentlyContinue).Source
        if (-not $dumpbin) { throw "dumpbin.exe not found in the MSVC environment." }
        $exportsFile = Join-Path $obj "vulkan-1.def"
        $exports = & $dumpbin /nologo /exports $loader
        $names = $exports | ForEach-Object {
            if ($_ -match '^\s+\d+\s+[0-9A-Fa-f]+\s+[0-9A-Fa-f]+\s+(\S+)') { $matches[1] }
        } | Where-Object { $_ -match '^vk' }
        if (-not $names -or $names.Count -eq 0) {
            throw "Could not read Vulkan exports from $loader."
        }
        "LIBRARY vulkan-1.dll" | Set-Content -Encoding ASCII $exportsFile
        "EXPORTS" | Add-Content -Encoding ASCII $exportsFile
        $names | ForEach-Object { "  $_" } | Add-Content -Encoding ASCII $exportsFile
        & lib.exe /nologo /def:$exportsFile /machine:x64 /out:$candidate
        if ($LASTEXITCODE -ne 0) { throw "lib.exe failed to create $candidate" }
        Write-Host "Generated import library: $candidate ($($names.Count) exports)"
    }
    $vulkanLib = $candidate
}

$source = Join-Path $PSScriptRoot "vkexec.c"
$exe = Join-Path $OutDir "vkexec.exe"
$objFile = Join-Path $obj "vkexec.obj"
$vulkanInclude = Join-Path $root "tools\bin\lavapipe\include"
$vulkanSdkInclude = if ($sdk) { Join-Path $sdk "Include" } else { $null }
$includeArgs = @()
if ($sdk -and (Test-Path $vulkanSdkInclude)) { $includeArgs += "/I$vulkanSdkInclude" }
if (Test-Path (Join-Path $vulkanInclude "vulkan\vulkan.h")) { $includeArgs += "/I$vulkanInclude" }
if ($includeArgs.Count -eq 0) {
    throw "Vulkan headers not found. Expected vendor headers at $vulkanInclude or a Vulkan SDK at VULKAN_SDK."
}
& cl.exe /nologo /std:c11 /O2 /W3 /D_CRT_SECURE_NO_WARNINGS @includeArgs $source "/Fe:$exe" "/Fo:$objFile" /link $vulkanLib
if ($LASTEXITCODE -ne 0) { throw "cl.exe failed building vkexec.exe" }

# Verify that the executable runs. Exit 4 is the documented capability
# result for a host with no Vulkan physical device; it is not a compile/link
# failure. Accept it only when the emitted JSON explicitly reports unavailable.
$check = & $exe self-check 2>&1
$checkExitCode = $LASTEXITCODE
$checkText = $check -join "`n"
try {
    $checkReport = $checkText | ConvertFrom-Json
} catch {
    throw "vkexec.exe self-check returned invalid JSON (exit $checkExitCode):`n$checkText"
}
if ($null -eq $checkReport.available) {
    throw "vkexec.exe self-check omitted the available field (exit $checkExitCode):`n$checkText"
}
if ($checkExitCode -eq 0 -and $checkReport.available -ne $true) {
    throw "vkexec.exe self-check returned exit 0 but available=false:`n$checkText"
}
if ($checkExitCode -eq 4 -and $checkReport.available -ne $false) {
    throw "vkexec.exe self-check returned exit 4 without available=false:`n$checkText"
}
if ($checkExitCode -ne 0 -and $checkExitCode -ne 4) {
    throw "vkexec.exe self-check failed (exit $checkExitCode):`n$checkText"
}
$gpuAvailable = ($checkExitCode -eq 0 -and $checkReport.available -eq $true)
if ($gpuAvailable) {
    Write-Host "Built $exe; Vulkan physical-device execution is available."
} else {
    Write-Warning "Built $exe successfully; Vulkan physical-device execution is unavailable on this host."
}
$check | Select-Object -First 20 | ForEach-Object { Write-Host "  $_" }
# The no-device return code belongs to the child probe, not this build script.
$global:LASTEXITCODE = 0

@{
    built_at = (Get-Date).ToUniversalTime().ToString("o")
    source = "vkexec.c"
    loader = $loader
    import_library = $vulkanLib
    gpu_available = $gpuAvailable
    self_check_exit = $checkExitCode
    self_check = $checkText
} | ConvertTo-Json -Depth 4 | Set-Content -Encoding UTF8 (Join-Path $OutDir "vkexec.build.json")
