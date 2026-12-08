// ============================================================================
// Header-harness fixture: Warp-FX / TinyPlanet.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for a library header that no
// in-tree effect file includes. This is harness instrumentation, not a
// shipping shader; it never runs in a game and defines no user-facing UI.
//
// Environment: TinyPlanet.fxh includes WarpFX.Transforms and
// WarpFX.Positional itself and defines PI; the consumer provides ReShade.fxh
// (needed for PostProcessVS and the BUFFER_* macros), a backbuffer texture
// (: COLOR) + WRAP sampler for the equirectangular wrap, exactly like the
// original upstream consumer (Radegast-FFXIV/Warp-FX Shaders/TinyPlanet.fx).
// The two wrapper pixel shaders recreate that consumer: pass one blends the
// screen seam with seam_scale, pass two projects the screen onto a sphere,
// rotates it with getrot() from WarpFX.Transforms (driven by x_coord,
// y_coord and z_rotation), and converts back to spherical coordinates.
// Every uniform the chain declares (offset, scale, z_rotation, seam_scale,
// x_coord, y_coord) is referenced from generated code. use_mouse_point and
// mouse_coordinates from WarpFX.Positional stay declaration-covered here;
// they are exercised by the other Warp-FX fixtures' consumers.
//
// Deviations from the upstream consumer, for harness hygiene only: passes use
// PostProcessVS, and upstream's dead declarations (an unsampled : DEPTH
// texture and an unused TinyPlanetTarget with a bogus MipLevels = LINEAR
// state) are not reproduced.
// ============================================================================

#include "ReShade.fxh"
#include "Warp-FX/Include/TinyPlanet.fxh"

texture texColorBuffer : COLOR;

sampler samplerColor
{
    Texture = texColorBuffer;

    AddressU = WRAP;
    AddressV = WRAP;
    AddressW = WRAP;

    MagFilter = LINEAR;
    MinFilter = LINEAR;
    MipFilter = LINEAR;

    SRGBTexture = false;
};

// Stage one: hide the seam at the horizontal wrap.
float4 PS_Harness_TinyPlanet_Seam(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
    const float inv_seam = 1 - seam_scale;
    float4 tc1 = tex2D(samplerColor, texcoord + float2(inv_seam, 0.0));
    float4 tc = tex2D(samplerColor, texcoord * float2(seam_scale, 1.0));

    if (texcoord.x < inv_seam)
        tc.rgb = lerp(tc1.rgb, tc.rgb, 1 - clamp((inv_seam - texcoord.x) * 10., 0, 1));
    if (texcoord.x > seam_scale)
        tc.rgb = lerp(tc.rgb, tc1.rgb, clamp((texcoord.x - seam_scale) * 10., 0, 1));

    return tc;
}

// Stage two: project the screen onto a sphere and sample it as a planet.
float4 PS_Harness_TinyPlanet(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
    const float ar = 1.0 * (float)BUFFER_HEIGHT / (float)BUFFER_WIDTH;

    const float3x3 rot = getrot(float3(lerp(0, 360, x_coord), lerp(0, 360, y_coord), z_rotation));

    const float2 rads = float2(PI * 2.0, PI);
    const float2 pnt = (texcoord - 0.5 - offset).xy * float2(scale, scale * ar);

    // Project to sphere.
    const float x2y2 = pnt.x * pnt.x + pnt.y * pnt.y;
    float3 sphere_pnt = float3(2.0 * pnt, x2y2 - 1.0) / (x2y2 + 1.0);

    sphere_pnt = mul(sphere_pnt, rot);

    // Convert to spherical coordinates.
    const float r = length(sphere_pnt);
    const float lon = atan2(sphere_pnt.y, sphere_pnt.x);
    const float lat = acos(sphere_pnt.z / r);

    return tex2D(samplerColor, float2(lon, lat) / rads);
}

technique __harness_WarpFX_TinyPlanet
{
    pass
    {
        VertexShader = PostProcessVS;
        PixelShader = PS_Harness_TinyPlanet_Seam;
    }

    pass
    {
        VertexShader = PostProcessVS;
        PixelShader = PS_Harness_TinyPlanet;
    }
}
