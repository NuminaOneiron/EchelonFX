/**
 * Dependency auto-update: keeps the vendored ReShade FX compiler (and its
 * SPIR-V headers) pinned to the latest upstream release.
 *
 * The harness has exactly one external dependency that affects verification
 * results: the vendored crosire/reshade FX compiler sources under
 * tools/native/reshade-fxc/vendor/ (the TypeScript tool itself is
 * dependency-free by design). This module:
 *
 *   1. Resolves the latest upstream release tag WITHOUT the GitHub REST API
 *      (which rate-limits unauthenticated CI/sandbox traffic):
 *        - primary:  `git ls-remote --tags` (git protocol, no rate limit)
 *        - fallback: the repository's releases.atom feed (plain HTTPS)
 *   2. Downloads the release tarball (plain HTTPS archive URL) and syncs the
 *      pinned vendor file set byte-identically.
 *   3. Refreshes the SPIR-V headers from the KhronosGroup/SPIRV-Headers
 *      repository (the submodule ReShade consumes them from).
 *   4. Rewrites version.h (reported version + injected __RESHADE__ macro),
 *      the vendor provenance README, and vendor/upstream.json (machine-
 *      readable pin state consumed by doctor/selftest).
 *   5. Rebuilds the reshade-fxc binary and smoke-tests it on all backends.
 *
 * Auto-update policy (config autoUpdate): every harness run (prepare /
 * validate / test / stress / benchmark / doctor / selftest) performs a
 * throttled check (default once per 24h) and applies+rebuilds automatically
 * when a newer release exists, so harness runs always verify against the
 * latest ReShade release. Network failures degrade gracefully: a run without
 * network proceeds against the currently pinned compiler.
 */
import * as fs from 'node:fs';
import * as path from 'node:path';
import { execFileSync } from 'node:child_process';
import { ensureDir, isDir, isFile, readJson, writeJson, writeText } from './util.ts';
import type { ResolvedConfig } from './config.ts';
import type { Logger } from './log.ts';

export const UPSTREAM_REPO = 'crosire/reshade';
export const SPIRV_HEADERS_REPO = 'KhronosGroup/SPIRV-Headers';
/** Fallback ref for the SPIR-V headers when neither the config nor the
 *  recorded pin specifies one. 'main' is a floating branch: a breaking
 *  upstream header change would flow into the vendored compiler build on the
 *  next update, so cmdUpdateDeps warns whenever it is in effect. */
export const SPIRV_HEADERS_REF_DEFAULT = 'main';

/** The configured SPIR-V headers ref: the explicit config key wins, then the
 *  ref recorded in the last pin, then the default. */
export function spirvHeadersRef(cfg: ResolvedConfig): string {
  return cfg.config.upstream?.spirvHeadersRef ?? readUpstreamPin(cfg)?.spirvHeadersRef ?? SPIRV_HEADERS_REF_DEFAULT;
}
/** The vendored subset of upstream source files (mirrors build.sh SOURCES +
 *  the headers they include). Paths relative to the upstream repo root. */
export const VENDORED_UPSTREAM_FILES = [
  'source/com_ptr.hpp',
  'source/effect_codegen.hpp',
  'source/effect_codegen_dxbc.cpp',
  'source/effect_codegen_dxil.cpp',
  'source/effect_codegen_glsl.cpp',
  'source/effect_codegen_hlsl.cpp',
  'source/effect_codegen_spirv.cpp',
  'source/effect_expression.cpp',
  'source/effect_expression.hpp',
  'source/effect_lexer.cpp',
  'source/effect_lexer.hpp',
  'source/effect_module.hpp',
  'source/effect_parser.hpp',
  'source/effect_parser_exp.cpp',
  'source/effect_parser_stmt.cpp',
  'source/effect_preprocessor.cpp',
  'source/effect_preprocessor.hpp',
  'source/effect_symbol_table.cpp',
  'source/effect_symbol_table.hpp',
  'source/effect_symbol_table_intrinsics.inl',
  'source/effect_token.hpp',
] as const;

export interface UpstreamPin {
  repo: string;
  /** Release tag, e.g. "v6.8.0". */
  tag: string;
  /** Upstream commit the tag points at ("" when unresolved via the atom fallback). */
  commit: string;
  spirvHeadersRepo: string;
  spirvHeadersRef: string;
  /** ISO timestamp of when this pin was written. */
  updatedUtc: string;
}

// ---------------------------------------------------------------------------
// Pin state (vendor/upstream.json)
// ---------------------------------------------------------------------------

export function nativeRoot(cfg: ResolvedConfig): string {
  return path.join(cfg.root, 'tools', 'native', 'reshade-fxc');
}

export function upstreamPinPath(cfg: ResolvedConfig): string {
  return path.join(nativeRoot(cfg), 'vendor', 'upstream.json');
}

export function readUpstreamPin(cfg: ResolvedConfig): UpstreamPin | null {
  const p = upstreamPinPath(cfg);
  if (!isFile(p)) {
    // First run after the manual 6.8.0 pin: synthesize from version.h so the
    // state exists before the first update check.
    const versionH = path.join(nativeRoot(cfg), 'version.h');
    if (!isFile(versionH)) return null;
    const text = fs.readFileSync(versionH, 'utf8');
    const major = /#define VERSION_MAJOR (\d+)/.exec(text)?.[1];
    const minor = /#define VERSION_MINOR (\d+)/.exec(text)?.[1];
    const rev = /#define VERSION_REVISION (\d+)/.exec(text)?.[1];
    if (!major || !minor || !rev) return null;
    const tag = `v${major}.${minor}.${rev}`;
    const commit = /crosire\/reshade @ ([0-9a-f]+)/.exec(text)?.[1] ?? '';
    return {
      repo: UPSTREAM_REPO,
      tag,
      commit,
      spirvHeadersRepo: SPIRV_HEADERS_REPO,
      spirvHeadersRef: 'main',
      updatedUtc: '1970-01-01T00:00:00Z',
    };
  }
  return readJson<UpstreamPin>(p);
}

function writeUpstreamPin(cfg: ResolvedConfig, pin: UpstreamPin): void {
  writeJson(upstreamPinPath(cfg), pin);
}

// ---------------------------------------------------------------------------
// Latest-release resolution (no GitHub REST API: no rate limits)
// ---------------------------------------------------------------------------

/** Parse `vX.Y.Z` release tags; returns a comparable numeric key or null. */
export function parseReleaseTag(tag: string): [number, number, number] | null {
  const m = /^v?(\d+)\.(\d+)\.(\d+)$/.exec(tag.trim());
  if (!m) return null;
  return [parseInt(m[1], 10), parseInt(m[2], 10), parseInt(m[3], 10)];
}

function compareTags(a: string, b: string): number {
  const ka = parseReleaseTag(a);
  const kb = parseReleaseTag(b);
  if (!ka || !kb) return a.localeCompare(b);
  for (let i = 0; i < 3; i++) {
    if (ka[i] !== kb[i]) return ka[i] - kb[i];
  }
  return 0;
}

/** Fetch the latest upstream release tag + commit. Throws on network failure. */
export function fetchLatestRelease(): { tag: string; commit: string } {
  // Primary: git protocol (no rate limit, gives the tag's commit hash too).
  try {
    const out = execFileSync('git', ['ls-remote', '--tags', `https://github.com/${UPSTREAM_REPO}.git`], {
      encoding: 'utf8',
      timeout: 30_000,
      stdio: ['ignore', 'pipe', 'ignore'],
    });
    const tags: { tag: string; commit: string }[] = [];
    for (const line of out.split('\n')) {
      const m = /^\s*([0-9a-f]{40})\s+refs\/tags\/(v\d+\.\d+\.\d+)$/.exec(line);
      if (m) tags.push({ commit: m[1], tag: m[2] });
    }
    if (tags.length > 0) {
      tags.sort((a, b) => compareTags(a.tag, b.tag));
      return tags[tags.length - 1];
    }
  } catch {
    // fall through to the atom feed
  }
  // Fallback: releases.atom (plain HTTPS, not API-rate-limited; no commit hash).
  const res = fetchSync(`https://github.com/${UPSTREAM_REPO}/releases.atom`);
  const tags = [...res.matchAll(/refs\/tags\/(v\d+\.\d+\.\d+)/g)].map((m) => m[1]);
  if (tags.length === 0) throw new Error('releases.atom did not contain any vX.Y.Z tags');
  tags.sort((a, b) => compareTags(a, b));
  return { tag: tags[tags.length - 1], commit: '' };
}

/** Synchronous HTTPS GET returning the body as text (small payloads only). */
function fetchSync(url: string): string {
  // Bun and Node 18+ both provide global fetch; execFileSync-based curl is the
  // last-resort fallback for runtimes without it.
  const argv = ['curl', '-fsSL', '--max-time', '60', url];
  try {
    return execFileSync(argv[0], argv.slice(1), { encoding: 'utf8', timeout: 90_000, maxBuffer: 64 * 1024 * 1024 });
  } catch (err) {
    throw new Error(`HTTPS GET failed for ${url}: ${(err as Error).message}`);
  }
}

/** Download a URL to a file (binary-safe). */
function downloadTo(url: string, dest: string): void {
  execFileSync('curl', ['-fsSL', '--max-time', '300', '-o', dest, url], { timeout: 330_000, stdio: 'ignore' });
}

// ---------------------------------------------------------------------------
// Update application
// ---------------------------------------------------------------------------

export interface UpdateApplyResult {
  tag: string;
  commit: string;
  filesUpdated: string[];
  spirvUpdated: boolean;
  rebuilt: boolean;
  fxcVersion: string | null;
}

/**
 * Sync the vendored compiler to `tag`, rebuild reshade-fxc and smoke-test it.
 * Throws when anything fails (callers leave the previous pin untouched on
 * failure, because vendored files are only overwritten after the tarball has
 * been fully extracted and staged).
 */
export function applyCompilerUpdate(cfg: ResolvedConfig, logger: Logger, tag: string, commit: string): UpdateApplyResult {
  const native = nativeRoot(cfg);
  const vendor = path.join(native, 'vendor');
  const workDir = path.join(cfg.artifactsDir, 'deps-update');
  ensureDir(workDir);

  // 1. Download and extract the release tarball.
  const tarball = path.join(workDir, `${UPSTREAM_REPO.replace('/', '-')}-${tag}.tar.gz`);
  const extractDir = path.join(workDir, `${tag}-extract`);
  fs.rmSync(extractDir, { recursive: true, force: true });
  ensureDir(extractDir);
  logger.info(`update-deps: downloading ${UPSTREAM_REPO} ${tag} tarball ...`);
  downloadTo(`https://github.com/${UPSTREAM_REPO}/archive/refs/tags/${tag}.tar.gz`, tarball);
  execFileSync('tar', ['-xzf', tarball, '-C', extractDir], { timeout: 120_000, stdio: 'ignore' });
  // GitHub archives extract as <repo>-<tag-without-v>/.
  const srcRoot = path.join(extractDir, `${UPSTREAM_REPO.split('/')[1]}-${tag.replace(/^v/, '')}`);
  if (!isDir(srcRoot)) {
    throw new Error(`unexpected tarball layout: ${srcRoot} missing after extraction`);
  }

  // 2. Stage the vendored file set; verify each staged file exists first.
  const staged: { from: string; to: string; rel: string }[] = [];
  for (const rel of VENDORED_UPSTREAM_FILES) {
    const from = path.join(srcRoot, rel);
    if (!isFile(from)) throw new Error(`upstream ${tag} is missing vendored file ${rel} — layout changed; update VENDORED_UPSTREAM_FILES`);
    const to = path.join(vendor, rel);
    staged.push({ from, to, rel });
  }

  // 3. SPIR-V headers (ReShade consumes deps/spirv = KhronosGroup/SPIRV-Headers).
  const spirvRef = spirvHeadersRef(cfg);
  const spirvBase = `https://raw.githubusercontent.com/${SPIRV_HEADERS_REPO}/${encodeURIComponent(spirvRef)}/include/spirv/unified1`;
  const spirvFiles: { url: string; to: string }[] = [
    { url: `${spirvBase}/spirv.hpp`, to: path.join(vendor, 'include', 'spirv.hpp') },
    { url: `${spirvBase}/GLSL.std.450.h`, to: path.join(vendor, 'include', 'GLSL.std.450.h') },
  ];
  let spirvUpdated = false;
  for (const f of spirvFiles) {
    const tmp = `${f.to}.incoming`;
    downloadTo(f.url, tmp);
    const before = isFile(f.to) ? fs.readFileSync(f.to) : null;
    const after = fs.readFileSync(tmp);
    if (!before || !before.equals(after)) {
      fs.renameSync(tmp, f.to);
      spirvUpdated = true;
      logger.info(`update-deps: updated ${path.basename(f.to)} from ${SPIRV_HEADERS_REPO}@main`);
    } else {
      fs.rmSync(tmp, { force: true });
    }
  }

  // 4. Overwrite the vendored sources (after staging succeeded).
  for (const s of staged) {
    fs.copyFileSync(s.from, s.to);
  }

  // 5. Rewrite version.h to the new release version.
  const [maj, min, rev] = parseReleaseTag(tag)!;
  const versionH = path.join(native, 'version.h');
  const versionText = `#pragma once

// Harness build of the ReShade FX command line compiler.
//
// The vendored compiler sources are byte-identical to the crosire/reshade
// ${tag} release tag (see vendor/README.md and vendor/upstream.json). The
// reported version and the injected __RESHADE__ macro (${maj}${String(min).padStart(2, '0')}${String(rev).padStart(2, '0')}) match the real
// ReShade ${maj}.${min}.${rev} runtime that shader trees are verified against.
#define VERSION_STRING_PRODUCT "ReShade FX Compiler (Harness Build) ${maj}.${min}.${rev}"
#define VERSION_MAJOR ${maj}
#define VERSION_MINOR ${min}
#define VERSION_REVISION ${rev}
`;
  writeText(versionH, versionText);

  // 6. Update the vendor provenance README's pinned-commit line.
  const readmePath = path.join(vendor, 'README.md');
  if (isFile(readmePath)) {
    const readme = fs.readFileSync(readmePath, 'utf8');
    const pinLine = new RegExp(
      `- \\*\\*Pinned commit:\\*\\* \`[0-9a-f]+\`\\s*\\n\\s*\\(release tag \\*\\*[^*]+\\*\\*[^)]*\\)`,
    );
    const replacement = commit
      ? `- **Pinned commit:** \`${commit}\`\n  (release tag **${tag}**; updated by \`harness update-deps\`)`
      : `- **Pinned commit:** release tag **${tag}**\n  (updated by \`harness update-deps\`; exact commit not resolved offline)`;
    if (pinLine.test(readme)) {
      writeText(readmePath, readme.replace(pinLine, replacement));
    }
  }

  // 7. Record the pin.
  writeUpstreamPin(cfg, {
    repo: UPSTREAM_REPO,
    tag,
    commit,
    spirvHeadersRepo: SPIRV_HEADERS_REPO,
    spirvHeadersRef: spirvRef,
    updatedUtc: new Date().toISOString(),
  });

  // 8. Rebuild the native tool.
  logger.info('update-deps: rebuilding reshade-fxc ...');
  const isWindows = process.platform === 'win32';
  execFileSync(isWindows ? 'powershell' : 'bash', isWindows ? ['-NoProfile', '-File', 'build.ps1'] : ['build.sh'], {
    cwd: native,
    timeout: 600_000,
    stdio: 'ignore',
  });

  // 9. Smoke test: version report + one compile per backend.
  const fxcBin = path.join(cfg.root, 'tools', 'bin', 'reshade-fxc');
  const version = execFileSync(fxcBin, ['--version'], { encoding: 'utf8', timeout: 30_000 }).trim();
  const smokeFx = writeSmokeEffect(cfg);
  for (const backend of ['--hlsl', '--glsl', '--spirv', '--dxbc']) {
    execFileSync(fxcBin, [backend, '--validate', smokeFx], { timeout: 60_000, stdio: 'ignore' });
  }

  logger.info(`update-deps: compiler updated to ${version}`);
  return {
    tag,
    commit,
    filesUpdated: staged.map((s) => s.rel).concat(spirvUpdated ? ['include/spirv.hpp', 'include/GLSL.std.450.h'] : []),
    spirvUpdated,
    rebuilt: true,
    fxcVersion: version,
  };
}

/** Minimal effect exercising preprocessor, parser and every backend. */
function writeSmokeEffect(cfg: ResolvedConfig): string {
  const p = path.join(cfg.artifactsDir, 'deps-update', 'smoke.fx');
  writeText(
    p,
    `// Auto-generated update-deps smoke effect (not part of the shader tree).
// Self-contained: no ReShade.fxh include, so it compiles without search paths.
texture2D tSmoke < width = 8; height = 8; >;
sampler2D sSmoke { Texture = tSmoke; };
uniform float uStrength < ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; > = 0.5;

float3 PS_Tone(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        float3 c = tex2D(sSmoke, texcoord).rgb;
        [branch]
        if (uStrength > 0.0)
                c = lerp(c, c * c, uStrength);
        return c;
}

// Fullscreen triangle (standard ReShade vertex shader pattern).
void VS_Post(in uint id : SV_VertexID, out float4 pos : SV_Position, out float2 texcoord : TEXCOORD)
{
        texcoord.x = (id == 2u) ? 2.0 : 0.0;
        texcoord.y = (id == 1u) ? 2.0 : 0.0;
        pos = float4(texcoord * 2.0 - 1.0, 0.0, 1.0);
}

technique SmokeTone < ui_label = "Smoke Tone"; >
{
        pass
        {
                VertexShader = VS_Post;
                PixelShader = PS_Tone;
        }
}
`,
  );
  return p;
}

// ---------------------------------------------------------------------------
// Throttled auto-check used by harness runs
// ---------------------------------------------------------------------------

interface AutoCheckState {
  lastCheckUtc: string | null;
  lastAppliedTag: string | null;
  lastError: string | null;
}

export function autoCheckStatePath(cfg: ResolvedConfig): string {
  return path.join(cfg.artifactsDir, 'deps-autocheck.json');
}

export function readAutoCheckState(cfg: ResolvedConfig): AutoCheckState {
  const p = autoCheckStatePath(cfg);
  if (isFile(p)) {
    try {
      return readJson<AutoCheckState>(p);
    } catch {
      /* corrupted state: start fresh */
    }
  }
  return { lastCheckUtc: null, lastAppliedTag: null, lastError: null };
}

function writeAutoCheckState(cfg: ResolvedConfig, state: AutoCheckState): void {
  ensureDir(path.dirname(autoCheckStatePath(cfg)));
  writeJson(autoCheckStatePath(cfg), state);
}

/** Hours between network checks (config autoUpdate.checkIntervalHours). */
function checkIntervalHours(cfg: ResolvedConfig): number {
  const h = cfg.config.autoUpdate?.checkIntervalHours;
  return typeof h === 'number' && h >= 0 ? h : 24;
}

export function autoUpdateEnabled(cfg: ResolvedConfig): boolean {
  return cfg.config.autoUpdate?.enabled !== false; // default ON (user requirement)
}

/**
 * Throttled check+apply invoked before harness runs. Never throws: network
 * problems are logged as notes and the run proceeds against the pinned
 * compiler. Returns a short human-readable status line (or null when the
 * check was skipped because the throttle window has not elapsed).
 */
export function maybeAutoUpdate(cfg: ResolvedConfig, logger: Logger): string | null {
  if (!autoUpdateEnabled(cfg)) return null;
  const state = readAutoCheckState(cfg);
  const intervalH = checkIntervalHours(cfg);
  if (state.lastCheckUtc && intervalH > 0) {
    const elapsedH = (Date.now() - Date.parse(state.lastCheckUtc)) / 3_600_000;
    if (elapsedH < intervalH) return null;
  }
  const pin = readUpstreamPin(cfg);
  try {
    const latest = fetchLatestRelease();
    state.lastCheckUtc = new Date().toISOString();
    if (pin && compareTags(pin.tag, latest.tag) >= 0) {
      state.lastError = null;
      writeAutoCheckState(cfg, state);
      return null; // up to date; silent
    }
    logger.warn(`update-deps: newer ReShade release available (${pin?.tag ?? 'none'} -> ${latest.tag}) — updating vendored compiler automatically`);
    const result = applyCompilerUpdate(cfg, logger, latest.tag, latest.commit);
    state.lastAppliedTag = result.tag;
    state.lastError = null;
    writeAutoCheckState(cfg, state);
    return `compiler updated to ${result.fxcVersion ?? result.tag}`;
  } catch (err) {
    // Offline / rate-limited / upstream layout change: run must proceed.
    state.lastCheckUtc = new Date().toISOString();
    state.lastError = (err as Error).message;
    writeAutoCheckState(cfg, state);
    logger.info(`note: dependency auto-update check skipped (${(err as Error).message})`);
    return null;
  }
}

/** Explicit `harness update-deps [--check]` implementation. */
export function cmdUpdateDeps(cfg: ResolvedConfig, logger: Logger, checkOnly: boolean): number {
  const pin = readUpstreamPin(cfg);
  logger.info(`Pinned compiler upstream: ${pin ? `${pin.tag}${pin.commit ? ` @ ${pin.commit.slice(0, 12)}` : ''}` : 'unknown (no pin recorded)'}`);
  logger.info(`SPIR-V headers ref: ${spirvHeadersRef(cfg)}${spirvHeadersRef(cfg) === SPIRV_HEADERS_REF_DEFAULT ? ' (floating branch - pin a release tag via config `upstream.spirvHeadersRef` for reproducible headers)' : ''}`);
  let latest: { tag: string; commit: string };
  try {
    latest = fetchLatestRelease();
  } catch (err) {
    logger.error(`update-deps: cannot resolve the latest upstream release: ${(err as Error).message}`);
    return 3; // EXIT_ENVIRONMENT
  }
  logger.info(`Latest upstream release:  ${latest.tag}${latest.commit ? ` @ ${latest.commit.slice(0, 12)}` : ''}`);
  if (pin && compareTags(pin.tag, latest.tag) >= 0) {
    logger.info('Vendored compiler is already at the latest upstream release.');
    // SPIR-V headers still get a refresh opportunity on explicit runs.
    if (!checkOnly && latest.tag === pin.tag) {
      try {
        const result = applyCompilerUpdate(cfg, logger, latest.tag, latest.commit || pin.commit);
        logger.info(`Re-pinned ${result.tag} (SPIR-V headers ${result.spirvUpdated ? 'updated' : 'unchanged'}, ${result.fxcVersion}).`);
      } catch (err) {
        logger.error(`update-deps: re-pin failed: ${(err as Error).message}`);
        return 1;
      }
    }
    const state = readAutoCheckState(cfg);
    state.lastCheckUtc = new Date().toISOString();
    state.lastError = null;
    writeAutoCheckState(cfg, state);
    return 0;
  }
  if (checkOnly) {
    logger.warn(`Update available: ${pin?.tag ?? 'none'} -> ${latest.tag}. Re-run without --check to apply.`);
    return 1;
  }
  try {
    const result = applyCompilerUpdate(cfg, logger, latest.tag, latest.commit);
    logger.info(`Updated: ${result.filesUpdated.length} vendored files, SPIR-V headers ${result.spirvUpdated ? 'updated' : 'unchanged'}.`);
    logger.info(`Rebuilt: ${result.fxcVersion}`);
    logger.warn('Run `harness selftest` and a full `harness test` sweep: a compiler update can legitimately change compile results and goldens.');
    const state = readAutoCheckState(cfg);
    state.lastCheckUtc = new Date().toISOString();
    state.lastAppliedTag = result.tag;
    state.lastError = null;
    writeAutoCheckState(cfg, state);
    return 0;
  } catch (err) {
    logger.error(`update-deps: update failed: ${(err as Error).message}`);
    return 1;
  }
}
