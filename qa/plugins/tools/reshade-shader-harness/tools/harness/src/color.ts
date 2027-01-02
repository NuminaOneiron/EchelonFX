/**
 * Color pipeline math for sRGB, scRGB and Hybrid Log-Gamma (HLG, BT.2100).
 *
 * Used by the visual regression engine (comparisons happen in scene-linear
 * light) and by harness self-tests (round-trip anchors). All transfer
 * functions follow the published ITU/R standards:
 *
 *   sRGB EOTF (IEC 61966-2-1), sRGB inverse OETF,
 *   HLG OETF and inverse OETF (ITU-R BT.2100, System gamma = 1.2 at 1000 nits
 *   is NOT applied -- comparisons use scene linear light, the same convention
 *   ReShade's HLG back buffer handling uses when shaders convert to linear).
 *
 * scRGB (IEC 61966-2-2) shares sRGB/BT.709 primaries with a linear transfer
 * and extended range (values outside [0,1] are legal; FP16 encoding).
 */

export type ColorSpaceName = 'srgb' | 'scrgb' | 'hlg';

/** sRGB electro-optical transfer (non-linear code value -> linear light). */
export function srgbToLinear(v: number): number {
  const c = v <= 0.04045 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4);
  return c;
}

/** sRGB inverse EOTF (linear light -> non-linear code value). */
export function linearToSrgb(v: number): number {
  const l = v <= 0.0031308 ? v * 12.92 : 1.055 * Math.pow(v, 1 / 2.4) - 0.055;
  return l;
}

// HLG constants (ITU-R BT.2100)
const HLG_A = 0.17883277;
const HLG_B = 0.28466892; // 1 - 4a
const HLG_C = 0.55991073; // 0.5 - a * ln(4a)

/** HLG inverse OETF (HLG code value -> scene linear signal), BT.2100. */
export function hlgToLinear(v: number): number {
  // The HLG OETF is defined for 0 <= E <= 1; negative inputs mirror (as
  // extended-range HLG does) to keep comparisons of out-of-range pixels sane.
  if (v < 0) return -hlgToLinear(-v);
  if (v <= 0.5) {
    return (v * v) / 3.0;
  }
  return (Math.exp((v - HLG_C) / HLG_A) + HLG_B) / 12.0;
}

/** HLG OETF (scene linear signal -> HLG code value), BT.2100. */
export function linearToHlg(v: number): number {
  if (v < 0) return -linearToHlg(-v);
  if (v <= 1 / 12) {
    return Math.sqrt(3.0 * v);
  }
  return HLG_A * Math.log(12.0 * v - HLG_B) + HLG_C;
}

/** Decode a code value to scene-linear light for the given color space. */
export function decodeToLinear(v: number, space: ColorSpaceName): number {
  switch (space) {
    case 'srgb': return srgbToLinear(v);
    case 'scrgb': return v; // linear by definition
    case 'hlg': return hlgToLinear(v);
  }
}
