/**
 * Harness CLI entry point. Parses arguments, dispatches commands, enforces
 * the exit code contract, and optionally prints machine-readable JSON.
 */
import * as path from 'node:path';
import { loadConfigs, type ResolvedConfig } from './config.ts';
import { Logger } from './log.ts';
import { EXIT_ENVIRONMENT, EXIT_FAILURES, EXIT_INTERNAL, EXIT_OK, EXIT_USAGE } from './types.ts';
import type { GlobalOptions } from './commands.ts';
import {
  cmdBackup, cmdCheckCollisions, cmdClean, cmdDoctor, cmdList, cmdPromote, cmdReport, cmdVersion, recordCompletedRun, runPipeline, harnessRelativePath,
} from './commands.ts';
import { discoverGroups } from './sandbox.ts';
import { runSelfTests } from './selftest.ts';
import { isFile } from './util.ts';
import { CodebaseBehindError } from './version.ts';
import { cmdUpdateDeps, maybeAutoUpdate } from './updatedeps.ts';
import { EnvironmentError, UsageError } from './errors.ts';

/** Usage problem (exit code 2), not an internal failure — defined in errors.ts. */
const USAGE = `ReShade Shader Harness — test, validate, optimize and harden shader groups

Usage:
  harness <command> [args] [options]

Commands:
  list                       List discoverable shader groups
  prepare <group>            Copy a group + dependencies into an isolated sandbox
  check-collisions           Codebase-wide cross-effect texture collision check
                             (simulates the ReShade runtime's same-name texture merge)
  validate <group>           Compile matrix + dependency + static analysis (fast gate check)
  test <group>               validate + regression goldens (+ --with-stress)
  stress <group>             Permutation stress (defines, color spaces, resolutions, versions)
  benchmark <group>          Static perf model + baseline comparison (+ external frametime ingest)
  report <group>             Regenerate the Markdown/JSON report from the latest run
  promote <group>            Build a review package for promoting sandbox changes [--apply to integrate]
  version [sync]             Version-marker status + codebase freshness check [re-align after restore]
  backup [restore|<group>]   Create a compact backup or a group-scoped one
                             [--with-gpu adds optional lavapipe/Vulkan and
                             GLSL/SPIR-V tools; 'restore' restores latest]
  doctor                     Environment and toolchain capability report
  selftest                   Run the harness self-test suite (validates the harness itself)
  clean [--all|--obsolete]   Clean sandbox working/output dirs [--all also clears
                             reports/artifacts; --obsolete prunes only state beyond
                             its retention (old sandbox runs, report history, caches)]
  update-deps [--check]      Update the vendored ReShade FX compiler to the latest
                             upstream release (auto-applied by runs by default)

Options:
  --config <path>            Config file (default: config/harness.config.json)
  --json                     Print machine-readable JSON result to stdout
  --strict                   Escalate warnings and informational target failures to failures
  --run-id <id>              Use/label a specific run id (reuses an existing sandbox)
  --target <name>            Restrict compile matrix to specific target(s) (repeatable)
  --color-space <name>       Visual comparison color space: srgb | scrgb | hlg
  --define K=V / -D K[=V]    Extra preprocessor define for the compile (repeatable;
                             bare -D KEY defines KEY=1)
  --tolerance <json>         JSON override for visual tolerances, e.g.
                             '{"pixelTolerance":0.004,"perceptualDerivativeMeanLimit":0.02}'
  --scenario <name>          Restrict stress to specific scenario(s) (repeatable)
  --with-stress              test only: include the configured stress scenario matrix
  --allowlist <path>         Warnings allowlist file (default: config/warnings-allowlist.json)
  --timeout <ms>             Per-compile timeout (default: 120000)
  --concurrency <n>          Parallel compiles (default: 8)
  --force                    Force promotion past failed gates (records a waiver)
  --apply                    Apply the promotion patch to production after gates pass
  --with-gpu                 backup only: include optional GPU runtime/toolchain
  --verbose                  Debug logging
  --quiet                    Only errors on console (logs still written)
  --no-color                 Disable ANSI colors
  -h, --help                 This help

Version marker & backups (see docs/VERSIONING-AND-BACKUPS.md):
  Every completed harness test/tool execution replaces the 0-byte version-N
  marker at the codebase root with version-(N+1). Sandbox preparation and
  promotion refuse to run while the marker is older than the most recent
  backup archive (reverted codebase — restore it first with: harness backup
  restore, then: harness version sync).

Exit codes: 0 = pass, 1 = failures, 2 = usage error, 3 = environment missing, 4 = internal error`;

function parseArgs(argv: string[]): { command: string; positional: string[]; opts: GlobalOptions; help: boolean; cleanAll: boolean; cleanObsolete: boolean; usedOptions: Set<string> } {
  const opts: GlobalOptions = {
    json: false, strict: false, verbose: false, quiet: false, noColor: false,
    defines: {}, force: false, apply: false, timeoutMs: 120_000, concurrency: 8, checkOnly: false, includeGpuRuntime: false,
  };
  const positional: string[] = [];
  // Explicitly supplied command-scoped options (drives the no-effect warnings;
  // global toggles like --verbose/--quiet are deliberately untracked).
  const usedOptions = new Set<string>();
  let command = '';
  let help = false;
  let cleanAll = false;
  let cleanObsolete = false;
  let targets: string[] = [];
  let colorSpaces: string[] = [];
  let scenarios: string[] = [];

  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    const next = (): string => {
      if (i + 1 >= argv.length) throw new Error(`missing value for ${a}`);
      return argv[++i];
    };
    if (a === '-h' || a === '--help') help = true;
    else if (a === '--json') { opts.json = true; usedOptions.add('json'); }
    else if (a === '--strict') { opts.strict = true; usedOptions.add('strict'); }
    else if (a === '--verbose') opts.verbose = true;
    else if (a === '--quiet') opts.quiet = true;
    else if (a === '--no-color') opts.noColor = true;
    else if (a === '--force') { opts.force = true; usedOptions.add('force'); }
    else if (a === '--apply') { opts.apply = true; usedOptions.add('apply'); }
    else if (a === '--check') { opts.checkOnly = true; usedOptions.add('checkOnly'); }
    else if (a === '--with-gpu') { opts.includeGpuRuntime = true; usedOptions.add('includeGpuRuntime'); }
    else if (a === '--with-stress') { opts.includeStress = true; usedOptions.add('includeStress'); }
    else if (a === '--all') { cleanAll = true; usedOptions.add('all'); }
    else if (a === '--obsolete') { cleanObsolete = true; usedOptions.add('obsolete'); }
    else if (a === '--config') opts.config = next();
    else if (a === '--run-id') opts.runId = next();
    else if (a === '--target') { targets.push(next()); usedOptions.add('targets'); }
    else if (a === '--color-space') { colorSpaces.push(next()); usedOptions.add('colorSpaces'); }
    else if (a === '--scenario') { scenarios.push(next()); usedOptions.add('scenario'); }
    else if (a === '--allowlist') { opts.allowlistPath = next(); usedOptions.add('allowlistPath'); }
    else if (a === '--tolerance') {
      const raw = next();
      try {
        JSON.parse(raw);
      } catch {
        throw new UsageError(`--tolerance must be a JSON object like '{"pixelTolerance":0.004,"maxDeltaTolerance":0.02,"psnrFloor":42,"percentOverToleranceLimit":0.001}'`);
      }
      opts.tolerance = raw;
      usedOptions.add('tolerance');
    }
    else if (a === '--timeout') {
      const raw = next();
      const n = Number(raw);
      // Reject non-integer spellings explicitly: parseInt('2.5') would
      // silently truncate to 2 and kill every compile after 2 ms.
      if (!Number.isInteger(n) || n <= 0)
        throw new UsageError(`--timeout requires a positive integer number of milliseconds (got '${raw}')`);
      opts.timeoutMs = n;
      usedOptions.add('timeoutMs');
    }
    else if (a === '--concurrency') {
      const raw = next();
      const n = Number(raw);
      if (!Number.isInteger(n) || n <= 0)
        throw new UsageError(`--concurrency requires a positive integer (got '${raw}')`);
      opts.concurrency = n;
      usedOptions.add('concurrency');
    }
    else if (a === '--define' || a === '-D') {
      const kv = next();
      const eq = kv.indexOf('=');
      if (eq < 0) {
        if (kv === '') throw new UsageError(`-D requires a non-empty key (got '${a} ${kv}')`);
        opts.defines[kv] = '1';
      } else {
        const key = kv.slice(0, eq);
        // An empty KEY is always a mistake ('-D =V'); an empty VALUE is
        // legitimate (defines KEY to the empty string).
        if (key === '') throw new UsageError(`-D requires a non-empty key before '=' (got '${a} ${kv}')`);
        opts.defines[key] = kv.slice(eq + 1);
      }
      usedOptions.add('defines');
    } else if (a.startsWith('-')) {
      throw new Error(`unknown option: ${a}`);
    } else {
      if (command === '') command = a;
      else positional.push(a);
    }
  }
  opts.targets = targets.length > 0 ? targets : undefined;
  opts.colorSpaces = colorSpaces.length > 0 ? colorSpaces : undefined;
  opts.scenario = scenarios.length > 0 ? scenarios : undefined;
  return { command, positional, opts, help, cleanAll, cleanObsolete, usedOptions };
}

function findGroup(cfg: ResolvedConfig, name: string) {
  const groups = discoverGroups(cfg);
  const hit = groups.find((g) => g.name.toLowerCase() === name.toLowerCase());
  if (!hit) {
    throw new UsageError(`unknown shader group '${name}' (known: ${groups.map((g) => g.name).join(', ')})`);
  }
  return hit;
}

/** Commands whose completed execution is recorded in the version marker
 *  (docs/VERSIONING-AND-BACKUPS.md). `version` and `backup` manage or inspect
 *  the marker itself and therefore never advance it; everything else counts
 *  as a harness test/tool execution. */
const RECORDED_COMMANDS = new Set([
  'list', 'prepare', 'validate', 'test', 'stress', 'benchmark', 'report', 'promote', 'selftest', 'clean', 'doctor', 'check-collisions', 'update-deps',
]);

/** Commands that trigger the throttled dependency auto-update check before
 *  doing their own work (see updatedeps.ts; config autoUpdate.enabled).
 *  update-deps is excluded: it runs its own explicit check/apply flow. */
const AUTO_UPDATE_COMMANDS = new Set([
  'prepare', 'validate', 'test', 'stress', 'benchmark', 'selftest', 'doctor',
]);

/** Every dispatchable command (RECORDED_COMMANDS plus the two that manage
 *  the marker itself). Used for the pre-logger unknown-command abort. */
const KNOWN_COMMANDS = new Set([...RECORDED_COMMANDS, 'version', 'backup']);

/** Command-scoped options: which parsed custom options each command actually
 *  consumes. An explicitly supplied option outside this set is warned about
 *  (never silently dropped) — parseArgs records presence in `usedOptions`. */
const COMMAND_OPTIONS: Record<string, readonly string[]> = {
  prepare: ['defines'],
  validate: ['targets', 'defines', 'strict', 'timeoutMs', 'concurrency', 'allowlistPath'],
  test: ['targets', 'defines', 'strict', 'timeoutMs', 'concurrency', 'allowlistPath', 'colorSpaces', 'tolerance', 'includeStress'],
  stress: ['targets', 'defines', 'strict', 'timeoutMs', 'concurrency', 'allowlistPath', 'scenario'],
  benchmark: ['targets', 'defines', 'strict', 'timeoutMs', 'concurrency', 'allowlistPath', 'colorSpaces', 'tolerance'],
  promote: ['force', 'apply'],
  'update-deps': ['checkOnly'],
  clean: ['all', 'obsolete'],
  backup: ['includeGpuRuntime'],
};

/** Human-facing flag spellings for the command-scoped option warnings. */
const OPTION_FLAGS: Record<string, string> = {
  targets: '--target',
  colorSpaces: '--color-space',
  scenario: '--scenario',
  tolerance: '--tolerance',
  allowlistPath: '--allowlist',
  timeoutMs: '--timeout',
  concurrency: '--concurrency',
  force: '--force',
  apply: '--apply',
  defines: '-D/--define',
  strict: '--strict',
  checkOnly: '--check',
  all: '--all',
  obsolete: '--obsolete',
  includeGpuRuntime: '--with-gpu',
  includeStress: '--with-stress',
};

export async function main(argv: string[]): Promise<number> {
  let parsed: ReturnType<typeof parseArgs>;
  try {
    parsed = parseArgs(argv);
  } catch (err) {
    process.stderr.write(`error: ${(err as Error).message}\n\n${USAGE}\n`);
    return EXIT_USAGE;
  }
  const { command, positional, opts, help, cleanAll, cleanObsolete, usedOptions } = parsed;
  if (help || (command === '' && positional.length === 0)) {
    process.stdout.write(USAGE + '\n');
    return command === '' && !help ? EXIT_USAGE : EXIT_OK;
  }
  // Unknown commands abort BEFORE any logger/config side effect: the former
  // order created the artifacts/logs JSONL file (and its directory) for a run
  // that never executed anything.
  if (!KNOWN_COMMANDS.has(command)) {
    process.stderr.write(`error: unknown command '${command}'\n\n${USAGE}\n`);
    return EXIT_USAGE;
  }

  let cfg: ResolvedConfig;
  try {
    cfg = loadConfigs(opts.config);
  } catch (err) {
    // A missing/malformed explicitly-requested config is a caller mistake
    // (usage, exit 2); any other load failure is an internal failure.
    if (err instanceof UsageError) {
      process.stderr.write(`error: ${err.message}\n`);
      return EXIT_USAGE;
    }
    process.stderr.write(`error: failed to load configuration: ${(err as Error).message}\n`);
    return EXIT_INTERNAL;
  }

  const logger = new Logger(path.join(cfg.artifactsDir, 'logs'), opts.runId ?? `cmd_${command}_${Date.now()}`);
  logger.quiet = opts.quiet;
  logger.verbose = opts.verbose;
  logger.noColor = opts.noColor;
  logger.jsonMode = opts.json === true;
  // Command-scoped options parsed globally: warn instead of silently ignoring
  // them where they have no effect (they remain documented per command).
  const allowedOptions = COMMAND_OPTIONS[command] ?? [];
  for (const key of Object.keys(OPTION_FLAGS)) {
    if (usedOptions.has(key) && !allowedOptions.includes(key))
      logger.warn(`${OPTION_FLAGS[key]} is not used by '${command}'; ignored`);
  }

  let code = EXIT_INTERNAL;
  let extra: Record<string, unknown> | undefined;
  try {
    // Dependency auto-update: throttled (default once per 24h) network check;
    // applies + rebuilds the vendored compiler when a newer upstream release
    // exists, so harness runs always verify against the latest ReShade.
    if (AUTO_UPDATE_COMMANDS.has(command)) {
      maybeAutoUpdate(cfg, logger);
    }
    switch (command) {
      case 'list': {
        code = cmdList(cfg, logger);
        break;
      }
      case 'doctor': {
        code = cmdDoctor(cfg, logger);
        break;
      }
      case 'check-collisions': {
        if (positional.length > 0) {
          throw new UsageError(`check-collisions takes no arguments (got '${positional[0]}')`);
        }
        code = await cmdCheckCollisions(cfg, logger, { runId: opts.runId });
        break;
      }
      case 'selftest': {
        code = await runSelfTests(cfg, logger, positional[0]);
        break;
      }
      case 'clean': {
        if (cleanAll && cleanObsolete) {
          throw new UsageError('--all and --obsolete are mutually exclusive (choose one cleanup mode)');
        }
        code = cmdClean(cfg, logger, cleanAll, cleanObsolete);
        break;
      }
      case 'update-deps': {
        if (positional.length > 0) {
          throw new UsageError(`unknown update-deps argument '${positional[0]}' (expected: none or '--check')`);
        }
        code = cmdUpdateDeps(cfg, logger, opts.checkOnly === true);
        break;
      }
      case 'version': {
        if (positional.length > 0 && positional[0] !== 'sync') {
          throw new UsageError(`unknown version argument '${positional[0]}' (expected: none or 'sync')`);
        }
        code = cmdVersion(cfg, logger, positional[0] === 'sync');
        break;
      }
      case 'backup': {
        // [] | ['restore'] | ['restore', <group>] | [<group>]
        // --with-gpu is a parsed command option and only affects creation.
        if (positional.length === 0) {
          code = await cmdBackup(cfg, logger, { includeGpuRuntime: opts.includeGpuRuntime });
        } else if (positional[0] === 'restore') {
          if (opts.includeGpuRuntime) throw new UsageError('--with-gpu applies only when creating a backup, not restoring one');
          if (positional.length > 2) {
            throw new UsageError(`unknown backup argument '${positional[2]}' (expected: none, 'restore', 'restore <group>' or '<group>')`);
          }
          const group = positional[1] ? findGroup(cfg, positional[1]) : undefined;
          code = await cmdBackup(cfg, logger, { restore: true, group });
        } else if (positional.length === 1) {
          const group = findGroup(cfg, positional[0]);
          code = await cmdBackup(cfg, logger, { group, includeGpuRuntime: opts.includeGpuRuntime });
        } else {
          throw new UsageError(`unknown backup argument '${positional[1]}' (expected: none, 'restore', 'restore <group>' or '<group>')`);
        }
        break;
      }
      case 'prepare': {
        const group = findGroup(cfg, positional[0] ?? '');
        const { prepareSandbox } = await import('./sandbox.ts');
        const sandbox = await prepareSandbox(cfg, group, opts.runId, { defines: opts.defines });
        logger.info(`Sandbox '${sandbox.runId}' prepared for group '${group.name}' at ${sandbox.root}`);
        logger.info(`  effects: ${sandbox.manifest.effects.length}, includes: ${sandbox.manifest.includes.length}, textures: ${sandbox.manifest.textures.length}`);
        if (sandbox.manifest.missingIncludes.length > 0) logger.warn(`  missing includes: ${sandbox.manifest.missingIncludes.join('; ')}`);
        if (sandbox.manifest.missingTextures.length > 0) logger.warn(`  missing textures: ${sandbox.manifest.missingTextures.join('; ')}`);
        code = sandbox.manifest.missingIncludes.length + sandbox.manifest.missingTextures.length > 0 ? EXIT_FAILURES : EXIT_OK;
        break;
      }
      case 'validate':
      case 'test':
      case 'stress':
      case 'benchmark': {
        const group = findGroup(cfg, positional[0] ?? '');
        const result = await runPipeline(cfg, logger, group, opts, {
          command,
          goldens: command === 'test',
          stress: command === 'stress' || (command === 'test' && opts.includeStress === true),
          benchmark: command === 'benchmark' || command === 'test',
          visual: command === 'test' || command === 'benchmark',
          permutations: command === 'validate' || command === 'test',
        });
        code = result.exitCode;
        // The report location in machine output is Harness-root-relative so it
        // stays reproducible across machines (see harnessRelativePath).
        extra = { runId: result.runId, overall: result.overall, report: result.reportPaths ? harnessRelativePath(cfg, result.reportPaths.latestJson) : undefined };
        break;
      }
      case 'report': {
        const group = findGroup(cfg, positional[0] ?? '');
        code = cmdReport(cfg, logger, group);
        break;
      }
      case 'promote': {
        const group = findGroup(cfg, positional[0] ?? '');
        code = await cmdPromote(cfg, logger, group, opts);
        break;
      }
      default:
        process.stderr.write(`error: unknown command '${command}'\n\n${USAGE}\n`);
        return EXIT_USAGE;
    }
  } catch (err) {
    if (err instanceof UsageError) {
      process.stderr.write(`error: ${err.message}\n`);
      return finish(logger, EXIT_USAGE, opts);
    }
    // A reverted codebase (marker behind the newest backup) is an environment
    // problem, not an internal failure: report the precise restore workflow
    // and exit 3 so automation can distinguish it.
    if (err instanceof CodebaseBehindError) {
      logger.error(err.message);
      return finish(logger, EXIT_ENVIRONMENT, opts);
    }
    // A broken environment the caller must fix outside the harness (e.g. a
    // corrupt backup archive): environment-class exit, not an internal error.
    if (err instanceof EnvironmentError) {
      logger.error(err.message);
      return finish(logger, EXIT_ENVIRONMENT, opts);
    }
    logger.error(`internal error: ${(err as Error).message}`);
    if (opts.verbose) logger.error((err as Error).stack ?? '');
    return finish(logger, EXIT_INTERNAL, opts, { error: (err as Error).message });
  }

  // Version marker: record every completed harness test/tool execution
  // (exit 0 = success, exit 1 = the tool ran and found failures — both count;
  // pre-work aborts with usage/environment/internal errors do not).
  if (RECORDED_COMMANDS.has(command) && (code === EXIT_OK || code === EXIT_FAILURES)) {
    recordCompletedRun(cfg, logger);
  }
  return finish(logger, code, opts, extra);
}

function finish(logger: Logger, code: number, opts: GlobalOptions, extra?: Record<string, unknown>): Promise<number> {
  if (opts.json) {
    process.stdout.write(JSON.stringify({ exitCode: code, ...(extra ?? {}) }, null, 2) + '\n');
  }
  // Await the JSONL flush so short-lived commands never leave empty logs.
  return logger.close().then(() => code);
}
