/**
 * Metrics assembly and baseline comparison with configured thresholds.
 */
import type { CompileRun, PerfMetrics } from './types.ts';
import type { PerfThresholds } from './config.ts';

export interface BaselineCheck {
  metric: string;
  baseline: number;
  current: number;
  delta: number;
  deltaPercent: number | null;
  verdict: 'pass' | 'fail' | 'improved' | 'info';
  threshold: string;
}

/** Median of a non-empty numeric array (even lengths: mean of the two middle values). */
export function median(values: number[]): number {
  if (values.length === 0) return Number.NaN;
  const s = [...values].sort((a, b) => a - b);
  const mid = s.length >> 1;
  return s.length % 2 === 1 ? s[mid] : (s[mid - 1] + s[mid]) / 2;
}

/** Median absolute deviation of a non-empty numeric array around its median. */
export function mad(values: number[]): number {
  if (values.length === 0) return Number.NaN;
  const m = median(values);
  return median(values.map((v) => Math.abs(v - m)));
}

export interface CompileTimeStats {
  medianMs: number;
  madMs: number;
  samples: number;
}

/**
 * Robust compile-time statistics from a compile matrix (research report §15:
 * report median + MAD; never gate on single samples). Successful runs only —
 * failed compiles (fast parse errors) are not representative of compile cost;
 * falls back to all runs when nothing succeeded so a fully-failed matrix
 * still reports its timing. Returns null when there are no runs.
 */
export function compileTimeStats(runs: Pick<CompileRun, 'ok' | 'durationMs'>[]): CompileTimeStats | null {
  const ok = runs.filter((r) => r.ok).map((r) => r.durationMs);
  const values = ok.length > 0 ? ok : runs.map((r) => r.durationMs);
  if (values.length === 0) return null;
  return { medianMs: median(values), madMs: mad(values), samples: values.length };
}

export function metricSetOf(perf: PerfMetrics | null, compileTimeMsTotal: number, compileRuns: Pick<CompileRun, 'ok' | 'durationMs'>[] = []): Record<string, number> {
  const stats = compileTimeStats(compileRuns);
  const timing: Record<string, number> = stats
    ? { compileTimeMsTotal, compileTimeMsMedian: stats.medianMs, compileTimeMsMad: stats.madMs }
    : { compileTimeMsTotal };
  if (!perf) return timing;
  return {
    totalSamplesPerPixel: perf.totals.totalSamplesPerPixel,
    totalPasses: perf.totals.totalPasses,
    totalTechniques: perf.totals.techniques,
    totalTextureFootprintBytes: perf.totals.totalTextureFootprintBytes,
    estimatedAluWeight: perf.totals.estimatedAluWeight,
    redundantSampleExpressions: perf.totals.redundantSampleExpressions,
    maxTechniqueSamplesPerPixel: perf.totals.maxTechniqueSamplesPerPixel,
    ...timing,
  };
}

/**
 * Compare current metrics against a baseline. Higher-is-worse metrics fail
 * when regressing beyond the threshold; improvements always pass.
 */
export function compareMetrics(
  current: Record<string, number>,
  baseline: Record<string, number>,
  thresholds: PerfThresholds['staticMetrics'] & {
    compileTime?: { maxRegressionPercent: number; absoluteFloorMs?: number };
    compileTimeMedian?: { maxRegressionPercent: number; absoluteFloorMs?: number };
  },
): BaselineCheck[] {
  const out: BaselineCheck[] = [];
  const rules: Record<string, { maxRegressionPercent?: number; maxAbsoluteDelta?: number; absoluteFloorMs?: number }> = {
    ...thresholds,
    ...(thresholds.compileTime ? { compileTimeMsTotal: thresholds.compileTime } : {}),
    ...(thresholds.compileTimeMedian ? { compileTimeMsMedian: thresholds.compileTimeMedian } : {}),
  };
  for (const [metric, value] of Object.entries(current)) {
    const base = baseline[metric];
    if (base === undefined || !Number.isFinite(base)) {
      out.push({ metric, baseline: NaN, current: value, delta: NaN, deltaPercent: null, verdict: 'info', threshold: 'no baseline value' });
      continue;
    }
    const delta = value - base;
    const deltaPercent = base !== 0 ? (delta / Math.abs(base)) * 100 : null;
    const rule = rules[metric];
    let verdict: BaselineCheck['verdict'] = 'pass';
    let threshold = 'no threshold configured';
    if (rule) {
      const parts: string[] = [];
      if (rule.maxAbsoluteDelta !== undefined) {
        parts.push(`maxAbsoluteDelta=${rule.maxAbsoluteDelta}`);
        if (delta > rule.maxAbsoluteDelta) verdict = 'fail';
      }
      if (rule.maxRegressionPercent !== undefined) {
        // absoluteFloorMs (compile time only): the relative regression must
        // ALSO exceed this absolute delta to fail, so machine-load jitter on
        // fast compiles (e.g. 374ms -> 677ms under parallel load) is not
        // reported as a shader regression. Deterministic for identical input.
        parts.push(`maxRegressionPercent=${rule.maxRegressionPercent}%`);
        const floorOk = rule.absoluteFloorMs === undefined || delta >= rule.absoluteFloorMs;
        if (deltaPercent !== null && deltaPercent > rule.maxRegressionPercent && floorOk) verdict = 'fail';
      }
      threshold = parts.join(', ') || 'no threshold configured';
    }
    if (verdict === 'pass' && delta < 0 && deltaPercent !== null && deltaPercent < -0.01) verdict = 'improved';
    out.push({ metric, baseline: base, current: value, delta, deltaPercent, verdict, threshold });
  }
  return out;
}


/**
 * Frame-time baselines include their capture policy. Version 2 discards the
 * configured warm-up and requires the configured measured-sample minimum;
 * earlier baselines were produced without warm-up and are not comparable.
 */
export const EXTERNAL_FRAMETIME_POLICY_VERSION = 2;

/** Compare external timings only when both captures used the same policy. */
export function externalFrametimePolicyMatches(
  current: Record<string, number>,
  baseline: Record<string, number>,
): boolean {
  return current.externalTimingPolicyVersion === EXTERNAL_FRAMETIME_POLICY_VERSION
    && baseline.externalTimingPolicyVersion === EXTERNAL_FRAMETIME_POLICY_VERSION
    && current.externalTimingMinimumSamples === baseline.externalTimingMinimumSamples
    && current.externalTimingWarmupSamples === baseline.externalTimingWarmupSamples;
}

export interface FrametimeIngestOptions {
  /** Minimum number of measured samples required after warm-up is discarded. */
  minimumSamples?: number;
  /** Number of valid frame-time samples discarded from the start of the capture. */
  warmupSamples?: number;
}

export interface FrametimeIngestResult {
  /** Number of measured samples used for the statistics (excludes warm-up). */
  samples: number;
  /** Number of initial valid samples discarded as warm-up. */
  warmupSamplesDiscarded: number;
  meanMs: number;
  p99Ms: number;
  fps: number;
}

/**
 * Ingest frame-time CSV rows in milliseconds. Invalid/out-of-range rows and
 * headers are ignored before the configured warm-up window is removed, so a
 * malformed line cannot consume one of the measured-sample slots.
 *
 * Defaults preserve the original standalone helper contract (10 measured
 * samples, no warm-up). The benchmark command supplies its configured
 * minSamplesForDecision and warmupSamples values explicitly.
 */
export function ingestFrametimes(
  csv: string,
  options: FrametimeIngestOptions = {},
): FrametimeIngestResult | null {
  const requestedMinimum = options.minimumSamples ?? 10;
  const requestedWarmup = options.warmupSamples ?? 0;
  const minimumSamples = Number.isFinite(requestedMinimum)
    ? Math.max(1, Math.floor(requestedMinimum))
    : 10;
  const warmupSamples = Number.isFinite(requestedWarmup)
    ? Math.max(0, Math.floor(requestedWarmup))
    : 0;

  const values: number[] = [];
  for (const line of csv.split(/\r?\n/)) {
    const t = line.trim();
    if (!t || t.startsWith('#') || /^[a-z]/i.test(t)) continue;
    const v = Number(t.split(/[,;\s]+/)[0]);
    if (Number.isFinite(v) && v >= 0.01 && v < 10000) values.push(v);
  }

  const warmupDiscarded = Math.min(warmupSamples, values.length);
  const measured = values.slice(warmupDiscarded);
  if (measured.length < minimumSamples) return null;

  measured.sort((a, b) => a - b);
  const mean = measured.reduce((a, b) => a + b, 0) / measured.length;
  const p99 = measured[Math.min(measured.length - 1, Math.floor(measured.length * 0.99))];
  return {
    samples: measured.length,
    warmupSamplesDiscarded: warmupDiscarded,
    meanMs: mean,
    p99Ms: p99,
    fps: 1000 / mean,
  };
}
