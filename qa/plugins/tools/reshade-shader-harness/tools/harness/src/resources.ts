/** Memory-aware compile concurrency and machine-local compiler RSS history. */
import * as fs from 'node:fs';
import * as os from 'node:os';
import * as path from 'node:path';
import type { CompileRun } from './types.ts';
import { ensureDir, readJson, writeJson } from './util.ts';

const DEFAULT_WORKER_BYTES = 192 * 1024 * 1024;
const MAX_SAMPLES = 256;

export interface CompileConcurrencyPlan {
  requested: number;
  selected: number;
  availableBytes: number;
  budgetBytes: number;
  estimatedWorkerBytes: number;
  estimateSource: 'history-p90' | 'conservative-default';
}

interface CompilerMemoryHistory { version: 1; platform: string; peakRssBytes: number[]; updatedAt: string; }

function readNumber(file: string): number | null {
  try {
    const raw = fs.readFileSync(file, 'utf8').trim();
    if (!raw || raw === 'max') return null;
    const n = Number(raw);
    return Number.isFinite(n) && n > 0 ? n : null;
  } catch { return null; }
}

/** Prefer the actual cgroup limit/remaining headroom over host-wide free RAM. */
export function availableMemoryBytes(): number {
  const v2Max = readNumber('/sys/fs/cgroup/memory.max');
  const v2Current = readNumber('/sys/fs/cgroup/memory.current') ?? 0;
  if (v2Max !== null) return Math.max(64 * 1024 * 1024, v2Max - v2Current);

  const v1Limit = readNumber('/sys/fs/cgroup/memory/memory.limit_in_bytes');
  const v1Usage = readNumber('/sys/fs/cgroup/memory/memory.usage_in_bytes') ?? 0;
  if (v1Limit !== null && v1Limit < 2 ** 60) return Math.max(64 * 1024 * 1024, v1Limit - v1Usage);
  return Math.max(64 * 1024 * 1024, os.freemem());
}

function p90(values: number[]): number | null {
  const valid = values.filter((n) => Number.isFinite(n) && n > 0).sort((a, b) => a - b);
  if (valid.length === 0) return null;
  return valid[Math.min(valid.length - 1, Math.ceil(valid.length * 0.9) - 1)];
}

function loadHistory(reportsDir: string): CompilerMemoryHistory {
  const file = path.join(reportsDir, 'metrics', 'compiler-memory.json');
  try {
    const history = readJson<CompilerMemoryHistory>(file);
    if (history.version === 1 && history.platform === `${process.platform}-${process.arch}` && Array.isArray(history.peakRssBytes)) {
      return { ...history, peakRssBytes: history.peakRssBytes.filter((n) => Number.isFinite(n) && n > 0).slice(-MAX_SAMPLES) };
    }
  } catch { /* no local history yet */ }
  return { version: 1, platform: `${process.platform}-${process.arch}`, peakRssBytes: [], updatedAt: new Date(0).toISOString() };
}

/**
 * Select workers from currently available memory. The user-supplied concurrency
 * is always a hard upper bound; first-run estimates intentionally err high.
 */
export function planCompileConcurrency(reportsDir: string, requested: number): CompileConcurrencyPlan {
  const history = loadHistory(reportsDir);
  const observed = p90(history.peakRssBytes);
  const estimatedWorkerBytes = Math.max(DEFAULT_WORKER_BYTES, observed ?? DEFAULT_WORKER_BYTES);
  const availableBytes = availableMemoryBytes();
  // Preserve 30% headroom for the host, parent Node process and unrelated work.
  const budgetBytes = Math.max(64 * 1024 * 1024, Math.floor(availableBytes * 0.70));
  const memoryLimit = Math.max(1, Math.floor(budgetBytes / estimatedWorkerBytes));
  const hardLimit = Math.max(1, Math.floor(requested) || 1);
  return {
    requested: hardLimit,
    selected: Math.max(1, Math.min(hardLimit, memoryLimit)),
    availableBytes,
    budgetBytes,
    estimatedWorkerBytes,
    estimateSource: observed === null ? 'conservative-default' : 'history-p90',
  };
}

/** Persist measured child compiler peak RSS values; local telemetry is excluded from backups. */
export function recordCompilerMemorySamples(reportsDir: string, runs: CompileRun[]): number {
  const samples = runs.map((r) => r.peakRssBytes).filter((n): n is number => typeof n === 'number' && n > 0);
  if (samples.length === 0) return 0;
  const file = path.join(reportsDir, 'metrics', 'compiler-memory.json');
  const history = loadHistory(reportsDir);
  history.peakRssBytes = [...history.peakRssBytes, ...samples].slice(-MAX_SAMPLES);
  history.platform = `${process.platform}-${process.arch}`;
  history.updatedAt = new Date().toISOString();
  ensureDir(path.dirname(file));
  writeJson(file, history);
  return samples.length;
}

/** Parse Linux VmHWM (peak resident set) for a live child process. */
export function readLinuxPeakRss(pid: number): number | undefined {
  try {
    const status = fs.readFileSync(`/proc/${pid}/status`, 'utf8');
    const match = /^VmHWM:\s+(\d+)\s+kB$/m.exec(status) ?? /^VmRSS:\s+(\d+)\s+kB$/m.exec(status);
    return match ? Number(match[1]) * 1024 : undefined;
  } catch { return undefined; }
}

interface WindowsProcessMemoryReport { peakRssBytes?: unknown; peakCommitBytes?: unknown; }
function readWindowsProcessMemoryReport(reportPath: string): WindowsProcessMemoryReport | undefined {
  try { return JSON.parse(fs.readFileSync(reportPath, 'utf8')) as WindowsProcessMemoryReport; }
  catch { return undefined; }
}
function validByteCount(value: unknown): number | undefined {
  return typeof value === 'number' && Number.isSafeInteger(value) && value > 0 ? value : undefined;
}

/** Read the peak working-set sample written by the Windows native profiler. */
export function readWindowsPeakRss(reportPath: string): number | undefined {
  return validByteCount(readWindowsProcessMemoryReport(reportPath)?.peakRssBytes);
}

/** Read the peak private commit charge from PROCESS_MEMORY_COUNTERS_EX. */
export function readWindowsPeakCommit(reportPath: string): number | undefined {
  return validByteCount(readWindowsProcessMemoryReport(reportPath)?.peakCommitBytes);
}
