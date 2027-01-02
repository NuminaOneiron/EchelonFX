# Local CI run for the ReShade shader test harness (Windows; Linux / macOS
# uses ci/run-local.sh). PowerShell 5.1+ compatible.
#
# What it does:
#   1. Prepares the environment (scripts/setup.ps1: runtime check, native
#      compiler build, doctor, selftest) unless -SkipSetup is given.
#   2. Validates REAL shader groups from ..\Shaders (relative to the Harness
#      root) with `harness validate` - every group listed by `harness list`
#      (or just SweetFX / iMMERSE / qUINT with -Quick).
#   3. Compares the results against ci\known-baseline.json:
#        - a group failing that is NOT in knownFailingGroups  -> CI FAILURE
#        - a group in knownFailingGroups now passing          -> info note
#          (update the baseline), not a failure
#        - an expectedPassingGroups entry missing from the
#          shader tree                                        -> CI FAILURE
#   4. Prints a summary table and exits 0 iff the selftest passed and there
#      were no unexpected failures.
#
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File ci\run-local.ps1
#   optional switches: -Quick (SweetFX + iMMERSE + qUINT only)
#                      -SkipSetup (environment must already be prepared;
#                      used by the GitHub Actions workflow, which runs
#                      selftest and doctor as explicit steps)
#
# Exit codes: 0 = CI pass (selftest + no regressions vs baseline),
#             1 = failures/regressions or environment error,
#             2 = usage error.
#
# Works when invoked from any directory: all paths are resolved relative to
# this script's location. Uses the harness --json output mode for
# machine-readable per-group results.

param(
    [switch]$Quick,
    [switch]$SkipSetup
)

$ErrorActionPreference = "Stop"

$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$Root = [string](Resolve-Path (Join-Path $Here ".."))
$HarnessCmd = Join-Path $Root "tools\harness\bin\harness.cmd"
$FxcBin = Join-Path $Root "tools\bin\reshade-fxc.exe"
$ShadersRoot = [string](Resolve-Path (Join-Path $Root "..\..\..\..\Shaders") -ErrorAction SilentlyContinue)
$BaselineFile = Join-Path $Here "known-baseline.json"
$CiLogDir = Join-Path $Root "artifacts\ci"

# ---------------------------------------------------------------------------
# 1. Environment setup (runtime + native compiler + doctor + selftest)
# ---------------------------------------------------------------------------
$SetupArgs = @()
if (Test-Path $FxcBin) { $SetupArgs += "-SkipBuild" }
if (-not $SkipSetup) {
    Write-Host "== environment setup (scripts\setup.ps1 $($SetupArgs -join ' ')) =="
    & (Join-Path $Root "scripts\setup.ps1") @SetupArgs
    if ($LASTEXITCODE -ne 0) {
        Write-Host "error: environment setup failed (exit $LASTEXITCODE) - aborting CI run."
        exit $LASTEXITCODE
    }
    Write-Host ""
} else {
    if (-not (Test-Path $FxcBin)) {
        Write-Host "error: -SkipSetup given but $FxcBin is missing."
        Write-Host "  Run scripts\setup.ps1 first (or drop -SkipSetup)."
        exit 1
    }
}

if (-not $ShadersRoot -or -not (Test-Path $ShadersRoot)) {
    Write-Host "error: ..\Shaders not found - refusing to report a passing source validation."
    Write-Host "  Restore the EchelonFX Shaders tree and rerun the local validation."
    exit 1
}

# EchelonFX-specific source/manifest and declared-resource checks. Python is
# used only from the standard library and is required in the development CI.
$PythonCommand = Get-Command "py" -ErrorAction SilentlyContinue
$PythonPrefix = @("-3")
if ($null -eq $PythonCommand) {
    $PythonCommand = Get-Command "python" -ErrorAction SilentlyContinue
    $PythonPrefix = @()
}
if ($null -eq $PythonCommand) {
    Write-Host "error: Python 3 is required for EchelonFX source/resource validation."
    exit 1
}
$UiContractAuditor = Join-Path $Root "scripts\audit-echelonfx-ui.py"
$SourceValidator = Join-Path $Root "scripts\echelonfx_validate.py"
$ResourceAuditor = Join-Path $Root "scripts\echelonfx_resource_audit.py"
$CatalogTool = Join-Path $Root "tools\bin\efx_catalog.exe"
if (-not (Test-Path $CatalogTool)) {
    $CatalogSource = Join-Path $Root "tools\native\efx_catalog\efx_catalog.c"
    $Built = $false

    # Prefer MSVC when this script is running in a Visual Studio Developer
    # PowerShell. Use the same compiler options as tools/native/efx_catalog/
    # build.cmd; the GCC flags below are not valid cl.exe arguments.
    $MsvcCompiler = Get-Command "cl.exe" -ErrorAction SilentlyContinue
    if ($null -ne $MsvcCompiler) {
        $ObjectFile = [System.IO.Path]::ChangeExtension($CatalogTool, ".obj")
        & $MsvcCompiler.Source /nologo /O2 /W3 /MT "/Fo$ObjectFile" "/Fe:$CatalogTool" $CatalogSource
        $MsvcExitCode = $LASTEXITCODE
        if ($MsvcExitCode -eq 0 -and (Test-Path $CatalogTool)) {
            $Built = $true
        }
        if (Test-Path $ObjectFile) {
            Remove-Item -LiteralPath $ObjectFile -Force
        }
    }

    # Keep the portable compiler fallback for environments with MinGW, Clang
    # or TinyCC but without a configured Visual Studio toolchain.
    if (-not $Built) {
        foreach ($Compiler in @("cc", "gcc", "clang", "tcc")) {
            $CompilerCommand = Get-Command $Compiler -ErrorAction SilentlyContinue
            if ($null -ne $CompilerCommand) {
                & $CompilerCommand.Source -std=c99 -O2 -D_DEFAULT_SOURCE -Wno-format-truncation -o $CatalogTool $CatalogSource
                if ($LASTEXITCODE -eq 0 -and (Test-Path $CatalogTool)) {
                    $Built = $true
                    break
                }
            }
        }
    }

    if (-not $Built) {
        Write-Host "error: could not build the efx_catalog tool with the available C compilers (cl, cc, gcc, clang, tcc)."
        exit 1
    }
}
Write-Host "== EchelonFX catalog tool (standalone, no dependencies) =="
# --root takes the CODEBASE root (the directory holding Shaders\ and
# Textures\), i.e. the parent of the Harness tree - the former harness-dir
# root pointed the check where .\Textures\EchelonFX\LensDirt does not exist,
# so local CI aborted right after the self-test (the same bug run-local.sh
# fixed; see the comment there). The tool's own exe-derived default root
# resolves the same codebase root and needs no explicit override at all.
$CodebaseRoot = [string](Resolve-Path (Join-Path $Root "..\..\..\.."))
& $CatalogTool --root $CodebaseRoot --self-test
if ($LASTEXITCODE -ne 0) { exit 1 }
& $CatalogTool --root $CodebaseRoot --check
if ($LASTEXITCODE -ne 0) { exit 1 }
Write-Host "== Lighting family controls, implementation and resource audit =="
& $PythonCommand.Source @PythonPrefix (Join-Path $Root "scripts\audit-lighting-family.py") --self-test
if ($LASTEXITCODE -ne 0) { exit 1 }
& $PythonCommand.Source @PythonPrefix (Join-Path $Root "scripts\audit-lighting-family.py") --root $CodebaseRoot
if ($LASTEXITCODE -ne 0) { exit 1 }
Write-Host "== Cinematic family controls, override-scope and resource audit =="
& $PythonCommand.Source @PythonPrefix (Join-Path $Root "scripts\audit-cinematic-family.py") --self-test
if ($LASTEXITCODE -ne 0) { exit 1 }
& $PythonCommand.Source @PythonPrefix (Join-Path $Root "scripts\audit-cinematic-family.py") --root $CodebaseRoot
& $PythonCommand.Source @PythonPrefix (Join-Path $Root "scripts\generate-echelonfx-dust-mote-atlas.py") --check --root $CodebaseRoot
if ($LASTEXITCODE -ne 0) { exit 1 }
Write-Host "== Color family controls, implementation, override-scope and resource audit =="
& $PythonCommand.Source @PythonPrefix (Join-Path $Root "scripts\audit-color-family.py") --self-test
if ($LASTEXITCODE -ne 0) { exit 1 }
& $PythonCommand.Source @PythonPrefix (Join-Path $Root "scripts\audit-color-family.py") --root $CodebaseRoot
if ($LASTEXITCODE -ne 0) { exit 1 }
Write-Host "== Detail family controls, quality, regional overrides and numerical contracts =="
& $PythonCommand.Source @PythonPrefix (Join-Path $Root "scripts\audit-detail-family.py") --self-test
if ($LASTEXITCODE -ne 0) { exit 1 }
& $PythonCommand.Source @PythonPrefix (Join-Path $Root "scripts\audit-detail-family.py") --root $CodebaseRoot
if ($LASTEXITCODE -ne 0) { exit 1 }
Write-Host "== Reconstruction family controls, quality, resources and numerical contracts =="
& $PythonCommand.Source @PythonPrefix (Join-Path $Root "scripts\audit-reconstruction-family.py") --self-test
if ($LASTEXITCODE -ne 0) { exit 1 }
& $PythonCommand.Source @PythonPrefix (Join-Path $Root "scripts\audit-reconstruction-family.py") --root $CodebaseRoot
if ($LASTEXITCODE -ne 0) { exit 1 }
Write-Host "== EchelonFX eight-effect requirements audit =="
& $PythonCommand.Source @PythonPrefix (Join-Path $Root "scripts\audit-effects-requirements.py") --self-test
if ($LASTEXITCODE -ne 0) { exit 1 }
& $PythonCommand.Source @PythonPrefix (Join-Path $Root "scripts\audit-effects-requirements.py") --root $CodebaseRoot
if ($LASTEXITCODE -ne 0) { exit 1 }
Write-Host "== EchelonFX source-contract and resource-budget validation =="
& $PythonCommand.Source @PythonPrefix $UiContractAuditor --self-test
if ($LASTEXITCODE -ne 0) { exit 1 }
& $PythonCommand.Source @PythonPrefix $UiContractAuditor --root $CodebaseRoot
if ($LASTEXITCODE -ne 0) { exit 1 }
# Full source-contract mode FIRST (the full check set pinning Shaders/EchelonFX
# against effect-catalog.json - the mode that catches source/catalog drift;
# the per-run check counts are printed by each invocation), then the
# self-test (the validator re-validates the live tree the same way).
# Both Python tools resolve the codebase root from their own script location
# when no explicit root is passed (the same convention as the catalog tool's
# exe-derived root), so these invocations are cwd-independent; the explicit
# root is passed anyway for parity and self-documentation.
& $PythonCommand.Source @PythonPrefix $SourceValidator --root $CodebaseRoot
if ($LASTEXITCODE -ne 0) { exit 1 }
& $PythonCommand.Source @PythonPrefix $SourceValidator --self-test
if ($LASTEXITCODE -ne 0) { exit 1 }
& $PythonCommand.Source @PythonPrefix $ResourceAuditor --self-test
if ($LASTEXITCODE -ne 0) { exit 1 }
& $PythonCommand.Source @PythonPrefix $ResourceAuditor --root $CodebaseRoot --width 640 --height 480 --check
if ($LASTEXITCODE -ne 0) { exit 1 }
& $PythonCommand.Source @PythonPrefix $ResourceAuditor --root $CodebaseRoot --width 1280 --height 720 --check
if ($LASTEXITCODE -ne 0) { exit 1 }
& $PythonCommand.Source @PythonPrefix $ResourceAuditor --root $CodebaseRoot --width 1920 --height 1080 --check
if ($LASTEXITCODE -ne 0) { exit 1 }
& $PythonCommand.Source @PythonPrefix $ResourceAuditor --root $CodebaseRoot --width 2560 --height 1440 --check
if ($LASTEXITCODE -ne 0) { exit 1 }
& $PythonCommand.Source @PythonPrefix $ResourceAuditor --root $CodebaseRoot --width 3840 --height 2160 --check
if ($LASTEXITCODE -ne 0) { exit 1 }
& $PythonCommand.Source @PythonPrefix $ResourceAuditor --root $CodebaseRoot --width 7681 --height 4321 --check
if ($LASTEXITCODE -ne 0) { exit 1 }
Write-Host "== Runtime warning-class audit (offline reproduction of the user's fxc runtime log) =="
& $PythonCommand.Source @PythonPrefix (Join-Path $Root "scripts\audit-runtime-warning-classes.py") --self-test
if ($LASTEXITCODE -ne 0) { exit 1 }
& $PythonCommand.Source @PythonPrefix (Join-Path $Root "scripts\audit-runtime-warning-classes.py")
if ($LASTEXITCODE -ne 0) { exit 1 }
Write-Host "== Fall-off-end (real X4000) lint: every non-void function returns on all paths =="
& $PythonCommand.Source @PythonPrefix (Join-Path $Root "scripts\audit-uninit-return.py") --self-test
if ($LASTEXITCODE -ne 0) { exit 1 }
& $PythonCommand.Source @PythonPrefix (Join-Path $Root "scripts\audit-uninit-return.py")
if ($LASTEXITCODE -ne 0) { exit 1 }
Write-Host ""

# ---------------------------------------------------------------------------
# 2. Load the recorded baseline (ci\known-baseline.json)
# ---------------------------------------------------------------------------
if (-not (Test-Path $BaselineFile)) {
    Write-Host "error: baseline file not found: $BaselineFile"
    Write-Host "  CI compares validation results against this file; it must exist."
    exit 1
}
$Baseline = Get-Content $BaselineFile -Raw | ConvertFrom-Json
$script:KnownFailing = $Baseline.knownFailingGroups
$script:ExpectedPassing = @($Baseline.expectedPassingGroups)
$KnownFailingCount = 0
if ($null -ne $script:KnownFailing) { $KnownFailingCount = @($script:KnownFailing.PSObject.Properties).Count }

function Get-KnownFailReason([string]$Name) {
    if ($null -ne $script:KnownFailing) {
        foreach ($p in $script:KnownFailing.PSObject.Properties) {
            if ($p.Name -eq $Name) { return [string]$p.Value }
        }
    }
    return $null
}

# ---------------------------------------------------------------------------
# 3. Discover the real shader groups (`harness list`)
# ---------------------------------------------------------------------------
$EmDash = [string][char]0x2014   # the separator used by `harness list` output
$ListPattern = "^  (.+) $EmDash \d+ effect file"

$ListOutput = (& $HarnessCmd list --no-color | Out-String)
$Discovered = @()
foreach ($line in ($ListOutput -split "`r?`n")) {
    if ($line -match $ListPattern) { $Discovered += $Matches[1] }
}

if ($Discovered.Count -eq 0) {
    Write-Host "error: harness list discovered 0 groups under $ShadersRoot"
    Write-Host $ListOutput
    exit 1
}

$SweepGroups = @()
if ($Quick) {
    Write-Host "== quick mode: validating SweetFX iMMERSE qUINT (selftest already ran in setup) =="
    foreach ($qg in @("SweetFX", "iMMERSE", "qUINT")) {
        if ($Discovered -notcontains $qg) {
            Write-Host "error: quick-mode group '$qg' not found in $ShadersRoot"
            exit 1
        }
        $SweepGroups += $qg
    }
} else {
    $SweepGroups = $Discovered
    Write-Host "== full sweep: validating all $($SweepGroups.Count) groups under $ShadersRoot =="
}

# ---------------------------------------------------------------------------
# 4. Codebase-wide cross-effect texture collision check (before the sweep)
# ---------------------------------------------------------------------------
# Per-group validation cannot see same-name texture conflicts ACROSS effects
# (the ReShade runtime merges same-named textures between every loaded
# effect); this gate simulates that merge over all effects at once.
# The log directory is created BEFORE the first write into it - the former
# order failed on a fresh checkout (the same bug run-local.sh fixed).
if (-not (Test-Path $CiLogDir)) { New-Item -ItemType Directory -Force -Path $CiLogDir | Out-Null }
Write-Host "== cross-effect texture collision check (harness check-collisions) =="
$CollisionLog = Join-Path $CiLogDir "check-collisions.log"
$CollisionOutput = (& $HarnessCmd check-collisions --no-color | Out-String)
$CollisionOutput | Out-File -FilePath $CollisionLog -Encoding utf8
if ($LASTEXITCODE -ne 0) {
    Write-Host "error: cross-effect texture collisions detected (see $CollisionLog):" -ForegroundColor Red
    $CollisionOutput -split "`r?`n" | Where-Object { $_ -match "^error:|\[SEM-TEX" } | Select-Object -First 20 | ForEach-Object { Write-Host $_ -ForegroundColor Red }
    Write-Host "CI FAILURE - fix the conflicting texture declarations." -ForegroundColor Red
    exit 1
} else {
    ($CollisionOutput -split "`r?`n" | Select-Object -Last 2) | ForEach-Object { Write-Host $_ }
}
Write-Host ""

# ---------------------------------------------------------------------------
# 5. Sweep: `harness validate` every group (logs under artifacts\ci\)
# ---------------------------------------------------------------------------

$Total = $SweepGroups.Count
$Idx = 0
$PassCount = 0
$FailKnown = 0
$FailNew = 0
$ErrorCount = 0
$ResultNames = @()
$ResultStatuses = @()   # pass | fail-known | fail-new | error
$ResultDetails = @()
$SummaryLines = @()
$SweepWatch = [System.Diagnostics.Stopwatch]::StartNew()

foreach ($Group in $SweepGroups) {
    $Idx++
    Write-Host -NoNewline ("[{0}/{1}] {2,-22} " -f $Idx, $Total, $Group)
    $GroupWatch = [System.Diagnostics.Stopwatch]::StartNew()

    $Output = (& $HarnessCmd validate $Group --no-color --json | Out-String)
    $Exit = $LASTEXITCODE
    $GroupWatch.Stop()
    $DurationSec = [int]$GroupWatch.Elapsed.TotalSeconds

    $LogFileName = ($Group -replace '[\\/]', '_') + ".log"
    $LogFile = Join-Path $CiLogDir $LogFileName
    $Output | Out-File -FilePath $LogFile -Encoding utf8

    # Machine-readable verdict from the --json trailer: {"exitCode":N,...,
    # "overall":"pass"|"fail"}; the process exit code carries the same verdict.
    $Overall = "error"
    $OverallMatch = [regex]::Match($Output, '"overall":\s*"([^"]+)"')
    if ($OverallMatch.Success) { $Overall = $OverallMatch.Groups[1].Value }

    $ResultNames += $Group
    if ($Exit -eq 0) {
        $PassCount++
        $ResultStatuses += "pass"
        $ResultDetails += "PASS"
        $SummaryLines += ("  {0,-24} {1,-11} {2}" -f $Group, "pass", "PASS")
        Write-Host ("PASS [{0}s]" -f $DurationSec)
    } elseif ($Exit -eq 1) {
        $Reason = Get-KnownFailReason $Group
        if ($null -ne $Reason) {
            $FailKnown++
            $ResultStatuses += "fail-known"
            $ResultDetails += "FAIL (known: $Reason)"
            $SummaryLines += ("  {0,-24} {1,-11} {2}" -f $Group, "fail-known", "FAIL (known: $Reason)")
            Write-Host ("FAIL - known issue [{0}s]" -f $DurationSec)
        } else {
            $FailNew++
            $ResultStatuses += "fail-new"
            $ResultDetails += "FAIL (UNEXPECTED - not in ci\known-baseline.json)"
            $SummaryLines += ("  {0,-24} {1,-11} {2}" -f $Group, "fail-new", "FAIL (UNEXPECTED - not in ci\known-baseline.json)")
            Write-Host ("FAIL - UNEXPECTED [{0}s]" -f $DurationSec)
        }
    } else {
        $ErrorCount++
        $ResultStatuses += "error"
        $ResultDetails += "ERROR (harness exit $Exit)"
        $SummaryLines += ("  {0,-24} {1,-11} {2}" -f $Group, "error", "ERROR (harness exit $Exit)")
        Write-Host ("ERROR (harness exit {0}, overall={1}) [{2}s]" -f $Exit, $Overall, $DurationSec)
    }

    # Surface details immediately for anything that is not an expected result.
    $StatusIndex = $ResultStatuses.Count - 1
    if ($ResultStatuses[$StatusIndex] -ne "pass" -and $ResultStatuses[$StatusIndex] -ne "fail-known") {
        $TailLines = ($Output -split "`r?`n") | Select-Object -Last 30
        foreach ($tl in $TailLines) { Write-Host "    | $tl" }
        Write-Host "    | (full log: $LogFile)"
    }
}
$SweepWatch.Stop()
$SweepSecs = [int]$SweepWatch.Elapsed.TotalSeconds

# ---------------------------------------------------------------------------
# 6. Baseline comparison
# ---------------------------------------------------------------------------
$MissingExpected = 0
$Notes = @()

# Known-failing groups that now pass: informational, ask for a baseline update.
for ($i = 0; $i -lt $ResultNames.Count; $i++) {
    if ($ResultStatuses[$i] -eq "pass") {
        $Reason = Get-KnownFailReason $ResultNames[$i]
        if ($null -ne $Reason) {
            $Notes += "'$($ResultNames[$i])' is recorded as known-failing (""$Reason"") but now PASSES - update ci\known-baseline.json (move it to expectedPassingGroups)."
        }
    }
}

# Expected-passing groups absent from the shader tree count as regressions
# (they cannot pass if they are not there). Skipped in quick mode: -Quick
# only sweeps three groups, so absence says nothing about the tree.
if (-not $Quick) {
    foreach ($g in $script:ExpectedPassing) {
        if ($Discovered -notcontains $g) {
            $MissingExpected++
            $Notes += "REGRESSION: expected-passing group '$g' was not discovered in the shader tree (removed or renamed?)."
        }
    }
}

# ---------------------------------------------------------------------------
# 6b. Round-8/9/10 tree gates (deterministic, fast, read-only): provenance,
#     freshness, warning trend, uniform defaults, technique graph, array
#     bounds, UI annotations, GPU smoke/fuzz. Mirrors run-local.sh section
#     7b so both CI runners execute the same gate set. Each tool carries its
#     own written-declines allowlist; a NEW finding fails CI.
#     Required consistently by both launchers: Bun or Node.js >= 22.6 is
#     needed for the TypeScript tree gates. Missing runtimes fail the sweep
#     instead of silently reducing the validation set.
# ---------------------------------------------------------------------------
$JsRunner = $null
$JsRunnerArgs = @()
if (Get-Command bun -ErrorAction SilentlyContinue) {
    $JsRunner = "bun"
} elseif (Get-Command node -ErrorAction SilentlyContinue) {
    $NodeVersion = $null
    try { $NodeVersion = [version](& node -p "process.versions.node" 2>$null) } catch { $NodeVersion = $null }
    if ($null -ne $NodeVersion -and $NodeVersion -ge [version]"22.6") {
        $JsRunner = "node"
        # Match the main launcher: type stripping is opt-in on early 22.x/23.x.
        if (($NodeVersion.Major -eq 22 -and $NodeVersion.Minor -lt 18) -or
            ($NodeVersion.Major -eq 23 -and $NodeVersion.Minor -lt 6)) {
            $JsRunnerArgs = @("--experimental-strip-types")
        }
    }
}
if ($null -eq $JsRunner) {
    Write-Host "error: Bun or Node.js >= 22.6 is required for the round-8/9/10 tree gates."
    exit 1
}
Write-Host "== round-8 tree gates (provenance/freshness/warnings/defaults/graph/bounds/cross-validate) =="
$GateRc = 0
$ProvenanceManifest = Join-Path $Root "artifacts\provenance-manifest.json"
if (Test-Path -LiteralPath $ProvenanceManifest) {
    & $JsRunner @JsRunnerArgs (Join-Path $Root "scripts\provenance-manifest.ts")
    if ($LASTEXITCODE -ne 0) { $GateRc = 1 }
} else {
    Write-Host "note: no promoted-tree provenance manifest is present; verifying the manifest tool contract without treating an uninitialized baseline as shader drift."
    & $JsRunner @JsRunnerArgs (Join-Path $Root "scripts\provenance-manifest.ts") --self-test
    if ($LASTEXITCODE -ne 0) { $GateRc = 1 }
}
foreach ($Gate in @("freshness-gate.ts", "warning-trend.ts", "uniform-defaults.ts", "technique-graph.ts", "array-bounds.ts")) {
    & $JsRunner @JsRunnerArgs (Join-Path $Root "scripts\$Gate")
    if ($LASTEXITCODE -ne 0) { $GateRc = 1 }
}
& $JsRunner @JsRunnerArgs (Join-Path $Root "scripts\backend-cross-validate.ts") --self-test
if ($LASTEXITCODE -ne 0) { $GateRc = 1 }
Write-Host "== source-audit deterministic self-tests (include hygiene / dead functions / duplicate code) =="
foreach ($Audit in @("audit-include-hygiene.ts", "audit-shader-dead-functions.ts", "audit-duplicate-code.ts")) {
    & $JsRunner @JsRunnerArgs (Join-Path $Root "scripts\$Audit") --self-test
    if ($LASTEXITCODE -ne 0) { $GateRc = 1 }
}
Write-Host "== EchelonFX source hygiene scans (read-only candidate reports) =="
foreach ($Audit in @("audit-include-hygiene.ts", "audit-shader-dead-functions.ts", "audit-duplicate-code.ts")) {
    & $JsRunner @JsRunnerArgs (Join-Path $Root "scripts\$Audit") --group "EchelonFX"
    if ($LASTEXITCODE -ne 0) { $GateRc = 1 }
}
Write-Host "== round-8 annotation widget audit (informational - the tool documents its declines and always exits 0; not a gate)"
& $JsRunner @JsRunnerArgs (Join-Path $Root "scripts\audit-ui-annotations.ts")
Write-Host "== round-9 GPU smoke gate (real lavapipe execution; capability-gated) =="
# The pure GPU-runtime self-tests always run on every platform. Live smoke and
# fuzz are required only when gpu-doctor reports an executable software Vulkan
# backend (lavapipe/SwiftShader). A missing device is an explicit capability
# skip; when a backend is available, any smoke/fuzz failure remains gating.
& $JsRunner @JsRunnerArgs (Join-Path $Root "scripts\runtime-gpu.ts") --self-test
if ($LASTEXITCODE -ne 0) { $GateRc = 1 }

$GpuDoctorOutput = (& $JsRunner @JsRunnerArgs (Join-Path $Root "scripts\gpu-doctor.ts") --json | Out-String)
$GpuDoctorExit = $LASTEXITCODE
$GpuExecutionAvailable = $false
if ($GpuDoctorExit -ne 0) {
    Write-Host "error: GPU capability doctor failed (exit $GpuDoctorExit)."
    $GateRc = 1
} else {
    try {
        $GpuDoctor = $GpuDoctorOutput | ConvertFrom-Json -ErrorAction Stop
        $GpuExecutionAvailable = ($GpuDoctor.executable -eq $true)
    } catch {
        Write-Host "error: GPU capability doctor returned invalid JSON: $($_.Exception.Message)"
        $GateRc = 1
    }
}

if ($GpuExecutionAvailable) {
    Write-Host "GPU capability: software Vulkan execution is available; live smoke/fuzz are required."
    & $JsRunner @JsRunnerArgs (Join-Path $Root "scripts\runtime-gpu.ts") --smoke --ci
    if ($LASTEXITCODE -ne 0) { $GateRc = 1 }
    Write-Host "== round-10 GPU uniform-fuzz gate (deterministic min/max/crossed/random vectors + quantized goldens) =="
    & $JsRunner @JsRunnerArgs (Join-Path $Root "scripts\runtime-gpu.ts") --fuzz --ci
    if ($LASTEXITCODE -ne 0) { $GateRc = 1 }
} else {
    Write-Host "SKIP: no executable software Vulkan backend is available on this Windows runner; Linux CI performs live lavapipe smoke/fuzz and chained GPU execution."
}
if ($GateRc -ne 0) {
    Write-Host "error: round-8/9/10 tree gate(s) failed."
    $ErrorCount++
}
Write-Host ""

# ---------------------------------------------------------------------------
# 7. Summary
# ---------------------------------------------------------------------------
$ResultLines = @()
$ResultLines += ""
$ResultLines += "======================== CI summary ========================"
$ResultLines += $SummaryLines
$ResultLines += "============================================================"
$ResultLines += "  groups swept:      $Total"
$ResultLines += "  passed:            $PassCount"
$ResultLines += "  failed (known):    $FailKnown"
$ResultLines += "  failed (NEW):      $FailNew"
$ResultLines += "  harness errors:    $ErrorCount"
if (-not $Quick) { $ResultLines += "  missing expected:  $MissingExpected" }
$ResultLines += "  sweep time:        ${SweepSecs}s"
$ResultLines += "  baseline:          $BaselineFile ($($script:ExpectedPassing.Count) expected passing, $KnownFailingCount known failing)"
if ($Notes.Count -gt 0) {
    $ResultLines += "  notes:"
    foreach ($n in $Notes) { $ResultLines += "    - $n" }
}
$ResultLines += "============================================================"
if (($FailNew -gt 0) -or ($ErrorCount -gt 0) -or ($MissingExpected -gt 0)) {
    $ResultLines += "  RESULT: FAIL - new failures or regressions detected (see above)."
} else {
    $ResultLines += "  RESULT: PASS - selftest passed and no new failures vs the baseline."
}
$ResultLines += "============================================================"

$ResultText = ($ResultLines -join "`r`n")
Write-Host $ResultText
$ResultText | Out-File -FilePath (Join-Path $CiLogDir "summary.txt") -Encoding utf8

if (($FailNew -gt 0) -or ($ErrorCount -gt 0) -or ($MissingExpected -gt 0)) {
    exit 1
}
exit 0
