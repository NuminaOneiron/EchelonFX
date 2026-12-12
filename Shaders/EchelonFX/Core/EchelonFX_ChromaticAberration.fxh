/*===============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \ | '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_\___/|_|\___/|_| |_|_|   /_/\_\

MIT License

Copyright (c) 2026 Numina Oneiron

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

===============================================================================

EchelonFX | Chromatic Aberration

The six shared chromatic-aberration styles and the displaced-source wrappers.

===============================================================================*/
#pragma once
#include "EchelonFX_Common.fxh"

// Shared chromatic-aberration contract (part of the per-effect "Chromatic
// Aberration" UI group). mode: 0 None (default; zero additional cost),
// 1 RGB Shift (radial per-channel translate), 2 Radial Zoom (per-channel scale
// about the screen center), 3 Spectral Dispersion (7-wavelength prism-style
// dispersion with a Cauchy-equation wavelength-dependent offset and CIE-
// palette RGB weighting - the actual optical-prism behavior, vs. mode 4's
// stylized 8-tap hue fringe; self-contained, does not read the shared lens
// parameter, the modes 1-2 precedent), 4 Spectral Fringe (8-tap energy-
// normalized wavelength sweep along the radial direction), 5 Lens Profile
// (aspect-corrected radial displacement with radius^power falloff and the
// red/blue amplitudes hardcoded to 1.0/1.0 - the lens shape parameters are now
// fixed physical constants, no longer read from control texel 3).
// plainSource is the caller's already-fetched un-displaced back-buffer sample
// at uv (EFX_SampleColor(uv).rgb). The displaced-source modes keep their green
// tap at exactly uv, which is the same texel plainSource was fetched from, so
// the green channel reuses plainSource instead of re-fetching it (bit-identical
// output, one back-buffer fetch saved whenever the fringe is active).
// spread (default 1.0) multiplies the radial displacement in every mode -
// higher values widen the fringe area, lower values tighten it. Applies to
// every CA mode (RGB Shift, Radial Zoom, Spectral Fringe, Lens Profile,
// Spectral Dispersion).
// The `lens` and `scattering` parameters are retained in the signature for
// backward compatibility with existing callers but are DEPRECATED NO-OPS:
// the lens shape is now hardcoded (red=1.0, blue=1.0, power=1.0 + s*3.0) and
// the Gaussian scatter blur was removed (the displaced-source fetches now do
// a direct tex2Dlod back-buffer sample at the displaced UV). All sampling is
// tex2Dlod-based so the helper stays free of implicit derivatives and remains
// legal inside varying-iteration loops (see the EFX_SampleColor note above).
// Map the ranked UI order to the original CA implementation IDs.
int EFX_CA_ResolveImplementation(int selected)
{
    switch (selected)
    {
        case 0: return 0; // None
        case 1: return 1; // RGB Shift
        case 2: return 2; // Radial Zoom
        case 3: return 5; // Lens Profile
        case 4: return 3; // Spectral Dispersion
        case 5: return 4; // Spectral Fringe
        default: return selected;
    }
}

float3 EFX_CA_SourceEx(sampler2D sourceTex, float2 uv, int mode, float strength, float3 lens, float3 plainSource,
                       float spread = 1.0, float scattering = 0.0)
{
    mode = EFX_CA_ResolveImplementation(mode);
    float2 fromCenter = uv - 0.5;
    float s = saturate(strength);
    float sp = max(spread, 0.0);
    // None: bail before any mode branch so we skip the redundant 8-fetch
    // Spectral Fringe default path (mode 0 produces bit-identical output
    // to plainSource but wasted GPU cycles fetching displaced back-buffer
    // taps that all collapse back to uv at zero displacement).
    if (mode <= 0) return plainSource;
    if (mode == 1)
    {
        float2 d = fromCenter * s * 0.05 * sp;
        float3 c;
        c.r = tex2Dlod(sourceTex, float4(EFX_ClampUV(uv + d), 0.0, 0.0))[0];
        c.g = plainSource.g;
        c.b = tex2Dlod(sourceTex, float4(EFX_ClampUV(uv - d), 0.0, 0.0))[2];
        return c;
    }
    if (mode == 2)
    {
        float3 c;
        c.r = tex2Dlod(sourceTex, float4(EFX_ClampUV((fromCenter * (1.0 + s * 0.04 * sp)) + 0.5), 0.0, 0.0))[0];
        c.g = plainSource.g;
        c.b = tex2Dlod(sourceTex, float4(EFX_ClampUV((fromCenter * (1.0 - s * 0.04 * sp)) + 0.5), 0.0, 0.0))[2];
        return c;
    }
    if (mode == 5)
    {
        // Lens Profile: aspect-corrected radial displacement with a power-law
        // falloff and symmetric red/blue amplitudes hardcoded to 1.0 (classic
        // radial lens-distortion methodology). The raw UV offset spans BUFFER_WIDTH
        // pixels in x but only BUFFER_HEIGHT in y, so the offset is mapped into
        // isotropic pixel space first (x scaled by the aspect ratio) and the
        // displaced coordinates are mapped back, which keeps the fringe
        // circular on any display shape instead of stretching it wide. The
        // displacement grows as radius^power (the physical radial model; the
        // linear modes 1-2 displace proportionally), is calibrated to 4% of
        // the corner radius at full strength. The `lens` parameter (red
        // amplitude, blue amplitude, radial power) is now DEPRECATED: the
        // amplitudes are hardcoded to 1.0 (symmetric lens) and the radial
        // power is derived from strength as `1.0 + s * 3.0` so it spans 1.0
        // (proportional, at strength 0) to 4.0 (aggressive corner
        // concentration, at strength 1) - the former Lens Radial Power slider
        // is retired and the framework publishes a stub sentinel into control
        // texel 3 .z. `spread` multiplies the radial magnitude
        // (widening/tightening the fringe). The `scattering` parameter is
        // also a deprecated no-op (the displaced red/blue samples now do a
        // direct back-buffer fetch instead of a Gaussian scatter blur).
        float2 toPixels = float2((float)BUFFER_HEIGHT / (float)BUFFER_WIDTH, 1.0);
        float2 cc = fromCenter * toPixels;
        float r = length(cc);
        float2 dir = cc * rcp(max(r, EFX_EPSILON));
        float corner = 0.5 * sqrt(toPixels.x * toPixels.x + 1.0);
        float rN = saturate(r / max(corner, EFX_EPSILON)); // 0 at center .. 1 at the display corner
        // The radial power is merged into strength: at s=0 the displacement is
        // linear (power 1, the modes 1-2 form); at s=1 the displacement is
        // radius^4 (aggressive corner concentration). The 1.0 floor keeps
        // pow(rN, power) well-defined at the screen center (rN = 0).
        float power = 1.0 + s * 3.0;
        float mag = corner * 0.04 * s * pow(max(rN, 0.0), power) * sp;
        float2 d = dir * mag / toPixels; // back to UV space
        float3 c;
        c.r = tex2Dlod(sourceTex, float4(EFX_ClampUV(uv + d * 1.0), 0.0, 0.0))[0];
        c.g = plainSource.g;
        c.b = tex2Dlod(sourceTex, float4(EFX_ClampUV(uv - d * 1.0), 0.0, 0.0))[2];
        return c;
    }
    if (mode == 3)
    {
        // Spectral Dispersion: a per-wavelength prism-style dispersion (the
        // actual optical-prism behavior, vs. mode 4's stylized 8-tap hue
        // fringe). Samples N=7 wavelengths across the visible spectrum
        // (~400-700nm); each is displaced along the radial direction by a
        // Cauchy-equation-like amount (n(lambda) - 1 proportional to
        // 1/lambda^2, so shorter wavelengths refract more - the physical
        // prism spread that puts violet on the outside of the fringe and red
        // on the inside) and weighted by a precomputed visible-spectrum
        // palette (the wavelength's color as the eye sees it). The
        // accumulated result is normalized per channel by each channel's
        // summed weight so a flat field reproduces itself exactly (energy-
        // neutral, the same contract as mode 4 - no warm/cool cast on
        // uniform regions). Self-contained: does not read the shared lens
        // parameter (the modes 1-2 precedent; the lens shape stays a
        // mode-5-only description). Calibrated to ~6% of the corner radius
        // at full strength (visual parity with mode 5's lens profile when
        // the styles are toggled). `spread` multiplies the base radial
        // magnitude. The multi-wavelength averaging is itself a diffusion
        // mechanism so the per-wavelength samples stay sharp to preserve
        // the spectral structure (no additional diffusion pass).
        static const int EFX_CA_SPECTRAL_N = 7;
        static const float3 EFX_CA_Spectrum[EFX_CA_SPECTRAL_N] = {
            float3(0.60, 0.00, 1.00),  // 400 nm violet
            float3(0.00, 0.10, 1.00),  // 450 nm blue
            float3(0.00, 0.65, 1.00),  // 500 nm cyan
            float3(0.00, 1.00, 0.20),  // 550 nm green
            float3(1.00, 1.00, 0.00),  // 600 nm yellow
            float3(1.00, 0.40, 0.00),  // 650 nm orange
            float3(1.00, 0.00, 0.00),  // 700 nm red
        };
        // Cauchy-equation dispersion coefficient per wavelength: n(lambda)-1
        // proportional to 1/lambda^2 (the Sellmeier/Cauchy first-order form).
        // The table carries the raw 1/lambda^2 shape (1.55/0.81 ~ (550/400)^2);
        // the absolute scale is absorbed by the 0.06 corner-radius calibration
        // below, so no entry is normalized to 1.0. Shorter
        // wavelengths (violet/blue) bend more, longer wavelengths (red) bend
        // less - the physical prism ordering.
        static const float EFX_CA_Cauchy[EFX_CA_SPECTRAL_N] = {
            1.55,  // 400 nm
            1.22,  // 450 nm
            0.99,  // 500 nm
            0.81,  // 550 nm
            0.68,  // 600 nm
            0.58,  // 650 nm
            0.51,  // 700 nm
        };
        float2 toPixels = float2((float)BUFFER_HEIGHT / (float)BUFFER_WIDTH, 1.0);
        float2 cc = fromCenter * toPixels;
        float r = length(cc);
        float2 dir = cc * rcp(max(r, EFX_EPSILON));
        float corner = 0.5 * sqrt(toPixels.x * toPixels.x + 1.0);
        float rN = saturate(r / max(corner, EFX_EPSILON));
        float baseMag = corner * 0.06 * s * rN * sp;
        float3 accum = 0.0;
        float3 weightSum = 0.0;
        [unroll] for (int i = 0; i < EFX_CA_SPECTRAL_N; ++i)
        {
            float2 sampleUV = EFX_ClampUV(uv + dir * (baseMag * EFX_CA_Cauchy[i]) / toPixels);
            float3 sampleRGB = tex2Dlod(sourceTex, float4(sampleUV, 0.0, 0.0)).rgb;
            accum += sampleRGB * EFX_CA_Spectrum[i];
            weightSum += EFX_CA_Spectrum[i];
        }
        return accum / max(weightSum, EFX_EPSILON.xxx);
    }
    // mode 4: Spectral Fringe. Fixed 8-tap sweep with hue weights; the result
    // is normalized per channel by each channel's summed weight, so a flat
    // field reproduces itself exactly (the former single-scalar mean of the
    // three channel sums left unequal per-channel totals - the tap grid
    // double-weights the red end of the sweep - and rendered every uniform
    // region with a (1.2, 0.9, 0.9) gain: a visible warm cast that contradicted
    // the energy-neutral contract). `spread` widens the sweep direction's
    // magnitude; the multi-wavelength averaging is itself a diffusion
    // mechanism so no additional diffusion pass is applied.
    float2 direction = fromCenter * (s * 0.06 * sp);
    float3 accum = 0.0;
    float3 weightSum = 0.0;
    [unroll] for (int i = 0; i < 8; ++i)
    {
        float t = (float)i / 7.0;
        float3 hue = saturate(abs(frac(t + float3(0.0, 2.0 / 3.0, 1.0 / 3.0)) * 6.0 - 3.0) - 1.0);
        float2 sampleUV = EFX_ClampUV(uv + direction * (t - 0.5));
        accum += tex2Dlod(sourceTex, float4(sampleUV, 0.0, 0.0)).rgb * hue;
        weightSum += hue;
    }
    return accum / max(weightSum, EFX_EPSILON.xxx);
}

// Lens-fringe delta for the composite: zero (bit-identical output) when the CA
// selector is None or strength is zero, otherwise the displaced-source error
// signal that the composite adds inside the effect region. plainSource is the
// already-fetched un-displaced source sample, so the helper adds no extra tap
// beyond the CA sampling itself - the displaced-source modes reuse it for
// their center (green) channel instead of re-fetching the same texel.
// `spread` forwards to EFX_CA_Source (default 1.0 keeps the prior calibrated
// displacement for existing callers). The `lens` and `scattering` parameters
// are retained for backward compatibility but are DEPRECATED NO-OPS:
// EFX_CA_Source ignores them entirely (the lens shape is hardcoded and the
// scatter blur was removed).
// Back-buffer wrapper of the shared CA source: the canonical form every
// composite consumes (the displaced-source contract fetches the live back
// buffer). EFX_CA_SourceEx is the identical implementation parameterized on
// the source sampler, so a consumer can run the true per-mode math against
// its own buffer (the Adaptive Lens flare-sprite pass precedent) and every
// CA implementation stays visually distinct everywhere.
float3 EFX_CA_Source(float2 uv, int mode, float strength, float3 lens, float3 plainSource,
                     float spread = 1.0, float scattering = 0.0)
{
    return EFX_CA_SourceEx(ReShade::BackBuffer, uv, mode, strength, lens, plainSource, spread, scattering);
}

float3 EFX_CA_Fringe(float3 plainSource, float2 uv, int mode, float strength, float3 lens,
                     float spread = 1.0, float scattering = 0.0)
{
    if (mode <= 0 || strength <= 0.0) return float3(0.0, 0.0, 0.0);
    return EFX_CA_Source(uv, mode, strength, lens, plainSource, spread, scattering) - plainSource;
}
