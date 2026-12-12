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

EchelonFX | Highlight Core

Shared depth-edge sampling and highlight/shaft shaping consumed by Adaptive
Lens and Virtual Lights.

===============================================================================*/
#pragma once
#include "EchelonFX_Common.fxh"

// ---------------------------------------------------------------------------
// Shared Shaft Highlight core (the EFX_Highlight_ family). Consolidated here
// from the two effects that owned identical copies of the same math:
//   - EchelonFX_AdaptiveLens.fx ("Shaft Highlights" in the Lens Flare group:
//     EFX_AL_ShaftClarity / Spread / Thickness / Scattering / Occlusion /
//     Gloss / Depth Bias / Depth Falloff)
//   - EchelonFX_VirtualLights.fx (the per-light "Highlights" controls in each
//     Virtual Light N: Lighting subgroup; formerly the global "Virtual Lights:
//     Shaft Highlights" section)
// Both effects previously ran a verbatim-identical pipeline: a 4-tap cross-
// Sobel on the linearized depth (the depth-discontinuity edge detection), a
// two-form occluder-edge shaping (hard saturate(edgeMag*20) ramp, or a
// smoothstep feather when the scattering slider is engaged), a 4x-maximum
// edge boost on the resolved light field, the depth bias/falloff suppression
// smoothstep that concentrates the boost near the camera, and the luminance
// weighting that rides the boost on the field's own light (with the 35% floor
// that keeps faint streaks alive). The implementations differed only in their
// caller-specific wrappers (AdaptiveLens' starburst response swing and its
// flare-only Shaft Near Depth Floor ghosting gate; VirtualLights' pooled
// edge fetch and its scene-luminescence response gate), which stay at the
// call sites - the shared functions below carry the math both effects must
// agree on.
//
// The refined core exposes the highlight's governing parameters as
// independent controls, so a single shared implementation spans the physical
// models the two consumers simulate:
//   - Spread:      the detection kernel radius (how far the cross-Sobel
//                  reaches around the pixel).
//   - Thickness:   the band dilation (a second, wider cross max'd into the
//                  magnitude, so the highlight band extends outward from the
//                  occluder silhouette without softening the detection - the
//                  sub-surface-scatter band width).
//   - Scattering:  the ramp feather (the smoothstep transition that softens
//                  the shaped edge into the surrounding field).
//   - Occlusion:   the side selection (+1: the highlight concentrates on the
//                  occluder's own rim - the sub-surface-scatter / rim-light
//                  read; -1: on the background side - the bounced-light /
//                  light-wrap read; 0.5 neutral: both sides, the default
//                  both-sides band).
//   - Gloss:       the energy concentration (a bounded exponent on the shaped
//                  edge: tight glossy specular beads at 1, the neutral
//                  linear concentration at 0.5, a broad diffuse bounce at 0).
//   - Bloom:       the secondary glow lobe (a far-ring depth probe shaped
//                  into a wide, soft, low-energy band AROUND the main
//                  highlight - the highlight's light bouncing off the
//                  surface and illuminating its surroundings).
//   - Blur:        the spatial softening (a diagonal ring averaged into the
//                  detection magnitude, so the highlight band widens and
//                  diffuses like light scattered through a frosted medium -
//                  the sub-surface diffusion read, independent of the ramp
//                  feather [Scattering] and the band width [Thickness]).
//
// DEPENDENCIES: the family is pure math over caller-supplied data plus the
// shared depth sampler (EFX_SampleDepth) and luma (EFX_Luma) above - no
// engine data, no auxiliary textures, SM3-safe arithmetic (no bitwise shifts,
// no derivatives, no pow with a potentially negative base), no loops.
//
// ADDITIVE-CA ANALOGY: just as Adaptive Lens' per-feature CA Visibility
// sliders ADD a feature-local chromatic delta on top of the centralized
// Chromatic Aberration implementation (never replacing it), these highlight
// helpers produce an ADDITIVE edge boost on top of the caller's resolved
// light field - the caller's own strength gates decide whether the boost
// exists at all, and the base field always passes through unchanged at the
// default 0 (the factor returns exactly 1.0).
// ---------------------------------------------------------------------------

// One edge observation: the depth-discontinuity magnitude together with the
// occlusion-side sign (+1: the pixel lies on the NEAR, occluder side of the
// silhouette - smaller linearized depth than its neighborhood; -1: the FAR,
// background side; 0: flat / undecided) and the far-ring probe magnitude
// (the Bloom lobe's evidence - 0 while the Bloom control is 0). The side
// sign feeds the shared BoostFactor's Occlusion side selection.
struct EFX_Highlight_EdgeSample
{
    float magnitude;      // the cross-Sobel depth-discontinuity magnitude
    float occluderSide;   // +1 occluder (near) side, -1 background (far) side, 0 flat
    float bloomMagnitude; // the far-ring probe magnitude (the Bloom lobe's evidence)
};

// The refined edge sampler: the 4-tap cross-Sobel on the linearized depth
// (the maximum depth delta to the 4 axial neighbors) at the Spread-scaled
// radius, plus the Thickness dilation and the occlusion-side sign.
//
// uv:           the pixel's UV (the kernel center).
// centerDepth:  the pixel's OWN linearized depth - callers that already hold
//               a hoisted depth fetch (Adaptive Lens' composite, Virtual
//               Lights' main pass) pass it in so the center tap is free.
// spread:       the caller's Spread control, saturate()d here: 0 keeps the
//               verbatim 1-pixel cross kernel, 1.0 triples the kernel radius
//               (the SSS-like outward bleed around the occluder silhouette).
//               Both consumers saturate the slider before use (Adaptive Lens'
//               slider spans 0-2 but saturates at 1; Virtual Lights' spans
//               0-1), so the shared form saturates too and the effective
//               kernel range is identical everywhere.
// thickness:    the caller's Thickness control, saturate()d here: 0 keeps
//               the verbatim single cross (bit-identical - the dilation
//               fetches never execute); 1.0 samples a second cross at up to
//               3x the base radius and max's it into the magnitude, so the
//               full-strength highlight band extends to the dilation radius
//               while the base cross keeps the crisp detection. The 4
//               dilation fetches are gated on thickness > 0 (uniform-
//               coherent), so the neutral setting costs nothing.
// blur:         the caller's Blur control (the spatial softening),
//               saturate()d here: 0 keeps the axial-max detection
//               (bit-identical - the diagonal fetches never execute); above
//               0 a diagonal ring at up to 3x the base radius is averaged
//               with the axial deltas (the 8-neighbor isotropic mean), so
//               the detection magnitude softens and widens - the highlight
//               band diffuses like light scattered through a frosted medium.
//               Independent of Scattering (the intensity-domain ramp
//               feather) and Thickness (the full-strength band dilation).
//               The 4 diagonal fetches are gated on blur > 0 (uniform-
//               coherent), so the neutral setting costs nothing. The blur
//               never touches the occlusion-side verdict (the side stays
//               derived from the base cross only).
// bloom:        the caller's Bloom control (the secondary glow lobe's
//               reach), saturate()d here: 0 keeps bloomMagnitude at exactly 0
//               (bit-identical - the far-ring fetches never execute); 1.0
//               probes a third cross at up to 5x the base radius and returns
//               its magnitude in bloomMagnitude for the shared BoostFactor's
//               Bloom lobe (the wide, soft glow AROUND the highlight band -
//               the highlight's bounced light illuminating the surface near
//               the silhouette). The probe is NOT folded into the main
//               magnitude, so the main band's detection stays crisp
//               regardless of the bloom reach.
EFX_Highlight_EdgeSample EFX_Highlight_SampleEdge(float2 uv, float centerDepth,
                                                  float spread, float thickness,
                                                  float blur = 0.0, float bloom = 0.0)
{
    EFX_Highlight_EdgeSample s;
    const float2 px = ReShade::PixelSize * (1.0 + saturate(spread) * 2.0);
    const float depthL = EFX_SampleDepth(uv - float2(px.x, 0.0));
    const float depthR = EFX_SampleDepth(uv + float2(px.x, 0.0));
    const float depthT = EFX_SampleDepth(uv - float2(0.0, px.y));
    const float depthB = EFX_SampleDepth(uv + float2(0.0, px.y));
    const float dAxL = abs(centerDepth - depthL);
    const float dAxR = abs(depthR - centerDepth);
    const float dAxT = abs(centerDepth - depthT);
    const float dAxB = abs(depthB - centerDepth);
    s.magnitude = max(max(dAxL, dAxR), max(dAxT, dAxB));
    // The occlusion-side verdict: the center's depth against the neighborhood
    // average (a small epsilon keeps flat interiors at exactly 0, where the
    // magnitude is 0 anyway). The sign is derived from the BASE cross only -
    // the dilation, blur and bloom rings below widen the band, they must not
    // smear the side.
    const float neighborAvg = (depthL + depthR + depthT + depthB) * 0.25;
    s.occluderSide = (neighborAvg > centerDepth + 1.0e-5) ? 1.0
                   : ((neighborAvg < centerDepth - 1.0e-5) ? -1.0 : 0.0);
    // The Thickness dilation: a second cross at the dilated radius, max'd
    // into the magnitude. A pixel within the dilation radius of a silhouette
    // still sees the depth discontinuity, so the shaped highlight band
    // extends outward by up to 3x while the base cross keeps the detection
    // sharp - the sub-surface-scatter band width, independent of the
    // detection reach (Spread) and the ramp feather (Scattering).
    if (thickness > 0.0)
    {
        const float2 px2 = px * (1.0 + saturate(thickness) * 2.0);
        const float dL2 = EFX_SampleDepth(uv - float2(px2.x, 0.0));
        const float dR2 = EFX_SampleDepth(uv + float2(px2.x, 0.0));
        const float dT2 = EFX_SampleDepth(uv - float2(0.0, px2.y));
        const float dB2 = EFX_SampleDepth(uv + float2(0.0, px2.y));
        s.magnitude = max(s.magnitude,
                          max(max(abs(centerDepth - dL2), abs(dR2 - centerDepth)),
                              max(abs(centerDepth - dT2), abs(dB2 - centerDepth))));
    }
    // The Blur softening: the diagonal ring at the widened radius averaged
    // with the axial deltas - the 8-neighbor isotropic mean of the edge
    // response. A straight silhouette keeps ~62% of its peak magnitude at
    // full blur while pixels farther from the edge start seeing it through
    // the diagonal probes, so the band reads as diffused rather than
    // dilated: the peak softens and the extent widens (a box blur of the
    // magnitude field). Applied AFTER the dilation so the blurred response
    // covers the full detection (base cross + thickness ring).
    if (blur > 0.0)
    {
        const float2 pxb = px * (1.0 + saturate(blur) * 2.0);
        const float dDL = EFX_SampleDepth(uv - pxb);
        const float dDR = EFX_SampleDepth(uv + pxb);
        const float dDT = EFX_SampleDepth(uv - float2(pxb.x, -pxb.y));
        const float dDB = EFX_SampleDepth(uv + float2(pxb.x, -pxb.y));
        const float diagSum = abs(centerDepth - dDL) + abs(dDR - centerDepth)
                            + abs(centerDepth - dDT) + abs(dDB - centerDepth);
        const float axialSum = dAxL + dAxR + dAxT + dAxB;
        s.magnitude = lerp(s.magnitude, (axialSum + diagSum) * 0.125, saturate(blur));
    }
    // The Bloom far-ring probe: a third cross at up to 5x the base radius,
    // reported SEPARATELY (never folded into the main magnitude). The Boost
    // Factor's Bloom lobe shapes this into the wide, soft, low-energy glow
    // around the highlight band - the bounced-light read (the highlight's
    // light illuminating the surface around the silhouette).
    s.bloomMagnitude = 0.0;
    if (bloom > 0.0)
    {
        const float2 px2 = px * (1.0 + saturate(bloom) * 4.0);
        const float dL2 = EFX_SampleDepth(uv - float2(px2.x, 0.0));
        const float dR2 = EFX_SampleDepth(uv + float2(px2.x, 0.0));
        const float dT2 = EFX_SampleDepth(uv - float2(0.0, px2.y));
        const float dB2 = EFX_SampleDepth(uv + float2(0.0, px2.y));
        s.bloomMagnitude = max(max(abs(centerDepth - dL2), abs(dR2 - centerDepth)),
                               max(abs(centerDepth - dT2), abs(dB2 - centerDepth)));
    }
    return s;
}

// The plain depth-discontinuity edge magnitude (the default form): the
// cross-Sobel max at the Spread-scaled radius with no dilation and no side
// sign. Kept as the thin wrapper the adaptive-sampling complexity evidence
// (Virtual Lights' march-budget policy) and other magnitude-only consumers
// use.
float EFX_Highlight_EdgeMagnitude(float2 uv, float centerDepth, float spread)
{
    return EFX_Highlight_SampleEdge(uv, centerDepth, spread, 0.0).magnitude;
}

// The silhouette edge boost factor: shapes the edge magnitude into the
// occluder-edge mask, builds the 4x-maximum boost, applies the depth
// bias/falloff suppression, and returns the MULTIPLIER the caller applies to
// its resolved light field (1.0 = no boost - the verbatim pass-through, so a
// caller can multiply unconditionally).
//
// edgeMagnitude:  the shared cross-Sobel magnitude from
//                 EFX_Highlight_EdgeMagnitude (or a caller-pooled equivalent:
//                 the evidence source is the caller's choice, the shaping is
//                 shared).
// fieldLuma:      the caller's resolved light field's own luminance (EFX_Luma
//                 of the field the boost will multiply). The edge portion
//                 rides this luminance - weighted lerp(0.35, 1, luma x 4) -
//                 so the boost concentrates where the field actually carries
//                 light and never invents highlights over a dark base; the
//                 35% floor keeps faint streaks alive (both consumers'
//                 default form, verbatim).
// strength:       the caller's Highlights/Clarity control, saturate()d: 0
//                 returns exactly 1.0 (bit-identical no-boost); 1.0 boosts up
//                 to 4x at the strongest detected edges (1 + edge x 3).
// scattering:     the caller's Scattering control, saturate()d: 0 keeps the
//                 hard saturate(edgeMag x 20) ramp; above 0 the smoothstep
//                 feather (0.05 + scattering x 0.20 transition) softens the
//                 highlight into the surrounding field.
// depthBias:      the depth where the suppression begins (normalized
//                 linearized depth, saturate()d): the boost rides at full
//                 strength up to this depth.
// depthFalloff:   the span of the suppression measured from the bias (a
//                 smoothstep from bias to bias + falloff, floored at 0.01 so
//                 the smoothstep is never degenerate).
// pixelDepth:     the pixel's own linearized depth (the suppression's
//                 coordinate).
// responseGate:   the caller's resolved light-response gate in [0,1]. This is
//                 the SCENE-LUMINESCENCE LINKAGE: the highlight
//                 depends on the light that produces it, exactly like the
//                 Adaptive Lens highlights depend on the flare sprite (no
//                 sprite / no shaft intensity there means no highlights; a
//                 closed luminance gate here means no highlight edge-boost).
//                 Adaptive Lens passes 1.0 - its dependency is structural (the
//                 shaft helper early-returns before the sprite contributes
//                 nothing, so the boost never runs without its light).
//                 Virtual Lights passes each light's own resolved luminance
//                 response (the EFX_VCore_ BrightnessGate -> luminescence
//                 blend -> HG phase chain that also scales the light's
//                 contribution weight): when the scene-luminescence system
//                 reports the light contributes nothing, the edge-boost
//                 vanishes with it. 1.0 is the ungated default.
// boostModulation: optional caller-side modulation of the assembled boost
//                 (default 1.0 = none). Adaptive Lens feeds its Shaft
//                 Response's bounded starburst swing here so the around-
//                 occluder streaks breathe with the flare's animations; the
//                 factor below clamps the portion at 0 (the max(edge-1, 0)
//                 form), so a modulation below 1.0 reduces and never inverts
//                 the boost. Virtual Lights keeps the default.
// occluderSide:   the pixel's occlusion-side sign from
//                 EFX_Highlight_SampleEdge (+1 near/occluder side, -1 far/
//                 background side, 0 flat; default 0). Consumed by the
//                 occlusion side selection below.
// occlusion:      the caller's Occlusion control (default 0.5 = the neutral
//                 both-sides band, bit-identical to the default form).
//                 1.0 concentrates the highlight on the occluder's own rim
//                 (the sub-surface-scatter / rim-light read); 0.0 moves it
//                 to the background side of the silhouette (the bounced-
//                 light / light-wrap read); intermediate values blend
//                 continuously between the three regimes. The Bloom lobe
//                 below follows the same side selection, so the secondary
//                 glow lands coherently with the main band.
// gloss:          the caller's Gloss control (default 0.5 = the neutral
//                 linear energy concentration, bit-identical). 1.0 tightens
//                 the concentration with a bounded exponent of 4 (tight,
//                 glossy specular beads at the strongest edges); 0.0
//                 broadens it with an exponent of 0.25 (the wide, diffuse
//                 bounce wash).
// bloomMagnitude: the far-ring probe magnitude from
//                 EFX_Highlight_SampleEdge's bloom probe (default 0). Pure
//                 evidence - the shaping below is shared.
// bloom:          the caller's Bloom control (default 0 = no bloom lobe,
//                 bit-identical). Above 0 the far-ring evidence is shaped
//                 into a wide, soft secondary band (a smoothstep feather
//                 over a wide transition) added to the edge portion at half
//                 the main band's energy ceiling (up to +1.5x at strength 1
//                 versus the main band's +3x), gated by the same occlusion
//                 side selection, the same depth suppression, the same
//                 luminance weighting and the same response gate - the
//                 highlight's bounced light glowing around the main band
//                 without ever outshining it.
float EFX_Highlight_BoostFactor(float edgeMagnitude, float fieldLuma, float strength,
                                float scattering, float depthBias, float depthFalloff,
                                float pixelDepth, float responseGate,
                                float boostModulation = 1.0,
                                float occluderSide = 0.0, float occlusion = 0.5,
                                float gloss = 0.5,
                                float bloomMagnitude = 0.0, float bloom = 0.0,
                                float brightnessThreshold = 0.0)
{
    const float s = saturate(strength);
    const float bl = saturate(bloom);
    if (s <= 0.0 || (edgeMagnitude <= 0.0 && (bl <= 0.0 || bloomMagnitude <= 0.0)))
        return 1.0;
    // The occluder-edge shaping (the two default forms, verbatim).
    const float sc = saturate(scattering);
    float occluderEdge = (sc > 0.0)
        ? smoothstep(0.0, 0.05 + sc * 0.20, edgeMagnitude)
        : saturate(edgeMagnitude * 20.0);
    // The occlusion side selection: the near-side and far-side gates are
    // saturate(0.5 +/- 0.5 x side), and the control blends from the neutral
    // both-sides band (0.5, where both lerps carry a zero factor and the
    // gate is exactly 1 - bit-identical, no branch needed) toward either
    // gate across its half of the slider. At the poles exactly one side of
    // the silhouette keeps the highlight: the occluder's rim at 1.0 (the
    // sub-surface-scatter / rim-light model) or the background's wrap at
    // 0.0 (the bounced-light model). A flat verdict (side 0) halves the
    // shaped edge only while the control leaves its neutral midpoint - flat
    // pixels carry no magnitude, so the visible result is unchanged.
    const float occ = saturate(occlusion);
    const float nearGate = saturate(0.5 + 0.5 * occluderSide);
    const float farGate  = saturate(0.5 - 0.5 * occluderSide);
    float sideGate = lerp(1.0, nearGate, max(occ - 0.5, 0.0) * 2.0);
    sideGate = lerp(sideGate, farGate, max(0.5 - occ, 0.0) * 2.0);
    occluderEdge *= sideGate;
    // The gloss concentration: a bounded exponent on the shaped edge (0.25
    // at Gloss 0 through 4 at Gloss 1; exactly 1 at the 0.5 default, where
    // the pow is skipped entirely - bit-identical to the neutral linear
    // concentration). The base is clamped non-negative so the pow never
    // sees a negative base.
    const float glossExp = exp2(lerp(-2.0, 2.0, saturate(gloss)));
    if (glossExp != 1.0)
        occluderEdge = pow(max(occluderEdge, 0.0), glossExp);
    if (occluderEdge <= 0.0 && !(bl > 0.0 && bloomMagnitude > 0.0))
        return 1.0;
    // The edge boost on the resolved field: at strength 1 the boost
    // multiplies the field by up to 4x at the strongest edges, so the
    // around-object streaks dominate over the diffuse glow.
    float edgeBoost = 1.0 + s * occluderEdge * 3.0;
    // The depth bias/falloff pair: the suppression is a smoothstep from
    // (bias) to (bias + falloff) so the around-occluder streaks concentrate
    // near the camera (highlights ride at full strength up to the bias depth
    // and fade to zero across exactly the falloff span beyond it).
    const float bias = saturate(depthBias);
    const float span = max(depthFalloff, 0.01);
    // At bias 1.0 (the slider maximum) both edges would collapse to 1.0 -
    // the undefined smoothstep form (0/0 -> NaN at the far plane, e.g. the
    // sky). Every depth lies at or below that bias, so the gate is 0 there.
    const float depthGate = (bias >= 1.0) ? 0.0 : smoothstep(bias, min(bias + span, 1.0), pixelDepth);
    edgeBoost = lerp(edgeBoost, 1.0, depthGate);
    // The caller's optional modulation (Adaptive Lens' starburst swing).
    edgeBoost *= boostModulation;
    // The boost rides the field's own luminance presence (a 35% floor keeps
    // faint streaks alive) and the caller's resolved light-response gate
    // (the scene-luminescence linkage above). The max() keeps a modulation
    // that dips the boost below the 1.0 base from inverting the field.
    float edgePortion = max(edgeBoost - 1.0, 0.0);
    // The Bloom lobe (the secondary glow around the highlight band): the
    // far-ring evidence shaped into a wide, soft feather, landing on the
    // SAME occlusion side as the main band (the side selection above),
    // suppressed by the SAME depth gate, and riding the SAME modulation -
    // so the glow breathes with the main band instead of fighting it. The
    // energy ceiling is half the main band's (1.5 versus 3.0 at strength 1),
    // so the bounced-light glow surrounds the highlight without ever
    // outshining it. Skipped entirely at Bloom 0 (uniform-coherent - the
    // zero default adds no arithmetic).
    if (bl > 0.0 && bloomMagnitude > 0.0)
    {
        float bloomEdge = smoothstep(0.0, 0.02 + bl * 0.10, bloomMagnitude);
        bloomEdge *= sideGate;
        bloomEdge *= (1.0 - depthGate);
        edgePortion += s * bl * bloomEdge * 1.5 * max(boostModulation, 0.0);
    }
    edgePortion *= lerp(0.35, 1.0, saturate(fieldLuma * 4.0));
    // The threshold qualifies the resolved highlight field, not the source
    // frame or the base illumination. Zero is an exact bypass; a soft ramp
    // avoids popping as a pixel crosses the qualification boundary.
    const float threshold = saturate(brightnessThreshold);
    if (threshold > 0.0)
        edgePortion *= smoothstep(threshold, 1.0, saturate(fieldLuma));
    edgePortion *= saturate(responseGate);
    return 1.0 + edgePortion;
}
