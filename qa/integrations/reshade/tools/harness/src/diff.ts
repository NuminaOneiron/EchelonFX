/**
 * Visual regression engine: compares two decoded images in scene-linear light
 * for a given color pipeline, computes tolerance metrics, and emits an
 * amplified difference image artifact.
 */
import * as path from 'node:path';
import { decodeImage, encodePng } from './image.ts';
import { decodeToLinear, type ColorSpaceName } from './color.ts';
import { ensureDir } from './util.ts';
import * as fs from 'node:fs';

export interface VisualTolerance {
  pixelTolerance: number;          // per-channel linear delta that is ignored
  maxDeltaTolerance: number;       // allowed worst-case linear delta
  psnrFloor: number;               // code-value PSNR floor in dB
  percentOverToleranceLimit: number; // allowed fraction of pixels over tolerance [0..1]
  perceptualDerivativeMeanLimit?: number;
  perceptualDerivativeP99Limit?: number;
}

export interface VisualDiffResult {
  ok: boolean;
  width: number;
  height: number;
  colorSpace: ColorSpaceName;
  metrics: {
    maxDelta: number;             // worst per-channel linear delta
    meanAbsDelta: number;         // mean per-channel linear delta
    psnr: number;                 // PSNR in dB over code values (8-bit scale)
    percentOverTolerance: number; // fraction of pixels exceeding pixelTolerance
    pixelsOverTolerance: number;
    totalPixels: number;
    perceptualDerivativeMean: number;
    perceptualDerivativeP99: number;
  };
  reasons: string[];
  diffImage?: string;
}

export function compareImages(
  baselinePath: string,
  candidatePath: string,
  space: ColorSpaceName,
  tol: VisualTolerance,
  diffArtifactPath?: string,
): VisualDiffResult {
  const base = decodeImage(fs.readFileSync(baselinePath), path.basename(baselinePath));
  const cand = decodeImage(fs.readFileSync(candidatePath), path.basename(candidatePath));
  const reasons: string[] = [];

  if (base.width !== cand.width || base.height !== cand.height) {
    return {
      ok: false,
      width: base.width, height: base.height, colorSpace: space,
      metrics: { maxDelta: Infinity, meanAbsDelta: Infinity, psnr: 0, percentOverTolerance: 1, pixelsOverTolerance: base.width * base.height, totalPixels: base.width * base.height, perceptualDerivativeMean: Infinity, perceptualDerivativeP99: Infinity },
      reasons: [`image dimensions differ: baseline ${base.width}x${base.height} vs candidate ${cand.width}x${cand.height}`],
    };
  }

  const n = base.width * base.height;
  let maxDelta = 0;
  let sumDelta = 0;
  let overTolerance = 0;
  let mse = 0;
  const perceptualBins = 10001;
  const perceptualHistogram = new Uint32Array(perceptualBins);
  let perceptualSum = 0;
  const diff = new Uint8Array(base.width * base.height * 4);

  for (let i = 0; i < n; i++) {
    const o = i * 4;
    let pixelDelta = 0;
    for (let c = 0; c < 3; c++) {
      const bLin = decodeToLinear(base.data[o + c], space);
      const cLin = decodeToLinear(cand.data[o + c], space);
      const d = Math.abs(bLin - cLin);
      if (d > pixelDelta) pixelDelta = d;
      if (d > maxDelta) maxDelta = d;
      sumDelta += d;
      const codeDelta = Math.abs(base.data[o + c] - cand.data[o + c]) * 255;
      mse += codeDelta * codeDelta;
    }

    const bR = decodeToLinear(base.data[o], space);
    const bG = decodeToLinear(base.data[o + 1], space);
    const bB = decodeToLinear(base.data[o + 2], space);
    const cR = decodeToLinear(cand.data[o], space);
    const cG = decodeToLinear(cand.data[o + 1], space);
    const cB = decodeToLinear(cand.data[o + 2], space);

    const bY = 0.2126 * bR + 0.7152 * bG + 0.0722 * bB;
    const cY = 0.2126 * cR + 0.7152 * cG + 0.0722 * cB;
    const bRG = bR - bG;
    const cRG = cR - cG;
    const bBY = 0.5 * (bB + bG) - bR;
    const cBY = 0.5 * (cB + cG) - cR;
    const lumaDelta = Math.abs(bY - cY);
    const rgDelta = Math.abs(bRG - cRG);
    const byDelta = Math.abs(bBY - cBY);
    const perceptual = Math.min(1.0, Math.sqrt(lumaDelta * lumaDelta * 2.25 + rgDelta * rgDelta * 0.55 + byDelta * byDelta * 0.35));
    const perceptualBin = Math.min(perceptualBins - 1, Math.floor(perceptual * (perceptualBins - 1) + 0.5));
    perceptualHistogram[perceptualBin]++;
    perceptualSum += perceptual;

    if (pixelDelta > tol.pixelTolerance) overTolerance++;
    // alpha compared as code values (linearization of alpha is meaningless)
    const aD = Math.abs(base.data[o + 3] - cand.data[o + 3]);
    if (aD > maxDelta) maxDelta = aD;

    // heat map: amplify linear delta by 16x into an 8-bit red channel
    const heat = Math.min(255, Math.round(pixelDelta * 16 * 255));
    diff[o] = heat;
    diff[o + 1] = Math.max(0, 255 - heat);
    diff[o + 2] = Math.max(0, 255 - heat);
    diff[o + 3] = 255;
  }

  const meanAbsDelta = sumDelta / (n * 3);
  const psnr = mse === 0 ? Infinity : 10 * Math.log10((255 * 255) / (mse / (n * 3)));
  const percentOverTolerance = overTolerance / n;
  const perceptualDerivativeMean = perceptualSum / n;
  const p99Target = Math.ceil(n * 0.99);
  let perceptualP99Count = 0;
  let perceptualDerivativeP99 = 0;
  for (let bin = 0; bin < perceptualBins; bin++) {
    perceptualP99Count += perceptualHistogram[bin];
    if (perceptualP99Count >= p99Target) {
      perceptualDerivativeP99 = bin / (perceptualBins - 1);
      break;
    }
  }

  if (tol.perceptualDerivativeMeanLimit !== undefined && perceptualDerivativeMean > tol.perceptualDerivativeMeanLimit)
    reasons.push(`perceptual derivative mean ${perceptualDerivativeMean.toFixed(5)} exceeds tolerance ${tol.perceptualDerivativeMeanLimit}`);
  if (tol.perceptualDerivativeP99Limit !== undefined && perceptualDerivativeP99 > tol.perceptualDerivativeP99Limit)
    reasons.push(`perceptual derivative P99 ${perceptualDerivativeP99.toFixed(5)} exceeds tolerance ${tol.perceptualDerivativeP99Limit}`);
  if (maxDelta > tol.maxDeltaTolerance) reasons.push(`max per-channel linear delta ${maxDelta.toFixed(5)} exceeds tolerance ${tol.maxDeltaTolerance}`);
  if (percentOverTolerance > tol.percentOverToleranceLimit) reasons.push(`${overTolerance} pixels (${(percentOverTolerance * 100).toFixed(4)}%) exceed per-pixel tolerance ${tol.pixelTolerance} (limit ${(tol.percentOverToleranceLimit * 100).toFixed(4)}%)`);
  if (psnr < tol.psnrFloor) reasons.push(`PSNR ${psnr.toFixed(2)} dB below floor ${tol.psnrFloor} dB`);

  let diffImage: string | undefined;
  if (diffArtifactPath) {
    ensureDir(path.dirname(diffArtifactPath));
    fs.writeFileSync(diffArtifactPath, encodePng(base.width, base.height, diff, 4));
    diffImage = diffArtifactPath;
  }

  return {
    ok: reasons.length === 0,
    width: base.width, height: base.height, colorSpace: space,
    metrics: {
      maxDelta,
      meanAbsDelta,
      psnr: Number.isFinite(psnr) ? psnr : 999.0,
      percentOverTolerance,
      pixelsOverTolerance: overTolerance,
      totalPixels: n,
      perceptualDerivativeMean,
      perceptualDerivativeP99,
    },
    reasons,
    diffImage,
  };
}
