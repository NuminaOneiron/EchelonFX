/**
 * provenance-manifest.ts — production-tree provenance manifest (round 8;
 * tier-4 process hardening).
 *
 * Motivation (process lesson, R6/R7 session summaries): the working tree was
 * once silently overwritten by a bulk archive extraction, and the damage was
 * only noticed because a manual grep battery of known fix signatures
 * happened to run afterwards. A manifest pins the exact content of every
 * production file at promotion time; `verify` then detects ANY drift
 * (modified, added, or removed file) in milliseconds — turning the
 * "stale summary" manual ritual into a mechanical gate.
 *
 * Scope: the production shader tree — `<shaders-root>/Shaders/**` and
 * `<shaders-root>/Textures/**` (every file, any extension). Harness
 * artifacts (reports, sandboxes, backups) are deliberately NOT covered:
 * they change on every read-only run by design.
 *
 * The manifest content is fully derived from the tree (path -> sha256 hex +
 * byte length). No timestamps: two `--write` runs over an unchanged tree
 * produce byte-identical manifests (determinism convention).
 *
 * Usage:
 *   bun scripts/provenance-manifest.ts                  verify against manifest
 *   bun scripts/provenance-manifest.ts --write          (re)write the manifest
 *   bun scripts/provenance-manifest.ts --json           machine-readable output
 *   bun scripts/provenance-manifest.ts --self-test      deterministic assertion suite
 *
 * Exit codes: 0 = manifest matches (or --write succeeded),
 *             1 = drift detected or self-test failure, 2 = usage error,
 *             3 = environment (no manifest on verify, corrupt or
 *             schema-incompatible stored manifest).
 * Read-only in verify mode; writes only the manifest file with --write.
 */
import * as crypto from 'node:crypto';
import * as fs from 'node:fs';
import * as path from 'node:path';
import { loadConfigs } from '../tools/harness/src/config.ts';

const MANIFEST_SCHEMA_VERSION = 1;

export interface ProvenanceManifest {
  schemaVersion: number;
  /** sha256 of the sorted "path\0size\0hash\n" record stream (tree fingerprint). */
  fingerprint: string;
  fileCount: number;
  totalBytes: number;
  /** Sorted relative POSIX paths -> {sha256, bytes}. */
  files: Record<string, { sha256: string; bytes: number }>;
}

export interface DriftReport {
  modified: string[];
  added: string[];
  removed: string[];
}

function parseArgs(): { write: boolean; json: boolean; selfTest: boolean } {
  const args = process.argv.slice(2);
  let write = false, json = false, selfTest = false;
  for (let i = 0; i < args.length; i++) {
    if (args[i] === '--write') write = true;
    else if (args[i] === '--json') json = true;
    else if (args[i] === '--self-test') selfTest = true;
    else {
      console.error(`error: unknown argument '${args[i]}'`);
      console.error('usage: provenance-manifest.ts [--write] [--json] [--self-test]');
      process.exit(2);
    }
  }
  return { write, json, selfTest };
}

function listFilesRecursive(root: string, out: string[] = []): string[] {
  let entries: fs.Dirent[];
  try {
    entries = fs.readdirSync(root, { withFileTypes: true });
  } catch {
    return out;
  }
  for (const e of entries) {
    const p = path.join(root, e.name);
    if (e.isDirectory()) listFilesRecursive(p, out);
    else if (e.isFile()) out.push(p);
  }
  return out;
}

/** Build the manifest for the production tree: <codebaseRoot>/Shaders and
 *  <codebaseRoot>/Textures only (qa/plugins/tools/reshade-shader-harness/ and run markers change constantly
 *  by design and are deliberately out of scope). */
export function buildManifestForCodebase(codebaseRoot: string): ProvenanceManifest {
  const files: Record<string, { sha256: string; bytes: number }> = {};
  let totalBytes = 0;
  for (const sub of ['Shaders', 'Textures']) {
    const absPaths = listFilesRecursive(path.join(codebaseRoot, sub)).sort();
    for (const abs of absPaths) {
      const rel = path.relative(codebaseRoot, abs).split(path.sep).join('/');
      const buf = fs.readFileSync(abs);
      const sha256 = crypto.createHash('sha256').update(buf).digest('hex');
      files[rel] = { sha256, bytes: buf.length };
      totalBytes += buf.length;
    }
  }
  const recordStream = Object.keys(files).sort()
    .map((rel) => `${rel}\0${files[rel].bytes}\0${files[rel].sha256}\n`)
    .join('');
  const fingerprint = crypto.createHash('sha256').update(recordStream).digest('hex');
  return { schemaVersion: MANIFEST_SCHEMA_VERSION, fingerprint, fileCount: Object.keys(files).length, totalBytes, files };
}

/** Build the manifest for an arbitrary tree root (used by the self-test). */
export function buildManifest(treeRoot: string): ProvenanceManifest {
  const files: Record<string, { sha256: string; bytes: number }> = {};
  let totalBytes = 0;
  const absPaths = listFilesRecursive(treeRoot).sort();
  for (const abs of absPaths) {
    const rel = path.relative(treeRoot, abs).split(path.sep).join('/');
    const buf = fs.readFileSync(abs);
    const sha256 = crypto.createHash('sha256').update(buf).digest('hex');
    files[rel] = { sha256, bytes: buf.length };
    totalBytes += buf.length;
  }
  const recordStream = Object.keys(files).sort()
    .map((rel) => `${rel}\0${files[rel].bytes}\0${files[rel].sha256}\n`)
    .join('');
  const fingerprint = crypto.createHash('sha256').update(recordStream).digest('hex');
  return { schemaVersion: MANIFEST_SCHEMA_VERSION, fingerprint, fileCount: Object.keys(files).length, totalBytes, files };
}

/** Compare current tree state against a manifest. */
export function diffManifest(current: ProvenanceManifest, stored: ProvenanceManifest): DriftReport {
  const modified: string[] = [], added: string[] = [], removed: string[] = [];
  for (const [rel, meta] of Object.entries(current.files)) {
    const was = stored.files[rel];
    if (!was) added.push(rel);
    else if (was.sha256 !== meta.sha256 || was.bytes !== meta.bytes) modified.push(rel);
  }
  for (const rel of Object.keys(stored.files)) {
    if (!(rel in current.files)) removed.push(rel);
  }
  return { modified: modified.sort(), added: added.sort(), removed: removed.sort() };
}

function manifestEqual(a: ProvenanceManifest, b: ProvenanceManifest): boolean {
  return a.fingerprint === b.fingerprint && a.fileCount === b.fileCount && a.totalBytes === b.totalBytes;
}

function main(): number {
  const { write, json, selfTest } = parseArgs();
  if (selfTest) return selfTestSuite();
  const cfg = loadConfigs(undefined);
  // Production scope is exactly <codebaseRoot>/Shaders and <codebaseRoot>/Textures.
  const manifestPath = path.join(cfg.root, 'artifacts', 'provenance-manifest.json');

  if (write) {
    const manifest = buildManifestForCodebase(cfg.codebaseRoot);
    fs.mkdirSync(path.dirname(manifestPath), { recursive: true });
    fs.writeFileSync(manifestPath, JSON.stringify(manifest, null, 2) + '\n');
    console.log(`provenance manifest written: ${manifest.fileCount} file(s), ${manifest.totalBytes} byte(s)`);
    console.log(`fingerprint: ${manifest.fingerprint}`);
    return 0;
  }

  if (!fs.existsSync(manifestPath)) {
    console.error('error: no provenance manifest found — run once with --write to record the promoted state');
    return 3; // environment missing (exit-code contract: 3 = environment)
  }
  let stored: ProvenanceManifest;
  try {
    stored = JSON.parse(fs.readFileSync(manifestPath, 'utf8')) as ProvenanceManifest;
  } catch (e) {
    console.error(`error: manifest unreadable: ${(e as Error).message}`);
    return 3; // environment (corrupt manifest; exit-code contract: 3 = environment)
  }
  if (stored.schemaVersion !== MANIFEST_SCHEMA_VERSION) {
    console.error(`error: manifest schema ${stored.schemaVersion} not supported (expected ${MANIFEST_SCHEMA_VERSION}) — re-run --write`);
    return 3; // environment (incompatible stored state; exit-code contract: 3 = environment)
  }
  const current = buildManifestForCodebase(cfg.codebaseRoot);
  const drift = diffManifest(current, stored);
  if (json) {
    console.log(JSON.stringify({
      clean: drift.modified.length === 0 && drift.added.length === 0 && drift.removed.length === 0,
      storedFingerprint: stored.fingerprint,
      currentFingerprint: current.fingerprint,
      fileCount: current.fileCount,
      ...drift,
    }, null, 2));
  } else {
    console.log(`provenance verify: ${current.fileCount} file(s) scanned`);
    for (const rel of drift.modified) console.log(`  modified: ${rel}`);
    for (const rel of drift.added) console.log(`  added:    ${rel}`);
    for (const rel of drift.removed) console.log(`  removed:  ${rel}`);
    const clean = drift.modified.length === 0 && drift.added.length === 0 && drift.removed.length === 0;
    console.log(clean ? `fingerprint ${current.fingerprint} matches manifest` : 'DRIFT DETECTED');
  }
  return (drift.modified.length + drift.added.length + drift.removed.length) === 0 ? 0 : 1;
}

// ------------------------------------------------------------------ selftest --
// Deterministic assertion suite over a synthetic tree using the REAL hash
// implementation (node:crypto). No mocks: the same build/diff code paths run
// as in production.
function selfTestSuite(): number {
  const assertions: [string, boolean][] = [];
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'provenance-selftest-'));
  try {
    fs.mkdirSync(path.join(dir, 'a', 'b'), { recursive: true });
    fs.writeFileSync(path.join(dir, 'a', 'one.txt'), 'hello\n');
    fs.writeFileSync(path.join(dir, 'a', 'b', 'two.txt'), 'world\n');
    const m1 = buildManifest(dir);
    assertions.push(['manifest lists all files', m1.fileCount === 2]);
    assertions.push(['fingerprint is 64-hex', /^[0-9a-f]{64}$/.test(m1.fingerprint)]);

    // Determinism: identical tree -> identical manifest bytes.
    const m1again = buildManifest(dir);
    assertions.push(['manifest is deterministic', manifestEqual(m1, m1again)]);

    // Clean verify: no drift.
    const d0 = diffManifest(buildManifest(dir), m1);
    assertions.push(['clean tree verifies with zero drift', d0.modified.length + d0.added.length + d0.removed.length === 0]);

    // Modification detected.
    fs.writeFileSync(path.join(dir, 'a', 'one.txt'), 'hello!\n');
    const d1 = diffManifest(buildManifest(dir), m1);
    assertions.push(['modified file detected', d1.modified.length === 1 && d1.modified[0] === 'a/one.txt']);

    // Addition detected.
    fs.writeFileSync(path.join(dir, 'a', 'new.txt'), 'x');
    const d2 = diffManifest(buildManifest(dir), m1);
    assertions.push(['added file detected', d2.added.length === 1 && d2.added[0] === 'a/new.txt']);

    // Removal detected.
    fs.rmSync(path.join(dir, 'a', 'b', 'two.txt'));
    const d3 = diffManifest(buildManifest(dir), m1);
    assertions.push(['removed file detected', d3.removed.length === 1 && d3.removed[0] === 'a/b/two.txt']);

    // Rebuild after changes -> new fingerprint, differs from the old one.
    const m2 = buildManifest(dir);
    assertions.push(['fingerprint changes when the tree changes', m2.fingerprint !== m1.fingerprint]);

    // Byte-length change with same content length is still caught (sha256 covers content).
    fs.writeFileSync(path.join(dir, 'a', 'one.txt'), 'jello\n');
    const d4 = diffManifest(buildManifest(dir), m1);
    assertions.push(['same-length content change detected', d4.modified.length === 1]);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
  let failed = 0;
  for (const [name, ok] of assertions) {
    console.log(`${ok ? 'ok  ' : 'FAIL'} ${name}`);
    if (!ok) failed++;
  }
  console.log(`provenance-manifest self-test: ${assertions.length - failed}/${assertions.length} passed`);
  return failed === 0 ? 0 : 1;
}

import * as os from 'node:os';
if (import.meta.main) {
  process.exit(main());
}
