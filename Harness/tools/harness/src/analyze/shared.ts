/**
 * Shared static-analysis helpers: literal parsing, operator/intrinsic token
 * scanning that is aware of string literals, and body-span utilities.
 */

export interface NumberLiteral {
  value: number;
  isLiteral: true;
}

/** Try to parse an FX expression as a single numeric literal (allows unary +/-). */
/** Split a parenthesized argument list body at top-level commas. */
export function splitTopLevel(s: string): string[] {
  const out: string[] = [];
  let depth = 0;
  let start = 0;
  for (let i = 0; i < s.length; i++) {
    const c = s[i];
    if (c === '"') {
      i++;
      while (i < s.length && s[i] !== '"') {
        if (s[i] === '\\') i++;
        i++;
      }
      continue;
    }
    if (c === '(' || c === '[' || c === '{') depth++;
    else if (c === ')' || c === ']' || c === '}') depth--;
    else if (c === ',' && depth === 0) {
      out.push(s.slice(start, i));
      start = i + 1;
    }
  }
  out.push(s.slice(start));
  return out;
}

export function parseLiteral(expr: string): NumberLiteral | null {
  const m = /^([+-]?(?:0[xX][0-9a-fA-F]+|(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?))[fFhHlLuU]*$/.exec(expr.trim());
  if (!m) return null;
  let v: number;
  try {
    v = Number(m[1]);
    if (!Number.isFinite(v)) return null;
  } catch {
    return null;
  }
  return { value: v, isLiteral: true };
}

export interface ScanHit {
  kind: 'operator' | 'call';
  name: string;        // operator symbol or callee name
  pos: number;
  args?: string[];     // top-level comma-split arguments for calls
  argsStart?: number;
  endPos?: number;     // exclusive end of the call; used for query-specific nesting
}

const IDENT_START = /[A-Za-z_]/;
const IDENT_BODY = /[A-Za-z0-9_]/;

/**
 * Index selected call families and operators while continuing through call
 * arguments. Query-time filtering suppresses nested hits only when the outer
 * call belongs to that query, preserving the historical scanCode semantics.
 */
function scanCodeInternal(text: string, indexedCalls: Set<string> | null): ScanHit[] {
  const hits: ScanHit[] = [];
  const n = text.length;
  let i = 0;
  while (i < n) {
    const c = text[i];
    // strings
    if (c === '"') {
      i++;
      while (i < n && text[i] !== '"') {
        if (text[i] === '\\') i++;
        i++;
      }
      i++;
      continue;
    }
    // comments (defensive)
    if (c === '/' && text[i + 1] === '/') {
      while (i < n && text[i] !== '\n') i++;
      continue;
    }
    if (c === '/' && text[i + 1] === '*') {
      i += 2;
      while (i < n && !(text[i] === '*' && text[i + 1] === '/')) i++;
      i += 2;
      continue;
    }
    // identifiers / potential calls
    if (IDENT_START.test(c)) {
      let j = i + 1;
      while (j < n && IDENT_BODY.test(text[j])) j++;
      const name = text.slice(i, j);
      let k = j;
      while (k < n && (text[k] === ' ' || text[k] === '\t')) k++;
      if ((indexedCalls === null || indexedCalls.has(name)) && text[k] === '(') {
        // parse balanced argument list
        let depth = 0;
        const args: string[] = [];
        let argStart = k + 1;
        let p = k;
        while (p < n) {
          const ch = text[p];
          if (ch === '"') {
            const q = ch;
            p++;
            while (p < n && text[p] !== q) {
              if (text[p] === '\\') p++;
              p++;
            }
            p++;
            continue;
          }
          if (ch === '(') { depth++; p++; continue; }
          if (ch === ')') {
            depth--;
            if (depth === 0) {
              args.push(text.slice(argStart, p));
              p++;
              break;
            }
            p++;
            continue;
          }
          if (depth === 1 && ch === ',') {
            args.push(text.slice(argStart, p));
            argStart = p + 1;
          }
          p++;
        }
        hits.push({ kind: 'call', name, pos: i, args, argsStart: k + 1, endPos: p });
        // Continue at the opening parenthesis. The full index must retain
        // nested candidate calls so each analyzer can apply its own wanted
        // set without an unrelated outer intrinsic hiding them.
        i = j;
        continue;
      }
      i = j;
      continue;
    }
    // operators
    if (c === '/' || c === '%' || c === '&' || c === '|' || c === '^' || c === '<' || c === '>') {
      const c2 = text[i + 1] ?? '';
      if ((c === '&' && c2 === '&') || (c === '|' && c2 === '|')) { i += 2; continue; }
      if (c === '<' && c2 === '<') { hits.push({ kind: 'operator', name: '<<', pos: i }); i += 2; continue; }
      if (c === '>' && c2 === '>') { hits.push({ kind: 'operator', name: '>>', pos: i }); i += 2; continue; }
      if (c2 === '=') { i += 2; continue; } // <= >= == != etc. handled for other chars below
      if (c === '/' || c === '%') { hits.push({ kind: 'operator', name: c, pos: i }); i++; continue; }
      if (c === '&' || c === '|' || c === '^') { hits.push({ kind: 'operator', name: c, pos: i }); i++; continue; }
      i++;
      continue;
    }
    if (c === '!' && text[i + 1] === '=') { i += 2; continue; }
    if (c === '=' && text[i + 1] === '=') { i += 2; continue; }
    i++;
  }
  return hits;
}


/** Apply the legacy query semantics to source-ordered lexical candidates. */
function selectScanHits(
  hits: ScanHit[],
  wantedCalls: Set<string>,
  start = 0,
  end = Number.POSITIVE_INFINITY,
): ScanHit[] {
  const out: ScanHit[] = [];
  let lo = 0;
  let hi = hits.length;
  while (lo < hi) {
    const mid = (lo + hi) >>> 1;
    if (hits[mid].pos < start) lo = mid + 1;
    else hi = mid;
  }
  for (let i = lo; i < hits.length; i++) {
    const hit = hits[i];
    if (hit.pos >= end) break;
    if (hit.kind === 'operator') {
      out.push(hit);
      continue;
    }
    if (!wantedCalls.has(hit.name)) continue;
    out.push(hit);
    const skipUntil = Math.min(end, hit.endPos ?? hit.pos);
    // A wanted outer call owns its argument list for this query. Nested
    // calls/operators are suppressed exactly as in the original scanner.
    while (i + 1 < hits.length && hits[i + 1].pos < skipUntil) i++;
  }
  return out;
}

/**
 * Per-translation-unit lexical index. The expensive string/comment-aware walk
 * is performed once, then analyzers select the call families they need from
 * the immutable hit list. Line starts are shared with diagnostics/snippets.
 */
export class LexicalIndex {
  readonly text: string;
  readonly lineStarts: number[];
  private readonly hits: ScanHit[];

  constructor(text: string, indexedCalls: ReadonlySet<string>) {
    this.text = text;
    this.lineStarts = [0];
    for (let i = 0; i < text.length; i++) if (text.charCodeAt(i) === 10) this.lineStarts.push(i + 1);
    // Only parse argument lists for call families consumed by analyzers;
    // operators are always indexed. This avoids retaining generic call trees.
    this.hits = scanCodeInternal(text, new Set(indexedCalls));
  }

  scan(wantedCalls: Set<string>): ScanHit[] {
    return selectScanHits(this.hits, wantedCalls);
  }

  /** Select hits in an absolute source range and return range-relative offsets. */
  scanRange(start: number, end: number, wantedCalls: Set<string>): ScanHit[] {
    return selectScanHits(this.hits, wantedCalls, start, end).map((hit) => ({
      ...hit,
      pos: hit.pos - start,
      ...(hit.argsStart === undefined ? {} : { argsStart: hit.argsStart - start }),
      ...(hit.endPos === undefined ? {} : { endPos: hit.endPos - start }),
    }));
  }
}

/** Scan source, reusing the unit index when the caller has one. */
export function scanCode(text: string, wantedCalls: Set<string>, index?: LexicalIndex): ScanHit[] {
  if (index && index.text === text) return index.scan(wantedCalls);
  return selectScanHits(scanCodeInternal(text, wantedCalls), wantedCalls);
}

/** Read the numeric token immediately following an operator position. */
export function numberAfter(text: string, pos: number): NumberLiteral | null {
  let i = pos + 1;
  const n = text.length;
  while (i < n && (text[i] === ' ' || text[i] === '\t' || text[i] === '\n' || text[i] === '\r')) i++;
  if (i >= n) return null;
  let j = i;
  if (text[j] === '+' || text[j] === '-') j++;
  const m = /^(0[xX][0-9a-fA-F]+|(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)[fFhHlLuU]*/.exec(text.slice(j, j + 64));
  if (!m) return null;
  const v = Number(m[1]);
  if (!Number.isFinite(v)) return null;
  return { value: v, isLiteral: true };
}

/**
 * Find matching close-brace index for an open-brace at position openPos.
 * String literals and (defensively) comments are skipped so a brace inside
 * them can never truncate or extend the reported span, and the scan always
 * terminates. Returns -1 only when the region ends with unbalanced braces.
 */
export function matchBrace(text: string, openPos: number): number {
  let depth = 0;
  const n = text.length;
  for (let i = openPos; i < n; i++) {
    const c = text[i];
    if (c === '"') {
      i++;
      while (i < n && text[i] !== '"') {
        if (text[i] === '\\') i++;
        i++;
      }
      continue;
    }
    if (c === '/' && text[i + 1] === '/') {
      while (i < n && text[i] !== '\n') i++;
      continue;
    }
    if (c === '/' && text[i + 1] === '*') {
      i += 2;
      while (i < n && !(text[i] === '*' && text[i + 1] === '/')) i++;
      i++;
      continue;
    }
    if (c === '{') depth++;
    else if (c === '}') {
      depth--;
      if (depth === 0) return i;
    }
  }
  return -1;
}

/** Extract [start,end] spans of loop bodies (for/while) in a text region. */
export function loopSpans(text: string): [number, number][] {
  const spans: [number, number][] = [];
  const re = /\b(for|while)\s*\(/g;
  let m: RegExpExecArray | null;
  while ((m = re.exec(text)) !== null) {
    let depth = 0;
    let p = m.index + m[0].length - 1;
    for (; p < text.length; p++) {
      if (text[p] === '(') depth++;
      else if (text[p] === ')') { depth--; if (depth === 0) break; }
    }
    let q = p + 1;
    while (q < text.length && /\s/.test(text[q])) q++;
    if (text[q] === '{') {
      const end = matchBrace(text, q);
      if (end > q) spans.push([q, end]);
      // Progress guarantee: an unbalanced region (-1) must never reset the
      // regex scan (end + 1 would become 0 and loop forever on mutated text).
      re.lastIndex = (end > q ? end : q) + 1;
    } else {
      let e = q;
      while (e < text.length && text[e] !== ';' && text[e] !== '{') e++;
      spans.push([q, e]);
      re.lastIndex = e;
    }
  }
  return spans;
}

/**
 * Loop-body spans INCLUDING nested loops (unlike loopSpans, which skips past
 * each loop body after recording it and therefore returns only the outermost
 * loop per region). Used by the loop-aware duplicate-sample detection in the
 * perf analyzer: attributing an occurrence to its true innermost enclosing
 * loop requires the nested spans as well. The trailing `while (...)` of a
 * do-while statement is skipped (it is preceded by `}`, so treating it as a
 * loop header would claim the next unrelated block as its body).
 */
export function allLoopBodySpans(text: string): [number, number][] {
  const spans: [number, number][] = [];
  const re = /\b(for|while)\s*\(/g;
  let m: RegExpExecArray | null;
  while ((m = re.exec(text)) !== null) {
    // do-while tail guard: `} while (cond);` — the `while` keyword follows a
    // closing brace, so it is the tail of a do-statement, not a loop header.
    if (m[1] === 'while') {
      const before = text.slice(Math.max(0, m.index - 16), m.index).trimEnd();
      if (before.endsWith('}')) continue;
    }
    let depth = 0;
    let p = m.index + m[0].length - 1;
    for (; p < text.length; p++) {
      if (text[p] === '(') depth++;
      else if (text[p] === ')') { depth--; if (depth === 0) break; }
    }
    let q = p + 1;
    while (q < text.length && /\s/.test(text[q])) q++;
    if (text[q] === '{') {
      const end = matchBrace(text, q);
      if (end > q) {
        spans.push([q, end]);
        // Continue scanning INSIDE the body so nested loops are recorded too.
        re.lastIndex = m.index + m[0].length;
      } else {
        // Unbalanced region: never reset the scan (progress guarantee).
        re.lastIndex = q + 1;
      }
    } else {
      let e = q;
      while (e < text.length && text[e] !== ';' && text[e] !== '{') e++;
      spans.push([q, e]);
      re.lastIndex = e;
    }
  }
  return spans;
}

/** All texture sampling intrinsics (ReShade FX), incl. pre-expansion compat forms. */
export const SAMPLE_INTRINSICS = new Set([
  'tex1D', 'tex1Dfetch', 'tex1Dlod', 'tex1Dbias', 'tex1Dgrad', 'tex1Dcmp',
  'tex2D', 'tex2Dfetch', 'tex2Dlod', 'tex2Dbias', 'tex2Dgrad', 'tex2Dcmp', 'tex2Dms', 'tex2Dmscmp',
  'tex2DgatherR', 'tex2DgatherG', 'tex2DgatherB', 'tex2DgatherA',
  'tex3D', 'tex3Dfetch', 'tex3Dlod', 'tex3Dbias', 'tex3Dgrad',
  'tex2Dgather', 'tex2Dgatheroffset', 'tex2Doffset', 'tex2Dlodoffset',
]);

/** Texture WRITES (storage), reported separately from reads. */
export const WRITE_INTRINSICS = new Set(['tex2Dstore', 'tex3Dstore']);

/** Math intrinsics used for ALU weighting. */
export const MATH_INTRINSICS = new Set([
  'sin', 'cos', 'tan', 'sincos', 'asin', 'acos', 'atan', 'atan2',
  'sinh', 'cosh', 'tanh', 'exp', 'exp2', 'log', 'log2', 'log10',
  'pow', 'sqrt', 'rsqrt', 'rcp', 'round', 'abs', 'floor', 'ceil', 'frac', 'trunc', 'sign',
  'saturate', 'min', 'max', 'clamp', 'mad', 'lerp', 'step', 'smoothstep',
  'dot', 'cross', 'normalize', 'length', 'distance', 'reflect', 'refract', 'mul',
  'transpose', 'determinant', 'lit', 'dst', 'faceforward', 'fmod', 'frexp', 'ldexp', 'modf',
  'isfinite', 'isinf', 'isnan', 'ddx', 'ddy', 'fwidth',
]);

export const FLOAT32_MAX = 3.4028234663852886e38;
export const EXP_OVERFLOW_ARG = 88.722839;  // exp(x) overflows float32
export const EXP2_OVERFLOW_ARG = 128.0;     // exp2(x) overflows float32
