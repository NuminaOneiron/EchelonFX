/** Low-overhead per-phase wall-clock profiler for one Harness pipeline run. */
import { performance } from 'node:perf_hooks';
import type { AnalyzerProfile, PhaseTimingSummary } from './types.ts';

export class PhaseProfiler {
  private readonly samples = new Map<string, number[]>();

  record(name: string, durationMs: number): void {
    if (!Number.isFinite(durationMs) || durationMs < 0) return;
    const bucket = this.samples.get(name);
    if (bucket) bucket.push(durationMs);
    else this.samples.set(name, [durationMs]);
  }

  measure<T>(name: string, operation: () => T): T {
    const start = performance.now();
    try { return operation(); }
    finally { this.record(name, performance.now() - start); }
  }

  async measureAsync<T>(name: string, operation: () => Promise<T>): Promise<T> {
    const start = performance.now();
    try { return await operation(); }
    finally { this.record(name, performance.now() - start); }
  }

  snapshot(): AnalyzerProfile {
    const phases: Record<string, PhaseTimingSummary> = {};
    let totalMeasuredMs = 0;
    for (const [name, raw] of [...this.samples.entries()].sort(([a], [b]) => a.localeCompare(b))) {
      if (raw.length === 0) continue;
      const sorted = [...raw].sort((a, b) => a - b);
      const totalMs = raw.reduce((sum, value) => sum + value, 0);
      const percentile = (fraction: number): number => sorted[Math.min(sorted.length - 1, Math.ceil(sorted.length * fraction) - 1)];
      const round = (value: number): number => Math.round(value * 1000) / 1000;
      const summary = {
        samples: raw.length,
        totalMs: round(totalMs),
        meanMs: round(totalMs / raw.length),
        medianMs: round(percentile(0.5)),
        p90Ms: round(percentile(0.9)),
        maxMs: round(sorted[sorted.length - 1]),
      } satisfies PhaseTimingSummary;
      phases[name] = summary;
      totalMeasuredMs += totalMs;
    }
    return { totalMeasuredMs: Math.round(totalMeasuredMs * 1000) / 1000, phases };
  }
}
