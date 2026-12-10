/*===============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___|_|\___/|_| |_|_|   /_/\_\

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

EchelonFX | Motion

The canonical motion-vector interface shared by the suite: the framework's
estimator publishes the current-to-previous motion field, its confidence and
its validity through the resources and resolver helpers declared here, and
every temporal consumer - Temporal Stabilization today - reads the published
data exclusively through them.

===============================================================================*/
/*
 *
 * The "EchelonFX | Framework" effect (Core/EchelonFX_Framework.fx) owns the
 * group's single motion-vector provider: it hosts the Motion Vectors settings
 * group, executes the selected estimation implementation once per frame and
 * publishes the result through THIS header. Every consumer - Temporal
 * Stabilization today, any future temporal effect - reads the published data
 * exclusively through the helpers below; no consumer re-estimates motion and
 * no consumer writes to any resource declared here.
 *
 * Provider invariants (enforced by the source-contract validator):
 *  - The provider runs inside the framework technique, before every other
 *    EchelonFX effect, so published vectors are same-frame for correctly
 *    ordered setups.
 *  - The provider input is the pristine pre-effect game frame (the shared
 *    EchelonFX_FrameworkOriginal capture) and the ReShade depth buffer -
 *    never a downstream composited image, so there is no feedback cycle from
 *    Temporal Stabilization (or any other consumer) into the estimator, and
 *    vector quality is independent of every consumer's quality settings.
 *  - Disabling the provider (its Enable toggle) or the whole framework
 *    technique never leaves stale vectors looking valid: while the provider
 *    runs, the publish pass writes an EXPLICIT invalid state (alpha 0) when
 *    estimation is disabled, failed or untrusted; once the framework stops
 *    running, the frame/epoch tag check below expires the publication.
 *
 * Canonical published resource: EchelonFX_MotionVectors (full render
 * resolution, RGBA16F, written ONLY by the framework provider):
 *
 *   | Channel | Meaning                                                        |
 *   |---------|----------------------------------------------------------------|
 *   | R       | Horizontal current-to-previous displacement, normalized UV units |
 *   | G       | Vertical   current-to-previous displacement, normalized UV units |
 *   | B       | Raw estimation confidence in [0,1] (1 = confident match)        |
 *   | A       | Explicit validity flag; exactly 1.0 = trusted, 0.0 = UNTRUSTED  |
 *
 * Direction and units: vectors map the CURRENT pixel to its PREVIOUS-frame
 * source location,
 *
 *     previousUV = currentUV + motionUV        (EFX_Motion_PreviousUV)
 *
 * with motion stored in normalized UV units (screen fractions, independent of
 * resolution). Conversion to pixels divides by ReShade::PixelSize; conversion
 * from pixels multiplies by it. Screen origin is the top-left (UV (0,0)), +x
 * right, +y down - the ReShade UV convention. A valid zero-motion vector
 * carries confidence > 0 at the shipped Confidence Threshold, which is
 * distinct from invalid data (validity 0); validity MUST be checked before the
 * channels are interpreted. (Documented exception: a Confidence Threshold of
 * 0 disables the publish-side rejection, so a fully-demoted estimate can
 * publish validity 1 with confidence 0 - consumers that interpret confidence
 * as a match-quality weight should apply their own > 0 guard.)
 * Raw confidence is the estimator's own match quality: consumers apply their
 * own acceptance policies to it and never modify the published field.
 *
 * Out-of-bounds reprojection is the consumer's concern (each consumer clamps
 * or rejects per its own contract); the provider only guarantees that the
 * displacement of a VALID vector stayed inside the provider's maximum
 * accepted displacement.
 *
 * Resolution scaling: the field is full render resolution. The reduced-
 * resolution implementations (Coarse-to-Fine Pyramid, Quantized Quarter-Res)
 * estimate internally at reduced scales and publish through the same
 * full-resolution contract, so consumers never observe the estimation
 * resolution.
 *
 * Frame/epoch metadata: EchelonFX_MotionMeta is a 1x1 RGBA16F publication
 * record written once per frame by the provider:
 *   R = frame tag of the publishing frame (EFX_FrameTag semantics, exact FP16)
 *   G = epoch tag of the publishing frame (EFX_FrameEpoch semantics)
 *   B = status bits: bit0 (1.0) provider enabled this frame, bit1 (2.0) the
 *       depth-assisted path was active (usable depth AND Depth-Assisted
 *       Validation enabled)
 *   A = EFX_MOTION_INTERFACE_VERSION (1.0)
 * A consumer treats the publication as current only when the version matches,
 * the frame tag equals the CURRENT frame's tag AND the epoch tag equals the
 * current frame's epoch (the framework is ordered first, so a correctly
 * ordered setup reads same-frame metadata; any other ordering expires the
 * vectors for that frame - a safe degradation, never corruption). The epoch
 * term is what separates "the provider stopped publishing" from "the tag
 * wrapped": after the framework stops at frame N, the tag alone would match
 * again every 2047 frames and re-validate a 2047-frames-old publication for
 * that single frame; the epoch comparison rejects it.
 *
 * Resource lifecycle:
 *  - EchelonFX_MotionVectors / EchelonFX_MotionMeta: persistent publication
 *    targets (pooled = false). Written only by the framework; read by
 *    consumers through the helpers.
 *  - EchelonFX_Motion_PrevColor / EchelonFX_Motion_PrevDepth: persistent
 *    provider history (pooled = false) - the previous pristine frame and its
 *    linearized depth + epoch tag. They must never be pooled: their contents
 *    are deliberately reused across frames.
 *  - EchelonFX_Motion_EstimateF / EchelonFX_Motion_EstimateQ /
 *    EchelonFX_Motion_LumaQ / EchelonFX_Motion_LumaS /
 *    EchelonFX_Motion_SeedS: pooled scratch intermediates, fully rewritten
 *    (or early-outed) every frame before use. Never history.
 *
 * Interface version history:
 *   1.0 - initial contract (channel table above, 1x1 meta record).
 */
#pragma once
#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "EchelonFX_Common.fxh"

// ---------------------------------------------------------------------------
// Published contract resources. Declared once here and merged by name across
// the group (the same cross-file merge mechanism as the framework control
// texture). Only the framework provider writes them.
// ---------------------------------------------------------------------------
texture EchelonFX_MotionVectors < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F; // RG: current-to-previous UV motion, B: confidence, A: validity
};
sampler2D EFX_MotionVectorsPoint
{
    Texture = EchelonFX_MotionVectors;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

texture EchelonFX_MotionMeta < pooled = false; >
{
    Width = 1;
    Height = 1;
    Format = RGBA16F; // R: frame tag, G: epoch tag, B: status bits, A: interface version
};
sampler2D EFX_MotionMetaSampler
{
    Texture = EchelonFX_MotionMeta;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

// ---------------------------------------------------------------------------
// Provider-internal persistent history. Written and read only by the
// framework technique; declared here so the storage exists exactly once for
// the whole group. pooled = false is a correctness requirement, not a hint.
// ---------------------------------------------------------------------------
texture EchelonFX_Motion_PrevColor < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA8; // previous pristine game frame (the estimator's match target)
};
sampler2D EFX_Motion_PrevColorLinear
{
    Texture = EchelonFX_Motion_PrevColor;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = LINEAR; MinFilter = LINEAR;
};

texture EchelonFX_Motion_PrevDepth < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RG16F; // R: previous linearized depth (0 = unavailable), G: epoch tag
};
sampler2D EFX_Motion_PrevDepthPoint
{
    Texture = EchelonFX_Motion_PrevDepth;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

// ---------------------------------------------------------------------------
// Provider-internal pooled scratch. Rewritten every frame by the framework
// before any read; pooling is safe and credited by the resource audit.
// EchelonFX_Motion_EstimateF: full-resolution estimate field for the
//   full-resolution implementations (Same-Pixel Validation, Nine-Point Local
//   Match): RG motion in UV units, B raw confidence, A the estimator-ran bit
//   (1 when the implementation's shader completed its search, 0 on its
//   uniform-coherent early-outs - the publish boundary consumes it to
//   distinguish "the estimator produced a field" from "the implementation is
//   disabled/unselected"; the second-best cost lives only in-register and
//   never reaches the texture).
// EchelonFX_Motion_EstimateQ: ceil-quarter estimate field for the reduced-
//   resolution implementations (Coarse-to-Fine Pyramid, Quantized
//   Quarter-Res), same channel layout (A = the same estimator-ran bit),
//   bilinearly upsampled at publish.
// EchelonFX_Motion_LumaQ / EchelonFX_Motion_LumaS: quarter and sixteenth
//   luma pairs (R = current, G = previous) for the reduced-resolution
//   implementations' match cost.
// EchelonFX_Motion_SeedS: sixteenth-resolution coarse flow seed of the
//   Coarse-to-Fine Pyramid (RG flow in UV units, B seed cost).
// ---------------------------------------------------------------------------
texture EchelonFX_Motion_EstimateF < pooled = true; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D EFX_Motion_EstimateFPoint
{
    Texture = EchelonFX_Motion_EstimateF;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

texture EchelonFX_Motion_EstimateQ < pooled = true; >
{
    Width = (BUFFER_WIDTH + 3) / 4;
    Height = (BUFFER_HEIGHT + 3) / 4;
    Format = RGBA16F;
};
sampler2D EFX_Motion_EstimateQLinear
{
    Texture = EchelonFX_Motion_EstimateQ;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = LINEAR; MinFilter = LINEAR;
};

texture EchelonFX_Motion_LumaQ < pooled = true; >
{
    Width = (BUFFER_WIDTH + 3) / 4;
    Height = (BUFFER_HEIGHT + 3) / 4;
    Format = RG16F; // R: current luma, G: previous luma
};
sampler2D EFX_Motion_LumaQPoint
{
    Texture = EchelonFX_Motion_LumaQ;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

texture EchelonFX_Motion_LumaS < pooled = true; >
{
    Width = (BUFFER_WIDTH + 15) / 16;
    Height = (BUFFER_HEIGHT + 15) / 16;
    Format = RG16F; // R: current luma, G: previous luma
};
sampler2D EFX_Motion_LumaSPoint
{
    Texture = EchelonFX_Motion_LumaS;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

texture EchelonFX_Motion_SeedS < pooled = true; >
{
    Width = (BUFFER_WIDTH + 15) / 16;
    Height = (BUFFER_HEIGHT + 15) / 16;
    Format = RGBA16F; // RG: coarse flow (UV units), B: seed cost, A: unused
};
sampler2D EFX_Motion_SeedSLinear
{
    Texture = EchelonFX_Motion_SeedS;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = LINEAR; MinFilter = LINEAR;
};

// ---------------------------------------------------------------------------
// Contract constants and consumer helpers.
// ---------------------------------------------------------------------------
static const float EFX_MOTION_INTERFACE_VERSION = 1.0;
// Confidence normalization of every implementation's match cost: a color
// match cost at or below this value maps linearly onto confidence [0,1].
// Fixed by contract (the shipped estimator default) so confidence keeps
// one documented meaning across implementations; the user-facing acceptance
// control is the provider's Confidence Threshold, applied at publish.
static const float EFX_MOTION_COST_TOLERANCE = 0.28;
// Adaptive-search near-exact bound shared by every search-based
// implementation (Nine-Point Local Match, Coarse-to-Fine Pyramid, Quantized
// Quarter-Res): a match cost at or below this absolute color-delta constant
// counts as a near-exact match, and Adaptive search may then skip the
// remaining candidate stages of the selected quality tier. One shared
// constant keeps the early-out's trigger identical across implementations;
// it never extends a tier's budget, it only skips work inside it.
static const float EFX_MOTION_NEAR_EXACT_COST = 0.005;

// Point-sampled published vector fetch (clamped to texel centers).
float4 EFX_Motion_Sample(float2 uv)
{
    return tex2Dlod(EFX_MotionVectorsPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
}

// Explicit validity flag. A valid zero-motion vector is (0,0, c>0, 1) and is
// NEVER confused with invalid data (A = 0); always gate on this flag before
// interpreting RG.
bool EFX_Motion_IsValid(float4 motion)
{
    return motion.a > 0.5;
}

// Raw estimation confidence in [0,1] (1 = confident). Distinct from any
// consumer-side acceptance threshold by contract.
float EFX_Motion_Confidence(float4 motion)
{
    return saturate(motion.b);
}

// The canonical reprojection formula: previous-frame source location of the
// current pixel (see the channel table above).
float2 EFX_Motion_PreviousUV(float2 uv, float4 motion)
{
    return uv + motion.rg;
}

// Meta freshness against ONE reference frame index: the version, epoch and
// tag checks every freshness question asks. The provider (writer) and every
// consumer share this single definition so a tolerance change can never
// diverge between the two sides (the provider-side and consumer-side checks
// were previously duplicated verbatim in EchelonFX_Motion.fxh and
// EchelonFX_Framework.fx, differing only in the reference frame).
// Tag AND epoch: the tag alone re-matches every 2047 frames (the tag
// period), which would resurrect a publication left behind when the
// provider stopped running; the epoch term moves the combined
// false-acceptance window to the ~2047^2-frame period the shared tagging
// contract documents, the same guarantee the DoF focus store implements.
bool EFX_Motion_MetaFresh(int frameCount)
{
    float4 meta = tex2Dlod(EFX_MotionMetaSampler, float4(0.5, 0.5, 0.0, 0.0));
    if (abs(meta.a - EFX_MOTION_INTERFACE_VERSION) >= 0.05)
        return false;
    if (abs(meta.g - EFX_FrameEpoch(frameCount)) >= 0.25)
        return false;
    return abs(meta.r - EFX_FrameTag(frameCount)) < 0.25;
}

// Publication freshness: the provider ran THIS frame (frame tag matches the
// consumer's current frame count, epoch tag matches the current epoch) and
// wrote a compatible interface version. Use together with EFX_Motion_IsValid;
// the enabled/disabled state itself is expressed through the published
// validity flag, not here.
bool EFX_Motion_Published(int frameCount)
{
    if (frameCount <= 0)
        return false;
    return EFX_Motion_MetaFresh(frameCount);
}

// ---------------------------------------------------------------------------
// Tier 1 consumer-side extensions.
//
// The motion consumer upgrades the Tier 2 temporal work consumes: the
// velocity magnitude signal, the frame-bounds-safe reprojection composition
// and the nearest-depth vector dilation. They are pure consumer-side
// helpers over the published contract above - no provider behavior changes,
// no new published resources, no contract field reinterpretations.
//
// contract-required: every function in this block is pinned Core API with
// zero shader-side callers at this tier - the Tier 2 temporal effects wire
// them behind their own opt-in controls (default = the default behavior).
// The contract gate outranks dead-code pruning: a silent removal fails the
// source-contract validation instead of shipping.
// ---------------------------------------------------------------------------

// Velocity magnitude in pixels per frame under the canonical PreviousUV
// delta convention (uv + motion.rg scaled by the frame size). The
// consumer-side rejection/fade signal: the motion-distance decay curves, the
// dilation gates and the history-weight fade schedules all read the same
// scalar so one meaning holds across consumers.
// contract-required: Tier 1 pinned Core API - the Tier 2 temporal effects
// consume this; removal would silently break the planned opt-in wiring.
float EFX_Motion_VelocityPixels(float4 motion)
{
    return length(motion.rg * float2(BUFFER_WIDTH, BUFFER_HEIGHT));
}

// Frame-bounds-safe reprojection composition: the canonical PreviousUV
// mapping with the half-texel-inset bounds test. Returns false when the
// reprojection leaves the frame (out-of-bounds coordinates are rejected,
// never wrapped) and writes the reprojected UV through the out parameter
// only when valid - callers can rely on previousUV exactly when the return
// is true.
// contract-required: Tier 1 pinned Core API - the Tier 2 temporal effects
// consume this; removal would silently break the planned opt-in wiring.
bool EFX_Motion_ReprojectionInFrame(float2 uv, float4 motion, out float2 previousUV)
{
    previousUV = EFX_Motion_PreviousUV(uv, motion);
    float2 halfTexel = ReShade::PixelSize * 0.5;
    return previousUV.x >= halfTexel.x && previousUV.y >= halfTexel.y
        && previousUV.x <= 1.0 - halfTexel.x && previousUV.y <= 1.0 - halfTexel.y;
}

// Nearest-depth 3x3 motion dilation, the rescue form (the velocity-buffer
// dilation for disocclusion edges): a VALID center vector passes through at
// zero extra fetches (the common case - dilation only exists to rescue
// invalid centers); an invalid center scans its 3x3 neighborhood and keeps
// the vector of the VALID texel whose depth is closest to the camera, so
// occluder motion extends onto the newly revealed pixel instead of the
// invalid vector poisoning it. When no neighbor carries a valid vector the
// center passes through unchanged - its validity flag stays authoritative
// and the caller's rejection chain decides. Nine vector fetches and up to
// eight depth fetches on the invalid-center path only (the depth fetch sits
// behind the neighbor's validity test - the center is invalid by definition
// and each invalid neighbor's depth read is skipped), [unroll] fixed
// iteration with positive if-guards (the documented loop-shape contract).
// contract-required: Tier 1 pinned Core API - the Tier 2 temporal effects
// consume this; removal would silently break the planned opt-in wiring.
float4 EFX_Motion_DilateNearest(float2 uv, float receiverDepth)
{
    float4 center = EFX_Motion_Sample(uv);
    if (EFX_Motion_IsValid(center))
        return center;
    float2 px = ReShade::PixelSize;
    float bestDepth = receiverDepth;
    float4 best = center;
    [unroll]
    for (int y = -1; y <= 1; ++y)
    {
        [unroll]
        for (int x = -1; x <= 1; ++x)
        {
            // Skip the center tap via a positive if-guard (not continue):
            // the documented fxc X3511-safe form for [unroll] loops.
            if (!(x == 0 && y == 0))
            {
                float2 sampleUV = EFX_ClampUV(uv + float2(x, y) * px);
                float4 neighbor = tex2Dlod(EFX_MotionVectorsPoint, float4(sampleUV, 0.0, 0.0));
                // The depth fetch sits behind the validity test: an invalid
                // neighbour can never win the rescue, so its depth read was
                // wasted (up to 8 fetches per pixel on the rescue path).
                if (EFX_Motion_IsValid(neighbor))
                {
                    float sampleDepth = EFX_SampleDepth(sampleUV);
                    if (sampleDepth < bestDepth)
                    {
                        bestDepth = sampleDepth;
                        best = neighbor;
                    }
                }
            }
        }
    }
    return best;
}
