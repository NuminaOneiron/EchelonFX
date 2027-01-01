/**
 * Deterministic fixture generation: synthetic textures and reference images
 * used by harness self-tests and visual regression demos. Content is a pure
 * function of the code (fixed LCG seed) so fixtures are reproducible across
 * platforms and reruns.
 */
import * as fs from 'node:fs';
import * as path from 'node:path';
import { encodeBmp, encodePng, encodeTga } from './image.ts';

/** Deterministic LCG (numerical recipes constants). */
function lcg(seed: number): () => number {
  let s = seed >>> 0;
  return () => {
    s = (s * 1664525 + 1013904223) >>> 0;
    return s / 0x100000000;
  };
}

function rgbaOf(width: number, height: number, fn: (x: number, y: number, o: number) => number): Uint8Array {
  const out = new Uint8Array(width * height * 4);
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      const o = (y * width + x) * 4;
      out[o] = fn(x, y, o);
      out[o + 1] = fn(x, y, o + 1);
      out[o + 2] = fn(x, y, o + 2);
      out[o + 3] = fn(x, y, o + 3);
    }
  }
  return out;
}

export function generateFixtures(root: string): string[] {
  const written: string[] = [];
  const w = (rel: string, data: Buffer) => {
    const p = path.join(root, rel);
    fs.mkdirSync(path.dirname(p), { recursive: true });
    fs.writeFileSync(p, data);
    written.push(p);
  };

  // --- textures ---
  // 16x16 RGB LUT-ish gradient
  w('textures/lut.png', encodePng(16, 16, rgbaOf(16, 16, (x, y, o) => (o % 4 === 3 ? 255 : Math.floor((x * 16 + y) % 256))), 4));
  // 64x64 RGBA blue-noise-ish pattern
  const rnd = lcg(0x5eed1234);
  w('textures/noise.png', encodePng(64, 64, rgbaOf(64, 64, () => Math.floor(rnd() * 256)), 4));
  // 1x1
  w('textures/tiny1x1.png', encodePng(1, 1, new Uint8Array([128, 64, 32, 255]), 4));
  // BMP 32x24 RGB
  w('textures/photo.bmp', encodeBmp(32, 24, rgbaOf(32, 24, (x, y, o) => (o % 4 === 3 ? 255 : (x * 8 + y * 4) % 256)), 3));
  // TGA 32x32 RGBA
  w('textures/pattern.tga', encodeTga(32, 32, rgbaOf(32, 32, (x, y, o) => (o % 4 === 3 ? 255 : ((x ^ y) * 8) % 256)), 4));

  // --- reference images (visual regression self-tests) ---
  const ref = rgbaOf(32, 32, (x, y, o) => {
    if (o % 4 === 3) return 255;
    return Math.floor((x * 8 + (o % 4) * 60 + y * 2) % 256);
  });
  w('reference-images/ref.png', encodePng(32, 32, ref, 4));
  w('reference-images/ref_identical.png', encodePng(32, 32, ref, 4));
  const perturbed = Uint8Array.from(ref);
  // channel 0 of pixel (10, 7): +25/255 code value
  const pIdx = (7 * 32 + 10) * 4;
  perturbed[pIdx] = Math.min(255, perturbed[pIdx] + 25);
  w('reference-images/ref_perturbed.png', encodePng(32, 32, perturbed, 4));

  return written;
}
