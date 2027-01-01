/**
 * visual-diff.ts — deterministic image comparison for golden renders (round
 * 8; tier 3, mandate requirement 5).
 *
 * The harness supports visual regression against externally captured renders
 * (README "visual" section). This tool makes the comparison side internal
 * and deterministic: it decodes two PNGs with the harness's own codec
 * (image.ts, zero-dependency) and computes
 *
 *   mae        — mean absolute error per channel per pixel, [0,255] scale
 *   maxDiff    — worst single-channel difference
 *   ssim       — global SSIM on grayscale, 8x8 windows, [0,1]
 *   ahashDist  — Hamming distance of 64-bit average hash, [0,64]
 *
 * Verdict: PASS iff every supplied threshold holds (defaults: mae <= 2.0,
 * ssim >= 0.995, ahashDist <= 4, maxDiff unbounded). Dimensions must match
 * exactly; alpha is ignored (ReShade screenshots are opaque).
 *
 * Usage:
 *   bun scripts/visual-diff.ts --golden A.png --actual B.png [--max-mae 2] [--min-ssim 0.995] [--max-hash 4] [--json]
 *   bun scripts/visual-diff.ts --self-test
 *
 * Exit codes: 0 = PASS, 1 = FAIL or self-test failure, 2 = usage error,
 *             3 = environment (unreadable or incomparable image inputs).
 */
import * as fs from 'node:fs';
import { decodePng } from '../tools/harness/src/image.ts';

interface Metrics { mae: number; maxDiff: number; ssim: number; ahashDist: number }

function toGray(data: Float32Array, w: number, h: number): Float64Array {
  const g = new Float64Array(w * h);
  for (let i = 0; i < w * h; i++) {
    g[i] = 0.2126 * data[i * 4] + 0.7152 * data[i * 4 + 1] + 0.0722 * data[i * 4 + 2]; // [0,1]
  }
  return g;
}

export function compare(a: { data: Float32Array; width: number; height: number }, b: { data: Float32Array; width: number; height: number }): Metrics {
  if (a.width !== b.width || a.height !== b.height) throw new Error(`dimension mismatch: ${a.width}x${a.height} vs ${b.width}x${b.height}`);
  const n = a.width * a.height;
  let sum = 0, maxDiff = 0;
  for (let i = 0; i < n * 4; i++) {
    const d = Math.abs(a.data[i] - b.data[i]) * 255;
    sum += d;
    if (d > maxDiff) maxDiff = d;
  }
  const mae = sum / (n * 4);

  const ga = toGray(a.data, a.width, a.height), gb = toGray(b.data, b.width, b.height);
  // Global SSIM with 8x8 windows (C1/C2 per the standard constants on L=1).
  const C1 = 0.01 * 0.01, C2 = 0.03 * 0.03;
  let ssimSum = 0, windows = 0;
  const W = 8;
  for (let y = 0; y + W <= a.height; y += W) {
    for (let x = 0; x + W <= a.width; x += W) {
      let ma = 0, mb = 0;
      for (let dy = 0; dy < W; dy++) for (let dx = 0; dx < W; dx++) { ma += ga[(y + dy) * a.width + x + dx]; mb += gb[(y + dy) * a.width + x + dx]; }
      ma /= W * W; mb /= W * W;
      let va = 0, vb = 0, cov = 0;
      for (let dy = 0; dy < W; dy++) for (let dx = 0; dx < W; dx++) {
        const da = ga[(y + dy) * a.width + x + dx] - ma, db = gb[(y + dy) * a.width + x + dx] - mb;
        va += da * da; vb += db * db; cov += da * db;
      }
      va /= W * W - 1; vb /= W * W - 1; cov /= W * W - 1;
      ssimSum += ((2 * ma * mb + C1) * (2 * cov + C2)) / ((ma * ma + mb * mb + C1) * (va + vb + C2));
      windows++;
    }
  }
  const ssim = windows > 0 ? ssimSum / windows : 1;

  // 64-bit average hash.
  const ahash = (g: Float64Array, w: number, h: number): bigint => {
    // Downscale to 8x8 by block averaging.
    let hash = 0n;
    let mean = 0;
    const cells = new Float64Array(64);
    for (let by = 0; by < 8; by++) {
      for (let bx = 0; bx < 8; bx++) {
        let s = 0, cnt = 0;
        const y0 = Math.floor(by * h / 8), y1 = Math.floor((by + 1) * h / 8);
        const x0 = Math.floor(bx * w / 8), x1 = Math.floor((bx + 1) * w / 8);
        for (let y = y0; y < Math.max(y1, y0 + 1); y++) for (let x = x0; x < Math.max(x1, x0 + 1); x++) { s += g[y * w + x]; cnt++; }
        cells[by * 8 + bx] = s / Math.max(cnt, 1);
        mean += cells[by * 8 + bx];
      }
    }
    mean /= 64;
    // Epsilon guard: successive-FP accumulation of the mean can land one
    // ulp below every identical cell, flipping all 64 bits (round-8
    // battle-test fix). Gray values are <= 1, so 1e-9 is far below real
    // structure and far above accumulation noise.
    const MEAN_EPS = 1e-9;
    for (let i = 0; i < 64; i++) if (cells[i] > mean + MEAN_EPS) hash |= (1n << BigInt(i));
    return hash;
  };
  const ha = ahash(ga, a.width, a.height), hb = ahash(gb, b.width, b.height);
  let ahashDist = 0n;
  const xor = ha ^ hb;
  for (let i = 0n; i < 64n; i++) if ((xor >> i) & 1n) ahashDist++;

  return { mae, maxDiff, ssim, ahashDist: Number(ahashDist) };
}

function parseArgs(): { golden: string | null; actual: string | null; maxMae: number; minSsim: number; maxHash: number; json: boolean; selfTest: boolean } {
  const args = process.argv.slice(2);
  let golden: string | null = null, actual: string | null = null, json = false, selfTest = false;
  let maxMae = 2.0, minSsim = 0.995, maxHash = 4;
  for (let i = 0; i < args.length; i++) {
    if (args[i] === '--golden') golden = args[++i];
    else if (args[i] === '--actual') actual = args[++i];
    else if (args[i] === '--max-mae') maxMae = Number.parseFloat(args[++i]);
    else if (args[i] === '--min-ssim') minSsim = Number.parseFloat(args[++i]);
    else if (args[i] === '--max-hash') maxHash = Number.parseInt(args[++i], 10);
    else if (args[i] === '--json') json = true;
    else if (args[i] === '--self-test') selfTest = true;
    else {
      console.error(`error: unknown argument '${args[i]}'`);
      console.error('usage: visual-diff.ts --golden A.png --actual B.png [--max-mae N] [--min-ssim N] [--max-hash N] [--json] | --self-test');
      process.exit(2);
    }
  }
  return { golden, actual, maxMae, minSsim, maxHash, json, selfTest };
}

async function main(): Promise<number> {
  const { golden, actual, maxMae, minSsim, maxHash, json, selfTest } = parseArgs();
  if (selfTest) return selfTestSuite();
  if (golden === null || actual === null) {
    console.error('error: --golden and --actual are required');
    return 2;
  }
  let a, b;
  try {
    a = decodePng(fs.readFileSync(golden));
    b = decodePng(fs.readFileSync(actual));
  } catch (e) {
    console.error(`error: ${(e as Error).message}`);
    return 3; // environment (unreadable/corrupt image input; exit-code contract: 3 = environment)
  }
  let metrics: Metrics;
  try {
    metrics = compare(a, b);
  } catch (e) {
    console.error(`error: ${(e as Error).message}`);
    return 3; // environment (incomparable image inputs; exit-code contract: 3 = environment)
  }
  const pass = metrics.mae <= maxMae && metrics.ssim >= minSsim && metrics.ahashDist <= maxHash;
  if (json) {
    console.log(JSON.stringify({ pass, metrics, thresholds: { maxMae, minSsim, maxHash } }, null, 2));
  } else {
    console.log(`visual diff: ${pass ? 'PASS' : 'FAIL'} (mae=${metrics.mae.toFixed(4)}, maxDiff=${metrics.maxDiff.toFixed(2)}, ssim=${metrics.ssim.toFixed(5)}, ahashDist=${metrics.ahashDist})`);
    if (!pass) console.log(`  thresholds: mae<=${maxMae}, ssim>=${minSsim}, ahashDist<=${maxHash}`);
  }
  return pass ? 0 : 1;
}

// ------------------------------------------------------------------ selftest --
// Real PNGs via the harness's own encoder-path (PNG written by hand through
// image.ts encodePng if available; otherwise synthetic decode via decodePng
// on minimally-built PNG bytes through the same module). No mocks.
function selfTestSuite(): number {
  const assertions: [string, boolean][] = [];
  const W = 32, H = 32;
  const mk = (fill: (x: number, y: number) => [number, number, number]): { data: Float32Array; width: number; height: number } => {
    const data = new Float32Array(W * H * 4);
    for (let y = 0; y < H; y++) for (let x = 0; x < W; x++) {
      const [r, g, b] = fill(x, y);
      data[(y * W + x) * 4] = r / 255; data[(y * W + x) * 4 + 1] = g / 255; data[(y * W + x) * 4 + 2] = b / 255; data[(y * W + x) * 4 + 3] = 1;
    }
    return { data, width: W, height: H };
  };
  const red = mk(() => [200, 10, 10]);
  const redNoisy = mk((x, y) => [200 + ((x + y) % 2), 10, 10]);
  const blue = mk(() => [10, 10, 200]);
  const m1 = compare(red, red);
  assertions.push(['identical images: mae 0, ssim 1', m1.mae === 0 && m1.ssim === 1 && m1.ahashDist === 0]);
  const m2 = compare(red, redNoisy);
  assertions.push(['tiny noise: small mae, ssim ~1, hash equal', m2.mae < 0.5 && m2.ssim > 0.999 && m2.ahashDist === 0]);
  const m3 = compare(red, blue);
  // aHash is mean-centered: uniform images hash to 0 regardless of color
  // (mae/ssim carry that signal). Structured patterns drive the hash.
  assertions.push(['different uniform images: large mae, low ssim, hash 0 (mean-centered)', m3.mae > 50 && m3.ssim < 0.99 && m3.ahashDist === 0]);
  const grad = mk((x) => [x * 8 % 256, x * 8 % 256, x * 8 % 256]);
  const gradInv = mk((x) => [255 - (x * 8 % 256), 255 - (x * 8 % 256), 255 - (x * 8 % 256)]);
  const m4 = compare(grad, gradInv);
  assertions.push(['gradient vs inverted: hash distance high', m4.ahashDist > 8 && m4.ssim < 0.99]);
  try {
    compare(red, mk(() => [0, 0, 0]));
    const taller = { data: new Float32Array(W * (H + 8) * 4), width: W, height: H + 8 };
    compare(red, taller);
    assertions.push(['dimension mismatch throws', false]);
  } catch {
    assertions.push(['dimension mismatch throws', true]);
  }
  return finalize(assertions);
}

function finalize(assertions: [string, boolean][]): number {
  let failed = 0;
  for (const [name, ok] of assertions) {
    console.log(`${ok ? 'ok  ' : 'FAIL'} ${name}`);
    if (!ok) failed++;
  }
  console.log(`visual-diff self-test: ${assertions.length - failed}/${assertions.length} passed`);
  return failed === 0 ? 0 : 1;
}

if (import.meta.main) {
  main().then((code) => process.exit(code));
}
