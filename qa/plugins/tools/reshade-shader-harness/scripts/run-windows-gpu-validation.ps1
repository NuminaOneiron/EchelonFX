param([switch]$RequireHardware)

$ErrorActionPreference = "Stop"
$harnessRoot = [string](Resolve-Path (Join-Path $PSScriptRoot ".."))
$systemRoot = if ($env:SystemRoot) { $env:SystemRoot } else { "C:\Windows" }
$loader = Join-Path $systemRoot "System32\vulkan-1.dll"
$nativeBuild = Join-Path $harnessRoot "tools\native\build.ps1"
$vkexec = Join-Path $harnessRoot "tools\bin\win32-x64\vkexec.exe"
$strict = $RequireHardware -or $env:EFX_REQUIRE_PHYSICAL_GPU -eq "1"

if (-not (Test-Path -LiteralPath $loader)) {
    Write-Warning "SKIP: Windows Vulkan loader not found; no physical Vulkan execution is possible."
    if ($strict) { exit 1 } else { exit 0 }
}

& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $nativeBuild -Only vkexec
if ($LASTEXITCODE -ne 0) { throw "Windows vkexec build/self-check failed: $LASTEXITCODE" }

$probeText = & $vkexec self-check 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Warning "SKIP: vkexec found no usable Vulkan physical device."
    if ($strict) { exit 1 } else { exit 0 }
}
$probe = ($probeText -join [Environment]::NewLine) | ConvertFrom-Json
$devices = @($probe.devices)
$eligible = @()
for ($i = 0; $i -lt $devices.Count; $i++) {
    $d = $devices[$i]
    $id = [int]$d.vendorId
    $vendor = if ($id -eq 0x10DE) { "nvidia" } elseif ($id -eq 0x1002) { "amd" } else { "other" }
    if ($vendor -in @("nvidia", "amd") -and [string]$d.type -ne "cpu") {
        $eligible += [pscustomobject]@{ index = $i; vendor = $vendor; name = [string]$d.name; type = [string]$d.type }
    }
}
if ($eligible.Count -eq 0) {
    Write-Warning "SKIP: no NVIDIA/AMD Vulkan physical device found. Devices: $($devices.name -join '; ')"
    if ($strict) { exit 1 } else { exit 0 }
}

$selected = $eligible | Sort-Object `
    @{ Expression = { if ($_.type -eq "discrete") { 0 } else { 1 } } }, index | `
    Select-Object -First 1
$bash = Get-Command bash.exe -ErrorAction SilentlyContinue
if (-not $bash) { $bash = Get-Command bash -ErrorAction SilentlyContinue }
if (-not $bash) { throw "Git Bash is required for the Windows EchelonFX technique-chain runner." }

$env:RGPU_CHAIN_GPU = "native"
$env:RGPU_CHAIN_REQUIRE_VENDOR = "nvidia,amd"
$env:RGPU_CHAIN_DEVICE_INDEX = [string]$selected.index
if (-not $env:RGPU_CHAIN_REPEAT) { $env:RGPU_CHAIN_REPEAT = "1" }
if (-not $env:RGPU_CHAIN_FRAMES) { $env:RGPU_CHAIN_FRAMES = "2" }

Write-Host ("Using " + $selected.vendor.ToUpperInvariant() + " Vulkan device: " +
    $selected.name + " (index " + $selected.index + ")")
$chainRunner = Join-Path $harnessRoot "ci\run-echelonfx-gpu-chains.sh"
& $bash.Source $chainRunner
if ($LASTEXITCODE -ne 0) { throw "NVIDIA/AMD EchelonFX Vulkan chain suite failed: $LASTEXITCODE" }
Write-Host "PASS: EchelonFX technique chains executed on " + $selected.vendor.ToUpperInvariant() + " " + $selected.name
