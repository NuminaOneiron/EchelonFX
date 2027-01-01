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

# Verify by executing self-check, exactly as the Harness will.
$check = & $exe self-check 2>&1
if ($LASTEXITCODE -ne 0) {
    throw "vkexec.exe self-check failed:`n$($check -join "`n")"
}
Write-Host "Built $exe"
$check | Select-Object -First 20 | ForEach-Object { Write-Host "  $_" }

@{
    built_at = (Get-Date).ToUniversalTime().ToString("o")
    source = "vkexec.c"
    loader = $loader
    import_library = $vulkanLib
    self_check = ($check -join "`n")
} | ConvertTo-Json -Depth 4 | Set-Content -Encoding UTF8 (Join-Path $OutDir "vkexec.build.json")
