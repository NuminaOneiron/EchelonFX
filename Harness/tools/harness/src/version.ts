/**
 * Version marker tool: tracks harness runs and executions.
 *
 * A single 0-byte marker file `version-N` lives at the root of the codebase
 * (the parent directory of `Shaders/`, i.e. the repository root). N starts at
 * 1 and is incremented by exactly 1 every time a test or tool completes in
 * the harness — the file is created on first execution and replaced on every
 * subsequent one, so exactly one marker file exists at any time.
 *
 * Purpose: the marker number records how far the working codebase has
 * progressed. If the environment reverts the filesystem to an earlier point
 * in time, the marker number (missing or lower than expected) reveals it —
 * see assertMarkerNotBehind() and backup.ts (assertCodebaseFresh) for the
 * guard that refuses sandbox work on a reverted codebase, and
 * docs/VERSIONING-AND-BACKUPS.md for the full workflow.
 */
import * as fs from 'node:fs';
import * as path from 'node:path';
import { isDir } from './util.ts';

/** Marker file names look like `version-1`, `version-2`, ... */
export const VERSION_MARKER_RE = /^version-(\d+)$/;
export const MIN_MARKER_VERSION = 1;

export interface VersionMarkerState {
  /** Highest marker number found, or null when no marker exists. */
  current: number | null;
  /** Absolute paths of every marker file found (normally exactly one). */
  files: string[];
}

/** Read the marker state at the given codebase root. */
export function getVersionMarkerState(codebaseRoot: string): VersionMarkerState {
  const files: string[] = [];
  let current: number | null = null;
  if (!isDir(codebaseRoot)) return { current: null, files };
  let entries: fs.Dirent[] = [];
  try {
    entries = fs.readdirSync(codebaseRoot, { withFileTypes: true });
  } catch {
    return { current: null, files };
  }
  for (const e of entries) {
    if (!e.isFile()) continue;
    const m = VERSION_MARKER_RE.exec(e.name);
    if (!m) continue;
    files.push(path.join(codebaseRoot, e.name));
    const v = parseInt(m[1], 10);
    if (current === null || v > current) current = v;
  }
  return { current, files };
}

/**
 * Set the marker to exactly `version` (0 bytes). Creates the file, or
 * replaces it if it already exists; every other marker file is removed so a
 * single marker remains. Returns the marker file path.
 */
export function setVersionMarker(codebaseRoot: string, version: number): string {
  if (!Number.isInteger(version) || version < MIN_MARKER_VERSION) {
    throw new Error(`invalid version marker number: ${version} (must be an integer >= ${MIN_MARKER_VERSION})`);
  }
  const target = path.join(codebaseRoot, `version-${version}`);
  fs.mkdirSync(codebaseRoot, { recursive: true });
  for (const f of getVersionMarkerState(codebaseRoot).files) {
    if (f !== target) fs.rmSync(f, { force: true });
  }
  fs.writeFileSync(target, ''); // create or replace: always 0 bytes
  return target;
}

/**
 * Record a completed harness test/tool execution: increments the marker by 1
 * (first execution produces `version-1`, the next `version-2`, and so on).
 */
export function bumpVersionMarker(codebaseRoot: string): { version: number; file: string } {
  const { current } = getVersionMarkerState(codebaseRoot);
  const version = (current ?? 0) + 1;
  return { version, file: setVersionMarker(codebaseRoot, version) };
}

/**
 * Re-align the marker after a manual restore from a backup: raises the marker
 * to `minVersion` when it is lower (or missing); never lowers it.
 */
export function syncVersionMarker(codebaseRoot: string, minVersion: number): { version: number; changed: boolean } {
  const { current } = getVersionMarkerState(codebaseRoot);
  const version = Math.max(current ?? 0, minVersion);
  const changed = current === null || version !== current;
  if (changed) setVersionMarker(codebaseRoot, version);
  return { version, changed };
}

/** Thrown when the working codebase is behind the most recent backup. */
export class CodebaseBehindError extends Error {
  readonly markerVersion: number | null;
  readonly backupVersion: number;
  readonly backupFile: string;

  constructor(markerVersion: number | null, backup: { version: number; file: string }) {
    const markerDesc = markerVersion === null ? 'no version marker file exists' : `the version marker is version-${markerVersion}`;
    super(
      `CODEBASE BEHIND: ${markerDesc}, but the most recent backup is version ${backup.version} (${path.basename(backup.file)}). ` +
      'The current working codebase was reverted to an earlier state and must be restored before any sandbox work continues. ' +
      `Restore it with: harness backup restore  (or manually unzip ${backup.file} over the codebase root, then run: harness version sync). ` +
      'Refusing to create sandbox files until the codebase is restored.',
    );
    this.name = 'CodebaseBehindError';
    this.markerVersion = markerVersion;
    this.backupVersion = backup.version;
    this.backupFile = backup.file;
  }
}

/**
 * Freshness contract: the marker number must be higher than or equal to the
 * most recent backup's version number before working in the harness sandbox.
 * Throws CodebaseBehindError when the codebase is behind; no-op when there
 * are no backups yet.
 */
export function assertMarkerNotBehind(
  markerVersion: number | null,
  backup: { version: number; file: string } | null,
): void {
  if (backup === null) return;
  if (markerVersion === null || markerVersion < backup.version) {
    throw new CodebaseBehindError(markerVersion, backup);
  }
}
