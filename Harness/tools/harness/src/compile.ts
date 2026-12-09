/**
 * Compile matrix runner: executes the vendored reshadefx compiler across the
 * target x scenario matrix for every effect file in a sandbox, captures
 * diagnostics and artifacts, and produces structured CompileRuns.
 */
import { execFile } from 'node:child_process';
import * as fs from 'node:fs';
import * as path from 'node:path';
import * as os from 'node:os';
import { randomUUID } from 'node:crypto';
import { ensureDir, isFile, readFileText, timestamp } from './util.ts';
import type { ResolvedConfig } from './config.ts';
import type { CompileRun, Diagnostic, RuntimeScenario, StressConfig, TargetDef } from './types.ts';
import { readLinuxPeakRss, readWindowsPeakCommit, readWindowsPeakRss } from './resources.ts';
import { resolveTool } from './platform.ts';

export function parseRendererHex(renderer: string): number {
  return Number.parseInt(renderer, 16);
}

export interface CompileRequest {
  sandboxShadersRoot: string;
  effectFile: string;            // path relative to sandboxShadersRoot
  includePaths: string[];        // search paths inside the sandbox
  targetName: string;
  target: TargetDef;
  scenario: RuntimeScenario;
  scenarioName: string;
  compilerOutputDir: string;     // artifacts/compiler-output/<runId>
  timeoutMs: number;
  /** Optional JSON output for per-entry-point compiler timings. */
  entryPointProfilePath?: string;
}

// Diagnostic line forms produced by the vendored compiler:
//   file(line,col[-end]): error X3004: message (parser/codegen, X-codes)
//   file(line,col[-end]): preprocessor error: message (preprocessor, no X-code)
//   file(line,col[-end]): warning X3571: message
// The optional category word ("preprocessor") is captured into `code` so
// intentional `#error` guards (e.g. minimum-ReShade-version checks) are
// structured diagnostics instead of unparseable "failed" runs.
const DIAG_RE = /^(.*?)\((\d+),\s*(\d+)(?:-\d+)?\):\s*(?:(preprocessor)\s+)?(error|warning)(?:\s+([A-Za-z]\d+))?:\s*(.*)$/;

/** Parse the compiler's MSVC-style diagnostics; dedupes the doubled preprocessor lines. */
export function parseDiagnostics(raw: string, pathMapper?: (p: string) => string): Diagnostic[] {
  const out: Diagnostic[] = [];
  const seen = new Set<string>();
  for (const line of raw.split(/\r?\n/)) {
    const m = DIAG_RE.exec(line.trim());
    if (!m) continue;
    const file = pathMapper ? pathMapper(m[1]) : m[1];
    const diag: Diagnostic = {
      severity: m[5] as 'error' | 'warning',
      file,
      line: parseInt(m[2], 10),
      column: parseInt(m[3], 10),
      code: m[4] ?? m[6] ?? null,
      message: m[7],
      raw: line.trim(),
    };
    const key = `${diag.severity}|${diag.file}|${diag.line}|${diag.column}|${diag.message}`;
    if (seen.has(key)) continue; // preprocessor emits some errors twice
    seen.add(key);
    out.push(diag);
  }
  return out;
}

/** Build the reshadefx argv for a request. */
export function buildArgs(req: CompileRequest): string[] {
  const t = req.target;
  const s = req.scenario;
  const args: string[] = ['--validate'];
  if (t.backend === 'hlsl') {
    args.push('--hlsl');
    if (t.shaderModel) args.push('--shader-model', String(t.shaderModel));
  } else if (t.backend === 'glsl') {
    args.push('--glsl');
    if (t.vulkanSemantics) args.push('--vulkan-semantics');
  } else if (t.backend === 'spirv') {
    args.push('--spirv', '--vulkan-semantics');
  } else {
    args.push(`--${t.backend}`);
  }
  args.push(
    '--reshade-version', String(s.reshadeVersion),
    // The renderer comes from the TARGET (the API being compiled for), not the
    // scenario: compiling a d3d9 target must set __RENDERER__=0x9000 so the
    // renderer-conditional fallback branches (_COMPUTE_SUPPORTED,
    // _BITWISE_SUPPORTED, D3D9/D3D10 paths) are actually compiled, exactly as
    // they would be under the corresponding ReShade runtime.
    '--renderer', '0x' + parseRendererHex(t.renderer).toString(16),
    '--vendor', '0x' + s.vendor.toString(16),
    '--device', '0x' + s.device.toString(16),
    '--application', '0x' + s.application.toString(16),
    '--color-space', String(s.colorSpace),
    '--color-format', String(s.colorFormat),
    '--color-bit-depth', String(s.colorBitDepth),
    '--width', String(s.bufferWidth),
    '--height', String(s.bufferHeight),
    '--permutation', String(s.permutation),
  );
  if (s.performanceMode) args.push('--performance-mode');
  if (req.entryPointProfilePath) args.push('--profile-entry-points', req.entryPointProfilePath);
  for (const [k, v] of Object.entries(s.defines ?? {})) args.push('-D', `${k}=${v}`);
  for (const inc of req.includePaths) args.push('-I', inc);
  // The effect's own directory is searched first (runtime behavior).
  args.push('-I', path.dirname(path.join(req.sandboxShadersRoot, req.effectFile)));
  args.push(path.join(req.sandboxShadersRoot, req.effectFile));
  return args;
}

export function runCompile(cfg: ResolvedConfig, req: CompileRequest): Promise<CompileRun> {
  // Profile only EchelonFX's primary D3D11 target on an explicitly requested
  // Windows run. This keeps the diagnostic focused and avoids thousands of
  // redundant reports for unrelated shader groups or backend permutations.
  const isEchelonFX = req.effectFile.toLowerCase().includes('echelonfx');
  const profileEnabled = process.env.HARNESS_PROFILE_ENTRY_POINTS === '1'
    && isEchelonFX && req.targetName === 'd3d11-sm50';
  const profileSlug = `${req.targetName}__${req.scenarioName}__${req.effectFile.replace(/[\\/]/g, '+')}.json`
    .replace(/[^\w+.@-]/g, '_');
  const profilePath = profileEnabled
    ? path.join(req.compilerOutputDir, 'entry-point-profiles', profileSlug)
    : undefined;
  if (profilePath) ensureDir(path.dirname(profilePath));
  const effectiveRequest = profilePath ? { ...req, entryPointProfilePath: profilePath } : req;
  const args = buildArgs(effectiveRequest);
  const started = Date.now();
  return new Promise((resolve) => {
    let windowsProfileDir: string | undefined;
    let windowsProfileFile: string | undefined;
    let command = cfg.fxcPath;
    let commandArgs = args;

    // The optional native helper samples Windows high-water process counters.
    // If the host's outer Job Object disallows nesting, it terminates its
    // suspended child with a specific marker and this runner retries FXC
    // directly; direct execFile ownership preserves Node's timeout cleanup.
    if (process.platform === 'win32') {
      const profiler = resolveTool(cfg.root, 'harness-process-profiler');
      if (profiler) {
        windowsProfileDir = fs.mkdtempSync(path.join(os.tmpdir(), 'harness-process-profile-'));
        windowsProfileFile = path.join(windowsProfileDir, `${randomUUID()}.json`);
        command = profiler;
        commandArgs = ['--report', windowsProfileFile, '--', cfg.fxcPath, ...args];
      }
    }

    const cleanupProfile = (): void => {
      if (windowsProfileDir) {
        try { fs.rmSync(windowsProfileDir, { recursive: true, force: true }); } catch { /* telemetry cleanup is best-effort */ }
      }
    };

    const finish = (err: Error | null, stderr: Buffer | string | null, peakRssBytes?: number, peakCommitBytes?: number): void => {
      if (sampleTimer) clearInterval(sampleTimer);
      sampleTimer = undefined;
      const durationMs = Date.now() - started;
      const exitCode = err && typeof (err as { code?: number }).code === 'number' ? (err as unknown as { code: number }).code : err ? 1 : 0;
      const raw = stderr ? (typeof stderr === 'string' ? stderr : stderr.toString('utf8')) : '';
      const diagnostics = parseDiagnostics(raw, (p) => {
        const norm = path.normalize(p);
        if (norm.startsWith(req.sandboxShadersRoot)) return path.relative(req.sandboxShadersRoot, norm);
        return norm;
      });
      if (diagnostics.length > 0 || exitCode !== 0) {
        const slug = `${req.targetName}__${req.scenarioName}__${req.effectFile.replace(/[\\/]/g, '+')}.txt`
          .replace(/[^\w+.@-]/g, '_');
        try {
          ensureDir(req.compilerOutputDir);
          fs.writeFileSync(path.join(req.compilerOutputDir, slug),
            `# reshadefx ${cfg.fxcPath}\n# args: ${args.join(' ')}\n# exit: ${exitCode} durationMs: ${durationMs} at ${timestamp()}\n${raw}`);
        } catch { /* artifact write failures must not break the run */ }
      }
      cleanupProfile();
      resolve({
        target: req.targetName,
        effect: req.effectFile,
        scenario: req.scenarioName,
        ok: exitCode === 0 && !diagnostics.some((d) => d.severity === 'error'),
        exitCode,
        durationMs,
        diagnostics,
        backend: req.target.backend,
        ...(peakRssBytes ? { peakRssBytes } : {}),
        ...(peakCommitBytes ? { peakCommitBytes } : {}),
      });
    };

    const launch = (executable: string, executableArgs: string[], usingProfiler: boolean): void => {
      const child = execFile(executable, executableArgs, {
        timeout: req.timeoutMs, maxBuffer: 64 * 1024 * 1024, encoding: 'buffer', windowsHide: true,
      }, (err, _stdout, stderr) => {
        const exitCode = err && typeof (err as { code?: number }).code === 'number' ? (err as unknown as { code: number }).code : err ? 1 : 0;
        const raw = stderr ? stderr.toString('utf8') : '';
        if (usingProfiler && exitCode === 78 && raw.includes('HARNESS_PROFILE_UNAVAILABLE')) {
          // A restricted CI/IDE Job Object may reject nesting. Retry the real
          // compiler directly; with no wrapper, execFile owns timeout/kill.
          launch(cfg.fxcPath, args, false);
          return;
        }
        if (process.platform === 'linux' && child.pid) {
          const finalSample = readLinuxPeakRss(child.pid);
          if (finalSample) peakRssBytes = Math.max(peakRssBytes ?? 0, finalSample);
        } else if (process.platform === 'win32' && usingProfiler && windowsProfileFile) {
          peakRssBytes = readWindowsPeakRss(windowsProfileFile);
          peakCommitBytes = readWindowsPeakCommit(windowsProfileFile);
        }
        finish(err, stderr, peakRssBytes, peakCommitBytes);
      });

      // Linux VmHWM is kernel-maintained and sampled while the child is alive.
      // Very short-lived compiles can be missed; the scheduler retains its
      // conservative worker floor whenever a sample is unavailable.
      sampleTimer = process.platform === 'linux' && child.pid
        ? setInterval(() => {
          const sample = readLinuxPeakRss(child.pid!);
          if (sample) peakRssBytes = Math.max(peakRssBytes ?? 0, sample);
        }, 2)
        : undefined;
      sampleTimer?.unref();
    };

    let sampleTimer: NodeJS.Timeout | undefined;
    let peakRssBytes: number | undefined;
    let peakCommitBytes: number | undefined;
    launch(command, commandArgs, Boolean(windowsProfileFile));
  });
}

/** Default scenario (config runtimeDefaults + scenario overrides). */
export function defaultScenario(cfg: ResolvedConfig, overrides?: Partial<RuntimeScenario>): RuntimeScenario {
  return { ...cfg.config.runtimeDefaults, ...overrides };
}

/**
 * Preprocess a single effect file with the vendored ReShade FX compiler and
 * return the preprocessed unit text (or null on failure). This is the ground
 * truth after full macro expansion: macro-generated declarations (e.g.
 * `TEXTURE_SRC(name, "file.png")` helper macros) become ordinary declarations
 * that the structural scanner can see.
 */
export function preprocessEffectFile(cfg: ResolvedConfig, effectAbs: string, includeDirs: string[], scenario: RuntimeScenario, outFile: string): Promise<string | null> {
  const args: string[] = [
    '--reshade-version', String(scenario.reshadeVersion),
    '--renderer', '0x' + scenario.renderer.toString(16),
    '--color-space', String(scenario.colorSpace),
    '--color-format', String(scenario.colorFormat),
    '--color-bit-depth', String(scenario.colorBitDepth),
    '--width', String(scenario.bufferWidth),
    '--height', String(scenario.bufferHeight),
  ];
  for (const inc of includeDirs) args.push('-I', inc);
  ensureDir(path.dirname(outFile));
  args.push('-P', outFile);
  for (const [k, v] of Object.entries(scenario.defines ?? {})) args.push('-D', `${k}=${v}`);
  args.push(effectAbs);
  return new Promise((resolve) => {
    execFile(cfg.fxcPath, args, { timeout: 60_000, maxBuffer: 64 * 1024 * 1024 }, (err) => {
      if (err || !isFile(outFile)) resolve(null);
      else resolve(readFileText(outFile));
    });
  });
}

/** Enumerate scenarios for a stress config entry, returning concrete RuntimeScenarios keyed by name. */
export function scenariosFromStress(cfg: ResolvedConfig, stress: StressConfig): { name: string; scenario: RuntimeScenario }[] {
  const out: { name: string; scenario: RuntimeScenario }[] = [];
  for (const [name, sc] of Object.entries(stress.scenarios)) {
    const base = cfg.config.runtimeDefaults;
    if (sc.kind === 'defines') {
      for (const d of sc.defines ?? []) {
        out.push({ name: `${name}[${Object.entries(d).map(([k, v]) => `${k}=${v}`).join(',')}]`, scenario: { ...base, defines: d } });
      }
    } else if (sc.kind === 'colorspace') {
      for (const v of sc.values ?? []) {
        const cs = cfg.targets.colorSpaceScenarios[String(v)];
        if (!cs) continue;
        out.push({ name: `${name}[${v}]`, scenario: { ...base, colorSpace: cs.colorSpace, colorFormat: cs.colorFormat, colorBitDepth: cs.colorBitDepth } });
      }
    } else if (sc.kind === 'buffer') {
      for (const v of (sc.values ?? []) as { width: number; height: number }[]) {
        out.push({ name: `${name}[${v.width}x${v.height}]`, scenario: { ...base, bufferWidth: v.width, bufferHeight: v.height } });
      }
    } else if (sc.kind === 'version') {
      for (const v of (sc.values ?? []) as number[]) {
        out.push({ name: `${name}[${v}]`, scenario: { ...base, reshadeVersion: v } });
      }
    } else if (sc.kind === 'flags') {
      for (const v of (sc.values ?? []) as Partial<RuntimeScenario>[]) {
        out.push({ name: `${name}[${Object.entries(v).map(([k, x]) => `${k}=${x}`).join(',')}]`, scenario: { ...base, ...v } });
      }
    } else if (sc.kind === 'repeat') {
      for (let i = 0; i < (sc.repeats ?? 2); i++) {
        out.push({ name: `${name}[${i}]`, scenario: { ...base } });
      }
    }
  }
  return out;
}

/**
 * Does this diagnostic look like an intentional minimum-ReShade-version
 * `#error` guard raised by the effect itself? Preprocessor-only, and the
 * message must mention ReShade together with a version/outdated/required
 * wording. Deliberately narrow: an unrelated `#error` never classifies.
 */
export function isVersionGuardDiagnostic(d: Diagnostic): boolean {
  return d.severity === 'error'
    && (d.code ?? '') === 'preprocessor'
    && /reshade/i.test(d.message)
    && /version|outdated|too old|update|required/i.test(d.message);
}

/**
 * Deterministic classification for `reshade-version-range` stress
 * permutations: an effect that failed a version permutation *solely* because
 * of its own declared minimum-ReShade-version `#error` guard, while the same
 * effect compiles cleanly under the default ReShade version, is an expected
 * outcome (the shader honestly refuses to run on older ReShade versions), not
 * a regression. Recorded as a skip in the stress result — never silently.
 */
export function isExpectedVersionGuardSkip(
  run: Pick<CompileRun, 'ok' | 'diagnostics'>,
  compiledOkAtDefaultVersion: boolean,
  isVersionRangeScenario: boolean,
): boolean {
  // The effect must compile cleanly at the default version (proving the
  // failure is caused by the older-version permutation, not by the effect),
  // and the scenario must actually override the ReShade version.
  if (!isVersionRangeScenario || !compiledOkAtDefaultVersion) return false;
  if (run.ok) return false;
  const errs = run.diagnostics.filter((d) => d.severity === 'error');
  if (errs.length === 0) return false;
  return errs.every(isVersionGuardDiagnostic);
}
