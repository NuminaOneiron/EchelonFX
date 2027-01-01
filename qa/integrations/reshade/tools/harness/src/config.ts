/**
 * Configuration loading and resolution. All paths are resolved relative to the
 * ReShade integration root directory (the parent of tools/harness).
 */
import * as path from 'node:path';
import * as fs from 'node:fs';
import { fileURLToPath } from 'node:url';
import { exists, isDir, readJson } from './util.ts';
import { resolveTool, toolName } from './platform.ts';
import { UsageError } from './errors.ts';
import type { HarnessConfig, StressConfig, TargetsConfig } from './types.ts';

export interface ResolvedConfig {
  root: string;            // qa/integrations/reshade/
  harnessConfigPath: string;
  config: HarnessConfig;
  targets: TargetsConfig;
  stress: StressConfig;
  perfThresholds: PerfThresholds;
  allowlist: AllowlistConfig;

  // Resolved absolute paths
  /** Root of the codebase (parent of Shaders/ = parent of qa/integrations/reshade/); home of
   *  the version-N marker file and, on non-sandbox systems, Backups/. */
  codebaseRoot: string;
  shadersRoot: string;
  texturesRoot: string;
  sandboxDir: string;
  reportsDir: string;
  artifactsDir: string;
  fixturesDir: string;
  /** Directory holding header-harness fixture effects (per group subdirectory). */
  headerHarnessRoot: string;
  fxcPath: string;

  // Derived search paths (faithful to ReShade runtime emulation used for the
  // tree verification: shaders root + every subdirectory, recursively, case
  // insensitive order; plus the effect file's own directory at compile time).
  effectSearchPaths: string[];
  textureSearchPaths: string[];
}

export interface PerfThresholds {
  staticMetrics: Record<string, { maxRegressionPercent?: number; maxAbsoluteDelta?: number }>;
  externalTiming: { framerateRegressionPercent: number; minSamplesForDecision: number; warmupSamples: number; description?: string };
  compileTime: { maxRegressionPercent: number; /** Regression only fails when the absolute delta also reaches this floor (ms); tolerates machine-load jitter. */ absoluteFloorMs?: number; description?: string };
  /** Median-of-matrix compile time (robust to per-compile jitter; research
   *  report §15 statistics). Optional: absent = metric reported, not gated. */
  compileTimeMedian?: { maxRegressionPercent: number; absoluteFloorMs?: number; description?: string };
}

/** The quality gates are implemented in gates.ts (the single source of truth
 *  for status logic); config/quality-gates.json is the descriptive catalog
 *  they are documented against. It is intentionally NOT loaded at runtime:
 *  a loaded-but-unread copy would silently drift from the enforced logic. */
export interface AllowlistEntry {
  group: string;
  file: string;
  rule: string;
  contextHash?: string;
  reason: string;
}

export interface AllowlistConfig {
  description?: string;
  entries: AllowlistEntry[];
}

function findHarnessRoot(): string {
  // src/ -> tools/harness/src, so root is three levels up. Also robust when
  // invoked through symlinks by probing for config/harness.config.json.
  const candidate = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..', '..');
  if (exists(path.join(candidate, 'config', 'harness.config.json'))) return candidate;
  let dir = process.cwd();
  while (true) {
    if (exists(path.join(dir, 'config', 'harness.config.json'))) return dir;
    const parent = path.dirname(dir);
    if (parent === dir) return candidate;
    dir = parent;
  }
}

export function resolvePaths(base: string, cfg: HarnessConfig): { shadersRoot: string; texturesRoot: string; sandboxDir: string; reportsDir: string; artifactsDir: string; fixturesDir: string; headerHarnessRoot: string } {
  const p = (rel: string) => path.resolve(base, rel);
  return {
    shadersRoot: p(cfg.paths.shadersRoot),
    texturesRoot: p(cfg.paths.texturesRoot),
    sandboxDir: p(cfg.paths.sandbox),
    reportsDir: p(cfg.paths.reports),
    artifactsDir: p(cfg.paths.artifacts),
    fixturesDir: p(cfg.paths.fixtures),
    headerHarnessRoot: p(cfg.paths.headerHarnessRoot ?? 'fixtures/header-harnesses'),
  };
}

export function loadConfigs(configPath?: string): ResolvedConfig {
  const root = findHarnessRoot();
  // An explicitly requested config must exist and parse — silently falling
  // back to the default would validate against unintended settings, and a
  // malformed caller-supplied file is a caller mistake (usage error, exit 2),
  // not an internal failure.
  if (configPath && !exists(configPath))
    throw new UsageError(`config file not found: ${configPath}`);
  const harnessConfigPath = configPath ? path.resolve(configPath) : path.join(root, 'config', 'harness.config.json');
  let config: HarnessConfig;
  if (configPath) {
    try {
      config = readJson<HarnessConfig>(harnessConfigPath);
    } catch (err) {
      throw new UsageError(`malformed config file: ${configPath} (${(err as Error).message})`);
    }
  } else {
    config = readJson<HarnessConfig>(harnessConfigPath);
  }
  // Minimal required-key validation: resolvePaths dereferences paths.*
  // directly, so a missing section must fail as a usage error (exit 2) here
  // instead of surfacing as a raw TypeError (exit 4) deeper in the run.
  const requiredPathKeys = ['shadersRoot', 'texturesRoot', 'sandbox', 'reports', 'artifacts', 'fixtures'] as const;
  const missingPathKeys = requiredPathKeys.filter((k) => typeof config?.paths?.[k] !== 'string');
  if (missingPathKeys.length > 0)
    throw new UsageError(`config file is missing required paths entries: ${missingPathKeys.join(', ')} (${harnessConfigPath})`);
  const cfgRoot = path.dirname(harnessConfigPath) === path.join(root, 'config') ? root : path.dirname(path.dirname(harnessConfigPath));

  const targets = readJson<TargetsConfig>(path.join(cfgRoot, 'config', 'targets.json'));
  const stress = readJson<StressConfig>(path.join(cfgRoot, 'config', 'stress-scenarios.json'));
  const perfThresholds = readJson<PerfThresholds>(path.join(cfgRoot, 'config', 'perf-thresholds.json'));
  const allowlist = readJson<AllowlistConfig>(path.join(cfgRoot, 'config', 'warnings-allowlist.json'));

  const paths = resolvePaths(cfgRoot, config);
  // The codebase root is the directory that contains Shaders/ and Textures/.
  const codebaseRoot = path.dirname(paths.shadersRoot);
  const fxcName = toolName('reshade-fxc');
  const fxcPath = config.paths.reshadeFxc
    ? path.resolve(cfgRoot, config.paths.reshadeFxc)
    : (resolveTool(cfgRoot, 'reshade-fxc') ?? path.join(cfgRoot, 'tools', 'bin', fxcName));

  const rc: ResolvedConfig = {
    root: cfgRoot,
    harnessConfigPath,
    config,
    targets,
    stress,
    perfThresholds,
    allowlist,
    codebaseRoot,
    ...paths,
    fxcPath,
    effectSearchPaths: [],
    textureSearchPaths: [],
  };

  // ReShade-style recursive search paths (case-insensitive sort order mirrors
  // the check environment the shader tree was verified under).
  const collectDirs = (base: string): string[] => {
    if (!isDir(base)) return [];
    const dirs: string[] = [base];
    const visit = (dir: string) => {
      let entries: fs.Dirent[] = [];
      try {
        entries = fs.readdirSync(dir, { withFileTypes: true });
      } catch {
        return;
      }
      for (const e of entries) {
        if (e.isDirectory()) {
          const full = path.join(dir, e.name);
          dirs.push(full);
          visit(full);
        }
      }
    };
    visit(base);
    return dirs.sort((a, b) => a.toLowerCase().localeCompare(b.toLowerCase()));
  };
  rc.effectSearchPaths = collectDirs(rc.shadersRoot);
  rc.textureSearchPaths = collectDirs(rc.texturesRoot);

  return rc;
}
