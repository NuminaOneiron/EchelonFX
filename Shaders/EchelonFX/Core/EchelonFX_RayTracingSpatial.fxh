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
#include "EchelonFX_CameraProjection.fxh"

#ifndef EFX_RAYTRACING_SPATIAL_FXH_INCLUDED
#define EFX_RAYTRACING_SPATIAL_FXH_INCLUDED

//
// The centralized positioning contract shared by every effect that places a
// pattern or an anchor in the scene. It exposes four deliberately different
// placement modes. IMPORTANT: this module does NOT implement true 3D World
// Space. The current ReShade-facing camera interface provides UV, depth, FOV
// and 2D screen motion, but not a view matrix, inverse view matrix or inverse
// view-projection matrix. The former "World Space" option was therefore only
// an optical-flow-driven screen-motion approximation. It is named
// Motion-Anchored below so the UI and code do not claim a coordinate transform
// that the available inputs cannot provide.
//
// THE FOUR MODES
//
//   0  View Space (Camera-Relative)
//      Reconstruct the sample from the receiver UV, linearized depth and the
//      aspect-corrected FOV tangent pair via EFX_RT_ViewPos. The camera is the
//      origin of this coordinate frame. The pattern follows camera translation
//      and rotation because every sample is reconstructed relative to the
//      current camera view. This is the correct low-cost mode for camera-space
//      effects and local view-relative volume sampling.
//
//   1  Motion-Anchored (2D Approximation)
//      Start with exactly the same current-frame view-space reconstruction as
//      View Space, then add a motion-derived compensation offset. The offset is
//      reconstructed from the framework's current-to-previous screen-UV flow,
//      FOV and sample depth. Continuous fields apply that offset per march
//      sample; persistent screen anchors integrate the 2D UV displacement in
//      their own ping-pong state. This can reduce visible screen drift for
//      coherent camera motion, but it is NOT an absolute world coordinate:
//      2D optical flow also contains independently moving objects, cannot
//      uniquely separate camera translation from rotation, and is unreliable
//      at disocclusions, low-texture regions and large camera cuts. Its safe
//      fallback is pure View Space when the published vectors are invalid or
//      stale. Use it as an optional visual anchoring approximation only.
//
//   2  Screen Space (Display-Fixed)
//      Map the lateral sample coordinates directly to display UV. The pattern
//      remains fixed to the image rather than to the camera-relative frustum;
//      volumetric marches still retain their sample-depth axis for depth fades
//      and other per-step responses.
//
//   3  Depth-Aware Hybrid (View / Screen / Motion / Mouse)
//      Blends current view-space reconstruction with a display-fixed
//      reconstruction according to receiver depth and march progress. Fresh,
//      valid Framework motion vectors add a damped counter-shift; ReShade
//      mouse movement adds a small response-scaled parallax cue. Invalid motion
//      data removes only the optical-flow term. This is a 3D-like screen-space
//      composition, not a recovered world-space coordinate transform.
//
// TRUE 3D WORLD-SPACE REQUIREMENT
//
//   A real world-space implementation must obtain a camera transform from the
//   game or a compatible provider. At minimum it needs a correctly
//   conventioned inverse view-projection matrix (or inverse projection plus
//   camera-to-world transform), a matching depth/NDC convention, viewport
//   dimensions, and a fresh/versioned publication. Reconstruct each surface
//   point by transforming clip/NDC position through inverse view-projection
//   and performing the homogeneous divide; evaluate procedural fields and
//   place lights in that stable 3D frame, then project them with the current
//   view-projection matrix. A 2D motion vector must never be treated as a
//   substitute for that transform. Until such a provider exists, the UI
//   deliberately exposes Motion-Anchored rather than claiming World Space.
//
// SAFE DEGRADATION
//
//   Motion-Anchored components gate their compensation on the caller's
//   composed motion trust verdict: EFX_Motion_IsValid(sample) AND
//   EFX_Motion_Published(frameCount). Invalid or stale input returns zero
//   compensation and therefore the same current-frame reconstruction as
//   View Space. Selector values outside 0..3 also degrade to View Space.
//
// All arithmetic remains SM3-safe. This module is pure math over caller-owned
// inputs; it does not fetch textures or infer camera pose.
//
// ===========================================================================

// Far-field damping of the motion-anchor approximation, per unit
// of sample depth. The compensation magnitude is depth-proportional as a visual heuristic,
// not as a physically reconstructed world-space parallax solution. The motion
// vector was measured at the receiver's surface, not at each march depth: at far depths
// the amplification magnifies the estimation error, where it reads as smear
// through the volume. The damping attenuates the far field gently toward
// the view-space behavior (at 0.02/unit: -2% at depth 1, -17% at 10, -39% at
// 32) while the near/mid field - where the dust's visible structure lives -
// keeps the full anchoring.
static const float EFX_SPATIAL_FAR_PARALLAX_DAMP = 0.02;

// Sub-pixel ease-in of the motion-anchor approximation, in pixels of
// measured motion. Block-matching estimators quantify at pixel resolution:
// sub-pixel camera motion publishes 0-or-1-pixel steps that flicker across
// the frame, and the depth-proportional compensation amplifies that
// quantization flicker into visible pattern jitter. The smoothstep ramp
// eases the anchoring in over the first pixel of measured motion, turning
// the quantization flicker into a smooth glide (the same small-motion
// dead-zone discipline temporal accumulators apply to their history
// weights).
static const float EFX_SPATIAL_SUBPIXEL_RAMP_PX = 1.0;

// The motion-anchored camera-motion approximation for continuous per-pixel
// fields (volumetric noise, EFX_Spatial_MarchPosition's Motion-Anchored term).
//
// The published motion vector (EchelonFX_Motion.fxh) maps the current pixel
// to its previous-frame source in screen UV. Scaling by the tangent pair and
// sample depth estimates a view-space offset; the NEGATIVE sign counter-shifts
// the noise sample to partially counter the observed screen motion. The y sign flips
// because uv.y grows downward while view-space +y grows upward.
//
// motionUV:     the published current-to-previous UV displacement (0 when
//               untrusted).
// motionValid:  the composed trust verdict (see the subsystem header:
//               EFX_Motion_IsValid && EFX_Motion_Published(frameCount)).
// stepDepth:    the view-space depth of the sample position (the
//               this is only a depth heuristic; the flow is not a recovered
//               3D camera displacement or world-fixed point transform).
// tanV, tanH:   the shared FOV tangent pair (EFX_RT_TangentPair).
// response:     the consumer's Camera Movement Response control in [0,1]
//               (1 = full estimated compensation, 0 = pure view space; the per-element
//               or per-anchor scaling rides here, applied once).
float3 EFX_Spatial_MotionAnchorOffset(float2 motionUV, bool motionValid,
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

// The legacy View / Motion-Anchored / Screen base mappings for volumetric
// marches. Depth-Aware Hybrid uses EFX_Spatial_HybridMarchPosition below;
// Virtual Lights use the corresponding HybridScreenAnchor discrete mapping.
//
// space:        0 View (per-step view-space reconstruction), 1 Motion-Anchored (the
//               reconstruction plus the caller's motion-compensation offset
//               from EFX_Spatial_MotionAnchorOffset), 2 Screen (display-fixed).
//               Any other value degrades to View Space (hand-edited presets
//               never corrupt).
// uv:           the pixel's UV (the reconstruction origin).
// stepDepth:    the march step's depth (drives the z axis in every space
//               and the lateral axes in View Space and Motion-Anchored).
// marchDistance: the march's reach - the fixed lateral depth of the Screen
//               Space mapping (the field's lateral span matches the
//               View Space pattern at the march's end, but stays constant
//               along the ray: no depth parallax, no camera reaction).
// motionOffset: the caller's resolved motion-anchor compensation offset
//               (EFX_Spatial_MotionAnchorOffset); consumed in Motion-Anchored mode only.
// tanV, tanH:   the shared FOV tangent pair.
float3 EFX_Spatial_MarchPosition(int space, float2 uv, float stepDepth,
                                 float marchDistance, float3 motionOffset,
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
    // View Space and Motion-Anchored share the per-step view-space
    // reconstruction; Motion-Anchored adds only the 2D flow-derived offset.
    float3 pos = EFX_RT_ViewPos(uv, stepDepth, tanV, tanH);
    [flatten] if (space == 1)
        pos += motionOffset;
    return pos;
}

// Depth-aware hybrid march position. The depth buffer controls the View/Screen
// blend, trusted optical flow adds the shared motion-anchor correction, and
// mouse movement contributes a transient parallax cue. Camera Movement
// Response scales both dynamic terms; depth blending remains active while idle.
float3 EFX_Spatial_HybridMarchPosition(float2 uv, float sampleDepth,
                                       float marchDistance, float receiverDepth,
                                       float2 motionUV, bool motionValid,
                                       float response, float tanV, float tanH)
{
    const float3 viewPos = EFX_RT_ViewPos(uv, sampleDepth, tanV, tanH);
    float3 screenPos = EFX_RT_ViewPos(uv, max(marchDistance, 0.01), tanV, tanH);
    screenPos.z = sampleDepth;

    const float depthWeight = EFX_CameraProjection_HybridDepthWeight(
        receiverDepth, sampleDepth, marchDistance);
    float3 hybridPos = lerp(viewPos, screenPos, depthWeight);

    const float3 motionOffset = EFX_Spatial_MotionAnchorOffset(
        motionUV, motionValid, sampleDepth, tanV, tanH, response);
    const float2 mouseUV = EFX_CameraProjection_MouseMotionUV(response);
    const float3 mouseOffset = float3(
        -mouseUV.x * 2.0 * tanH * sampleDepth,
         mouseUV.y * 2.0 * tanV * sampleDepth,
         0.0);

    hybridPos += motionOffset * (1.0 - depthWeight * 0.35)
               + mouseOffset * (0.25 + depthWeight * 0.75);
    return hybridPos;
}

// The screen-anchor mapping for DISCRETE positioners (Virtual Lights' per-
// light anchors): resolves a base position (NDC-like X/Y, Z the normalized
// depth plane) to its screen UV for the three legacy spaces. Mode 3 is handled
// by EFX_Spatial_HybridScreenAnchor below. Screen Space maps
// X/Y directly onto the display (Y TOP TO BOTTOM, +1 = the BOTTOM edge);
// View Space and Motion-Anchored both reconstruct through the aspect-corrected
// view frustum at
// the position's own depth (the Motion-Anchored mode's 2D offset is applied
// by the caller as a separate additive UV offset, backed by the
// EFX_Spatial_IntegrateMotionAnchor state).
float2 EFX_Spatial_ScreenAnchor(int space, float3 pos, float tanV, float tanH)
{
    // Screen Space: X/Y map directly onto the display.
    [flatten] if (space == 2)
        return pos.xy * 0.5 + 0.5;
    // View Space and Motion-Anchored: same aspect-corrected view-frustum reconstruction.
    const float lz = max(pos.z, 0.01);
    const float3 viewPos = float3(pos.x * tanH * lz, pos.y * tanV * lz, lz);
    return EFX_RT_ViewToUV(viewPos, tanV, tanH);
}

// Hybrid projection for discrete anchors (Virtual Lights). Receiver depth at
// the anchor steers the same near-View / far-Screen blend as volumetric rays.
float2 EFX_Spatial_HybridScreenAnchor(float3 pos, float receiverDepth,
                                      float tanV, float tanH)
{
    const float2 viewUV = EFX_Spatial_ScreenAnchor(0, pos, tanV, tanH);
    const float2 screenUV = EFX_Spatial_ScreenAnchor(2, pos, tanV, tanH);
    const float depthWeight = EFX_CameraProjection_HybridDepthWeight(
        receiverDepth, pos.z, max(pos.z, 1.0));
    return lerp(viewUV, screenUV, depthWeight);
}

// The bounded accumulator step for texture-integrated Motion-Anchored
// screen positions
// (the Virtual Lights 3x1 ping-pong pattern): counter-shifts the accumulated
// anchor offset by the sampled motion vector, scaled by the anchor's Camera
// Movement Response, and clamps the accumulation so a pathological motion
// field can never run the anchor away (the safe degradation - a frozen or
// clamped anchor is never a corrupted one). While the vector is untrusted
// the accumulator holds (the anchor freezes instead of drifting); the
// response is applied once, at integration time, and the accumulated offset
// is consumed unscaled at render time (the Virtual Lights contract). This remains a 2D UV offset, not a world-space position.
float2 EFX_Spatial_IntegrateMotionAnchor(float2 accumulated, float2 motionUV,
                                   bool motionValid, float response)
{
    [flatten] if (motionValid)
    {
        accumulated -= motionUV * saturate(response);
        accumulated = clamp(accumulated, float2(-2.0, -2.0), float2(2.0, 2.0));
    }
    return accumulated;
}

// Hybrid anchor integration composes trusted Framework flow with per-frame
// mouse displacement and keeps the persistent UV offset within the same bounds.
float2 EFX_Spatial_IntegrateHybridAnchor(float2 accumulated, float2 motionUV,
                                         bool motionValid, float response)
{
    float2 result = EFX_Spatial_IntegrateMotionAnchor(
        accumulated, motionUV, motionValid, response);
    result += EFX_CameraProjection_MouseMotionUV(response);
    return clamp(result, float2(-2.0, -2.0), float2(2.0, 2.0));
}

#endif // EFX_RAYTRACING_SPATIAL_FXH_INCLUDED
