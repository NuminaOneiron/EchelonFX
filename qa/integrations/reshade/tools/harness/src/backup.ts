/**
 * Backup tool: archives the complete source snapshot — Shaders/ + Textures/
 * + qa/integrations/reshade/ + .github/ workflows + selected root repository metadata and the
 * version-N marker — into a versioned ZIP so work is recoverable as one tree.
 * work is never lost when the environment reverts the filesystem to an
 * earlier point in time.
 *
 * Archive name: reshade-shaders-vN-yyyymmdd-hhmmss.zip
 *   N          — the current version-marker number (see version.ts)
 *   yyyymmdd-hhmmss — local-time timestamp of the archive's creation
 *
 * Archive layout (mirrors the relevant codebase root):
 *   Shaders/**, Textures/**   — production shaders and all runtime textures.
 *   qa/integrations/reshade/**                — harness tools/config/docs/fixtures/tests/CI,
 *                               active goldens and durable performance baselines;
 *                               generated reports, scratch data and build outputs
 *                               are excluded (see the backup exclusion lists).
 *   .github/**                — repository workflows and GitHub configuration.
 *   root metadata             — .gitattributes, .gitignore, LICENSE and README.md.
 *   version-N                 — the 0-byte version marker itself.
 *
 * Group-scoped backups (harness backup <group>) archive only Shaders/<Group>,
 * Textures/<Group> (when present), qa/integrations/reshade/ and the marker, under a distinct
 * name scheme (reshade-shaders-<Group>-vN-…zip) that full-archive tooling
 * (freshness guard, restore-latest) never mistakes for a full archive.
 *
 * Single location: every archive exists in exactly one place — the vault.
 * No mirror directories, no flat upload-root copies, no duplicate folders:
 * the harness tool is the only writer and the vault is the only store.
 *
 * Storage location (first match wins):
 *   1. configured `backup.dir`            (config/harness.config.json)
 *   2. reverting-sandbox environments:    <sibling of codebase root>/upload/Backups
 *      (auto-detected: an `upload/` directory exists next to the codebase
 *       root and is writable — the layout of managed sandboxes that snapshot
 *       and revert the project tree while keeping the upload area intact)
 *   3. everything else:                   <codebase root>/Backups
 *
 * Retention: at most `backup.keepMax` (default 10) zip files are kept in the
 * backup folder — one folder-wide pool spanning full and group-scoped
 * archives; when a new archive pushes the count past the cap, the oldest is
 * removed first.
 *
 * Visibility: reverting-sandbox environments mount a FUSE object store over
 * the upload area. After a revert/remount its directory cache can serve a
 * stale listing in which the vault folder is MISSING while every archive is
 * intact on the backing store. ensureVaultVisible() probe-first refreshes the
 * listing (heartbeat write + parent entry-cache invalidation) whenever the
 * vault is hidden — writers pass create:true, read-only call sites never
 * create anything. The guard also protects correctness: a hidden vault would
 * make latestBackup() null and silently relax the freshness check.
 *
 * The guard assertCodebaseFresh() refuses sandbox work when the version
 * marker is older than the most recent backup (reverted codebase).
 * See docs/VERSIONING-AND-BACKUPS.md for the full workflow.
 */
import * as fs from 'node:fs';
import * as path from 'node:path';
import { ensureDir, isDir, isFile, normalizeSlashes, walkFiles } from './util.ts';
import type { ZipEntryInput } from './zip.ts';
import { zipWriteFileStreaming, zipIterFileEntries, zipExtractFile } from './zip-stream.ts';
import { EnvironmentError } from './errors.ts';
import {
  VERSION_MARKER_RE, assertMarkerNotBehind, bumpVersionMarker, getVersionMarkerState, setVersionMarker,
} from './version.ts';
import type { ResolvedConfig } from './config.ts';

export const BACKUP_NAME_RE = /^reshade-shaders-v(\d+)-(\d{8})-(\d{6})\.zip$/;
/** Group-scoped archive names embed the sanitized group id between the codebase
 *  prefix and the version segment. The regexes are deliberately disjoint: a
 *  full-archive name never matches here (nothing precedes `-v<digits>-`), and
 *  a group name never does either (full names require digits right after the
 *  first `-v`). Greedy matching resolves the rightmost `-v<digits>-` suffix,
 *  so group ids containing '-v<digits>-' remain unambiguous. */
export const BACKUP_GROUP_NAME_RE = /^reshade-shaders-(.+)-v(\d+)-(\d{8})-(\d{6})\.zip$/;
export const DEFAULT_KEEP_MAX = 10;

/** Root-level repository files that belong in a source snapshot. Keep this
 *  allowlist narrow: transient local settings, credentials and arbitrary
 *  untracked files must never be swept into a Harness backup. */
export const REPOSITORY_ROOT_BACKUP_FILES = new Set([
  '.gitattributes',
  '.gitignore',
  'LICENSE',
  'README.md',
]);

export interface BackupInfo {
  file: string;
  version: number;
  date: string;
  time: string;
}

/** Parse a backup archive name; null when the name does not match the scheme. */
export function parseBackupName(name: string): { version: number; date: string; time: string } | null {
  const m = BACKUP_NAME_RE.exec(name);
  if (!m) return null;
  return { version: parseInt(m[1], 10), date: m[2], time: m[3] };
}

/** All valid backup archives in `dir`, sorted ascending by (version, date, time). */
export function listBackups(dir: string): BackupInfo[] {
  if (!isDir(dir)) return [];
  const out: BackupInfo[] = [];
  for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
    if (!e.isFile()) continue;
    const parsed = parseBackupName(e.name);
    if (parsed) out.push({ file: path.join(dir, e.name), ...parsed });
  }
  return out.sort((a, b) => (a.version - b.version) || (a.date + a.time).localeCompare(b.date + b.time));
}

/** The newest backup archive in `dir`, or null when there is none. Full
 *  archives only — group-scoped archives are never matched by this function,
 *  so the freshness guard and `backup restore` are unaffected by them. */
export function latestBackup(dir: string): BackupInfo | null {
  const all = listBackups(dir);
  return all.length > 0 ? all[all.length - 1] : null;
}

export interface GroupBackupInfo {
  file: string;
  group: string;
  version: number;
  date: string;
  time: string;
}

/** Map a shader-group id to a filesystem-safe archive-name segment. */
export function sanitizeGroupName(name: string): string {
  const s = name.replace(/[^A-Za-z0-9._-]+/g, '_').replace(/^_+|_+$/g, '');
  if (!s) throw new Error(`group name ${JSON.stringify(name)} cannot be mapped to an archive name segment`);
  return s;
}

/** Parse a group-scoped archive name; null for full-archive names or junk. */
export function parseGroupBackupName(name: string): { group: string; version: number; date: string; time: string } | null {
  const m = BACKUP_GROUP_NAME_RE.exec(name);
  if (!m) return null;
  return { group: m[1], version: parseInt(m[2], 10), date: m[3], time: m[4] };
}

/** All group-scoped backup archives in `dir` (optionally filtered to one
 *  group), sorted ascending by (version, date, time). */
export function listGroupBackups(dir: string, group?: string): GroupBackupInfo[] {
  if (!isDir(dir)) return [];
  const wanted = group !== undefined ? sanitizeGroupName(group) : undefined;
  const out: GroupBackupInfo[] = [];
  for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
    if (!e.isFile()) continue;
    const parsed = parseGroupBackupName(e.name);
    if (!parsed) continue;
    if (wanted !== undefined && parsed.group !== wanted) continue;
    out.push({ file: path.join(dir, e.name), ...parsed });
  }
  return out.sort((a, b) => (a.version - b.version) || (a.date + a.time).localeCompare(b.date + b.time));
}

/** The newest group-scoped archive in `dir` (optionally for one group). */
export function latestGroupBackup(dir: string, group?: string): GroupBackupInfo | null {
  const all = listGroupBackups(dir, group);
  return all.length > 0 ? all[all.length - 1] : null;
}

/** Local-time yyyymmdd-hhmmss stamp for archive names. */
export function formatBackupStamp(d: Date): string {
  const p = (n: number, w = 2) => String(n).padStart(w, '0');
  return `${d.getFullYear()}${p(d.getMonth() + 1)}${p(d.getDate())}-${p(d.getHours())}${p(d.getMinutes())}${p(d.getSeconds())}`;
}

export interface BackupDirResolution {
  dir: string;
  revertingSandbox: boolean;
  reason: string;
}

/**
 * Resolve where backup archives are stored. `revertingSandbox` environments
 * (this managed sandbox reverts project files to earlier points in time)
 * store backups under the sibling `upload/` directory, which survives those
 * reverts; ordinary systems store them inside the codebase root. Explicit
 * configuration always wins over auto-detection.
 *
 * NOTE: this function is pure path resolution — it never creates the target
 * directory. Callers that write archives (createBackup) create it lazily, so
 * read-only uses (freshness checks, status reports, self-tests) never leave
 * stray empty directories behind.
 */
export function resolveBackupDir(cfg: ResolvedConfig): BackupDirResolution {
  const root = cfg.codebaseRoot;
  const conf = cfg.config.backup;

  if (conf?.dir) {
    const dir = path.resolve(root, conf.dir);
    return { dir, revertingSandbox: false, reason: 'configured backup.dir' };
  }

  const mode = conf?.revertingSandbox ?? 'auto';
  const siblingUpload = path.join(path.dirname(root), 'upload');
  if (mode === true || mode === 'auto') {
    if (isDir(siblingUpload)) {
      let writable = false;
      try {
        fs.accessSync(siblingUpload, fs.constants.W_OK);
        writable = true;
      } catch {
        writable = false;
      }
      if (writable) {
        return {
          dir: path.join(siblingUpload, 'Backups'),
          revertingSandbox: true,
          reason: `reverting-sandbox environment detected: ${siblingUpload} exists and is writable (project files can be reverted; the upload area persists)`,
        };
      }
      if (mode === true) {
        throw new Error(`backup.revertingSandbox=true but ${siblingUpload} is not writable`);
      }
    } else if (mode === true) {
      throw new Error(`backup.revertingSandbox=true but ${siblingUpload} does not exist`);
    }
  }

  return {
    dir: path.join(root, 'Backups'),
    revertingSandbox: false,
    reason: mode === false
      ? 'configured backup.revertingSandbox=false'
      : `no writable sibling upload/ directory of the codebase root: not a reverting-sandbox environment`,
  };
}

/** Marker file that keeps the vault materialized on flaky stacked mounts.
 *  Written (content refreshed) whenever the vault needs a visibility refresh;
 *  it is never an archive and is ignored by every listing (name regexes). */
export const VAULT_HEARTBEAT_NAME = '.vault-heartbeat';

export interface VaultVisibility {
  /** The vault directory is statable, listable and visible in its parent. */
  visible: boolean;
  /** A refresh write was performed (stale listing had to be forced). */
  refreshed: boolean;
  /** Human-readable outcome for diagnostics (doctor output, logs). */
  reason: string;
}

/**
 * Probe the vault's visibility WITHOUT writing anything. Three conditions
 * must hold: the vault is statable as a directory, its contents are listable
 * and its parent's directory listing includes it. The third condition is the
 * one stacked object-store mounts (ossfs over an upload bridge) fail after an
 * environment revert: the FUSE layer serves a stale parent listing in which
 * the vault is absent, while the backing store still holds every archive.
 */
function probeVaultVisible(dir: string): boolean {
  try {
    if (!fs.statSync(dir).isDirectory()) return false;
    fs.readdirSync(dir);
    const parentList = fs.readdirSync(path.dirname(dir));
    return parentList.includes(path.basename(dir));
  } catch {
    return false;
  }
}

/**
 * Idempotently re-establish the vault's directory-listing visibility.
 *
 * Managed sandboxes mount a FUSE object store (ossfs) over the upload bridge.
 * After a revert/remount, its directory cache can serve a STALE listing in
 * which the vault folder is missing — every archive is intact on the backing
 * store, but read-only consumers (file browsers, readdir-based tooling) see
 * the vault as absent. A write through the path invalidates the stale cache.
 *
 * This helper therefore:
 *   1. probes read-only first (steady state = zero writes),
 *   2. when the vault exists but is hidden: refreshes a `.vault-heartbeat`
 *      file inside the vault and, if the parent listing still hides the
 *      vault, briefly creates+removes a marker in the parent to force the
 *      parent's entry cache to repopulate,
 *   3. re-probes with a bounded retry.
 *
 * With `create: false` (read-only call sites: freshness guard, restores,
 * diagnostics) a genuinely absent vault is reported, never created —
 * `resolveBackupDir`'s lazy-creation contract stays intact. With
 * `create: true` (archive writers) an absent vault is mkdir -p'd first, so
 * the refresh also covers first-time creation.
 *
 * Never throws: every failure mode degrades to `{ visible: false }`, so
 * callers keep their own error handling (the archive write reports real
 * mount failures).
 */
export function ensureVaultVisible(
  dir: string,
  opts: { create?: boolean; attempts?: number } = {},
): VaultVisibility {
  const create = opts.create ?? false;
  const attempts = Math.max(1, opts.attempts ?? 3);
  const parent = path.dirname(dir);
  const base = path.basename(dir);
  let refreshed = false;
  let reason = 'vault listing verified';

  for (let attempt = 1; attempt <= attempts; attempt++) {
    if (probeVaultVisible(dir)) {
      return { visible: true, refreshed, reason: attempt === 1 ? 'vault listing verified' : `vault listing restored (refresh attempt ${attempt})` };
    }

    const statable = isDir(dir);
    if (!statable && !create) {
      return { visible: false, refreshed, reason: `vault directory does not exist: ${dir}` };
    }

    refreshed = true;
    // (a) materialize the directory when absent/allowed (throws only on real
    //     mount failures, mirroring ensureDir semantics for writers)
    if (!statable && create) fs.mkdirSync(dir, { recursive: true });
    // (b) a write INSIDE the vault registers the directory with the FUSE
    //     layer and invalidates its stale dentry
    try {
      fs.writeFileSync(path.join(dir, VAULT_HEARTBEAT_NAME), `vault visibility refresh ${new Date().toISOString()}\n`);
    } catch { /* best effort: read-only mount */ }
    // (c) if the parent listing still hides the vault, force its entry cache
    //     to repopulate with a transient create+unlink in the parent
    try {
      if (!fs.readdirSync(parent).includes(base)) {
        const probe = path.join(parent, `.${base}.refresh`);
        fs.writeFileSync(probe, '');
        fs.unlinkSync(probe);
      }
    } catch { /* best effort */ }
    reason = `stale vault listing on ${parent} — visibility refresh issued (attempt ${attempt})`;
  }

  return { visible: probeVaultVisible(dir), refreshed, reason };
}

/** Non-source state excluded from every Harness backup. Keep this list in sync
 *  with qa/integrations/reshade/.gitignore; the self-test compares them exactly. Durable inputs
 *  (fixtures, active goldens and performance baselines) remain included. */
export const HARNESS_BACKUP_EXCLUDES = [
  'sandbox/',
  'artifacts/',
  'reports/history/',
  'reports/latest/',
  'reports/runtime-gpu-*.json',
  'reports/metrics/compiler-memory.json',
  'tools/bin/win32-x64/efx_catalog.exe',
  'tools/bin/win32-x64/efx_texresize.exe',
  'tools/bin/linux-*/**',
  'scripts/__pycache__/',
  '**/__pycache__/**',
  '**/node_modules/**',
  '**/.venv/**',
  '**/.tox/**',
  '**/.cache/**',
  '**/.pytest_cache/**',
  '**/tmp/**',
  '**/temp/**',
  '*.pyc',
  '*.pyo',
  '*.spv',
  '*.tmp',
  '*.temp',
  '*.bak',
  '*.old',
  '*.orig',
  '*.rej',
  '*.swp',
  '*.swo',
  '*.log',
  '*.last-run.json',
  '.DS_Store',
  'Thumbs.db',
  'desktop.ini',
  'tools/bin/**/*.a',
  'tools/bin/reshade-fxc.exe',
  'tools/bin/reshade-fxc.exe.build.json',
  'tools/native/efx_catalog/efx_catalog',
  'tools/native/efx_catalog/efx_catalog.exe',
  'tools/native/efx_texresize/efx_texresize',
  'tools/native/efx_texresize/efx_texresize.exe',
  'tools/native/vkexec/obj/',
  'tools/native/**/*.obj',
  'tools/native/**/*.lib',
  'tools/native/**/*.exp',
  'tools/native/**/*.pdb',
  'tools/native/**/*.ilk',
] as const;

/** Optional software-GPU and cross-validation payload. The normal compile,
 *  static-analysis, regression and catalog gates do not need these binaries;
 *  use `harness backup --with-gpu` to retain them for offline GPU execution
 *  and GLSL/SPIR-V cross-validation. Native sources/build scripts stay in the
 *  default archive so the optional tools can be rebuilt. */
export const OPTIONAL_GPU_BACKUP_EXCLUDES = [
  'tools/bin/lavapipe/',
  'tools/bin/glslang/',
  'tools/bin/spirv-tools/',
  'tools/bin/vkexec',
  'tools/bin/vkexec.build.json',
  'tools/bin/win32-x64/vkexec.exe',
  'tools/bin/win32-x64/vkexec.build.json',
] as const;

/** True for optional software-GPU/cross-validation binaries omitted by default. */
export function isOptionalGpuRuntimePath(harnessRel: string): boolean {
  return OPTIONAL_GPU_BACKUP_EXCLUDES.some((entry) =>
    entry.endsWith('/') ? harnessRel.startsWith(entry) : harnessRel === entry || harnessRel.startsWith(`${entry}.`),
  );
}

/** Temporary files and folders are not useful shader-pack payload. This
 *  filter applies only inside the EchelonFX source/asset trees; similarly named
 *  files elsewhere in the production Shaders/Textures trees are left alone. */
const EFX_TEMP_DIRS = new Set([
  '.git', '.vs', '.idea', '.cache', '.pytest_cache', '__pycache__', 'node_modules',
  'obj', 'tmp', 'temp', 'logs', 'output', 'staging',
]);
const EFX_TEMP_FILES = new Set([
  '.ds_store', 'thumbs.db', 'desktop.ini',
]);
const EFX_TEMP_SUFFIXES = [
  '.tmp', '.temp', '.bak', '.old', '.orig', '.rej', '.swp', '.swo', '.log',
  '.zip', '.7z', '.rar', '.tar', '.gz',
] as const;

/** True for a temporary path relative to the EchelonFX folder. */
export function isTransientEchelonFxPath(relativePath: string): boolean {
  const parts = normalizeSlashes(relativePath).split('/').filter(Boolean);
  if (parts.some((part) => EFX_TEMP_DIRS.has(part.toLowerCase()))) return true;
  const name = (parts.at(-1) ?? '').toLowerCase();
  return EFX_TEMP_FILES.has(name) || name.startsWith('.~lock.') || name.endsWith('~')
    || EFX_TEMP_SUFFIXES.some((suffix) => name.endsWith(suffix));
}

/** Filter files discovered below Shaders/ or Textures/, excluding only
 *  temporary content rooted in the EchelonFX subtree. */
export function filterEchelonFxFiles(files: string[], treeRoot: string): string[] {
  return files.filter((file) => {
    const rel = normalizeSlashes(path.relative(treeRoot, file));
    const [top, ...rest] = rel.split('/');
    return top?.toLowerCase() !== 'echelonfx' || !isTransientEchelonFxPath(rest.join('/'));
  });
}

/** True when a Harness-relative archive path (forward slashes) is a transient
 *  run output or a build intermediate that must not be archived. */
export function isExcludedHarnessPath(harnessRel: string): boolean {
  return HARNESS_BACKUP_EXCLUDES.some((ex) => {
    if (!ex.includes('*')) {
      // A trailing slash explicitly denotes a directory subtree. Other
      // slash-qualified entries are exact files; treating them as prefixes
      // would also hide siblings such as efx_catalog.c when excluding the
      // compiled efx_catalog binary. Bare names apply at every depth.
      if (ex.endsWith('/')) return harnessRel.startsWith(ex);
      return ex.includes('/')
        ? harnessRel === ex
        : harnessRel === ex || harnessRel.endsWith(`/${ex}`);
    }
    // Use placeholders so the replacement text for **/ is not itself
    // rewritten by the later single-star replacement.
    const escaped = ex
      .replace(/[.+^${}()|[\]\\]/g, '\\$&')
      .replace(/\*\*\//g, '\u0000')
      .replace(/\*\*/g, '\u0001')
      .replace(/\*/g, '[^/]*')
      // Gitignore **/ also matches zero parent directories.
      .replace(/\u0000/g, '(?:.*/)?')
      .replace(/\u0001/g, '.*');
    // Basename globs apply at every depth; path-qualified globs are anchored
    // at the Harness root while **/ segments may match zero or more parents.
    const expression = ex.includes('/') ? `^${escaped}$` : `(?:^|/)${escaped}$`;
    return new RegExp(expression).test(harnessRel);
  });
}

/** Files included in a compact backup. Required compiler/catalog tools,
 *  source, configuration, fixtures, regression goldens and perf baselines stay;
 *  generated reports, build products and optional GPU binaries do not. */
export function harnessBackupEntries(
  harnessRoot: string,
  opts: { includeGpuRuntime?: boolean } = {},
): ZipEntryInput[] {
  return walkFiles(harnessRoot, { relative: true })
    .filter((rel) => {
      const normalized = normalizeSlashes(rel);
      return !isExcludedHarnessPath(normalized)
        && (opts.includeGpuRuntime === true || !isOptionalGpuRuntimePath(normalized));
    })
    .map((rel) => {
      const abs = path.join(harnessRoot, rel);
      const stat = fs.statSync(abs);
      return {
        path: 'qa/integrations/reshade/' + normalizeSlashes(rel),
        sourcePath: abs,
        mode: stat.mode & 0o777,
      };
    });
}

/**
 * Project-neutral QA runtime files outside the ReShade integration. Runtime
 * locations are deliberately excluded except for their tracked .gitignore
 * guards; the ReShade integration itself is archived by harnessBackupEntries
 * so its own exclusion rules and optional GPU-runtime policy remain intact.
 */
export function qaCoreBackupEntries(qaRoot: string): ZipEntryInput[] {
  return walkFiles(qaRoot, { relative: true })
    .filter((rel) => {
      const normalized = normalizeSlashes(rel);
      if (normalized.startsWith('integrations/reshade/')) return false;
      if (normalized.startsWith('locations/')) return path.posix.basename(normalized) === '.gitignore';
      const segments = normalized.split('/');
      if (segments.some((s) => ['node_modules', '.git', '.cache', 'tmp', 'temp'].includes(s))) return false;
      if (/(?:\\.log|\\.tmp|\\.temp|\\.bak|\\.last-run\\.json)$/i.test(normalized)) return false;
      return true;
    })
    .map((rel) => {
      const abs = path.join(qaRoot, rel);
      return {
        path: 'qa/' + normalizeSlashes(rel),
        sourcePath: abs,
        mode: fs.statSync(abs).mode & 0o777,
      };
    });
}

/** Root repository source entries retained by a full backup. This
 *  deliberately includes the tracked GitHub workflow tree and a small
 *  allowlist of user-facing root metadata, never the .git object database or
 *  arbitrary workspace files. */
export function repositoryBackupEntries(codebaseRoot: string): ZipEntryInput[] {
  const entries: ZipEntryInput[] = [];
  for (const relative of REPOSITORY_ROOT_BACKUP_FILES) {
    const absolute = path.join(codebaseRoot, relative);
    if (!isFile(absolute)) continue;
    entries.push({
      path: relative,
      sourcePath: absolute,
      mode: fs.statSync(absolute).mode & 0o777,
    });
  }

  const githubRoot = path.join(codebaseRoot, '.github');
  for (const absolute of walkFiles(githubRoot)) {
    entries.push({
      path: '.github/' + normalizeSlashes(path.relative(githubRoot, absolute)),
      sourcePath: absolute,
      mode: fs.statSync(absolute).mode & 0o777,
    });
  }
  return entries.sort((a, b) => a.path.localeCompare(b.path));
}

export interface BackupCounts {
  shaders: number;
  /** All texture files are ordinary, independently restorable ZIP entries. */
  textures: number;
  harness: number;
  /** .github workflows plus the allowlisted root repository metadata files. */
  repository: number;
  markers: number;
}

export interface BackupResult {
  zipPath: string;
  fileName: string;
  version: number;
  entries: number;
  counts: BackupCounts;
  bytes: number;
  removedOldest: string[];
}

export interface GroupBackupResult {
  zipPath: string;
  fileName: string;
  version: number;
  group: string;
  entries: number;
  counts: BackupCounts;
  bytes: number;
  removedOldest: string[];
}

/** Build a zip entry from an absolute file path, relative to `base`, under an
 *  archive prefix (e.g. 'Shaders/'). Shared by full and group-scoped backups. */
function zipEntryOf(abs: string, base: string, prefix: string): ZipEntryInput {
  return {
    path: prefix + normalizeSlashes(path.relative(base, abs)),
    sourcePath: abs,
    mode: fs.statSync(abs).mode & 0o777,
  };
}

/**
 * Create a full source snapshot containing Shaders/, Textures/, qa/integrations/reshade/,
 * .github/ and allowlisted root metadata, plus the version marker, named
 * after the current version-marker number. When no marker
 * exists yet (no harness run has been recorded), the backup creation itself
 * is recorded as version-1. Enforces the retention cap afterwards.
 */
export async function createBackup(
  cfg: ResolvedConfig,
  opts: { now?: Date; includeGpuRuntime?: boolean } = {},
): Promise<BackupResult> {
  const now = opts.now ?? new Date();
  const { dir } = resolveBackupDir(cfg);
  // Lazy creation + stale-listing guard: only actual archive writes create the
  // directory, and a write through the path keeps it visible on stacked
  // object-store mounts whose directory cache can hide it after a revert.
  ensureVaultVisible(dir, { create: true });

  let marker = getVersionMarkerState(cfg.codebaseRoot).current;
  if (marker === null) {
    marker = bumpVersionMarker(cfg.codebaseRoot).version;
  }

  const fileName = `reshade-shaders-v${marker}-${formatBackupStamp(now)}.zip`;
  const zipPath = path.join(dir, fileName);
  if (isFile(zipPath)) {
    throw new Error(
      `backup ${fileName} already exists — a version-${marker} backup was already created in the same second; re-run to retry with a new timestamp`,
    );
  }

  if (!isDir(cfg.shadersRoot) || !isDir(cfg.texturesRoot)) {
    throw new Error(`nothing to back up: ${cfg.shadersRoot} or ${cfg.texturesRoot} does not exist`);
  }
  const harnessRoot = path.join(cfg.codebaseRoot, 'qa', 'integrations', 'reshade');
  if (!isDir(harnessRoot)) {
    throw new Error(
      `nothing to back up: ${harnessRoot} does not exist — the harness itself lives at <codebase root>/qa/integrations/reshade and every backup archives it (transient run outputs excluded)`,
    );
  }
  const shaderEntries = filterEchelonFxFiles(walkFiles(cfg.shadersRoot), cfg.shadersRoot)
    .map((f) => zipEntryOf(f, cfg.shadersRoot, 'Shaders/'));
  // Keep each runtime texture as a normal ZIP entry. This makes the backup
  // self-contained and lets both ZIP extraction and Harness restore recreate
  // the exact Textures/ tree without an external asset package or helper tool.
  const allTextureFiles = filterEchelonFxFiles(walkFiles(cfg.texturesRoot), cfg.texturesRoot);
  const textureEntries = allTextureFiles.map((f) => zipEntryOf(f, cfg.texturesRoot, 'Textures/'));
  const harnessEntries = [
    ...harnessBackupEntries(harnessRoot, { includeGpuRuntime: opts.includeGpuRuntime }),
    ...qaCoreBackupEntries(path.join(cfg.codebaseRoot, 'qa')),
  ];
  const repositoryEntries = repositoryBackupEntries(cfg.codebaseRoot);
  const markerEntries = getVersionMarkerState(cfg.codebaseRoot).files.map((f) => ({
    path: path.basename(f),
    sourcePath: f,
    mode: fs.statSync(f).mode & 0o777,
  }));
  const entries: ZipEntryInput[] = [
    ...shaderEntries, ...textureEntries, ...harnessEntries, ...repositoryEntries, ...markerEntries,
  ];
  const counts: BackupCounts = {
    shaders: shaderEntries.length,
    textures: textureEntries.length,
    harness: harnessEntries.length,
    repository: repositoryEntries.length,
    markers: markerEntries.length,
  };
  if (entries.length === 0) throw new Error('nothing to back up: Shaders/, Textures/ and qa/integrations/reshade/ contain no files');

  // Write to a temp name first, then rename, so a crash never leaves a
  // truncated archive that looks like a valid backup. A failed write also
  // unlinks the temp file so no stray *.zip.tmp accumulates (it would be
  // ignored by listBackups but would still litter the backup directory).
  const tmpPath = `${zipPath}.tmp`;
  try {
    await zipWriteFileStreaming(tmpPath, entries, { date: now, compressionLevel: 9 });
    fs.renameSync(tmpPath, zipPath);
  } catch (err) {
    try { fs.unlinkSync(tmpPath); } catch { /* best effort */ }
    throw err;
  }

  // Count the archive we just created even when the backing mount's directory
  // listing lags behind the rename (reverting-sandbox upload areas).
  const removedOldest = enforceRetention(dir, cfg.config.backup?.keepMax ?? DEFAULT_KEEP_MAX, [zipPath]);
  return {
    zipPath,
    fileName,
    version: marker,
    entries: entries.length,
    counts,
    bytes: fs.statSync(zipPath).size,
    removedOldest,
  };
}

/** Remove the oldest archives until at most `keepMax` zip files remain in the
 *  backup folder. One folder-wide pool: full and group-scoped archives share
 *  the cap, so the folder never holds more than `keepMax` zip files total.
 *  Returns removed paths. `ensureCounted` lists archives that were just
 *  created by the caller and must be counted even when a laggy backing mount
 *  does not return them from readdirSync yet (reverting-sandbox upload areas
 *  can serve a stale listing immediately after a rename); without this the
 *  retention cap could hold keepMax+1 live archives. */
export function enforceRetention(dir: string, keepMax: number, ensureCounted: string[] = []): string[] {
  if (keepMax < 1) throw new Error(`invalid backup.keepMax: ${keepMax} (must be >= 1)`);
  const all = [
    ...listBackups(dir).map((b) => ({ file: b.file, version: b.version, date: b.date, time: b.time })),
    ...listGroupBackups(dir).map((b) => ({ file: b.file, version: b.version, date: b.date, time: b.time })),
  ];
  for (const extra of ensureCounted) {
    if (!all.some((a) => a.file === extra)) {
      const parsed = parseBackupName(path.basename(extra)) ?? parseGroupBackupName(path.basename(extra));
      if (parsed) all.push({ file: extra, ...parsed });
    }
  }
  // Global sort across the merged pool: listBackups/listGroupBackups are only
  // sorted within their own kind, so the concatenation alone is NOT globally
  // ordered (a sole new full archive would lead the array and be evicted
  // first, deleting the archive that was just created).
  all.sort((a, b) => (a.version - b.version) || (a.date + a.time).localeCompare(b.date + b.time));
  const removed: string[] = [];
  // all.shift() already removes from the array, so all.length is the live pool
  // size — pruning runs until the folder is at the cap.
  while (all.length > keepMax) {
    const oldest = all.shift()!;
    fs.rmSync(oldest.file, { force: true });
    removed.push(oldest.file);
  }
  return removed;
}

/**
 * Create a group-scoped backup archive: Shaders/<Group> (+ its Textures/<Group>
 * tree when present), the Harness source state and the version marker. Named
 * `reshade-shaders-<Group>-vN-yyyymmdd-hhmmss.zip` so full-archive tooling
 * (freshness guard, `backup restore`) never mistakes
 * it for a full archive. The archive does NOT compile standalone on a fresh
 * machine (shared root includes live in Shaders/) — it is a targeted snapshot
 * of one group's own files for review, diffing and targeted restore over an
 * existing tree.
 */
export async function createGroupBackup(
  cfg: ResolvedConfig,
  group: { name: string; dir: string; effectFiles: string[]; presetFiles: string[] },
  opts: { now?: Date; includeGpuRuntime?: boolean } = {},
): Promise<GroupBackupResult> {
  const now = opts.now ?? new Date();
  const { dir } = resolveBackupDir(cfg);
  ensureVaultVisible(dir, { create: true }); // lazy creation + visibility refresh

  let marker = getVersionMarkerState(cfg.codebaseRoot).current;
  if (marker === null) {
    marker = bumpVersionMarker(cfg.codebaseRoot).version;
  }

  const groupSegment = sanitizeGroupName(group.name);
  const fileName = `reshade-shaders-${groupSegment}-v${marker}-${formatBackupStamp(now)}.zip`;
  const zipPath = path.join(dir, fileName);
  if (isFile(zipPath)) {
    throw new Error(
      `backup ${fileName} already exists — a version-${marker} backup was already created in the same second; re-run to retry with a new timestamp`,
    );
  }
  if (!isDir(cfg.shadersRoot) || !isDir(cfg.texturesRoot)) {
    throw new Error(`nothing to back up: ${cfg.shadersRoot} or ${cfg.texturesRoot} does not exist`);
  }
  const harnessRoot = path.join(cfg.codebaseRoot, 'qa', 'integrations', 'reshade');
  if (!isDir(harnessRoot)) {
    throw new Error(`nothing to back up: ${harnessRoot} does not exist — the harness itself lives at <codebase root>/qa/integrations/reshade`);
  }

  const isRootGroup = path.resolve(group.dir) === path.resolve(cfg.shadersRoot);
  const shaderEntries = isRootGroup
    ? filterEchelonFxFiles([...group.effectFiles, ...group.presetFiles], cfg.shadersRoot)
      .map((f) => zipEntryOf(f, cfg.shadersRoot, 'Shaders/'))
    : filterEchelonFxFiles(walkFiles(group.dir), cfg.shadersRoot)
      .map((f) => zipEntryOf(f, cfg.shadersRoot, 'Shaders/'));
  const texDir = path.join(cfg.texturesRoot, isRootGroup ? group.name : path.basename(group.dir));
  // Group archives include the group's complete loose texture directory.
  const textureFiles = isDir(texDir) ? filterEchelonFxFiles(walkFiles(texDir), cfg.texturesRoot) : [];
  const textureEntries = textureFiles.map((f) => zipEntryOf(f, cfg.texturesRoot, 'Textures/'));
  const harnessEntries = [
    ...harnessBackupEntries(harnessRoot, { includeGpuRuntime: opts.includeGpuRuntime }),
    ...qaCoreBackupEntries(path.join(cfg.codebaseRoot, 'qa')),
  ];
  const markerEntries = getVersionMarkerState(cfg.codebaseRoot).files.map((f) => ({
    path: path.basename(f),
    sourcePath: f,
    mode: fs.statSync(f).mode & 0o777,
  }));
  const entries: ZipEntryInput[] = [...shaderEntries, ...textureEntries, ...harnessEntries, ...markerEntries];
  const counts: BackupCounts = {
    shaders: shaderEntries.length,
    textures: textureEntries.length,
    harness: harnessEntries.length,
    repository: 0,
    markers: markerEntries.length,
  };
  if (shaderEntries.length === 0) {
    throw new Error(`nothing to back up: group '${group.name}' has no shader files`);
  }

  const tmpPath = `${zipPath}.tmp`;
  try {
    await zipWriteFileStreaming(tmpPath, entries, { date: now, compressionLevel: 9 });
    fs.renameSync(tmpPath, zipPath);
  } catch (err) {
    try { fs.unlinkSync(tmpPath); } catch { /* best effort */ }
    throw err;
  }

  const removedOldest = enforceRetention(dir, cfg.config.backup?.keepMax ?? DEFAULT_KEEP_MAX, [zipPath]);
  return {
    zipPath,
    fileName,
    version: marker,
    group: group.name,
    entries: entries.length,
    counts,
    bytes: fs.statSync(zipPath).size,
    removedOldest,
  };
}

export interface GroupRestoreResult {
  zipPath: string;
  fileName: string;
  version: number;
  group: string;
  filesRestored: number;
  harnessAndMarkerSkipped: number;
}

/**
 * Restore the most recent group-scoped archive for `groupName`, writing back
 * only its Shaders/**​ and Textures/** entries. The Harness tree and the
 * version marker inside the archive are deliberately skipped: a group restore
 * must never regress harness source or move the marker (the single-marker
 * invariant and the freshness guard stay intact). Use after a group's files
 * were damaged and the newest full archive predates good group state.
 */
export async function restoreLatestGroupBackup(cfg: ResolvedConfig, groupName: string): Promise<GroupRestoreResult> {
  const { dir } = resolveBackupDir(cfg);
  // A stale object-store listing must never hide the newest archive from a
  // restore — refresh visibility first (read-only fast path, never creates).
  ensureVaultVisible(dir);
  const wanted = sanitizeGroupName(groupName);
  const latest = latestGroupBackup(dir, wanted);
  if (!latest) {
    throw new Error(
      `no group backup archive for '${groupName}' in ${dir} — create one with \`harness backup ${groupName}\``,
    );
  }

  const rootAbs = path.resolve(cfg.codebaseRoot);
  let restored = 0;
  let skipped = 0;
  try {
    for await (const entry of zipIterFileEntries(latest.file)) {
      if (!isAllowedBackupEntry(entry.path)) throw new Error(`unexpected entry in group backup archive: ${entry.path}`);
      const isGroupScope = entry.path.startsWith('Shaders/') || entry.path.startsWith('Textures/');
      if (!isGroupScope) { skipped++; continue; }
      const dest = path.resolve(cfg.codebaseRoot, entry.path);
      if (dest !== rootAbs && !dest.startsWith(rootAbs + path.sep)) throw new Error(`unsafe path in group backup archive: ${entry.path}`);
      await zipExtractFile(latest.file, entry, dest);
      restored++;
    }
  } catch (err) {
    throw new EnvironmentError(
      `group backup archive ${path.basename(latest.file)} (v${latest.version}) is unreadable or corrupt: ${(err as Error).message}. ` +
      `Recovery: delete or move the archive out of the backup directory and recreate it with \`harness backup ${groupName}\` from a healthy codebase.`,
    );
  }
  return {
    zipPath: latest.file,
    fileName: path.basename(latest.file),
    version: latest.version,
    group: latest.group,
    filesRestored: restored,
    harnessAndMarkerSkipped: skipped,
  };
}

export interface RestoreResult {
  zipPath: string;
  version: number;
  filesRestored: number;
  markerVersion: number;
}

/** Entry paths a full backup archive may contain. The repository root
 *  allowlist and .github subtree restore workflow/source metadata without
 *  admitting arbitrary files or the .git object database. */
export function isAllowedBackupEntry(p: string): boolean {
  return p.startsWith('Shaders/')
    || p.startsWith('Textures/')
    || p.startsWith('qa/')
    || p.startsWith('.github/')
    || REPOSITORY_ROOT_BACKUP_FILES.has(p)
    || VERSION_MARKER_RE.test(p);
}

/**
 * Restore the most recent backup archive over the codebase root (Shaders/ +
 * Textures/ + qa/integrations/reshade/ + the version marker) and set the version marker to
 * the backup's version. Use after the environment reverted the working
 * codebase.
 *
 * The marker is set explicitly (not merely raised): after a restore the tree
 * IS exactly the backup's state, so the marker must read exactly the
 * backup's version — a single 0-byte file, strays removed. Restoring always
 * extracts the newest archive, so it can never leave the codebase behind the
 * freshness guard.
 */
export async function restoreLatestBackup(cfg: ResolvedConfig): Promise<RestoreResult> {
  const { dir } = resolveBackupDir(cfg);
  // Same stale-listing guard as the group restore: the vault must be visible
  // before the freshness-critical "newest archive" lookup.
  ensureVaultVisible(dir);
  const latest = latestBackup(dir);
  if (!latest) throw new Error(`no backup archives found in ${dir} — nothing to restore`);

  const rootAbs = path.resolve(cfg.codebaseRoot);
  let restored = 0;
  try {
    for await (const entry of zipIterFileEntries(latest.file)) {
      if (!isAllowedBackupEntry(entry.path)) throw new Error(`unexpected entry in backup archive: ${entry.path}`);
      const dest = path.resolve(cfg.codebaseRoot, entry.path);
      if (dest !== rootAbs && !dest.startsWith(rootAbs + path.sep)) throw new Error(`unsafe path in backup archive: ${entry.path}`);
      await zipExtractFile(latest.file, entry, dest);
      restored++;
    }
  } catch (err) {
    throw new EnvironmentError(
      `backup archive ${path.basename(latest.file)} (v${latest.version}) is unreadable or corrupt: ${(err as Error).message}. ` +
      `Recovery: delete or move the archive out of the backup directory (it is superseded by newer backups, or recreate it with \`harness backup\` from a healthy codebase), then restore again - the command picks the most recent intact archive only if the corrupt one is removed first.`);
  }
  setVersionMarker(cfg.codebaseRoot, latest.version);
  return { zipPath: latest.file, version: latest.version, filesRestored: restored, markerVersion: latest.version };
}

export interface FreshnessInfo {
  markerVersion: number | null;
  latestBackup: BackupInfo | null;
  backupDir: BackupDirResolution;
}

/**
 * Guard executed before any sandbox work (prepareSandbox) and before
 * promotion: the version marker must be at least as new as the most recent
 * backup, otherwise the working codebase is a reverted, older state and must
 * be restored first. Throws CodebaseBehindError when behind.
 */
export function assertCodebaseFresh(cfg: ResolvedConfig): FreshnessInfo {
  const backupDir = resolveBackupDir(cfg);
  // Correctness, not only visibility: a stale object-store listing that hides
  // the vault makes latestBackup() return null, which would silently relax
  // the freshness guard ("no backups = fresh") on a reverted codebase. The
  // refresh is probe-first and never creates the directory (read-only call site).
  ensureVaultVisible(backupDir.dir);
  const marker = getVersionMarkerState(cfg.codebaseRoot);
  const latest = latestBackup(backupDir.dir);
  assertMarkerNotBehind(marker.current, latest);
  return { markerVersion: marker.current, latestBackup: latest, backupDir };
}
