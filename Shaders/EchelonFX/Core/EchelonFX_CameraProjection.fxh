/*
 * Shared camera projection resolver for the EchelonFX lighting family.
 *
 * Every consumer uses the same Framework/custom FOV precedence and the same
 * aspect-correct conversion to vertical/horizontal view-space tangents. The
 * Framework contract is always vertical FOV; the axis selector applies only
 * to the local FOV when the user selects Custom or the Framework is inactive.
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
    const float cameraFov = inheritFrameworkFov ? frameworkFov : customFov;

    EFX_RT_TangentPair(cameraFov, tanV, tanH);

    if (!inheritFrameworkFov && fovAxis == 1)
    {
        const float aspect = (float)BUFFER_WIDTH / (float)BUFFER_HEIGHT;
        tanH = tan(radians(clamp(customFov, 30.0, 120.0)) * 0.5);
        tanV = tanH * rcp(aspect);
    }
}


// Project a circular receiver-tangent sampling disc into screen space.
// The footprint contracts only along the receiver normal's screen projection;
// a front-facing receiver remains unchanged. The 0.25 floor prevents the
// footprint from collapsing at grazing angles and keeps tap positions stable.
float EFX_CameraProjection_TangentFootprintScale(float3 receiverNormal, float2 sampleDirection)
{
    // Clamp squared lengths before rsqrt so degenerate vectors resolve to a
    // finite zero direction/normal without per-sample control-flow branches.
    const float normalLengthSquared = max(dot(receiverNormal, receiverNormal), 1.0e-8);
    const float directionLengthSquared = max(dot(sampleDirection, sampleDirection), 1.0e-20);
    const float3 normal = receiverNormal * rsqrt(normalLengthSquared);
    const float2 direction = sampleDirection * rsqrt(directionLengthSquared);
    const float normalScreenLengthSquared = dot(normal.xy, normal.xy);
    const float2 projectedNormal = normal.xy * rsqrt(max(normalScreenLengthSquared, 1.0e-20));
    const float alignment = dot(direction, projectedNormal);
    const float projectedWidthSquared = max(
        1.0 - normalScreenLengthSquared * alignment * alignment,
        0.0625);
    return sqrt(projectedWidthSquared);
}
