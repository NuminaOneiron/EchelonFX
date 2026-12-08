/**
 * D3D-compiler compatibility analysis (FXC parity layer).
 *
 * The vendored ReShade FX compiler validates FX semantics and emits its own
 * diagnostics, but the end-user pipeline additionally runs the D3D HLSL
 * compiler (d3dcompiler_47 / FXC) whose failure classes the FX compiler
 * cannot see. The user-facing failures this module mirrors:
 *
 *  - warning X3571 "pow(f, e) will not work for negative f" — FXC expands
 *    pow() into exp2(e*log2(f)) whenever the exponent is not a small
 *    non-negative integer literal and the base sign is not provable. The
 *    expansion is NaN for negative bases. FXC tracks saturate/abs/max/min/
 *    clamp/lerp/smoothstep ranges through its inliner; this module mirrors
 *    that dataflow with a conservative interval tracker (declarations,
 *    locals, const arrays, sampler storage formats, pure-function return
 *    envelopes).
 *  - error X3511 "forced to unroll loop, but unrolling failed" and
 *    "out of memory during compilation" — FXC must unroll loops that carry
 *    [unroll] or whose chain contains implicit-LOD (gradient) samples, and
 *    it auto-unrolls attribute-less loops whose trip count is statically
 *    resolvable. When the expanded program exceeds the compiler's limits it
 *    errors (X3511) or exhausts memory. The unroll-cost model multiplies the
 *    statically resolvable trip counts of every non-[loop] loop enclosing a
 *    texture sample (the exact shape that killed MotionFocus.fx: 96 x 54
 *    resolvable trips x tex2Dlod) and gates on calibrated expansion budgets.
 *
 * Rules are deliberately conservative: unknown trip counts, [loop]-marked
 * loops and unresolvable bounds never fire. The pow tracker returns UNKNOWN
 * rather than guessing, so warnings only fire on the FXC-risky shape
 * (dynamic/non-integer exponent + unprovable base) and errors only on
 * proven negative-crossing bases (definite NaN production).
 */
import type { Finding } from '../types.ts';
import { lineOf, lineStartsOf, type LineMapper } from '../fxlang.ts';
import { SAMPLE_INTRINSICS, matchBrace, scanCode, type LexicalIndex } from './shared.ts';

export interface FxCompatInput {
  preprocessed: string;
  mapper: LineMapper;
  /** Relative path of the translation unit root effect (for reporting). */
  unitName: string;
  /** Shared line index from the analyzer registry, when available. */
  lineStarts?: number[];
  lexicalIndex?: LexicalIndex;
}

// ---------------------------------------------------------------------------
// Interval arithmetic
// ---------------------------------------------------------------------------

const NEG_INF = Number.NEGATIVE_INFINITY;
const POS_INF = Number.POSITIVE_INFINITY;

interface Range {
  lo: number;
  hi: number;
}

const UNKNOWN: Range = { lo: NEG_INF, hi: POS_INF };
const isUnknown = (r: Range): boolean => r.lo === NEG_INF && r.hi === POS_INF;

function union(a: Range, b: Range): Range {
  return { lo: Math.min(a.lo, b.lo), hi: Math.max(a.hi, b.hi) };
}

function intersect(a: Range, b: Range): Range {
  return { lo: Math.max(a.lo, b.lo), hi: Math.min(a.hi, b.hi) };
}

/** Widen rounded-away endpoints so floor/ceil/trunc stay conservative. */
function widen(r: Range, eps = 1e-6): Range {
  return { lo: r.lo - eps, hi: r.hi + eps };
}

const isLiteralToken = (t: string): boolean =>
  /^([+-]?(?:0[xX][0-9a-fA-F]+|(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?))[fFhHlLuU]*$/.test(t.trim());

function literalValue(t: string): number | null {
  const s = t.trim().replace(/[fFhHlLuU]+$/, '');
  const v = Number(s);
  return Number.isFinite(v) ? v : null;
}

function fmtNum(v: number): string {
  if (v === NEG_INF) return '-inf';
  if (v === POS_INF) return '+inf';
  return String(Math.round(v * 1000) / 1000);
}

/** Quantize a range for call-site memo keys (stable, finite precision). */
function quantRange(r: Range): string {
  const q = (v: number): string =>
    v === NEG_INF ? '-inf' : v === POS_INF ? '+inf' : String(Math.round(v * 1000) / 1000);
  return `[${q(r.lo)},${q(r.hi)}]`;
}

// ---------------------------------------------------------------------------
// Call argument extraction with absolute spans
// ---------------------------------------------------------------------------

interface CallInfo {
  name: string;
  openParen: number;
  closeParen: number;
  /** Absolute [start, end) span of each top-level argument. */
  argSpans: Array<[number, number]>;
  end: number; // one past the closing paren
}

function parseCall(text: string, nameStart: number): CallInfo | null {
  // name is text.slice(nameStart..) up to the opening paren.
  let i = nameStart;
  while (i < text.length && /[A-Za-z0-9_]/.test(text[i])) i++;
  while (i < text.length && /\s/.test(text[i])) i++;
  if (text[i] !== '(') return null;
  const openParen = i;
  let depth = 0;
  const argSpans: Array<[number, number]> = [];
  let argStart = openParen + 1;
  let j = openParen;
  while (j < text.length) {
    const c = text[j];
    if (c === '"') { j++; while (j < text.length && text[j] !== '"') { if (text[j] === '\\') j++; j++; } j++; continue; }
    if (c === '(') { depth++; j++; continue; }
    if (c === ')') {
      depth--;
      if (depth === 0) {
        if (argStart < j) argSpans.push([argStart, j]);
        return { name: text.slice(nameStart, nameStart + (openParen - nameStart)).trim(), openParen, closeParen: j, argSpans, end: j + 1 };
      }
      j++; continue;
    }
    if (depth === 1 && c === ',') {
      argSpans.push([argStart, j]);
      argStart = j + 1;
      j++; continue;
    }
    j++;
  }
  return null;
}

// ---------------------------------------------------------------------------
// Expression evaluator (tolerant: returns UNKNOWN for anything unmodelled)
// ---------------------------------------------------------------------------

interface EvalScope {
  vars: Map<string, Range>;
  consts: Map<string, Range>;
  uniforms: Map<string, Range>;
  samplerRanges: Map<string, Range>;
  spans: Map<string, FnSpan>;
  callSiteMemo: Map<string, Range | null>;
  resolveFn: (name: string, argRanges?: Range[]) => Range | null;
}

/**
 * Evaluate an FX expression to a conservative scalar envelope (the envelope
 * bounds every scalar component of the expression). Returns UNKNOWN when any
 * sub-expression is unmodelled. Handles literals, identifiers (with swizzle/
 * index suffixes), casts, vector constructors, the range-provable intrinsic
 * subset, ternaries, and interval arithmetic for + - * / (two-pass split for
 * correct precedence).
 */
export function evalExpr(text: string, start: number, end: number, scope: EvalScope): Range {
  let s = start;
  let e = end;
  while (s < e && /\s/.test(text[s])) s++;
  while (e > s && /\s/.test(text[e - 1])) e--;
  if (s >= e) return UNKNOWN;

  // Pure literal (including swizzle-suffixed scalar splats like `0.0.xxx`).
  {
    const litSrc = text.slice(s, e).replace(/^(\s*-?\s*(?:0[xX][0-9a-fA-F]+|(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)[fFhH]?)(\.[a-zA-Z0-9_]+)$/, '$1');
    if (isLiteralToken(litSrc)) {
      const v = literalValue(litSrc);
      if (v !== null) return { lo: v, hi: v };
      return UNKNOWN;
    }
  }

  // Ternary: union of the two branch envelopes (condition ignored — union is
  // conservative for both branches).
  {
    let depth = 0;
    let qPos = -1;
    let cPos = -1;
    for (let i = s; i < e; i++) {
      const c = text[i];
      if (c === '(' || c === '[' || c === '{') depth++;
      else if (c === ')' || c === ']' || c === '}') depth--;
      else if (c === '?' && depth === 0 && qPos === -1) qPos = i;
      else if (c === ':' && depth === 0 && qPos !== -1 && cPos === -1) cPos = i;
    }
    if (qPos !== -1 && cPos !== -1) {
      const a = evalExpr(text, qPos + 1, cPos, scope);
      const b = evalExpr(text, cPos + 1, e, scope);
      return union(a, b);
    }
  }

  // Casts: (float)x, (int)x, (float2)x ...
  {
    const castM = /^\(\s*(?:bool|int|uint|float|half|min16float)(?:[1-4](?:x[1-4])?)?\s*\)/.exec(text.slice(s, e));
    if (castM) return evalExpr(text, s + castM[0].length, e, scope);
  }

  // Parenthesized sub-expression.
  if (text[s] === '(' && text[e - 1] === ')') {
    const close = findCloseParen(text, s);
    if (close === e - 1) return evalExpr(text, s + 1, e - 1, scope);
  }

  // Unary +/- (negative literals were already consumed by the literal check).
  if (text[s] === '+') return evalExpr(text, s + 1, e, scope);
  if (text[s] === '-') {
    const inner = evalExpr(text, s + 1, e, scope);
    return { lo: -inner.hi, hi: -inner.lo };
  }

  // Intrinsic or user call: name( ... )
  {
    const callM = /^([A-Za-z_][A-Za-z0-9_]*)\s*\(/.exec(text.slice(s, e));
    if (callM && text[e - 1] === ')') {
      const nameStart = s;
      const call = parseCall(text, nameStart);
      if (call && call.closeParen === e - 1) {
        const R = (i: number): Range =>
          i < call.argSpans.length ? evalExpr(text, call.argSpans[i][0], call.argSpans[i][1], scope) : UNKNOWN;
        return evalCallRange(call.name, call, text, R, scope);
      }
      return UNKNOWN;
    }
  }

  // Identifier with optional swizzle / array-index suffix.
  {
    const idM = /^([A-Za-z_][A-Za-z0-9_]*)((?:\s*\.\s*[a-zA-Z0-9_]+)*)(\s*\[\s*[^]]*\s*\])?$/.exec(text.slice(s, e));
    if (idM) {
      const name = idM[1];
      let r = scope.vars.get(name)
        ?? scope.consts.get(name)
        ?? scope.uniforms.get(name)
        ?? UNKNOWN;
      // Literal array indexing into a known const array: DIRS[2].
      if (idM[3] && isUnknown(r)) {
        const idxM = /\[\s*([+-]?\d+)\s*\]$/.exec(idM[3].trim());
        if (idxM) {
          const elem = scope.consts.get(`${name}[${idxM[1]}]`);
          if (elem) r = elem;
        }
      }
      return r;
    }
  }

  // Binary interval arithmetic — two passes for correct precedence:
  // pass 1: rightmost top-level +/- (left-associative + and - share a level);
  // pass 2: rightmost top-level * or /.
  for (const ops of [['+', '-'], ['*', '/']] as const) {
    let depth = 0;
    for (let i = e - 1; i >= s; i--) {
      const c = text[i];
      if (c === ')' || c === ']' || c === '}') depth++;
      else if (c === '(' || c === '[' || c === '{') depth--;
      if (depth !== 0) continue;
      if (!ops.includes(c as never)) continue;
      const prev = i > s ? text[i - 1] : '';
      // Skip unary/signed contexts: operator at expression start or after
      // another operator, comma, comparison or open paren.
      if (i === s || '+-*/(<>,?:[&|=!'.includes(prev)) continue;
      const a = evalExpr(text, s, i, scope);
      const b = evalExpr(text, i + 1, e, scope);
      if (c === '+') return { lo: a.lo + b.lo, hi: a.hi + b.hi };
      if (c === '-') return { lo: a.lo - b.hi, hi: a.hi - b.lo };
      if (c === '*') {
        // Square special-case: x * x is provably non-negative for any envelope
        // (variance/energy forms like `d * d` and `span * span` are pervasive).
        if (text.slice(s, i).trim() === text.slice(i + 1, e).trim()) {
          return { lo: 0, hi: Math.max(Math.abs(a.lo), Math.abs(a.hi)) ** 2 };
        }
        return mulRange(a, b);
      }
      // Division: only prove when the divisor envelope excludes zero.
      if (b.lo > 0 || b.hi < 0) return divRange(a, b);
      return UNKNOWN;
    }
  }

  return UNKNOWN;
}

function evalCallRange(
  name: string,
  call: CallInfo,
  text: string,
  R: (i: number) => Range,
  scope: EvalScope,
): Range {
  switch (name) {
    // Vector/matrix constructors: envelope of the component arguments.
    case 'float1': case 'float2': case 'float3': case 'float4':
    case 'half1': case 'half2': case 'half3': case 'half4':
    case 'min16float1': case 'min16float2': case 'min16float3': case 'min16float4':
    case 'int1': case 'int2': case 'int3': case 'int4':
    case 'uint1': case 'uint2': case 'uint3': case 'uint4':
    case 'bool1': case 'bool2': case 'bool3': case 'bool4': {
      let acc: Range | null = null;
      for (let i = 0; i < call.argSpans.length; i++) {
        const r = R(i);
        acc = acc === null ? r : union(acc, r);
      }
      return acc ?? UNKNOWN;
    }
    // Identity-range helpers -------------------------------------------------
    case 'saturate': {
      const a = R(0);
      return intersect(a, { lo: 0, hi: 1 });
    }
    case 'abs': {
      const a = R(0);
      if (a.lo >= 0) return a;
      if (a.hi <= 0) return { lo: -a.hi, hi: -a.lo };
      return { lo: 0, hi: Math.max(-a.lo, a.hi) };
    }
    case 'max': {
      const a = R(0); const b = R(1);
      return { lo: Math.max(a.lo, b.lo), hi: Math.max(a.hi, b.hi) };
    }
    case 'min': {
      const a = R(0); const b = R(1);
      return { lo: Math.min(a.lo, b.lo), hi: Math.min(a.hi, b.hi) };
    }
    case 'clamp': {
      const x = R(0); const a = R(1); const b = R(2);
      return intersect(x, { lo: Math.min(a.lo, b.lo), hi: Math.max(a.hi, b.hi) });
    }
    case 'lerp': {
      const a = R(0); const b = R(1); const t = R(2);
      if (t.lo >= 0 && t.hi <= 1) return { lo: Math.min(a.lo, b.lo), hi: Math.max(a.hi, b.hi) };
      return UNKNOWN;
    }
    case 'smoothstep':
    case 'step':
      return { lo: 0, hi: 1 };
    case 'frac':
      return { lo: 0, hi: 1 };
    case 'floor': {
      const a = R(0);
      if (!Number.isFinite(a.lo) || !Number.isFinite(a.hi)) return a.lo >= 0 ? { lo: 0, hi: POS_INF } : UNKNOWN;
      return widen({ lo: Math.floor(a.lo), hi: Math.floor(a.hi) });
    }
    case 'ceil': {
      const a = R(0);
      if (!Number.isFinite(a.lo) || !Number.isFinite(a.hi)) return a.lo >= 0 ? { lo: 0, hi: POS_INF } : UNKNOWN;
      return widen({ lo: Math.ceil(a.lo), hi: Math.ceil(a.hi) });
    }
    case 'trunc': {
      const a = R(0);
      if (!Number.isFinite(a.lo) || !Number.isFinite(a.hi)) return UNKNOWN;
      return widen({ lo: Math.trunc(a.lo), hi: Math.trunc(a.hi) });
    }
    case 'round': {
      const a = R(0);
      if (!Number.isFinite(a.lo) || !Number.isFinite(a.hi)) return UNKNOWN;
      return widen({ lo: Math.round(a.lo - 0.5), hi: Math.round(a.hi + 0.5) });
    }
    case 'sqrt': {
      const a = R(0);
      if (a.lo >= 0) return { lo: 0, hi: a.hi === POS_INF ? POS_INF : Math.sqrt(a.hi) };
      return UNKNOWN;
    }
    case 'rsqrt': {
      const a = R(0);
      if (a.lo > 0) return { lo: 0, hi: POS_INF };
      return UNKNOWN;
    }
    case 'rcp': {
      const a = R(0);
      if (a.lo > 0) return { lo: 0, hi: 1 / a.lo };
      return UNKNOWN;
    }
    case 'exp':
    case 'exp2':
      return { lo: 0, hi: POS_INF };
    case 'pow': {
      const base = R(0);
      // A provably non-negative base keeps pow inside [0, +inf].
      if (base.lo >= 0) return { lo: 0, hi: POS_INF };
      return UNKNOWN;
    }
    case 'length':
    case 'distance':
      return { lo: 0, hi: POS_INF };
    case 'sign':
      return { lo: -1, hi: 1 };
    case 'sin':
    case 'cos':
      return { lo: -1, hi: 1 };
    case 'asin':
      return { lo: -Math.PI / 2, hi: Math.PI / 2 };
    case 'acos':
      return { lo: 0, hi: Math.PI };
    case 'atan':
      return { lo: -Math.PI / 2, hi: Math.PI / 2 };
    case 'atan2':
      return { lo: -Math.PI, hi: Math.PI };
    case 'isfinite':
    case 'isinf':
    case 'isnan':
      return { lo: 0, hi: 1 };
    // Texture samples inherit the bound texture's storage-format envelope.
    case 'tex1D': case 'tex2D': case 'tex3D':
    case 'tex1Dlod': case 'tex2Dlod': case 'tex3Dlod':
    case 'tex2Dbias': case 'tex2Doffset': case 'tex2Dlodoffset':
    case 'tex2Dfetch': case 'tex1Dfetch': case 'tex3Dfetch':
    case 'tex2Dms': case 'tex2Dmscmp': case 'tex2Dcmp': case 'tex1Dcmp':
    case 'tex2Dgather': case 'tex2Dgatheroffset':
    case 'tex2DgatherR': case 'tex2DgatherG': case 'tex2DgatherB': case 'tex2DgatherA': {
      const samplerName = text.slice(call.argSpans[0]?.[0] ?? 0, call.argSpans[0]?.[1] ?? 0).trim();
      return scope.samplerRanges.get(samplerName) ?? UNKNOWN;
    }
    default: {
      // User function: memoized return envelope. Call-site argument envelopes
      // seed the callee's parameters (the static mirror of FXC's inlining),
      // memoized per quantized signature.
      const fn = scope.spans.get(name);
      if (!fn) return UNKNOWN;
      const argRanges = fn.paramNames.map((_, i) => R(i));
      const key = `${name}(${argRanges.map((r) => quantRange(r)).join(',')})`;
      const cached = scope.callSiteMemo.get(key);
      if (cached !== undefined) return cached ?? UNKNOWN;
      let result: Range | null;
      if (scope.callSiteMemo.size > 512) {
        result = scope.resolveFn(name); // param-agnostic fallback beyond budget
      } else {
        result = scope.resolveFn(name, argRanges);
      }
      scope.callSiteMemo.set(key, result);
      return result ?? UNKNOWN;
    }
  }
}

function findCloseParen(text: string, openPos: number): number {
  let depth = 0;
  for (let i = openPos; i < text.length; i++) {
    if (text[i] === '(') depth++;
    else if (text[i] === ')') { depth--; if (depth === 0) return i; }
  }
  return -1;
}

export function splitTopLevel(s: string, sep: string = ','): string[] {
  const out: string[] = [];
  let depth = 0;
  let start = 0;
  for (let i = 0; i < s.length; i++) {
    const c = s[i];
    if (c === '(' || c === '[' || c === '{') depth++;
    else if (c === ')' || c === ']' || c === '}') depth--;
    else if (c === sep && depth === 0) { out.push(s.slice(start, i)); start = i + 1; }
  }
  out.push(s.slice(start));
  return out;
}

// ---------------------------------------------------------------------------
// Declaration parsing (uniforms, const arrays, samplers -> format envelopes)
// ---------------------------------------------------------------------------

const UNORM_RANGE: Range = { lo: 0, hi: 1 };

function formatRange(fmt: string | null): Range {
  if (!fmt) return UNKNOWN;
  const f = fmt.toUpperCase().replace(/\s+/g, '');
  if (f.includes('FLOAT') || f.includes('SNORM') || f.includes('R11G11B10') || f.includes('R9G9B9')) return UNKNOWN;
  // UNORM / sRGB / 8-bit integer storage clamps into [0, 1].
  if (f.includes('UNORM') || f.includes('SRGB')) return UNORM_RANGE;
  if (/^(RGBA8|RG8|R8|L8|A8|RGB8|R10G10B10A2|RGB10A2)$/.test(f)) return UNORM_RANGE;
  return UNKNOWN;
}

interface DeclInfo {
  uniforms: Map<string, Range>;
  samplerRanges: Map<string, Range>;
  constScalars: Map<string, Range>;
}

export function parseDeclarations(text: string): DeclInfo {
  const uniforms = new Map<string, Range>();
  const samplerRanges = new Map<string, Range>();
  const constScalars = new Map<string, Range>();

  // texture2D NAME { ... Format = F; ... } -> format envelope
  const textureFormats = new Map<string, Range>();
  const texRe = /\btexture(?:2D)?\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:<[^>]*>)?\s*\{([^}]*)\}/g;
  let tm: RegExpExecArray | null;
  while ((tm = texRe.exec(text)) !== null) {
    const fmtM = /\bFormat\s*=\s*([A-Za-z0-9_]+)/.exec(tm[2]);
    textureFormats.set(tm[1], formatRange(fmtM ? fmtM[1] : null));
  }

  // sampler2D NAME { Texture = T; ... }
  const samplerRe = /\bsampler(?:2D|3D|1D|Cube)?\s+([A-Za-z_][A-Za-z0-9_]*)\s*\{([^}]*)\}/g;
  let sm: RegExpExecArray | null;
  while ((sm = samplerRe.exec(text)) !== null) {
    const texM = /\bTexture\s*=\s*([A-Za-z_][A-Za-z0-9_:]+)/.exec(sm[2]);
    if (!texM) continue;
    const texName = texM[1].replace(/^ReShade::/, '');
    if (texName === 'BackBuffer' || texName === 'DepthBuffer') {
      samplerRanges.set(sm[1], UNORM_RANGE);
    } else {
      samplerRanges.set(sm[1], textureFormats.get(texName) ?? UNKNOWN);
    }
  }

  // uniform NAME < ... ui_min = a; ui_max = b; ... > (annotations preserved by
  // preprocessing; they are the only static envelope evidence for uniforms).
  const uniRe = /\buniform\s+(?:static\s+)?(?:const\s+)?(?:bool|int|uint|float|half|min16float)(?:[1-4](?:x[1-4])?)?\s+([A-Za-z_][A-Za-z0-9_]*)\s*<([^>]*)>/g;
  let um: RegExpExecArray | null;
  while ((um = uniRe.exec(text)) !== null) {
    const ann = um[2];
    const minM = /\bui_min\s*=\s*([+-]?[\d.]+(?:[eE][+-]?\d+)?)/.exec(ann);
    const maxM = /\bui_max\s*=\s*([+-]?[\d.]+(?:[eE][+-]?\d+)?)/.exec(ann);
    const lo = minM ? Number(minM[1]) : NEG_INF;
    const hi = maxM ? Number(maxM[1]) : POS_INF;
    if (Number.isFinite(lo) || Number.isFinite(hi)) uniforms.set(um[1], { lo, hi });
  }

  // const scalars: const float NAME = literal;
  const constRe = /(?:^|[{;\n])\s*(?:static\s+)?const\s+(?:int|uint|float|half|min16float)\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*([+-]?(?:0[xX][0-9a-fA-F]+|(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?))[fFhHlLuU]*\s*;/g;
  let cm: RegExpExecArray | null;
  while ((cm = constRe.exec(text)) !== null) {
    if (!constScalars.has(cm[1])) constScalars.set(cm[1], { lo: Number(cm[2]), hi: Number(cm[2]) });
  }

  // const arrays with literal element initializers: const float2 D[8] = { ... };
  const arrRe = /(?:^|[{;\n])\s*(?:static\s+)?const\s+(?:int|uint|float|half|min16float)[1-4]\s+([A-Za-z_][A-Za-z0-9_]*)\s*\[\s*\d+\s*\]\s*=\s*\{([^}]*)\}/g;
  let am: RegExpExecArray | null;
  while ((am = arrRe.exec(text)) !== null) {
    const elems = splitTopLevel(am[2]).map((x) => x.trim());
    for (let i = 0; i < elems.length; i++) {
      const el = elems[i];
      const inner = el.replace(/^[A-Za-z0-9_]+\s*\(/, '').replace(/\)\s*$/, '');
      const comps = splitTopLevel(inner);
      let acc: Range | null = null;
      for (const c of comps) {
        if (isLiteralToken(c)) {
          const v = literalValue(c);
          if (v !== null) { acc = acc === null ? { lo: v, hi: v } : union(acc, { lo: v, hi: v }); continue; }
        }
        acc = null;
        break;
      }
      constScalars.set(`${am[1]}[${i}]`, acc ?? UNKNOWN);
    }
    const envs: Range[] = [];
    for (const k of constScalars.keys()) {
      if (k.startsWith(`${am[1]}[`)) {
        const v = constScalars.get(k);
        if (v) envs.push(v);
      }
    }
    if (envs.length > 0) {
      constScalars.set(am[1], { lo: Math.min(...envs.map((r) => r.lo)), hi: Math.max(...envs.map((r) => r.hi)) });
    }
  }

  return { uniforms, samplerRanges, constScalars };
}

// ---------------------------------------------------------------------------
// Function spans + return-envelope resolution (params UNKNOWN; memoized)
// ---------------------------------------------------------------------------

interface FnSpan {
  name: string;
  bodyStart: number;
  bodyEnd: number;
  /** Ordered parameter names (last identifier of each comma-separated param). */
  paramNames: string[];
}

export function collectFunctionSpans(text: string): Map<string, FnSpan> {
  const spans = new Map<string, FnSpan>();
  // Struct-typed return values (EFX_RT_VolumetricMarch etc.) are pervasive;
  // collect the declared struct names first, then match the full type set.
  const structNames: string[] = [];
  const structRe = /\bstruct\s+([A-Za-z_][A-Za-z0-9_]*)/g;
  let sm: RegExpExecArray | null;
  while ((sm = structRe.exec(text)) !== null) if (!structNames.includes(sm[1])) structNames.push(sm[1]);
  const primitives = ['void', 'bool', 'int', 'uint', 'float', 'half', 'min16float',
    'bool1', 'int1', 'uint1', 'float1', 'half1',
    'bool2', 'int2', 'uint2', 'float2', 'half2', 'min16float2',
    'bool3', 'int3', 'uint3', 'float3', 'half3', 'min16float3',
    'bool4', 'int4', 'uint4', 'float4', 'half4', 'min16float4'];
  const typeAlt = [...primitives, ...structNames].join('|');
  // Signature: TYPE NAME (params) [ : semantic ] {  — the semantic suffix on
  // shader entry points (: SV_Target etc.) is required coverage.
  const re = new RegExp(`\\b(?:${typeAlt})\\s+([A-Za-z_][A-Za-z0-9_]*)\\s*\\(([^)]*)\\)\\s*(?::\\s*[A-Za-z_][A-Za-z0-9_]*)?\\s*\\{`, 'g');
  let m: RegExpExecArray | null;
  while ((m = re.exec(text)) !== null) {
    const open = m.index + m[0].length - 1;
    const close = matchBrace(text, open);
    if (close > open && !spans.has(m[1])) {
      const paramNames: string[] = [];
      for (const part of splitTopLevel(m[2])) {
        const ids = part.match(/[A-Za-z_][A-Za-z0-9_]*/g);
        if (ids && ids.length > 0 && !['in', 'out', 'inout', 'uniform'].includes(ids[0])) paramNames.push(ids[ids.length - 1]);
      }
      spans.set(m[1], { name: m[1], bodyStart: open, bodyEnd: close + 1, paramNames });
    }
  }
  return spans;
}

export function functionReturnRange(
  fn: FnSpan,
  text: string,
  baseScope: Omit<EvalScope, 'resolveFn' | 'vars' | 'spans' | 'callSiteMemo'>,
  memo: Map<string, Range | null>,
  spans: Map<string, FnSpan>,
  callSiteMemo: Map<string, Range | null>,
  stack: Set<string>,
  paramRanges?: Map<string, Range>,
): Range | null {
  const sig = paramRanges
    ? fn.paramNames.map((p) => quantRange(paramRanges.get(p) ?? UNKNOWN)).join(',')
    : '';
  const memoKey = `${fn.name}|${sig}`;
  const cached = memo.get(memoKey);
  if (cached !== undefined) return cached;
  if (stack.has(memoKey)) return null; // recursion / in-progress: unprovable
  stack.add(memoKey);
  memo.set(memoKey, null);

  const body = text.slice(fn.bodyStart, fn.bodyEnd);

  // Parameter envelopes seed the locals (call-site aware when provided).
  const locals = new Map<string, Range>();
  if (paramRanges) for (const [p, r] of paramRanges) locals.set(p, r);
  const calleeScope = (): EvalScope => ({
    ...baseScope,
    vars: locals,
    spans,
    callSiteMemo,
    resolveFn: (n: string, args?: Range[]) => {
      const callee = spans.get(n);
      if (!callee) return null;
      return functionReturnRange(callee, text, baseScope, memo, spans, callSiteMemo, stack, args ? new Map(args.map((r, i) => [callee.paramNames[i] ?? `arg${i}`, r])) : undefined);
    },
  });
  trackLocalAssignments(body, calleeScope(), locals);

  const bodyScope: EvalScope = calleeScope();

  // Every return statement's envelope; the function is provable when ALL
  // returns share a common provable envelope.
  let acc: Range | null = null;
  let count = 0;
  const retRe = /\breturn\s+([^;]+);/g;
  let rm: RegExpExecArray | null;
  while ((rm = retRe.exec(body)) !== null) {
    count++;
    // Locate the expression inside the matched text.
    const relIdx = rm[0].indexOf(rm[1]);
    const exprAbsStart = fn.bodyStart + rm.index + relIdx;
    const exprAbsEnd = exprAbsStart + rm[1].length;
    const r = evalExpr(text, exprAbsStart, exprAbsEnd, bodyScope);
    if (isUnknown(r)) { memo.set(memoKey, null); stack.delete(memoKey); return null; }
    acc = acc === null ? r : union(acc, r);
  }
  stack.delete(memoKey);
  if (count === 0 || acc === null) { memo.set(memoKey, null); return null; }
  memo.set(memoKey, acc);
  return acc;
}

/**
 * Sequential local-assignment tracking inside one function body. Handles
 * `type name = expr;`, `name = expr;`, `name op= expr;`, and multi-declarators
 * `float a = x, b = y;` (each declarator tracked). Statements are processed in
 * source order (decls and assignments interleaved) so a later initializer sees
 * earlier re-assignments; union semantics keep branch re-assignments safe.
 */
export function trackLocalAssignments(bodyText: string, scope: EvalScope, out: Map<string, Range>, stopAtRel?: number): void {
  type Match = { index: number; kind: 'decl' | 'assign'; m: RegExpExecArray };
  const declRe = /(?:^|[{;\n])\s*(?:static\s+)?(?:const\s+)?(?:bool|int|uint|float|half|min16float)(?:[1-4](?:x[1-4])?)?\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:\[[^\]]*\])?\s*=\s*/g;
  const assignRe = /(?:^|[{;\n])\s*([A-Za-z_][A-Za-z0-9_]*)\s*(?:\.\s*[a-zA-Z]+\s*)?(\+=|-=|\*=|\/=|=)(?!=)\s*/g;
  const matches: Match[] = [];
  let dm: RegExpExecArray | null;
  while ((dm = declRe.exec(bodyText)) !== null) matches.push({ index: dm.index, kind: 'decl', m: dm });
  let am: RegExpExecArray | null;
  while ((am = assignRe.exec(bodyText)) !== null) matches.push({ index: am.index, kind: 'assign', m: am });
  matches.sort((a, b) => a.index - b.index);

  for (const match of matches) {
    // Sequential dataflow: when tracking a specific program point, statements
    // after it cannot influence the value seen there (FXC inlines branches;
    // only textually-preceding assignments apply).
    if (stopAtRel !== undefined && match.index > stopAtRel) break;
    const m = match.m;
    if (match.kind === 'assign') {
      const name = m[1];
      if (m[0].includes('.')) continue; // component assignment: conservative skip
      const exprStart = m.index + m[0].length;
      const semi = bodyText.indexOf(';', exprStart);
      if (semi === -1) break;
      const r = evalExpr(bodyText, exprStart, semi, { ...scope, vars: out });
      const prev = out.get(name);
      if (process.env.EFX_DEBUG_TRACK && (name === 'fogAmount' || name === 'spanPos' || name === 'noise')) console.error(`[track] ASSIGN ${name} ${m[2]} ${JSON.stringify(bodyText.slice(exprStart, Math.min(semi, exprStart + 60)))} → [${r.lo},${r.hi}] (prev [${prev ? prev.lo : 'x'},${prev ? prev.hi : 'x'}])`);
      if (m[2] === '=') {
        out.set(name, prev ? union(prev, r) : r);
      } else {
        const combined = compoundRange(m[2], prev ?? UNKNOWN, r);
        out.set(name, prev ? union(prev, combined) : combined);
      }
    } else {
      const exprStart = m.index + m[0].length;
      const semi = bodyText.indexOf(';', exprStart);
      if (semi === -1) break;
      // The decl regex consumed the FIRST declarator's `name =` prefix, so the
      // segment starts with its initializer directly; subsequent declarators
      // (split at top-level commas) carry their own `name = expr` shape.
      const seg = bodyText.slice(exprStart, semi);
      const parts = splitTopLevel(seg);
      const first = parts[0]?.trim() ?? '';
      if (first && first.length < 4096) {
        const absStart = exprStart + seg.indexOf(first);
        const r = evalExpr(bodyText, absStart, absStart + first.length, { ...scope, vars: out });
        const prev = out.get(m[1]!);
        out.set(m[1]!, prev ? union(prev, r) : r);
      }
      for (let pi = 1; pi < parts.length; pi++) {
        const pm = /^([A-Za-z_][A-Za-z0-9_]*)\s*=\s*([\s\S]+)$/.exec(parts[pi].trim());
        if (!pm) continue;
        const absStart = exprStart + seg.indexOf(parts[pi]) + parts[pi].indexOf(pm[2]);
        const r = evalExpr(bodyText, absStart, absStart + pm[2].length, { ...scope, vars: out });
        const prev = out.get(pm[1]);
        out.set(pm[1], prev ? union(prev, r) : r);
      }
    }
  }
}

function compoundRange(op: string, a: Range, b: Range): Range {
  switch (op) {
    case '+=': return { lo: a.lo + b.lo, hi: a.hi + b.hi };
    case '-=': return { lo: a.lo - b.hi, hi: a.hi - b.lo };
    case '*=': return mulRange(a, b);
    case '/=':
      if (b.lo > 0 || b.hi < 0) return divRange(a, b);
      return UNKNOWN;
    default: return UNKNOWN;
  }
}

/** Interval product: ±Infinity bounds are determinate; 0 x ±inf pairs that
 *  would NaN are resolved sign-aware (nonneg x nonneg can never go negative). */
function mulRange(a: Range, b: Range): Range {
  if (a.lo >= 0 && b.lo >= 0) {
    // Products of non-negative envelopes stay non-negative even when an
    // endpoint pair degenerates to 0 x inf (the true set's infimum is 0).
    const his = [a.hi * b.lo, a.hi * b.hi, a.lo * b.hi, a.lo * b.lo].filter((v) => !Number.isNaN(v));
    return { lo: 0, hi: his.length > 0 ? Math.max(...his) : POS_INF };
  }
  const cand = [a.lo * b.lo, a.lo * b.hi, a.hi * b.lo, a.hi * b.hi];
  if (cand.some(Number.isNaN)) return UNKNOWN;
  return { lo: Math.min(...cand), hi: Math.max(...cand) };
}

/** Interval quotient (divisor excludes zero; NaN only from inf/inf or 0/0). */
function divRange(a: Range, b: Range): Range {
  const cand = [a.lo / b.lo, a.lo / b.hi, a.hi / b.lo, a.hi / b.hi];
  if (cand.some(Number.isNaN)) return UNKNOWN;
  return { lo: Math.min(...cand), hi: Math.max(...cand) };
}

// ---------------------------------------------------------------------------
// Loop trip-count resolution
// ---------------------------------------------------------------------------

interface LoopHeader {
  headerPos: number;   // position of the 'for' keyword
  openParen: number;
  closeParen: number;
  bodyStart: number;
  bodyEnd: number;
  attr: 'loop' | 'unroll' | 'unrollN' | 'none';
  unrollN: number | null;
}

function attributeBefore(text: string, pos: number): { attr: LoopHeader['attr']; unrollN: number | null } {
  const look = text.slice(Math.max(0, pos - 48), pos).trimEnd();
  const unrollNM = /\[\s*unroll\s*\(\s*(\d+)\s*\)\s*\]$/.exec(look);
  if (unrollNM) return { attr: 'unrollN', unrollN: Number(unrollNM[1]) };
  if (/\[\s*unroll\s*\]$/.test(look)) return { attr: 'unroll', unrollN: null };
  if (/\[\s*loop\s*\]$/.test(look)) return { attr: 'loop', unrollN: null };
  return { attr: 'none', unrollN: null };
}

/** Collect ALL for-loops including nested ones (required for chain costs). */
export function collectForLoops(text: string): LoopHeader[] {
  const loops: LoopHeader[] = [];
  const re = /\bfor\s*\(/g;
  let m: RegExpExecArray | null;
  while ((m = re.exec(text)) !== null) {
    const openParen = m.index + m[0].length - 1;
    let depth = 0;
    let closeParen = -1;
    for (let i = openParen; i < text.length; i++) {
      if (text[i] === '(') depth++;
      else if (text[i] === ')') { depth--; if (depth === 0) { closeParen = i; break; } }
    }
    if (closeParen === -1) { re.lastIndex = m.index + 1; continue; }
    let q = closeParen + 1;
    while (q < text.length && /\s/.test(text[q])) q++;
    let bodyStart = q;
    let bodyEnd: number;
    if (text[q] === '{') {
      const end = matchBrace(text, q);
      if (end === -1) { re.lastIndex = m.index + 1; continue; }
      bodyEnd = end + 1;
    } else {
      let e = q;
      while (e < text.length && text[e] !== ';' && text[e] !== '{') e++;
      bodyEnd = e;
    }
    const { attr, unrollN } = attributeBefore(text, m.index);
    loops.push({ headerPos: m.index, openParen, closeParen, bodyStart, bodyEnd, attr, unrollN });
    // Continue scanning INSIDE the body so nested loops are recorded too.
    re.lastIndex = m.index + m[0].length;
  }
  return loops;
}

/**
 * Resolve a for-header's trip count from literal bounds, named constants and
 * simple arithmetic (macro expansions like `2160/2` or `BUFFER_WIDTH/192f`
 * survive preprocessing as literal arithmetic). Returns null when any part is
 * unresolvable or the header is not a canonical monotone induction form.
 */
export function resolveTripCount(text: string, loop: LoopHeader, constScalars: Map<string, Range>): number | null {
  const header = text.slice(loop.openParen + 1, loop.closeParen);
  // for-headers are semicolon-separated (top-level commas separate params and
  // constructor args — NOT header clauses).
  const parts = splitTopLevel(header, ';');
  if (parts.length !== 3) return null;
  const [initPart, condPart, stepPart] = parts.map((p) => p.trim());

  const initM = /^(?:int|uint|float|half)?\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.+)$/.exec(initPart);
  if (!initM) return null;
  const iv = initM[1];

  const evalSimple = (expr: string): number | null => {
    const t = expr.trim();
    if (isLiteralToken(t)) return literalValue(t);
    const cr = constScalars.get(t);
    if (cr && cr.lo === cr.hi && Number.isFinite(cr.lo)) return cr.lo;
    // Rightmost simple binary arithmetic over resolvable operands (the
    // macro-expansion shapes: `2160/2`, `BUFFER_WIDTH/192f`, `(800+15)/16`).
    let depth = 0;
    for (let i = t.length - 1; i >= 0; i--) {
      const c = t[i];
      if (c === ')') depth++;
      else if (c === '(') depth--;
      if (depth !== 0) continue;
      if ((c === '+' || c === '-' || c === '*' || c === '/') && i > 0) {
        const a = evalSimple(t.slice(0, i));
        const b = evalSimple(t.slice(i + 1));
        if (a === null || b === null) continue;
        switch (c) {
          case '+': return a + b;
          case '-': return a - b;
          case '*': return a * b;
          case '/': return b !== 0 ? a / b : null;
        }
      }
    }
    return null;
  };

  // Condition: iv (op) bound, either orientation.
  let op: string;
  let boundExpr: string;
  if (condPart.trim().startsWith(iv)) {
    const m1 = new RegExp(`^${iv}\\s*(<=|>=|<|>|!=)\\s*(.+)$`).exec(condPart);
    if (!m1) return null;
    op = m1[1];
    boundExpr = m1[2];
  } else {
    const m2 = new RegExp(`^(.+?)\\s*(<=|>=|<|>|!=)\\s*${iv}$`).exec(condPart);
    if (!m2) return null;
    boundExpr = m2[1];
    op = { '<': '>', '>': '<', '<=': '>=', '>=': '<=', '!=': '!=' }[m2[2]] ?? '';
    if (!op) return null;
  }

  const bound = evalSimple(boundExpr);
  if (bound === null) return null;

  // Step clause: iv++, ++iv, iv += e, iv = iv + e, iv -= e, iv = iv - e.
  let step: number | null = null;
  if (new RegExp(`^${iv}\\s*\\+\\+$`).test(stepPart) || new RegExp(`^\\+\\+\\s*${iv}$`).test(stepPart)) step = 1;
  else if (new RegExp(`^${iv}\\s*--$`).test(stepPart) || new RegExp(`^--\\s*${iv}$`).test(stepPart)) step = -1;
  else {
    const incM = new RegExp(`^(?:${iv}\\s*\\+=|${iv}\\s*=\\s*${iv}\\s*\\+)\\s*(.+)$`).exec(stepPart);
    const decM = new RegExp(`^(?:${iv}\\s*-=|${iv}\\s*=\\s*${iv}\\s*-)\\s*(.+)$`).exec(stepPart);
    if (incM) step = evalSimple(incM[1]);
    else if (decM) { const v = evalSimple(decM[1]); step = v === null ? null : -v; }
  }
  if (step === null || step === 0) return null;

  const init = evalSimple(initM[2]);
  if (init === null) return null;

  let trips: number | null = null;
  if (step > 0 && op === '<') {
    trips = bound > init ? Math.ceil((bound - init) / step) : 0;
  } else if (step > 0 && op === '<=') {
    trips = bound >= init ? Math.floor((bound - init) / step) + 1 : 0;
  } else if (step < 0 && op === '>') {
    trips = bound < init ? Math.ceil((init - bound) / -step) : 0;
  } else if (step < 0 && op === '>=') {
    trips = bound <= init ? Math.floor((init - bound) / -step) + 1 : 0;
  } else if (op === '!=') {
    const diff = Math.abs(bound - init);
    const sAbs = Math.abs(step);
    trips = Number.isInteger(diff / sAbs) ? diff / sAbs : null;
  }
  if (trips === null) return null;
  if (!Number.isFinite(trips) || trips < 0 || trips > 65536) return null;
  return Math.max(0, Math.round(trips));
}

// ---------------------------------------------------------------------------
// Findings
// ---------------------------------------------------------------------------

function snippetAt(text: string, lineStarts: number[], line: number): string {
  const start = lineStarts[line - 1] ?? 0;
  const end = text.indexOf('\n', start);
  return text.slice(start, end < 0 ? undefined : end).trim().slice(0, 200);
}

/** Expansion budgets (calibrated against the wild MotionFocus.fx case). */
const CASCADE_WARN_SAMPLES = 128;   // unrolled fetch budget before advisory
const CASCADE_ERROR_SAMPLES = 1024; // unrolled fetch budget before hard failure
const CASCADE_WARN_ALU = 8000;      // unrolled scalar-op budget before advisory
const CASCADE_ERROR_ALU = 40000;    // unrolled scalar-op budget before hard failure

export const IMPLICIT_LOD_SAMPLES = new Set(['tex1D', 'tex2D', 'tex3D', 'tex2Dbias', 'tex2Doffset', 'tex2Dlodoffset']);

export const ALU_INTRINSICS = new Set([
  'sin', 'cos', 'tan', 'sincos', 'exp', 'exp2', 'log', 'log2', 'pow', 'sqrt', 'rsqrt', 'rcp',
  'normalize', 'dot', 'cross', 'reflect', 'refract', 'lerp', 'smoothstep', 'mad', 'fmod',
  'length', 'distance', 'transpose', 'determinant',
]);

/** HLSL (FXC-compiled) targets of the harness matrix. */
const HLSL_TARGETS = ['d3d9-sm30', 'd3d10-sm40', 'd3d11-sm41', 'd3d11-sm50', 'd3d12-sm60', 'd3d12-sm66'];

export function analyzeFxCompat(input: FxCompatInput): Finding[] {
  const { preprocessed: text, mapper } = input;
  const lineStarts = input.lineStarts ?? lineStartsOf(text);
  const lineAt = (pos: number): number => lineOf(lineStarts, pos);
  const findings: Finding[] = [];

  const decls = parseDeclarations(text);
  const spans = collectFunctionSpans(text);

  const baseScope: Omit<EvalScope, 'resolveFn' | 'vars' | 'spans' | 'callSiteMemo'> = {
    consts: decls.constScalars,
    uniforms: decls.uniforms,
    samplerRanges: decls.samplerRanges,
  };
  const returnMemo = new Map<string, Range | null>();
  const callSiteMemo = new Map<string, Range | null>();
  // Function spans are source-ordered and usually non-overlapping. A prefix
  // maximum end lets position lookup skip unrelated earlier functions while
  // preserving the previous innermost-span rule for overlapping spans.
  const spanIndex = [...spans.values()].sort((a, b) => a.bodyStart - b.bodyStart);
  const spanPrefixMaxEnd: number[] = [];
  for (let i = 0, max = -1; i < spanIndex.length; i++) {
    max = Math.max(max, spanIndex[i].bodyEnd);
    spanPrefixMaxEnd.push(max);
  }
  const spanAt = (pos: number): FnSpan | null => {
    let lo = 0, hi = spanIndex.length;
    while (lo < hi) {
      const mid = (lo + hi) >>> 1;
      if (spanIndex[mid].bodyStart <= pos) lo = mid + 1;
      else hi = mid;
    }
    let best: FnSpan | null = null;
    for (let i = lo - 1; i >= 0 && spanPrefixMaxEnd[i] >= pos; i--) {
      const fn = spanIndex[i];
      if (fn.bodyEnd >= pos && (!best || fn.bodyEnd - fn.bodyStart < best.bodyEnd - best.bodyStart)) best = fn;
    }
    return best;
  };
  const makeScope = (vars: Map<string, Range>): EvalScope => ({
    ...baseScope,
    vars,
    spans,
    callSiteMemo,
    resolveFn: (name: string, argRanges?: Range[]) => {
      const fn = spans.get(name);
      if (!fn) return null;
      const paramRanges = argRanges
        ? new Map<string, Range>(fn.paramNames.map((p, i) => [p, argRanges[i] ?? UNKNOWN]))
        : undefined;
      return functionReturnRange(fn, text, baseScope, returnMemo, spans, callSiteMemo, new Set(), paramRanges);
    },
  });
  const evalScope = makeScope(new Map());

  // Per-function local envelopes (memoized): sequential in-order assignment
  // tracking, union across branches. The pow rule uses position-scoped
  // tracking so a site only sees assignments that textually precede it (the
  // static mirror of FXC's inlined dataflow).
  const localsMemo = new Map<string, Map<string, Range>>();
  const localsAtMemo = new Map<string, Map<string, Range>>();
  const localsOf = (fn: FnSpan): Map<string, Range> => {
    const hit = localsMemo.get(fn.name);
    if (hit) return hit;
    const locals = new Map<string, Range>();
    trackLocalAssignments(text.slice(fn.bodyStart, fn.bodyEnd), makeScope(locals), locals);
    localsMemo.set(fn.name, locals);
    return locals;
  };
  const localsAt = (fn: FnSpan, absPos: number): Map<string, Range> => {
    const rel = Math.max(0, Math.min(absPos - fn.bodyStart, fn.bodyEnd - fn.bodyStart));
    const key = `${fn.name}@${rel}`;
    const hit = localsAtMemo.get(key);
    if (hit) return hit;
    const locals = new Map<string, Range>();
    trackLocalAssignments(text.slice(fn.bodyStart, fn.bodyEnd), makeScope(locals), locals, rel);
    localsAtMemo.set(key, locals);
    return locals;
  };
  // The innermost function span containing a position (call graphs are flat
  // in the preprocessed unit; nested spans only from declaration overlap).
  const scopeAt = (pos: number): EvalScope => {
    const fn = spanAt(pos);
    return makeScope(fn ? localsAt(fn, pos) : new Map());
  };

  const push = (rule: string, severity: Finding['severity'], category: Finding['category'], pos: number, message: string, targets?: string[]) => {
    const outLine = lineAt(pos);
    const loc = mapper.resolve(outLine);
    findings.push({
      rule,
      severity,
      category,
      file: loc.file,
      line: loc.line,
      column: 1,
      message,
      snippet: snippetAt(text, lineStarts, outLine),
      contextHash: '',
      ...(targets ? { target: targets.join(',') } : {}),
    });
  };

  // --- Rule 1: pow() negative-base domain (the X3571 class) ------------------
  {
    const hits = scanCode(text, new Set(['pow']), input.lexicalIndex);
    for (const hit of hits) {
      if (hit.kind !== 'call' || !hit.args || hit.args.length < 2) continue;
      const expText = hit.args[1].trim();

      // A small non-negative integer literal exponent expands to multiplies
      // (no log2 path, no FXC diagnostic) — mirror that expansion behavior.
      const expLit = isLiteralToken(expText) ? literalValue(expText) : null;
      const integerExpansion = expLit !== null && Number.isInteger(expLit) && expLit >= 0 && expLit <= 8;
      if (integerExpansion) continue;

      const baseStart = hit.argsStart ?? hit.pos;
      const baseRange = evalExpr(text, baseStart, baseStart + hit.args[0].length, scopeAt(hit.pos));

      if (!isUnknown(baseRange) && baseRange.lo < 0) {
        push('FXC-POW-NEGATIVE-DOMAIN', 'error', 'numerics', hit.pos,
          `pow() base is provably negative-capable (static envelope [${fmtNum(baseRange.lo)}, ${fmtNum(baseRange.hi)}]); the D3D compiler (FXC) expands pow into exp2(e*log2(f)), which is NaN for negative f - the runtime X3571 warning class and a real NaN production at these values. Guard the base with max(f, 0.0) / abs(f) / saturate() (bit-identical when the runtime domain is non-negative) or handle the sign explicitly.`);
      } else if (isUnknown(baseRange)) {
        push('FXC-POW-NEGATIVE-RISK', 'warning', 'numerics', hit.pos,
          `pow() base sign is not statically provable and the exponent is dynamic or non-integer; the D3D compiler (FXC) emits warning X3571 ("pow(f, e) will not work for negative f") for this shape. If the base domain is non-negative by construction, prove it (saturate/max(f, 0.0)/abs(f)); otherwise handle negative inputs.`);
      }
    }
  }

  // --- Rule 2: forced-unroll expansion cost (X3511 / compile-OOM class) ------
  {
    const loops = collectForLoops(text);
    if (loops.length > 0) {
      // One lexical pass supplies sample, ALU, operator and gradient positions.
      // Separate scans repeated the same translation-unit traversal, and the
      // old per-loop gradient scan rescanned overlapping nested loop bodies.
      const allHits = scanCode(text, new Set([...SAMPLE_INTRINSICS, ...ALU_INTRINSICS, ...IMPLICIT_LOD_SAMPLES]), input.lexicalIndex);
      const sampleHits = allHits.filter((h) => h.kind === 'call' && SAMPLE_INTRINSICS.has(h.name));
      const aluHits = allHits.filter((h) => h.kind === 'call' && ALU_INTRINSICS.has(h.name));
      const opHits = allHits.filter((h) => h.kind === 'operator');
      const gradientPositions = allHits
        .filter((h) => h.kind === 'call' && IMPLICIT_LOD_SAMPLES.has(h.name))
        .map((h) => h.pos);

      // Build a containment index once. Binary search finds the candidate
      // prefix; prefix maxima stop the backward walk as soon as no earlier
      // loop can contain the position. Returned chains remain source-ordered.
      const loopIndex = [...loops].sort((a, b) => a.headerPos - b.headerPos);
      const loopPrefixMaxEnd: number[] = [];
      for (let i = 0, max = -1; i < loopIndex.length; i++) {
        max = Math.max(max, loopIndex[i].bodyEnd);
        loopPrefixMaxEnd.push(max);
      }
      const chainOf = (pos: number): LoopHeader[] => {
        let lo = 0, hi = loopIndex.length;
        while (lo < hi) {
          const mid = (lo + hi) >>> 1;
          if (loopIndex[mid].headerPos < pos) lo = mid + 1;
          else hi = mid;
        }
        const chain: LoopHeader[] = [];
        for (let i = lo - 1; i >= 0 && loopPrefixMaxEnd[i] > pos; i--) {
          if (loopIndex[i].bodyEnd > pos) chain.push(loopIndex[i]);
        }
        chain.reverse();
        return chain;
      };

      // A loop is gradient-forced when one implicit-LOD call position lies in
      // its body. Find the first hit with binary search instead of rescanning
      // the body for every outer and nested loop.
      const hasGradientHit = (start: number, end: number): boolean => {
        let lo = 0, hi = gradientPositions.length;
        while (lo < hi) {
          const mid = (lo + hi) >>> 1;
          if (gradientPositions[mid] < start) lo = mid + 1;
          else hi = mid;
        }
        return lo < gradientPositions.length && gradientPositions[lo] < end;
      };
      const gradientForcedLoops = new Set<LoopHeader>();
      for (const l of loops) {
        if (hasGradientHit(l.bodyStart, l.bodyEnd)) gradientForcedLoops.add(l);
      }

      // Per innermost loop: count the fetch/ALU weight of the statements whose
      // innermost enclosing loop is that loop (the body cost of one iteration).
      const innermostOf = (pos: number): LoopHeader | null => {
        const chain = chainOf(pos);
        return chain.length > 0 ? chain[chain.length - 1] : null;
      };
      const sampleWeight = new Map<LoopHeader, number>();
      for (const h of sampleHits) {
        const inner = innermostOf(h.pos);
        if (!inner) continue;
        sampleWeight.set(inner, (sampleWeight.get(inner) ?? 0) + (h.name.includes('gather') ? 4 : 1));
      }
      const aluWeight = new Map<LoopHeader, number>();
      for (const h of aluHits) {
        const inner = innermostOf(h.pos);
        if (inner) aluWeight.set(inner, (aluWeight.get(inner) ?? 0) + 1);
      }
      for (const h of opHits) {
        const inner = innermostOf(h.pos);
        if (inner) aluWeight.set(inner, (aluWeight.get(inner) ?? 0) + 1);
      }

      const reported = new Set<number>();
      for (const inner of loops) {
        // The chain from the root down to this loop.
        const chain = chainOf(inner.headerPos + 1);
        if (chain.length === 0 || chain[chain.length - 1] !== inner) continue;
        if (chain.some((l) => l.attr === 'loop')) continue; // dynamic break in the chain
        let trips = 1;
        let forced = false;
        let resolvable = true;
        for (const l of chain) {
          if (l.attr === 'unrollN' && l.unrollN !== null) { trips *= l.unrollN; forced = true; continue; }
          const t = resolveTripCount(text, l, decls.constScalars);
          if (t === null) { resolvable = false; break; }
          trips *= t;
          if (l.attr === 'unroll') forced = true;
        }
        if (!resolvable || trips <= 1) continue;
        const gradientForced = chain.some((l) => gradientForcedLoops.has(l));
        // A chain is only FXC-relevant when something forces or strongly
        // suggests unrolling: an explicit [unroll], gradient flattening, or a
        // large resolvable trip product on an attribute-less loop.
        if (!(forced || gradientForced || trips >= 16)) continue;
        const nSamples = sampleWeight.get(inner) ?? 0;
        const nAlu = aluWeight.get(inner) ?? 0;
        const rows: Array<{ kind: 'sample' | 'alu'; count: number; warn: number; err: number; unit: string }> = [
          { kind: 'sample', count: nSamples, warn: CASCADE_WARN_SAMPLES, err: CASCADE_ERROR_SAMPLES, unit: 'texture fetch(es)' },
          { kind: 'alu', count: nAlu, warn: CASCADE_WARN_ALU, err: CASCADE_ERROR_ALU, unit: 'scalar op(s)' },
        ];
        for (const row of rows) {
          const cost = trips * row.count;
          if (cost < row.warn || row.count === 0) continue;
          if (reported.has(inner.headerPos)) break;
          reported.add(inner.headerPos);
          const headerText = text.slice(inner.headerPos, Math.min(text.length, inner.headerPos + 120)).replace(/\s+/g, ' ').trim();
          // The advisory tier is informational by design (review note, no
          // gate impact - same policy as PERF-BRANCH-IN-LOOP); only the
          // failure tier gates.
          const severity: Finding['severity'] = cost >= row.err ? 'error' : 'info';
          const shapes: string[] = [];
          if (forced) shapes.push('explicit [unroll]');
          if (gradientForced) shapes.push('implicit-LOD (gradient) samples force flattening');
          if (!forced && !gradientForced) shapes.push('FXC auto-unroll of statically resolvable trip counts');
          push(
            severity === 'error' ? 'FXC-UNROLL-CASCADE-FAILURE' : 'FXC-UNROLL-CASCADE-RISK',
            severity,
            'portability',
            inner.headerPos,
            `Loop chain estimates ~${Math.round(cost)} unrolled ${row.unit} (trip product ${trips} x ${row.count} per iteration${chain.length > 1 ? `, ${chain.length} nested levels` : ''}); unroll pressure: ${shapes.join(' + ')}. The D3D compiler fails this class with X3511 "forced to unroll loop, but unrolling failed" or exhausts memory during compilation (observed wild case: MotionFocus.fx 96x54 tex2Dlod cascade). Mark dynamic loops [loop]; keep [unroll] only on small idiomatic tap loops. Loop: \`${headerText}\``,
            HLSL_TARGETS,
          );
          break;
        }
      }
    }
  }

  return findings;
}
