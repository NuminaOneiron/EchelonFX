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

Shared View-Space, Motion-Weighted, Screen-Space and Receiver-Tangent
positioning math for volumetric fields, lighting estimators and persistent
screen anchors. The
receiver tangent is reconstructed from depth-neighborhood differentials; it
does not consume a portable game-authored normal-map texture. Import only in
effects that expose the shared positioning-space controls.

===============================================================================*/



#pragma once
#include "EchelonFX_RayTracing.fxh"
#include "EchelonFX_CameraProjection.fxh"

#ifndef EFX_RAYTRACING_SPATIAL_FXH_INCLUDED
#define EFX_RAYTRACING_SPATIAL_FXH_INCLUDED

//
// The centralized camera-space positioning contract shared by effects that
// place a pattern, sampling footprint or light anchor in the scene. It exposes
// four distinct spaces while deliberately avoiding a false claim of true
// world-space tracking. ReShade supplies screen UV, depth, FOV and 2D motion;
// it does not provide a portable view matrix or game-authored normal map.
//
// FOUR POSITIONING SPACES
//
// 0. View-Space (Camera-Relative)
//    The receiver and march positions are reconstructed from screen UV,
//    depth and the shared FOV tangent pair. Camera Movement Response adds a
//    cursor-ray displacement intersected with a local surface plane inferred
//    from depth-neighborhood differentials. A zero response skips that fit.
//
// 1. Motion-Weighted (Flow-Compensated)
//    Uses the same depth-proportional View-Space base. Fresh Framework flow is
//    counter-shifted by the published current-to-previous UV vector, weighted
//    by confidence and motion speed, then scaled by Camera Movement Response.
//    This is an optical-flow approximation, not a recovered camera transform.
//
// 2. Screen-Space (Display-Fixed)
//    Keeps the sampling footprint attached to display UV. Camera Movement
//    Response may apply a 2D cursor/flow shift to that fixed plane; at zero,
//    the footprint remains display-fixed and no movement input is sampled.
//
// 3. Receiver-Tangent (Depth + Reconstructed Normal)
//    Keeps View-Space as the dominant coordinate frame. Receiver depth may
//    contribute at most 25% display-space blending for distant samples, while
//    a cursor ray is intersected with a local receiver plane reconstructed
//    from depth. Trusted Framework flow is also confidence/speed weighted.
//    The receiver normal is depth-derived, not a game-provided normal texture.
//
// SAFE DEGRADATION
//
//    Invalid or stale Framework motion removes only the flow term. Invalid
//    cursor depth falls back to the stable screen-plane mouse displacement.
//    Camera Movement Response at 0 bypasses cursor and motion sampling for
//    all four spaces. Selector values outside 0..3 degrade to View-Space.
//
// TRUE WORLD-SPACE REQUIREMENT
//
//    A true world-space implementation requires a game/provider-supplied
//    inverse view-projection (or inverse projection and camera-to-world)
//    transform, matching depth/NDC conventions and a fresh/versioned
//    publication. Screen-space flow and depth-derived normals are not a
//    substitute for that transform.

// Far-field damping of the motion-weighted approximation, per unit
// of sample depth. The compensation magnitude is depth-proportional as a visual heuristic,
// not as a physically reconstructed world-space parallax solution. The motion
// vector was measured at the receiver's surface, not at each march depth: at far depths
// the amplification magnifies the estimation error, where it reads as smear
// through the volume. The damping attenuates the far field gently toward
// the view-space behavior (at 0.02/unit: -2% at depth 1, -17% at 10, -39% at
// 32) while the near/mid field - where the dust's visible structure lives -
// keeps the full anchoring.
static const float EFX_SPATIAL_FAR_PARALLAX_DAMP = 0.02;

// Sub-pixel ease-in of the motion-weighted approximation, in pixels of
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
// fields (volumetric noise, EFX_Spatial_MarchPosition's Motion-Weighted term).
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

// Confidence-weighted Framework flow for the Motion-Weighted space.
float3 EFX_Spatial_MotionAnchorOffsetWeighted(
    float2 motionUV, bool motionValid, float confidence,
    float stepDepth, float tanV, float tanH, float response)
{
    if (!motionValid || response <= 0.0)
        return 0.0.xxx;
    const float motionPixels = length(motionUV * float2(BUFFER_WIDTH, BUFFER_HEIGHT));
    const float confidenceWeight = EFX_CameraProjection_MotionWeightedFactor(
        confidence, motionPixels);
    return EFX_Spatial_MotionAnchorOffset(
        motionUV * confidenceWeight, true, stepDepth, tanV, tanH, response);
}

// View-Space cursor displacement is depth-proportional and uses the
// depth-derived receiver tangent calculated once at the cursor.
float3 EFX_Spatial_ViewMouseOffset(
    float3 mouseOffsetPerDepth, float sampleDepth, float response)
{
    if (response <= 0.0)
        return 0.0.xxx;
    return mouseOffsetPerDepth * (max(sampleDepth, 0.0) * saturate(response));
}

// Display-plane camera movement. The base remains screen-space; this optional
// shift combines trusted Framework flow with the ReShade mouse delta.
float2 EFX_Spatial_ScreenCameraOffsetUV(
    float2 motionUV, bool motionValid, float confidence, float response)
{
    if (response <= 0.0)
        return 0.0.xx;
    float2 result = EFX_CameraProjection_MouseMotionUV(response);
    if (motionValid)
    {
        const float motionPixels = length(motionUV * float2(BUFFER_WIDTH, BUFFER_HEIGHT));
        const float confidenceWeight = EFX_CameraProjection_MotionWeightedFactor(
            confidence, motionPixels);
        result += motionUV * confidenceWeight * saturate(response);
    }
    return result;
}

float3 EFX_Spatial_ScreenCameraOffset(
    float2 motionUV, bool motionValid, float confidence,
    float marchDistance, float tanV, float tanH, float response)
{
    const float2 deltaUV = EFX_Spatial_ScreenCameraOffsetUV(
        motionUV, motionValid, confidence, response);
    if (response <= 0.0 || dot(deltaUV, deltaUV) <= 1.0e-16)
        return 0.0.xxx;
    const float depth = max(marchDistance, 0.01);
    return float3(-deltaUV.x * 2.0 * tanH * depth,
                   deltaUV.y * 2.0 * tanV * depth, 0.0);
}

// Reconstruct a per-unit-depth cursor displacement by intersecting the moved
// cursor ray with the local surface plane inferred from ReShade's linearized
// depth buffer. ReShade does not expose a portable game-world normal texture to
// effects; the normal map used here is reconstructed from its selected depth
// buffer with the shared silhouette-aware position differentials.
//
// The absolute mouse point selects the surface/pivot. MouseDelta moves the ray
// in the opposite direction (camera-style parallax). The result is normalized
// by cursor depth so each volumetric sample can scale it by its own depth.
// When cursor depth is unavailable, a stable screen-plane displacement keeps
// the pre-existing behavior instead of disabling the visual effect.
float3 EFX_Spatial_HybridMouseOffsetPerDepth(float tanV, float tanH)
{
    const float2 mouseUV = EFX_CameraProjection_MouseMotionUV(1.0);
    if (dot(mouseUV, mouseUV) <= 1.0e-12)
        return 0.0.xxx;

    const float3 screenFallback = float3(
        -mouseUV.x * 2.0 * tanH,
         mouseUV.y * 2.0 * tanV,
         0.0);

    // mousepoint is expressed in screen pixels. Do not clamp an off-window
    // cursor into the image: that would make a remote desktop/second-monitor
    // cursor steer the nearest edge as though it were located on that edge.
    const float2 rawCursorUV = EFX_CameraProjection_MousePoint * ReShade::PixelSize;
    if (any(rawCursorUV < 0.0) || any(rawCursorUV > 1.0))
        return screenFallback;

    const float2 cursorUV = EFX_ClampUV(rawCursorUV);
    const float cursorDepth = EFX_SampleDepth(cursorUV);
    if (cursorDepth >= 0.99999)
        return screenFallback;

    const float2 px = ReShade::PixelSize;
    const float2 cursorLeftUV  = EFX_ClampUV(cursorUV - float2(px.x, 0.0));
    const float2 cursorRightUV = EFX_ClampUV(cursorUV + float2(px.x, 0.0));
    const float2 cursorUpUV    = EFX_ClampUV(cursorUV - float2(0.0, px.y));
    const float2 cursorDownUV  = EFX_ClampUV(cursorUV + float2(0.0, px.y));
    const float3 cursorPos = EFX_RT_ViewPos(cursorUV, cursorDepth, tanV, tanH);
    // Sample and reconstruct at the very same clamped coordinates so border
    // addressing cannot pair a clamped position with an out-of-range depth.
    const float3 posL = EFX_RT_ViewPos(cursorLeftUV,
        EFX_SampleDepth(cursorLeftUV), tanV, tanH);
    const float3 posR = EFX_RT_ViewPos(cursorRightUV,
        EFX_SampleDepth(cursorRightUV), tanV, tanH);
    const float3 posU = EFX_RT_ViewPos(cursorUpUV,
        EFX_SampleDepth(cursorUpUV), tanV, tanH);
    const float3 posD = EFX_RT_ViewPos(cursorDownUV,
        EFX_SampleDepth(cursorDownUV), tanV, tanH);

    // Reject depth discontinuities when neither side of an axis supplies a
    // nearby surface sample. One-sided selection in EFX_RT_NormalFromPositions
    // keeps a single silhouette edge from dominating the tangent estimate.
    const float supportX = min(abs(posR.z - cursorPos.z), abs(cursorPos.z - posL.z));
    const float supportY = min(abs(posD.z - cursorPos.z), abs(cursorPos.z - posU.z));
    const float supportLimit = max(cursorDepth * 0.20, 0.01);
    if (supportX > supportLimit || supportY > supportLimit)
        return screenFallback;

    const float3 cursorNormal = EFX_RT_NormalFromPositions(
        cursorPos, posL, posR, posU, posD);
    const float2 movedCursorUV = EFX_ClampUV(cursorUV - mouseUV);
    const float3 movedRay = EFX_RT_ViewPos(movedCursorUV, 1.0, tanV, tanH);
    const float denominator = dot(cursorNormal, movedRay);
    if (abs(denominator) < 0.05)
        return screenFallback;

    const float intersectionDepth = dot(cursorNormal, cursorPos) / denominator;
    // Grazing-plane intersections can explode for near-parallel rays. Keep
    // only the local branch whose intersection remains near the cursor surface.
    if (intersectionDepth <= cursorDepth * 0.25
        || intersectionDepth >= cursorDepth * 4.0)
        return screenFallback;

    const float3 movedCursorPos = movedRay * intersectionDepth;
    return (movedCursorPos - cursorPos) / max(cursorDepth, 1.0e-4);
}

// Optional multi-baseline refinement for Receiver-Tangent cursor projection.
// A two-pixel depth differential is blended only when it agrees with the
// one-pixel surface fit. This reduces normal instability on broad surfaces
// while retaining silhouette rejection and the legacy fallback behavior.
// refinement=0 delegates to the original helper exactly.
float3 EFX_Spatial_HybridMouseOffsetPerDepthRefined(
    float tanV, float tanH, float refinement)
{
    const float refine = saturate(refinement);
    if (refine <= 0.0)
        return EFX_Spatial_HybridMouseOffsetPerDepth(tanV, tanH);

    const float2 mouseUV = EFX_CameraProjection_MouseMotionUV(1.0);
    if (dot(mouseUV, mouseUV) <= 1.0e-12)
        return 0.0.xxx;

    const float3 screenFallback = float3(
        -mouseUV.x * 2.0 * tanH,
         mouseUV.y * 2.0 * tanV,
         0.0);

    const float2 rawCursorUV = EFX_CameraProjection_MousePoint * ReShade::PixelSize;
    if (any(rawCursorUV < 0.0) || any(rawCursorUV > 1.0))
        return screenFallback;

    const float2 cursorUV = EFX_ClampUV(rawCursorUV);
    const float cursorDepth = EFX_SampleDepth(cursorUV);
    if (cursorDepth >= 0.99999)
        return screenFallback;

    const float2 px = ReShade::PixelSize;
    const float2 leftUV1  = EFX_ClampUV(cursorUV - float2(px.x, 0.0));
    const float2 rightUV1 = EFX_ClampUV(cursorUV + float2(px.x, 0.0));
    const float2 upUV1    = EFX_ClampUV(cursorUV - float2(0.0, px.y));
    const float2 downUV1  = EFX_ClampUV(cursorUV + float2(0.0, px.y));
    const float2 leftUV2  = EFX_ClampUV(cursorUV - float2(px.x * 2.0, 0.0));
    const float2 rightUV2 = EFX_ClampUV(cursorUV + float2(px.x * 2.0, 0.0));
    const float2 upUV2    = EFX_ClampUV(cursorUV - float2(0.0, px.y * 2.0));
    const float2 downUV2  = EFX_ClampUV(cursorUV + float2(0.0, px.y * 2.0));

    const float3 cursorPos = EFX_RT_ViewPos(cursorUV, cursorDepth, tanV, tanH);
    const float3 posL1 = EFX_RT_ViewPos(leftUV1, EFX_SampleDepth(leftUV1), tanV, tanH);
    const float3 posR1 = EFX_RT_ViewPos(rightUV1, EFX_SampleDepth(rightUV1), tanV, tanH);
    const float3 posU1 = EFX_RT_ViewPos(upUV1, EFX_SampleDepth(upUV1), tanV, tanH);
    const float3 posD1 = EFX_RT_ViewPos(downUV1, EFX_SampleDepth(downUV1), tanV, tanH);

    const float supportX1 = min(abs(posR1.z - cursorPos.z), abs(cursorPos.z - posL1.z));
    const float supportY1 = min(abs(posD1.z - cursorPos.z), abs(cursorPos.z - posU1.z));
    const float supportLimit = max(cursorDepth * 0.20, 0.01);
    if (supportX1 > supportLimit || supportY1 > supportLimit)
        return screenFallback;

    const float3 normalLocal = EFX_RT_NormalFromPositions(
        cursorPos, posL1, posR1, posU1, posD1);

    const float3 posL2 = EFX_RT_ViewPos(leftUV2, EFX_SampleDepth(leftUV2), tanV, tanH);
    const float3 posR2 = EFX_RT_ViewPos(rightUV2, EFX_SampleDepth(rightUV2), tanV, tanH);
    const float3 posU2 = EFX_RT_ViewPos(upUV2, EFX_SampleDepth(upUV2), tanV, tanH);
    const float3 posD2 = EFX_RT_ViewPos(downUV2, EFX_SampleDepth(downUV2), tanV, tanH);
    const float supportX2 = min(abs(posR2.z - cursorPos.z), abs(cursorPos.z - posL2.z));
    const float supportY2 = min(abs(posD2.z - cursorPos.z), abs(cursorPos.z - posU2.z));
    const float wideSupportLimit = max(cursorDepth * 0.35, 0.015);
    float3 cursorNormal = normalLocal;

    if (supportX2 <= wideSupportLimit && supportY2 <= wideSupportLimit)
    {
        float3 normalWide = EFX_RT_NormalFromPositions(
            cursorPos, posL2, posR2, posU2, posD2);
        const float normalDot = dot(normalLocal, normalWide);
        const float normalAgreement = abs(normalDot);
        normalWide *= (normalDot < 0.0) ? -1.0 : 1.0;
        const float planeConfidence = smoothstep(0.50, 0.95, normalAgreement);
        const float wideWeight = refine * 0.5 * planeConfidence;
        const float3 blendedNormal = lerp(normalLocal, normalWide, wideWeight);
        const float normalLength2 = dot(blendedNormal, blendedNormal);
        cursorNormal = (normalLength2 > 1.0e-12)
            ? blendedNormal * rsqrt(normalLength2) : normalLocal;
    }

    const float2 movedCursorUV = EFX_ClampUV(cursorUV - mouseUV);
    const float3 movedRay = EFX_RT_ViewPos(movedCursorUV, 1.0, tanV, tanH);
    const float denominator = dot(cursorNormal, movedRay);
    if (abs(denominator) < 0.05)
        return screenFallback;

    const float intersectionDepth = dot(cursorNormal, cursorPos) / denominator;
    if (intersectionDepth <= cursorDepth * 0.25
        || intersectionDepth >= cursorDepth * 4.0)
        return screenFallback;

    const float3 movedCursorPos = movedRay * intersectionDepth;
    return (movedCursorPos - cursorPos) / max(cursorDepth, 1.0e-4);
}


// Camera movement for Lighting-family sampling and trace origins. This is the
// same four-space contract used by the volumetric fields and Virtual Lights:
// 0 View = depth-scaled cursor-plane parallax; 1 Motion-Weighted = validated
// optical flow in view space; 2 Screen = display-plane mouse/flow movement;
// 3 Receiver-Tangent = view-primary cursor/flow movement bounded by a
// depth-dependent screen blend and projected through the receiver tangent.
//
// Camera Movement Response is the single gain for both movement and the
// multi-baseline cursor-normal refinement. At exactly zero this returns an
// exact zero offset before reading mouse-point or motion-vector data.
float2 EFX_Spatial_CameraMovementUV(
    int space, float2 uv, float receiverDepth, float3 receiverNormal,
    float2 motionUV, bool motionValid, float motionConfidence,
    float tanV, float tanH, float response)
{
    const float movement = saturate(response);
    if (movement <= 0.0)
        return 0.0.xx;

    const float safeDepth = max(receiverDepth, 0.02);
    const float3 receiverPos = EFX_RT_ViewPos(uv, safeDepth, tanV, tanH);
    float2 viewMouseUV = 0.0.xx;

    if (space == 0 || space == 3)
    {
        // Response drives both cursor displacement amplitude and the
        // multi-baseline one-/two-pixel normal agreement refinement.
        const float3 mouseOffsetPerDepth =
            EFX_Spatial_HybridMouseOffsetPerDepthRefined(tanV, tanH, movement);
        const float3 movedReceiver = receiverPos
            + EFX_Spatial_ViewMouseOffset(mouseOffsetPerDepth, safeDepth, movement);
        viewMouseUV = EFX_RT_ViewToUV(movedReceiver, tanV, tanH) - uv;
    }

    if (space == 0)
        return clamp(viewMouseUV, -ReShade::PixelSize * 32.0, ReShade::PixelSize * 32.0);

    const float2 screenOffset = -EFX_Spatial_ScreenCameraOffsetUV(
        motionUV, motionValid, motionConfidence, movement);

    if (space == 1)
    {
        const float3 flowOffset = EFX_Spatial_MotionAnchorOffsetWeighted(
            motionUV, motionValid, motionConfidence, safeDepth, tanV, tanH, movement);
        const float2 flowUV = EFX_RT_ViewToUV(receiverPos + flowOffset, tanV, tanH) - uv;
        return clamp(flowUV, -ReShade::PixelSize * 32.0, ReShade::PixelSize * 32.0);
    }

    if (space == 2)
        return clamp(screenOffset, -ReShade::PixelSize * 32.0, ReShade::PixelSize * 32.0);

    // Receiver-Tangent retains view-space placement as its dominant frame.
    // The depth-derived receiver normal contracts the displacement along the
    // local tangent footprint; trusted flow joins the cursor-plane movement.
    const float3 receiverFlowOffset = EFX_Spatial_MotionAnchorOffsetWeighted(
        motionUV, motionValid, motionConfidence, safeDepth, tanV, tanH, movement);
    const float2 receiverFlowUV = EFX_RT_ViewToUV(
        receiverPos + receiverFlowOffset, tanV, tanH) - uv;
    float2 tangentOffset = viewMouseUV + receiverFlowUV;
    if (dot(tangentOffset, tangentOffset) > 1.0e-12)
    {
        const float tangentScale = EFX_CameraProjection_TangentFootprintScale(
            receiverNormal, tangentOffset);
        tangentOffset *= tangentScale;
    }

    const float screenBlend = EFX_CameraProjection_HybridDepthWeight(
        receiverDepth, receiverDepth, max(receiverDepth, 1.0));
    const float2 receiverOffset = lerp(tangentOffset, screenOffset, screenBlend);
    return clamp(receiverOffset, -ReShade::PixelSize * 32.0, ReShade::PixelSize * 32.0);
}

// Shared View / Motion-Weighted / Screen / Receiver-Tangent mappings for
// volumetric marches. Receiver-Tangent uses the view-space frustum as its
// primary coordinate frame, bounded depth blending, and a local cursor-plane
// displacement. Virtual Lights use the matching discrete anchor functions.
//
// space:        0 View (depth-proportional view coordinates plus cursor-plane
//               movement), 1 Motion-Weighted (view coordinates plus trusted
//               flow compensation), 2 Screen (display coordinates plus an
//               optional 2D camera offset).
//               Any other value degrades to View Space (hand-edited presets
//               never corrupt).
// uv:           the pixel's UV (the reconstruction origin).
// stepDepth:    the march step's depth (drives the z axis in every space
//               and the lateral axes in View Space and Motion-Weighted).
// marchDistance: the march's reach - the fixed lateral depth of the Screen
//               Space mapping (the field's lateral span matches the
//               View Space pattern at the march's end, but stays constant
//               along the ray: no depth parallax, no camera reaction).
// motionOffset: the caller's camera offset. View consumes the cursor-plane
//               displacement; Motion-Weighted consumes confidence-weighted
//               flow; Screen consumes the display-plane offset. All are zero
//               when Camera Movement Response is zero.
// tanV, tanH:   the shared FOV tangent pair.
float3 EFX_Spatial_MarchPosition(int space, float2 uv, float stepDepth,
                                 float marchDistance, float3 motionOffset,
                                 float tanV, float tanH)
{
    // Screen Space keeps the display-space base coordinates. Camera response
    // can shift the pattern on this fixed plane without adding depth parallax.
    [flatten] if (space == 2)
    {
        float3 fixedPos = EFX_RT_ViewPos(uv, marchDistance, tanV, tanH);
        fixedPos += motionOffset;
        fixedPos.z = stepDepth;
        return fixedPos;
    }
    // View Space and Motion-Weighted share the per-step view reconstruction.
    // Their distinct response offsets are resolved by the calling effect.
    float3 pos = EFX_RT_ViewPos(uv, stepDepth, tanV, tanH);
    pos += motionOffset;
    return pos;
}

// Receiver-Tangent march position. The view-space frame remains dominant;
// depth contributes at most 25% display-space influence for distant samples.
// Trusted optical flow and the depth-derived cursor tangent add transient
// movement. Camera Movement Response zero bypasses both dynamic terms.
float3 EFX_Spatial_HybridMarchPosition(float2 uv, float sampleDepth,
                                       float marchDistance, float receiverDepth,
                                       float2 motionUV, bool motionValid,
                                       float response, float3 mouseOffsetPerDepth,
                                       float tanV, float tanH)
{
    const float3 viewPos = EFX_RT_ViewPos(uv, sampleDepth, tanV, tanH);
    float3 screenPos = EFX_RT_ViewPos(uv, max(marchDistance, 0.01), tanV, tanH);
    screenPos.z = sampleDepth;

    const float depthWeight = EFX_CameraProjection_HybridDepthWeight(
        receiverDepth, sampleDepth, marchDistance);
    float3 hybridPos = lerp(viewPos, screenPos, depthWeight);

    const float3 motionOffset = EFX_Spatial_MotionAnchorOffset(
        motionUV, motionValid, sampleDepth, tanV, tanH, response);
    // The normal-aware cursor displacement is computed once per receiver
    // pixel by the caller, then scaled along each march sample depth here.
    const float3 mouseOffset = mouseOffsetPerDepth
                             * (sampleDepth * saturate(response));

    hybridPos += motionOffset * (1.0 - depthWeight * 0.35)
               + mouseOffset * (0.25 + depthWeight * 0.75);
    return hybridPos;
}

// The screen-anchor mapping for DISCRETE positioners (Virtual Lights' per-
// light anchors): resolves a base position (NDC-like X/Y, Z the normalized
// depth plane) to screen UV. Receiver-Tangent mode is handled by the
// EFX_Spatial_HybridScreenAnchor function below. Screen Space maps
// X/Y directly onto the display (Y TOP TO BOTTOM, +1 = the BOTTOM edge);
// View Space and Motion-Weighted both reconstruct through the aspect-corrected
// view frustum at
// the position's own depth (the Motion-Weighted mode's 2D offset is applied
// by the caller as a separate additive UV offset, backed by the
// EFX_Spatial_IntegrateMotionAnchor state).
float2 EFX_Spatial_ScreenAnchor(int space, float3 pos, float tanV, float tanH)
{
    // Screen Space: X/Y map directly onto the display.
    [flatten] if (space == 2)
        return pos.xy * 0.5 + 0.5;
    // View Space and Motion-Weighted: same aspect-corrected view-frustum reconstruction.
    const float lz = max(pos.z, 0.01);
    const float3 viewPos = float3(pos.x * tanH * lz, pos.y * tanV * lz, lz);
    return EFX_RT_ViewToUV(viewPos, tanV, tanH);
}

// Receiver-Tangent projection for discrete anchors (Virtual Lights). The
// view-space anchor remains dominant, with a bounded far-field display blend.
float2 EFX_Spatial_HybridScreenAnchor(float3 pos, float receiverDepth,
                                      float tanV, float tanH)
{
    const float2 viewUV = EFX_Spatial_ScreenAnchor(0, pos, tanV, tanH);
    const float2 screenUV = EFX_Spatial_ScreenAnchor(2, pos, tanV, tanH);
    const float depthWeight = EFX_CameraProjection_HybridDepthWeight(
        receiverDepth, pos.z, max(pos.z, 1.0));
    return lerp(viewUV, screenUV, depthWeight);
}

// The bounded accumulator step for texture-integrated Motion-Weighted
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

// Screen-space anchor integration. The anchor stays display-fixed unless
// Camera Movement Response enables trusted motion and mouse deltas.
float2 EFX_Spatial_IntegrateScreenAnchor(float2 accumulated,
                                         float2 motionUV, bool motionValid,
                                         float confidence, float response)
{
    if (response <= 0.0)
        return 0.0.xx;
    float2 cameraDelta = EFX_CameraProjection_MouseMotionUV(response);
    if (motionValid)
    {
        const float motionPixels = length(motionUV * float2(BUFFER_WIDTH, BUFFER_HEIGHT));
        const float confidenceWeight = EFX_CameraProjection_MotionWeightedFactor(
            confidence, motionPixels);
        cameraDelta += motionUV * confidenceWeight * saturate(response);
    }
    accumulated -= cameraDelta;
    return clamp(accumulated, float2(-2.0, -2.0), float2(2.0, 2.0));
}

// Receiver-Tangent anchor integration composes trusted Framework flow with per-frame
// mouse displacement and keeps the persistent UV offset within the same bounds.
float2 EFX_Spatial_IntegrateHybridAnchor(float2 accumulated, float2 motionUV,
                                         bool motionValid, float response,
                                         float2 anchorUV, float anchorDepth,
                                         float3 mouseOffsetPerDepth,
                                         float tanV, float tanH)
{
    float2 result = EFX_Spatial_IntegrateMotionAnchor(
        accumulated, motionUV, motionValid, response);
    const float2 legacyMouseUV = EFX_CameraProjection_MouseMotionUV(response);
    if (dot(legacyMouseUV, legacyMouseUV) > 1.0e-12
        && anchorDepth > 0.0 && anchorDepth < 0.99999)
    {
        const float3 anchorPos = EFX_RT_ViewPos(anchorUV, anchorDepth, tanV, tanH);
        const float3 movedPos = anchorPos
            + mouseOffsetPerDepth * (anchorDepth * saturate(response));
        // Anchor offsets are stored in screen UV (opposite the view-position
        // shift), so negate the projected displacement. A fronto-parallel
        // surface therefore retains the previous cursor-follow direction.
        result -= EFX_RT_ViewToUV(movedPos, tanV, tanH) - anchorUV;
    }
    else
    {
        // No usable anchor depth: preserve the prior two-dimensional input.
        result += legacyMouseUV;
    }
    return clamp(result, float2(-2.0, -2.0), float2(2.0, 2.0));
}

#endif // EFX_RAYTRACING_SPATIAL_FXH_INCLUDED
