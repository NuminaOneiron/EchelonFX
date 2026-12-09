/*=============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \_/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____|\___|_| |_|\___|_|___/|_| |_|_| |_|   /_/\_\

This file is open-source and provided to the community "as is" without any express or implied warranties. It may be used and copied freely and without restriction.

===============================================================================

EchelonFX | Sky Atmosphere

Analytic sky gradient and depth-keyed aerial perspective. The first
implementation is a texture-free single-pass model that adds a configurable
sun disk and horizon haze; the second implementation adds scene-depth aerial
perspective to the analytic sky result. No LUT or private texture is required.

=============================================================================*/


#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"
#include "../Core/EchelonFX_Compositing.fxh"

uniform int EFX_Sky_Implementation < ui_category = "Sky Atmosphere"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Analytic Sky\0Aerial Perspective\0"; ui_tooltip = "Analytic Sky renders the sky gradient and sun disk. Aerial Perspective adds depth-dependent haze and desaturation to scene pixels using the usable depth buffer."; ui_category_closed = 1; > = 0;
uniform int EFX_Sky_Quality < hidden = true; > = 1; // Retained as a hidden preset key: the analytic sky has no quality-dependent algorithm.
uniform float EFX_Sky_Strength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sky Atmosphere"; ui_label = "Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Master blend of the generated sky and haze. 0 returns the untouched frame and skips sky computation."; > = 1.0;
uniform float EFX_Sky_HorizonHeight < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sky Atmosphere"; ui_label = "Horizon Height"; ui_min = 0.2; ui_max = 0.8; ui_step = 0.005; ui_tooltip = "Display-space horizon line used by the analytic gradient."; > = 0.52;
uniform float EFX_Sky_HorizonSoftness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sky Atmosphere"; ui_label = "Horizon Softness"; ui_min = 0.01; ui_max = 0.25; ui_step = 0.005; ui_tooltip = "Softness of the horizon-to-zenith transition."; > = 0.10;
uniform float EFX_Sky_SunAzimuth < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sky Atmosphere"; ui_label = "Sun Azimuth"; ui_min = 0.0; ui_max = 360.0; ui_step = 1.0; ui_tooltip = "Horizontal sun position in degrees."; > = 45.0;
uniform float EFX_Sky_SunElevation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sky Atmosphere"; ui_label = "Sun Elevation"; ui_min = -30.0; ui_max = 90.0; ui_step = 1.0; ui_tooltip = "Vertical sun position in degrees; below the horizon keeps the sun disk hidden and retains the horizon glow."; > = 35.0;
uniform float EFX_Sky_SunSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sky Atmosphere"; ui_label = "Sun Disk Size"; ui_min = 0.001; ui_max = 0.08; ui_step = 0.001; ui_tooltip = "Angular-size approximation of the sun disk in normalized screen coordinates."; > = 0.012;
uniform float EFX_Sky_SunIntensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sky Atmosphere"; ui_label = "Sun Intensity"; ui_min = 0.0; ui_max = 8.0; ui_step = 0.05; ui_tooltip = "Disk and forward-scatter intensity."; > = 2.0;
uniform float3 EFX_Sky_ZenithColor < ui_category = "Sky Atmosphere"; ui_label = "Zenith Color"; ui_type = "color"; ui_tooltip = "Color at the top of the sky."; > = float3(0.25, 0.50, 0.85);
uniform float3 EFX_Sky_HorizonColor < ui_category = "Sky Atmosphere"; ui_label = "Horizon Color"; ui_type = "color"; ui_tooltip = "Color at the horizon."; > = float3(0.72, 0.78, 0.82);
uniform float EFX_Sky_Turbidity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sky Atmosphere"; ui_label = "Turbidity"; ui_min = 1.0; ui_max = 10.0; ui_step = 0.25; ui_tooltip = "Atmospheric haze density. Higher values broaden the horizon haze and reduce sky contrast."; > = 3.0;
uniform float EFX_Sky_AerialStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sky Atmosphere"; ui_label = "Aerial Perspective Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Depth-dependent haze strength; active only in Aerial Perspective mode and when usable depth is available."; > = 0.65;
uniform float EFX_Sky_AerialStart < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sky Atmosphere"; ui_label = "Aerial Perspective Start"; ui_min = 0.0; ui_max = 0.95; ui_step = 0.005; ui_tooltip = "Normalized depth where aerial haze begins."; > = 0.25;
uniform float EFX_Sky_AerialEnd < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sky Atmosphere"; ui_label = "Aerial Perspective End"; ui_min = 0.05; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Normalized depth where aerial haze reaches full strength."; > = 0.95;
uniform float EFX_Sky_AerialDesaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sky Atmosphere"; ui_label = "Aerial Desaturation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "How strongly scene color is desaturated into the haze at the far end."; > = 0.35;

uniform float EFX_Sky_Timer < source = "timer"; hidden = true; >;
uniform int EFX_Sky_FrameCount < source = "framecount"; hidden = true; >;
uniform bool EFX_Sky_DepthAvailable < source = "bufready_depth"; hidden = true; >;

uniform bool EFX_Sky_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip = "Enable effect-local depth range and depth culling instead of Framework depth settings."; ui_category_closed = 1; > = false;
uniform int EFX_Sky_DepthLayer < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip = "Limits the depth-dependent contribution of the sky or aerial-perspective result. Full Screen keeps the entire usable depth range; Foreground, Midground and Background select one depth third; Midground + Background selects the back two-thirds; Custom Range uses the Near and Far controls below. When Override Depth Buffer is off, the Framework depth range is inherited."; > = 0;
uniform float EFX_Sky_DepthNear < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Near boundary for Custom Range."; > = 0.0;
uniform float EFX_Sky_DepthFar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Far boundary for Custom Range."; > = 1.0;
uniform float EFX_Sky_DepthCull < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip = "Soft transition width at depth boundaries."; > = 0.02;

uniform bool EFX_Sky_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip = "Enable effect-local blending instead of Framework blending."; ui_category_closed = 1; > = false;
uniform int EFX_Sky_Blend < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo"; ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0"; ui_tooltip = "Composite method for the sky and aerial-perspective result. Normal applies the result through its depth and sky-presence mask; the other modes apply their artistic blend equation only inside that affected region. Active only while Override Blending Mode is enabled; otherwise the Framework blend mode is inherited."; > = 0;
uniform float EFX_Sky_Opacity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Final blend opacity."; > = 1.0;

uniform bool EFX_Sky_OverrideGrain < ui_category = "Film Grain"; ui_category_toggle = 1; ui_label = "Override Film Grain"; ui_tooltip = "Enable effect-local grain instead of Framework grain."; ui_category_closed = 1; > = false;
uniform int EFX_Sky_Grain < ui_category = "Film Grain"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "None\0Emulsion\0Digital Sensor\0Energy Conservative\0Rotated Perlin\0Gaussian Multiplicative\0Density Perlin\0Quantized Halide\0Simplex Gradient\0Correlated Grain\0"; ui_tooltip = "Local grain synthesis method, used only while Override Film Grain is enabled. None skips grain; Emulsion uses stable cell noise; Digital Sensor and Energy Conservative use stochastic sensor-style noise; Rotated Perlin, Density Perlin and Simplex Gradient use spatial noise fields; Gaussian Multiplicative modulates exposure; Quantized Halide shapes quantization noise; Correlated Grain applies a correlated grain field. The shared local grain controls below tune the selected method."; > = 0;
uniform float EFX_Sky_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Local grain amount."; > = 0.0;
uniform float EFX_Sky_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Local grain cell size."; > = 1.0;
uniform float EFX_Sky_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Local grain luminance anchor."; > = 0.18;
uniform float EFX_Sky_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Local grain shadow reach."; > = 0.18;
uniform float EFX_Sky_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Local grain highlight reach."; > = 0.5;
uniform float EFX_Sky_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Mix between monochrome and correlated/color grain."; > = 0.0;

uniform bool EFX_Sky_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip = "Enable effect-local debanding and dithering."; ui_category_closed = 1; > = false;
uniform int EFX_Sky_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip = "Local debanding applied to this effect's composite only while Override Debanding & Dithering is enabled. Off skips the filter; Standard runs one neighborhood pass; Advanced runs a second pass at twice the radius. When the override is off, the Framework's full-screen debanding and dithering settings are inherited."; > = 0;
uniform float EFX_Sky_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Effect-local debanding strength."; > = 0.75;
uniform float EFX_Sky_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Effect-local banding threshold."; > = 1.0;
uniform int EFX_Sky_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Sampling budget for the local debanding neighborhood: Performance and Balanced use 4 taps in one iteration; Quality and Ultra use two iterations (8 taps), with Ultra's softer acceptance transition. Global follows the Framework Quality level. Applies only while Override Debanding & Dithering is enabled."; > = 4;
uniform int EFX_Sky_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip = "Local dither added after debanding while Override Debanding & Dithering is enabled. Off adds no signal; Ordered uses a deterministic 8x8 Bayer pattern; Blue Noise uses the shared high-pass-ranked blue-noise tile. Both active patterns are bounded by the selected output bit depth and Dithering Strength."; > = 0;
uniform float EFX_Sky_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Effect-local dither amplitude."; > = 1.0;
uniform int EFX_Sky_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip = "Bit depth used to scale the local debanding threshold and dither amplitude. Auto uses the detected back-buffer format, including HDR10 and scRGB handling; the manual entries force 6-, 8-, 10- or 16-bit output quantization. Applies only while Override Debanding & Dithering is enabled."; > = 0;

uniform int EFX_Sky_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Sky Gradient\0Aerial Perspective\0Sun Disk\0Banding Detection\0Debanding Contribution\0Dithering Signal\0"; ui_tooltip = "Diagnostics: Normal, Split Screen A/B against the pristine frame, Raw Effect, Absolute Difference, Signed Contribution and Depth Buffer are the shared views (0-5). Sky Gradient shows the analytic sky color (6); Aerial Perspective shows its depth contribution mask (7); Sun Disk shows the disk response (8). Views 9-11 show Banding Detection, Debanding Contribution and Dithering Signal for the shared debanding/dithering stage."; ui_category_closed = 1; > = 0;

float4 EFX_Sky_Pixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 src = EFX_SampleColor(uv);
    float4 fw0 = EFX_Kernel_Texel(0);
    float4 fw1 = EFX_Kernel_Texel(1);
    float4 fw2 = EFX_Kernel_Texel(2);
    bool fwActive = EFX_Kernel_FrameworkActive(fw0, EFX_Sky_FrameCount);
    EFX_DepthState depthState = EFX_Kernel_DepthState(EFX_Sky_OverrideDepth, EFX_Sky_DepthLayer, EFX_Sky_DepthNear, EFX_Sky_DepthFar, EFX_Sky_DepthCull, EFX_Sky_DepthAvailable, fwActive, fw0, fw1);
    int debugMode = EFX_Kernel_Debug(EFX_Sky_Debug, fwActive, (int)fw2.a);
    int blendMode = EFX_Kernel_PickI(EFX_Sky_OverrideBlend, EFX_Sky_Blend, fwActive, (int)fw2.x, EFX_KERNEL_BLEND_MODE);
    float opacity = EFX_Kernel_PickF(EFX_Sky_OverrideBlend, EFX_Sky_Opacity, fwActive, fw2.y, EFX_KERNEL_OPACITY);

    if (EFX_Sky_Strength <= 0.0)
    {
        if (debugMode >= 6 && debugMode <= 11)
            return debugMode == 6 ? float4(0.5.xxx, 1.0) : float4(0.0.xxx, 1.0);
        return EFX_DebugOutput(src, src, src, debugMode, 0.0.xxx, uv, fwActive,
                               depthState.layer, depthState.nearBound, depthState.farBound,
                               depthState.cull, depthState.usable);
    }

    float depth = depthState.usable ? EFX_SampleDepth(uv) : 1.0;
    float skyHeight = smoothstep(EFX_Sky_HorizonHeight - EFX_Sky_HorizonSoftness,
                                  EFX_Sky_HorizonHeight + EFX_Sky_HorizonSoftness,
                                  uv.y);
    float zenithWeight = 1.0 - skyHeight;
    float hazeWeight = skyHeight * saturate(EFX_Sky_Turbidity / 10.0);
    float3 skyGradient = lerp(EFX_Sky_HorizonColor, EFX_Sky_ZenithColor, zenithWeight);
    skyGradient = lerp(skyGradient, EFX_Sky_HorizonColor, hazeWeight * 0.25);

    float azimuth = radians(EFX_Sky_SunAzimuth);
    float elevation = radians(EFX_Sky_SunElevation);
    float2 sunUV = float2(0.5 + cos(azimuth) * cos(elevation) * 0.45,
                           EFX_Sky_HorizonHeight - sin(elevation) * 0.42);
    float sunDistance = length((uv - sunUV) * float2(1.0, 0.75));
    float sunDisc = saturate(1.0 - sunDistance / max(EFX_Sky_SunSize, 0.001));
    float sunBelow = (EFX_Sky_SunElevation > 0.0) ? 1.0 : 0.0;
    sunDisc *= sunBelow;
    float3 sunColor = lerp(EFX_Sky_HorizonColor, float3(1.0, 0.95, 0.78), EFX_Sky_SunIntensity / 8.0);
    float3 skyResult = skyGradient + sunColor * sunDisc * sunDisc * EFX_Sky_SunIntensity;

    // The aerial implementation is a depth-only effect; without usable depth it is a neutral passthrough.
    float3 rawRGB = src.rgb;
    float presence = 0.0;
    if (EFX_Sky_Implementation == 0)
    {
        float skyDepthMask = depthState.usable ? smoothstep(0.70, 0.95, depth) : 1.0;
        float skyScreenMask = 1.0 - smoothstep(EFX_Sky_HorizonHeight - EFX_Sky_HorizonSoftness,
                                               EFX_Sky_HorizonHeight + EFX_Sky_HorizonSoftness,
                                               uv.y);
        presence = saturate(skyScreenMask * skyDepthMask);
        rawRGB = skyResult;
    }
    else if (EFX_Sky_Implementation == 1 && depthState.usable)
    {
        float aerial = smoothstep(EFX_Sky_AerialStart, EFX_Sky_AerialEnd, depth);
        aerial *= EFX_Sky_AerialStrength;
        float3 aerialHaze = lerp(EFX_Sky_HorizonColor, skyGradient, 0.35);
        float3 desaturated = EFX_Luma(src.rgb).xxx;
        float3 farScene = lerp(src.rgb, desaturated, EFX_Sky_AerialDesaturation);
        rawRGB = lerp(farScene, aerialHaze, aerial);
        presence = aerial;
    }

    // The shared compositing contract applies effect presence exactly once:
    // Normal mode carries it in the raw layer, while artistic modes apply it
    // to the composite region so an inactive pixel never blends the source
    // with itself. The depth gate is resolved independently and remains
    // full-screen when no usable depth is available.
    float region = EFX_Kernel_DepthGateD(depth, depthState, 1.0);
    float effectPresence = saturate(presence * EFX_Sky_Strength);
    float3 compositeRGB = (blendMode == 0)
        ? lerp(src.rgb, rawRGB, effectPresence)
        : rawRGB;
    float effectiveOpacity, effectiveRegion, grainPresence;
    EFX_CompositeScoping(blendMode, opacity, region, effectPresence,
                         effectiveOpacity, effectiveRegion, grainPresence);
    // Local DD follows the actual contribution region in either blend mode.
    const float ddRegion = saturate(region * effectPresence);
    float4 raw = float4(compositeRGB, src.a);

    bool ddNeeded = EFX_Sky_OverrideDD || (debugMode >= 9 && debugMode <= 11);
    float4 fw4 = ddNeeded ? EFX_Kernel_Texel(4) : 0.0.xxxx;
    float4 fw5 = ddNeeded ? EFX_Kernel_Texel(5) : 0.0.xxxx;
    EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_Sky_OverrideDD, EFX_Sky_DebandMode, EFX_Sky_DebandStrength, EFX_Sky_DebandThreshold, EFX_Sky_DebandSampling, EFX_Sky_DitherMode, EFX_Sky_DitherStrength, EFX_Sky_OutputBitDepth, fwActive, fw4, fw5, (int)fw2.z);

    float3 grainDelta = EFX_Kernel_FilmGrainDelta(EFX_Sky_OverrideGrain, EFX_Kernel_GrainState(EFX_Sky_OverrideGrain, EFX_Sky_Grain, EFX_Sky_GrainAmount, EFX_Sky_GrainSize, EFX_Sky_GrainAnchor, EFX_Sky_GrainShadowReach, EFX_Sky_GrainHighlightReach, EFX_Sky_GrainDecorrelation, fwActive, 0.0.xxxx, 0.0.xxxx), pos.xy, raw.rgb, grainPresence, EFX_Sky_Timer * 0.001, debugMode);
    float4 finalColor = EFX_CompositeMasked(src, raw, blendMode, effectiveOpacity, effectiveRegion, grainDelta);

    if (EFX_Sky_OverrideDD && debugMode < 9)
        finalColor = EFX_Kernel_DebandDitherScoped(finalColor, uv, pos.xy, ddState, debugMode, 9, ddRegion);
    else if (debugMode >= 9 && debugMode <= 11)
        finalColor = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, ddState, debugMode, 9);

    if (debugMode == 6) return float4(saturate(skyGradient), 1.0);
    if (debugMode == 7) return float4(saturate(presence.xxx), 1.0);
    if (debugMode == 8) return float4(saturate(sunDisc.xxx), 1.0);

    return EFX_DebugOutput(src, raw, finalColor, debugMode, 0.0.xxx, uv, fwActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                           depthState.cull, depthState.usable);
}

technique EchelonFX_SkyAtmosphere <
    enabled = false;
    ui_label = "EchelonFX | Sky Atmosphere";
    ui_tooltip =
        "********************************************************\n"
        "*                                                      *\n"
        "*            EchelonFX | Sky Atmosphere                *\n"
        "*                                                      *\n"
        "********************************************************\n"
        "Analytic sky gradient and sun disk with optional depth-keyed\n"
        "aerial perspective. No LUT or private texture is required.\n";
> 
{
    pass
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_Sky_Pixel;
    }
}
