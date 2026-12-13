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
