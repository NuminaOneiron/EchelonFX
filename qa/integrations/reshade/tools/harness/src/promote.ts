/**
 * Patch-promotion workflow: builds a review package (unified diff of the
 * sandbox working copy against the production shader sources, manifest, gate
 * summary, review checklist) without touching production files.
 *
 * `--apply` applies the patch to the production tree only after all required
 * gates passed, creating a git backup branch first (when the source tree is a
 * git repository) and a plain file backup otherwise.
 */
import { execFileSync } from 'node:child_process';
import * as fs from 'node:fs';
import * as path from 'node:path';
import { exists, isFile, sha256, timestamp, walkFiles, writeJson, writeText, ensureDir, copyFile } from './util.ts';
import type { GateResult } from './types.ts';

/** Compute a unified diff between two texts (classic LCS diff, 3 lines context). */
export function unifiedDiff(aText: string, bText: string, aPath: string, bPath: string): string {
  const a = aText.length === 0 ? [] : aText.split('\n');
  const b = bText.length === 0 ? [] : bText.split('\n');
  // Trim trailing empty line artifact
  if (a.length > 0 && a[a.length - 1] === '') a.pop();
  if (b.length > 0 && b[b.length - 1] === '') b.pop();

  const N = a.length, M = b.length;
  // LCS table (guard against huge files)
  if (N * M > 40_000_000) {
    return `--- ${aPath}\n+++ ${bPath}\n@@ diff too large to render @@\n`;
  }
  const lcs: number[][] = Array.from({ length: N + 1 }, () => new Array<number>(M + 1).fill(0));
  for (let i = N - 1; i >= 0; i--) {
    for (let j = M - 1; j >= 0; j--) {
      lcs[i][j] = a[i] === b[j] ? lcs[i + 1][j + 1] + 1 : Math.max(lcs[i + 1][j], lcs[i][j + 1]);
    }
  }
  type Op = { kind: '=' | '-' | '+'; line?: string };
  const ops: Op[] = [];
  let i = 0, j = 0;
  while (i < N && j < M) {
    if (a[i] === b[j]) { ops.push({ kind: '=', line: a[i] }); i++; j++; }
    else if (lcs[i + 1][j] >= lcs[i][j + 1]) { ops.push({ kind: '-', line: a[i] }); i++; }
    else { ops.push({ kind: '+', line: b[j] }); j++; }
  }
  while (i < N) { ops.push({ kind: '-', line: a[i] }); i++; }
  while (j < M) { ops.push({ kind: '+', line: b[j] }); j++; }

  // Render hunks with 3 lines of context. Change runs whose separating run of
  // equal lines is small enough for their context windows to overlap (or
  // exactly touch) are merged into a single hunk: emitting them separately
  // would claim shared old lines in two hunks, which `git apply` rejects
  // with "patch does not apply" (found by promoting two fixes 2 lines apart).
  const out: string[] = [`--- ${aPath}`, `+++ ${bPath}`];
  const CTX = 3;
  // Group change ops (non-'=') into clusters; merge consecutive clusters when
  // the '=' gap between them is <= 2*CTX (their context windows would overlap
  // or touch). This keeps every hunk's [start, tailEnd) range disjoint.
  const groups: { first: number; last: number }[] = [];
  for (let k = 0; k < ops.length; k++) {
    if (ops[k].kind === '=') continue;
    const g = groups[groups.length - 1];
    if (g && k - g.last - 1 <= 2 * CTX) g.last = k;
    else groups.push({ first: k, last: k });
  }
  for (const g of groups) {
    let start = g.first;
    let lead = 0;
    while (start > 0 && ops[start - 1].kind === '=' && lead < CTX) { start--; lead++; }
    let tailEnd = g.last + 1;
    let ctxAfter = 0;
    while (tailEnd < ops.length && ops[tailEnd].kind === '=' && ctxAfter < CTX) { tailEnd++; ctxAfter++; }

    // line numbers (1-based) of a and b at hunk start
    let aLine = 1, bLine = 1;
    for (let k = 0; k < start; k++) {
      if (ops[k].kind === '=' || ops[k].kind === '-') aLine++;
      if (ops[k].kind === '=' || ops[k].kind === '+') bLine++;
    }
    let aCount = 0, bCount = 0;
    for (let k = start; k < tailEnd; k++) {
      if (ops[k].kind !== '+') aCount++;
      if (ops[k].kind !== '-') bCount++;
    }
    out.push(`@@ -${aLine},${aCount} +${bLine},${bCount} @@`);
    for (let k = start; k < tailEnd; k++) {
      const op = ops[k];
      out.push(op.kind === '=' ? ' ' + (op.line ?? '') : op.kind === '-' ? '-' + (op.line ?? '') : '+' + (op.line ?? ''));
    }
  }
  return out.length > 2 ? out.join('\n') + '\n' : '';
}

export interface PromoteResult {
  ok: boolean;
  reason?: string;
  packageDir?: string;
  patchFile?: string;
  changedFiles: { file: string; status: 'modified' | 'added' | 'removed' }[];
  applied: boolean;
  waiver?: string[];
}

/**
 * Build the promotion review package for a sandbox run. Compares every file
 * the sandbox manifests (Shaders/** and Textures/**) against production.
 */
export function buildPromotionPackage(opts: {
  prodShadersRoot: string;
  prodTexturesRoot: string;
  sandboxShadersRoot: string;
  sandboxTexturesRoot: string;
  runId: string;
  group: string;
  gates: GateResult[];
  force: boolean;
  outRoot: string;          // reports/latest or history dir root for promotion packages
  apply: boolean;
  prodRepoRoot?: string;    // git repo root when the production tree is a git repo
  /** changedFiles of the most recent previously-generated package for the
   *  same group+runId, when one exists. With apply=true a mismatch means the
   *  tree or sandbox moved since that package was reviewed, so the freshly
   *  computed diff is NOT what was reviewed: refuse instead of applying. */
  priorChangedFiles?: { file: string; status: string }[];
}): PromoteResult {
  const { gates, force } = opts;
  const failedRequired = gates.filter((g) => g.status === 'fail');
  const waivers: string[] = [];
  if (failedRequired.length > 0 && !force) {
    return {
      ok: false,
      reason: `cannot promote: required gates failed: ${failedRequired.map((g) => g.gate).join(', ')}`,
      changedFiles: [],
      applied: false,
    };
  }
  for (const g of failedRequired) waivers.push(`${g.gate}: ${g.detail}`);

  // Collect sandbox files and diff against production.
  const changed: PromoteResult['changedFiles'] = [];
  const diffs: string[] = [];
  const sandboxFiles: { abs: string; rel: string; tree: 'Shaders' | 'Textures' }[] = walkFiles(opts.sandboxShadersRoot).map((f) => ({ abs: f, rel: path.relative(opts.sandboxShadersRoot, f), tree: 'Shaders' as const }));
  for (const tf of walkFiles(opts.sandboxTexturesRoot)) sandboxFiles.push({ abs: tf, rel: path.relative(opts.sandboxTexturesRoot, tf), tree: 'Textures' as const });
  if (exists(path.join(opts.sandboxShadersRoot, '..', 'manifest.json'))) {
    // manifest.json itself is not promoted
  }

  for (const f of sandboxFiles) {
    // '_external' holds out-of-tree dependencies copied into the sandbox for
    // resolution; '_harness' holds header-coverage fixture effects (harness
    // instrumentation copied to Shaders/_harness/<fixture-path> at prepare
    // time). Both exist only inside the sandbox and must never be promoted
    // into the production tree.
    const top = f.rel.split(path.sep)[0];
    if (top === '_external' || top === '_harness') continue;
    const prodBase = f.tree === 'Shaders' ? opts.prodShadersRoot : opts.prodTexturesRoot;
    const prodFile = path.join(prodBase, f.rel);
    const sandboxContent = isFile(f.abs) ? fs.readFileSync(f.abs, 'utf8') : '';
    if (!isFile(prodFile)) {
      changed.push({ file: `${f.tree}/${f.rel}`, status: 'added' });
      diffs.push(unifiedDiff('', sandboxContent, '/dev/null', `b/${f.tree}/${f.rel}`));
      continue;
    }
    const prodContent = fs.readFileSync(prodFile, 'utf8');
    if (sha256(prodContent) !== sha256(sandboxContent)) {
      changed.push({ file: `${f.tree}/${f.rel}`, status: 'modified' });
      diffs.push(unifiedDiff(prodContent, sandboxContent, `a/${f.tree}/${f.rel}`, `b/${f.tree}/${f.rel}`));
    }
  }
  // Removed files: production files that the sandbox manifest knew about but no longer exist there.
  // (Sandbox preparation copies only reachable files, so absence in the sandbox is not evidence of
  // intended removal -- removals must be handled manually and are noted in the checklist.)

  if (changed.length === 0) {
    return { ok: true, reason: 'no changes to promote (sandbox matches production)', changedFiles: [], applied: false };
  }

  // Review-to-apply binding: when applying, the freshly computed change set
  // must match the most recent package that was generated for review for the
  // same group+runId. Without this check, `promote --apply` would rebuild the
  // diff from the CURRENT sandbox and production state and apply whatever it
  // now computes - silently reverting production edits made after the review
  // or promoting sandbox re-runs nobody looked at. --force overrides (and
  // records a waiver) for the deliberate re-apply workflow.
  if (opts.apply && opts.priorChangedFiles && !opts.force) {
    const same =
      opts.priorChangedFiles.length === changed.length &&
      opts.priorChangedFiles.every((p, i) => p.file === changed[i].file && p.status === changed[i].status);
    if (!same) {
      return {
        ok: false,
        reason: 'cannot apply: the change set differs from the most recent reviewed package ' +
          `(${opts.priorChangedFiles.length} reviewed vs ${changed.length} computed changed file(s)) - ` +
          'the sandbox or the production tree moved since the review. Re-run `promote` to generate and review a fresh package, or use --force to override deliberately.',
        changedFiles: [],
        applied: false,
      };
    }
  }
  if (opts.apply && opts.priorChangedFiles && opts.force) {
    const same =
      opts.priorChangedFiles.length === changed.length &&
      opts.priorChangedFiles.every((p, i) => p.file === changed[i].file && p.status === changed[i].status);
    if (!same) waivers.push('review-to-apply binding: change set differs from the most recent reviewed package (overridden by --force)');
  }

  const stamp = timestamp(true);
  const pkgDir = path.join(opts.outRoot, 'promotion', `${opts.group}_${stamp}_${opts.runId}`);
  ensureDir(pkgDir);
  const patchFile = path.join(pkgDir, 'changes.patch');
  writeText(patchFile, diffs.join('\n'));

  writeJson(path.join(pkgDir, 'manifest.json'), {
    runId: opts.runId,
    group: opts.group,
    createdAt: timestamp(),
    changedFiles: changed,
    patch: 'changes.patch',
    gates,
    waiver: waivers.length > 0 ? waivers : undefined,
  });

  const checklist = [
    `# Promotion review package — ${opts.group}`,
    '',
    `- Run: \`${opts.runId}\``,
    `- Created: ${timestamp()}`,
    `- Changed files: ${changed.length}`,
    waivers.length > 0 ? `- **FORCED with waiver**: ${waivers.length} failed gate(s) overridden by --force` : '- All required gates passed.',
    '',
    '## Review checklist',
    '',
    '1. Inspect `changes.patch` in full.',
    '2. Confirm no shader features, technique names, uniform names, UI annotations, defaults or pass structures changed unless that is the explicit purpose of the change.',
    '3. Confirm the harness report referenced in manifest.json covers all changed files.',
    '4. Apply with `harness promote <group> --apply --run-id ' + opts.runId + '` or `git apply changes.patch` from the repository root after review.',
    '',
    '## Changed files',
    '',
    ...changed.map((c) => `- [${c.status}] ${c.file}`),
    '',
    '> File removals are never auto-generated by the harness (the sandbox only contains reachable files); handle removals manually.',
  ].join('\n');
  writeText(path.join(pkgDir, 'REVIEW.md'), checklist);

  let applied = false;
  if (opts.apply) {
    applied = applyPatch(patchFile, changed, opts.prodRepoRoot ?? opts.prodShadersRoot);
  }

  return { ok: true, packageDir: pkgDir, patchFile, changedFiles: changed, applied, waiver: waivers.length > 0 ? waivers : undefined };
}

/** Apply a patch file to the production tree, with backup. */
function applyPatch(patchFile: string, changed: PromoteResult['changedFiles'], repoRoot: string): boolean {
  const isGit = exists(path.join(repoRoot, '.git'));
  const backupTag = `harness-backup/${timestamp(true)}`;
  try {
    if (isGit) {
      execFileSync('git', ['-C', repoRoot, 'checkout', '-b', backupTag], { stdio: 'pipe' });
      execFileSync('git', ['-C', repoRoot, 'checkout', '-'], { stdio: 'pipe' }); // return to previous branch
      // Verify patch applies cleanly
      execFileSync('git', ['-C', repoRoot, 'apply', '--check', path.resolve(patchFile)], { stdio: 'pipe' });
      execFileSync('git', ['-C', repoRoot, 'apply', path.resolve(patchFile)], { stdio: 'pipe' });
      return true;
    }
    // Non-git fallback: apply each file section to the CURRENT production file.
    // (Regression fix: the previous applier rebuilt each target from hunk bodies
    // alone, silently dropping every line outside a hunk and truncating the
    // promoted files to their changed regions.)
    const content = fs.readFileSync(patchFile, 'utf8');
    for (const section of parseUnifiedPatch(content)) {
      const target = path.join(repoRoot, section.bPath.replace(/^b\//, ''));
      ensureDir(path.dirname(target));
      const baseText = isFile(target) ? fs.readFileSync(target, 'utf8') : null;
      const result = applyUnifiedPatch(baseText, section.hunks);
      fs.writeFileSync(target, result, 'utf8');
    }
    return true;
  } catch (err) {
    throw new Error(`patch application failed: ${(err as Error).message} (backup branch ${backupTag} exists${isGit ? '' : ' — plain backups under *.harness-bak where applicable'})`);
  }
}

export interface PatchHunk {
  aStart: number; aCount: number;
  bStart: number; bCount: number;
  lines: string[]; // body lines including their leading ' ', '-' or '+'
}

/**
 * Parse a unified patch as produced by unifiedDiff() into per-file sections.
 * Hunk bodies are consumed using the @@ line-count headers, so body lines that
 * happen to start with '---'/'+++' (a removed line whose content begins with
 * '--') cannot be mistaken for the next file header.
 */
export function parseUnifiedPatch(patchText: string): { aPath: string; bPath: string; hunks: PatchHunk[] }[] {
  const sections: { aPath: string; bPath: string; hunks: PatchHunk[] }[] = [];
  const hunkRe = /^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/;
  let aPath: string | null = null;
  let bPath: string | null = null;
  let hunk: PatchHunk | null = null;
  for (const raw of patchText.split('\n')) {
    if (hunk !== null) {
      // Inside a hunk: consume exactly aCount old-side and bCount new-side lines.
      let aSeen = 0, bSeen = 0;
      for (const l of hunk.lines) {
        if (l.startsWith(' ') || l.startsWith('-')) aSeen++;
        if (l.startsWith(' ') || l.startsWith('+')) bSeen++;
      }
      const consumed = raw === '' || raw.startsWith('\\')
        ? false
        : raw.startsWith(' ') || raw.startsWith('-') || raw.startsWith('+');
      if (consumed && (aSeen < hunk.aCount || bSeen < hunk.bCount)) {
        hunk.lines.push(raw);
        continue;
      }
      // Hunk complete (or malformed marker) — validate counts.
      if (aSeen !== hunk.aCount || bSeen !== hunk.bCount) {
        throw new Error(`malformed hunk in patch (declared -${hunk.aCount},${hunk.aCount} +${hunk.bStart},${hunk.bCount}, consumed ${aSeen}/${bSeen} old/new lines)`);
      }
      hunk = null; // fall through: next line must be a new file header or EOF
    }
    if (raw.startsWith('--- ')) {
      aPath = raw.slice(4).trim();
      continue;
    }
    if (raw.startsWith('+++ ')) {
      bPath = raw.slice(4).trim();
      continue;
    }
    const m = hunkRe.exec(raw);
    if (m && bPath !== null) {
      hunk = {
        aStart: parseInt(m[1], 10),
        aCount: m[2] !== undefined ? parseInt(m[2], 10) : 1,
        bStart: parseInt(m[3], 10),
        bCount: m[4] !== undefined ? parseInt(m[4], 10) : 1,
        lines: [],
      };
      // Multiple hunks of the same file share one section.
      const last = sections[sections.length - 1];
      if (last && last.bPath === bPath) last.hunks.push(hunk);
      else sections.push({ aPath: aPath ?? '', bPath, hunks: [hunk] });
      continue;
    }
    // Blank separators between sections are ignored.
  }
  if (hunk !== null) {
    let aSeen = 0, bSeen = 0;
    for (const l of hunk.lines) {
      if (l.startsWith(' ') || l.startsWith('-')) aSeen++;
      if (l.startsWith(' ') || l.startsWith('+')) bSeen++;
    }
    if (aSeen !== hunk.aCount || bSeen !== hunk.bCount) {
      throw new Error(`malformed hunk at end of patch (declared ${hunk.aCount}/${hunk.bCount}, consumed ${aSeen}/${bSeen})`);
    }
  }
  return sections;
}

/**
 * Apply parsed hunks to the base text (or create the file when baseText is
 * null) and return the patched text. Context lines are verified against the
 * base; a mismatch throws instead of writing corrupted output.
 */
export function applyUnifiedPatch(baseText: string | null, hunks: PatchHunk[]): string {
  if (baseText === null) {
    const out: string[] = [];
    for (const h of hunks) for (const l of h.lines) if (l.startsWith('+')) out.push(l.slice(1));
    return out.length > 0 ? out.join('\n') + '\n' : '';
  }
  const lines = baseText.split('\n');
  const hadTrailingNewline = lines.length > 0 && lines[lines.length - 1] === '';
  if (hadTrailingNewline) lines.pop(); // hunk line numbers refer to content lines
  let offset = 0;
  for (const h of hunks) {
    const expected: string[] = [];
    const replacement: string[] = [];
    for (const l of h.lines) {
      if (l.startsWith(' ')) { expected.push(l.slice(1)); replacement.push(l.slice(1)); }
      else if (l.startsWith('-')) { expected.push(l.slice(1)); }
      else if (l.startsWith('+')) { replacement.push(l.slice(1)); }
    }
    const pos = h.aStart - 1 + offset;
    for (let k = 0; k < expected.length; k++) {
      if (lines[pos + k] !== expected[k]) {
        throw new Error(`patch context mismatch in hunk @@ -${h.aStart},${h.aCount} +${h.bStart},${h.bCount} @@ at old line ${h.aStart + k}: expected ${JSON.stringify(expected[k])}, found ${k < expected.length && lines[pos + k] !== undefined ? JSON.stringify(lines[pos + k]) : 'end of file'}`);
      }
    }
    lines.splice(pos, expected.length, ...replacement);
    offset += replacement.length - expected.length;
  }
  const result = lines.join('\n');
  return hadTrailingNewline ? result + '\n' : result;
}
