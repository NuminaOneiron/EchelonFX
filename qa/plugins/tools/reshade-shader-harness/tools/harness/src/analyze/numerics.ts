/**
 * Numerical hazard analysis on a preprocessed translation unit.
 *
 * Rules are intentionally conservative: they only fire on provable literal
 * domain violations (no false positives on symbolic code) plus a small set of
 * high-signal warnings. Symbolic hazards (e.g. a division by a uniform that a
 * user can set to zero) cannot be proven statically; those are surfaced by
 * the perf/semantics layer as advisory notes only when a guard is obviously
 * absent around a known-risky pattern.
 *
 * Locations are reported through the #line mapper so findings point at the
 * original source files, not the preprocessed output.
 */
import type { Finding } from '../types.ts';
import { lineOf, lineStartsOf, type LineMapper } from '../fxlang.ts';
import {
  EXP_OVERFLOW_ARG, EXP2_OVERFLOW_ARG, FLOAT32_MAX,
  MATH_INTRINSICS, parseLiteral, scanCode, numberAfter, type LexicalIndex,
} from './shared.ts';

export interface NumericsInput {
  preprocessed: string;
  mapper: LineMapper;
  /** Relative path of the translation unit root effect (for reporting). */
  unitName: string;
  /** Shared line index from the analyzer registry, when available. */
  lineStarts?: number[];
  lexicalIndex?: LexicalIndex;
}

const NUMERIC_CALLS = new Set(['pow', 'log', 'log2', 'sqrt', 'asin', 'acos', 'exp', 'exp2', 'normalize', 'rcp']);

function snippetOf(text: string, lineStarts: number[], line: number): string {
  const start = lineStarts[line - 1] ?? 0;
  const end = text.indexOf('\n', start);
  return text.slice(start, end < 0 ? undefined : end).trim().slice(0, 200);
}

export function analyzeNumerics(input: NumericsInput): Finding[] {
  const findings: Finding[] = [];
  const { preprocessed, mapper } = input;
  const lineStarts = input.lineStarts ?? lineStartsOf(preprocessed);
  const lineAt = (pos: number): number => lineOf(lineStarts, pos);
  const wanted = new Set<string>([...NUMERIC_CALLS, ...MATH_INTRINSICS]);
  const hits = scanCode(preprocessed, wanted, input.lexicalIndex);

  for (const hit of hits) {
    if (hit.kind !== 'call') continue;
    const args = hit.args ?? [];
    const outLine = lineAt(hit.pos);
    const loc = mapper.resolve(outLine);
    const push = (rule: string, severity: Finding['severity'], message: string) => {
      findings.push({
        rule,
        severity,
        category: 'numerics',
        file: loc.file,
        line: loc.line,
        column: 1,
        message,
        snippet: snippetOf(preprocessed, lineStarts, outLine),
        contextHash: '',
      });
    };

    switch (hit.name) {
      case 'pow': {
        const base = args[0] !== undefined ? parseLiteral(args[0]) : null;
        const exp = args[1] !== undefined ? parseLiteral(args[1]) : null;
        if (base && base.value < 0 && !(exp && Number.isInteger(exp.value) && exp.value >= 0 && exp.value <= 1)) {
          push('NUMERIC-POW-NEGATIVE-BASE', 'error',
            `pow() called with a negative literal base (${base.value}); the result is undefined/NaN unless the exponent is a small non-negative integer literal (HLSL pow is exp2(y*log2(x))).`);
        }
        break;
      }
      case 'log':
      case 'log2': {
        const v = args[0] !== undefined ? parseLiteral(args[0]) : null;
        if (v && v.value <= 0) {
          push('NUMERIC-LOG-NONPOSITIVE', 'error', `${hit.name}() called with non-positive literal ${v.value}; the result is -inf/NaN.`);
        }
        break;
      }
      case 'sqrt': {
        const v = args[0] !== undefined ? parseLiteral(args[0]) : null;
        if (v && v.value < 0) {
          push('NUMERIC-SQRT-NEGATIVE', 'error', `sqrt() called with negative literal ${v.value}; the result is NaN.`);
        }
        break;
      }
      case 'asin':
      case 'acos': {
        const v = args[0] !== undefined ? parseLiteral(args[0]) : null;
        if (v && Math.abs(v.value) > 1) {
          push('NUMERIC-INVERSE-TRIG-DOMAIN', 'error', `${hit.name}() called with literal ${v.value} outside [-1, 1]; the result is NaN.`);
        }
        break;
      }
      case 'exp': {
        const v = args[0] !== undefined ? parseLiteral(args[0]) : null;
        if (v && v.value > EXP_OVERFLOW_ARG) {
          push('NUMERIC-EXP-OVERFLOW', 'warning', `exp() called with literal ${v.value}; float32 overflows to +inf above ~${EXP_OVERFLOW_ARG}.`);
        }
        break;
      }
      case 'exp2': {
        const v = args[0] !== undefined ? parseLiteral(args[0]) : null;
        if (v && v.value > EXP2_OVERFLOW_ARG) {
          push('NUMERIC-EXP2-OVERFLOW', 'warning', `exp2() called with literal ${v.value}; float32 overflows to +inf above 128.`);
        }
        break;
      }
      case 'normalize': {
        const arg = (args[0] ?? '').trim();
        // Vector constructor whose components are all literal zeros.
        const m = /^(?:float|half|min16float)?([1-4])\s*\(([^)]*)\)$/.exec(arg);
        if (m) {
          const comps = m[2].split(',').map((c) => parseLiteral(c));
          if (comps.length > 0 && comps.every((c) => c !== null && c.value === 0)) {
            push('NUMERIC-NORMALIZE-ZERO-VECTOR', 'error', 'normalize() called on a literal zero vector; the result is NaN (0/0).');
            break;
          }
        }
        if (parseLiteral(arg) !== null) {
          // scalar literal 0
          if (parseLiteral(arg)!.value === 0) {
            push('NUMERIC-NORMALIZE-ZERO-VECTOR', 'error', 'normalize() called on literal zero; the result is NaN.');
          }
        }
        break;
      }
      case 'rcp': {
        const v = args[0] !== undefined ? parseLiteral(args[0]) : null;
        if (v && v.value === 0) {
          push('NUMERIC-RCP-ZERO', 'error', 'rcp() called with literal zero; the result is inf.');
        }
        break;
      }
    }
  }

  // Division / modulo by literal zero, and float literal overflow.
  for (const hit of hits) {
    if (hit.kind !== 'operator') continue;
    if (hit.name === '/' || hit.name === '%') {
      const num = numberAfter(preprocessed, hit.pos);
      if (num && num.value === 0) {
        const outLine = lineAt(hit.pos);
        const loc = mapper.resolve(outLine);
        findings.push({
          rule: hit.name === '/' ? 'NUMERIC-DIV-BY-LITERAL-ZERO' : 'NUMERIC-MOD-BY-LITERAL-ZERO',
          severity: 'error',
          category: 'numerics',
          file: loc.file,
          line: loc.line,
          column: 1,
          message: `Division by a literal zero (${hit.name} 0); the result is inf/NaN.`,
          snippet: snippetOf(preprocessed, lineStarts, outLine),
          contextHash: '',
        });
      }
    }
  }

  // Float literal overflow (literal larger than float32 max).
  const literalRe = /(?<![\w.])(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?[fFhH]?(?![\w.])/g;
  let lm: RegExpExecArray | null;
  while ((lm = literalRe.exec(preprocessed)) !== null) {
    const v = Number(lm[0].replace(/[fFhH]$/, ''));
    if (Number.isFinite(v) && v > FLOAT32_MAX) {
      const outLine = lineAt(lm.index);
      const loc = mapper.resolve(outLine);
      findings.push({
        rule: 'NUMERIC-LITERAL-FLOAT32-OVERFLOW',
        severity: 'warning',
        category: 'numerics',
        file: loc.file,
        line: loc.line,
        column: 1,
        message: `Float literal ${lm[0]} exceeds float32 max (~3.4e38); it becomes +inf at runtime.`,
        snippet: snippetOf(preprocessed, lineStarts, outLine),
        contextHash: '',
      });
    }
  }

  return findings;
}
