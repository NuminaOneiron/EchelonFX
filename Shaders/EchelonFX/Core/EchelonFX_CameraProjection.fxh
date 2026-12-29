/*===============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___/|_|\___/|_| |_|_|   /_/\_\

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

EchelonFX | Camera Projection

Resolves Framework or local field-of-view settings and converts them into
aspect-correct view-space tangent pairs for lighting and volumetric consumers.

===============================================================================*/

/*
 * Shared camera projection resolver for the EchelonFX lighting and
 * volumetric positioning systems.
 *
 * Every consumer uses the same Framework/custom FOV precedence and the same
 * aspect-correct conversion to vertical/horizontal view-space tangents. This
 * focused resolver implements the small tangent calculation locally so
 * consumers do not need to import the heavier ray-tracing traversal header.
 * The Framework contract is always vertical FOV; the axis selector applies
 * only to the local FOV when Custom is selected or the Framework is inactive.
 */
#pragma once

void EFX_CameraProjection_TangentPair(
    bool frameworkActive,
    float frameworkFov,
    int fovSource,
    float customFov,
    int fovAxis,
    out float tanV,
    out float tanH)
{
    const bool inheritFrameworkFov = frameworkActive && (fovSource == 0);

    // Bound published and local values to the same supported optical range.
    // This also protects hand-edited presets and stale values from tan()
    // approaching its singularity at a 180-degree field of view.
    const float cameraFov = clamp(
        inheritFrameworkFov ? frameworkFov : customFov, 30.0, 120.0);
    const float aspect = (float)BUFFER_WIDTH / (float)BUFFER_HEIGHT;

    tanV = tan(radians(cameraFov) * 0.5);
    tanH = tanV * aspect;

    if (!inheritFrameworkFov && fovAxis == 1)
    {
        tanH = tan(radians(cameraFov) * 0.5);
        tanV = tanH * rcp(aspect);
    }
}

 
 // Per-frame mouse movement, in screen pixels. ReShade supplies the cursor
 // delta directly, so detecting motion needs no persistent texture or state.
 uniform float2 EFX_CameraProjection_MouseDelta < source = "mousedelta"; hidden = true; >;
// ReShade reports the cursor in back-buffer pixel coordinates. The absolute
// point is the depth/normal pivot; MouseDelta supplies only its per-frame motion.
uniform float2 EFX_CameraProjection_MousePoint < source = "mousepoint"; hidden = true; >;
 
 // Convert cursor movement into a response-scaled UV displacement. Ignore
 // tiny input jitter so idle pointers produce an exact zero offset.
 float2 EFX_CameraProjection_MouseMotionUV(float response)
 {
     const float movementPixels = length(EFX_CameraProjection_MouseDelta);
     const float movementGate = smoothstep(0.05, 1.0, movementPixels);
     return EFX_CameraProjection_MouseDelta * ReShade::PixelSize
          * movementGate * saturate(response);
 }
 
 // Motion-weighted temporal / spatial support. Confidence removes uncertain
 // block matches, while speed attenuation limits large displacements where
 // correspondence is more likely to cross a disocclusion.
 float EFX_CameraProjection_MotionWeightedFactor(float confidence, float motionPixels)
 {
     const float confidenceWeight = smoothstep(0.15, 0.90, saturate(confidence));
     const float speedWeight = 1.0 - 0.35 * saturate(motionPixels / 64.0);
     return confidenceWeight * speedWeight;
 }

 // Blend weight for the Receiver-Tangent positioning space. View Space is
 // intentionally dominant: depth and march progress may add at most 25%
 // display-space influence, while the receiver surface fit supplies the
 // orientation-aware camera displacement. Depth uses normalized EchelonFX units.
 float EFX_CameraProjection_HybridDepthWeight(float receiverDepth,
                                               float sampleDepth,
                                               float marchReach)
 {
     const float rayProgress = saturate(max(sampleDepth, 0.0) / max(marchReach, 0.01));
     const float depthSignal = saturate(saturate(receiverDepth) * 0.65 + rayProgress * 0.35);
     return 0.25 * smoothstep(0.12, 0.88, depthSignal);
 }

// Project a circular receiver-tangent sampling disc into screen space.
// The unit receiver normal is supplied by the shared position reconstruction;
// only the per-tap direction needs normalization. The 0.25 floor prevents the
// footprint from collapsing at grazing angles and keeps tap positions stable.
float EFX_CameraProjection_TangentFootprintScale(float3 receiverNormal, float2 sampleDirection)
{
    // Clamp the squared direction length before rsqrt. A degenerate direction
    // becomes zero and therefore produces the neutral scale without a branch.
    const float directionLengthSquared = max(dot(sampleDirection, sampleDirection), 1.0e-20);
    const float2 direction = sampleDirection * rsqrt(directionLengthSquared);
    // Since receiverNormal is unit length, the projection-width term reduces
    // to 1 - dot(normal.xy, direction)^2; this avoids two per-tap rsqrt calls.
    const float alignment = dot(receiverNormal.xy, direction);
    const float projectedWidthSquared = max(1.0 - alignment * alignment, 0.0625);
    return sqrt(projectedWidthSquared);
}
