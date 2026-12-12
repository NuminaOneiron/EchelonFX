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

EchelonFX | Ray-Tracing Spatial

Optional View / World / Screen positioning math for volumetric fields and
persistent screen anchors. Import only in effects that expose the shared
positioning-space controls.

===============================================================================*/



#pragma once
#include "EchelonFX_RayTracing.fxh"

#ifndef EFX_RAYTRACING_SPATIAL_FXH_INCLUDED
#define EFX_RAYTRACING_SPATIAL_FXH_INCLUDED

//
// The centralized positioning contract shared by every effect that places a
// pattern or an anchor in the scene: one selection across the three spaces
// (View / World / Screen) whose semantics, units and safe degradations are
// defined HERE, so the effects can never drift apart. Virtual Lights selects
// the space per light anchor (its "Position Space" combos) and Volumetric
// Dust selects it for its whole noise field (its "Positioning Space" combo);
// both consume the components below. Built directly on the view-space
// reconstruction contract above (EFX_RT_TangentPair / EFX_RT_ViewPos /
// EFX_RT_ViewToUV) - the shared FOV aspect correction IS the positioning
// family's lateral mapping, so one Camera Field of View drives every
// consumer of every space.
//
// THE THREE SPACES (units and semantics, identical to the Virtual Lights
// "Position Space" tooltip contract):
//
//   0  View Space (Camera-Relative) - the default everywhere. X/Y are
//      NDC-like in the aspect-corrected view frustum (-1 = left/bottom,
//      +1 = right/top) and reconstruct to true view space through the FOV
//      tangent pair at the per-step depth; a volumetric field sampled in
//      view space carries true depth parallax and translates with the
//      camera.
//   1  World Space (Motion-Anchored) - view-space reconstruction PLUS the
//      camera-motion compensation below, so the pattern appears anchored to
//      the world instead of sliding with the camera. Two integration forms,
//      chosen by the consumer's nature:
//        - Continuous per-pixel fields (volumetric noise) integrate
//          INSTANTANEOUSLY through EFX_Spatial_WorldOffset: the published
//          motion vector already carries the full inter-frame camera
//          displacement, so per-pixel fields need no accumulator - a
//          temporal accumulator would double-compensate. No extra pass.
//        - Discrete persistent anchors (Virtual Lights' per-light screen
//          positions) integrate through a 3x1 ping-pong anchor texture with
//          EFX_Spatial_IntegrateAnchor (the bounded accumulator step): an
//          anchor must PERSIST across frames, so its offset accumulates in
//          state the effect owns (the Virtual Lights pattern).
//   2  Screen Space (Display-Fixed) - X/Y map directly onto the display
//      (X spans the full width, Y spans the full height TOP TO BOTTOM - the
//      +1 edge is the BOTTOM of the screen) and the pattern never reacts to
//      camera movement. For volumetric marches the lateral axes resolve at
//      a fixed depth (EFX_Spatial_MarchPosition uses the march reach) so
//      the field hangs on the display while the depth axis still carries
//      the volumetric dimension.
//
// SAFE DEGRADATION (never corruption): every motion-consuming component
// below gates on the caller's motionValid flag, and the caller composes that
// flag from the canonical motion contract (EchelonFX_Motion.fxh):
//   EFX_Motion_IsValid(sample)            - the explicit per-pixel validity
//                                           flag (A = 1.0 exactly = trusted)
//   && EFX_Motion_Published(frameCount)   - the frame-tag AND epoch-tag
//                                           freshness check (temporally
//                                           stable publication: the frame
//                                           tag alone re-matches every 2047
//                                           frames; the epoch term
//                                           invalidates a publication left
//                                           behind when the provider
//                                           stopped running).
// When either check fails, the compensation collapses to zero and the
// consumer falls back to pure View Space behavior.
//
// TEMPORAL STABILITY refinements baked into EFX_Spatial_WorldOffset (each
// documented at its constant below): the sub-pixel ease-in over pixel-
// quantized motion estimates, and the far-field parallax damping that
// attenuates the depth-proportional amplification where estimation error
// would read as smear.
//
// All arithmetic is SM3-safe (no bitwise shifts, no derivatives), tex2Dlod
// only where anything is fetched (nothing is - the family is pure math over
// caller-supplied data), and every space selector accepts out-of-range
// values by degrading to View Space (hand-edited presets never corrupt).
// ===========================================================================

// Far-field parallax damping of the world-anchored compensation, per unit
// of sample depth. The compensation magnitude is depth-proportional (the
// correct parallax for a world-anchored pattern), but the motion vector was
// measured at the receiver's surface, not at each march depth: at far depths
// the amplification magnifies the estimation error, where it reads as smear
// through the volume. The damping attenuates the far field gently toward
// the view-space behavior (at 0.02/unit: -2% at depth 1, -17% at 10, -39% at
// 32) while the near/mid field - where the dust's visible structure lives -
// keeps the full anchoring.
static const float EFX_SPATIAL_FAR_PARALLAX_DAMP = 0.02;

// Sub-pixel ease-in of the world-anchored compensation, in pixels of
// measured motion. Block-matching estimators quantify at pixel resolution:
// sub-pixel camera motion publishes 0-or-1-pixel steps that flicker across
// the frame, and the depth-proportional compensation amplifies that
// quantization flicker into visible pattern jitter. The smoothstep ramp
// eases the anchoring in over the first pixel of measured motion, turning
// the quantization flicker into a smooth glide (the same small-motion
// dead-zone discipline temporal accumulators apply to their history
// weights).
static const float EFX_SPATIAL_SUBPIXEL_RAMP_PX = 1.0;

// The world-anchored camera-motion compensation for continuous per-pixel
// fields (volumetric noise, EFX_Spatial_MarchPosition's World Space term).
//
// The published motion vector (EchelonFX_Motion.fxh) tells how much the
// camera moved in screen space at this pixel this frame; scaling by the
// tangent pair and the sample depth gives the view-space equivalent of that
// displacement, and the NEGATIVE sign counter-shifts the noise sample
// position so the pattern appears anchored to the world. The y sign flips
// because uv.y grows downward while view-space +y grows upward.
//
// motionUV:     the published current-to-previous UV displacement (0 when
//               untrusted).
// motionValid:  the composed trust verdict (see the subsystem header:
//               EFX_Motion_IsValid && EFX_Motion_Published(frameCount)).
// stepDepth:    the view-space depth of the sample position (the
//               compensation scales with it - the parallax of a world-fixed
//               point at that depth).
// tanV, tanH:   the shared FOV tangent pair (EFX_RT_TangentPair).
// response:     the consumer's Camera Movement Response control in [0,1]
//               (1 = full anchoring, 0 = pure view space; the per-element
//               or per-anchor scaling rides here, applied once).
float3 EFX_Spatial_WorldOffset(float2 motionUV, bool motionValid,
                               float stepDepth, float tanV, float tanH,
                               float response)
{
    [flatten] if (!motionValid || response <= 0.0)
        return 0.0.xxx;
    // Sub-pixel smooth anchoring: ease the compensation in over the first
    // pixel of measured motion (see EFX_SPATIAL_SUBPIXEL_RAMP_PX).
    const float motionPx = length(motionUV * float2(BUFFER_WIDTH, BUFFER_HEIGHT));
    const float ramp = smoothstep(0.0, EFX_SPATIAL_SUBPIXEL_RAMP_PX, motionPx);
    // Depth-weighted parallax attenuation: damp the depth-proportional
    // amplification in the far field (see EFX_SPATIAL_FAR_PARALLAX_DAMP).
    const float damp = rcp(1.0 + max(stepDepth, 0.0) * EFX_SPATIAL_FAR_PARALLAX_DAMP);
    const float g = saturate(response) * ramp * damp;
    float3 offset;
    offset.x = -motionUV.x * 2.0 * tanH * stepDepth * g;
    offset.y =  motionUV.y * 2.0 * tanV * stepDepth * g;
    offset.z = 0.0;
    return offset;
}

// The march-step sample position under the three positioning spaces (the
// per-step contract of volumetric marches; Virtual Lights' anchors use
// EFX_Spatial_ScreenAnchor below instead).
//
// space:        0 View (per-step view-space reconstruction), 1 World (the
//               reconstruction plus the caller's motion-compensation offset
//               from EFX_Spatial_WorldOffset), 2 Screen (display-fixed).
//               Any other value degrades to View Space (hand-edited presets
//               never corrupt).
// uv:           the pixel's UV (the reconstruction origin).
// stepDepth:    the march step's depth (drives the z axis in every space
//               and the lateral axes in View/World).
// marchDistance: the march's reach - the fixed lateral depth of the Screen
//               Space mapping (the field's lateral span matches the
//               View Space pattern at the march's end, but stays constant
//               along the ray: no depth parallax, no camera reaction).
// worldOffset:  the caller's resolved motion-compensation offset
//               (EFX_Spatial_WorldOffset); consumed in World Space only.
// tanV, tanH:   the shared FOV tangent pair.
float3 EFX_Spatial_MarchPosition(int space, float2 uv, float stepDepth,
                                 float marchDistance, float3 worldOffset,
                                 float tanV, float tanH)
{
    // Screen Space (Display-Fixed): the lateral axes reconstruct once at
    // the march reach instead of at each step's depth, so the noise field
    // hangs on the display; the depth axis still carries the march for the
    // volumetric fade, the atmospheric perspective and the mote sizing.
    [flatten] if (space == 2)
    {
        float3 fixedPos = EFX_RT_ViewPos(uv, marchDistance, tanV, tanH);
        fixedPos.z = stepDepth;
        return fixedPos;
    }
    // View Space and World Space share the per-step view-space
    // reconstruction; World Space adds the motion-compensation offset.
    float3 pos = EFX_RT_ViewPos(uv, stepDepth, tanV, tanH);
    [flatten] if (space == 1)
        pos += worldOffset;
    return pos;
}

// The screen-anchor mapping for DISCRETE positioners (Virtual Lights' per-
// light anchors): resolves a base position (NDC-like X/Y, Z the normalized
// depth plane) to its screen UV under the space selector. Screen Space maps
// X/Y directly onto the display (Y TOP TO BOTTOM, +1 = the BOTTOM edge);
// View/World Space reconstruct through the aspect-corrected view frustum at
// the position's own depth (the World Space anchor's motion-compensated
// offset rides as the caller's additive term, the accumulated
// EFX_Spatial_IntegrateAnchor state).
float2 EFX_Spatial_ScreenAnchor(int space, float3 pos, float tanV, float tanH)
{
    // Screen Space: X/Y map directly onto the display.
    [flatten] if (space == 2)
        return pos.xy * 0.5 + 0.5;
    // View/World Space: aspect-corrected view frustum reconstruction.
    const float lz = max(pos.z, 0.01);
    const float3 viewPos = float3(pos.x * tanH * lz, pos.y * tanV * lz, lz);
    return EFX_RT_ViewToUV(viewPos, tanV, tanH);
}

// The bounded accumulator step for texture-integrated World Space anchors
// (the Virtual Lights 3x1 ping-pong pattern): counter-shifts the accumulated
// anchor offset by the sampled motion vector, scaled by the anchor's Camera
// Movement Response, and clamps the accumulation so a pathological motion
// field can never run the anchor away (the safe degradation - a frozen or
// clamped anchor is never a corrupted one). While the vector is untrusted
// the accumulator holds (the anchor freezes instead of drifting); the
// response is applied once, at integration time, and the accumulated offset
// is consumed unscaled at render time (the Virtual Lights contract).
float2 EFX_Spatial_IntegrateAnchor(float2 accumulated, float2 motionUV,
                                   bool motionValid, float response)
{
    [flatten] if (motionValid)
    {
        accumulated -= motionUV * saturate(response);
        accumulated = clamp(accumulated, float2(-2.0, -2.0), float2(2.0, 2.0));
    }
    return accumulated;
}

#endif // EFX_RAYTRACING_SPATIAL_FXH_INCLUDED
