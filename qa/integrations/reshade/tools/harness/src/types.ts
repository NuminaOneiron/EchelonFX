/**
 * Shared types for the ReShade shader harness.
 */

export interface HarnessConfig {
  schemaVersion: number;
  paths: {
    shadersRoot: string;
    texturesRoot: string;
    sandbox: string;
    reports: string;
    artifacts: string;
    fixtures: string;
    /** Header-harness fixture effects root (default: fixtures/header-harnesses). */
    headerHarnessRoot?: string;
    /** Native compiler binary override (default: tools/bin/reshade-fxc[.exe]).
     *  Must match the key documented in docs/CONFIG.md. */
    reshadeFxc?: string;
    [key: string]: string | undefined;
  };
  discovery: {
    shaderExtensions: string[];
    includeExtensions: string[];
    includeRootFilesAsGroup: boolean;
  };
  runtimeDefaults: RuntimeScenario;
  visual: {
    defaultColorSpace: string;
    pixelTolerance: number;
    maxDeltaTolerance: number;
    psnrFloor: number;
    percentOverToleranceLimit: number;
    perceptualDerivativeMeanLimit?: number;
    perceptualDerivativeP99Limit?: number;
  };
  performance: {
    assumedBufferWidth: number;
    assumedBufferHeight: number;
    bytesPerPixelByFormat: Record<string, number>;
  };
  report: { historyKeepRuns: number };
  /** Sandbox run-directory retention (see sandbox.ts pruneSandboxRuns):
   *  pipeline runs keep only the newest `keepRuns` working/output run
   *  directories; 0 or a negative value disables pruning (unbounded history,
   *  the pre-retention behavior). Default 10. */
  sandbox?: { keepRuns?: number };
  /** Header-coverage configuration: documented exclusions for files that are
   *  not ReShade FX code (e.g. add-on data files carrying a .fxh extension). */
  coverage?: { headerExclusions: CoverageExclusion[] };
  /** Version-marker/backup configuration (see docs/VERSIONING-AND-BACKUPS.md). */
  backup?: {
    /** Where backups are stored: 'auto' detects a reverting-sandbox environment
     *  (writable sibling upload/ directory of the codebase root), true forces
     *  that location, false forces the in-repo Backups/ directory. */
    revertingSandbox?: 'auto' | boolean;
    /** Maximum number of zip files kept in the backup folder (one folder-wide
     *  pool spanning full and group-scoped archives); the oldest is removed
     *  first. Default 10. */
    keepMax?: number;
    /** Explicit backup directory (absolute, or relative to the codebase root).
     *  Overrides revertingSandbox detection. */
    dir?: string;
  };
  /** Upstream dependency pinning policy (see tools/harness/src/updatedeps.ts). */
  upstream?: {
    /** Git ref fetched for the SPIR-V headers (KhronosGroup/SPIRV-Headers,
     *  unified1 include tree). The default 'main' tracks a floating branch,
     *  which upstream may break at any time; pin a release tag for
     *  reproducible vendored headers. Recorded in vendor/upstream.json. */
    spirvHeadersRef?: string;
  };
  /** Dependency auto-update policy (see tools/harness/src/updatedeps.ts).
   *  The harness auto-updates its vendored ReShade FX compiler to the latest
   *  upstream release so runs always verify against current ReShade behavior. */
  autoUpdate?: {
    /** When false, the compiler stays pinned and `harness update-deps` is the
     *  only way to update. Default: true. */
    enabled?: boolean;
    /** Minimum hours between network update checks. Default: 24. */
    checkIntervalHours?: number;
  };
}

export interface CoverageExclusion {
  group: string;
  /** Header path relative to the shaders root, or '*' for the whole group. */
  file: string;
  reason: string;
}

/** A concrete runtime environment permutation fed to the compiler. */
export interface RuntimeScenario {
  reshadeVersion: number;
  renderer: number;
  vendor: number;
  device: number;
  application: number;
  colorSpace: number;
  colorFormat: number;
  colorBitDepth: number;
  bufferWidth: number;
  bufferHeight: number;
  performanceMode: number;
  permutation: number;
  defines?: Record<string, string>;
}

export interface TargetDef {
  label: string;
  backend: 'hlsl' | 'glsl' | 'spirv' | 'dxbc' | 'dxil';
  shaderModel: number | null;
  renderer: string;
  vulkanSemantics?: boolean;
  api: string;
  required: boolean;
  rationale: string;
}

export interface TargetsConfig {
  targets: Record<string, TargetDef>;
  colorSpaceScenarios: Record<string, { label: string; colorSpace: number; colorFormat: number; colorBitDepth: number }>;
}

export interface Diagnostic {
  severity: 'error' | 'warning';
  file: string;
  line: number;
  column: number;
  code: string | null;
  message: string;
  raw: string;
}

export interface CompileRun {
  target: string;
  effect: string;
  scenario: string;
  ok: boolean;
  exitCode: number | null;
  durationMs: number;
  diagnostics: Diagnostic[];
  backend: string;
  /** Best-effort child-process peak resident set size in bytes (when measurable). */
  peakRssBytes?: number;
  /** Windows process peak private commit charge in bytes, when reported. */
  peakCommitBytes?: number;
}

export interface Finding {
  rule: string;
  severity: 'error' | 'warning' | 'info';
  category: 'numerics' | 'portability' | 'perf' | 'semantics';
  file: string;
  line: number;
  column: number;
  message: string;
  snippet: string;
  contextHash: string;
  allowlisted?: boolean;
  target?: string;
  technique?: string;
}

export interface FxTexture {
  name: string;
  dims: string;
  semantic: string | null;
  source: string | null;
  width: number | null;
  height: number | null;
  /** Raw static expressions are retained so resource analysis can resolve supported buffer-size formulas. */
  widthExpression?: string | null;
  heightExpression?: string | null;
  depth?: number | null;
  depthExpression?: string | null;
  format: string | null;
  mipLevels: number | null;
  pooled: boolean;
  line: number;
  file: string;
}

export interface FxSampler {
  name: string;
  texture: string | null;
  states: Record<string, string>;
  line: number;
  file: string;
}

export interface FxStorage {
  name: string;
  dims: string;
  /** Texture object this storage reads/writes, when statically known. */
  texture: string | null;
  line: number;
  file: string;
}

export interface FxUniform {
  name: string;
  type: string;
  annotations: Record<string, string>;
  hasSource: boolean;
  /** Initializer text between '=' and the terminating ';', trimmed, or null
   *  when absent or when the initializer is brace-initial (array uniforms
   *  with brace initializers take the pre-existing function-mis-parse branch
   *  and are not recorded as uniforms at all — round-7 documented quirk). */
  defaultValue?: string | null;
  line: number;
  file: string;
}

export interface FxPass {
  states: Record<string, string>;
  entryPoints: { kind: 'vertex' | 'pixel' | 'compute'; name: string; line: number }[];
  renderTargets: string[];
  line: number;
  /** True when at least one state came from an unexpanded macro invocation (raw-file parsing only). */
  macroStates?: boolean;
}

export interface FxTechnique {
  name: string;
  annotations: Record<string, string>;
  passes: FxPass[];
  line: number;
  file: string;
}

export interface FxFunction {
  name: string;
  returnType: string;
  params: string;
  line: number;
  bodyStart: number;
  bodyEnd: number;
  file: string;
}

export interface FxModule {
  file: string;
  textures: FxTexture[];
  samplers: FxSampler[];
  storage: FxStorage[];
  uniforms: FxUniform[];
  techniques: FxTechnique[];
  functions: FxFunction[];
  includes: { path: string; angle: boolean; line: number; macro?: boolean }[];
}

export interface GroupInfo {
  name: string;
  dir: string;
  effectFiles: string[];
  presetFiles: string[];
}

export interface SandboxManifest {
  runId: string;
  group: string;
  createdAt: string;
  sourceRoot: string;
  effects: string[];
  includes: string[];
  textures: string[];
  /** Texture dependencies discovered only through preprocessed (macro-expanded)
   *  units, e.g. macro-generated texture declarations. Subset of `textures`. */
  macroDeclaredTextures?: string[];
  /** Header-harness fixture effects (thin includers giving library headers
   *  without an in-tree effect consumer compile coverage). Paths relative to
   *  the group's header-harness fixture directory. */
  harnessEffects?: string[];
  /** Headers under the group directory that no validated effect (production or
   *  fixture) includes. Paths relative to the shaders root. */
  uncoveredHeaders?: string[];
  presets: string[];
  missingIncludes: string[];
  missingTextures: string[];
}

export interface GateResult {
  gate: string;
  status: 'pass' | 'fail' | 'skipped' | 'baseline-created';
  detail: string;
  counts?: Record<string, number>;
}

export interface EnvironmentInfo {
  /** `process.platform-process.arch`, e.g. `win32-x64` or `linux-x64`. */
  platformId?: string;
  os: string;
  osVersion: string;
  arch: string;
  runtime: string;
  runtimeVersion: string;
  cpuModel?: string;
  gpu?: string;
  fxc: { available: boolean; version: string | null; backends?: Record<string, string> | null; buildInfo?: unknown; path?: string };
  notes: string[];
}

export interface PerfMetrics {
  techniques: {
    name: string;
    passes: number;
    renderTargetBindings: number;
    samplesPerPixel: number;
    texelFetchesPerPixel: number;
    aluWeight: number;
    loops: number;
    unrolledLoops: number;
    branchesInLoops: number;
    discards: number;
    maxSimultaneousTargets: number;
  }[];
  totals: {
    techniques: number;
    passes: number;
    totalSamplesPerPixel: number;
    totalPasses: number;
    totalTextureFootprintBytes: number;
    estimatedAluWeight: number;
    redundantSampleExpressions: number;
    maxTechniqueSamplesPerPixel: number;
  };
  warnings: Finding[];
}

export interface StressScenarioConfig {
  label: string;
  kind: 'defines' | 'colorspace' | 'buffer' | 'version' | 'flags' | 'repeat';
  defines?: Record<string, string>[];
  values?: unknown[];
  repeats?: number;
}

export interface StressConfig {
  scenarios: Record<string, StressScenarioConfig>;
  defaultScenarioSet: string[];
  /** Per-group override for the default eight-effect stress workload cap. */
  effectLimitByGroup?: Record<string, number>;
}

export interface PhaseTimingSummary {
  samples: number;
  totalMs: number;
  meanMs: number;
  medianMs: number;
  p90Ms: number;
  maxMs: number;
}

export interface AnalyzerProfile {
  /** Sum of measured phase durations; phases are non-overlapping. */
  totalMeasuredMs: number;
  phases: Record<string, PhaseTimingSummary>;
}

export interface SelectorPermutationTargetResult {
  targetName: string;
  /** Mirrors targets.json; informational targets are still compiled and reported. */
  required: boolean;
  attempted: boolean;
  selectors: number;
  total: number;
  passed: number;
  failures: string[];
  compileMs: number;
  selectorCases: number;
  qualityDefineCases: number;
  qualityLevels: number;
}

export interface SelectorPermutationResult {
  attempted: boolean;
  selectors: number;
  /** Sum of generated compile cases across all validated targets. */
  total: number;
  passed: number;
  /** Cases that belong to required targets (or all targets if none are required). */
  requiredTotal: number;
  requiredPassed: number;
  /** Required failures are gating; informational-target failures are separate. */
  failures: string[];
  informationalFailures: string[];
  requiredTargets: string[];
  informationalTargets: string[];
  /** Sum of per-target compile durations (targets are processed sequentially). */
  compileMs: number;
  /** Unique generated case counts for one target; identical across target runs. */
  selectorCases: number;
  qualityDefineCases: number;
  qualityLevels: number;
  targets: string[];
  targetResults: SelectorPermutationTargetResult[];
}

export interface ReportRun {
  schemaVersion: number;
  runId: string;
  command: string;
  group: string;
  startedAt: string;
  finishedAt: string;
  environment: EnvironmentInfo;
  configSnapshot: Record<string, unknown>;
  inputs: { path: string; sha256: string }[];
  compile: { runs: CompileRun[]; requiredTargetsFailed: string[]; informationalTargetsFailed: string[]; warnings: Diagnostic[] };
  dependencies: { missingIncludes: string[]; missingTextures: string[]; copiedFiles: number };
  coverage: { harnessEffects: string[]; uncoveredHeaders: string[] };
  static: { findings: Finding[]; allowlisted: number };
  perf: PerfMetrics | null;
  /** Per-run analyzer phase timings; informational, never used as a quality gate. */
  analysisProfile?: AnalyzerProfile;
  stress: { scenario: string; detail: string; ok: boolean; runs: number; failures: string[] }[];
  permutations: SelectorPermutationResult | null;
  visual: { scenario: string; ok: boolean; detail: string; metrics: Record<string, number> } | null;
  gates: GateResult[];
  overall: 'pass' | 'fail' | 'baseline-created';
  limitations: string[];
  artifacts: Record<string, string>;
}

export const EXIT_OK = 0;
export const EXIT_FAILURES = 1;
export const EXIT_USAGE = 2;
export const EXIT_ENVIRONMENT = 3;
export const EXIT_INTERNAL = 4;
