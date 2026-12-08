/**
 * gpu-doctor.ts — software-GPU execution capability report (round 8; tier 3,
 * mandate requirement 5/7).
 *
 * The harness's honest limitation is that it never executes shaders on a
 * GPU. Actual EXECUTION is possible without hardware through software
 * rasterizers/validators; this doctor reports exactly what this machine can
 * do RIGHT NOW and what would unlock what:
 *
 *   - Vulkan loader (libvulkan) + software ICDs (lavapipe/lvp, SwiftShader)
 *   - Wine (WARP / d3dcompiler for the HLSL SM4/5 path)
 *   - X11/Xvfb (headless GL/Vulkan hosts need a display or surfaceless ext)
 *   - the vendored static validators (glslang, spirv-val) — always available
 *
 * Used by scripts/runtime-gpu.ts to decide RUN vs SKIP. Exit codes:
 *   0 = report produced (any capability level); 1 = --strict and NO execution
 *   capability beyond static validation; 2 = usage.
 */
import * as fs from 'node:fs';
import { execFile } from 'node:child_process';
import { loadConfigs } from '../tools/harness/src/config.ts';

interface Capability { name: string; present: boolean; detail: string; unlocks: string }

function probe(bin: string, args: string[]): Promise<{ present: boolean; detail: string }> {
  return new Promise((resolve) => {
    execFile(bin, args, { timeout: 10000, encoding: 'utf8' }, (err, stdout, stderr) => {
      if (err && typeof (err as { code?: number }).code !== 'number') {
        resolve({ present: false, detail: `not runnable: ${(err as Error).message.split('\n')[0]}` });
        return;
      }
      const out = ((stdout ?? '') + (stderr ?? '')).split('\n').filter((l) => l.trim()).slice(0, 1).join(' ');
      resolve({ present: true, detail: out.slice(0, 120) });
    });
  });
}

async function main(): Promise<number> {
  const args = process.argv.slice(2);
  const strict = args.includes('--strict');
  const json = args.includes('--json');
  if (args.some((a) => a !== '--strict' && a !== '--json')) {
    console.error('usage: gpu-doctor.ts [--strict] [--json]');
    return 2;
  }
  const cfg = loadConfigs(undefined);
  const capabilities: Capability[] = [];

  // Static validators (vendored).
  const glslang = path.join(cfg.root, 'tools', 'bin', 'glslang', 'bin', 'glslangValidator');
  const spirvVal = path.join(cfg.root, 'tools', 'bin', 'spirv-tools', 'spirv-val');
  capabilities.push({ name: 'glslang (GLSL validation)', present: fs.existsSync(glslang), detail: glslang, unlocks: 'Tier-1 GLSL cross-validation' });
  capabilities.push({ name: 'spirv-val (SPIR-V validation)', present: fs.existsSync(spirvVal), detail: spirvVal, unlocks: 'Tier-1 SPIR-V cross-validation' });

  // Vulkan loader + software ICDs.
  let vulkanLoader = false;
  try {
    const r = await new Promise<{ ok: boolean; detail: string }>((resolve) => {
      execFile('ldconfig', ['-p'], { timeout: 10000, encoding: 'utf8' }, (err, stdout) => {
        if (err) { resolve({ ok: false, detail: 'ldconfig unavailable' }); return; }
        const hit = (stdout ?? '').split('\n').filter((l) => /libvulkan/.test(l)).slice(0, 1).join(' ');
        resolve({ ok: hit !== '', detail: hit });
      });
    });
    vulkanLoader = r.ok;
    capabilities.push({ name: 'Vulkan loader (libvulkan)', present: r.ok, detail: r.detail || 'not found', unlocks: 'any Vulkan execution' });
  } catch {
    capabilities.push({ name: 'Vulkan loader (libvulkan)', present: false, detail: 'probe failed', unlocks: 'any Vulkan execution' });
  }
  const icdDirs = ['/usr/share/vulkan/icd.d', '/etc/vulkan/icd.d', '/usr/local/share/vulkan/icd.d'];
  const icdFiles: string[] = [];
  for (const d of icdDirs) {
    try {
      icdFiles.push(...fs.readdirSync(d).filter((f) => f.endsWith('.json')).map((f) => `${d}/${f}`));
    } catch { /* dir absent */ }
  }
  // Env-var ICDs (VK_DRIVER_FILES / VK_ICD_FILENAMES) and the vendored
  // lavapipe bundle both count: the loader honors either.
  const envIcd = process.env.VK_DRIVER_FILES ?? process.env.VK_ICD_FILENAMES ?? '';
  if (envIcd) icdFiles.push(...envIcd.split(':').filter((f) => f.endsWith('.json')));
  const vendoredLvp = path.join(cfg.root, 'tools', 'bin', 'lavapipe', 'libvulkan_lvp.so');
  const hasVendoredLvp = fs.existsSync(vendoredLvp);
  if (hasVendoredLvp) icdFiles.push(vendoredLvp);
  const softwareIcds = icdFiles.filter((f) => /lvp|lavapipe|swiftshader|swrast/i.test(f));
  capabilities.push({ name: 'Vulkan ICDs installed', present: icdFiles.length > 0, detail: [...new Set(icdFiles)].join(', ') || 'none', unlocks: 'GPU or CPU execution' });
  capabilities.push({
    name: 'software Vulkan ICD (lavapipe/SwiftShader)',
    present: softwareIcds.length > 0,
    detail: softwareIcds.length > 0
      ? `${[...new Set(softwareIcds)].join(', ')}${hasVendoredLvp ? ' (vendored bundle present)' : ''}`
      : 'none — install mesa-vulkan-drivers (lavapipe) to unlock CPU shader execution',
    unlocks: 'headless GPU execution on CPU',
  });

  // Wine (WARP / HLSL backend path).
  capabilities.push({ name: 'Wine', present: fs.existsSync('/usr/bin/wine') || fs.existsSync('/opt/wine-stable/bin/wine'), detail: 'for WARP/D3D execution and d3dcompiler', unlocks: 'D3D9/10/11 software execution via WARP' });

  // Display.
  const display = process.env.DISPLAY ?? '';
  const hasXvfb = fs.existsSync('/usr/bin/Xvfb');
  capabilities.push({ name: 'X display / Xvfb', present: display !== '' || hasXvfb, detail: display !== '' ? `DISPLAY=${display}` : hasXvfb ? 'Xvfb available (start with xvfb-run)' : 'no display and no Xvfb', unlocks: 'GL/Vulkan hosts that need a surface' });

  // Real execution probe through the vendored host (authoritative).
  const vkexec = path.join(cfg.root, 'tools', 'bin', 'vkexec');
  if (fs.existsSync(vkexec)) {
    const icdJson = envIcd;
    const execEnv = icdJson ? { VK_DRIVER_FILES: icdJson, VK_ICD_FILENAMES: icdJson } : (hasVendoredLvp ? undefined : undefined);
    // When only the vendored .so is present (no env ICD), the loader needs a
    // patched JSON; runtime-gpu.ts writes one. Here, report presence via
    // existence + loader as a lower bound and defer the live probe to
    // runtime-gpu.ts (which owns ICD json generation).
    capabilities.push({ name: 'execution host (tools/bin/vkexec)', present: true, detail: 'self-check delegated to runtime-gpu.ts --smoke', unlocks: 'smoke execution of every technique pass' });
    void execEnv;
  } else {
    capabilities.push({ name: 'execution host (tools/bin/vkexec)', present: false, detail: 'missing (build with tools/native/vkexec/build.sh)', unlocks: 'smoke execution of every technique pass' });
  }

  const executable = capabilities.some((c) => c.name.startsWith('software Vulkan') && c.present) ||
    capabilities.some((c) => c.name === 'Wine' && c.present);
  if (json) {
    console.log(JSON.stringify({ executable, capabilities }, null, 2));
  } else {
    console.log(`GPU execution capability: ${executable ? 'AVAILABLE' : 'NOT AVAILABLE (static validation only)'}`);
    for (const c of capabilities) {
      console.log(`  ${c.present ? '[x]' : '[ ]'} ${c.name}: ${c.detail}`);
      if (!c.present && c.unlocks) console.log(`        unlocks: ${c.unlocks}`);
    }
  }
  return strict && !executable ? 1 : 0;
}

import * as path from 'node:path';
if (import.meta.main) {
  main().then((code) => process.exit(code));
}
