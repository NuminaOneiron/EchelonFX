/**
 * Platform and toolchain detection. Everything is detected honestly: if a
 * capability is not available in the current environment it is reported as
 * unavailable, never assumed.
 *
 * Native tools live in `tools/bin/<platformId>/` (new layout) or the legacy
 * `tools/bin/` directory (Linux extensionless binaries). Windows candidates
 * always carry `.exe`; an extensionless ELF file is never accepted there.
 */
import { execFileSync } from 'node:child_process';
import * as os from 'node:os';
import * as path from 'node:path';
import { exists, isFile, readJson } from './util.ts';
import type { EnvironmentInfo } from './types.ts';

/** Environment overrides for tool resolution (absolute path or PATH name). */
const TOOL_ENV: Record<string, string> = {
  'reshade-fxc': 'HARNESS_FXC',
  vkexec: 'HARNESS_VKEXEC',
  efx_catalog: 'HARNESS_CATALOG_TOOL',
  efx_texresize: 'HARNESS_TEXRESIZE_TOOL',
  'harness-process-profiler': 'HARNESS_PROCESS_PROFILER',
};

export function platformId(): string {
  return `${process.platform}-${process.arch}`;
}

export function toolName(base: string): string {
  return process.platform === 'win32' ? `${base}.exe` : base;
}

function resolveCommandOverride(value: string): string | null {
  const names = process.platform === 'win32' && !path.extname(value)
    ? [value, `${value}.exe`]
    : [value];
  for (const name of names) {
    if (isFile(name)) return path.resolve(name);
    if (path.isAbsolute(name) || name.includes('/') || name.includes('\\')) continue;
    for (const dir of (process.env.PATH ?? '').split(path.delimiter)) {
      if (!dir) continue;
      const candidate = path.join(dir, name);
      if (isFile(candidate)) return candidate;
    }
  }
  return null;
}

/** Ordered candidates for a native tool. The first existing+usable path wins. */
export function toolCandidates(harnessRoot: string, base: string): string[] {
  const name = toolName(base);
  const out = [
    // EchelonFX ships the catalog pair already; prefer those canonical copies
    // so Harness does not need duplicate platform-specific executables.
    ...(base === 'efx_catalog' || base === 'efx_texresize'
      ? [path.join(harnessRoot, '..', '..', '..', 'Shaders', 'EchelonFX', 'Tools', name)]
      : []),
    path.join(harnessRoot, 'tools', 'bin', platformId(), name),
    path.join(harnessRoot, 'tools', 'bin', name),
  ];
  // Windows: a legacy extensionless binary is a Linux ELF and must never be
  // selected. Only `.exe` candidates are considered there.
  if (process.platform !== 'win32') {
    out.push(path.join(harnessRoot, 'tools', 'bin', base));
  }
  out.push(path.join(harnessRoot, 'tools', 'native', base, name));
  return [...new Set(out)];
}

/**
 * Resolve a native tool to an executable path, or null when none is present.
 * Presence is checked only; callers that need capability verification must
 * execute the tool (see probeExecutable).
 */
export function resolveTool(harnessRoot: string, base: string): string | null {
  const envName = TOOL_ENV[base];
  const override = envName ? process.env[envName] : undefined;
  if (override) {
    const resolvedOverride = resolveCommandOverride(override);
    if (resolvedOverride) return resolvedOverride;
  }
  for (const candidate of toolCandidates(harnessRoot, base)) {
    if (isFile(candidate)) return candidate;
  }
  return null;
}

/** Execute a tool and return its trimmed output, or null when it cannot run.
 *  A non-zero exit still counts as "ran" when the tool wrote output (these
 *  CLIs use non-zero for usage); only a spawn failure returns null. */
export function probeExecutable(bin: string, args: string[] = ['--version'], timeoutMs = 8000): string | null {
  try {
    return execFileSync(bin, args, {
      encoding: 'utf8',
      timeout: timeoutMs,
      windowsHide: true,
      stdio: ['ignore', 'pipe', 'pipe'],
    }).trim();
  } catch (error) {
    const e = error as { stdout?: unknown; stderr?: unknown };
    const stdout = typeof e.stdout === 'string' ? e.stdout : '';
    const stderr = typeof e.stderr === 'string' ? e.stderr : '';
    const combined = `${stdout}${stderr}`.trim();
    return combined.length > 0 ? combined : null;
  }
}

function tryExec(cmd: string, args: string[]): string | null {
  return probeExecutable(cmd, args, 5000);
}

/** Best-effort CPU model string (used to fingerprint perf baselines; wall-clock
 *  compile-time comparisons are only meaningful on the recording machine). */
export function cpuModel(): string | undefined {
  try {
    const cpus = os.cpus();
    if (cpus.length > 0) return cpus[0].model;
  } catch { /* ignore */ }
  return undefined;
}

function detectGpu(): string | undefined {
  if (process.platform === 'win32') {
    const names = tryExec('powershell', [
      '-NoProfile',
      '-Command',
      '(Get-CimInstance Win32_VideoController | Select-Object -ExpandProperty Name) -join "`n"',
    ]);
    if (names) {
      const pick = names.split(/\r?\n/).map((s) => s.trim()).find((s) => s && !/microsoft basic|remote display/i.test(s));
      if (pick) return pick;
    }
  }
  const lspci = tryExec('lspci', []);
  if (lspci) {
    const line = lspci.split('\n').find((l) => /\b(VGA|3D|Display)\b/i.test(l));
    if (line) return line.replace(/^[^\s]+\s+/, '').trim();
  }
  const vkinfo = tryExec('vulkaninfo', ['--summary']);
  if (vkinfo) {
    const m = vkinfo.match(/deviceName\s*=\s*(.+)/);
    if (m) return m[1].trim();
  }
  return undefined;
}

/** Detect the installed Vulkan loader without requiring the Vulkan SDK. */
export function detectVulkanLoader(): string | null {
  if (process.platform === 'win32') {
    const sys = path.join(process.env.SystemRoot ?? 'C:\\Windows', 'System32', 'vulkan-1.dll');
    return isFile(sys) ? sys : null;
  }
  for (const cand of [
    '/lib/x86_64-linux-gnu/libvulkan.so.1',
    '/usr/lib/x86_64-linux-gnu/libvulkan.so.1',
    '/usr/lib/libvulkan.so.1',
  ]) {
    if (exists(cand)) return cand;
  }
  return null;
}

export function detectEnvironment(fxcPath: string, harnessRoot?: string): EnvironmentInfo {
  const notes: string[] = [];
  const isBun = typeof (globalThis as Record<string, unknown>).Bun !== 'undefined';
  const runtime = isBun ? 'bun' : 'node';
  const runtimeVersion = isBun
    ? String(((globalThis as unknown as Record<string, { version?: string }>).Bun?.version) ?? 'unknown')
    : process.version;

  const gpu = detectGpu();
  if (gpu) notes.push(`GPU detected: ${gpu}.`);
  const loader = detectVulkanLoader();
  if (loader) notes.push(`Vulkan loader: ${loader}.`);
  else notes.push('No system Vulkan loader found; hardware runtime execution is unavailable (software execution still works where an ICD is bundled).');

  // Prefer the resolver when the Harness root is known (handles new layout +
  // env overrides); otherwise use the caller-provided config path verbatim.
  const resolvedFxc = harnessRoot ? (resolveTool(harnessRoot, 'reshade-fxc') ?? fxcPath) : fxcPath;
  const fxc: EnvironmentInfo['fxc'] = { available: false, version: null, backends: null, path: resolvedFxc };
  if (isFile(resolvedFxc)) {
    fxc.version = probeExecutable(resolvedFxc, ['--version']);
    fxc.available = fxc.version !== null;
    if (!fxc.available) {
      notes.push(`${resolvedFxc} exists but could not execute (likely a foreign binary format for ${platformId()}). Rebuild with qa/integrations/reshade/tools/native/reshade-fxc/build.ps1 or build.sh.`);
    }
    const buildInfoPath = resolvedFxc + '.build.json';
    if (exists(buildInfoPath)) {
      try {
        const bi = readJson<{ backends?: Record<string, string>; dxbc_note?: string; notes?: string[] }>(buildInfoPath);
        fxc.backends = bi.backends ?? null;
        if (bi.dxbc_note) notes.push(bi.dxbc_note);
        for (const n of bi.notes ?? []) notes.push(n);
      } catch { /* ignore malformed build info */ }
    }
  } else {
    notes.push(`reshade-fxc not found at ${resolvedFxc}. Run qa/integrations/reshade/tools/native/reshade-fxc/build.ps1 (Windows) or build.sh (Linux) to build it. Without it, compile-dependent validation cannot run (exit code 3).`);
  }

  return {
    platformId: platformId(),
    os: process.platform === 'win32' ? 'Windows' : process.platform === 'linux' ? 'Linux' : process.platform === 'darwin' ? 'macOS' : process.platform,
    osVersion: os.release(),
    arch: process.arch,
    runtime,
    runtimeVersion,
    cpuModel: cpuModel(),
    gpu,
    fxc,
    notes,
  };
}
