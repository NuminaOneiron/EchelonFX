/**
 * Lightweight ReShade FX structural scanner.
 *
 * This is NOT a compiler -- the vendored reshadefx compiler is the authority
 * for syntax and semantics. This scanner extracts the structural facts the
 * harness needs for dependency resolution, static analysis and metrics:
 * textures (and their source/format/size), samplers, storage, uniforms (and
 * their annotations), techniques/passes (states, entry points, render
 * targets), function spans (for call-graph analysis) and #include directives.
 *
 * Real-world shader packages use constructs that only make sense after
 * preprocessing: adjacent string-literal concatenation inside annotations,
 * #if/#else inside annotation blocks, and macro-generated pass states
 * (e.g. `pass { PASS1(ps, rt); }`). The scanner handles these gracefully:
 * it NEVER throws on unknown syntax -- it resynchronizes and keeps scanning
 * -- and it marks passes whose states are macro-generated so downstream
 * semantic checks do not draw false conclusions from raw (unpreprocessed)
 * files.
 */
import type { FxFunction, FxModule, FxPass, FxSampler, FxStorage, FxTechnique, FxTexture, FxUniform } from './types.ts';

/** Replace comments with spaces (preserving newlines and string literals). */
export function stripComments(text: string): string {
  let out = '';
  let i = 0;
  const n = text.length;
  let state: 'code' | 'line' | 'block' | 'str' = 'code';
  while (i < n) {
    const c = text[i];
    const c2 = text[i + 1];
    if (state === 'code') {
      if (c === '/' && c2 === '/') { state = 'line'; out += '  '; i += 2; continue; }
      if (c === '/' && c2 === '*') { state = 'block'; out += '  '; i += 2; continue; }
      if (c === '"') { state = 'str'; out += c; i++; continue; }
      out += c; i++; continue;
    }
    if (state === 'line') {
      if (c === '\n') { state = 'code'; out += '\n'; } else out += ' ';
      i++; continue;
    }
    if (state === 'block') {
      if (c === '*' && c2 === '/') { state = 'code'; out += '  '; i += 2; continue; }
      out += c === '\n' ? '\n' : ' ';
      i++; continue;
    }
    // string
    if (c === '\\' && c2 !== undefined) { out += c + c2; i += 2; continue; }
    if (c === '"') { state = 'code'; }
    out += c; i++; continue;
  }
  return out;
}

export function lineStartsOf(text: string): number[] {
  const starts = [0];
  for (let i = 0; i < text.length; i++) if (text[i] === '\n') starts.push(i + 1);
  return starts;
}

export function lineOf(starts: number[], pos: number): number {
  let lo = 0, hi = starts.length - 1;
  while (lo < hi) {
    const mid = (lo + hi + 1) >> 1;
    if (starts[mid] <= pos) lo = mid; else hi = mid - 1;
  }
  return lo + 1; // 1-based
}

/** Map output line -> {file, line} using #line directives in a preprocessed unit. */
export class LineMapper {
  private map = new Map<number, { file: string; line: number }>();
  constructor(preprocessed: string) {
    const lines = preprocessed.split('\n');
    let file: string | null = null;
    let line = 1;
    for (let idx = 0; idx < lines.length; idx++) {
      const l = lines[idx];
      const m = /^#\s*line\s+(\d+)(?:\s+"((?:[^"\\]|\\.)*)")?/.exec(l);
      if (m) {
        line = parseInt(m[1], 10);
        if (m[2] !== undefined) file = m[2].replace(/\\\\/g, '\\');
        continue;
      }
      if (l.startsWith('#')) continue; // other preprocessor directives (none expected)
      this.map.set(idx + 1, { file: file ?? '<unknown>', line });
      line++;
    }
  }
  resolve(outputLine: number): { file: string; line: number } {
    return this.map.get(outputLine) ?? { file: '<unknown>', line: outputLine };
  }
}

const QUALIFIERS = new Set(['static', 'const', 'uniform', 'linear', 'centroid', 'noperspective', 'precise', 'sample', 'exact', 'in', 'out', 'inout']);
const TEXTURE_KEYWORDS = new Set(['texture1D', 'texture2D', 'texture3D', 'texture']);
const SAMPLER_KEYWORDS = new Set(['sampler1D', 'sampler2D', 'sampler3D', 'sampler']);
const STORAGE_KEYWORDS = new Set(['storage1D', 'storage2D', 'storage3D', 'storage']);

interface ScanState {
  text: string;
  pos: number;
  starts: number[];
}

/** Is the character at pos at the start of a preprocessor directive line (only ws before it on the line)? */
function atDirectiveLine(s: ScanState): boolean {
  if (s.pos >= s.text.length || s.text[s.pos] !== '#') return false;
  let i = s.pos - 1;
  while (i >= 0) {
    const c = s.text[i];
    if (c === '\n') return true;
    if (c === ' ' || c === '\t' || c === '\r') { i--; continue; }
    return false;
  }
  return true;
}

function skipWs(s: ScanState): void {
  const { text } = s;
  while (s.pos < text.length) {
    const c = text[s.pos];
    if (c === ' ' || c === '\t' || c === '\r' || c === '\n') { s.pos++; continue; }
    if (c === '#' && atDirectiveLine(s)) {
      // Skip the entire directive line (line continuations included).
      while (s.pos < text.length && text[s.pos] !== '\n') {
        if (text[s.pos] === '\\' && text[s.pos + 1] === '\n') { s.pos += 2; continue; }
        s.pos++;
      }
      continue;
    }
    break;
  }
}

function peekIdent(s: ScanState): string | null {
  skipWs(s);
  const { text } = s;
  const m = /^[A-Za-z_][A-Za-z0-9_]*/.exec(text.slice(s.pos, s.pos + 256));
  return m ? m[0] : null;
}

function readIdent(s: ScanState): string {
  const id = peekIdent(s);
  if (!id) throw new Error(`expected identifier at offset ${s.pos}`);
  s.pos += id.length;
  return id;
}

function tryEat(s: ScanState, ch: string): boolean {
  skipWs(s);
  if (s.pos < s.text.length && s.text[s.pos] === ch) { s.pos++; return true; }
  return false;
}

/** Read a possibly-concatenated string literal sequence ("a" "b" "c"). */
function readString(s: ScanState): string {
  let out = '';
  skipWs(s);
  while (s.pos < s.text.length && s.text[s.pos] === '"') {
    s.pos++;
    while (s.pos < s.text.length && s.text[s.pos] !== '"') {
      if (s.text[s.pos] === '\\' && s.pos + 1 < s.text.length) { out += s.text[s.pos] + s.text[s.pos + 1]; s.pos += 2; continue; }
      out += s.text[s.pos++];
    }
    if (s.pos < s.text.length) s.pos++; // closing quote
    skipWs(s);
  }
  return out;
}

/** Skip a balanced (...) group starting at '(' (assumes current char is '('). */
function skipParens(s: ScanState): void {
  if (s.text[s.pos] !== '(') return;
  let depth = 0;
  while (s.pos < s.text.length) {
    const c = s.text[s.pos];
    if (c === '"') { readString(s); continue; }
    if (c === '(') depth++;
    if (c === ')') { depth--; s.pos++; if (depth === 0) return; continue; }
    s.pos++;
  }
}

/** Parse an annotation block `< key = value; ... >` into a record. Never throws.
 *
 * Value representation:
 *  - a value that is exactly one (possibly self-concatenated, "a" "b") string
 *    literal is stored unquoted (the overwhelmingly common case);
 *  - a value that mixes string literals with other tokens (macros/identifiers,
 *    e.g. `source = "SHADERDECK/LUTs/" CUST_NEGATIVE_FILENAME`) is stored as a
 *    compound raw expression with string literals kept quoted, so consumers can
 *    resolve macro references and reproduce the C-preprocessor string
 *    concatenation via `resolveAnnotationString`;
 *  - everything else (numbers, booleans, expressions) is stored as raw text.
 */
function parseAnnotations(s: ScanState): Record<string, string> {
  const out: Record<string, string> = {};
  skipWs(s);
  if (s.pos >= s.text.length || s.text[s.pos] !== '<') return out;
  s.pos++; // '<'
  let guard = 0;
  while (guard++ < 100000) {
    skipWs(s);
    if (s.pos >= s.text.length) break;
    if (s.text[s.pos] === '>') { s.pos++; break; }
    if (s.text[s.pos] === ';') { s.pos++; continue; }
    const key = peekIdent(s);
    if (key === null) { s.pos++; continue; } // resync on unknown token
    s.pos += key.length;
    skipWs(s);
    if (s.text[s.pos] === '=') {
      s.pos++;
      skipWs(s);
      if (s.text[s.pos] === '"') {
        const first = readString(s); // consumes adjacent "a" "b" concatenations
        skipWs(s);
        const c = s.text[s.pos];
        if (c === ';' || c === '>' || c === undefined) {
          out[key] = first; // plain string value
        } else {
          // Compound expression: string literal(s) followed by further tokens
          // (macros). Collect until the annotation separator at depth 0.
          // (readString already consumed the whitespace behind the string, so
          // re-insert one separator space for a normalized representation.)
          let compound = `"${first}" `;
          let depth = 0;
          let g2 = 0;
          while (s.pos < s.text.length && g2++ < 10000) {
            const ch = s.text[s.pos];
            if (ch === '"') { compound += ` "${readString(s)}"`; skipWs(s); continue; }
            if (depth === 0 && (ch === ';' || ch === '>')) break;
            if (ch === '{' || ch === '(' || ch === '[') depth++;
            if (ch === '}' || ch === ')' || ch === ']') depth--;
            if (/\s/.test(ch)) { compound += ' '; s.pos++; continue; }
            compound += ch;
            s.pos++;
          }
          out[key] = compound.trim();
        }
      } else {
        let value = '';
        let depth = 0;
        while (s.pos < s.text.length) {
          const c = s.text[s.pos];
          if (c === '"' ) { value += `"${readString(s)}"`; continue; }
          if (depth === 0 && (c === ';' || c === '>')) break;
          if (c === '{' || c === '(' || c === '[') depth++;
          if (c === '}' || c === ')' || c === ']') depth--;
          value += c;
          s.pos++;
        }
        out[key] = value.trim();
      }
    } else if (s.text[s.pos] === '(') {
      // Macro-generated annotation (e.g. SOMETHING(key) helper) -- skip args.
      skipParens(s);
    } else {
      out[key] = '';
    }
    skipWs(s);
    if (s.pos < s.text.length && s.text[s.pos] === ';') s.pos++;
  }
  return out;
}

/** Parse a `{ state = value; ... }` block into a record. Never throws. */
function parseStateBlock(s: ScanState): { states: Record<string, string>; macroStates: boolean } {
  const out: Record<string, string> = {};
  let macroStates = false;
  skipWs(s);
  if (s.pos >= s.text.length || s.text[s.pos] !== '{') return { states: out, macroStates };
  s.pos++; // '{'
  let guard = 0;
  while (guard++ < 100000) {
    skipWs(s);
    if (s.pos >= s.text.length) break;
    if (s.text[s.pos] === '}') { s.pos++; break; }
    if (s.text[s.pos] === ';') { s.pos++; continue; }
    const key = peekIdent(s);
    if (key === null) { s.pos++; continue; } // resync
    s.pos += key.length;
    skipWs(s);
    if (s.text[s.pos] === '=') {
      s.pos++;
      let value = '';
      let depth = 0;
      while (s.pos < s.text.length) {
        const c = s.text[s.pos];
        if (c === '"') { value += '"' + readString(s) + '"'; continue; }
        if (depth === 0 && (c === ';' || c === '}')) break;
        // Shift/relational operators (>>, <<, >=, <=) are value characters,
        // not brackets: consuming only one '>' of '>>' used to drive the depth
        // negative and swallow the rest of the file (e.g. Width = BUFFER_WIDTH >> 2).
        if ((c === '<' || c === '>') && (s.text[s.pos + 1] === c || s.text[s.pos + 1] === '=')) {
          value += c + s.text[s.pos + 1];
          s.pos += 2;
          continue;
        }
        if (c === '{' || c === '(' || c === '[' || c === '<') depth++;
        if (c === '}' || c === ')' || c === ']' || c === '>') depth = Math.max(0, depth - 1);
        value += c;
        s.pos++;
      }
      out[key] = value.trim();
    } else if (s.text[s.pos] === '(') {
      // Macro invocation as a state (e.g. WRAPMODE(REPEAT); or PASS1(ps, rt);)
      skipParens(s);
      out[key] = '<macro>';
      macroStates = true;
    } else {
      out[key] = '';
    }
    skipWs(s);
    if (s.pos < s.text.length && s.text[s.pos] === ';') s.pos++;
  }
  return { states: out, macroStates };
}

/** Parse `: SEMANTIC` (identifier chain). */
function parseSemantic(s: ScanState): string | null {
  skipWs(s);
  if (s.pos < s.text.length && s.text[s.pos] === ':') {
    s.pos++;
    const id = peekIdent(s);
    if (id) { s.pos += id.length; return id; }
  }
  return null;
}

/** Skip a balanced `{ ... }` block, returning [start, end] offsets. */
function skipBraced(s: ScanState): [number, number] {
  skipWs(s);
  if (s.pos >= s.text.length || s.text[s.pos] !== '{') return [s.pos, s.pos];
  const start = s.pos;
  s.pos++;
  let depth = 1;
  const { text } = s;
  while (s.pos < text.length && depth > 0) {
    const c = text[s.pos];
    if (c === '"') { readString(s); continue; }
    if (c === '{') depth++;
    else if (c === '}') depth--;
    s.pos++;
  }
  return [start, s.pos];
}

export function scanIncludes(strippedText: string): { path: string; angle: boolean; line: number; macro?: boolean }[] {
  const out: { path: string; angle: boolean; line: number; macro?: boolean }[] = [];
  const lines = strippedText.split('\n');
  for (let i = 0; i < lines.length; i++) {
    const m = /^\s*#\s*include\s*(?:"([^"]+)"|<([^>]+)>)/.exec(lines[i]);
    if (m) { out.push({ path: m[1] ?? m[2], angle: m[2] !== undefined, line: i + 1 }); continue; }
    // Macro-parameterized include: #include FILM_PROFILES  (path is a #define)
    const mm = /^\s*#\s*include\s+([A-Za-z_][A-Za-z0-9_]*)\s*$/.exec(lines[i]);
    if (mm) out.push({ path: mm[1], angle: false, line: i + 1, macro: true });
  }
  return out;
}

/**
 * Collect object-like #define macros from raw source text (all conditional
 * branches; first definition wins). Function-like macros are skipped.
 * Used to resolve macro-parameterized declarations (e.g. `source = LAYER_SOURCE`)
 * during raw-file analysis, where the real preprocessor is not run.
 */
export function collectDefines(rawText: string): Map<string, string> {
  const out = new Map<string, string>();
  const lines = rawText.split('\n');
  for (let i = 0; i < lines.length; i++) {
    // Join line continuations. Strip a trailing CR first: CRLF files leave
    // '\r' on every line after split('\n'), and '.' does not match '\r', so
    // the define-name regex below silently matched nothing on CRLF sources
    // (R7 regression: bb_ui.fxh / Insane-Shaders / CRT-Royale lost every
    // object-like macro, under-counting include-hygiene surfaces and
    // breaking macro-valued annotation resolution in the dependency scan).
    let line = lines[i].replace(/\r$/, '');
    while (/\\\s*$/.test(line) && i + 1 < lines.length) {
      line = line.replace(/\\\s*$/, '') + lines[++i].replace(/\r$/, '');
    }
    const m = /^\s*#\s*define\s+([A-Za-z_][A-Za-z0-9_]*)(\([^)]*\))?\s*(.*)$/.exec(line);
    if (!m || m[2]) continue; // skip function-like macros
    if (!out.has(m[1])) out.set(m[1], m[3].trim());
  }
  return out;
}

/** Resolve a raw value through a define table (bounded). Returns the final text. */
export function resolveDefine(value: string, defines: Map<string, string>): string {
  let v = value.trim();
  for (let depth = 0; depth < 8; depth++) {
    const m = /^([A-Za-z_][A-Za-z0-9_]*)$/.exec(v);
    if (!m) break;
    const next = defines.get(m[1]);
    if (next === undefined) break;
    v = next.trim();
  }
  return v;
}

/** Unquote a string literal (or return null when not a quoted string). */
export function unquoteString(v: string): string | null {
  const m = /^"((?:[^"\\]|\\.)*)"$/.exec(v.trim());
  return m ? m[1].replace(/\\(.)/g, '$1') : null;
}

/**
 * Resolve an annotation string value that may be:
 *  - a plain (unquoted, already-extracted) literal filename,
 *  - a macro identifier (resolved through the define table),
 *  - a C-preprocessor-style concatenation of string literals and macro
 *    identifiers, e.g. `"SHADERDECK/LUTs/" CUST_NEGATIVE_FILENAME` where the
 *    macro expands to `"CustomNegative.png"`.
 *
 * Returns the fully concatenated concrete string, or null when a referenced
 * macro cannot be resolved from the given define table (the caller then
 * treats the value as unjudgeable from raw text and skips it). Values that
 * are not string expressions at all (numbers, booleans, arithmetic) are
 * passed through unchanged.
 */
export function resolveAnnotationString(raw: string, defines: Map<string, string>): string | null {
  const text = raw.trim();
  if (text === '') return null;
  const toks: { quoted: boolean; value: string }[] = [];
  let i = 0;
  while (i < text.length) {
    const c = text[i];
    if (c === '"') {
      let v = '';
      i++;
      while (i < text.length && text[i] !== '"') {
        if (text[i] === '\\' && i + 1 < text.length) { v += text[i] + text[i + 1]; i += 2; continue; }
        v += text[i++];
      }
      if (i < text.length) i++; // closing quote
      toks.push({ quoted: true, value: v });
      continue;
    }
    if (/\s/.test(c)) { i++; continue; }
    if (/[A-Za-z_]/.test(c)) {
      let v = '';
      while (i < text.length && /[A-Za-z0-9_]/.test(text[i])) v += text[i++];
      toks.push({ quoted: false, value: v });
      continue;
    }
    // Not a string expression (number, boolean, math, path separators of an
    // already-concrete filename, ...): pass the original value through.
    return text;
  }
  if (toks.length === 0) return null;
  if (toks.length === 1 && !toks[0].quoted) {
    // Single macro identifier.
    const resolved = resolveDefine(toks[0].value, defines);
    const unq = unquoteString(resolved);
    if (unq !== null) return unq;
    if (resolved !== toks[0].value && /\.[A-Za-z0-9]+$/.test(resolved)) return resolved; // macro expanded to a bare filename
    return null; // unresolvable macro
  }
  // Concatenation: every part must resolve to a string.
  const parts: string[] = [];
  for (const t of toks) {
    if (t.quoted) { parts.push(t.value); continue; }
    const resolved = resolveDefine(t.value, defines);
    const unq = unquoteString(resolved);
    if (unq === null) return null;
    parts.push(unq);
  }
  return parts.join('');
}

/** Skip a type (possibly templated/multi-token) and return its text; returns null when nothing recognizable. */
function skipType(s: ScanState): string | null {
  const start = s.pos;
  const first = peekIdent(s);
  if (first === null) return null;
  s.pos += first.length;
  skipWs(s);
  // angle-bracket type args (vector<float,4>)
  if (s.pos < s.text.length && s.text[s.pos] === '<') {
    let depth = 0;
    while (s.pos < s.text.length) {
      const c = s.text[s.pos];
      if (c === '<') depth++;
      if (c === '>') { depth--; if (depth === 0) { s.pos++; break; } }
      s.pos++;
    }
    skipWs(s);
  }
  // optional second token for two-word types (e.g. "unsigned int")
  const save = s.pos;
  const second = peekIdent(s);
  if (second && !QUALIFIERS.has(second)) {
    // only consume second token if a THIRD identifier follows (type type name)
    const after = s.pos + second.length;
    const rest = s.text.slice(after, after + 128);
    const m = /^[ \t]*([A-Za-z_][A-Za-z0-9_]*)/.exec(rest);
    if (m && !QUALIFIERS.has(m[1]) && !['(', ';', '=', ','].includes(m[1])) {
      s.pos += second.length;
    } else {
      s.pos = save;
    }
  }
  return s.text.slice(start, s.pos).replace(/\s+/g, ' ').trim();
}

/**
 * Scan an FX translation unit. Never throws: unknown constructs are skipped
 * with resynchronization.
 *
 * The scanner itself has no comment handling; its historical contract was
 * "comment-stripped input" (parseFile enforces it). That contract is now
 * enforced HERE defensively: stripComments blanks comments with spaces while
 * preserving length, newlines and string literals, so (a) every position this
 * function records (bodyStart/bodyEnd, lineOf) stays valid against the
 * original text, and (b) raw-text callers can no longer have comment content
 * misread as declarations (a comment like `// foo(); <- note` used to spawn a
 * phantom function named after a word in the comment and swallow the next
 * real function). No-op on preprocessed units, which are comment-free.
 */
export function parseModule(rawText: string, file: string): FxModule {
  // See doc comment: strip comments defensively while preserving offsets.
  const text = stripComments(rawText);
  const s: ScanState = { text, pos: 0, starts: lineStartsOf(text) };
  const mod: FxModule = {
    file,
    textures: [], samplers: [], storage: [], uniforms: [],
    techniques: [], functions: [], includes: scanIncludes(text),
  };
  const seenTextures = new Set<string>();
  const seenTechniques = new Set<string>();

  /** Resync after a parse hiccup: advance to the next top-level ';' or newline-ish boundary. */
  const resync = () => {
    while (s.pos < text.length) {
      const c = text[s.pos];
      if (c === '"') { readString(s); continue; } // never stop at a ';' or '{' inside string content
      if (c === ';') { s.pos++; return; }
      if (c === '{') { skipBraced(s); return; }
      if (c === '}') { s.pos++; return; }
      s.pos++;
    }
  };

  while (true) {
    skipWs(s);
    if (s.pos >= text.length) break;
    // String-awareness at top level: string literals can legally appear at
    // top level as remnants of preprocessor-conditional annotation blocks
    // (e.g. `#if`/`#else` inside a uniform's `<...>` annotations leaves the
    // inactive branch's `ui_tooltip = "..."` in the raw text). Without this
    // guard the `"` is skipped as an unknown char, the first word INSIDE the
    // string is peeked as a keyword, and the unqualified-declaration branch's
    // forward scan then readString-cascades from the string's CLOSING quote to
    // the next opening quote — swallowing the remainder of the file and
    // silently dropping every declaration after the conditional annotation.
    if (s.text[s.pos] === '"') { readString(s); continue; }
    const kw = peekIdent(s);
    if (kw === null) { s.pos++; continue; }

    try {
      if (TEXTURE_KEYWORDS.has(kw)) {
        s.pos += kw.length;
        const name = readIdent(s);
        const annotations = parseAnnotations(s);
        const semantic = parseSemantic(s);
        const { states } = parseStateBlock(s);
        tryEat(s, ';');
        if (!seenTextures.has(name)) {
          seenTextures.add(name);
          mod.textures.push({
            name,
            dims: kw === 'texture' ? '2D' : kw.replace('texture', ''),
            semantic,
            source: annotations.source ?? null,
            width: numOrNull(states.Width),
            height: numOrNull(states.Height),
            widthExpression: states.Width ?? null,
            heightExpression: states.Height ?? null,
            depth: numOrNull(states.Depth),
            depthExpression: states.Depth ?? null,
            format: states.Format ?? null,
            mipLevels: numOrNull(states.MipLevels),
            pooled: (annotations.pooled ?? '').toLowerCase() === 'true',
            line: lineOf(s.starts, Math.max(0, s.pos - name.length)),
            file,
          });
        }
        continue;
      }

      if (SAMPLER_KEYWORDS.has(kw)) {
        s.pos += kw.length;
        const name = readIdent(s);
        const { states } = parseStateBlock(s);
        tryEat(s, ';');
        mod.samplers.push({
          name,
          texture: states.Texture ?? null,
          states,
          line: lineOf(s.starts, Math.max(0, s.pos - name.length)),
          file,
        });
        continue;
      }

      if (STORAGE_KEYWORDS.has(kw)) {
        s.pos += kw.length;
        const name = readIdent(s);
        parseSemantic(s);
        const { states } = parseStateBlock(s);
        tryEat(s, ';');
        mod.storage.push({
          name,
          dims: kw.replace('storage', ''),
          texture: states.Texture ?? null,
          line: lineOf(s.starts, Math.max(0, s.pos - name.length)),
          file,
        });
        continue;
      }

      if (kw === 'namespace') {
        // Scan through namespace bodies instead of skipping them: declarations
        // inside namespaces (textures with sources, samplers, uniforms,
        // techniques, functions) are real declarations and must be recorded.
        // The body braces flow through the main loop ('{' / '}' are consumed
        // as unremarkable characters there).
        s.pos += kw.length;
        const nsName = readIdent(s);
        if (nsName === null) { resync(); continue; }
        while (s.pos + 1 < text.length && text[s.pos] === ':' && text[s.pos + 1] === ':') {
          s.pos += 2;
          readIdent(s); // qualified namespace segments (A::B)
        }
        continue;
      }

      if (kw === 'technique') {
        s.pos += kw.length;
        const name = peekIdent(s);
        if (!name) { s.pos++; continue; }
        s.pos += name.length;
        const annotations = parseAnnotations(s);
        const passes: FxPass[] = [];
        skipWs(s);
        if (s.pos < text.length && text[s.pos] === '{') {
          s.pos++;
          let guard = 0;
          while (guard++ < 100000) {
            skipWs(s);
            if (s.pos >= text.length) break;
            if (text[s.pos] === '}') { s.pos++; break; }
            const w = peekIdent(s);
            if (w === 'pass') {
              s.pos += w.length;
              const passName = peekIdent(s);
              if (passName && !/^[{;]$/.test(passName)) s.pos += passName.length;
              const passLine = lineOf(s.starts, s.pos);
              const { states, macroStates } = parseStateBlock(s);
              tryEat(s, ';');
              const entryPoints: FxPass['entryPoints'] = [];
              for (const kind of ['vertex', 'pixel', 'compute'] as const) {
                const key = kind === 'vertex' ? 'VertexShader' : kind === 'pixel' ? 'PixelShader' : 'ComputeShader';
                const v = states[key];
                if (v && v !== '<macro>') {
                  const fn = /^([A-Za-z_][A-Za-z0-9_]*)/.exec(v);
                  if (fn) entryPoints.push({ kind, name: fn[1], line: passLine });
                }
              }
              const renderTargets: string[] = [];
              for (const key of ['RenderTarget', ...Array.from({ length: 8 }, (_, i) => `RenderTarget${i}`)]) {
                const v = states[key];
                if (v && v !== '<macro>' && /^[A-Za-z_]/.test(v)) renderTargets.push(v);
              }
              passes.push({ states, entryPoints, renderTargets, line: passLine, macroStates });
            } else if (w) {
              s.pos += w.length; // stray token, skip
            } else {
              s.pos++;
            }
          }
        }
        tryEat(s, ';');
        if (!seenTechniques.has(name)) {
          seenTechniques.add(name);
          mod.techniques.push({ name, annotations, passes, line: lineOf(s.starts, Math.max(0, s.pos - name.length)), file });
        }
        continue;
      }

      if (kw === 'struct') {
        s.pos += kw.length;
        readIdent(s);
        skipWs(s);
        if (s.pos < text.length && text[s.pos] === '{') skipBraced(s);
        tryEat(s, ';');
        continue;
      }

      if (QUALIFIERS.has(kw)) {
        let isUniform = false;
        while (true) {
          const q = peekIdent(s);
          if (q && QUALIFIERS.has(q)) {
            if (q === 'uniform') isUniform = true;
            s.pos += q.length;
            skipWs(s);
          } else break;
        }
        const typeText = skipType(s);
        const name = peekIdent(s);
        if (typeText !== null && name) {
          s.pos += name.length;
          const annotations = parseAnnotations(s);
          const declLine = lineOf(s.starts, Math.max(0, s.pos - name.length));
          skipWs(s);
          // Capture the optional initializer ("= value") up to the terminator
          // (round 8): needed by the uniform-default sanity gate. Only scalar
          // initializers terminated by ';' are captured; a '{' at depth 0
          // takes the pre-existing brace-initial branch below (array uniforms
          // with brace initializers are recorded as functions — documented
          // round-7 quirk — and get defaultValue === null).
          let eqPos = -1;
          let depth0 = 0;
          while (s.pos < text.length) {
            const c = text[s.pos];
            if (c === '"') { readString(s); continue; }
            if (depth0 === 0 && (c === ';' || c === '{')) break;
            if (depth0 === 0 && c === '=' && eqPos < 0) eqPos = s.pos;
            if (c === '(' || c === '[' || c === '{') depth0++;
            if (c === ')' || c === ']') depth0--;
            s.pos++;
          }
          const defaultValue = (eqPos >= 0 && text[s.pos] === ';')
            ? text.slice(eqPos + 1, s.pos).trim()
            : null;
          if (s.pos < text.length && text[s.pos] === '{') {
            const [bStart, bEnd] = skipBraced(s);
            mod.functions.push({
              name, returnType: typeText, params: '',
              line: declLine, bodyStart: bStart, bodyEnd: bEnd, file,
            });
          } else {
            tryEat(s, ';');
            if (isUniform) {
              mod.uniforms.push({
                name, type: typeText, annotations,
                hasSource: 'source' in annotations,
                defaultValue,
                line: declLine, file,
              });
            }
          }
        } else {
          resync();
        }
        continue;
      }

      // Unqualified declaration (function or global var)
      const typeText = skipType(s);
      const name = peekIdent(s);
      if (typeText !== null && name) {
        // Declaration line MUST be captured while s.pos still sits at the
        // name start (round-7 fix): the previous code computed it after the
        // body had been consumed (lineOf(s.pos - name.length) with s.pos past
        // bodyEnd), attributing every unqualified function to a line at/near
        // its body end instead of its declaration — which broke consumers
        // that rely on fn.line (e.g. the dead-function audit's self-span).
        const declLine = lineOf(s.starts, Math.max(0, s.pos));
        s.pos += name.length;
        skipWs(s);
        let params = '';
        if (s.pos < text.length && text[s.pos] === '(') {
          const pStart = s.pos;
          skipParens(s);
          params = text.slice(pStart, s.pos);
        }
        parseSemantic(s);
        skipWs(s);
        // trailing attributes e.g. <numthreads(...)> before body
        if (s.pos < text.length && text[s.pos] === '<') {
          let depth = 0;
          while (s.pos < text.length) {
            const c = text[s.pos];
            if (c === '<') depth++;
            if (c === '>') { depth--; if (depth === 0) { s.pos++; break; } }
            s.pos++;
          }
          skipWs(s);
        }
        let depth = 0;
        while (s.pos < text.length) {
          const c = text[s.pos];
          if (c === '"') { readString(s); continue; }
          if (depth === 0 && (c === ';' || c === '{')) break;
          if (c === '(' || c === '[') depth++;
          if (c === ')' || c === ']') depth--;
          s.pos++;
        }
        if (s.pos < text.length && text[s.pos] === '{') {
          const [bStart, bEnd] = skipBraced(s);
          mod.functions.push({
            name, returnType: typeText, params,
            line: declLine,
            bodyStart: bStart, bodyEnd: bEnd, file,
          });
        } else {
          tryEat(s, ';');
        }
      } else {
        // Unknown token; skip to be safe.
        s.pos++;
      }
    } catch {
      resync();
    }
  }

  return mod;
}

function numOrNull(v: string | undefined): number | null {
  if (v === undefined) return null;
  const t = v.trim();
  // Only a pure integer literal is a known number; anything else (macro
  // references, arithmetic like `32*32`, or `BUFFER_WIDTH >> 2`) must not be
  // misread as its leading digits.
  if (!/^-?\d+$/.test(t)) return null;
  return parseInt(t, 10);
}

/** Convenience: scan a raw file (comments stripped first). */
export function parseFile(text: string, file: string): FxModule {
  return parseModule(stripComments(text), file);
}
