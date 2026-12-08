# Build the harness ReShade FX compiler (reshade-fxc.exe) on Windows.
#
# Requirements:
#   - Visual Studio 2019/2022 C++ toolset (cl.exe) - run from a "Developer
#     Command Prompt" or "Developer PowerShell", or have vcvars64 loaded.
#   - Windows SDK (for d3dcompiler.h / d3dcompiler.lib).
#   - OPTIONAL: DirectXShaderCompiler (dxcompiler.lib) for the real DXIL
#     backend. If not installed, DXIL requests fall back to the HLSL backend
#     (recorded in reshadefx.build.json).
#
# Output: ..\..\bin\reshade-fxc.exe plus reshadefx.build.json describing the
# backends that were actually built in.

$ErrorActionPreference = "Stop"

$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $Here

if (-not (Get-Command cl.exe -ErrorAction SilentlyContinue)) {
    $vsEnv = Join-Path $Here "..\vs-env.ps1"
    if (Test-Path $vsEnv) {
        . $vsEnv
        Import-VsDevEnvironment
    }
}

if (-not (Get-Command cl.exe -ErrorAction SilentlyContinue)) {
    throw "cl.exe not found and Visual Studio C++ tools could not be initialised. Install 'Desktop development with C++' (MSVC + Windows SDK)."
}

$OutDir = Join-Path $Here "..\..\bin"
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$Out = Join-Path $OutDir "reshade-fxc.exe"

$CommonFlags = @(
    "/nologo", "/std:c++20", "/Zc:char8_t-", "/O2", "/DNDEBUG", "/EHsc",
    "/I$Here",
    "/I$(Join-Path $Here 'src')",
    "/I$(Join-Path $Here 'vendor\source')",
    "/I$(Join-Path $Here 'vendor\include')"
)

$BaseSources = @(
    "src\harness_fxc.cpp",
    "vendor\source\effect_lexer.cpp",
    "vendor\source\effect_preprocessor.cpp",
    "vendor\source\effect_parser_exp.cpp",
    "vendor\source\effect_parser_stmt.cpp",
    "vendor\source\effect_symbol_table.cpp",
    "vendor\source\effect_expression.cpp",
    "vendor\source\effect_codegen_hlsl.cpp",
    "vendor\source\effect_codegen_glsl.cpp",
    "vendor\source\effect_codegen_spirv.cpp"
)

# --- Probe for the optional real DXBC / DXIL backends --------------------
function Test-Compile([string[]]$Sources, [string[]]$Libs) {
    $probe = Join-Path $env:TEMP ("probe_" + [guid]::NewGuid().ToString("N") + ".exe")
    try {
        & cl.exe @CommonFlags @Sources "/Fe$probe" @Libs "/link" | Out-Null
        return ($LASTEXITCODE -eq 0 -and (Test-Path $probe))
    } finally {
        Remove-Item -ErrorAction SilentlyContinue $probe, "$probe.*"
    }
}

$dxbcReal = Test-Compile @("vendor\source\effect_codegen_dxbc.cpp") @("d3dcompiler.lib")
$dxilReal = Test-Compile @("vendor\source\effect_codegen_dxil.cpp") @("dxcompiler.lib")

$Sources = @($BaseSources)
$Backends = [ordered]@{
    hlsl  = "real"
    glsl  = "real"
    spirv = "real"
    dxbc  = "shim-hlsl"
    dxil  = "shim-hlsl"
}
$Notes = @()

if ($dxbcReal) {
    $Sources += "vendor\source\effect_codegen_dxbc.cpp"
    $Backends["dxbc"] = "real"
} else {
    $Notes += "DXBC backend: d3dcompiler unavailable, using HLSL shim."
}

if ($dxilReal) {
    $Sources += "vendor\source\effect_codegen_dxil.cpp"
    $Backends["dxil"] = "real"
} else {
    $Notes += "DXIL backend: dxcompiler.lib not found, using HLSL shim (install the DirectXShaderCompiler for real DXIL)."
}

if (-not ($dxbcReal -and $dxilReal)) {
    $Sources += "src\shim_dxbc_dxil.cpp"
}

Write-Host "Building reshadefx with cl.exe (dxbc=$($Backends['dxbc']), dxil=$($Backends['dxil'])) ..."
& cl.exe @CommonFlags $Sources "/Fe$Out" "/link"
if ($LASTEXITCODE -ne 0) {
    Write-Error "Build failed."
    exit 4
}

& $Out --version

$prevEap = $ErrorActionPreference
$ErrorActionPreference = "SilentlyContinue"
$clVersionLine = ((& cl.exe 2>$null | Select-Object -First 1) -as [string])
$ErrorActionPreference = $prevEap

$BuildInfo = [ordered]@{
    tool     = "reshade-fxc"
    platform = "windows"
    compiler = if ($clVersionLine) { $clVersionLine.Trim() } else { "cl.exe" }
    backends = $Backends
    notes    = $Notes
}
$BuildInfo | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $Here "reshadefx.build.json")

Write-Host "Build OK: $Out"
# Also publish build info next to the binary.
Copy-Item (Join-Path $Here "reshadefx.build.json") "$Out.build.json" -Force
