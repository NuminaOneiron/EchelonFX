/**
 * Dead-export detector (codified battle-test tool; plan item H9).
 * Deterministic: an export is dead iff every identifier occurrence outside its
 * own balanced declaration span (doc comment included) lies inside the balanced
 * declaration span of another export that is itself dead (fixpoint).
 * Run: bun scripts/audit-dead-exports.ts [harnessToolDir]
 * Expected on the production tree before H6a: the 16 symbols of plan §4 H6a.
 * Expected after H6a: "no dead exports".
 *
 * Round-5 standardization: the module is import-safe — argument handling and
 * the tree walk live inside functions guarded by `import.meta.main`, and the
 * core analysis is exported (`collectDeadExports`) so other tools/tests can
 * drive it without side effects. Output format is unchanged.
 */
import * as fs from 'node:fs';
import * as path from 'node:path';

interface Symbol { name: string; file: string; decl: string; key: string; span: { start: number; end: number }; }

/** Balanced span of a declaration: from the end of its preceding doc comment to the balanced close. */
export function declSpan(text: string, declIdx: number): { start: number; end: number } {
  // include a directly-preceding doc/line comment block
  let start = declIdx;
  while (true) {
    const ws = text.lastIndexOf('\n', start - 2);
    if (ws === -1) break;
    const line = text.slice(ws + 1, start).trim();
    if (line.startsWith('*') || line.startsWith('/*') || line.startsWith('//') || line === '') {
      if (line === '') { start = ws + 1; continue; } // blank line: keep scanning (harmless whitespace)
      start = ws + 1;
    } else break;
  }
  // A brace-balanced close is used only when the first '{' precedes the
  // statement's terminating ';' (functions/interfaces/classes/enums/objects);
  // otherwise the declaration ends at the ';' (type aliases, simple consts).
  const termSemi = text.indexOf(';', declIdx);
  const braceStart = text.indexOf('{', declIdx);
  let end: number;
  if (braceStart !== -1 && braceStart < declIdx + 4000 && (termSemi === -1 || braceStart < termSemi)) {
    let depth = 0;
    let found = -1;
    for (let i = braceStart; i < text.length; i++) {
      if (text[i] === '{') depth++;
      else if (text[i] === '}') { depth--; if (depth === 0) { found = i; break; } }
    }
    end = found !== -1 ? found : Math.min(text.length, braceStart + 2000);
  } else {
    end = termSemi === -1 ? declIdx : termSemi;
  }
  return { start, end };
}

/** Scan a tool directory tree (src/ + bin/ + ../scripts) and run the fixpoint
 *  dead-export analysis. Returns the sorted list of dead export keys. */
export function collectDeadExports(root: string): { fileCount: number; symbolCount: number; dead: string[] } {
  const files: string[] = [];
  const collect = (dir: string): void => {
    if (!fs.existsSync(dir)) return;
    for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
      const p = path.join(dir, e.name);
      if (e.isDirectory()) collect(p);
      else if (e.isFile() && e.name.endsWith('.ts')) files.push(p);
    }
  };
  collect(path.join(root, 'src'));
  collect(path.join(root, 'bin'));
  const scripts = path.join(root, '..', '..', 'scripts');
  if (fs.existsSync(scripts)) {
    for (const e of fs.readdirSync(scripts, { withFileTypes: true })) {
      if (e.isFile() && e.name.endsWith('.ts') && e.name !== 'audit-dead-exports.ts') files.push(path.join(scripts, e.name));
    }
  }
  const texts = new Map<string, string>();
  for (const f of files) texts.set(f, fs.readFileSync(f, 'utf8'));

  const symbols: Symbol[] = [];
  const declRe = /export\s+(?:async\s+)?(?:function|const|interface|class|type|enum)\s+([A-Za-z_][A-Za-z0-9_]*)/g;

  for (const [f, text] of texts) {
    let m: RegExpExecArray | null;
    const re = new RegExp(declRe.source, 'g');
    while ((m = re.exec(text)) !== null) {
      const name = m[1];
      symbols.push({ name, file: f, decl: m[0], key: `${path.relative(root, f)}::${name}`, span: declSpan(text, m.index) });
    }
  }

  const wordRe = (name: string): RegExp => new RegExp(`\\b${name.replace(/\$/g, '\\$')}\\b`, 'g');
  const allOccurrences = new Map<string, { file: string; start: number }[]>();
  for (const s of symbols) {
    const occ: { file: string; start: number }[] = [];
    for (const [f, text] of texts) {
      const re = wordRe(s.name);
      let m: RegExpExecArray | null;
      while ((m = re.exec(text)) !== null) occ.push({ file: f, start: m.index });
    }
    allOccurrences.set(s.key, occ);
  }
  const spansByFile = new Map<string, Symbol[]>();
  for (const s of symbols) {
    if (!spansByFile.has(s.file)) spansByFile.set(s.file, []);
    spansByFile.get(s.file)!.push(s);
  }

  const dead = new Set<string>();
  let changed = true;
  while (changed) {
    changed = false;
    for (const s of symbols) {
      if (dead.has(s.key)) continue;
      const outside = (allOccurrences.get(s.key) ?? []).filter((o) => !(o.file === s.file && o.start >= s.span.start && o.start <= s.span.end));
      const onlyInDead = outside.every((o) => {
        const covering = (spansByFile.get(o.file) ?? []).find((d) => d.key !== s.key && o.start >= d.span.start && o.start <= d.span.end);
        return covering !== undefined && dead.has(covering.key);
      });
      if (onlyInDead) { dead.add(s.key); changed = true; }
    }
  }

  return { fileCount: files.length, symbolCount: symbols.length, dead: [...dead].sort() };
}

// ------------------------------------------------------------------- driver --
// Guard: only run when executed directly. Importing this module (e.g. from a
// test or another audit) must NOT trigger the tree run.
if (import.meta.main) {
  // Flag handling per the tooling conventions: unknown flags are a usage
  // error (exit 2). The documented forms are the standard `--root DIR` and
  // the legacy bare positional (kept for compatibility); with neither, the
  // harness tree is audited (the historical default).
  let rootArg: string | null = null;
  const argv = process.argv.slice(2);
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === '--root') {
      if (i + 1 >= argv.length) {
        console.error("error: --root requires a directory argument");
        console.error('usage: audit-dead-exports.ts [--root DIR]');
        process.exit(2);
      }
      rootArg = argv[++i];
    } else if (argv[i].startsWith('--')) {
      console.error(`error: unknown argument '${argv[i]}'`);
      console.error('usage: audit-dead-exports.ts [--root DIR]');
      process.exit(2);
    } else {
      rootArg = argv[i]; // legacy bare positional
    }
  }
  const root = path.resolve(rootArg ?? path.join(import.meta.dir, '..', 'tools', 'harness'));
  const { fileCount, symbolCount, dead } = collectDeadExports(root);
  console.log(`scanned ${fileCount} .ts files, ${symbolCount} exports`);
  console.log(dead.length === 0 ? 'no dead exports' : 'dead exports:');
  for (const k of dead) console.log('  ' + k);
}
