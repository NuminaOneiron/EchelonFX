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
    const float normalLengthSquared = dot(receiverNormal, receiverNormal);
    const float directionLengthSquared = dot(sampleDirection, sampleDirection);
    if (normalLengthSquared <= 1.0e-8 || directionLengthSquared <= 1.0e-8)
        return 1.0;

    const float3 normal = receiverNormal * rsqrt(normalLengthSquared);
    const float2 direction = sampleDirection * rsqrt(directionLengthSquared);
    const float normalScreenLengthSquared = dot(normal.xy, normal.xy);
    if (normalScreenLengthSquared <= 1.0e-5)
        return 1.0;

    const float2 projectedNormal = normal.xy * rsqrt(normalScreenLengthSquared);
    const float alignment = dot(direction, projectedNormal);
    const float projectedWidthSquared = max(
        1.0 - normalScreenLengthSquared * alignment * alignment,
        0.0625);
    return sqrt(projectedWidthSquared);
}
