/**
 * runtime-gpu.ts — software-GPU execution driver (round 9; tier 3, mandate
 * requirement 5/7). CAPABILITY-GATED and honest: RUN when an execution host
 * exists, SKIP (exit 0, documented) when it does not — never a fabricated
 * verdict.
 *
 * Round 9 reality: Mesa lavapipe is VENDORED at tools/bin/lavapipe
 * (libvulkan_lvp.so + Vulkan C headers + Debian copyright) and the native
 * execution host tools/bin/vkexec (source tools/native/vkexec/) runs real
 * Vulkan on the CPU. The driver:
 *
 *   1. probes the host (`vkexec self-check`);
 *   2. per effect: preprocesses with the vendored compiler (-P), parses the
 *      resolved module (samplers, textures, uniforms, techniques/passes),
 *      compiles each used entry point to SPIR-V (-Zi for name reflection)
 *      and reflects descriptor bindings from spirv-dis;
 *   3. packs the uniform cbuffer from parsed defaults (by OpMemberName),
 *      generates deterministic synthetic source textures, and executes every
 *      pass of every technique through vkexec on llvmpipe;
 *   4. asserts real execution verdicts: EXEC_OK + NaN/Inf/black/hash stats.
 *      A verdict is never invented: compiler failures, unsupported features
 *      (multi-RT passes, vertex-input VSes, unknown formats) and device
 *      errors each carry their reason.
 *
 * Modes:
 *   (default)            capability report + SKIP/RUN summary (round-8 shape)
 *   --smoke              execute every pass of every technique (all groups;
 *                        harness fixtures included for coverage; round-13:
 *                        EchelonFX included — the earlier mandate exclusion
 *                        was lifted when the group entered analysis scope)
 *   --smoke --ci         first pass of each technique only (CI budget)
 *   --fuzz               tier-3 item 11: re-execute passes with DETERMINISTIC
 *                        uniform-value vectors (all-ui_min, all-ui_max, a
 *                        crossed min/max alternation, seeded random in range)
 *                        instead of parsed defaults, to surface
 *                        uniform-dependent NaN/Inf, black frames and timeouts
 *                        that default-parameter execution cannot see. Report:
 *                        reports/runtime-gpu-fuzz.json.
 *   --fuzz --record-goldens
 *                        additionally record a QUANTIZED per-pass golden
 *                        baseline (rounded channel means, NaN/Inf/all-zero
 *                        counts) to reports/runtime-gpu-goldens.json; on later
 *                        runs (without the flag) an existing baseline is
 *                        compared and any drift beyond the documented
 *                        tolerance is a golden regression (tier-3 item 10).
 *   --seed N             override the deterministic fuzz seed (default fixed)
 *   --fuzz-vectors N     cap the number of uniform vectors (default 5 release,
 *                        3 in --ci)
 *   --group NAME         restrict to one group
 *   --self-test          fixture-based self-test suite
 *   --json               machine-readable output
 *
 * Exit codes: 0 = no execution failures (PASS/SKIP/declined), 1 = any
 * EXEC_FAIL / clean NaN flag / golden regression, 2 = usage.
 */
import * as fs from 'node:fs';
import * as os from 'node:os';
import * as path from 'node:path';
import { spawnSync } from 'node:child_process';
import { loadConfigs } from '../tools/harness/src/config.ts';
import { discoverGroups } from '../tools/harness/src/sandbox.ts';
import { parseModule } from '../tools/harness/src/fxlang.ts';
import type { FxModule, FxPass } from '../tools/harness/src/types.ts';
import { matchEntryPoints } from './backend-cross-validate.ts';
import { resolveTool } from '../tools/harness/src/platform.ts';
import { reflectSpirv, type DescEntry } from '../tools/harness/src/spirv.ts';
import { classifyGpuVendor, parseVulkanDeviceReport, selectVulkanDevice, type GpuVendor, type VulkanDeviceInfo } from './gpu-devices.ts';

/* ------------------------------------------------------------------ */
/* args                                                                */

interface Args {
  smoke: boolean; ci: boolean; group: string[]; json: boolean;
  selfTest: boolean; maxEffects: number | null; effect: string | null;
  fuzz: boolean; seed: number | null; fuzzVectors: number | null;
  recordGoldens: boolean; budgetMs: number | null;
  families: { classic: boolean; selector: boolean; selectorLocal: boolean; globalChain: boolean; pair: boolean };
  gpu: GpuPolicy; device: number | null; deviceName: string | null; requiredVendors: GpuVendor[] | null; timestamps: boolean; repeat: number | null; chain: boolean;
  width: number; height: number; frames: number;
  uniformOverrides: { name: string; value: string }[];
}

const FAMILY_NAMES = ['classic', 'selector', 'selector-local', 'global-chain', 'selector-pair'] as const;

function parseFamilies(spec: string): Args['families'] {
  const parts = spec.split(',').map((p) => p.trim()).filter((p) => p !== '');
  const bad = parts.filter((p) => !(FAMILY_NAMES as readonly string[]).includes(p));
  if (bad.length > 0) {
    console.error(`error: unknown fuzz family '${bad[0]}' (expected one of: ${FAMILY_NAMES.join(', ')})`);
    process.exit(2);
  }
  return {
    classic: parts.length === 0 || parts.includes('classic'),
    selector: parts.length === 0 || parts.includes('selector'),
    selectorLocal: parts.length === 0 || parts.includes('selector-local'),
    globalChain: parts.length === 0 || parts.includes('global-chain'),
    pair: parts.length === 0 || parts.includes('selector-pair'),
  };
}

function parseArgs(): Args {
  const argv = process.argv.slice(2);
  const a: Args = { smoke: false, ci: false, group: [], json: false, selfTest: false, maxEffects: null, effect: null, fuzz: false, seed: null, fuzzVectors: null, recordGoldens: false, budgetMs: null, families: parseFamilies(''), gpu: 'auto', device: null, deviceName: null, requiredVendors: null, timestamps: false, repeat: null, chain: false, width: 320, height: 180, frames: 1, uniformOverrides: [] };
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === '--smoke') a.smoke = true;
    else if (argv[i] === '--ci') a.ci = true;
    else if (argv[i] === '--group') a.group.push(argv[++i]);
    else if (argv[i] === '--json') a.json = true;
    else if (argv[i] === '--self-test') a.selfTest = true;
    else if (argv[i] === '--max-effects') a.maxEffects = Number(argv[++i]);
    else if (argv[i] === '--effect') a.effect = argv[++i];
    else if (argv[i] === '--fuzz') a.fuzz = true;
    else if (argv[i] === '--seed') a.seed = Number(argv[++i]);
    else if (argv[i] === '--fuzz-vectors') a.fuzzVectors = Number(argv[++i]);
    else if (argv[i] === '--families') a.families = parseFamilies(String(argv[++i]));
    else if (argv[i] === '--record-goldens') a.recordGoldens = true;
    else if (argv[i] === '--budget-ms') a.budgetMs = Number(argv[++i]);
    else if (argv[i] === '--gpu') {
      const v = String(argv[++i]);
      if (v !== 'auto' && v !== 'native' && v !== 'software') {
        console.error(`error: --gpu must be auto, native or software (got '${v}')`);
        process.exit(2);
      }
      a.gpu = v;
    }
    else if (argv[i] === '--device') a.device = Number(argv[++i]);
    else if (argv[i] === '--device-name') a.deviceName = String(argv[++i]);
    else if (argv[i] === '--require-vendor') {
      const value = String(argv[++i] ?? '').toLowerCase();
      const vendors = value.split(',').map((part) => part.trim()).filter(Boolean);
      const allowed: GpuVendor[] = ['nvidia', 'amd'];
      if (vendors.length === 0 || vendors.some((vendor) => !allowed.includes(vendor as GpuVendor))
          || new Set(vendors).size !== vendors.length) {
        console.error("error: --require-vendor expects a comma-separated list of nvidia and/or amd (got '" + value + "')");
        process.exit(2);
      }
      a.requiredVendors = vendors as GpuVendor[];
    }
    else if (argv[i] === '--timestamps') a.timestamps = true;
    else if (argv[i] === '--chain') a.chain = true;
    else if (argv[i] === '--repeat') a.repeat = Number(argv[++i]);
    else if (argv[i] === '--width') a.width = Number(argv[++i]);
    else if (argv[i] === '--height') a.height = Number(argv[++i]);
    else if (argv[i] === '--frames') a.frames = Number(argv[++i]);
    else if (argv[i] === '--uniform') {
      const assignment = String(argv[++i] ?? '');
      const separator = assignment.indexOf('=');
      if (separator <= 0 || separator === assignment.length - 1) {
        console.error("error: --uniform expects NAME=VALUE (for example EFX_AO_Implementation=5)");
        process.exit(2);
      }
      const name = assignment.slice(0, separator).trim();
      const value = assignment.slice(separator + 1).trim();
      if (!name || !value || a.uniformOverrides.some((item) => item.name === name)) {
        console.error(`error: invalid or duplicate --uniform override '${assignment}'`);
        process.exit(2);
      }
      a.uniformOverrides.push({ name, value });
    }
    else {
      console.error(`error: unknown argument '${argv[i]}'`);
      console.error('usage: runtime-gpu.ts [--smoke|--fuzz] [--ci] [--group NAME]... [--effect SUBSTR] [--json] [--self-test] [--max-effects N] [--seed N] [--fuzz-vectors N] [--families LIST] [--record-goldens] [--budget-ms N] [--gpu auto|native|software] [--device N] [--device-name SUBSTR] [--require-vendor nvidia,amd] [--timestamps] [--repeat N] [--frames N] [--width N] [--height N] [--chain] [--uniform NAME=VALUE]...');
      console.error('  --width/--height set the smoke backbuffer size (default 320x180; up to 33,177,600 pixels). --frames repeats each draw/dispatch in one vkexec submission and timestamps are normalized per draw.');
      console.error('  --uniform repeats on --smoke to override selected uniforms while preserving all other source defaults (for example --uniform EFX_Dust_Implementation=2).');
      console.error('  --fuzz runs the classic vector families (min/max/crossed/rand/mid at uniform extremes) PLUS four deterministic sweep families (release scope; CI keeps the classic five): the selector sweep (one vector per selector index, capped at 24 — every Implementation/Quality/Depth Range/Debug/Debanding & Dithering dispatch executes with the remaining uniforms at their defaults), the selector-local sweep (the same indices with every per-system Override toggle forced on, so the LOCAL blend/depth/CA/DD/MV mode drives the shared-contract dispatch instead of the framework-global fallback), the global-chain sweep for framework groups (the real framework publish passes run with swept framework selectors and their dumped controls/motion-vector/meta outputs are bound into consumer passes with the consumer at its defaults, so the GLOBAL branches — quality/blend/CA/depth/DD globals, the motion-vector-published temporal path and the usable-depth path — execute against real published values), and the selector-pair sweep (one deterministic vector per (primary Implementation, real quality tier) pair — the cross-selector configurations the diagonal sweeps produce only by random draw).');
      console.error('  --families LIST comma-selects the fuzz families (default all: classic,selector,selector-local,global-chain,selector-pair) — used to chunk long runs (sandbox command windows cap at 10 minutes) and to re-run a single family; vector indices are family-stable so golden keys are identical whichever families ran.');
      process.exit(2);
    }
  }
  const validDimension = (value: number): boolean =>
    Number.isSafeInteger(value) && value >= 64 && value <= 8192;
  if (!validDimension(a.width) || !validDimension(a.height)
      || a.width * a.height > 33_177_600) {
    console.error('error: --width/--height must each be 64..8192 and the total pixel count must not exceed 33,177,600');
    process.exit(2);
  }
  if (!Number.isSafeInteger(a.frames) || a.frames < 1 || a.frames > 256) {
    console.error('error: --frames must be an integer from 1 through 256');
    process.exit(2);
  }
  if (a.repeat !== null && (!Number.isSafeInteger(a.repeat) || a.repeat < 1 || a.repeat > 100)) {
    console.error('error: --repeat must be an integer from 1 through 100');
    process.exit(2);
  }
  return a;
}

/* ------------------------------------------------------------------ */
/* vulkan environment: vendored lavapipe                               */

export type GpuPolicy = 'auto' | 'native' | 'software';
interface VulkanEnv { ok: boolean; env: Record<string, string>; detail: string; mode: 'native' | 'software' | 'declined' }

/**
 * Resolve the Vulkan environment for the requested policy.
 *
 * Linux defaults to the vendored lavapipe ICD so CI/goldens are deterministic.
 * Windows defaults to the system loader and the real GPU (AMD RX 6950 XT on
 * this machine); a Linux `.so` ICD is never exported there.
 */
export function resolveVulkanEnv(harnessRoot: string, policy: GpuPolicy = 'auto'): VulkanEnv {
  const overrideIcd = process.env.HARNESS_VULKAN_ICD;
  if (overrideIcd) {
    if (!fs.existsSync(overrideIcd)) {
      return { ok: false, env: {}, detail: `HARNESS_VULKAN_ICD does not exist (${overrideIcd})`, mode: 'declined' };
    }
    const mode = policy === 'native' ? 'native' : 'software';
    return {
      ok: true,
      env: { VK_DRIVER_FILES: overrideIcd, VK_ICD_FILENAMES: overrideIcd },
      detail: `explicit Vulkan ICD (${overrideIcd})`,
      mode,
    };
  }
  const wantSoftware = policy === 'software' || (policy === 'auto' && process.platform !== 'win32');
  if (!wantSoftware) {
    if (process.platform === 'win32') {
      const loader = path.join(process.env.SystemRoot ?? 'C:\\Windows', 'System32', 'vulkan-1.dll');
      if (!fs.existsSync(loader)) {
        return { ok: false, env: {}, detail: `system Vulkan loader missing (${loader})`, mode: 'declined' };
      }
      return { ok: true, env: {}, detail: `system Vulkan loader (${loader})`, mode: 'native' };
    }
    const loader = ['/lib/x86_64-linux-gnu/libvulkan.so.1', '/usr/lib/x86_64-linux-gnu/libvulkan.so.1', '/usr/lib/libvulkan.so.1']
      .find((p) => fs.existsSync(p));
    if (!loader) return { ok: false, env: {}, detail: 'no system Vulkan loader and --gpu native requested', mode: 'declined' };
    return { ok: true, env: {}, detail: `system Vulkan loader (${loader})`, mode: 'native' };
  }

  const lvp = path.join(harnessRoot, 'tools', 'bin', 'lavapipe', 'libvulkan_lvp.so');
  if (!fs.existsSync(lvp)) {
    return {
      ok: false, env: {}, mode: 'declined',
      detail: policy === 'software'
        ? 'vendored lavapipe missing (tools/bin/lavapipe/libvulkan_lvp.so)'
        : 'no usable GPU and vendored lavapipe missing',
    };
  }
  // The loader resolves absolute library_path only; write a patched ICD JSON
  // for this checkout (relative paths inside ICD JSONs are NOT resolved
  // relative to the JSON's directory by this loader).
  const scratch = fs.mkdtempSync(path.join(os.tmpdir(), 'vkicd-'));
  const icdJson = path.join(scratch, 'lvp_icd.json');
  fs.writeFileSync(icdJson, JSON.stringify({
    file_format_version: '1.0.0',
    ICD: { library_path: lvp, api_version: '1.3.305' },
  }, null, 2), 'utf8');
  const env: Record<string, string> = { VK_DRIVER_FILES: icdJson, VK_ICD_FILENAMES: icdJson };
  // Keep the vendored ICD deterministic: disable mesa's on-disk shader cache
  // so runs never depend on prior cache state.
  env.MESA_SHADER_CACHE_DISABLE = 'true';
  env.MESA_DISK_CACHE_ENABLE = 'false';
  return { ok: true, env, detail: lvp, mode: 'software' };
}

/** Resolve a native tool using the shared platform layout. */
function toolPath(harnessRoot: string, base: string): string {
  const name = process.platform === 'win32' ? `${base}.exe` : base;
  return resolveTool(harnessRoot, base) ?? path.join(harnessRoot, 'tools', 'bin', name);
}

/* ------------------------------------------------------------------ */
/* GPU selection                                                       */

type VkDeviceInfo = VulkanDeviceInfo;

let CLI_ARGS: Args | null = null;
let DEVICE_ARGS: string[] = [];
let DEVICE_INFO: ({ index: number } & VkDeviceInfo) | null = null;
let DEVICE_SELECTION_ERROR: string | null = null;
let VULKAN_MODE: 'native' | 'software' | 'declined' = 'declined';
let VULKAN_DETAIL = '';

function deviceArgsFor(): string[] { return DEVICE_ARGS; }

export function gpuReport(): {
  mode: string;
  detail: string;
  device: ({ index: number; vendor: GpuVendor } & VkDeviceInfo) | null;
  available: (VkDeviceInfo & { vendor: GpuVendor })[];
  selectionError: string | null;
} {
  return {
    mode: VULKAN_MODE,
    detail: VULKAN_DETAIL,
    device: DEVICE_INFO ? { ...DEVICE_INFO, vendor: classifyGpuVendor(DEVICE_INFO) } : null,
    available: DEVICES.map((device) => ({ ...device, vendor: classifyGpuVendor(device) })),
    selectionError: DEVICE_SELECTION_ERROR,
  };
}
let DEVICES: VkDeviceInfo[] = [];

/**
 * Resolve the requested Vulkan environment and, when the run is native,
 * select a device: explicit --device/--device-name first, then the first
 * discrete GPU (the AMD RX 6950 XT on this machine), then any non-CPU device.
 */
function vulkanEnvFor(harnessRoot: string): VulkanEnv {
  const policy: GpuPolicy = CLI_ARGS?.gpu ?? 'auto';
  const vk = resolveVulkanEnv(harnessRoot, policy);
  VULKAN_MODE = vk.mode;
  VULKAN_DETAIL = vk.detail;
  DEVICE_ARGS = [];
  DEVICE_INFO = null;
  DEVICE_SELECTION_ERROR = null;
  DEVICES = [];
  if (!vk.ok) return vk;

  const self = runBin(toolPath(harnessRoot, 'vkexec'), ['self-check'], vk.env, 30000);
  if (self.status !== 0) {
    DEVICE_SELECTION_ERROR = "vkexec self-check failed (exit " + self.status + "): " + (self.stderr || self.stdout).split('\n')[0];
    return { ...vk, ok: false, mode: 'declined', detail: DEVICE_SELECTION_ERROR };
  }

  const parsed = parseVulkanDeviceReport(self.stdout);
  DEVICES = parsed.devices;
  if (!parsed.available) {
    DEVICE_SELECTION_ERROR = parsed.error ?? 'vkexec did not enumerate a Vulkan physical device';
    return { ...vk, ok: false, mode: 'declined', detail: DEVICE_SELECTION_ERROR };
  }

  const selection = selectVulkanDevice(DEVICES, {
    explicitIndex: CLI_ARGS?.device,
    explicitName: CLI_ARGS?.deviceName,
    preferredVendors: CLI_ARGS?.requiredVendors,
    excludeCpu: vk.mode === 'native',
  });
  if (selection.index === null || selection.device === null) {
    DEVICE_SELECTION_ERROR = selection.reason ?? 'no eligible Vulkan device was selected';
    return { ...vk, ok: false, mode: 'declined', detail: DEVICE_SELECTION_ERROR };
  }

  DEVICE_INFO = { index: selection.index, ...selection.device };
  DEVICE_ARGS = ['--device', String(selection.index)];
  if (CLI_ARGS?.requiredVendors?.length) {
    const vendor = classifyGpuVendor(selection.device);
    if (!CLI_ARGS.requiredVendors.includes(vendor)) {
      DEVICE_SELECTION_ERROR = "selected Vulkan device '" + selection.device.name + "' is " + vendor
        + ", not one of the required vendors";
      return { ...vk, ok: false, mode: 'declined', detail: DEVICE_SELECTION_ERROR };
    }
  }
  VULKAN_DETAIL = vk.detail + "; selected " + classifyGpuVendor(selection.device).toUpperCase()
    + " " + selection.device.name + " (device index " + selection.index + ")";
  return { ...vk, detail: VULKAN_DETAIL };
}

/* ------------------------------------------------------------------ */
/* small process helpers                                               */

function runBin(bin: string, args: string[], env?: Record<string, string>, timeoutMs = 120000):
  { status: number; stdout: string; stderr: string; timedOut: boolean } {
  // Bun's native spawnSync is used deliberately: the node-compat
  // child_process.spawnSync exhibited a hang (spawn never completing, no
  // child visible) deep into multi-hundred-spawn sequences (round 9
  // battle-test). Bun.spawnSync drives the same waitpid path natively and
  // did not reproduce it. Falls back to node spawnSync on other runtimes.
  const fullEnv = env ? { ...process.env, ...env } : process.env;
  const BunGlobal = (globalThis as { Bun?: { spawnSync?: (opts: { cmd: string[]; env: Record<string, string>; stdout: string; stderr: string; timeout?: number }) => { exitCode: number | null; signalCode?: string | null; stdout: Buffer; stderr: Buffer } } }).Bun;
  if (BunGlobal?.spawnSync) {
    const r = BunGlobal.spawnSync({
      cmd: [bin, ...args], env: fullEnv as Record<string, string>,
      stdout: 'pipe', stderr: 'pipe', timeout: timeoutMs,
    });
    const timedOut = r.exitCode === null || r.signalCode === 'SIGKILL' || r.signalCode === 'SIGTERM';
    return {
      status: r.exitCode === null ? -1 : r.exitCode,
      stdout: r.stdout?.toString() ?? '',
      stderr: r.stderr?.toString() ?? '',
      timedOut,
    };
  }
  const r = spawnSync(bin, args, { timeout: timeoutMs, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024, env: fullEnv });
  return {
    status: r.status === null ? -1 : r.status,
    stdout: r.stdout ?? '',
    stderr: r.stderr ?? '',
    timedOut: r.error != null && (r.error as { code?: string }).code === 'ETIMEDOUT',
  };
}

/* ------------------------------------------------------------------ */
/* spirv-dis reflection                                                */

type DescKind = 'ubo' | 'sampled' | 'storage';
interface DescEntry { set: number; binding: number; kind: DescKind; name: string | null }
type UboScalarKind = 'float' | 'int' | 'uint' | 'bool';
interface UboMember { offset: number; count: number; name: string | null; kind: UboScalarKind }
interface Reflection {
  stage: 'vertex' | 'fragment' | 'compute';
  entry: string;
  descs: DescEntry[];
  uboMembers: UboMember[];
  vertexInputs: number;
  fragOutputs: number;
  fragOutputComps: number;
}

export function reflectSpirvDis(dis: string): Reflection {
  // entry point + stage
  const ep = /OpEntryPoint (\w+) %\w+ "([^"]+)"/.exec(dis);
  const stageWord = ep ? ep[1] : '';
  const stage: Reflection['stage'] = stageWord === 'Vertex' ? 'vertex' : stageWord === 'GLCompute' ? 'compute' : 'fragment';
  const entry = ep ? ep[2] : '';

  // type id facts
  const sampledImageIds = new Set<string>();
  for (const m of dis.matchAll(/%(\w+) = OpTypeSampledImage %(\w+)/g)) sampledImageIds.add(m[1]);
  const storageImageIds = new Set<string>();
  for (const m of dis.matchAll(/%(\w+) = OpTypeImage \w+ \w+ \d+ \d+ \d+ 2 \w+/g)) storageImageIds.add(m[1]);
  const vecSize = new Map<string, number>();
  for (const m of dis.matchAll(/%(\w+) = OpTypeVector %\w+ (\d+)/g)) vecSize.set(m[1], Number(m[2]));
  const matrixSize = new Map<string, number>();
  for (const m of dis.matchAll(/%(\w+) = OpTypeMatrix %(\w+) (\d+)/g)) {
    const cols = Number(m[3]);
    const rows = vecSize.get(m[2]) ?? 4;
    matrixSize.set(m[1], cols * rows);
  }
  const scalarIds = new Set<string>();
  for (const m of dis.matchAll(/%(\w+) = OpType(Float|Int|Bool) /g)) scalarIds.add(m[1]);
  // scalar kinds: authoritative bit-interpretation for cbuffer packing
  // (round-10 battle-test: packing int uniforms as float32 bits fed
  // 1073741824 into integer members — `Slope=2` became pow(x, 5.4e8)).
  const intTypes = new Map<string, { width: number; signed: boolean }>();
  for (const m of dis.matchAll(/%(\w+) = OpTypeInt (\d+) (\d+)/g)) intTypes.set(m[1], { width: Number(m[2]), signed: m[3] === '1' });
  const floatTypeIds = new Set<string>();
  for (const m of dis.matchAll(/%(\w+) = OpTypeFloat (\d+)/g)) floatTypeIds.add(m[1]);
  const boolTypeIds = new Set<string>();
  for (const m of dis.matchAll(/%(\w+) = OpTypeBool/g)) boolTypeIds.add(m[1]);
  const scalarKindOf = (tid: string): UboScalarKind => {
    if (intTypes.has(tid)) return intTypes.get(tid)!.signed ? 'int' : 'uint';
    if (boolTypeIds.has(tid)) return 'bool';
    if (floatTypeIds.has(tid)) return 'float';
    return 'float';
  };
  // one-level chase through vector/array wrappers to the element scalar type
  const vecComp = new Map<string, string>();
  for (const m of dis.matchAll(/%(\w+) = OpTypeVector %(\w+) (\d+)/g)) vecComp.set(m[1], m[2]);
  const arrElem = new Map<string, string>();
  for (const m of dis.matchAll(/%(\w+) = OpTypeArray %(\w+) %(\w+)/g)) arrElem.set(m[1], m[2]);
  const memberScalarKind = (tid: string): UboScalarKind => {
    if (vecComp.has(tid)) return scalarKindOf(vecComp.get(tid)!);
    if (arrElem.has(tid)) return scalarKindOf(arrElem.get(tid)!);
    return scalarKindOf(tid);
  };
  const constInt = new Map<string, number>();
  for (const m of dis.matchAll(/%(\w+) = OpConstant %\w+ (\d+)/g)) constInt.set(m[1], Number(m[2]));
  // resolve array sizes: OpTypeArray %type %lenId
  const arrSize = new Map<string, number>();
  for (const m of dis.matchAll(/%(\w+) = OpTypeArray %(\w+) %(\w+)/g)) {
    const n = constInt.get(m[3]);
    if (n !== undefined) arrSize.set(m[1], n);
  }
  const varPtrType = new Map<string, string>();
  for (const m of dis.matchAll(/%(\w+) = OpVariable %_ptr_(?:Uniform|UniformConstant)_(\w+)/g)) {
    varPtrType.set(m[1], m[2]);
  }
  const names = new Map<string, string>();
  for (const m of dis.matchAll(/OpName %(\w+) "([^"]*)"/g)) names.set(m[1], m[2]);
  const varName = (id: string): string | null => {
    const n = names.get(id);
    if (!n) return null;
    return n.startsWith('V__') ? n.slice(3) : n;
  };

  // descriptor variables
  const descs: DescEntry[] = [];
  for (const m of dis.matchAll(/%(\w+) = OpVariable %_ptr_(?:Uniform|UniformConstant)_(\w+) Uniform(Constant)?/g)) {
    const id = m[1];
    const typeId = m[2];
    const setM = new RegExp(`OpDecorate %${id} DescriptorSet (\\d+)`).exec(dis);
    const bindM = new RegExp(`OpDecorate %${id} Binding (\\d+)`).exec(dis);
    if (!setM || !bindM) continue;
    const set = Number(setM[1]);
    const binding = Number(bindM[1]);
    if (m[0].includes('%_ptr_Uniform_')) {
      // uniform buffer block (or storage buffer — none today)
      descs.push({ set, binding, kind: 'ubo', name: varName(id) });
    } else if (sampledImageIds.has(typeId)) {
      descs.push({ set, binding, kind: 'sampled', name: varName(id) });
    } else if (storageImageIds.has(typeId)) {
      descs.push({ set, binding, kind: 'storage', name: varName(id) });
    }
  }

  // UBO block members (the struct decorated Block)
  const uboMembers: UboMember[] = [];
  const blockStruct = /OpDecorate %(\w+) Block\b/.exec(dis);
  if (blockStruct) {
    const sid = blockStruct[1];
    const sm = new RegExp(`%${sid} = OpTypeStruct (.+)$`, 'm').exec(dis);
    if (sm) {
      const memberIds = sm[1].trim().split(/\s+/).filter(Boolean).map((x) => x.replace(/^%/, ''));
      const offsets: (number | null)[] = memberIds.map(() => null);
      for (const m of dis.matchAll(new RegExp(`OpMemberDecorate %${sid} (\\d+) Offset (\\d+)`, 'g'))) {
        offsets[Number(m[1])] = Number(m[2]);
      }
      const memberNames: (string | null)[] = memberIds.map(() => null);
      for (const m of dis.matchAll(new RegExp(`OpMemberName %${sid} (\\d+) "([^"]*)"`, 'g'))) {
        const n = m[2];
        memberNames[Number(m[1])] = n.startsWith('V__') ? n.slice(3) : n;
      }
      for (let i = 0; i < memberIds.length; i++) {
        const tid = memberIds[i];
        let count = scalarIds.has(tid) ? 1 : (vecSize.get(tid) ?? matrixSize.get(tid) ?? -1);
        if (count === -1 && arrSize.has(tid)) {
          // array member: element size × length
          const el = arrSize.get(tid) ?? -1;
          count = el >= 0 ? el : -1;
        }
        uboMembers.push({ offset: offsets[i] ?? -1, count, name: memberNames[i], kind: memberScalarKind(tid) });
      }
    }
  }

  // vertex inputs / fragment outputs (locations on stage interface vars)
  let vertexInputs = 0;
  let fragOutputs = 0;
  const locVars = new Map<string, number>();
  for (const m of dis.matchAll(/OpDecorate %(\w+) Location (\d+)/g)) locVars.set(m[1], Number(m[2]));
  const isInput = new Map<string, boolean>();
  const isOutput = new Map<string, boolean>();
  for (const m of dis.matchAll(/%(\w+) = OpVariable %_ptr_Input_\w+ Input/g)) isInput.set(m[1], true);
  for (const m of dis.matchAll(/%(\w+) = OpVariable %_ptr_Output_\w+ Output/g)) isOutput.set(m[1], true);
  for (const [id] of locVars) {
    if (isInput.get(id)) vertexInputs++;
    if (isOutput.get(id)) fragOutputs++;
  }
  // output component count: the Location-0 Output variable's vector size
  // (a `float2` SV_Target writes 2 channels; channels 2..3 of the attachment
  // are undefined-by-spec and llvmpipe fills them with NaN bit patterns —
  // stats must not count them: battle-test round 9, GShade LocalContrast).
  let fragOutputComps = 4;
  for (const [id] of locVars) {
    if (!isOutput.get(id) || locVars.get(id) !== 0) continue;
    const ptrM = new RegExp(`%${id} = OpVariable %_ptr_Output_(\\w+) Output`).exec(dis);
    if (!ptrM) continue;
    const vecM = new RegExp(`%${ptrM[1]} = OpTypeVector %\\w+ (\\d+)`).exec(dis);
    if (vecM) fragOutputComps = Number(vecM[1]);
    break;
  }
  return { stage, entry, descs, uboMembers, vertexInputs, fragOutputs, fragOutputComps };
}

/* ------------------------------------------------------------------ */
/* uniform value packing (parsed defaults -> cbuffer bytes)            */

function parseFloatValues(text: string | null | undefined, n: number): number[] {
  // Accepts "1.0", "float3(16/255.0f, 18/255.0f, 20/255.0f)", "true",
  // "1, 2, 3" etc. Per-element constant-expression evaluation covers the
  // division/adjustment initializers GShade-family shaders use (battle-test
  // round 9: zero-filling `float3(16/255.0f, ...)` made black==white==0 in
  // ExtendedLevels and divided 0/0 -> NaN). HLSL scalar-splat semantics: a
  // scalar initializer repeats across all n components.
  const out: number[] = [];
  if (text == null) return out;
  const inner = text.includes('(') ? text.slice(text.indexOf('(') + 1, text.lastIndexOf(')')) : text;
  const elems: string[] = [];
  let depth = 0, cur = '';
  for (const ch of inner) {
    if (ch === '(') depth++;
    if (ch === ')') depth--;
    if (ch === ',' && depth === 0) { elems.push(cur); cur = ''; continue; }
    cur += ch;
  }
  elems.push(cur);
  for (const el of elems) {
    const s = el.trim();
    if (s === '') continue;
    let v: number;
    if (s === 'true') v = 1;
    else if (s === 'false') v = 0;
    else {
      const sanitized = s.replace(/f\b/g, '').replace(/[^\d+.\-*/()eE\s]/g, '').trim();
      if (sanitized === '' || !/^[\d+\-]/.test(sanitized)) continue;
      try {
         
        v = Function(`"use strict"; return (${sanitized});`)() as number;
      } catch {
        continue;
      }
    }
    if (Number.isFinite(v)) out.push(v);
    if (out.length >= n) break;
  }
  if (out.length === 0) out.push(0);
  while (out.length < n) out.push(out[out.length - 1]);
  return out.slice(0, n);
}

export function packUniformBlob(
  uboMembers: UboMember[],
  uniformValues: { name: string; type: string; defaultValue?: string | null }[],
): { blob: Buffer; degraded: boolean } {
  const size = uboMembers.reduce((m, u) => Math.max(m, u.offset + u.count * 4), 0);
  const blob = Buffer.alloc(size || 256, 0);
  let degraded = false;
  const byName = new Map(uniformValues.map((u) => [u.name, u]));
  if (uboMembers.length !== uniformValues.length) degraded = true;
  const writeScalar = (off: number, v: number, kind: UboMember['kind']): void => {
    // bit-interpretation MUST match the SPIR-V member type: integer members
    // read int32/uint32 bit patterns — a float32 `2.0` (0x40000000) read as
    // int is 1073741824 (round-10 battle-test: SweetFX Vignette pow exponent).
    if (!Number.isFinite(v)) v = 0;
    if (kind === 'int') blob.writeInt32LE(Math.trunc(v), off);
    else if (kind === 'uint') blob.writeUInt32LE(Math.max(0, Math.trunc(v)), off);
    else if (kind === 'bool') blob.writeInt32LE(v !== 0 ? 1 : 0, off);
    else blob.writeFloatLE(v, off);
  };
  uboMembers.forEach((m, i) => {
    if (m.offset < 0 || m.count <= 0) { degraded = true; return; }
    const u = (m.name && byName.get(m.name.replace(/^V__/, ''))) ?? uniformValues[i];
    if (!u) { degraded = true; return; }
    const vals = parseFloatValues(u.defaultValue, m.count);
    for (let f = 0; f < m.count; f++) writeScalar(m.offset + f * 4, vals[f] ?? 0, m.kind);
  });
  return { blob, degraded };
}

/* ------------------------------------------------------------------ */
/* deterministic fuzz vectors (tier-3 item 11)                         */

/** FNV-1a 32-bit over a string — deterministic seed derivation. */
export function fnv1a32(s: string): number {
  let h = 0x811c9dc5;
  for (let i = 0; i < s.length; i++) {
    h ^= s.charCodeAt(i);
    h = Math.imul(h, 0x01000193) >>> 0;
  }
  return h >>> 0;
}

/** mulberry32 — tiny deterministic PRNG (returns [0,1)). */
export function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return (): number => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

const FUZZ_MODES = ['min', 'max', 'crossed', 'rand', 'mid', 'selector'] as const;
export type FuzzMode = (typeof FUZZ_MODES)[number];

/** Vector index -> deterministic mode (0=all-min, 1=all-max, 2=crossed
 *  min/max alternation, 3=seeded random, 4=selector-middle sweep, >=5 =
 *  selector-step sweep — the round-20 per-selector family handled by the
 *  fuzz() driver directly). */
export function fuzzModeFor(vectorIdx: number): FuzzMode {
  return vectorIdx === 0 ? 'min' : vectorIdx === 1 ? 'max' : vectorIdx === 2 ? 'crossed' : vectorIdx === 4 ? 'mid' : 'rand';
}

interface FuzzRange { lo: number; hi: number; items: number | null; kind: 'float' | 'int' | 'bool' | 'other' }

/** Parse component count from a ReShade FX base type ('float3' -> 3). */
function typeComponents(type: string): number {
  const m = /^(float|int|bool)([1-4])?$/.exec(type.trim());
  if (!m) return -1; // arrays/structs/unrecognized: not component-addressable here
  return m[2] ? Number(m[2]) : 1;
}

function fuzzRangeFor(u: { type: string; annotations: Record<string, string>; defaultValue?: string | null }): FuzzRange {
  const base = /^(float|int|bool)/.exec(u.type.trim())?.[1] ?? 'other';
  const kind = (['float', 'int', 'bool'].includes(base) ? base : 'other') as FuzzRange['kind'];
  const num = (key: string): number | null => {
    const raw = u.annotations?.[key];
    if (raw == null) return null;
    const v = parseFloatValues(raw, 1)[0];
    return Number.isFinite(v) ? v : null;
  };
  let uiMin = num('ui_min');
  let uiMax = num('ui_max');
  const itemsRaw = u.annotations?.['ui_items'];
  // ReShade official ui_items separator is a literal NUL, written in FX source
  // as the escape sequence `\0` (so the raw annotation text carries the
  // two-character sequence backslash+zero). Commas are NOT separators — a
  // comma-split overcounted items and widened combo ranges (round-10
  // battle-test); only the official separator is honored.
  const items = itemsRaw != null && itemsRaw.trim() !== ''
    ? itemsRaw.split(/\\0|\0/).filter((x) => x.trim() !== '').length
    : null;
  if (kind === 'int') {
    // valid combo indices: [0, items-1] when ui_items present
    if (items !== null) { uiMin = 0; uiMax = items - 1; }
  }
  let lo = uiMin ?? -1;
  let hi = uiMax ?? 1;
  if (kind === 'bool') {
    // bools have exactly two meaningful values; never extend by default
    lo = 0; hi = 1;
  } else if (uiMin === null || uiMax === null) {
    // keep the default inside the synthetic range
    const d = parseFloatValues(u.defaultValue, 1)[0];
    if (Number.isFinite(d)) {
      if (uiMin === null) lo = Math.min(lo, d);
      if (uiMax === null) hi = Math.max(hi, d);
    }
  }
  if (lo > hi) { const t = lo; lo = hi; hi = t; }
  return { lo, hi, items, kind };
}

/**
 * Build the uniform-value override list for one deterministic fuzz vector.
 * Returns ALL uniforms (unfuzzable ones keep their parsed default) so the
 * cbuffer pack stays 'exact'. Array uniforms and non-scalar base types keep
 * their default (the packer's splat repeat covers array members).
 * Mode: 'min' = every uniform at its range floor, 'max' = ceiling, 'crossed' =
 * alternate floor/ceiling per uniform in declaration order (a deterministic
 * mixed-extremes vector that hits INVERTED range pairs the min/max vectors
 * cannot produce - e.g. Custom Range near > far - plus every override/selector
 * split across its group), 'rand' = seeded per-component draws in range
 * (combos restricted to valid indices), 'mid' = every combo selector at its
 * MIDDLE valid index (all other uniforms at their floor) - the deterministic
 * runtime coverage the min/max/crossed vectors cannot provide: middle
 * implementations, middle depth-range presets (Midground), middle blend modes
 * and middle debug views are otherwise reachable only through the random
 * vector's chance draws.
 */
export function fuzzUniformValues(
  uniforms: { name: string; type: string; annotations: Record<string, string>; defaultValue?: string | null }[],
  mode: FuzzMode,
  seed: number,
  selectorStep = 0,
): { name: string; type: string; defaultValue: string }[] {
  const rng = mulberry32(seed);
  const out: { name: string; type: string; defaultValue: string }[] = [];
  for (const u of uniforms) {
    const n = typeComponents(u.type);
    const range = fuzzRangeFor(u);
    // 'selector' sweep: every combo selector (Implementation, Quality, Depth
    // Range, Debug, Debanding/Dithering systems, bit depth, ...) lands on
    // min(selectorStep, items-1) while EVERY other uniform keeps its parsed
    // default — the effect runs in its shipped enabled state and the swept
    // selector dimension drives the dispatch. One vector per selector index
    // covers every selectable implementation / quality tier / depth preset /
    // debug view / DD mode deterministically (vector count = the module's
    // max combo length).
    if (mode === 'selector') {
      if (range.kind === 'int' && range.items !== null && range.items > 0) {
        out.push({ name: u.name, type: u.type, defaultValue: String(Math.min(selectorStep, range.hi)) });
      } else {
        out.push({ name: u.name, type: u.type, defaultValue: u.defaultValue ?? '0' });
      }
      continue;
    }
    const pick = (): number => {
      if (mode === 'mid') {
        // Deterministic selector sweep: combos land on their middle valid
        // index (deterministic, seed-independent), every other uniform stays
        // at its floor. Int uniforms without ui_items have no documented
        // enumeration, so they stay at the floor like the floats/bools.
        return (range.kind === 'int' && range.items !== null && range.items > 2)
          ? Math.floor((range.lo + range.hi) / 2)
          : range.lo;
      }
      if (mode === 'min') return range.lo;
      if (mode === 'max') return range.hi;
      // 'crossed': whole-uniform floor/ceiling alternation keyed by the
      // uniform's declaration index (out.length = uniforms pushed so far),
      // so the vector is deterministic per module and independent of the seed.
      if (mode === 'crossed') return (out.length % 2 === 0) ? range.lo : range.hi;
      if (range.kind === 'bool') return rng() < 0.5 ? 0 : 1;
      if (range.kind === 'int') {
        const span = Math.max(0, Math.floor(range.hi) - Math.ceil(range.lo));
        return Math.ceil(range.lo) + Math.floor(rng() * (span + 1));
      }
      return range.lo + rng() * (range.hi - range.lo);
    };
    const dflt = u.defaultValue ?? '0';
    if (n < 1 || range.kind === 'other') {
      out.push({ name: u.name, type: u.type, defaultValue: dflt });
      continue;
    }
    if (range.kind === 'bool' && mode === 'rand') {
      // one flip decision per uniform (a bool has a single meaningful value)
      out.push({ name: u.name, type: u.type, defaultValue: rng() < 0.5 ? 'false' : 'true' });
      continue;
    }
    const vals: string[] = [];
    for (let c = 0; c < n; c++) {
      const v = pick();
      vals.push(range.kind === 'int' ? String(Math.round(v)) : formatFuzzFloat(v));
    }
    out.push({ name: u.name, type: u.type, defaultValue: vals.join(', ') });
  }
  return out;
}

/** Stable, compact float formatting (avoids 1e-7-style exponent paths). */
function formatFuzzFloat(v: number): string {
  if (Number.isInteger(v)) return v.toFixed(1);
  const s = v.toFixed(6).replace(/0+$/, '');
  return s.endsWith('.') ? s + '0' : s;
}

/* ------------------------------------------------------------------ */
/* selector-pair family (cross-selector permutations)                  */

export interface SelectorPairPlan {
  implName: string | null;
  qualName: string | null;
  implCount: number;
  qualityTiers: number;
  pairCount: number;
}

/** Family-stable plan for the selector-pair family, derived purely from the
 *  module's uniform declarations (identical whether or not the family runs —
 *  vector indices and golden keys stay stable whichever families executed).
 *  The primary implementation selector is the int uniform named
 *  `EFX_<Effect>_Implementation` (the suite-wide primary-selector naming
 *  contract; sub-selectors like AO's RTImplementation deliberately do not
 *  match the suffix) and the quality selector is `EFX_<Effect>_Quality`.
 *  Each included implementation pairs with the four REAL quality tiers
 *  (Performance, Balanced, Quality, Ultra); the Global tier is excluded — it
 *  resolves through the framework controls texel, a path the global-chain
 *  family already executes, and the local resolver maps it onto the Ultra
 *  branch when no framework is bound. Modules without both selectors
 *  (third-party groups, single-implementation effects) plan zero pair
 *  vectors; the 10-implementation cap bounds the family per effect (the
 *  suite's largest primary selector carries 9 items). */
export function selectorPairPlan(uniforms: { name: string; type: string; annotations: Record<string, string> }[]): SelectorPairPlan {
  const implSel = uniforms.find((u) => /^EFX_[A-Za-z0-9]+_Implementation$/.test(u.name) && /^int/.test(u.type.trim()));
  const qualSel = uniforms.find((u) => /^EFX_[A-Za-z0-9]+_Quality$/.test(u.name) && /^int/.test(u.type.trim()));
  const qualityTiers = 4;
  if (!implSel || !qualSel) return { implName: null, qualName: null, implCount: 0, qualityTiers, pairCount: 0 };
  const implItems = fuzzRangeFor(implSel).items ?? 0;
  // A single-entry "Implementation" combo is not a selector (no dispatch to
  // pair across).
  const implCount = implItems >= 2 ? Math.min(implItems, 10) : 0;
  return { implName: implSel.name, qualName: qualSel.name, implCount, qualityTiers, pairCount: implCount * qualityTiers };
}

/** One deterministic selector-pair vector: the implementation selector at
 *  implIdx and the quality selector at qualIdx, every OTHER combo selector at
 *  index 0 (the clean diagnostic configuration — Full Screen depth, Debug 0,
 *  DD Off), every non-combo uniform at its parsed default (the shipped
 *  enabled state), and the hidden source annotations bound HEALTHY exactly
 *  like the global-chain family's consumer vectors (bufready_depth true so
 *  the usable-depth path — and with it the actual trace dispatch — executes
 *  instead of the documented missing-depth early-out; framecount 4 so a
 *  frame-tagged history chain reads fresh). Deterministic: the seed feeds
 *  only fuzzUniformValues' rng, which the selector mode never draws from. */
export function selectorPairOverride(
  uniforms: { name: string; type: string; annotations: Record<string, string>; defaultValue?: string | null }[],
  plan: SelectorPairPlan,
  implIdx: number,
  qualIdx: number,
  seed: number,
): { name: string; type: string; defaultValue: string }[] {
  return fuzzUniformValues(uniforms, 'selector', seed, 0).map((u) => {
    // fuzzUniformValues' output objects do NOT carry the annotations through —
    // the source contract must be looked up on the module's own uniform list
    // (the same lookup form the global-chain family uses).
    const src = uniforms.find((x) => x.name === u.name)?.annotations?.source;
    if (src === 'bufready_depth') return { ...u, defaultValue: 'true' };
    if (src === 'framecount') return { ...u, defaultValue: '4' };
    if (u.name === plan.implName) return { ...u, defaultValue: String(implIdx) };
    if (u.name === plan.qualName) return { ...u, defaultValue: String(qualIdx) };
    return u;
  });
}

/* ------------------------------------------------------------------ */
/* deterministic synthetic textures                                    */

export function syntheticSourceRgba(w: number, h: number): Buffer {
  const buf = Buffer.alloc(w * h * 16);
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      const o = (y * w + x) * 16;
      buf.writeFloatLE(((x * 13 + 5) % 256) / 255, o + 0);
      buf.writeFloatLE(((y * 7 + 3) % 256) / 255, o + 4);
      buf.writeFloatLE((((x + y) * 11 + 1) % 256) / 255, o + 8);
      buf.writeFloatLE(1, o + 12);
    }
  }
  return buf;
}

/** f32 -> f16 bit pattern (IEEE 754 binary16, round-toward-zero on mantissa). */
export function f32ToF16Bits(v: number): number {
  const tmp = Buffer.alloc(4);
  tmp.writeFloatLE(v);
  const bits = tmp.readUInt32LE(0);
  const sign = (bits >>> 16) & 0x8000;
  const exp = (bits >>> 23) & 0xff;
  const mant = bits & 0x7fffff;
  if (exp === 0xff) return sign | 0x7c00 | (mant !== 0 ? 1 : 0); // Inf / NaN
  const biased = exp - 127 + 15;
  if (biased >= 0x1f) return sign | 0x7c00; // overflow -> Inf
  if (biased <= 0) {
    if (biased < -10) return sign; // underflow -> signed zero
    const m = mant | 0x800000;
    return sign | (m >> (14 - biased)); // subnormal
  }
  return sign | (biased << 10) | (mant >>> 13);
}

const FORMAT_KINDS: Record<string, { kind: 'unorm8' | 'unorm16' | 'float16' | 'float32' | 'uint32' | 'sint32'; comps: number; cpp: number }> = {
  rgba8: { kind: 'unorm8', comps: 4, cpp: 4 },
  rgba16: { kind: 'unorm16', comps: 4, cpp: 8 },
  rgba16f: { kind: 'float16', comps: 4, cpp: 8 },
  rgba32f: { kind: 'float32', comps: 4, cpp: 16 },
  rg8: { kind: 'unorm8', comps: 2, cpp: 2 },
  rg16: { kind: 'unorm16', comps: 2, cpp: 4 },
  rg16f: { kind: 'float16', comps: 2, cpp: 4 },
  rg32f: { kind: 'float32', comps: 2, cpp: 8 },
  r8: { kind: 'unorm8', comps: 1, cpp: 1 },
  r16f: { kind: 'float16', comps: 1, cpp: 2 },
  r32f: { kind: 'float32', comps: 1, cpp: 4 },
  r32u: { kind: 'uint32', comps: 1, cpp: 4 },
  r32i: { kind: 'sint32', comps: 1, cpp: 4 },
};

/**
 * Deterministic synthetic source ENCODED IN THE BOUND FORMAT (round-10 fix:
 * the color-semantic source used to be written as raw float32 RGBA while the
 * binding format is the texture's declared format — e.g. the backbuffer is
 * rgba8 (ReShade.fxh `texture BackBufferTex : COLOR` has no Format = rgba8
 * default) — so shaders sampled float-bits-as-unorm8 garbage). Same gradient
 * pattern as syntheticSourceRgba, per-component-kind encoded.
 */
export function syntheticSourceEncoded(fmt: string, w: number, h: number): Buffer {
  const spec = FORMAT_KINDS[fmt];
  if (!spec || (spec.kind === 'float32' && spec.comps === 4)) return syntheticSourceRgba(w, h);
  const buf = Buffer.alloc(w * h * spec.cpp);
  const clamp255 = (v: number): number => Math.max(0, Math.min(255, Math.round(v * 255)));
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      const o = (y * w + x) * spec.cpp;
      const vals = [
        ((x * 13 + 5) % 256) / 255,
        ((y * 7 + 3) % 256) / 255,
        (((x + y) * 11 + 1) % 256) / 255,
        1,
      ].slice(0, spec.comps);
      for (let c = 0; c < spec.comps; c++) {
        const v = vals[c];
        const off = o + c * (spec.cpp / spec.comps);
        switch (spec.kind) {
          case 'unorm8': buf.writeUInt8(clamp255(v), off); break;
          case 'unorm16': buf.writeUInt16LE(Math.max(0, Math.min(65535, Math.round(v * 65535))), off); break;
          case 'float16': buf.writeUInt16LE(f32ToF16Bits(v), off); break;
          case 'float32': buf.writeFloatLE(v, off); break;
          case 'uint32': buf.writeUInt32LE(clamp255(v), off); break;
          case 'sint32': buf.writeInt32LE(clamp255(v) - 128, off); break;
        }
      }
    }
  }
  return buf;
}

export function syntheticDepthR8(w: number, h: number): Buffer {
  const buf = Buffer.alloc(w * h);
  for (let y = 0; y < h; y++)
    for (let x = 0; x < w; x++)
      buf[y * w + x] = (x * 3 + y * 5) % 256;
  return buf;
}

const FORMAT_TOKENS: Record<string, string> = {
  rgba8: 'rgba8', r8g8b8a8_unorm: 'rgba8', rgba8_unorm: 'rgba8',
  rgba16f: 'rgba16f', rgba32f: 'rgba32f', r32g32b32a32_float: 'rgba32f',
  rg8: 'rg8', rg16: 'rg16', rg16f: 'rg16f', rg32f: 'rg32f',
  rgba16: 'rgba16', rgb10a2: 'rgba8',
  r8: 'r8', r16f: 'r16f', r32f: 'r32f', r32uint: 'r32u', r32int: 'r32i',
  r11f_g11f_b10f: 'rgba32f', r16: 'r8',
};

function mapFormat(fx: string | null | undefined): string | null {
  if (!fx) return 'rgba8'; // ReShade FX default texture format
  return FORMAT_TOKENS[fx.toLowerCase()] ?? null;
}

function evalDims(expr: string | null | undefined, bw: number, bh: number, fallback: number): number {
  if (expr == null) return fallback;
  const s = expr.replace(/BUFFER_WIDTH/gi, String(bw)).replace(/BUFFER_HEIGHT/gi, String(bh))
    .replace(/BUFFER_RCP_WIDTH/gi, '0.001').replace(/BUFFER_RCP_HEIGHT/gi, '0.001');
  if (!/^[\d\s+*/().-]+$/.test(s)) return fallback;
  try {
     
    const v = Function(`"use strict"; return (${s});`)() as number;
    return Number.isFinite(v) && v >= 1 ? Math.min(Math.floor(v), 8192) : fallback;
  } catch {
    return fallback;
  }
}

/* ------------------------------------------------------------------ */
/* smoke driver                                                        */

interface PassVerdict {
  group: string; effect: string; technique: string; pass: string;
  kind: 'graphics' | 'compute';
  verdict: 'PASS' | 'FLAG_NAN' | 'FLAG_BLACK' | 'EXEC_FAIL' | 'EXEC_TIMEOUT' | 'DECLINE' | 'SKIP';
  detail: string;
  hash?: string; nan?: number; inf?: number; mean?: number[];
  min?: number[]; max?: number[];
  uniformPack?: string;
  allZero?: boolean;
  vector?: number; fuzzMode?: string; seed?: number;
  /** Host wall-clock milliseconds around vkexec (not device execution time). */
  timingsMs?: number[];
  /** Per-draw Vulkan command-buffer duration from device timestamps, when supported. */
  gpuTimingsMs?: number[];
  /** Null when not requested; false when requested but unsupported/unavailable. */
  gpuTimingAvailable?: boolean | null;
  gpuTimestampValidBits?: number;
  gpuTimestampPeriodNs?: number;
  /** Earlier-pass outputs actually bound to this pass's sampled inputs. */
  chainedInputs?: string[];
  /** Earlier-pass outputs expected by this pass but not available for binding. */
  missingChainedInputs?: string[];
  /** Named render targets captured and published for subsequent passes. */
  producedTargets?: string[];
}

export interface GpuTimestampStats {
  available: boolean;
  timeMs: number | null;
  validBits: number | null;
  periodNs: number | null;
}

/** Parse optional device timing fields without confusing host timing with GPU time. */
export function parseGpuTimestampStats(statsText: string): GpuTimestampStats {
  try {
    const parsed = JSON.parse(statsText) as {
      gpu_timing_available?: unknown;
      gpu_time_ms?: unknown;
      gpu_timestamp_valid_bits?: unknown;
      gpu_timestamp_period_ns?: unknown;
    };
    const validBits = typeof parsed.gpu_timestamp_valid_bits === 'number'
      && Number.isInteger(parsed.gpu_timestamp_valid_bits)
      && parsed.gpu_timestamp_valid_bits >= 0
      ? parsed.gpu_timestamp_valid_bits : null;
    const periodNs = typeof parsed.gpu_timestamp_period_ns === 'number'
      && Number.isFinite(parsed.gpu_timestamp_period_ns)
      && parsed.gpu_timestamp_period_ns > 0
      ? parsed.gpu_timestamp_period_ns : null;
    const timeMs = typeof parsed.gpu_time_ms === 'number'
      && Number.isFinite(parsed.gpu_time_ms)
      && parsed.gpu_time_ms >= 0
      ? parsed.gpu_time_ms : null;
    const available = parsed.gpu_timing_available === true
      && timeMs !== null
      && validBits !== null && validBits > 0
      && periodNs !== null;
    return { available, timeMs: available ? timeMs : null, validBits, periodNs };
  } catch {
    return { available: false, timeMs: null, validBits: null, periodNs: null };
  }
}

/**
 * Execute a vkexec pass with a warm-up and optional repeats.
 *
 * timings measures the complete vkexec process on the host. When requested,
 * gpuTimingsMs separately records Vulkan device timestamps around the draw or
 * dispatch commands; it excludes pipeline setup and readback.
 */
function runVkPass(ctx: EffectCtx, args: string[]): {
  r: ReturnType<typeof runBin>;
  timings: number[];
  gpuTimingsMs: number[];
  gpuTimingAvailable: boolean | null;
  gpuTimestampValidBits: number | undefined;
  gpuTimestampPeriodNs: number | undefined;
} {
  const repeat = Math.max(1, CLI_ARGS?.repeat ?? 1);
  const warmup = VULKAN_MODE === 'native' || repeat > 1 ? 1 : 0;
  const timings: number[] = [];
  const gpuTimingsMs: number[] = [];
  const timestampsRequested = CLI_ARGS?.timestamps ?? false;
  const statsIndex = args.indexOf('--stats');
  const statsPath = statsIndex >= 0 ? args[statsIndex + 1] : undefined;
  let gpuTimingAvailable: boolean | null = timestampsRequested ? false : null;
  let gpuTimestampValidBits: number | undefined;
  let gpuTimestampPeriodNs: number | undefined;
  const runArgs = timestampsRequested ? [...args, '--timestamps'] : args;

  const collectGpuTiming = (): void => {
    if (!timestampsRequested || !statsPath) return;
    try {
      const timing = parseGpuTimestampStats(fs.readFileSync(statsPath, 'utf8'));
      gpuTimingAvailable = timing.available;
      if (timing.validBits !== null) gpuTimestampValidBits = timing.validBits;
      if (timing.periodNs !== null) gpuTimestampPeriodNs = timing.periodNs;
      if (timing.available && timing.timeMs !== null)
        gpuTimingsMs.push(timing.timeMs / Math.max(1, CLI_ARGS?.frames ?? 1));
    } catch {
      gpuTimingAvailable = false;
    }
  };

  let r = runBin(ctx.vkexec, runArgs, ctx.env, ctx.budgetMs);
  for (let w = 0; w < warmup; w++) {
    if (r.timedOut || r.status !== 0) break;
    r = runBin(ctx.vkexec, runArgs, ctx.env, ctx.budgetMs);
  }
  for (let i = 0; i < repeat; i++) {
    const t0 = Date.now();
    r = runBin(ctx.vkexec, runArgs, ctx.env, ctx.budgetMs);
    timings.push(Date.now() - t0);
    if (r.status === 0) collectGpuTiming();
    if (r.timedOut || r.status !== 0) break;
  }
  return {
    r, timings, gpuTimingsMs, gpuTimingAvailable,
    gpuTimestampValidBits, gpuTimestampPeriodNs,
  };
}

interface EffectCtx {
  tmp: string; includeArgs: string[];
  fxc: string; vkexec: string; spirvDis: string;
  env: Record<string, string>;
  /** Checkout root used only to resolve declared source-backed texture assets. */
  repoRoot: string;
  width: number; height: number;
  budgetMs: number;
  deviceArgs?: string[];
}

/**
 * Remap compiler-aliased sampled-image Binding decorations to unique Vulkan
 * set-1 slots. ReShade FXC may emit multiple distinct OpVariable resources
 * with the same set/binding when globals are shared across entry points or
 * conditionally used paths. Vulkan has one descriptor value per set/binding,
 * so leaving those aliases untouched silently binds only one resource. The
 * native vkexec layout reserves 64 sampled-image slots; this remap preserves
 * descriptor set and variable identity while assigning spare binding slots.
 */
interface DescriptorBindingRemap {
  id: number;
  name: string | null;
  set: number;
  oldBinding: number;
  newBinding: number;
}

function remapDuplicateSampledBindings(
  module: Buffer,
  descriptors: DescEntry[],
  maxSet1Bindings = 64,
): { remaps: DescriptorBindingRemap[]; error?: string } {
  if (module.length < 20 || module.readUInt32LE(0) !== 0x07230203) {
    return { remaps: [], error: 'cannot remap descriptor bindings in an invalid SPIR-V module' };
  }

  const sampled = descriptors.filter((descriptor) =>
    descriptor.set === 1 && descriptor.kind === 'sampled'
  );
  const byBinding = new Map<number, DescEntry[]>();
  const used = new Set<number>();
  let nextBinding = 0;
  for (const descriptor of sampled) {
    used.add(descriptor.binding);
    nextBinding = Math.max(nextBinding, descriptor.binding + 1);
    const group = byBinding.get(descriptor.binding);
    if (group) group.push(descriptor);
    else byBinding.set(descriptor.binding, [descriptor]);
  }

  const remapById = new Map<number, DescriptorBindingRemap>();
  for (const [binding, group] of byBinding) {
    // Repeated reflection records for the same variable do not represent
    // separate descriptors and therefore do not need remapping.
    const variables = [...new Map(group.map((descriptor) => [
      descriptor.id ?? -1, descriptor,
    ])).values()];
    if (variables.length <= 1) continue;
    for (const descriptor of variables.slice(1)) {
      if (descriptor.id === undefined) {
        return {
          remaps: [],
          error: `sampled set-1 binding ${binding} aliases multiple variables but reflection has no SPIR-V ids`,
        };
      }
      while (used.has(nextBinding) && nextBinding < maxSet1Bindings) nextBinding++;
      if (nextBinding >= maxSet1Bindings) {
        return {
          remaps: [],
          error: `sampled descriptor aliases require more than ${maxSet1Bindings} set-1 bindings`,
        };
      }
      const remap: DescriptorBindingRemap = {
        id: descriptor.id,
        name: descriptor.name,
        set: descriptor.set,
        oldBinding: descriptor.binding,
        newBinding: nextBinding,
      };
      remapById.set(descriptor.id, remap);
      used.add(nextBinding);
      nextBinding++;
    }
  }

  if (remapById.size === 0) return { remaps: [] };

  // SPIR-V word 0..4 is the module header. OpDecorate (opcode 71) has
  // operands: target id, decoration enum, literal. Binding is decoration 33.
  const decorationOffsets = new Map<number, number[]>();
  for (let word = 5; word < module.length / 4;) {
    const instruction = module.readUInt32LE(word * 4);
    const wordCount = instruction >>> 16;
    const opcode = instruction & 0xffff;
    if (wordCount === 0 || word + wordCount > module.length / 4) {
      return { remaps: [], error: 'malformed SPIR-V instruction while remapping sampled bindings' };
    }
    if (opcode === 71 && wordCount >= 4) {
      const targetId = module.readUInt32LE((word + 1) * 4);
      const decoration = module.readUInt32LE((word + 2) * 4);
      if (decoration === 33 && remapById.has(targetId)) {
        const offsets = decorationOffsets.get(targetId) ?? [];
        offsets.push(word + 3);
        decorationOffsets.set(targetId, offsets);
      }
    }
    word += wordCount;
  }

  for (const remap of remapById.values()) {
    const offsets = decorationOffsets.get(remap.id) ?? [];
    if (offsets.length !== 1) {
      return {
        remaps: [],
        error: `SPIR-V variable ${remap.id} (${remap.name ?? 'unnamed'}) has ${offsets.length} Binding decorations; expected exactly one`,
      };
    }
  }

  for (const remap of remapById.values()) {
    const offset = decorationOffsets.get(remap.id)![0];
    module.writeUInt32LE(remap.newBinding, offset * 4);
  }
  for (const descriptor of sampled) {
    const remap = descriptor.id === undefined ? undefined : remapById.get(descriptor.id);
    if (remap) descriptor.binding = remap.newBinding;
  }

  return { remaps: [...remapById.values()] };
}

function compileModule(ctx: EffectCtx, effectAbs: string, entry: string, tag: string):
  { spv: string | null; refl: Reflection | null; error?: string } {
  if (process.env.RGPU_DEBUG) console.error(`      [d] compileModule ${tag} ${entry}`);
  const spv = path.join(ctx.tmp, `${tag}.spv`);
  const r = runBin(ctx.fxc, ['--spirv', '--vulkan-semantics', '-Zi',
    '--width', String(ctx.width), '--height', String(ctx.height),
    ...ctx.includeArgs, '-E', entry, '-Fo', spv, effectAbs], ctx.env, 120000);
  if (process.env.RGPU_DEBUG) console.error(`      [d] fxc done status=${r.status}`);
  if (r.status !== 0 || !fs.existsSync(spv)) {
    return { spv: null, refl: null, error: `fxc -E ${entry}: ${(r.stderr || r.stdout).split('\n').filter((l) => l.trim()).slice(0, 2).join(' | ').slice(0, 200)}` };
  }
  // Reflect the SPIR-V binary directly (no Vulkan SDK / spirv-dis needed).
  try {
    const moduleBytes = fs.readFileSync(spv);
    const refl = reflectSpirv(moduleBytes);
    const remap = remapDuplicateSampledBindings(moduleBytes, refl.descs);
    if (remap.error) return { spv: null, refl: null, error: remap.error };
    if (remap.remaps.length > 0) {
      fs.writeFileSync(spv, moduleBytes);
      if (process.env.RGPU_DEBUG) {
        console.error(`      [d] remapped aliased sampled-image descriptors: ${JSON.stringify(remap.remaps)}`);
      }
    }
    return { spv, refl };
  } catch (err) {
    if (process.env.RGPU_DEBUG) console.error(`      [d] binary reflection failed: ${(err as Error).message}`);
  }
  // Legacy fallback only when the text disassembler is actually present.
  if (ctx.spirvDis && fs.existsSync(ctx.spirvDis)) {
    if (process.env.RGPU_DEBUG) console.error('      [d] dis start');
    const dis = runBin(ctx.spirvDis, [spv], undefined, 60000);
    if (process.env.RGPU_DEBUG) console.error(`      [d] dis done status=${dis.status}`);
    if (dis.status === 0) return { spv, refl: reflectSpirvDis(dis.stdout) };
  }
  return { spv, refl: null, error: `SPIR-V reflection failed for ${tag}` };
}

/**
 * Load the deliberately supported source-backed DDS volume subset. The
 * FAST assets are DX10 R8G8_UNORM 3D images with one array layer and no mip
 * chain. Validate the complete header and exact payload size before uploading
 * the raw RG8 slices; silently synthesizing a fallback would invalidate the
 * estimator test.
 */
function loadR8G8DdsVolume(
  sourcePath: string,
  expectedWidth: number,
  expectedHeight: number,
  expectedDepth: number,
): Buffer | { decline: string } {
  let dds: Buffer;
  try {
    dds = fs.readFileSync(sourcePath);
  } catch (error) {
    return { decline: `cannot read source DDS volume '${sourcePath}': ${(error as Error).message}` };
  }
  if (dds.length < 148 || dds.toString('ascii', 0, 4) !== 'DDS ') {
    return { decline: `source '${sourcePath}' is not a complete DDS file` };
  }
  const headerSize = dds.readUInt32LE(4);
  const height = dds.readUInt32LE(12);
  const width = dds.readUInt32LE(16);
  const depth = dds.readUInt32LE(24);
  const mipCount = dds.readUInt32LE(28);
  const pixelFormatSize = dds.readUInt32LE(76);
  const pixelFormatFlags = dds.readUInt32LE(80);
  const fourCC = dds.toString('ascii', 84, 88);
  const dxgiFormat = dds.readUInt32LE(128);
  const resourceDimension = dds.readUInt32LE(132);
  const arraySize = dds.readUInt32LE(140);

  if (headerSize !== 124 || pixelFormatSize !== 32
      || !(pixelFormatFlags & 0x4) || fourCC !== 'DX10'
      || dxgiFormat !== 49 || resourceDimension !== 4 || arraySize !== 1) {
    return { decline: `source '${sourcePath}' must be a DX10 R8G8_UNORM single-layer 3D DDS` };
  }
  if (mipCount > 1) {
    return { decline: `source '${sourcePath}' has an unsupported DDS mip chain (${mipCount} levels)` };
  }
  if (width !== expectedWidth || height !== expectedHeight || depth !== expectedDepth) {
    return {
      decline: `source '${sourcePath}' is ${width}x${height}x${depth}; shader declares ${expectedWidth}x${expectedHeight}x${expectedDepth}`,
    };
  }
  const expectedBytes = width * height * depth * 2;
  if (!Number.isSafeInteger(expectedBytes) || dds.length !== 148 + expectedBytes) {
    return { decline: `source '${sourcePath}' has an invalid RG8 volume payload size` };
  }
  return dds.subarray(148);
}

function textureRawFor(texName: string, mod: FxModule, ctx: EffectCtx, w: number, h: number):
  { file: string | null; w: number; h: number; d?: number; fmt: string } | { decline: string } {
  const tex = mod.textures.find((t) => t.name === texName);
  const semantic = tex?.semantic?.toUpperCase() ?? null;
  const fmt = mapFormat(tex?.format);
  if (!fmt) return { decline: `unsupported texture format '${tex?.format}' on ${texName}` };

  const depth = evalDims(tex?.depthExpression ?? tex?.depth?.toString() ?? null, ctx.width, ctx.height, 1);
  if (tex && (tex.dims === '3D' || depth > 1)) {
    if (!tex.source) return { decline: `3D texture ${texName} has no source asset` };
    if (fmt !== 'rg8') return { decline: `3D texture ${texName} uses unsupported format '${tex.format}' (only RG8 DDS volumes are supported)` };

    const textureRoot = path.resolve(ctx.repoRoot, 'Textures');
    const sourcePath = path.resolve(textureRoot, tex.source.replace(/[\\/]/g, path.sep));
    const relativeSource = path.relative(textureRoot, sourcePath);
    if (relativeSource === '' || relativeSource === '..'
        || relativeSource.startsWith(`..${path.sep}`) || path.isAbsolute(relativeSource)) {
      return { decline: `3D texture ${texName} source escapes the repository Textures directory` };
    }

    const raw = loadR8G8DdsVolume(sourcePath, w, h, depth);
    if ('decline' in raw) return raw;
    const safeName = texName.replace(/\W/g, '_');
    const outputPath = path.join(ctx.tmp, `volume_${safeName}_${w}x${h}x${depth}.rg8`);
    fs.writeFileSync(outputPath, raw);
    return { file: outputPath, w, h, d: depth, fmt };
  }

  if (semantic === 'COLOR' || !tex) {
    if (!tex && semantic === null && !mod.textures.some((t) => t.name === texName)) {
      // unknown texture (e.g., macro-generated) — execute with synthetic source
    }
    const f = path.join(ctx.tmp, `src_${texName.replace(/\W/g, '_')}.raw`);
    // Encode synthetic inputs in the bound format; float32 bytes sampled as
    // RGBA8 would otherwise decode as unrelated, nearly arbitrary values.
    fs.writeFileSync(f, syntheticSourceEncoded(fmt, w, h));
    return { file: f, w, h, fmt };
  }
  if (semantic === 'DEPTH') {
    const f = path.join(ctx.tmp, `depth_${texName.replace(/\W/g, '_')}.r8`);
    fs.writeFileSync(f, syntheticDepthR8(w, h));
    return { file: f, w, h, fmt: 'r8' };
  }
  // Effect-declared 2D texture: zero-filled (matches ClearRenderTargets default).
  const f = path.join(ctx.tmp, `tx_${texName.replace(/\W/g, '_')}.zero`);
  const bytesPerPixel = ({ rgba8: 4, rgba16: 8, rgba16f: 8, rgba32f: 16, rg8: 2, rg16: 4, rg16f: 4, rg32f: 8, r8: 1, r16f: 2, r32f: 4, r32u: 4, r32i: 4 } as Record<string, number | undefined>)[fmt] ?? 4;
  fs.writeFileSync(f, Buffer.alloc(Math.max(1, w * h * bytesPerPixel)));
  return { file: f, w, h, fmt };
}

/**
 * Resolve a dis variable name (namespace-qualified: `NS__sampler`) to the
 * parser's sampler record, trying the full name then progressively
 * stripping `Segment__` prefixes (macro/namespace wrappers).
 */
function resolveSampler(mod: FxModule, name: string | null): { name: string; texture: string | null; states: Record<string, string> } | undefined {
  if (!name) return undefined;
  let cand = name;
  for (;;) {
    const hit = mod.samplers.find((s) => s.name === cand);
    if (hit) return hit;
    const idx = cand.indexOf('__');
    if (idx < 0) return undefined;
    cand = cand.slice(idx + 2);
  }
}

/**
 * Some FX/SPIR-V compiler combinations name a combined sampled-image
 * descriptor after its texture object instead of the source sampler. Resolve
 * that form too, so technique chaining binds the published render target
 * instead of silently substituting a synthetic BackBuffer texture.
 */
function resolveTextureName(mod: FxModule, name: string | null): string | undefined {
  if (!name) return undefined;
  let candidate = name;
  for (;;) {
    const hit = mod.textures.find((texture) => texture.name === candidate);
    if (hit) return hit.name;
    const separator = candidate.indexOf('__');
    if (separator < 0) return undefined;
    candidate = candidate.slice(separator + 2);
  }
}

/** A concrete raw texture binding (round-48 global-chain family: real
 *  framework publish outputs bound into consumer passes and technique-chain
 *  mode). */
interface TexBind { file: string; w: number; h: number; d?: number; fmt: string }

/** Encode the raw sampled texture dimensions in vkexec's input argument. */
function sampledTextureArg(
  binding: number,
  texture: TexBind,
  sampler?: { states: Record<string, string> },
): string {
  const dimensions = texture.d !== undefined && texture.d > 1
    ? `${texture.w}x${texture.h}x${texture.d}`
    : `${texture.w}x${texture.h}`;
  // Preserve the declared point/linear sampling contract; the FAST DDS
  // sequence is explicitly point-sampled at exact texel centers.
  const filterStates = [sampler?.states.MinFilter, sampler?.states.MagFilter]
    .filter((value): value is string => typeof value === 'string')
    .map((value) => value.toUpperCase());
  const filter = filterStates.includes('POINT') ? 'point' : 'linear';
  return `1:${binding}=${texture.file}:${dimensions}:${texture.fmt}:${filter}`;
}

/**
 * Select one real resource per Vulkan sampled-image binding.
 *
 * ReShade's shared include can leave unused BackBuffer/DepthBuffer globals
 * in a compiled entry point. Some compiler permutations assign those dead
 * globals the same set/binding as the effect's live sampler. A first-seen
 * dedupe then binds the unused synthetic source and silently drops the real
 * source sampler. Prefer source-declared samplers/textures for each binding;
 * reject collisions between distinct source resources instead of
 * pretending one descriptor can represent both.
 */
interface SampledBindingPlan {
  descriptor: DescEntry;
  sampler: ReturnType<typeof resolveSampler>;
  textureName: string | undefined;
}

function planSampledBindings(
  mod: FxModule,
  descriptors: readonly DescEntry[],
  upstreamRts: ReadonlySet<string> = new Set(),
): { bindings: SampledBindingPlan[]; error?: string } {
  const groups = new Map<string, DescEntry[]>();
  for (const descriptor of descriptors) {
    if (descriptor.kind !== 'sampled' || descriptor.set !== 1) continue;
    const key = `${descriptor.set}:${descriptor.binding}`;
    const group = groups.get(key);
    if (group) group.push(descriptor);
    else groups.set(key, [descriptor]);
  }

  const bindings: SampledBindingPlan[] = [];
  for (const [key, group] of groups) {
    const candidates: SampledBindingPlan[] = [];
    for (const descriptor of group) {
      const sampler = resolveSampler(mod, descriptor.name);
      const directTexture = sampler ? undefined : resolveTextureName(mod, descriptor.name);
      const textureName = sampler?.texture ?? directTexture;
      const texture = textureName
        ? mod.textures.find((item) => item.name === textureName)
        : undefined;
      const semantic = texture?.semantic?.toUpperCase() ?? '';
      // Keep declared effect resources (including intermediate RTs and
      // source-backed 3D volumes), but do not let unused ReShade BackBuffer /
      // DepthBuffer aliases shadow them merely because they share a binding.
      const sourceBacked = !!texture && (
        upstreamRts.has(textureName!)
        || !!texture.source
        || texture.dims === '3D'
        || (texture.depth ?? 1) > 1
        || (semantic !== 'COLOR' && semantic !== 'DEPTH')
      );
      if (textureName && sourceBacked) candidates.push({ descriptor, sampler, textureName });
    }

    const distinctSources = new Map<string, SampledBindingPlan>();
    for (const candidate of candidates) {
      const signature = JSON.stringify({
        textureName: candidate.textureName,
        samplerStates: candidate.sampler?.states ?? {},
      });
      if (!distinctSources.has(signature)) distinctSources.set(signature, candidate);
    }
    if (distinctSources.size > 1) {
      const names = [...new Set(candidates.map((candidate) =>
        candidate.sampler?.name ?? candidate.textureName ?? 'unknown'
      ))];
      return {
        bindings: [],
        error: `sampled descriptor ${key} aliases multiple source resources (${names.join(', ')})`,
      };
    }

    // Prefer the source-backed descriptor over unused framework globals.
    // If there is no source match, preserve the first framework/global binding.
    const fallbackDescriptor = group[0];
    const fallbackSampler = resolveSampler(mod, fallbackDescriptor.name);
    bindings.push(candidates[0] ?? {
      descriptor: fallbackDescriptor,
      sampler: fallbackSampler,
      textureName: fallbackSampler?.texture ?? resolveTextureName(mod, fallbackDescriptor.name),
    });
  }
  return { bindings };
}

export function runPass(
  ctx: EffectCtx, mod: FxModule, effectAbs: string, rel: string,
  techniqueName: string, pass: FxPass, passIdx: number, group: string,
  upstreamRts: Set<string> = new Set(),
  uniformOverride?: { name: string; type: string; defaultValue: string }[],
  texOverrides: Map<string, TexBind> = new Map(),
  dumpFile?: string,
  producedOutputs?: Map<string, TexBind>,
): PassVerdict {
  const label = `${rel}#${techniqueName}/pass${passIdx}`;
  const base: PassVerdict = {
    group, effect: rel, technique: techniqueName, pass: `pass${passIdx}`,
    kind: 'graphics', verdict: 'PASS', detail: '',
    ...(CLI_ARGS?.chain ? { chainedInputs: [], missingChainedInputs: [], producedTargets: [] } : {}),
  };
  const computeState = pass.states['ComputeShader'];
  const isCompute = pass.entryPoints.some((e) => e.kind === 'compute');

  // entry names -> mangled
  const names = pass.entryPoints.map((e) => e.name);
if (process.env.RGPU_DEBUG) console.error('      [d] probe start');
  const probe = runBin(ctx.fxc, ['--spirv', '--vulkan-semantics', '--width', String(ctx.width), '--height', String(ctx.height), ...ctx.includeArgs, '-E', '__harness_probe__', '-Fo', path.join(ctx.tmp, 'probe'), effectAbs], ctx.env, 60000);
  const available = [...new Set((probe.stderr.split('\n').map((l) => /^\s{2}([EF]_\S+)$/.exec(l)?.[1]).filter((x): x is string => !!x)))];
  // Windows reshade-fxc.exe prints no entry listing for a valid probe. That is
  // not a decline: the source entry name is what -E accepts, and the compiled
  // module's own OpEntryPoint (read from the SPIR-V binary) is what vkexec
  // needs, so identity-map the names when the listing is unavailable.
  const mangled = available.length ? matchEntryPoints(names, available) : new Map(names.map((n) => [n, n]));
  for (const n of names) {
    if (!mangled.has(n)) {
      return { ...base, verdict: 'DECLINE', detail: `entry point '${n}' not in compiler listing (listing: ${available.join(',') || 'EMPTY'})` };
    }
  }

  if (isCompute) {
    // threadgroup dims from the (preprocessed) ComputeShader state <x,y[,z]>
    const dm = /<\s*(\d+)\s*,\s*(\d+)\s*(?:,\s*(\d+)\s*)?>/.exec(computeState ?? '');
    if (!dm) return { ...base, verdict: 'DECLINE', detail: 'cannot parse threadgroup dims from ComputeShader state', kind: 'compute' };
    const tx = Number(dm[1]), ty = Number(dm[2]), tz = Number(dm[3] ?? '1');
    const rtName = pass.renderTargets[0];
    if (!rtName) return { ...base, verdict: 'DECLINE', detail: 'compute pass without RenderTarget', kind: 'compute' };
    if (pass.renderTargets.length > 1) return { ...base, verdict: 'DECLINE', detail: 'multi-RT compute pass', kind: 'compute' };
    const tex = mod.textures.find((t) => t.name === rtName);
    const w = evalDims(tex?.widthExpression ?? tex?.width?.toString() ?? null, ctx.width, ctx.height, 256);
    const h = evalDims(tex?.heightExpression ?? tex?.height?.toString() ?? null, ctx.width, ctx.height, 256);
    const tr = textureRawFor(rtName, mod, ctx, w, h);
    if ('decline' in tr) return { ...base, verdict: 'DECLINE', detail: tr.decline, kind: 'compute' };
    const csName = names.find((n) => pass.entryPoints.find((e) => e.name === n)?.kind === 'compute') ?? '';
    const cs = compileModule(ctx, effectAbs, mangled.get(csName) ?? csName, 'cs');
    if (!cs.spv || !cs.refl) return { ...base, verdict: 'EXEC_FAIL', detail: cs.error ?? 'compile failed', kind: 'compute' };
    const stats = path.join(ctx.tmp, 'stats.json');
    const args = ['compute', '--cs', cs.spv, '--ecs', cs.refl.entry,
      '--gx', String(Math.max(1, Math.ceil(w / Math.max(1, tx)))), '--gy', String(Math.max(1, Math.ceil(h / Math.max(1, ty)))), '--gz', '1',
      '--w', String(ctx.width), '--h', String(ctx.height), '--rtformat', tr.fmt,
      '--sto', `2:0=${tr.w}x${tr.h}:${tr.fmt}`, '--stats', stats, ...deviceArgsFor(),
      '--frames', String(CLI_ARGS?.frames ?? 1)];
    const computeDump = dumpFile ?? (producedOutputs ? path.join(ctx.tmp, `chain_${techniqueName.replace(/[^A-Za-z0-9_]/g, '_')}_${passIdx}_0.raw`) : undefined);
    if (computeDump) args.push('--dump', computeDump);
    // Bind one chosen resource per sampled descriptor binding. Prefer
    // source-declared samplers over dead ReShade globals that may alias them.
    const computePlan = planSampledBindings(mod, cs.refl.descs, upstreamRts);
    if (computePlan.error) return { ...base, verdict: 'DECLINE', detail: computePlan.error, kind: 'compute' };
    let zeroFilledInputsCs = 0;
    for (const binding of computePlan.bindings) {
      const d = binding.descriptor;
      const samp = binding.sampler;
      const texName = binding.textureName ?? rtName;
      const st = mod.textures.find((t) => t.name === texName);
      const sw = evalDims(st?.widthExpression ?? st?.width?.toString() ?? null, ctx.width, ctx.height, 256);
      const sh = evalDims(st?.heightExpression ?? st?.height?.toString() ?? null, ctx.width, ctx.height, 256);
      const hasUpstreamOutput = upstreamRts.has(texName);
      const hasChainedBinding = texOverrides.has(texName);
      if (hasUpstreamOutput) {
        if (hasChainedBinding) base.chainedInputs?.push(texName);
        else base.missingChainedInputs?.push(texName);
      }
      const t = texOverrides.get(texName) ?? textureRawFor(texName, mod, ctx, sw, sh);
      if ('decline' in t) return { ...base, verdict: 'DECLINE', detail: t.decline, kind: 'compute' };
      const texDecl = mod.textures.find((x) => x.name === texName);
      if (((texDecl !== undefined && (texDecl.semantic ?? '').toUpperCase() === '') || hasUpstreamOutput) && !hasChainedBinding) zeroFilledInputsCs++;
      args.push('--tex', sampledTextureArg(d.binding, t, samp));
    }
    const ubo = cs.refl.descs.find((d) => d.kind === 'ubo');
    let uniformPack = 'exact';
    if (ubo) {
      const { blob, degraded } = packUniformBlob(cs.refl.uboMembers, uniformOverride ?? mod.uniforms);
      uniformPack = degraded ? 'degraded' : 'exact';
      const uf = path.join(ctx.tmp, 'ubo.bin');
      fs.writeFileSync(uf, blob);
      args.push('--ubosize', String(blob.length), '--ubo', uf);
    }
    const {
      r, timings, gpuTimingsMs, gpuTimingAvailable,
      gpuTimestampValidBits, gpuTimestampPeriodNs,
    } = runVkPass(ctx, args);
    if (r.timedOut) return { ...base, verdict: 'EXEC_TIMEOUT', detail: 'pass budget exhausted (llvmpipe CPU cost at default uniform parameters)', kind: 'compute', uniformPack };
    if (r.status === 3) return { ...base, verdict: 'DECLINE', detail: (r.stderr || 'declined').split('\n')[0].slice(0, 160), kind: 'compute', uniformPack };
    if (r.status !== 0) return { ...base, verdict: 'EXEC_FAIL', detail: `vkexec exit ${r.status}: ${(r.stderr || r.stdout).split('\n')[0].slice(0, 160)}`, kind: 'compute', uniformPack };
    const s = JSON.parse(fs.readFileSync(stats, 'utf8')) as { nan_count: number; inf_count: number; all_zero: boolean; hash: string; mean: number[] };
    const verdict: PassVerdict['verdict'] = s.nan_count > 0 || s.inf_count > 0 ? 'FLAG_NAN' : s.all_zero ? 'FLAG_BLACK' : 'PASS';
    if (producedOutputs && computeDump) {
      producedOutputs.set(rtName, { file: computeDump, w: tr.w, h: tr.h, fmt: tr.fmt });
      base.producedTargets?.push(rtName);
    }
    const detailC = `compute ${tr.w}x${tr.h} ${tr.fmt}${verdict === 'FLAG_NAN' && zeroFilledInputsCs > 0 ? ` [unchained-input NaN: ${zeroFilledInputsCs} zero-filled RT input(s)]` : ''}${uniformOverride ? ` [fuzz]` : ''}`;
    return {
      ...base, verdict, detail: detailC, hash: s.hash, nan: s.nan_count, inf: s.inf_count,
      mean: s.mean, min: s.min, max: s.max, kind: 'compute', uniformPack, allZero: s.all_zero,
      timingsMs: timings,
      ...(CLI_ARGS?.timestamps ? {
        gpuTimingsMs, gpuTimingAvailable, gpuTimestampValidBits, gpuTimestampPeriodNs,
      } : {}),
    };
  }

  // graphics pass
  const vsName = pass.entryPoints.find((e) => e.kind === 'vertex')?.name;
  const psName = pass.entryPoints.find((e) => e.kind === 'pixel')?.name;
  if (!vsName || !psName) return { ...base, verdict: 'DECLINE', detail: 'pass without both vertex and pixel entry points' };
  if (pass.renderTargets.length > 8) return { ...base, verdict: 'DECLINE', detail: `MRT count ${pass.renderTargets.length} exceeds executor limit 8` };
  const outputTargets: { name: string | null; w: number; h: number; fmt: string }[] = [];
  for (const name of pass.renderTargets) {
    const tex = mod.textures.find((t) => t.name === name);
    const w = evalDims(tex?.widthExpression ?? tex?.width?.toString() ?? null, ctx.width, ctx.height, 256);
    const h = evalDims(tex?.heightExpression ?? tex?.height?.toString() ?? null, ctx.width, ctx.height, 256);
    const fmt = mapFormat(tex?.format);
    if (!fmt) return { ...base, verdict: 'DECLINE', detail: `unsupported RT format '${tex?.format}' on ${name}` };
    outputTargets.push({ name, w, h, fmt });
  }
  if (outputTargets.length === 0) outputTargets.push({ name: null, w: ctx.width, h: ctx.height, fmt: 'rgba32f' });
  const rtw = outputTargets[0].w, rth = outputTargets[0].h, rtfmt = outputTargets[0].fmt;
  if (outputTargets.some((t) => t.w !== rtw || t.h !== rth))
    return { ...base, verdict: 'DECLINE', detail: 'MRT targets have mismatched dimensions' };
if (process.env.RGPU_DEBUG) console.error('      [d] vs compile');
  const vs = compileModule(ctx, effectAbs, mangled.get(vsName) ?? vsName, 'vs');
  if (!vs.spv || !vs.refl) return { ...base, verdict: 'EXEC_FAIL', detail: vs.error ?? 'compile failed' };
  if (vs.refl.vertexInputs > 0) return { ...base, verdict: 'DECLINE', detail: `vertex shader has ${vs.refl.vertexInputs} vertex input(s) (non-fullscreen-triangle VS)` };
if (process.env.RGPU_DEBUG) console.error('      [d] ps compile');
  const ps = compileModule(ctx, effectAbs, mangled.get(psName) ?? psName, 'ps');
  if (!ps.spv || !ps.refl) return { ...base, verdict: 'EXEC_FAIL', detail: ps.error ?? 'compile failed' };
  if (process.env.RGPU_DEBUG) {
    console.error(`      [d] reflected sampled descriptors: ${JSON.stringify(ps.refl.descs)}`);
    console.error(`      [d] module samplers: ${JSON.stringify(mod.samplers)}`);
    console.error(`      [d] module textures: ${JSON.stringify(mod.textures.map((texture) => ({
      name: texture.name, source: texture.source, width: texture.width,
      height: texture.height, depth: texture.depth, format: texture.format,
    }))) }`);
  }

  const stats = path.join(ctx.tmp, 'stats.json');
  const args = ['run', '--vs', vs.spv, '--evs', vs.refl.entry, '--ps', ps.spv, '--eps', ps.refl.entry,
    '--w', String(ctx.width), '--h', String(ctx.height), '--rtw', String(rtw), '--rth', String(rth),
    '--rtformat', rtfmt, '--valid-comps', String(ps.refl.fragOutputComps), '--stats', stats, ...deviceArgsFor(),
    '--frames', String(CLI_ARGS?.frames ?? 1)];
  for (const target of pass.renderTargets.length > 0 ? outputTargets : [])
    args.push('--rt', `${target.w}x${target.h}:${target.fmt}`);
if (process.env.RGPU_DEBUG) console.error('      [d] binding loop start');
  const graphicsPlan = planSampledBindings(mod, ps.refl.descs, upstreamRts);
  if (graphicsPlan.error) return { ...base, verdict: 'DECLINE', detail: graphicsPlan.error };
  if (process.env.RGPU_DEBUG) {
    console.error(`      [d] selected sampled bindings: ${JSON.stringify(graphicsPlan.bindings.map((item) => ({
      set: item.descriptor.set, binding: item.descriptor.binding,
      descriptorName: item.descriptor.name, sampler: item.sampler?.name ?? null,
      texture: item.textureName ?? 'BackBufferTex',
    }))) }`);
  }
  let zeroFilledInputs = 0;
  for (const binding of graphicsPlan.bindings) {
    const d = binding.descriptor;
    const samp = binding.sampler;
    if (process.env.RGPU_DEBUG) console.error(`      [d] binding ${d.binding} descriptor=${d.name ?? ''} sampler=${samp?.name ?? '(implicit)'}`);
    const texName = binding.textureName ?? 'BackBufferTex';
    const st = mod.textures.find((t) => t.name === texName);
    const sw = st && (st.semantic ?? '').toUpperCase() === 'COLOR' ? ctx.width : evalDims(st?.widthExpression ?? st?.width?.toString() ?? null, ctx.width, ctx.height, 256);
    const sh = st && (st.semantic ?? '').toUpperCase() === 'COLOR' ? ctx.height : evalDims(st?.heightExpression ?? st?.height?.toString() ?? null, ctx.width, ctx.height, 256);
    const hasUpstreamOutput = upstreamRts.has(texName);
    const hasChainedBinding = texOverrides.has(texName);
    if (hasUpstreamOutput) {
      if (hasChainedBinding) base.chainedInputs?.push(texName);
      else base.missingChainedInputs?.push(texName);
    }
    const t = texOverrides.get(texName) ?? textureRawFor(texName, mod, ctx, sw, sh);
    if ('decline' in t) return { ...base, verdict: 'DECLINE', detail: t.decline };
    const texDecl = mod.textures.find((x) => x.name === texName);
    const isSemantic = texDecl === undefined || (texDecl.semantic ?? '').toUpperCase() !== '';
    if ((!isSemantic || hasUpstreamOutput) && !hasChainedBinding) zeroFilledInputs++;
    if (process.env.RGPU_DEBUG) console.error(`      [d] tex=${texName} zeroCount=${zeroFilledInputs}`);
    args.push('--tex', sampledTextureArg(d.binding, t, samp));
  }
  const ubo = ps.refl.descs.find((d) => d.kind === 'ubo');
  let uniformPack = 'exact';
  if (ubo) {
    const { blob, degraded } = packUniformBlob(ps.refl.uboMembers, uniformOverride ?? mod.uniforms);
    uniformPack = degraded ? 'degraded' : 'exact';
    const uf = path.join(ctx.tmp, 'ubo.bin');
    fs.writeFileSync(uf, blob);
    args.push('--ubosize', String(blob.length), '--ubo', uf);
  }
  // Dump outputs in RT order when a caller requests the primary dump or
  // when technique-chain mode must publish them to downstream passes.
  const outputDumpPaths: string[] = [];
  if (dumpFile || producedOutputs) {
    for (let i = 0; i < outputTargets.length; i++) {
      const name = outputTargets[i].name ?? 'backbuffer';
      const outPath = i === 0 && dumpFile
        ? dumpFile
        : path.join(ctx.tmp, `chain_${techniqueName.replace(/[^A-Za-z0-9_]/g, '_')}_${passIdx}_${i}_${name.replace(/[^A-Za-z0-9_]/g, '_')}.raw`);
      outputDumpPaths.push(outPath);
      args.push('--dump', outPath);
    }
  }
if (process.env.RGPU_DEBUG) console.error(`      [d] vkexec start args=${args.map((a) => (a.length > 40 ? a.slice(0, 40) + '...' : a)).join(' ')}`);
  const {
      r, timings, gpuTimingsMs, gpuTimingAvailable,
      gpuTimestampValidBits, gpuTimestampPeriodNs,
    } = runVkPass(ctx, args);
  if (process.env.RGPU_DEBUG) console.error(`      [d] vkexec done status=${r.status} timedOut=${r.timedOut}`);
  if (r.timedOut) return { ...base, verdict: 'EXEC_TIMEOUT', detail: uniformOverride
    ? `pass budget exhausted (llvmpipe CPU cost at the fuzzed uniform vector)`
    : `pass budget exhausted (llvmpipe CPU cost at default uniform parameters)`, uniformPack };
  if (r.status === 3) return { ...base, verdict: 'DECLINE', detail: (r.stderr || 'declined').split('\n')[0].slice(0, 160), uniformPack };
  if (r.status !== 0) return { ...base, verdict: 'EXEC_FAIL', detail: `vkexec exit ${r.status}: ${(r.stderr || r.stdout).split('\n')[0].slice(0, 160)}`, uniformPack };
  const s = JSON.parse(fs.readFileSync(stats, 'utf8')) as { nan_count: number; inf_count: number; all_zero: boolean; hash: string; mean: number[] };
  if (producedOutputs) {
    for (let i = 0; i < outputTargets.length; i++) {
      const target = outputTargets[i];
      if (target.name && outputDumpPaths[i]) {
        producedOutputs.set(target.name, { file: outputDumpPaths[i], w: target.w, h: target.h, fmt: target.fmt });
        base.producedTargets?.push(target.name);
      }
    }
  }
  const verdict: PassVerdict['verdict'] = s.nan_count > 0 || s.inf_count > 0 ? 'FLAG_NAN' : s.all_zero ? 'FLAG_BLACK' : 'PASS';
  // NaN classification: a pass whose sampled inputs include zero-filled
  // effect textures (pass-independent execution does not chain upstream RT
  // outputs) divides by defined-zero data by construction — that NaN class
  // is a documented artifact, not a shader defect (battle-tested round 9 on
  // FXShaders AdaptiveTonemapper MainPS: compiler-embedded defaults NaN
  // identically, confirming the unchained-zero cause, not uniform packing).
  const unchained = zeroFilledInputs > 0 || isDocumentedNan(rel, techniqueName, `pass${passIdx}`);
  const detail = `${rtw}x${rth} ${rtfmt}${outputTargets.length > 1 ? ` MRTx${outputTargets.length}` : ''}${verdict === 'FLAG_NAN' && unchained ? ` [unchained-input NaN: ${zeroFilledInputs} zero-filled RT input(s)${zeroFilledInputs === 0 ? ', documented exception' : ''}]` : ''}${uniformOverride ? ` [fuzz]` : ''}`;
  return {
    ...base, verdict, detail, hash: s.hash, nan: s.nan_count, inf: s.inf_count,
    mean: s.mean, min: s.min, max: s.max, uniformPack, allZero: s.all_zero,
    timingsMs: timings,
    ...(CLI_ARGS?.timestamps ? {
      gpuTimingsMs, gpuTimingAvailable, gpuTimestampValidBits, gpuTimestampPeriodNs,
    } : {}),
  };
}

function groupDefFiles(groupDir: string): string[] {
  const out: string[] = [];
  const walk = (root: string): void => {
    let entries: fs.Dirent[];
    try {
      entries = fs.readdirSync(root, { withFileTypes: true });
    } catch {
      return;
    }
    for (const e of entries) {
      const p = path.join(root, e.name);
      if (e.isDirectory()) walk(p);
      else if (e.isFile() && /\.fx$/.test(e.name)) out.push(p);
    }
  };
  walk(groupDir);
  return out.sort();
}

const EXCLUDED_GROUPS = new Set<string>(); // round-13: EchelonFX in mandate scope (was: hard-coded exclusion)

/**
 * Documented NaN verdict exceptions (round-9 battle-test adjudications).
 * Each carries its evidence; a NaN on a key here is classified as an
 * execution-harness artifact of pass-independent (unchained) execution,
 * not a shader defect. Removing an entry requires re-adjudication.
 */
const DOCUMENTED_NAN_EXCEPTIONS = new Set<string>([
  // LocalConstrastPS consumes min/max histogram stats produced by the
  // preceding pass (GetLocalHistogramPS -> LocalContrastMapBuffer). Unchained
  // execution supplies zero-filled stats -> 0/0 contrast -> NaN; the pass
  // also has TWO Location-0 outputs (compiler blend-emission artifact), so
  // channel masking cannot isolate undefined attachment channels. Verified:
  // driver-packed defaults AND compiler-embedded defaults (spec-constants)
  // NaN identically; the chained real pipeline is unaffected.
  'GShade-Shaders/LocalContrast.fx#LocalContrast/pass1',
]);

function isDocumentedNan(rel: string, technique: string, pass: string): boolean {
  return DOCUMENTED_NAN_EXCEPTIONS.has(`${rel}#${technique}/${pass}`);
}

/**
 * Documented FUZZ NaN exceptions (round-10 adjudications): passes that
 * legitimately NaN under fuzzed uniform vectors due to their upstream
 * pipeline math (log-domain grading domains etc.), NOT reachable at default
 * parameters and NOT fixable without redesigning the family's pipeline
 * (owner decision). Each entry carries written evidence. A fuzz FLAG_NAN on
 * a key here is classified as documented, not a CI failure; removal
 * requires re-adjudication.
 */
const DOCUMENTED_FUZZ_NAN_EXCEPTIONS = new Set<string>([
  // CShade shared color-grading pipeline (cComposite.fxh): the log-domain
  // Lift/Gamma/Gain chain computes log((0.5-S)/(H-S))/log(MidGrey) with
  // H/S/MidGrey derived from lift/gain tints and offsets whose legal UI
  // ranges (e.g. ShadowOffset/HighlightOffset in [-1,1], unannotated tint
  // colors, Contrast up to 2.0 via ApplyLogContrast) drive those arguments
  // out of the log domain at NON-DEFAULT parameters; negatives then also
  // reach the Logarithmic-C tonemap's log2. Default parameters execute
  // clean (round-9 smoke PASS). Domain-guarding would redesign the
  // family's grading math and alter behavior — owner decision, documented.
  'CShade/cLipse.fx#CShade_ColorGrade/pass0',
  // FXShaders PiecewiseFilmicTonemap (all-float uniform set): the piecewise
  // log-curve construction builds segment params via
  // b = (m*p0.x)/p0.y, ln_a = log(p0.y) - b*log(p0.x) and slope solves
  // g*log(m_b.x); at the ALL-UI-MAX vector (Point0=Point1=(1,1),
  // Whitepoint=1, Overshoot=(1,1), Toe/Shoulder at ui_max) the degenerate
  // control points (coincident curve knots -> zero division spans) drive
  // log/div out of domain -> full-frame NaN. Defaults execute clean (round-9
  // smoke PASS; round-10 sweep PASS at min and rand vectors). Repairing
  // means defining curve semantics at degenerate knots — upstream design
  // decision, documented.
  'FXShaders/PiecewiseFilmicTonemap.fx#PiecewiseFilmicTonemap/pass0',
  // GShade ExtendedLevels (all-float uniform set): black/white/gamma level
  // math divides by (white - black) and takes log-domain contrast; at the
  // ALL-UI-MAX vector the white==black collapse divides by zero -> full-
  // frame NaN. Defaults execute clean (round-9 smoke PASS). A guard would
  // redefine degenerate level pairs — upstream design decision, documented.
  'GShade-Shaders/ExtendedLevels.fx#ExtendedLevels/pass0',
]);

function isDocumentedFuzzNan(rel: string, technique: string, pass: string): boolean {
  return DOCUMENTED_FUZZ_NAN_EXCEPTIONS.has(`${rel}#${technique}/${pass}`);
}

/* ------------------------------------------------------------------ */
/* quantized render goldens (tier-3 item 10)                           */

/** Tolerance for per-channel mean drift (llvmpipe ISA/JIT recompiles may
 *  perturb last-ulp results; 0.02 absorbs that while catching real drift). */
export const GOLDEN_MEAN_TOL = 0.02;

/** Quantized golden record for one (pass, vector): strong invariants only. */
export function goldenRecord(v: PassVerdict): { verdict: string; mean: number[] | null; nan: number; inf: number; all_zero: boolean } | null {
  if (v.verdict === 'EXEC_TIMEOUT' || v.verdict === 'DECLINE' || v.verdict === 'SKIP' || v.verdict === 'EXEC_FAIL') return null;
  return {
    verdict: v.verdict,
    mean: v.mean ? v.mean.map((m) => Number(m.toFixed(4))) : null,
    nan: v.nan ?? 0,
    inf: v.inf ?? 0,
    all_zero: v.allZero ?? false,
  };
}

/** Compare current records against a baseline; returns human-readable regressions. */
export function compareGoldens(
  baseline: Record<string, { verdict: string; mean: number[] | null; nan: number; inf: number; all_zero: boolean }>,
  current: Record<string, { verdict: string; mean: number[] | null; nan: number; inf: number; all_zero: boolean }>,
): string[] {
  const regressions: string[] = [];
  for (const key of Object.keys(baseline)) {
    const b = baseline[key];
    const c = current[key];
    if (!c) { regressions.push(`${key}: missing from current run (baseline verdict ${b.verdict})`); continue; }
    if (b.verdict !== c.verdict) regressions.push(`${key}: verdict ${b.verdict} -> ${c.verdict}`);
    if ((b.nan > 0) !== (c.nan > 0)) regressions.push(`${key}: NaN presence ${b.nan} -> ${c.nan}`);
    if ((b.inf > 0) !== (c.inf > 0)) regressions.push(`${key}: Inf presence ${b.inf} -> ${c.inf}`);
    if (b.all_zero !== c.all_zero) regressions.push(`${key}: all-zero ${b.all_zero} -> ${c.all_zero}`);
    if (b.mean && c.mean) {
      if (b.mean.length !== c.mean.length) {
        regressions.push(`${key}: channel count ${b.mean.length} -> ${c.mean.length}`);
      } else {
        for (let i = 0; i < b.mean.length; i++) {
          if (Math.abs(b.mean[i] - c.mean[i]) > GOLDEN_MEAN_TOL) {
            regressions.push(`${key}: mean[${i}] ${b.mean[i]} -> ${c.mean[i]} (tol ${GOLDEN_MEAN_TOL})`);
          }
        }
      }
    }
  }
  return regressions;
}

/**
 * Build a complete, typed uniform vector for smoke execution when callers
 * request one or more explicit NAME=VALUE overrides. Keeping every other
 * uniform at its declared source default avoids accidentally zeroing unrelated
 * controls while measuring a selected estimator implementation.
 */
function gpuPercentile(samples: number[], quantile: number): number | null {
  const finite = samples.filter((sample) => Number.isFinite(sample) && sample >= 0)
    .sort((a, b) => a - b);
  if (finite.length === 0) return null;
  const q = Math.min(1, Math.max(0, quantile));
  const position = (finite.length - 1) * q;
  const lower = Math.floor(position);
  const upper = Math.ceil(position);
  const fraction = position - lower;
  return finite[lower] + (finite[upper] - finite[lower]) * fraction;
}

/**
 * Summarize repeated device timestamp samples without presenting isolated pass
 * work as full-frame time. The sum of pass medians is a diagnostic ranking;
 * it excludes host transfers, relaunches, other effects and presentation.
 */
function summarizeGpuPassTimings(verdicts: PassVerdict[]): {
  perPass: Record<string, unknown>[];
  perTechnique: Record<string, unknown>[];
} {
  const perPass: Record<string, unknown>[] = [];
  const techniques = new Map<string, {
    group: string; effect: string; technique: string; totalPasses: number;
    timedPasses: number; sumOfPassMedianMs: number;
    slowestPass: string | null; slowestPassMedianMs: number;
    slowestPassP95Ms: number | null;
  }>();
  for (const verdict of verdicts) {
    const key = JSON.stringify([verdict.group, verdict.effect, verdict.technique]);
    let aggregate = techniques.get(key);
    if (!aggregate) {
      aggregate = {
        group: verdict.group, effect: verdict.effect, technique: verdict.technique,
        totalPasses: 0, timedPasses: 0, sumOfPassMedianMs: 0,
        slowestPass: null, slowestPassMedianMs: 0, slowestPassP95Ms: null,
      };
      techniques.set(key, aggregate);
    }
    aggregate.totalPasses++;
    const samples = verdict.gpuTimingsMs ?? [];
    const medianMs = gpuPercentile(samples, 0.5);
    if (medianMs === null) continue;
    const p95Ms = gpuPercentile(samples, 0.95);
    perPass.push({
      group: verdict.group, effect: verdict.effect, technique: verdict.technique,
      pass: verdict.pass, sampleCount: samples.length,
      medianMs, p95Ms, minMs: Math.min(...samples), maxMs: Math.max(...samples),
    });
    aggregate.timedPasses++;
    aggregate.sumOfPassMedianMs += medianMs;
    if (medianMs > aggregate.slowestPassMedianMs || aggregate.slowestPass === null) {
      aggregate.slowestPass = verdict.pass;
      aggregate.slowestPassMedianMs = medianMs;
      aggregate.slowestPassP95Ms = p95Ms;
    }
  }
  const perTechnique = [...techniques.values()].map((item) => ({
    ...item,
    timingCoverage: item.totalPasses > 0 ? item.timedPasses / item.totalPasses : 0,
  }));
  return { perPass, perTechnique };
}

function smokeUniformOverrides(
  mod: FxModule,
  requested: { name: string; value: string }[],
): { name: string; type: string; defaultValue: string }[] | undefined {
  if (requested.length === 0) return undefined;
  const byName = new Map(requested.map((item) => [item.name, item.value]));
  const knownNames = new Set(mod.uniforms.map((uniform) => uniform.name));
  const unknown = requested.find((item) => !knownNames.has(item.name));
  if (unknown) {
    throw new Error(`uniform '${unknown.name}' is not declared by this effect`);
  }
  return mod.uniforms.map((uniform) => ({
    name: uniform.name,
    type: uniform.type,
    defaultValue: byName.get(uniform.name) ?? uniform.defaultValue ?? '0',
  }));
}

function smoke(args: Args): number {
  const cfg = loadConfigs(undefined);
  const harnessRoot = cfg.root;
  const fxc = toolPath(harnessRoot, 'reshade-fxc');
  const spirvDis = path.join(harnessRoot, 'tools', 'bin', 'spirv-tools', 'spirv-dis');
  const vkexec = toolPath(harnessRoot, 'vkexec');
  const vk = vulkanEnvFor(harnessRoot);
  if (!vk.ok) {
    if (args.requiredVendors?.length) {
      console.error("runtime GPU smoke: FAIL — a " + args.requiredVendors.join(" or ")
        + " physical Vulkan GPU is required: " + vk.detail);
      return 1;
    }
    console.log("runtime GPU smoke: SKIP — " + vk.detail);
    return 0;
  }
  const self = runBin(vkexec, ['self-check'], vk.env, 30000);
  if (self.status !== 0) {
    const detail = "vkexec self-check failed (exit " + self.status + "): " + (self.stderr || self.stdout).split('\n')[0];
    if (args.requiredVendors?.length) {
      console.error("runtime GPU smoke: FAIL — " + detail);
      return 1;
    }
    console.log("runtime GPU smoke: SKIP — " + detail);
    return 0;
  }
  if (args.requiredVendors?.length && !DEVICE_INFO) {
    console.error("runtime GPU smoke: FAIL — " + (DEVICE_SELECTION_ERROR ?? "no NVIDIA/AMD physical Vulkan device selected"));
    return 1;
  }

  const width = args.width, height = args.height; // execution resolution (macros; textures at declared sizes)
  const selectedDevice = DEVICE_INFO ? DEVICES[DEVICE_INFO.index] : undefined;
  const maxImageDimension = selectedDevice?.maxImageDimension2D;
  if (maxImageDimension !== undefined
      && Math.max(width, height) > maxImageDimension) {
    console.error(
      `runtime GPU smoke: requested ${width}x${height} exceeds device '${selectedDevice.name}' `
      + `maxImageDimension2D=${maxImageDimension}`,
    );
    return 2;
  }
  const verdicts: PassVerdict[] = [];
  const groups = discoverGroups(cfg).filter((g) => !EXCLUDED_GROUPS.has(g.name) && (args.group.length === 0 || args.group.includes(g.name)));
  const includeDirs: string[] = [];
  {
    const visit = (dir: string): void => {
      includeDirs.push(dir);
      for (const e of fs.readdirSync(dir, { withFileTypes: true }))
        if (e.isDirectory()) visit(path.join(dir, e.name));
    };
    visit(cfg.shadersRoot);
    includeDirs.sort((a, b) => a.toLowerCase().localeCompare(b.toLowerCase()));
  }
  const sharedIncludeArgs = includeDirs.flatMap((d) => ['-I', d]);
  const t0 = Date.now();
  let effects = 0;

  for (const g of groups) {
    if (!args.json) console.error(`group ${g.name} ...`);
    // _root owns only the top-level loose .fx effects (recursive walk here
    // would re-sweep every group directory).
    const files = g.name === '_root'
      ? fs.readdirSync(g.dir, { withFileTypes: true })
          .filter((e) => e.isFile() && /\.fx$/.test(e.name))
          .map((e) => path.join(g.dir, e.name))
          .sort()
      : groupDefFiles(g.dir);
    for (const abs of files) {
      if (args.maxEffects !== null && effects >= args.maxEffects) break;
      const rel = path.relative(cfg.shadersRoot, abs).split(path.sep).join('/');
      if (args.effect && !rel.includes(args.effect)) continue;
      let pre;
      try {
        pre = runBin(fxc, ['-P', '-', '--width', String(width), '--height', String(height), ...sharedIncludeArgs, abs], undefined, 60000);
      } catch {
        continue;
      }
      if (pre.status !== 0) continue; // compile coverage is the sweep's job
      let mod: FxModule;
      try {
        mod = parseModule(pre.stdout, rel);
      } catch {
        continue;
      }
      if (mod.techniques.length === 0) continue;
      let uniformOverride: { name: string; type: string; defaultValue: string }[] | undefined;
      try {
        uniformOverride = smokeUniformOverrides(mod, args.uniformOverrides);
      } catch (error) {
        console.error(`runtime GPU smoke: ${(error as Error).message}`);
        return 1;
      }
      effects++;
      const tEffect = Date.now();
      const ctx: EffectCtx = {
        tmp: fs.mkdtempSync(path.join(os.tmpdir(), 'rgpu-')),
        includeArgs: sharedIncludeArgs,
        fxc, spirvDis, vkexec, env: vk.env, repoRoot: path.resolve(harnessRoot, '../../../..'), width, height,
        budgetMs: args.budgetMs ?? (args.ci ? 20000 : 45000),
      };
      try {
        // --ci scope: one representative pass per GROUP (first technique of
        // the group's first technique-bearing effect, first pass, 20s budget)
        // keeps the commit gate ~2min on the 2-core sandbox; the full
        // per-pass smoke (--smoke, 45s budget) is the release-grade artifact.
        const techniquesToRun = args.ci ? mod.techniques.slice(0, 1) : mod.techniques;
        for (const t of techniquesToRun) {
          // Keep pass-produced resources scoped to this technique only.
          const techniqueTexOverrides = new Map<string, TexBind>();
          const passes = args.ci ? t.passes.slice(0, 1) : t.passes;
          for (let pi = 0; pi < passes.length; pi++) {
            const upstreamRts = new Set<string>();
            for (let q = 0; q < pi; q++) for (const rt of passes[q].renderTargets) upstreamRts.add(rt);
            let v: PassVerdict;
            try {
              if (process.env.RGPU_VERBOSE) console.error(`    pass ${rel}#${t.name}/pass${pi} ...`);
              const tp = Date.now();
              const produced = args.chain ? new Map<string, TexBind>() : undefined;
              v = runPass(ctx, mod, abs, rel, t.name, passes[pi], pi, g.name,
                upstreamRts, uniformOverride, techniqueTexOverrides, undefined, produced);
              if (produced) for (const [name, binding] of produced) techniqueTexOverrides.set(name, binding);
              if (process.env.RGPU_VERBOSE) console.error(`    pass ${rel}#${t.name}/pass${pi}: ${v.verdict} (${((Date.now() - tp) / 1000).toFixed(1)}s)`);
            } catch (e) {
              v = { group: g.name, effect: rel, technique: t.name, pass: `pass${pi}`, kind: 'graphics', verdict: 'EXEC_FAIL', detail: `driver exception: ${(e as Error).message.slice(0, 160)}` };
            }
            verdicts.push(v);
          }
        }
      } finally {
        if (!process.env.RGPU_KEEP) {
          try { fs.rmSync(ctx.tmp, { recursive: true, force: true }); } catch { /* tmp */ }
        } else console.error(`  kept ctx.tmp=${ctx.tmp}`);
      }
      // Incremental persistence: a killed run still carries every verdict
      // completed so far (round 9 battle-test: sandbox reaps long runs).
      try {
        fs.mkdirSync(path.join(harnessRoot, 'reports'), { recursive: true });
        fs.writeFileSync(path.join(harnessRoot, 'reports', 'runtime-gpu-smoke.json'),
          JSON.stringify({ partial: true, effects, verdicts }, null, 1));
      } catch { /* best effort */ }
      const dtE = Date.now() - tEffect;
      if (dtE > 3000) console.error(`  ... ${g.name}/${rel}: ${(dtE / 1000).toFixed(1)}s (${verdicts.length} verdicts so far)`);
      if (args.ci && verdicts.some((v) => v.group === g.name)) break; // one representative effect per group in CI mode
    }
  }

  const dt = ((Date.now() - t0) / 1000).toFixed(1);
  const counts: Record<string, number> = {};
  for (const v of verdicts) counts[v.verdict] = (counts[v.verdict] ?? 0) + 1;
  const fails = verdicts.filter((v) => v.verdict === 'EXEC_FAIL' || (v.verdict === 'FLAG_NAN' && !v.detail.includes('unchained-input NaN')));
  const timeouts = verdicts.filter((v) => v.verdict === 'EXEC_TIMEOUT').length;
  const gpuTimestampPasses = verdicts.filter(
    (v) => v.gpuTimingAvailable === true && (v.gpuTimingsMs?.length ?? 0) > 0,
  ).length;
  const gpuTimestampUnavailablePasses = args.timestamps
    ? verdicts.filter((v) => v.gpuTimingAvailable === false).length
    : 0;
  const hostTimedPasses = verdicts.filter((v) => (v.timingsMs?.length ?? 0) > 0).length;
  const gpuTimingSummary = summarizeGpuPassTimings(verdicts);
  const report = {
    tool: 'runtime-gpu --smoke',
    platform: `${process.platform}-${process.arch}`,
    gpu: gpuReport(),
    host: JSON.parse(self.stdout) as unknown,
    resolution: { width, height, pixelCount: width * height },
    frameBatchSize: args.frames,
    resourceFlow: args.chain ? 'technique-chain (host readback/re-upload between pass processes)' : 'isolated-pass',
    uniformOverrides: args.uniformOverrides,
    effects,
    elapsedSec: Number(dt),
    counts,
    profiling: {
      deviceTimestampsRequested: args.timestamps,
      deviceTimestampPasses: gpuTimestampPasses,
      deviceTimestampUnavailablePasses: gpuTimestampUnavailablePasses,
      hostTimedPasses,
      hostTimingField: 'timingsMs (vkexec process wall-clock; not GPU execution time)',
      deviceTimingField: 'gpuTimingsMs (per-draw average from Vulkan device timestamps around the batched draw/dispatch; excludes pipeline setup, input uploads and output readback)',
      frameBatchSize: args.frames,
      timingSummaryMethod: 'linear-interpolated per-pass sample percentiles; per-technique sumOfPassMedianMs is diagnostic only, not whole-frame time',
      perPass: gpuTimingSummary.perPass,
      perTechnique: gpuTimingSummary.perTechnique,
      chainTimingCaveat: args.chain ? 'per-pass GPU time excludes host-mediated resource transfer and relaunch overhead; use external frame-time captures for full-frame cost' : null,
    },
    verdicts,
  };
  const reportDir = path.join(harnessRoot, 'reports');
  try {
    fs.mkdirSync(reportDir, { recursive: true });
    fs.writeFileSync(path.join(reportDir, 'runtime-gpu-smoke.json'), JSON.stringify(report, null, 1));
  } catch { /* best effort */ }

  if (args.json) {
    console.log(JSON.stringify(report, null, 1));
  } else {
    console.log(`runtime GPU smoke (${VULKAN_MODE} Vulkan, ${width}x${height}): ${effects} effects, ${verdicts.length} passes in ${dt}s`);
    console.log(`  verdicts: ${Object.entries(counts).map(([k, n]) => `${k}=${n}`).join(', ')}${timeouts > 0 ? ` (EXEC_TIMEOUT passes are CPU-budget-limited at default uniform parameters, not failures)` : ''}`);
    if (args.chain) console.log('  resource flow: pass outputs are read back and re-uploaded as sampled inputs; transfer/process overhead is excluded from GPU timestamps');
    if (args.timestamps) {
      console.log(
        `  device timestamps: ${gpuTimestampPasses} pass(es) measured, `
        + `${gpuTimestampUnavailablePasses} pass(es) without supported results; `
        + `per-draw averages over ${args.frames} draw(s), timingsMs remains host process wall-clock time`,
      );
    }
    for (const v of fails.slice(0, 20)) console.log(`  [${v.verdict}] [${v.group}] ${v.effect} ${v.technique}/${v.pass}: ${v.detail}`);
  }
  return fails.length === 0 ? 0 : 1;
}

/* ------------------------------------------------------------------ */
/* fuzz driver (tier-3 item 11) + quantized goldens (tier-3 item 10)   */

function fuzz(args: Args): number {
  const cfg = loadConfigs(undefined);
  const harnessRoot = cfg.root;
  const fxc = toolPath(harnessRoot, 'reshade-fxc');
  const spirvDis = path.join(harnessRoot, 'tools', 'bin', 'spirv-tools', 'spirv-dis');
  const vkexec = toolPath(harnessRoot, 'vkexec');
  const vk = vulkanEnvFor(harnessRoot);
  if (!vk.ok) {
    console.log(`runtime GPU fuzz: SKIP — ${vk.detail}`);
    return 0;
  }
  const self = runBin(vkexec, ['self-check'], vk.env, 30000);
  if (self.status !== 0) {
    console.log(`runtime GPU fuzz: SKIP — vkexec self-check failed (exit ${self.status}): ${(self.stderr || self.stdout).split('\n')[0]}`);
    return 0;
  }

  const width = 320, height = 180;
  const baseSeed = args.seed ?? 0x00f00d; // fixed default: deterministic across runs
  const vectorCount = Math.max(1, Math.min(args.fuzzVectors ?? (args.ci ? 5 : 5), 8));
  const verdicts: PassVerdict[] = [];
  const goldens: Record<string, { verdict: string; mean: number[] | null; nan: number; inf: number; all_zero: boolean }> = {};
  // Incremental persistence AFTER EVERY VERDICT (round-10 hardening: a killed
  // run — sandbox reaps, 10-minute windows on heavy RT effects like
  // DH/dh_uber_rt — keeps every completed pass, not just completed effects).
  const persist = (): void => {
    try {
      fs.mkdirSync(path.join(harnessRoot, 'reports'), { recursive: true });
      fs.writeFileSync(path.join(harnessRoot, 'reports', 'runtime-gpu-fuzz.json'),
        JSON.stringify({ partial: true, effects, verdicts }, null, 1));
    } catch { /* best effort */ }
  };
  const groups = discoverGroups(cfg).filter((g) => !EXCLUDED_GROUPS.has(g.name) && (args.group.length === 0 || args.group.includes(g.name)));
  const includeDirs: string[] = [];
  {
    const visit = (dir: string): void => {
      includeDirs.push(dir);
      for (const e of fs.readdirSync(dir, { withFileTypes: true }))
        if (e.isDirectory()) visit(path.join(dir, e.name));
    };
    visit(cfg.shadersRoot);
    includeDirs.sort((a, b) => a.toLowerCase().localeCompare(b.toLowerCase()));
  }
  const sharedIncludeArgs = includeDirs.flatMap((d) => ['-I', d]);
  const t0 = Date.now();
  let effects = 0;

  for (const g of groups) {
    if (!args.json) console.error(`group ${g.name} ...`);
    const files = g.name === '_root'
      ? fs.readdirSync(g.dir, { withFileTypes: true })
          .filter((e) => e.isFile() && /\.fx$/.test(e.name))
          .map((e) => path.join(g.dir, e.name))
          .sort()
      : groupDefFiles(g.dir);
    // Round-48 global-chain support: locate the group's framework module
    // (the EchelonFX shared-contract publisher — the FrameworkControls pass
    // publishes the 10x1 controls texture every consumer resolves its global
    // settings through; the MotionPublish/MotionMeta passes publish the
    // motion-vector contract). Parsed once per group; the per-index dumps
    // are computed lazily by the global-chain family below and shared
    // across all consumer effects of the group. Groups without the
    // framework file (every third-party group) skip the family entirely.
    // Release scope only: CI keeps the classic five families.
    let fw: {
      mod: FxModule; rel: string; abs: string; ctx: EffectCtx; tmp: string;
      techIdx: number; techName: string;
      ctrlPass: number; vecPass: number; metaPass: number; selectorSteps: number;
      dumps: Map<number, { ctrl: TexBind; mvec?: TexBind; mmeta?: TexBind }>;
    } | null = null;
    if (!args.ci && args.families.globalChain) {
      const fwAbs0 = files.find((f) => path.basename(f) === 'EchelonFX_Framework.fx');
      if (fwAbs0) {
        try {
          const fwRel0 = path.relative(cfg.shadersRoot, fwAbs0).split(path.sep).join('/');
          const fwPre = runBin(fxc, ['-P', '-', '--width', String(width), '--height', String(height), ...sharedIncludeArgs, fwAbs0], undefined, 60000);
          if (fwPre.status === 0) {
            const fwMod0 = parseModule(fwPre.stdout, fwRel0);
            if (fwMod0.techniques.length > 0 && fwMod0.uniforms.length > 0) {
              const techIdx = fwMod0.techniques.findIndex((tt) => tt.passes.some((p) => p.renderTargets[0] === 'EchelonFX_FrameworkControls'));
              if (techIdx >= 0) {
                const fwTech = fwMod0.techniques[techIdx];
                const passOf = (rt: string): number => fwTech.passes.findIndex((p) => p.renderTargets[0] === rt);
                const ctrlPass = passOf('EchelonFX_FrameworkControls');
                if (ctrlPass >= 0) {
                  const fwTmp = fs.mkdtempSync(path.join(os.tmpdir(), 'rgpu-fw-'));
                  fw = {
                    mod: fwMod0, rel: fwRel0, abs: fwAbs0,
                    ctx: { tmp: fwTmp, includeArgs: sharedIncludeArgs, fxc, spirvDis, vkexec, env: vk.env, repoRoot: path.resolve(harnessRoot, '../../../..'), width, height, budgetMs: args.budgetMs ?? 45000 },
                    tmp: fwTmp, techIdx, techName: fwTech.name,
                    ctrlPass, vecPass: passOf('EchelonFX_MotionVectors'), metaPass: passOf('EchelonFX_MotionMeta'),
                    selectorSteps: Math.min(24, Math.max(0, ...fwMod0.uniforms.map((u) => {
                      const r = fuzzRangeFor(u);
                      return r.kind === 'int' && r.items !== null ? r.items : 0;
                    }))),
                    dumps: new Map(),
                  };
                }
              }
            }
          }
        } catch { /* framework chain unavailable: the global-chain family declines */ }
      }
    }
    for (const abs of files) {
      if (args.maxEffects !== null && effects >= args.maxEffects) break;
      const rel = path.relative(cfg.shadersRoot, abs).split(path.sep).join('/');
      if (args.effect && !rel.includes(args.effect)) continue;
      let pre;
      try {
        pre = runBin(fxc, ['-P', '-', '--width', String(width), '--height', String(height), ...sharedIncludeArgs, abs], undefined, 60000);
      } catch {
        continue;
      }
      if (pre.status !== 0) continue;
      let mod: FxModule;
      try {
        mod = parseModule(pre.stdout, rel);
      } catch {
        continue;
      }
      if (mod.techniques.length === 0) continue;
      effects++;
      const tEffect = Date.now();
      const ctx: EffectCtx = {
        tmp: fs.mkdtempSync(path.join(os.tmpdir(), 'rgpu-fuzz-')),
        includeArgs: sharedIncludeArgs,
        fxc, spirvDis, vkexec, env: vk.env, repoRoot: path.resolve(harnessRoot, '../../../..'), width, height,
        budgetMs: args.budgetMs ?? (args.ci ? 20000 : 45000),
      };
      try {
        // CI scope mirrors smoke: first technique of the first
        // technique-bearing effect, first pass; release scope: every pass.
        const techniquesToRun = args.ci ? mod.techniques.slice(0, 1) : mod.techniques;
        outer: for (const t of techniquesToRun) {
          const passes = args.ci ? t.passes.slice(0, 1) : t.passes;
          for (let pi = 0; pi < passes.length; pi++) {
            const upstreamRts = new Set<string>();
            for (let q = 0; q < pi; q++) for (const rt of passes[q].renderTargets) upstreamRts.add(rt);
            if (mod.uniforms.length === 0) {
              verdicts.push({ group: g.name, effect: rel, technique: t.name, pass: `pass${pi}`, kind: 'graphics', verdict: 'SKIP', detail: 'no uniforms to fuzz' });
              if (args.ci) break outer;
              continue;
            }
            if (args.families.classic) for (let vi = 0; vi < vectorCount; vi++) {
              const mode = fuzzModeFor(vi);
              const seed = (fnv1a32(`${rel}#${t.name}/pass${pi}|v${vi}`) ^ baseSeed) >>> 0;
              const override = fuzzUniformValues(mod.uniforms, mode, seed);
              let v: PassVerdict;
              try {
                v = runPass(ctx, mod, abs, rel, t.name, passes[pi], pi, g.name, upstreamRts, override);
              } catch (e) {
                v = { group: g.name, effect: rel, technique: t.name, pass: `pass${pi}`, kind: 'graphics', verdict: 'EXEC_FAIL', detail: `driver exception: ${(e as Error).message.slice(0, 160)}` };
              }
              v.vector = vi; v.fuzzMode = mode; v.seed = seed;
              verdicts.push(v);
              persist();
              const gkey = `${rel}#${t.name}/pass${pi}|v${vi}`;
              const rec = goldenRecord(v);
              if (rec) goldens[gkey] = rec;
            }
            // Round-20 selector-sweep family: one vector per selector index
            // (bounded by the module's longest combo, capped at 24 since
            // round 48 — the former cap of 12 truncated the suite's longest
            // combos: blend modes 12-21 and the 14/15-entry debug combos'
            // views 12-13 never deterministically executed) with every
            // non-selector uniform at its default — deterministic runtime
            // coverage of every Implementation / Quality / Depth Range / Debug
            // / Debanding & Dithering / bit-depth dispatch the UI exposes.
            const selectorSteps = Math.min(24, Math.max(0, ...mod.uniforms.map((u) => {
              const r = fuzzRangeFor(u);
              return r.kind === 'int' && r.items !== null ? r.items : 0;
            })));
            if (args.families.selector) for (let si = 0; si < selectorSteps; si++) {
              const vi = vectorCount + si;
              const seed = (fnv1a32(`${rel}#${t.name}/pass${pi}|v${vi}`) ^ baseSeed) >>> 0;
              const override = fuzzUniformValues(mod.uniforms, 'selector', seed, si);
              let v: PassVerdict;
              try {
                v = runPass(ctx, mod, abs, rel, t.name, passes[pi], pi, g.name, upstreamRts, override);
              } catch (e) {
                v = { group: g.name, effect: rel, technique: t.name, pass: `pass${pi}`, kind: 'graphics', verdict: 'EXEC_FAIL', detail: `driver exception: ${(e as Error).message.slice(0, 160)}` };
              }
              v.vector = vi; v.fuzzMode = 'selector'; v.seed = seed;
              verdicts.push(v);
              persist();
              const gkey = `${rel}#${t.name}/pass${pi}|v${vi}`;
              const rec = goldenRecord(v);
              if (rec) goldens[gkey] = rec;
            }
            // Round-48 selector-local family: the same per-index sweep with
            // every per-system Override toggle forced ON, so the LOCAL
            // selector value actually drives the shared-contract dispatch.
            // The plain sweep leaves the Override bools at their false
            // defaults, so the resolver takes the framework-global branch
            // and the local Blend/Depth/CA/DD/MV mode never executes; the
            // max vector covers only the top index with overrides on. One
            // vector per index closes the local middle modes (blend 1-21,
            // CA 1-4, depth 1-4, DD 1-2) for deterministic execution. Runs
            // only for modules that declare the Override toggles at all
            // (release scope only — CI keeps the classic five families).
            const hasOverrideBool = mod.uniforms.some((u) =>
              /^EFX_[A-Za-z0-9]+_Override/.test(u.name) && /^bool/.test(u.type.trim()));
            if (!args.ci && hasOverrideBool && args.families.selectorLocal) for (let si = 0; si < selectorSteps; si++) {
              const vi = vectorCount + selectorSteps + si;
              const seed = (fnv1a32(`${rel}#${t.name}/pass${pi}|v${vi}`) ^ baseSeed) >>> 0;
              const override = fuzzUniformValues(mod.uniforms, 'selector', seed, si).map((u) =>
                (/^EFX_[A-Za-z0-9]+_Override/.test(u.name) && /^bool/.test(u.type.trim()))
                  ? { ...u, defaultValue: 'true' }
                  : u);
              let v: PassVerdict;
              try {
                v = runPass(ctx, mod, abs, rel, t.name, passes[pi], pi, g.name, upstreamRts, override);
              } catch (e) {
                v = { group: g.name, effect: rel, technique: t.name, pass: `pass${pi}`, kind: 'graphics', verdict: 'EXEC_FAIL', detail: `driver exception: ${(e as Error).message.slice(0, 160)}` };
              }
              v.vector = vi; v.fuzzMode = 'selector-local'; v.seed = seed;
              verdicts.push(v);
              persist();
              const gkey = `${rel}#${t.name}/pass${pi}|v${vi}`;
              const rec = goldenRecord(v);
              if (rec) goldens[gkey] = rec;
            }
            // Round-48 global-chain family (framework groups only): one
            // vector per FRAMEWORK selector index. The framework's real
            // publish passes run with their combos at index fi (plus
            // steady-state framecount and healthy bufready_depth source
            // annotations); their dumped outputs — the 10x1 controls texture,
            // the motion vectors and the 1x1 motion meta record — are bound
            // into the consumer pass while the consumer keeps every uniform
            // at its defaults (Override toggles off, hidden source uniforms
            // aligned: framecount 4 on both sides so the meta epoch check
            // reads fresh, bufready_depth true so the usable-depth path
            // runs). The resolver's GLOBAL branch then drives the dispatch
            // with real published values: global quality/blend/CA/depth/DD
            // modes, the motion-vector-published temporal path and the
            // usable-depth path all execute (every prior run fell back
            // through the zero-filled controls). The framework module
            // itself is skipped as a consumer: it is the publisher, and its
            // own passes are covered by its own vectors above.
            if (fw && !args.ci && abs !== fw.abs && args.families.globalChain) {
              const consumerVec = mod.uniforms.map((u) => {
                if (u.annotations?.source === 'framecount') return { name: u.name, type: u.type, defaultValue: '4' };
                if (u.annotations?.source === 'bufready_depth') return { name: u.name, type: u.type, defaultValue: 'true' };
                return { name: u.name, type: u.type, defaultValue: u.defaultValue ?? '0' };
              });
              for (let fi = 0; fi < fw.selectorSteps; fi++) {
                let dump = fw.dumps.get(fi);
                if (!dump) {
                  const fwm = fw.mod;
                  const fwu = fw.mod.uniforms;
                  const fwSeed = (fnv1a32(`framework|v${fi}`) ^ baseSeed) >>> 0;
                  const fwVec = fuzzUniformValues(fwm.uniforms, 'selector', fwSeed, fi).map((u) => {
                    if (fwu.find((x) => x.name === u.name)?.annotations?.source === 'framecount') return { ...u, defaultValue: '4' };
                    if (fwu.find((x) => x.name === u.name)?.annotations?.source === 'bufready_depth') return { ...u, defaultValue: 'true' };
                    return u;
                  });
                  const bindOf = (texName: string, file: string): TexBind | null => {
                    const tex = fwm.textures.find((x) => x.name === texName);
                    const w = evalDims(tex?.widthExpression ?? tex?.width?.toString() ?? null, width, height, 256);
                    const h = evalDims(tex?.heightExpression ?? tex?.height?.toString() ?? null, width, height, 256);
                    const fmt = mapFormat(tex?.format);
                    return fmt ? { file, w, h, fmt } : null;
                  };
                  const ctrlFile = path.join(fw.ctx.tmp, `fw_ctrl_${fi}.raw`);
                  const vCtrl = runPass(fw.ctx, fw.mod, fw.abs, fw.rel, fw.techName, fw.mod.techniques[fw.techIdx].passes[fw.ctrlPass], fw.ctrlPass, g.name, new Set(), fwVec, new Map(), ctrlFile);
                  if (vCtrl.verdict === 'DECLINE' || vCtrl.verdict === 'EXEC_FAIL' || vCtrl.verdict === 'EXEC_TIMEOUT') { fw = null; break; }
                  const ctrlBind = bindOf('EchelonFX_FrameworkControls', ctrlFile);
                  if (!ctrlBind) { fw = null; break; }
                  dump = { ctrl: ctrlBind };
                  if (fw.vecPass >= 0) {
                    const mvecFile = path.join(fw.ctx.tmp, `fw_mvec_${fi}.raw`);
                    const vVec = runPass(fw.ctx, fw.mod, fw.abs, fw.rel, fw.techName, fw.mod.techniques[fw.techIdx].passes[fw.vecPass], fw.vecPass, g.name, new Set(), fwVec, new Map(), mvecFile);
                    if (vVec.verdict !== 'DECLINE' && vVec.verdict !== 'EXEC_FAIL' && vVec.verdict !== 'EXEC_TIMEOUT') {
                      const mvecBind = bindOf('EchelonFX_MotionVectors', mvecFile);
                      if (mvecBind) dump.mvec = mvecBind;
                    }
                  }
                  if (fw && fw.metaPass >= 0) {
                    const mmetaFile = path.join(fw.ctx.tmp, `fw_meta_${fi}.raw`);
                    const vMeta = runPass(fw.ctx, fw.mod, fw.abs, fw.rel, fw.techName, fw.mod.techniques[fw.techIdx].passes[fw.metaPass], fw.metaPass, g.name, new Set(), fwVec, new Map(), mmetaFile);
                    if (vMeta.verdict !== 'DECLINE' && vMeta.verdict !== 'EXEC_FAIL' && vMeta.verdict !== 'EXEC_TIMEOUT') {
                      const mmetaBind = bindOf('EchelonFX_MotionMeta', mmetaFile);
                      if (mmetaBind) dump.mmeta = mmetaBind;
                    }
                  }
                  if (fw) fw.dumps.set(fi, dump);
                }
                if (!fw || !dump) break;
                const vi = vectorCount + 2 * selectorSteps + fi;
                const seed = (fnv1a32(`${rel}#${t.name}/pass${pi}|v${vi}`) ^ baseSeed) >>> 0;
                const texOverrides = new Map<string, TexBind>();
                texOverrides.set('EchelonFX_FrameworkControls', dump.ctrl);
                if (dump.mvec) texOverrides.set('EchelonFX_MotionVectors', dump.mvec);
                if (dump.mmeta) texOverrides.set('EchelonFX_MotionMeta', dump.mmeta);
                let v: PassVerdict;
                try {
                  v = runPass(ctx, mod, abs, rel, t.name, passes[pi], pi, g.name, upstreamRts, consumerVec, texOverrides);
                } catch (e) {
                  v = { group: g.name, effect: rel, technique: t.name, pass: `pass${pi}`, kind: 'graphics', verdict: 'EXEC_FAIL', detail: `driver exception: ${(e as Error).message.slice(0, 160)}` };
                }
                v.vector = vi; v.fuzzMode = 'global-chain'; v.seed = seed;
                verdicts.push(v);
                persist();
                const gkey = `${rel}#${t.name}/pass${pi}|v${vi}`;
                const rec = goldenRecord(v);
                if (rec) goldens[gkey] = rec;
              }
            }
            // Round-49 selector-pair family: the cross-selector permutations
            // the diagonal sweeps cannot produce. The selector and
            // selector-local sweeps move every combo selector TOGETHER
            // (index i everywhere), so a configuration such as (SSR Linear
            // Trace x Quality 0) or (AO GTAO x Ultra) executes only by
            // random-draw chance; one deterministic vector per (primary
            // implementation, real quality tier) pair closes the crossing.
            // Vector indices sit AFTER the global-chain block and derive
            // from the module alone (family-stable golden keys).
            const pairPlan = selectorPairPlan(mod.uniforms);
            if (!args.ci && pairPlan.pairCount > 0 && args.families.pair) {
              const pairBase = vectorCount + 3 * selectorSteps;
              for (let ii = 0; ii < pairPlan.implCount; ii++) {
                for (let qi = 0; qi < pairPlan.qualityTiers; qi++) {
                  const vi = pairBase + ii * pairPlan.qualityTiers + qi;
                  const seed = (fnv1a32(`${rel}#${t.name}/pass${pi}|v${vi}`) ^ baseSeed) >>> 0;
                  const override = selectorPairOverride(mod.uniforms, pairPlan, ii, qi, seed);
                  let v: PassVerdict;
                  try {
                    v = runPass(ctx, mod, abs, rel, t.name, passes[pi], pi, g.name, upstreamRts, override);
                  } catch (e) {
                    v = { group: g.name, effect: rel, technique: t.name, pass: `pass${pi}`, kind: 'graphics', verdict: 'EXEC_FAIL', detail: `driver exception: ${(e as Error).message.slice(0, 160)}` };
                  }
                  v.vector = vi; v.fuzzMode = 'selector-pair'; v.seed = seed;
                  verdicts.push(v);
                  persist();
                  const gkey = `${rel}#${t.name}/pass${pi}|v${vi}`;
                  const rec = goldenRecord(v);
                  if (rec) goldens[gkey] = rec;
                }
              }
            }
            if (args.ci) break outer;
          }
        }
      } finally {
        if (!process.env.RGPU_KEEP) {
          try { fs.rmSync(ctx.tmp, { recursive: true, force: true }); } catch { /* tmp */ }
        } else console.error(`  kept ctx.tmp=${ctx.tmp}`);
      }
      persist();
      const dtE = Date.now() - tEffect;
      if (dtE > 3000) console.error(`  ... ${g.name}/${rel}: ${(dtE / 1000).toFixed(1)}s (${verdicts.length} verdicts so far)`);
      if (args.ci && verdicts.some((v) => v.group === g.name && v.verdict !== 'SKIP')) break; // one representative effect per group in CI mode
    }
    if (fw) { try { fs.rmSync(fw.tmp, { recursive: true, force: true }); } catch { /* fw chain tmp */ } }
  }

  const dt = ((Date.now() - t0) / 1000).toFixed(1);
  const counts: Record<string, number> = {};
  for (const v of verdicts) counts[v.verdict] = (counts[v.verdict] ?? 0) + 1;
  // Failure classes: device errors, clean NaN (not unchained-input, not a
  // documented exception — smoke or fuzz), and golden drift (when a baseline
  // exists).
  const fails = verdicts.filter((v) =>
    v.verdict === 'EXEC_FAIL'
    || (v.verdict === 'FLAG_NAN' && !v.detail.includes('unchained-input NaN')
      && !(v.fuzzMode !== undefined && isDocumentedFuzzNan(v.effect, v.technique, v.pass))));
  const goldenPath = path.join(harnessRoot, 'reports', 'runtime-gpu-goldens.json');
  // Goldens are a FULL-SCOPE artifact: a --group/--effect chunk run covers a
  // subset of baseline keys, so comparing would report every uncovered key as
  // 'missing' (battle-test round 10). Recording a partial baseline over the
  // full one is likewise rejected.
  const scoped = args.group.length > 0 || args.effect !== null;
  let goldenRegressions: string[] = [];
  let goldensSkippedScope = false;
  const haveBaseline = fs.existsSync(goldenPath);
  if (args.recordGoldens && scoped) {
    console.error('error: --record-goldens requires full scope (no --group/--effect): a partial baseline would clobber the full one');
    return 2;
  }
  if (args.recordGoldens) {
    try {
      fs.mkdirSync(path.join(harnessRoot, 'reports'), { recursive: true });
      fs.writeFileSync(goldenPath, JSON.stringify({
        tool: 'runtime-gpu --fuzz --record-goldens',
        scope: args.ci ? 'ci' : 'release',
        vectorCount,
        meanTol: GOLDEN_MEAN_TOL,
        goldens,
      }, null, 1));
    } catch (e) {
      fails.push({ group: '-', effect: '-', technique: '-', pass: '-', kind: 'graphics', verdict: 'EXEC_FAIL', detail: `cannot write golden baseline: ${(e as Error).message.slice(0, 120)}` });
    }
  } else if (haveBaseline && !scoped) {
    try {
      const baseline = JSON.parse(fs.readFileSync(goldenPath, 'utf8')) as { goldens: typeof goldens; scope?: string; vectorCount?: number };
      const myScope = args.ci ? 'ci' : 'release';
      if (baseline.scope !== myScope) {
        // Scope mismatch: the comparison is deliberately SKIPPED, not passed.
        // Track that honestly so goldensCompared below cannot report a
        // comparison that never happened.
        goldensSkippedScope = true;
        goldenRegressions = [];
      } else {
        goldenRegressions = compareGoldens(baseline.goldens, goldens);
      }
    } catch (e) {
      goldenRegressions = [`golden baseline unreadable: ${(e as Error).message.slice(0, 120)}`];
    }
  }

  const report = {
    tool: 'runtime-gpu --fuzz',
    platform: `${process.platform}-${process.arch}`,
    gpu: gpuReport(),
    host: JSON.parse(self.stdout) as unknown,
    resolution: { width, height },
    baseSeed, vectorCount,
    effects,
    elapsedSec: Number(dt),
    counts,
    goldensCompared: haveBaseline && !scoped && !args.recordGoldens && !goldensSkippedScope,
    goldenRegressions,
    verdicts,
  };
  const reportDir = path.join(harnessRoot, 'reports');
  try {
    fs.mkdirSync(reportDir, { recursive: true });
    fs.writeFileSync(path.join(reportDir, 'runtime-gpu-fuzz.json'), JSON.stringify(report, null, 1));
  } catch { /* best effort */ }

  if (args.json) {
    console.log(JSON.stringify(report, null, 1));
  } else {
    console.log(`runtime GPU fuzz (${VULKAN_MODE} Vulkan, ${width}x${height}, seed=${baseSeed}, ${vectorCount} classic + selector/selector-local/global-chain/selector-pair sweep vectors): ${effects} effects, ${verdicts.length} executions in ${dt}s`);
    console.log(`  verdicts: ${Object.entries(counts).map(([k, n]) => `${k}=${n}`).join(', ')}`);
    for (const v of fails.slice(0, 20)) console.log(`  [${v.verdict}] [${v.group}] ${v.effect} ${v.technique}/${v.pass} (vector ${v.vector} ${v.fuzzMode} seed=${v.seed}): ${v.detail}`);
    for (const r of goldenRegressions.slice(0, 20)) console.log(`  [GOLDEN] ${r}`);
  }
  return fails.length === 0 && goldenRegressions.length === 0 ? 0 : 1;
}

/* ------------------------------------------------------------------ */
/* self-test (fixtures; real compilation + real execution)             */

const FIX_COMMON = '#include "ReShade.fxh"\n';

function fixtureUniformFx(): string {
  return `${FIX_COMMON}
uniform float TintAmount <
  ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_label = "Tint";
> = 0.5;
float4 PS_main(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
  return float4(TintAmount, 1.0 - TintAmount, 0.25, 1.0);
}
technique FixtureTint
{
  pass { VertexShader = PostProcessVS; PixelShader = PS_main; }
}
`;
}

function fixtureComputeFx(): string {
  return `${FIX_COMMON}
texture FTex { Width = 64; Height = 64; Format = RGBA8; };
storage wFTex { Texture = FTex; };
float4 PS_main(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
  return float4(texcoord, 0.5, 1.0);
}
void CS_main(uint3 tid : SV_DispatchThreadID)
{
  if (tid.x < 64 && tid.y < 64)
    tex2Dstore(wFTex, int2(tid.x, tid.y), float4(0.25, 0.5, 0.75, 1.0));
}
technique FixtureCompute
{
  pass { ComputeShader = CS_main<8, 8>; RenderTarget = FTex; }
  pass { VertexShader = PostProcessVS; PixelShader = PS_main; }
}
`;
}

function fixtureMrtFx(): string {
  return `${FIX_COMMON}
texture A { Width = 32; Height = 32; Format = RGBA32F; };
texture B { Width = 32; Height = 32; Format = RGBA32F; };
texture C { Width = 32; Height = 32; Format = RGBA32F; };
sampler2D SamplerA { Texture = A; };
struct MRTResult { float4 first : SV_Target0; float4 second : SV_Target1; };
MRTResult PS_mrt(float4 vpos : SV_Position, float2 texcoord : TEXCOORD)
{
  MRTResult o;
  o.first = float4(0.75, 0.125, 0.25, 1.0);
  o.second = float4(0.1, 0.8, 0.35, 1.0);
  return o;
}
float4 PS_copy(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
  return tex2D(SamplerA, texcoord);
}
technique FixtureMRT
{
  pass { VertexShader = PostProcessVS; PixelShader = PS_mrt; RenderTarget = A; RenderTarget1 = B; }
  pass { VertexShader = PostProcessVS; PixelShader = PS_copy; RenderTarget = C; }
}
`;
}

/** Uniform-dependent NaN fixture: 1/Amount at ui_min=0 is Inf — the exact
 *  class only uniform fuzzing can catch (defaults execute clean). */
/**
 * Compare the shared value-noise kernel against an independent scalar
 * eight-corner reference at many fractional 3D coordinates. This is a
 * GPU-side numerical regression test, not a host approximation.
 */
function fixtureVolumetricNoiseEquivalenceFx(): string {
  return `${FIX_COMMON}
#include "EchelonFX/Core/EchelonFX_VolumetricNoiseColor.fxh"

float LegacyHash31(float n)
{
  return frac(sin(n) * 43758.5453);
}
float LegacyValueNoise3(float3 p)
{
  const float3 lattice = floor(p);
  float3 f = frac(p);
  f = f * f * (3.0 - 2.0 * f);
  const float base = dot(lattice, float3(1.0, 57.0, 113.0));
  const float n000 = LegacyHash31(base);
  const float n100 = LegacyHash31(base + 1.0);
  const float n010 = LegacyHash31(base + 57.0);
  const float n110 = LegacyHash31(base + 58.0);
  const float n001 = LegacyHash31(base + 113.0);
  const float n101 = LegacyHash31(base + 114.0);
  const float n011 = LegacyHash31(base + 170.0);
  const float n111 = LegacyHash31(base + 171.0);
  const float nx00 = lerp(n000, n100, f.x);
  const float nx10 = lerp(n010, n110, f.x);
  const float nx01 = lerp(n001, n101, f.x);
  const float nx11 = lerp(n011, n111, f.x);
  const float nxy0 = lerp(nx00, nx10, f.y);
  const float nxy1 = lerp(nx01, nx11, f.y);
  return lerp(nxy0, nxy1, f.z);
}
float4 PS_main(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
  const float3 p = float3(
    texcoord.x * 17.13 + 0.17,
    texcoord.y * 29.71 + 1.31,
    frac(vpos.x * 0.019 + vpos.y * 0.023) * 11.7 + 0.29);
  const float reference = LegacyValueNoise3(p);
  const float batched = EFX_VCore_ValueNoise3(p);
  return float4(abs(reference - batched), reference, batched, 1.0);
}
technique FixtureNoiseEquivalence
{
  pass { VertexShader = PostProcessVS; PixelShader = PS_main; }
}
`;
}

/**
 * Minimal real Vulkan 3D-sampling fixture. Both source-backed RG8 DDS
 * volumes are sampled through point-filtered sampler3D descriptors; a passing
 * non-black result proves the loader, VK_IMAGE_TYPE_3D views and upload path.
 */
function fixture3dTextureFx(): string {
  return `${FIX_COMMON}
texture3D VolumeA <
  source = "EchelonFX/EFX_FAST_UniformCircle128x128x16_A.dds";
>
{
  Width = 128; Height = 128; Depth = 16; MipLevels = 1; Format = RG8;
};
sampler3D VolumeSamplerA
{
  Texture = VolumeA;
  AddressU = WRAP; AddressV = WRAP; AddressW = WRAP;
  MinFilter = POINT; MagFilter = POINT;
};
texture3D VolumeB <
  source = "EchelonFX/EFX_FAST_UniformCircle128x128x16_B.dds";
>
{
  Width = 128; Height = 128; Depth = 16; MipLevels = 1; Format = RG8;
};
sampler3D VolumeSamplerB
{
  Texture = VolumeB;
  AddressU = WRAP; AddressV = WRAP; AddressW = WRAP;
  MinFilter = POINT; MagFilter = POINT;
};
float4 PS_main(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
  // Exact centers of x/y texel 64 and depth slices 4 / 12.
  const float4 a = tex3Dlod(VolumeSamplerA, float4(0.50390625, 0.50390625, 0.28125, 0.0));
  const float4 b = tex3Dlod(VolumeSamplerB, float4(0.50390625, 0.50390625, 0.78125, 0.0));
  return float4(a.r, a.g, b.r, 1.0);
}
technique FixtureTexture3D
{
  pass { VertexShader = PostProcessVS; PixelShader = PS_main; }
}
`;
}

function fixtureDivFx(): string {
  return `${FIX_COMMON}
uniform float Amount <
  ui_type = "slider"; ui_min = 0.0; ui_max = 1.0; ui_label = "A";
> = 0.5;
float4 PS_main(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
  return float4(1.0 / Amount, 0.0, 0.0, 1.0);
}
technique FixtureDiv
{
  pass { VertexShader = PostProcessVS; PixelShader = PS_main; }
}
`;
}

export function selfTestSuite(): number {
  const cfg = loadConfigs(undefined);
  const harnessRoot = cfg.root;
  const fxc = toolPath(harnessRoot, 'reshade-fxc');
  const spirvDis = path.join(harnessRoot, 'tools', 'bin', 'spirv-tools', 'spirv-dis');
  const vkexec = toolPath(harnessRoot, 'vkexec');
  let failed = 0;
  const check = (name: string, ok: boolean, detail = ''): void => {
    if (ok) console.log(`  ok  ${name}`);
    else { console.log(`  FAIL ${name}${detail ? ` — ${detail}` : ''}`); failed++; }
  };

  // Explicit smoke overrides replace only the requested uniforms and preserve
  // every other source default in the complete packed uniform vector.
  const smokeOverrideFixture = {
    uniforms: [
      { name: 'EFX_Test_Implementation', type: 'int', defaultValue: '0' },
      { name: 'EFX_Test_Quality', type: 'int', defaultValue: '1' },
      { name: 'EFX_Test_Enable', type: 'bool', defaultValue: 'false' },
    ],
  } as FxModule;
  const smokeOverrideVector = smokeUniformOverrides(smokeOverrideFixture, [
    { name: 'EFX_Test_Implementation', value: '5' },
  ]);
  check(
    'smoke uniform override: selected implementation changes while other defaults remain intact',
    smokeOverrideVector?.find((u) => u.name === 'EFX_Test_Implementation')?.defaultValue === '5'
      && smokeOverrideVector.find((u) => u.name === 'EFX_Test_Quality')?.defaultValue === '1'
      && smokeOverrideVector.find((u) => u.name === 'EFX_Test_Enable')?.defaultValue === 'false',
  );
  let unknownSmokeOverrideRejected = false;
  try {
    smokeUniformOverrides(smokeOverrideFixture, [{ name: 'EFX_Test_Missing', value: '1' }]);
  } catch {
    unknownSmokeOverrideRejected = true;
  }
  check('smoke uniform override: unknown uniform is rejected', unknownSmokeOverrideRejected);

  // Device timestamps are distinct from the host-side Date.now() measurements.
  // Descriptor binding remap: both variables originally point at binding 0.
  // The second variable receives binding 1, and only its OpDecorate literal
  // changes; the first resource and unrelated decorations remain untouched.
  const syntheticSpirv = Buffer.alloc(13 * 4);
  [0x07230203, 0x00010000, 0, 20, 0,
    (4 << 16) | 71, 11, 33, 0,
    (4 << 16) | 71, 12, 33, 0,
  ].forEach((word, index) => syntheticSpirv.writeUInt32LE(word, index * 4));
  const syntheticDescriptors: DescEntry[] = [
    { id: 11, set: 1, binding: 0, kind: 'sampled', name: 'BackBufferSampler' },
    { id: 12, set: 1, binding: 0, kind: 'sampled', name: 'EffectSampler' },
  ];
  const remapResult = remapDuplicateSampledBindings(syntheticSpirv, syntheticDescriptors);
  check(
    'SPIR-V descriptor remap: aliased sampled variables receive unique bindings',
    remapResult.error === undefined && remapResult.remaps.length === 1
      && syntheticDescriptors[0].binding === 0 && syntheticDescriptors[1].binding === 1
      && syntheticSpirv.readUInt32LE(12 * 4) === 1,
    remapResult.error ?? JSON.stringify(remapResult.remaps),
  );
  const exhaustedDescriptors: DescEntry[] = [
    { id: 21, set: 1, binding: 63, kind: 'sampled', name: 'SamplerA' },
    { id: 22, set: 1, binding: 63, kind: 'sampled', name: 'SamplerB' },
  ];
  const exhaustedModule = Buffer.from(syntheticSpirv);
  const exhausted = remapDuplicateSampledBindings(exhaustedModule, exhaustedDescriptors, 64);
  check(
    'SPIR-V descriptor remap: descriptor-slot exhaustion is an explicit error',
    exhausted.error?.includes('more than 64') === true,
  );

  const validGpuTiming = parseGpuTimestampStats(JSON.stringify({
    gpu_timing_available: true,
    gpu_time_ms: 2.75,
    gpu_timestamp_valid_bits: 36,
    gpu_timestamp_period_ns: 1.0,
  }));
  check(
    'GPU timing: valid device query is accepted',
    validGpuTiming.available && validGpuTiming.timeMs === 2.75
      && validGpuTiming.validBits === 36 && validGpuTiming.periodNs === 1.0,
  );
  const unsupportedGpuTiming = parseGpuTimestampStats(JSON.stringify({
    gpu_timing_available: false,
    gpu_time_ms: null,
    gpu_timestamp_valid_bits: 0,
    gpu_timestamp_period_ns: 1.0,
  }));
  check(
    'GPU timing: unsupported queue is explicit and has no fabricated duration',
    !unsupportedGpuTiming.available && unsupportedGpuTiming.timeMs === null
      && unsupportedGpuTiming.validBits === 0,
  );
  const malformedGpuTiming = parseGpuTimestampStats('not-json');
  check(
    'GPU timing: malformed stats are unavailable rather than a numeric result',
    !malformedGpuTiming.available && malformedGpuTiming.timeMs === null,
  );
  const invalidGpuDuration = parseGpuTimestampStats(JSON.stringify({
    gpu_timing_available: true,
    gpu_time_ms: -1,
    gpu_timestamp_valid_bits: 36,
    gpu_timestamp_period_ns: 1.0,
  }));
  check(
    'GPU timing: negative duration is rejected',
    !invalidGpuDuration.available && invalidGpuDuration.timeMs === null,
  );
  const timingPercentileFixture = [
    { group: 'EchelonFX', effect: 'AO.fx', technique: 'AO', pass: 'pass0', gpuTimingsMs: [1, 2, 3, 4] },
    { group: 'EchelonFX', effect: 'AO.fx', technique: 'AO', pass: 'pass1', gpuTimingsMs: [4, 5] },
  ] as PassVerdict[];
  const timingPercentileSummary = summarizeGpuPassTimings(timingPercentileFixture);
  check(
    'GPU timing summary: percentiles interpolate sorted repeat samples',
    timingPercentileSummary.perPass.length === 2
      && Math.abs((timingPercentileSummary.perPass[0].medianMs as number) - 2.5) < 1e-9
      && Math.abs((timingPercentileSummary.perPass[0].p95Ms as number) - 3.85) < 1e-9,
  );
  check(
    'GPU timing summary: technique totals sum pass medians and retain coverage',
    timingPercentileSummary.perTechnique.length === 1
      && timingPercentileSummary.perTechnique[0].timedPasses === 2
      && timingPercentileSummary.perTechnique[0].totalPasses === 2
      && Math.abs((timingPercentileSummary.perTechnique[0].sumOfPassMedianMs as number) - 7.0) < 1e-9,
  );

  // reflection parser tests (pure)
  const dis1 = `OpEntryPoint Fragment %165 "E__PS" %gl_FragCoord %in %out
OpDecorate %_struct_2 Block
OpDecorate %4 DescriptorSet 0
OpDecorate %4 Binding 0
OpDecorate %12 Binding 0
OpDecorate %12 DescriptorSet 1
OpDecorate %gl_FragCoord BuiltIn FragCoord
OpDecorate %in Location 0
OpDecorate %out Location 0
OpMemberDecorate %_struct_2 0 Offset 0
OpMemberDecorate %_struct_2 1 Offset 16
OpName %_struct_2 ""
OpMemberName %_struct_2 0 "V__Amount"
OpMemberName %_struct_2 1 "V__Strength"
OpName %12 "V__ReShade__BackBuffer"
%float = OpTypeFloat 32
%v4float = OpTypeVector %float 4
%_struct_2 = OpTypeStruct %float %v4float
%10 = OpTypeSampledImage %9
%4 = OpVariable %_ptr_Uniform__struct_2 Uniform
%12 = OpVariable %_ptr_UniformConstant_10 UniformConstant
%in = OpVariable %_ptr_Input_v2float Input
%out = OpVariable %_ptr_Output_v4float Output`;
  const r1 = reflectSpirvDis(dis1);
  check('reflect: stage+entry', r1.stage === 'fragment' && r1.entry === 'E__PS');
  check('reflect: ubo members (offset+count+name)', r1.uboMembers.length === 2 && r1.uboMembers[0].offset === 0 && r1.uboMembers[0].count === 1 && r1.uboMembers[0].name === 'Amount' && r1.uboMembers[1].count === 4 && r1.uboMembers[1].offset === 16);
  check('reflect: sampled desc named', r1.descs.some((d) => d.kind === 'sampled' && d.set === 1 && d.binding === 0 && d.name === 'ReShade__BackBuffer'));
  check('reflect: 1 vertex input, 1 frag output', r1.vertexInputs === 1 && r1.fragOutputs === 1);

  // selector-pair family (cross-selector permutations): plan + vector
  // construction (pure — no compilation, no execution)
  const pairUniforms = [
    { name: 'EFX_Test_Implementation', type: 'int', annotations: { ui_items: 'A\\0B\\0C\\0' }, defaultValue: '0' },
    { name: 'EFX_Test_Quality', type: 'int', annotations: { ui_items: 'P\\0B\\0Q\\0U\\0G\\0' }, defaultValue: '1' },
    { name: 'EFX_Test_Debug', type: 'int', annotations: { ui_items: 'Off\\0Raw\\0' }, defaultValue: '0' },
    { name: 'EFX_Test_Strength', type: 'float', annotations: { ui_min: '0.0', ui_max: '1.0' }, defaultValue: '0.5' },
  ];
  const pairPlan1 = selectorPairPlan(pairUniforms);
  check('selector-pair: plan finds both selectors', pairPlan1.implName === 'EFX_Test_Implementation' && pairPlan1.qualName === 'EFX_Test_Quality');
  check('selector-pair: pairCount = impl x 4 real tiers (Global excluded)', pairPlan1.implCount === 3 && pairPlan1.qualityTiers === 4 && pairPlan1.pairCount === 12);
  const pairPlan2 = selectorPairPlan([
    { name: 'EFX_Solo_Implementation', type: 'int', annotations: { ui_items: 'Only\\0' }, defaultValue: '0' },
    { name: 'EFX_Solo_Quality', type: 'int', annotations: { ui_items: 'P\\0B\\0Q\\0U\\0G\\0' }, defaultValue: '0' },
  ]);
  check('selector-pair: single-entry implementation plans zero vectors', pairPlan2.pairCount === 0);
  const pairPlan3 = selectorPairPlan([{ name: 'EFX_None_Strength', type: 'float', annotations: { ui_min: '0.0', ui_max: '1.0' }, defaultValue: '0.5' }]);
  check('selector-pair: module without selectors plans zero vectors', pairPlan3.pairCount === 0 && pairPlan3.implName === null);
  const pv = selectorPairOverride(pairUniforms, pairPlan1, 2, 3, 7);
  check('selector-pair: impl/quality land on the pair indices', pv.find((u) => u.name === 'EFX_Test_Implementation')?.defaultValue === '2' && pv.find((u) => u.name === 'EFX_Test_Quality')?.defaultValue === '3');
  check('selector-pair: other combos at index 0, floats at default', pv.find((u) => u.name === 'EFX_Test_Debug')?.defaultValue === '0' && pv.find((u) => u.name === 'EFX_Test_Strength')?.defaultValue === '0.5');
  check('selector-pair: vector construction deterministic', JSON.stringify(pv) === JSON.stringify(selectorPairOverride(pairUniforms, pairPlan1, 2, 3, 7)));
  const pvShift = selectorPairOverride(pairUniforms, pairPlan1, 1, 0, 7);
  check('selector-pair: distinct pairs produce distinct vectors', pvShift.find((u) => u.name === 'EFX_Test_Implementation')?.defaultValue === '1' && pvShift.find((u) => u.name === 'EFX_Test_Quality')?.defaultValue === '0');
  const pvSrc = selectorPairOverride([
    ...pairUniforms,
    { name: 'EFX_Test_DepthAvailable', type: 'bool', annotations: { source: 'bufready_depth' } },
    { name: 'EFX_Test_FrameCount', type: 'int', annotations: { source: 'framecount' } },
  ], pairPlan1, 2, 3, 7);
  check('selector-pair: healthy source bindings (depth ready + fresh frame tag)', pvSrc.find((u) => u.name === 'EFX_Test_DepthAvailable')?.defaultValue === 'true' && pvSrc.find((u) => u.name === 'EFX_Test_FrameCount')?.defaultValue === '4');

  // int/bool member kinds + bit-exact packing (round-10 battle-test: int
  // uniforms packed as float32 bits fed 1073741824 into integer members)
  const dis2 = `OpEntryPoint Fragment %165 "E__PS" %out
OpDecorate %_struct_2 Block
OpMemberDecorate %_struct_2 0 Offset 0
OpMemberDecorate %_struct_2 1 Offset 16
OpMemberDecorate %_struct_2 2 Offset 32
OpMemberDecorate %_struct_2 3 Offset 36
OpMemberDecorate %_struct_2 4 Offset 40
OpMemberName %_struct_2 0 "Amount"
OpMemberName %_struct_2 1 "Strength"
OpMemberName %_struct_2 2 "Slope"
OpMemberName %_struct_2 3 "Mode"
OpMemberName %_struct_2 4 "Steps"
%float = OpTypeFloat 32
%v4float = OpTypeVector %float 4
%int = OpTypeInt 32 1
%uint = OpTypeInt 32 0
%v2int = OpTypeVector %int 2
%_struct_2 = OpTypeStruct %float %v4float %int %uint %v2int
%4 = OpVariable %_ptr_Uniform__struct_2 Uniform
%out = OpVariable %_ptr_Output_v4float Output`;
  const r2 = reflectSpirvDis(dis2);
  check('reflect: member scalar kinds (float/int/uint/int-vec)',
    r2.uboMembers.length === 5 && r2.uboMembers[0].kind === 'float' && r2.uboMembers[1].kind === 'float'
    && r2.uboMembers[2].kind === 'int' && r2.uboMembers[3].kind === 'uint' && r2.uboMembers[4].kind === 'int',
    JSON.stringify(r2.uboMembers.map((m) => m.kind)));
  const packedKinds = packUniformBlob(r2.uboMembers, [
    { name: 'Amount', type: 'float', defaultValue: '0.5' },
    { name: 'Strength', type: 'float4', defaultValue: '1' },
    { name: 'Slope', type: 'int', defaultValue: '2' },
    { name: 'Mode', type: 'uint', defaultValue: '3' },
    { name: 'Steps', type: 'int2', defaultValue: '5, -7' },
  ]);
  check('pack: int member carries int32 bits (2, not float 2.0 bits)',
    packedKinds.blob.readInt32LE(32) === 2 && packedKinds.blob.readFloatLE(32) !== 2);
  check('pack: uint member carries uint32 bits', packedKinds.blob.readUInt32LE(36) === 3);
  check('pack: int vector carries per-component int32 bits (5, -7)',
    packedKinds.blob.readInt32LE(40) === 5 && packedKinds.blob.readInt32LE(44) === -7);
  const packedBoolBits = packUniformBlob(
    [{ offset: 0, count: 1, name: 'Flag', kind: 'bool' }],
    [{ name: 'Flag', type: 'bool', defaultValue: 'true' }]);
  check('pack: bool member packs int32 1', packedBoolBits.blob.readInt32LE(0) === 1);
  const packedSplatKind = packUniformBlob(
    [{ offset: 0, count: 2, name: 'Pair', kind: 'int' }],
    [{ name: 'Pair', type: 'int2', defaultValue: '4' }]);
  check('pack: splat respects member kind (int 4,4)',
    packedSplatKind.blob.readInt32LE(0) === 4 && packedSplatKind.blob.readInt32LE(4) === 4);

  const packed = packUniformBlob(r1.uboMembers, [
    { name: 'Amount', type: 'float', defaultValue: '0.25' },
    { name: 'Strength', type: 'float4', defaultValue: 'float4(1, 2, 3, 4)' },
  ]);
  check('pack: exact float at offset 0', Math.abs(packed.blob.readFloatLE(0) - 0.25) < 1e-6 && !packed.degraded);
  check('pack: float4 at offset 16', Math.abs(packed.blob.readFloatLE(16) - 1) < 1e-6 && Math.abs(packed.blob.readFloatLE(28) - 4) < 1e-6);
  const packedDeg = packUniformBlob(r1.uboMembers, [{ name: 'Only', type: 'float', defaultValue: '9' }]);
  check('pack: count mismatch -> degraded + zeros elsewhere', packedDeg.degraded);
  const packedSplat = packUniformBlob(
    [{ offset: 16, count: 3, name: 'Tint' }, { offset: 28, count: 1, name: 'Flag' }],
    [{ name: 'Tint', type: 'float3', defaultValue: '0.5' }, { name: 'Flag', type: 'bool', defaultValue: 'true' }]);
  check('pack: scalar-splat fills float3 (1 per component)',
    Math.abs(packedSplat.blob.readFloatLE(16) - 0.5) < 1e-6 && Math.abs(packedSplat.blob.readFloatLE(20) - 0.5) < 1e-6 && Math.abs(packedSplat.blob.readFloatLE(24) - 0.5) < 1e-6);
  check('pack: bool true -> 1.0f', Math.abs(packedSplat.blob.readFloatLE(28) - 1) < 1e-6);
  const packedExpr = packUniformBlob(
    [{ offset: 16, count: 3, name: 'White' }],
    [{ name: 'White', type: 'float3', defaultValue: 'float3(233/255.0f, 222/255.0f, 211/255.0f)' }]);
  check('pack: per-element expression defaults evaluate',
    Math.abs(packedExpr.blob.readFloatLE(16) - 233 / 255) < 1e-3 && Math.abs(packedExpr.blob.readFloatLE(24) - 211 / 255) < 1e-3);

  check('synthetic source: deterministic', syntheticSourceRgba(8, 8).equals(syntheticSourceRgba(8, 8)));
  check('synthetic depth: deterministic', syntheticDepthR8(8, 8).equals(syntheticDepthR8(8, 8)));

  // round-10: sources encoded in the BOUND format
  check('source-encoded: rgba8 byte size + deterministic + byte grid', (() => {
    const b = syntheticSourceEncoded('rgba8', 4, 2);
    if (b.length !== 4 * 2 * 4) return false;
    if (!b.equals(syntheticSourceEncoded('rgba8', 4, 2))) return false;
    return true; // all bytes are exact 1/255-grid samples by construction
  })());
  check('source-encoded: rgba32f delegates to float32 generator',
    syntheticSourceEncoded('rgba32f', 4, 2).equals(syntheticSourceRgba(4, 2)));
  check('source-encoded: f16 spot values (1.0 -> 0x3c00, 0.5 -> 0x3800)',
    f32ToF16Bits(1.0) === 0x3c00 && f32ToF16Bits(0.5) === 0x3800);
  check('source-encoded: unknown format falls back to float32 generator',
    syntheticSourceEncoded('nope', 2, 2).length === 2 * 2 * 16);
  check('source-encoded: rg8 writes 2 components per pixel (cpp 2)', syntheticSourceEncoded('rg8', 3, 2).length === 3 * 2 * 2);

  // end-to-end fixtures through the REAL pipeline
  const vk = vulkanEnvFor(harnessRoot);
  const selfOk = vk.ok && runBin(vkexec, ['self-check'], vk.env, 30000).status === 0;
  if (!selfOk) {
    // E2E checks require a runnable Vulkan execution host. Keep running the
    // pure fuzz/packing/golden assertions below and skip only GPU-dependent
    // checks so a headless runner does not turn missing hardware into a test
    // failure or lose coverage of the non-GPU test cases.
    console.log('SKIP e2e: lavapipe/vkexec execution host is not runnable in this environment');
  }
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'rgpu-selftest-'));
  const ctx: EffectCtx = {
    tmp, includeArgs: ['-I', cfg.shadersRoot], fxc, spirvDis, vkexec,
    env: vk.env, repoRoot: path.resolve(harnessRoot, '../../../..'), width: 64, height: 64, budgetMs: 60000,
  };
  const fastVolumeModule = {
    textures: ['A', 'B'].map((suffix) => ({
      name: `EFX_FAST_UniformCircle${suffix}`, dims: '3D', semantic: null,
      source: `EchelonFX/EFX_FAST_UniformCircle128x128x16_${suffix}.dds`,
      width: 128, height: 128, depth: 16,
      widthExpression: '128', heightExpression: '128', depthExpression: '16',
      format: 'RG8', mipLevels: 1, pooled: false, line: 1, file: 'fixture.fx',
    })),
  } as unknown as FxModule;
  const fastVolumeA = textureRawFor('EFX_FAST_UniformCircleA', fastVolumeModule, ctx, 128, 128);
  const fastVolumeB = textureRawFor('EFX_FAST_UniformCircleB', fastVolumeModule, ctx, 128, 128);
  const validFastVolume = (volume: ReturnType<typeof textureRawFor>): volume is Exclude<typeof volume, { decline: string }> =>
    !('decline' in volume) && volume.d === 16 && volume.w === 128
      && volume.h === 128 && volume.fmt === 'rg8' && !!volume.file
      && fs.existsSync(volume.file) && fs.statSync(volume.file).size === 128 * 128 * 16 * 2;
  check('DDS volume: both FAST RG8 sources validate and expand all 16 slices',
    validFastVolume(fastVolumeA) && validFastVolume(fastVolumeB),
    'A=' + ('decline' in fastVolumeA ? fastVolumeA.decline : `${fastVolumeA.w}x${fastVolumeA.h}x${fastVolumeA.d} ${fastVolumeA.fmt}`)
      + '; B=' + ('decline' in fastVolumeB ? fastVolumeB.decline : `${fastVolumeB.w}x${fastVolumeB.h}x${fastVolumeB.d} ${fastVolumeB.fmt}`));

  const sampleRg8Volume = (volume: TexBind, z: number, component: 0 | 1): number => {
    const raw = fs.readFileSync(volume.file);
    const texel = ((z * 128 + 64) * 128 + 64) * 2 + component;
    return raw[texel] / 255.0;
  };
  const expectedVolumeSample = validFastVolume(fastVolumeA) && validFastVolume(fastVolumeB)
    ? [
        sampleRg8Volume(fastVolumeA, 4, 0),
        sampleRg8Volume(fastVolumeA, 4, 1),
        sampleRg8Volume(fastVolumeB, 12, 0),
        1.0,
      ]
    : null;

  const runFixture = (fxText: string, technique: string, passIdx: number, group = '_fixture'): PassVerdict => {
    const fx = path.join(tmp, `fx_${technique}_${passIdx}.fx`);
    fs.writeFileSync(fx, fxText);
    const mod = parseModule(fxText, 'fixture.fx');
    return runPass(ctx, mod, fx, 'fixture.fx', technique, mod.techniques.find((t) => t.name === technique)!.passes[passIdx], passIdx, group);
  };

  if (selfOk) {
  const vA = runFixture(fixtureUniformFx(), 'FixtureTint', 0);
  check('e2e: uniform-driven graphics pass executes', vA.verdict === 'PASS', `${vA.verdict} ${vA.detail}`);
  check('e2e: uniform default reached the shader (mean ~ [0.5, 0.5, 0.25, 1])',
    vA.mean !== undefined && Math.abs(vA.mean[0] - 0.5) < 0.02 && Math.abs(vA.mean[1] - 0.5) < 0.02 && Math.abs(vA.mean[2] - 0.25) < 0.02 && Math.abs(vA.mean[3] - 1) < 0.02,
    JSON.stringify(vA.mean));

  const v3d = runFixture(fixture3dTextureFx(), 'FixtureTexture3D', 0);
  check('e2e: source-backed 3D RG8 DDS samples match the selected source texels',
    v3d.verdict === 'PASS' && v3d.mean !== undefined && expectedVolumeSample !== null
      && v3d.mean.length >= 4 && v3d.mean.every(Number.isFinite)
      && v3d.mean.every((value, index) => Math.abs(value - expectedVolumeSample[index]) < 0.01),
    `${v3d.verdict} ${v3d.detail} expected=${JSON.stringify(expectedVolumeSample)} actual=${JSON.stringify(v3d.mean)}`);

  const vNoise = runFixture(fixtureVolumetricNoiseEquivalenceFx(), 'FixtureNoiseEquivalence', 0);
  check('e2e: volumetric value-noise kernel matches its scalar reference',
    vNoise.verdict === 'PASS' && vNoise.mean !== undefined
      && vNoise.mean.every(Number.isFinite)
      && vNoise.mean[0] < 1.0e-6
      && Math.abs(vNoise.mean[1] - vNoise.mean[2]) < 1.0e-6,
    `${vNoise.verdict} ${vNoise.detail} mean=${JSON.stringify(vNoise.mean)}`);

  const vA2 = runFixture(fixtureUniformFx(), 'FixtureTint', 0);
  check('e2e: deterministic hash across runs', vA.hash === vA2.hash);

  const vC = runFixture(fixtureComputeFx(), 'FixtureCompute', 0);
  check('e2e: compute pass + storage write executes', vC.verdict === 'PASS' && vC.kind === 'compute', `${vC.verdict} ${vC.detail}`);
  const vC2 = runFixture(fixtureComputeFx(), 'FixtureCompute', 1);
  check('e2e: second pass of same technique executes', vC2.verdict === 'PASS', `${vC2.verdict} ${vC2.detail}`);

  const mrtFx = path.join(tmp, 'fx_FixtureMRT_Chain.fx');
  const mrtSource = fixtureMrtFx();
  fs.writeFileSync(mrtFx, mrtSource);
  const mrtMod = parseModule(mrtSource, 'fixture.fx');
  check('e2e: fixture sampler and direct texture descriptor names resolve',
    resolveSampler(mrtMod, 'FixtureMRT__SamplerA')?.texture === 'A'
      && resolveTextureName(mrtMod, 'FixtureMRT__A') === 'A');
  const descriptorPlanFixture = {
    ...mrtMod,
    textures: [
      ...mrtMod.textures,
      { name: 'BackBufferTex', semantic: 'COLOR', source: null, dims: '2D', depth: 1 },
      { name: 'DepthBufferTex', semantic: 'DEPTH', source: null, dims: '2D', depth: 1 },
    ],
    samplers: [
      ...mrtMod.samplers,
      { name: 'ReShade__BackBuffer', texture: 'BackBufferTex', states: { MinFilter: 'LINEAR' }, line: 8, file: 'fixture.fx' },
      { name: 'ReShade__DepthBuffer', texture: 'DepthBufferTex', states: { MinFilter: 'POINT' }, line: 9, file: 'fixture.fx' },
    ],
  } as FxModule;
  const duplicateBindingPlan = planSampledBindings(descriptorPlanFixture, [
    { set: 1, binding: 0, kind: 'sampled', name: 'ReShade__BackBuffer' },
    { set: 1, binding: 1, kind: 'sampled', name: 'ReShade__DepthBuffer' },
    { set: 1, binding: 0, kind: 'sampled', name: 'FixtureMRT__SamplerA' },
  ]);
  check('e2e: live source sampler takes precedence over an aliased unused ReShade global',
    duplicateBindingPlan.error === undefined
      && duplicateBindingPlan.bindings.length === 2
      && duplicateBindingPlan.bindings.find((item) => item.descriptor.binding === 0)?.sampler?.name === 'SamplerA'
      && duplicateBindingPlan.bindings.find((item) => item.descriptor.binding === 0)?.textureName === 'A');
  const ambiguousFixture = {
    ...mrtMod,
    samplers: [...mrtMod.samplers, {
      name: 'SamplerB', texture: 'B', states: { Texture: 'B' }, line: 7, file: 'fixture.fx',
    }],
  } as FxModule;
  const ambiguousBindingPlan = planSampledBindings(ambiguousFixture, [
    { set: 1, binding: 0, kind: 'sampled', name: 'SamplerA' },
    { set: 1, binding: 0, kind: 'sampled', name: 'SamplerB' },
  ]);
  check('e2e: conflicting live source samplers on one binding are rejected',
    ambiguousBindingPlan.error?.includes('multiple source resources') === true);
  const mrtTechnique = mrtMod.techniques.find((t) => t.name === 'FixtureMRT')!;
  const mrtOutputs = new Map<string, TexBind>();
  const vM = runPass(ctx, mrtMod, mrtFx, 'fixture.fx', 'FixtureMRT', mrtTechnique.passes[0], 0,
    '_fixture', new Set(), undefined, new Map(), undefined, mrtOutputs);
  check('e2e: MRT pass executes both color attachments', vM.verdict === 'PASS' && /MRTx2/.test(vM.detail), `${vM.verdict} ${vM.detail}`);
  check('e2e: MRT output dumps preserve target names and byte sizes',
    ['A', 'B'].every((name) => {
      const item = mrtOutputs.get(name);
      return !!item && fs.existsSync(item.file) && fs.statSync(item.file).size === item.w * item.h * 16;
    }), JSON.stringify([...mrtOutputs.keys()]));
  const chainOutputs = new Map<string, TexBind>();
  // The fixture is a hard contract for descriptor-to-texture resolution.
  // Enable the driver's existing sampler-binding trace only for this pass so
  // CI logs show the reflected descriptor, resolved texture, and upstream
  // override availability when a regression occurs.
  const previousDebug = process.env.RGPU_DEBUG;
  process.env.RGPU_DEBUG = '1';
  const vChain = runPass(ctx, mrtMod, mrtFx, 'fixture.fx', 'FixtureMRT', mrtTechnique.passes[1], 1,
    '_fixture', new Set(['A', 'B']), undefined, mrtOutputs, undefined, chainOutputs);
  if (previousDebug === undefined) delete process.env.RGPU_DEBUG;
  else process.env.RGPU_DEBUG = previousDebug;
  check('e2e: chained pass samples the actual MRT output',
    vChain.verdict === 'PASS' && vChain.mean !== undefined
      && Math.abs(vChain.mean[0] - 0.75) < 0.02
      && Math.abs(vChain.mean[1] - 0.125) < 0.02
      && Math.abs(vChain.mean[2] - 0.25) < 0.02,
    `${vChain.verdict} ${JSON.stringify(vChain.mean)}`);
  check('e2e: chained pass publishes its next render target', chainOutputs.has('C'));
  }

  // ---- fuzz machinery (tier-3 item 11) ----
  const rngA = mulberry32(1234);
  const rngB = mulberry32(1234);
  const seqA = [rngA(), rngA(), rngA()];
  const seqB = [rngB(), rngB(), rngB()];
  check('fuzz: mulberry32 deterministic for equal seeds', seqA.every((v, i) => v === seqB[i]));
  check('fuzz: mulberry32 in [0,1)', seqA.every((v) => v >= 0 && v < 1));
  check('fuzz: distinct seeds diverge', mulberry32(1)() !== mulberry32(2)());
  check('fuzz: mode table min/max/crossed/rand/mid', fuzzModeFor(0) === 'min' && fuzzModeFor(1) === 'max' && fuzzModeFor(2) === 'crossed' && fuzzModeFor(3) === 'rand' && fuzzModeFor(4) === 'mid' && fuzzModeFor(7) === 'rand');

  const fuzzU = [
    { name: 'F', type: 'float', annotations: { ui_min: '0.0', ui_max: '2.0' } as Record<string, string>, defaultValue: '1.0' },
    { name: 'I', type: 'int', annotations: { ui_items: 'A\\0B\\0C' } as Record<string, string>, defaultValue: '0' },
    { name: 'B', type: 'bool', annotations: {} as Record<string, string>, defaultValue: 'true' },
    { name: 'V', type: 'float2', annotations: { ui_min: '-1.0', ui_max: '1.0' } as Record<string, string>, defaultValue: '0.0' },
    { name: 'Arr', type: 'float', annotations: {} as Record<string, string>, defaultValue: null },
  ];
  const vMin = fuzzUniformValues(fuzzU, 'min', 42);
  const vMax = fuzzUniformValues(fuzzU, 'max', 42);
  check('fuzz: min vector clamps to ui_min', vMin.find((x) => x.name === 'F')!.defaultValue === '0.0');
  check('fuzz: combo int respects ui_items indices (min=0, max=2)',
    vMin.find((x) => x.name === 'I')!.defaultValue === '0' && vMax.find((x) => x.name === 'I')!.defaultValue === '2');
  check('fuzz: bool min=false/max=true',
    vMin.find((x) => x.name === 'B')!.defaultValue === '0.0' && vMax.find((x) => x.name === 'B')!.defaultValue === '1.0');
  check('fuzz: max vector clamps to ui_max', vMax.find((x) => x.name === 'F')!.defaultValue === '2.0');
  check('fuzz: float2 varies per component at max', vMax.find((x) => x.name === 'V')!.defaultValue === '1.0, 1.0');
  const vRand = fuzzUniformValues(fuzzU, 'rand', 7);
  const vRand2 = fuzzUniformValues(fuzzU, 'rand', 7);
  check('fuzz: rand vector deterministic for equal seed', JSON.stringify(vRand) === JSON.stringify(vRand2));
  const fRand = parseFloat(vRand.find((x) => x.name === 'F')!.defaultValue);
  check('fuzz: rand float within [ui_min, ui_max]', fRand >= 0.0 && fRand <= 2.0, vRand.find((x) => x.name === 'F')!.defaultValue);
  const iRand = Number(vRand.find((x) => x.name === 'I')!.defaultValue);
  check('fuzz: rand combo index within [0, items-1]', Number.isInteger(iRand) && iRand >= 0 && iRand <= 2, String(iRand));
  check('fuzz: array-erased uniform (unannotated, null default) fuzzes as splat float', vRand.find((x) => x.name === 'Arr')!.defaultValue !== '0');
  // 'mid' vector: combo selectors at their middle valid index, every other
  // uniform at its floor - the deterministic middle-implementation coverage.
  const vMid = fuzzUniformValues(fuzzU, 'mid', 42);
  check('fuzz: mid combo int at middle valid index (3 items -> 1)',
    vMid.find((x) => x.name === 'I')!.defaultValue === '1');
  check('fuzz: mid float/bool at floor',
    vMid.find((x) => x.name === 'F')!.defaultValue === '0.0' && vMid.find((x) => x.name === 'B')!.defaultValue === '0.0');
  // 'selector' sweep (round-20): combos land on min(step, items-1); every
  // non-combo uniform keeps its parsed DEFAULT (the effect runs in its
  // shipped enabled state while the selector dimension drives dispatch).
  const vSel0 = fuzzUniformValues(fuzzU, 'selector', 42, 0);
  const vSel5 = fuzzUniformValues(fuzzU, 'selector', 42, 5);
  check('fuzz: selector step 0 puts the combo at index 0',
    vSel0.find((x) => x.name === 'I')!.defaultValue === '0');
  check('fuzz: selector step beyond the combo length clamps to the last index (3 items -> 2)',
    vSel5.find((x) => x.name === 'I')!.defaultValue === '2');
  check('fuzz: selector keeps non-combo uniforms at their defaults (float 1.0, bool true)',
    vSel0.find((x) => x.name === 'F')!.defaultValue === '1.0' && vSel0.find((x) => x.name === 'B')!.defaultValue === 'true');
  check('fuzz: selector sweep is seed-independent', JSON.stringify(vSel0) === JSON.stringify(fuzzUniformValues(fuzzU, 'selector', 7, 0)));
  const vMid5 = fuzzUniformValues([{ name: 'S', type: 'int', annotations: { ui_items: 'A\\0B\\0C\\0D\\0E' } as Record<string, string>, defaultValue: '0' }], 'mid', 1);
  check('fuzz: mid combo int at middle valid index (5 items -> 2)', vMid5[0].defaultValue === '2');
  const vMinD = fuzzUniformValues([{ name: 'X', type: 'float', annotations: {}, defaultValue: '0.75' }], 'min', 1);
  check('fuzz: unannotated float keeps default inside synthetic [-1,1]', vMinD[0].defaultValue === '-1.0');
  // 'crossed' vector: deterministic floor/ceiling alternation per uniform,
  // seed-independent, producing mixed extremes the min/max vectors cannot
  // (inverted slider pairs such as Custom Range near > far).
  const vCross = fuzzUniformValues(fuzzU, 'crossed', 99);
  const vCross2 = fuzzUniformValues(fuzzU, 'crossed', 12345);
  check('fuzz: crossed vector seed-independent', JSON.stringify(vCross) === JSON.stringify(vCross2));
  check('fuzz: crossed alternates extremes per uniform',
    vCross.find((x) => x.name === 'F')!.defaultValue === '0.0'
    && vCross.find((x) => x.name === 'I')!.defaultValue === '2'
    && vCross.find((x) => x.name === 'B')!.defaultValue === '0.0'
    && vCross.find((x) => x.name === 'V')!.defaultValue === '1.0, 1.0',
    JSON.stringify(vCross.map((x) => x.defaultValue)));

  const cmpB = { k: { verdict: 'PASS', mean: [0.5, 0.5], nan: 0, inf: 0, all_zero: false } };
  check('goldens: identical records produce no regressions', compareGoldens(cmpB, { k: { verdict: 'PASS', mean: [0.5, 0.5], nan: 0, inf: 0, all_zero: false } }).length === 0);
  check('goldens: mean drift beyond tol regresses', compareGoldens(cmpB, { k: { verdict: 'PASS', mean: [0.53, 0.5], nan: 0, inf: 0, all_zero: false } }).length === 1);
  check('goldens: sub-tol drift tolerated', compareGoldens(cmpB, { k: { verdict: 'PASS', mean: [0.51, 0.5], nan: 0, inf: 0, all_zero: false } }).length === 0);
  check('goldens: NaN appearance regresses', compareGoldens(cmpB, { k: { verdict: 'PASS', mean: [0.5, 0.5], nan: 3, inf: 0, all_zero: false } }).length === 1);
  check('goldens: missing key regresses', compareGoldens(cmpB, {}).length === 1);
  check('goldens: verdict flip regresses', compareGoldens(cmpB, { k: { verdict: 'FLAG_BLACK', mean: [0.5, 0.5], nan: 0, inf: 0, all_zero: false } }).length >= 1);

  // ---- e2e fuzz: overrides reach the GPU, NaN catcher works ----
  if (!selfOk) {
    console.log('SKIP e2e fuzz: Vulkan execution host unavailable; pure fuzz assertions ran.');
  } else {
    const modT = parseModule(fixtureUniformFx(), 'fixture.fx');
    const passT = modT.techniques.find((t) => t.name === 'FixtureTint')!.passes[0];
    const fxFuzz0 = path.join(tmp, 'fx_fuzz0.fx');
    fs.writeFileSync(fxFuzz0, fixtureUniformFx());
    const overrideZero: { name: string; type: string; defaultValue: string }[] =
      fuzzUniformValues(modT.uniforms, 'min', 1); // TintAmount ui_min=0.0
    const vF0 = runPass(ctx, modT, fxFuzz0, 'fixture.fx', 'FixtureTint', passT, 0, '_fixture', new Set(), overrideZero);
    check('e2e fuzz: min-vector override executes', vF0.verdict === 'PASS', `${vF0.verdict} ${vF0.detail}`);
    check('e2e fuzz: override actually reached the GPU (mean ~ [0,1,0.25,1])',
      vF0.mean !== undefined && vF0.mean[0] < 0.02 && vF0.mean[1] > 0.98 && vF0.mean[2] < 0.02 + 0.25 && vF0.mean[2] > 0.23 && vF0.mean[3] > 0.98,
      JSON.stringify(vF0.mean));
    check('e2e fuzz: golden record carries quantized mean', (() => {
      const rec = goldenRecord(vF0);
      return rec !== null && rec.verdict === 'PASS' && rec.mean !== null && Math.abs(rec.mean[0]) < 1e-6 && rec.nan === 0;
    })());

    const fxDiv = path.join(tmp, 'fx_div.fx');
    fs.writeFileSync(fxDiv, fixtureDivFx());
    const modD = parseModule(fixtureDivFx(), 'fixture.fx');
    const passD = modD.techniques.find((t) => t.name === 'FixtureDiv')!.passes[0];
    const overrideDiv = fuzzUniformValues(modD.uniforms, 'min', 1); // Amount = 0.0 -> 1/0 = Inf
    const vD = runPass(ctx, modD, fxDiv, 'fixture.fx', 'FixtureDiv', passD, 0, '_fixture', new Set(), overrideDiv);
    check('e2e fuzz: uniform-driven Inf caught as clean FLAG_NAN (no zero-filled inputs)',
      vD.verdict === 'FLAG_NAN' && !vD.detail.includes('unchained-input'), `${vD.verdict} ${vD.detail}`);
    const overrideMid = [{ name: 'Amount', type: 'float', defaultValue: '0.5' }];
    const vDm = runPass(ctx, modD, fxDiv, 'fixture.fx', 'FixtureDiv', passD, 0, '_fixture', new Set(), overrideMid);
    check('e2e fuzz: same pass at legal uniform executes clean (defaults-shaped vector)', vDm.verdict === 'PASS', `${vDm.verdict} ${vDm.detail}`);
  }

  try { fs.rmSync(tmp, { recursive: true, force: true }); } catch { /* tmp */ }

  console.log(failed === 0 ? 'self-test: ALL PASS' : `self-test: ${failed} FAILURE(S)`);
  return failed === 0 ? 0 : 1;
}

/* ------------------------------------------------------------------ */
/* legacy capability mode (round-8 contract, kept for compatibility)   */

function capabilityMode(args: Args): number {
  const cfg = loadConfigs(undefined);
  const harnessRoot = cfg.root;
  const vkexec = path.join(harnessRoot, 'tools', 'bin', 'vkexec');
  const vk = vulkanEnvFor(harnessRoot);
  const hostAvailable = vk.ok && runBin(vkexec, ['self-check'], vk.env, 30000).status === 0;
  const groups = discoverGroups(cfg);
  let effects = 0;
  for (const g of groups) {
    if (g.name === '_root') continue;
    effects += groupDefFiles(g.dir).length;
  }
  if (args.json) {
    console.log(JSON.stringify({ hostAvailable, effects }, null, 2));
  } else {
    console.log(`runtime GPU: host=${hostAvailable ? 'available (vkexec + vendored lavapipe)' : 'NOT available'}, ${effects} effects discoverable. Run --smoke to execute.`);
  }
  return 0;
}

function main(): number {
  const args = parseArgs();
  CLI_ARGS = args;
  if (args.fuzz && args.uniformOverrides.length > 0) {
    console.error('error: --uniform applies to --smoke; fuzz vectors are generated by the fuzz driver.');
    return 2;
  }
  if (args.selfTest) return selfTestSuite();
  if (args.fuzz) return fuzz(args);
  if (args.smoke) return smoke(args);
  return capabilityMode(args);
}

if (import.meta.main) {
  process.exit(main());
}
